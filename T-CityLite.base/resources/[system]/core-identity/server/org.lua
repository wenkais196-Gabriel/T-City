-- server/org.lua — S3（#541）组织实体与多归属。
--
-- 上半部分是纯函数（不碰 DB、不注册事件），lua5.4 可以直接加载；
-- 下半部分的成员服务只有在 `MySQL` 存在时才执行，测试探针因此不需要 FiveM 桩。
--
-- 行为边界（D13）：
--   * 不接管 job/gang 写入：qb-core 仍是 SetJob/SetGang 的唯一写者；
--     本文件只监听 QBCore:Server:OnJobUpdate / OnGangUpdate 把变化镜像成成员行。
--   * 读者（storage / industry）先查 identity；未命中/服务未就绪时回退 legacy，
--     不把 identity 的 deny 当硬拒绝。
--   * 主职唯一由 DB 的 active_primary 生成列兜底（D14），Lua 不先读后写抢权威。
--
-- 成员状态机（PlanMemberTransition）：
--   active → left      置 left_at（不删行；同一 (org, citizenid) 只有一行）
--   left   → active    必须换新 ref，否则 reject(stale_ref)
--   active → active    字段有变化才 update，否则 noop
--   suspended → active 拒绝（停职必须显式恢复，不能被登录/事件顺手复活）

IdentityCore = IdentityCore or {}
IdentityOrg = IdentityOrg or {}

-- ==============================================================
-- 纯函数
-- ==============================================================

---把配置规范成稳定排序的组织数组。支持两种写法：
---   * 数组：{ { org_id = 'lspd', ... }, ... }（config/orgs.lua）
---   * 映射：{ lspd = { ... } }（兼容 custom-career 的旧形状）
---@param orgsConfig table|nil
---@return table[] orgs
function IdentityCore.OrgSeed(orgsConfig)
    local source = orgsConfig
    if type(source) ~= 'table' then
        source = (type(Config) == 'table' and Config.Orgs) or {}
    end

    local raw = {}
    if source[1] ~= nil then
        for _, entry in ipairs(source) do
            raw[#raw + 1] = entry
        end
    else
        for orgId, entry in pairs(source) do
            if type(entry) == 'table' then
                local copy = {}
                for key, value in pairs(entry) do copy[key] = value end
                copy.org_id = copy.org_id or orgId
                raw[#raw + 1] = copy
            end
        end
    end

    local seeds = {}
    for _, entry in ipairs(raw) do
        local orgId = entry.org_id
        local label = entry.label
        local orgType = entry.type
        if type(orgId) == 'string' and orgId ~= ''
            and type(label) == 'string' and label ~= ''
            and type(orgType) == 'string' and orgType ~= '' then

            local jobs = {}
            if type(entry.jobs) == 'table' then
                for _, jobName in ipairs(entry.jobs) do
                    if type(jobName) == 'string' and jobName ~= '' then
                        jobs[#jobs + 1] = jobName
                    end
                end
            end

            -- identity_org.job_name 是单列 UNIQUE：多 job 组织只存规范 job（jobs[1]），
            -- 其余 job 仍通过 jobs 列表参与 MatchOrgForJob。
            local jobName = entry.job_name
            if type(jobName) ~= 'string' or jobName == '' then
                jobName = jobs[1]
            end

            local gang = entry.gang
            if type(gang) ~= 'string' or gang == '' then gang = nil end
            local gangName = entry.gang_name
            if type(gangName) ~= 'string' or gangName == '' then gangName = gang end

            seeds[#seeds + 1] = {
                org_id = orgId,
                label = label,
                type = orgType,
                jobs = jobs,
                job_name = jobName,
                gang = gang,
                gang_name = gangName,
                parent_org_id = entry.parent_org_id,
                status = entry.status or 'active',
            }
        end
    end

    table.sort(seeds, function(left, right)
        return left.org_id < right.org_id
    end)
    return seeds
end

---job 名 → org_id；未知 / unemployed / nil 返回 nil。
---@param orgs table[] IdentityCore.OrgSeed 的结果
---@param jobName string|nil
---@return string|nil
function IdentityCore.MatchOrgForJob(orgs, jobName)
    if type(orgs) ~= 'table' or type(jobName) ~= 'string' then return nil end
    if jobName == '' or jobName == 'unemployed' then return nil end

    for _, org in ipairs(orgs) do
        if type(org) == 'table' then
            if org.job_name == jobName then return org.org_id end
            for _, name in ipairs(org.jobs or {}) do
                if name == jobName then return org.org_id end
            end
        end
    end
    return nil
end

---gang 名 → org_id；none / nil 返回 nil。
---@param orgs table[] IdentityCore.OrgSeed 的结果
---@param gangName string|nil
---@return string|nil
function IdentityCore.MatchOrgForGang(orgs, gangName)
    if type(orgs) ~= 'table' or type(gangName) ~= 'string' then return nil end
    if gangName == '' or gangName == 'none' then return nil end

    for _, org in ipairs(orgs) do
        if type(org) == 'table'
            and (org.gang_name == gangName or org.gang == gangName) then
            return org.org_id
        end
    end
    return nil
end

---成员行 → metadata.identity.orgs 投影（主职在前，其次按 org_id 稳定排序）。
---@param memberships table[]|nil
---@return table[]
function IdentityCore.BuildProjectionOrgs(memberships)
    local projected = {}
    if type(memberships) ~= 'table' then return projected end

    for _, row in ipairs(memberships) do
        if type(row) == 'table'
            and type(row.org_id) == 'string' and row.org_id ~= ''
            and (row.status == nil or row.status == 'active') then
            projected[#projected + 1] = {
                org_id = row.org_id,
                post = row.post,
                rank = row.rank or row.rank_name,
                is_primary = row.is_primary == true or row.is_primary == 1,
            }
        end
    end

    table.sort(projected, function(left, right)
        if left.is_primary ~= right.is_primary then
            return left.is_primary
        end
        return left.org_id < right.org_id
    end)
    return projected
end

local function normalizePrimary(value)
    return (value == true or value == 1) and 1 or 0
end

---成员状态机。纯函数，返回下一步动作，不碰 DB。
---@param current table|nil 现有成员行
---@param desired table 期望状态 { status, post, rank_name, is_primary }
---@param now number
---@param newRef string|nil left→active 时必须提供的新 ref
---@return table { action, reason, row }
function IdentityCore.PlanMemberTransition(current, desired, now, newRef)
    if type(desired) ~= 'table' then
        return { action = 'reject', reason = 'no_desired' }
    end

    local desiredStatus = desired.status or 'active'
    if desiredStatus ~= 'active' and desiredStatus ~= 'left' then
        return { action = 'reject', reason = 'invalid_status' }
    end

    local timestamp = tonumber(now) or os.time()
    local post = desired.post
    local rankName = desired.rank_name
    local primary = normalizePrimary(desired.is_primary)

    if type(current) ~= 'table' then
        if desiredStatus == 'left' then
            return { action = 'noop', reason = 'no_row' }
        end
        if type(newRef) ~= 'string' or newRef == '' then
            return { action = 'reject', reason = 'missing_ref' }
        end
        return {
            action = 'insert',
            row = {
                ref = newRef,
                status = 'active',
                post = post,
                rank_name = rankName,
                is_primary = primary,
                joined_at = timestamp,
                left_at = nil,
            },
        }
    end

    local currentStatus = current.status or 'active'

    if desiredStatus == 'left' then
        if currentStatus == 'left' then
            return { action = 'noop', reason = 'already_left' }
        end
        return {
            action = 'left',
            row = { status = 'left', left_at = timestamp },
        }
    end

    if currentStatus == 'left' then
        if type(newRef) ~= 'string' or newRef == '' or newRef == current.ref then
            return { action = 'reject', reason = 'stale_ref' }
        end
        return {
            action = 'reactivate',
            row = {
                ref = newRef,
                status = 'active',
                post = post,
                rank_name = rankName,
                is_primary = primary,
                joined_at = timestamp,
                left_at = nil,
            },
        }
    end

    if currentStatus == 'suspended' then
        return { action = 'reject', reason = 'suspended' }
    end

    if current.post == post
        and current.rank_name == rankName
        and normalizePrimary(current.is_primary) == primary then
        return { action = 'noop', reason = 'unchanged' }
    end

    return {
        action = 'update',
        row = {
            ref = current.ref,
            status = 'active',
            post = post,
            rank_name = rankName,
            is_primary = primary,
            joined_at = current.joined_at,
            left_at = nil,
        },
    }
end

---确定性成员 ref：同一 (prefix, citizenid, org, generation) 永远同一字符串。
---@return string
function IdentityCore.MemberRef(prefix, citizenid, orgId, generation)
    return IdentityCore.AuditRef(
        prefix or 'member',
        citizenid or '',
        orgId or '',
        generation or ''
    )
end

-- ==============================================================
-- 成员服务（仅 FiveM 运行时；裸 lua 探针到此为止）
-- ==============================================================

if type(MySQL) ~= 'table' then
    return
end

local QBCore = exports['qb-core']:GetCoreObject()

local PAGE_SIZE_FALLBACK = 500

local SQL_ORG_UPSERT = [[
INSERT INTO `identity_org`
    (`org_id`, `label`, `type`, `job_name`, `gang_name`, `parent_org_id`, `status`)
VALUES (?, ?, ?, NULLIF(?, ''), NULLIF(?, ''), NULLIF(?, ''), ?)
ON DUPLICATE KEY UPDATE
    `label` = VALUES(`label`),
    `type` = VALUES(`type`),
    `job_name` = VALUES(`job_name`),
    `gang_name` = VALUES(`gang_name`),
    `parent_org_id` = VALUES(`parent_org_id`),
    `status` = VALUES(`status`)
]]

local SQL_ORG_SELECT = [[
SELECT `org_id`, `label`, `type`, `job_name`, `gang_name`, `status`
FROM `identity_org`
WHERE `org_id` = ?
LIMIT 1
]]

local SQL_MEMBER_SELECT = [[
SELECT `id`, `ref`, `org_id`, `citizenid`, `post`, `rank_name`, `status`,
       `joined_at`, `left_at`, `is_primary`
FROM `identity_org_member`
WHERE `org_id` = ? AND `citizenid` = ?
LIMIT 1
]]

local SQL_MEMBER_INSERT = [[
INSERT INTO `identity_org_member`
    (`ref`, `org_id`, `citizenid`, `post`, `rank_name`, `status`,
     `joined_at`, `left_at`, `is_primary`)
VALUES (?, ?, ?, ?, NULLIF(?, ''), 'active', NOW(), NULL, ?)
ON DUPLICATE KEY UPDATE
    `ref` = VALUES(`ref`),
    `post` = VALUES(`post`),
    `rank_name` = VALUES(`rank_name`),
    `status` = 'active',
    `joined_at` = VALUES(`joined_at`),
    `left_at` = NULL,
    `is_primary` = VALUES(`is_primary`)
]]

local SQL_MEMBER_UPDATE = [[
UPDATE `identity_org_member`
SET `post` = ?, `rank_name` = NULLIF(?, ''), `is_primary` = ?
WHERE `id` = ?
]]

local SQL_MEMBER_LEAVE = [[
UPDATE `identity_org_member`
SET `status` = 'left', `left_at` = NOW(), `is_primary` = 0
WHERE `id` = ? AND `status` <> 'left'
]]

local SQL_MEMBER_REACTIVATE = [[
UPDATE `identity_org_member`
SET `ref` = ?, `post` = ?, `rank_name` = NULLIF(?, ''), `is_primary` = ?,
    `status` = 'active', `joined_at` = NOW(), `left_at` = NULL
WHERE `id` = ?
]]

local SQL_RETIRE_PRIMARY_OTHER = [[
UPDATE `identity_org_member`
SET `status` = 'left', `left_at` = NOW(), `is_primary` = 0
WHERE `citizenid` = ? AND `status` IN ('active', 'suspended')
  AND `is_primary` = 1 AND `org_id` <> ?
]]

local SQL_RETIRE_PRIMARY_ALL = [[
UPDATE `identity_org_member`
SET `status` = 'left', `left_at` = NOW(), `is_primary` = 0
WHERE `citizenid` = ? AND `status` IN ('active', 'suspended') AND `is_primary` = 1
]]

local SQL_RETIRE_GANG_OTHER = [[
UPDATE `identity_org_member`
SET `status` = 'left', `left_at` = NOW(), `is_primary` = 0
WHERE `citizenid` = ? AND `status` IN ('active', 'suspended')
  AND `ref` LIKE 'gang:%' AND `org_id` <> ?
]]

local SQL_RETIRE_GANG_ALL = [[
UPDATE `identity_org_member`
SET `status` = 'left', `left_at` = NOW(), `is_primary` = 0
WHERE `citizenid` = ? AND `status` IN ('active', 'suspended')
  AND `ref` LIKE 'gang:%'
]]

local SQL_LIST_ACTIVE = [[
SELECT `org_id`, `post`, `rank_name`, `status`, `joined_at`, `left_at`, `is_primary`
FROM `identity_org_member`
WHERE `citizenid` = ? AND `status` = 'active'
ORDER BY `is_primary` DESC, `org_id` ASC
]]

local SQL_SELECT_PLAYERS = [[
SELECT `citizenid`, `job`, `gang`
FROM `players`
ORDER BY `citizenid`
LIMIT ? OFFSET ?
]]

local SQL_SELECT_PLAYER_JOB = [[
SELECT `job`, `gang`
FROM `players`
WHERE `citizenid` = ?
LIMIT 1
]]

local SQL_SELECT_OTHER_PRIMARY = [[
SELECT `id`
FROM `identity_org_member`
WHERE `citizenid` = ? AND `org_id` <> ?
  AND `status` = 'active' AND `is_primary` = 1
LIMIT 1
]]

local SQL_MEMBER_LEAVE_BY_ORG = [[
UPDATE `identity_org_member`
SET `status` = 'left', `left_at` = NOW(), `is_primary` = 0
WHERE `citizenid` = ? AND `org_id` = ? AND `status` IN ('active', 'suspended')
]]

local seedCache = nil
local refSequence = 0

---同一秒内多次 left → active 也必须拿到不同的 ref（状态机要求）。
---@return string
local function nextRefGeneration()
    refSequence = refSequence + 1
    return ('%d:%d'):format(os.time(), refSequence)
end

---@return table[]
local function seedList()
    if not seedCache then
        seedCache = IdentityCore.OrgSeed(Config.Orgs)
    end
    return seedCache
end

---@return table|nil
local function seedById(orgId)
    for _, org in ipairs(seedList()) do
        if org.org_id == orgId then return org end
    end
    return nil
end

---job/gang 列可能是 JSON 字符串，也可能已被驱动解码成表。
---@param value any
---@return table|nil
local function decodeJson(value)
    if type(value) == 'table' then return value end
    if type(value) ~= 'string' or value == '' then return nil end
    local ok, decoded = pcall(json.decode, value)
    if ok and type(decoded) == 'table' then return decoded end
    return nil
end

---从 qb-core 的 rank 名反查等级（手工成员的 rank 没有数字列）。
---@param org table
---@param rankName string|nil
---@return number|nil
local function rankLevelFromShared(org, rankName)
    if type(rankName) ~= 'string' or rankName == '' then return nil end
    local shared = QBCore and QBCore.Shared or {}
    local definitions = {}
    if org.type == 'job' then
        for _, jobName in ipairs(org.jobs or {}) do
            definitions[#definitions + 1] = (shared.Jobs or {})[jobName]
        end
    elseif org.type == 'gang' and org.gang then
        definitions[1] = (shared.Gangs or {})[org.gang]
    end

    for _, definition in ipairs(definitions) do
        if type(definition) == 'table' and type(definition.grades) == 'table' then
            for gradeKey, grade in pairs(definition.grades) do
                if type(grade) == 'table' and grade.name == rankName then
                    return tonumber(gradeKey) or 0
                end
            end
        end
    end
    return nil
end

---成员等级：当前 job/gang 命中时直接取 grade.level；否则按 rank 名反查。
---@param playerData table
---@param orgId string
---@param rankName string|nil
---@return number
local function resolveLevel(playerData, orgId, rankName)
    local job = type(playerData.job) == 'table' and playerData.job or nil
    local gang = type(playerData.gang) == 'table' and playerData.gang or nil

    if job and type(job.name) == 'string'
        and IdentityCore.MatchOrgForJob(seedList(), job.name) == orgId then
        return tonumber(job.grade and job.grade.level) or 0
    end
    if gang and type(gang.name) == 'string'
        and IdentityCore.MatchOrgForGang(seedList(), gang.name) == orgId then
        return tonumber(gang.grade and gang.grade.level) or 0
    end

    local org = seedById(orgId)
    if org then
        local level = rankLevelFromShared(org, rankName)
        if level ~= nil then return level end
    end
    return 0
end

---按状态机把一条成员关系写进 DB。返回 affected rows / err。
---@param citizenid string
---@param orgId string
---@param desired table
---@param prefix string
---@return number|nil affected, string|nil err
local function upsertMembership(citizenid, orgId, desired, prefix)
    local current, selectError = Db.Single(SQL_MEMBER_SELECT, { orgId, citizenid })
    if selectError then return nil, selectError end

    local now = os.time()
    local newRef = IdentityCore.MemberRef(prefix, citizenid, orgId, nextRefGeneration())
    local planned = IdentityCore.PlanMemberTransition(current, desired, now, newRef)

    if planned.action == 'reject' then
        return nil, planned.reason
    end
    if planned.action == 'noop' then
        return 0, nil
    end

    if planned.action == 'insert' then
        return Db.Update(SQL_MEMBER_INSERT, {
            planned.row.ref,
            orgId,
            citizenid,
            planned.row.post or '',
            planned.row.rank_name or '',
            planned.row.is_primary,
        })
    end

    if planned.action == 'left' then
        return Db.Update(SQL_MEMBER_LEAVE, { current.id })
    end

    if planned.action == 'reactivate' then
        return Db.Update(SQL_MEMBER_REACTIVATE, {
            planned.row.ref,
            planned.row.post or '',
            planned.row.rank_name or '',
            planned.row.is_primary,
            current.id,
        })
    end

    return Db.Update(SQL_MEMBER_UPDATE, {
        planned.row.post or '',
        planned.row.rank_name or '',
        planned.row.is_primary,
        current.id,
    })
end

---把 config/orgs.lua 的组织种子幂等 upsert 进 identity_org（D12）。
---@return table|nil summary, string|nil err
function IdentityOrg.BackfillOrgs()
    local summary = { seeded = 0, failed = 0 }
    local firstError = nil

    for _, org in ipairs(seedList()) do
        local _, updateError = Db.Update(SQL_ORG_UPSERT, {
            org.org_id,
            org.label,
            org.type,
            org.job_name or '',
            org.gang_name or '',
            org.parent_org_id or '',
            org.status or 'active',
        })
        if updateError then
            summary.failed = summary.failed + 1
            firstError = firstError or updateError
        else
            summary.seeded = summary.seeded + 1
        end
    end

    return summary, firstError
end

---把在线玩家的 job/gang 镜像成成员行。不接管写入，只跟随事件/登录。
---@param player table QBCore player object
---@return table|nil summary, string|nil err
function IdentityOrg.SyncFromPlayer(player)
    if type(player) ~= 'table' or type(player.PlayerData) ~= 'table' then
        return nil, 'no_player'
    end

    local citizenid = player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then
        return nil, 'no_citizenid'
    end

    local data = player.PlayerData
    local job = type(data.job) == 'table' and data.job or nil
    local gang = type(data.gang) == 'table' and data.gang or nil
    local seeds = seedList()

    local jobOrg = job and IdentityCore.MatchOrgForJob(seeds, job.name) or nil
    local gangOrg = gang and IdentityCore.MatchOrgForGang(seeds, gang.name) or nil

    local summary = {
        citizenid = citizenid,
        job_org = jobOrg,
        gang_org = gangOrg,
        retired_primary = 0,
        retired_gang = 0,
        written = 0,
        failed = 0,
        errors = {},
    }

    local function remember(err)
        if err then
            summary.failed = summary.failed + 1
            if #summary.errors < 3 then summary.errors[#summary.errors + 1] = err end
        end
    end

    -- 主职跟随 job：job 变了/变 unemployed 时，旧主职一律置 left。
    local retiredPrimary, retiredPrimaryError
    if jobOrg then
        retiredPrimary, retiredPrimaryError = Db.Update(
            SQL_RETIRE_PRIMARY_OTHER, { citizenid, jobOrg })
    else
        retiredPrimary, retiredPrimaryError = Db.Update(
            SQL_RETIRE_PRIMARY_ALL, { citizenid })
    end
    remember(retiredPrimaryError)
    summary.retired_primary = tonumber(retiredPrimary) or 0

    -- gang 只镜像同步管理的行（ref 前缀 gang:），手工加的不动。
    local retiredGang, retiredGangError
    if gangOrg then
        retiredGang, retiredGangError = Db.Update(
            SQL_RETIRE_GANG_OTHER, { citizenid, gangOrg })
    else
        retiredGang, retiredGangError = Db.Update(
            SQL_RETIRE_GANG_ALL, { citizenid })
    end
    remember(retiredGangError)
    summary.retired_gang = tonumber(retiredGang) or 0

    if jobOrg then
        local affected, err = upsertMembership(citizenid, jobOrg, {
            status = 'active',
            post = job.name,
            rank_name = job.grade and job.grade.name or nil,
            is_primary = 1,
        }, 'job')
        remember(err)
        if not err and (tonumber(affected) or 0) > 0 then
            summary.written = summary.written + 1
        end
    end

    if gangOrg then
        local affected, err = upsertMembership(citizenid, gangOrg, {
            status = 'active',
            post = gang.name,
            rank_name = gang.grade and gang.grade.name or nil,
            is_primary = 0,
        }, 'gang')
        remember(err)
        if not err and (tonumber(affected) or 0) > 0 then
            summary.written = summary.written + 1
        end
    end

    return summary, (#summary.errors > 0) and summary.errors[1] or nil
end

---全量回填：分页读 players，把每个角色的 job/gang 镜像成成员行。
---@param reason string 'startup'|'command'
---@return table|nil summary, string|nil err
function IdentityOrg.BackfillMembers(reason)
    local pageSize = tonumber(Config and Config.BackfillPageSize) or PAGE_SIZE_FALLBACK
    local summary = {
        scanned = 0,
        members = 0,
        failed = 0,
        reason = reason or 'startup',
    }
    local offset = 0
    local firstError = nil

    while true do
        local rows, queryError = Db.Query(SQL_SELECT_PLAYERS, { pageSize, offset })
        if not rows then
            summary.failed = summary.failed + 1
            firstError = firstError or queryError or 'query_failed'
            break
        end
        if #rows == 0 then break end

        for _, row in ipairs(rows) do
            summary.scanned = summary.scanned + 1
            local player = {
                PlayerData = {
                    citizenid = row.citizenid,
                    job = decodeJson(row.job),
                    gang = decodeJson(row.gang),
                },
            }
            local result, syncError = IdentityOrg.SyncFromPlayer(player)
            if not result then
                summary.failed = summary.failed + 1
                firstError = firstError or syncError
            else
                summary.members = summary.members + (result.written or 0)
                summary.failed = summary.failed + (result.failed or 0)
                firstError = firstError or syncError
            end
        end

        offset = offset + #rows
        if #rows < pageSize then break end
    end

    return summary, firstError
end

---单条组织种子 upsert（S6：agency org 独立回填，不进 Config.Orgs）。
---@param seed table { org_id, label, type, jobs?, job_name?, gang?, gang_name?, parent_org_id?, status? }
---@return number|nil affected, string|nil err
function IdentityOrg.UpsertSeed(seed)
    if type(seed) ~= 'table' or type(seed.org_id) ~= 'string' or seed.org_id == '' then
        return nil, 'bad_seed'
    end
    return Db.Update(SQL_ORG_UPSERT, {
        seed.org_id,
        seed.label or seed.org_id,
        seed.type or 'agency',
        seed.job_name or '',
        seed.gang_name or '',
        seed.parent_org_id or '',
        seed.status or 'active',
    })
end

---读组织行（office 绑定校验用）。未命中返回 nil, nil。
---@param orgId string
---@return table|nil row, string|nil err
function IdentityOrg.GetOrg(orgId)
    if type(orgId) ~= 'string' or orgId == '' then
        return nil, nil
    end
    return Db.Single(SQL_ORG_SELECT, { orgId })
end

---读成员行（office 绑定校验用）。未命中返回 nil, nil。
---@param citizenid string
---@param orgId string
---@return table|nil row, string|nil err
function IdentityOrg.GetMemberRow(citizenid, orgId)
    if type(citizenid) ~= 'string' or citizenid == ''
        or type(orgId) ~= 'string' or orgId == '' then
        return nil, nil
    end
    return Db.Single(SQL_MEMBER_SELECT, { orgId, citizenid })
end

---幂等写一条成员关系（office 任命/恢复用，不要求 org 在 seedList 里）。
---状态机与 SyncFromPlayer 共用 PlanMemberTransition：left→active 必须新 ref。
---@param citizenid string
---@param orgId string
---@param desired table { status, post, rank_name, is_primary }
---@param prefix string
---@return number|nil affected, string|nil err
function IdentityOrg.EnsureMember(citizenid, orgId, desired, prefix)
    if type(citizenid) ~= 'string' or citizenid == '' then
        return nil, 'bad_citizenid'
    end
    if type(orgId) ~= 'string' or orgId == '' then
        return nil, 'bad_org'
    end
    return upsertMembership(citizenid, orgId, desired, prefix or 'office')
end

---把成员关系置 left（office remove/expire 用）。不删行，资产仍归 org。
---@param citizenid string
---@param orgId string
---@return number|nil affected, string|nil err
function IdentityOrg.LeaveMember(citizenid, orgId)
    if type(citizenid) ~= 'string' or citizenid == ''
        or type(orgId) ~= 'string' or orgId == '' then
        return nil, 'bad_request'
    end
    return Db.Update(SQL_MEMBER_LEAVE_BY_ORG, { citizenid, orgId })
end

---玩家是否属于 orgId。DB 命中直接返回；未命中回退 job/gang 与种子映射匹配。
---@param source number
---@param orgId string
---@return table { member, rank, level, post, is_primary, source }
function IdentityOrg.GetMembership(source, orgId)
    local denied = { member = false, rank = nil, level = 0, post = nil,
        is_primary = false, source = 'none' }

    if type(source) ~= 'number' or type(orgId) ~= 'string' or orgId == '' then
        return denied
    end

    local player = QBCore.Functions.GetPlayer(source)
    if not player or type(player.PlayerData) ~= 'table' then
        return denied
    end

    local data = player.PlayerData
    local citizenid = data.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then
        return denied
    end

    local row, selectError = Db.Single(SQL_MEMBER_SELECT, { orgId, citizenid })
    if not selectError and type(row) == 'table' and row.status == 'active' then
        return {
            member = true,
            rank = row.rank_name,
            level = resolveLevel(data, orgId, row.rank_name),
            post = row.post,
            is_primary = row.is_primary == true or row.is_primary == 1,
            source = 'db',
        }
    end

    -- 回退 legacy：job.name / gang.name 与种子映射匹配（D13）。
    -- 多 job 组织（lscustoms）通过 jobs 列表匹配，与 identity_org.job_name 同源。
    local seeds = seedList()
    local job = type(data.job) == 'table' and data.job or nil
    local gang = type(data.gang) == 'table' and data.gang or nil

    if job and IdentityCore.MatchOrgForJob(seeds, job.name) == orgId then
        return {
            member = true,
            rank = job.grade and job.grade.name or nil,
            level = tonumber(job.grade and job.grade.level) or 0,
            post = job.name,
            is_primary = true,
            source = 'legacy',
        }
    end

    if gang and IdentityCore.MatchOrgForGang(seeds, gang.name) == orgId then
        return {
            member = true,
            rank = gang.grade and gang.grade.name or nil,
            level = tonumber(gang.grade and gang.grade.level) or 0,
            post = gang.name,
            is_primary = false,
            source = 'legacy',
        }
    end

    return denied
end

---玩家的 active 成员关系（主职在前）。
---@param citizenid string
---@return table[] rows, string|nil err
function IdentityOrg.ListMemberships(citizenid)
    if type(citizenid) ~= 'string' or citizenid == '' then
        return {}, nil
    end
    local rows, queryError = Db.Query(SQL_LIST_ACTIVE, { citizenid })
    if not rows then
        return {}, queryError
    end
    return rows, nil
end

---Bus 导出：按 source / citizenid / player 对象同步一次。
---@param target number|string|table
---@return table|nil summary, string|nil err
function IdentityOrg.SyncMember(target)
    local player = nil
    if type(target) == 'number' then
        player = QBCore.Functions.GetPlayer(target)
    elseif type(target) == 'string' then
        player = QBCore.Functions.GetPlayerByCitizenId(target)
    elseif type(target) == 'table' and type(target.PlayerData) == 'table' then
        player = target
    end

    if not player then
        return nil, 'no_player'
    end
    return IdentityOrg.SyncFromPlayer(player)
end

---控制台命令用：手工加一条成员关系。
---job 命中当前职业时才设为主职；已有别的 active 主职时拒绝（D14 的 Lua 侧预检）。
---@param citizenid string
---@param orgId string
---@param post string
---@param rankName string|nil
---@return boolean|nil ok, string|nil err
function IdentityOrg.AddMember(citizenid, orgId, post, rankName)
    if type(citizenid) ~= 'string' or citizenid == '' or #citizenid > 11 then
        return nil, 'bad_citizenid'
    end
    if type(orgId) ~= 'string' or orgId == '' then
        return nil, 'bad_org'
    end
    local org = seedById(orgId)
    if not org then return nil, 'unknown_org' end
    if type(post) ~= 'string' or post == '' then
        return nil, 'bad_post'
    end

    local job = nil
    local player = QBCore.Functions.GetPlayerByCitizenId(citizenid)
    if player and type(player.PlayerData) == 'table' then
        job = player.PlayerData.job
    else
        local row, selectError = Db.Single(SQL_SELECT_PLAYER_JOB, { citizenid })
        if selectError then return nil, selectError end
        if type(row) == 'table' then
            job = decodeJson(row.job)
        end
    end

    local jobOrg = job and IdentityCore.MatchOrgForJob(seedList(), job.name) or nil
    local isPrimary = (jobOrg == orgId) and 1 or 0

    if isPrimary == 1 then
        local other, primaryError = Db.Single(SQL_SELECT_OTHER_PRIMARY, { citizenid, orgId })
        if primaryError then return nil, primaryError end
        if type(other) == 'table' then
            return nil, 'duplicate_primary'
        end
    end

    local affected, err = upsertMembership(citizenid, orgId, {
        status = 'active',
        post = post,
        rank_name = rankName,
        is_primary = isPrimary,
    }, 'manual')
    if err then return nil, err end
    return true, nil
end

---控制台命令用：退出组织写 left（不删行，资产仍归 org）。
---@param citizenid string
---@param orgId string
---@return boolean|nil ok, string|nil err
function IdentityOrg.RemoveMember(citizenid, orgId)
    if type(citizenid) ~= 'string' or citizenid == '' then
        return nil, 'bad_citizenid'
    end
    if type(orgId) ~= 'string' or orgId == '' then
        return nil, 'bad_org'
    end
    if not seedById(orgId) then return nil, 'unknown_org' end

    local affected, err = Db.Update(SQL_MEMBER_LEAVE_BY_ORG, { citizenid, orgId })
    if err then return nil, err end
    if (tonumber(affected) or 0) == 0 then
        return false, 'not_found'
    end
    return true, nil
end
