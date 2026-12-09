-- server/office.lua — S6（#544）公职 office 生命周期 + 成员桥 + duty 缓存
--
-- 上半部分是纯函数（不碰 DB、不注册事件/命令），lua5.4 可以直接加载：
--   * STATUS / TRANSITIONS / NormalizeRef / ExpiresDue / EffectiveStatus
--   * PlanTransition（显式状态机，不做按 action 的 if 链）
--   * AgencyOrg / AgencyOrgType / ResolveRankName
--
-- 下半部分（`MySQL` / `Db` 存在时）才是 DB 服务：
--   * 唯一写者：appoint / suspend / reinstate / remove / expire；
--   * office 必须绑定 agency org：org 必须 active 且成员必须 active，
--     否则 `orphan_office`（LSPD 的成员行由 job='police' 镜像；LSSD/FIB 的
--     agency org 由 BackfillAgencies 独立种入，appoint 时写 post='officer'、
--     is_primary=0 的成员行）；
--   * remove / expire 走成员 left 状态机（不删行）；reinstate 显式恢复成员；
--   * 到期读时判定 + 每日对账落 expired（与 qualification 同一口径）；
--   * 每次状态变化写 authority_audit，context_json 只放
--     {from,to,agency,rank,jurisdiction}，不放 citizenid / 姓名；
--   * duty 缓存：police_units.status ~= 'off_duty' 优先，查不到回退 job.onduty。
--     core-identity 不写 police_units，只接收 custom-police 的 SetDuty 推送。
--
-- 决策来源：S6 brief Q1=A / Q2=A / Q3=A / Q4=A。

IdentityCore = IdentityCore or {}
IdentityOffice = IdentityOffice or {}

IdentityOffice.STATUS = {
    active = 'active',
    suspended = 'suspended',
    removed = 'removed',
    expired = 'expired',
}

IdentityOffice.ACTIONS = {
    appoint = true,
    suspend = true,
    reinstate = true,
    remove = true,
    expire = true,
}

---显式状态机。key 是当前有效状态，`['']` 表示没有行。
---entry: { action = 'insert'|'update'|'noop'|'reject',
---         to = 'active'|..., reason = string, requires = {...} }
IdentityOffice.TRANSITIONS = {
    appoint = {
        [''] = { action = 'insert', to = 'active', requires = { 'issuer', 'new_ref' } },
        active = { action = 'reject', reason = 'already_active' },
        suspended = { action = 'reject', reason = 'use_reinstate' },
        removed = { action = 'reject', reason = 'removed' },
        expired = { action = 'reject', reason = 'expired' },
    },
    suspend = {
        [''] = { action = 'reject', reason = 'no_row' },
        active = { action = 'update', to = 'suspended', requires = { 'issuer', 'reason' } },
        suspended = { action = 'noop', reason = 'already_suspended' },
        removed = { action = 'reject', reason = 'removed' },
        expired = { action = 'reject', reason = 'expired' },
    },
    reinstate = {
        [''] = { action = 'reject', reason = 'no_row' },
        active = { action = 'noop', reason = 'already_active' },
        suspended = { action = 'update', to = 'active',
            requires = { 'issuer', 'reason', 'new_ref' } },
        removed = { action = 'reject', reason = 'removed' },
        expired = { action = 'reject', reason = 'expired' },
    },
    remove = {
        [''] = { action = 'reject', reason = 'no_row' },
        active = { action = 'update', to = 'removed', requires = { 'issuer', 'reason' } },
        suspended = { action = 'update', to = 'removed', requires = { 'issuer', 'reason' } },
        removed = { action = 'noop', reason = 'already_removed' },
        expired = { action = 'reject', reason = 'expired' },
    },
    expire = {
        [''] = { action = 'noop', reason = 'no_row' },
        active = { action = 'expire', to = 'expired' },
        suspended = { action = 'expire', to = 'expired' },
        removed = { action = 'reject', reason = 'removed' },
        expired = { action = 'noop', reason = 'already_expired' },
    },
}

---规范化 ref：非空、两侧去空白、≤96（identity_office.ref 列宽）。非法返回 nil。
---@param ref any
---@return string|nil
function IdentityOffice.NormalizeRef(ref)
    if type(ref) ~= 'string' then
        return nil
    end
    ref = ref:match('^%s*(.-)%s*$')
    if ref == '' or #ref > 96 then
        return nil
    end
    return ref
end

local function normalizeText(value, limit)
    if type(value) ~= 'string' then
        return nil
    end
    value = value:match('^%s*(.-)%s*$')
    if value == '' then
        return nil
    end
    if #value > limit then
        return value:sub(1, limit)
    end
    return value
end

local function containsValue(list, value)
    if type(list) ~= 'table' then return false end
    for _, item in ipairs(list) do
        if item == value then return true end
    end
    return false
end

---解析 DB datetime 或数字时间戳；无法解析返回 nil。
---@param value any
---@return number|nil
local function parseTimestamp(value)
    if type(value) == 'number' then
        return value
    end
    if type(value) ~= 'string' then
        return nil
    end
    local year, month, day, hour, minute, second =
        value:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)[ T](%d%d):(%d%d):(%d%d)')
    if not year or year == '0000' then
        return nil
    end
    return os.time({
        year = tonumber(year),
        month = tonumber(month),
        day = tonumber(day),
        hour = tonumber(hour),
        min = tonumber(minute),
        sec = tonumber(second),
    })
end

---到期判定。`expires_at` 为 nil 表示长期有效。
---@param expiresAt any
---@param now number|nil
---@return boolean
function IdentityOffice.ExpiresDue(expiresAt, now)
    local timestamp = parseTimestamp(expiresAt)
    if not timestamp then
        return false
    end
    return timestamp <= (tonumber(now) or os.time())
end

---读时判定：active/suspended 且已过期 → expired；其余原样。
---@param row table|nil
---@param now number|nil
---@return string|nil
function IdentityOffice.EffectiveStatus(row, now)
    if type(row) ~= 'table' then
        return nil
    end
    local status = row.status
    if type(status) ~= 'string' then
        return nil
    end
    if (status == 'active' or status == 'suspended')
        and IdentityOffice.ExpiresDue(row.expires_at, now) then
        return 'expired'
    end
    return status
end

local function rejected(reason, fromStatus)
    return { action = 'reject', reason = reason, from = fromStatus or '-' }
end

local function requiredFieldMissing(entry, current, opts)
    if type(entry.requires) ~= 'table' then
        return nil
    end
    for _, field in ipairs(entry.requires) do
        if field == 'issuer' then
            if type(opts.issuer) ~= 'string' or opts.issuer == '' then
                return 'missing_issuer'
            end
        elseif field == 'reason' then
            if type(opts.reason) ~= 'string' or opts.reason == '' then
                return 'missing_reason'
            end
        elseif field == 'new_ref' then
            local newRef = IdentityOffice.NormalizeRef(opts.ref)
            if not newRef then
                return 'missing_ref'
            end
            if type(current) == 'table' and current.ref == newRef then
                return 'stale_ref'
            end
        end
    end
    return nil
end

---计算一步状态转移。纯函数，不碰 DB。
---@param current table|nil 现有 office 行（status 应为读时判定后的有效状态）
---@param action string appoint|suspend|reinstate|remove|expire
---@param opts table { issuer, reason, ref, now }
---@return table { action, reason, from, to }
function IdentityOffice.PlanTransition(current, action, opts)
    opts = type(opts) == 'table' and opts or {}
    local normalized = type(action) == 'string' and action:lower() or nil
    local transitions = normalized and IdentityOffice.TRANSITIONS[normalized] or nil
    if not transitions then
        return rejected('unknown_action')
    end

    local currentStatus = type(current) == 'table' and current.status or nil
    if type(currentStatus) ~= 'string' or currentStatus == '' then
        currentStatus = ''
    end

    local entry = transitions[currentStatus]
    if type(entry) ~= 'table' then
        return rejected('invalid_status', currentStatus)
    end

    if entry.action == 'reject' then
        return rejected(entry.reason or 'invalid_transition', currentStatus)
    end
    if entry.action == 'noop' then
        return {
            action = 'noop',
            reason = entry.reason,
            from = currentStatus,
            to = currentStatus,
        }
    end

    local missing = requiredFieldMissing(entry, current, opts)
    if missing then
        return rejected(missing, currentStatus)
    end

    if entry.action == 'expire' then
        if not IdentityOffice.ExpiresDue(
            type(current) == 'table' and current.expires_at or nil, opts.now) then
            return {
                action = 'noop',
                reason = 'not_due',
                from = currentStatus,
                to = currentStatus,
            }
        end
    end

    return {
        action = entry.action,
        reason = entry.reason,
        from = currentStatus,
        to = entry.to,
    }
end

---agency 对应的 org_id；未知 agency 返回 nil。
---@param agency string|nil
---@return string|nil
function IdentityOffice.AgencyOrg(agency)
    local definition = IdentityCore.AgencyConfig(agency)
    return type(definition) == 'table' and definition.org or nil
end

---agency 的 org 类型：'job'（LSPD 由 job 镜像）或 'agency'（LSSD/FIB）。
---@param agency string|nil
---@return string|nil
function IdentityOffice.AgencyOrgType(agency)
    local definition = IdentityCore.AgencyConfig(agency)
    return type(definition) == 'table' and definition.org_type or nil
end

---rank 名是否合法（Appoint 校验用）。合法返回数字等级，否则 nil。
---@param agency string|nil
---@param rankName string|nil
---@return number|nil
function IdentityOffice.ResolveRankName(agency, rankName)
    return IdentityCore.ResolveRank(agency, rankName)
end

-- ==============================================================
-- DB 服务（仅 FiveM 运行时；裸 lua 探针在此之前的纯函数区结束）
-- ==============================================================

if type(MySQL) ~= 'table' or type(Db) ~= 'table' then
    return
end

local PAGE_SIZE_FALLBACK = 500

local SQL_SELECT_EFFECTIVE = [[
SELECT `office_id`, `ref`, `citizenid`, `branch`, `agency`, `rank_name`,
       `jurisdiction`, `status`, `issued_by`, `issued_at`, `expires_at`,
       `removed_reason`, `evidence_ref`
FROM `identity_office`
WHERE `citizenid` = ?
  AND `status` IN ('active', 'suspended')
  AND (`expires_at` IS NULL OR `expires_at` > NOW())
ORDER BY (`status` = 'active') DESC, `office_id` DESC
LIMIT 1
]]

local SQL_SELECT_BY_ID = [[
SELECT `office_id`, `ref`, `citizenid`, `branch`, `agency`, `rank_name`,
       `jurisdiction`, `status`, `issued_by`, `issued_at`, `expires_at`,
       `removed_reason`, `evidence_ref`
FROM `identity_office`
WHERE `office_id` = ?
LIMIT 1
]]

local SQL_SELECT_BY_REF = [[
SELECT `office_id`, `ref`, `citizenid`, `branch`, `agency`, `rank_name`,
       `jurisdiction`, `status`
FROM `identity_office`
WHERE `ref` = ?
LIMIT 1
]]

local SQL_SELECT_BRANCH = [[
SELECT `office_id`, `ref`, `status`
FROM `identity_office`
WHERE `citizenid` = ? AND `branch` = ? AND `status` IN ('active', 'suspended')
ORDER BY `office_id` DESC
LIMIT 1
]]

local SQL_SELECT_LIST = [[
SELECT `office_id`, `ref`, `citizenid`, `branch`, `agency`, `rank_name`,
       `jurisdiction`, `status` AS `stored_status`,
       IF(`status` IN ('active', 'suspended')
          AND `expires_at` IS NOT NULL AND `expires_at` <= NOW(),
          'expired', `status`) AS `status`,
       `issued_by`, `issued_at`, `expires_at`, `removed_reason`, `evidence_ref`
FROM `identity_office`
WHERE `citizenid` = ?
ORDER BY `office_id` DESC
LIMIT 50
]]

local SQL_INSERT = [[
INSERT INTO `identity_office`
    (`ref`, `citizenid`, `branch`, `agency`, `rank_name`, `jurisdiction`,
     `status`, `issued_by`, `issued_at`, `expires_at`, `evidence_ref`)
VALUES (?, ?, ?, ?, ?, ?, 'active', ?, NOW(), NULLIF(?, ''), NULLIF(?, ''))
]]

local SQL_SUSPEND = [[
UPDATE `identity_office`
SET `status` = 'suspended', `removed_reason` = NULLIF(?, '')
WHERE `office_id` = ? AND `status` = 'active'
]]

local SQL_REINSTATE = [[
UPDATE `identity_office`
SET `status` = 'active', `ref` = ?, `removed_reason` = NULL,
    `evidence_ref` = COALESCE(NULLIF(?, ''), `evidence_ref`),
    `expires_at` = COALESCE(NULLIF(?, ''), `expires_at`)
WHERE `office_id` = ? AND `status` = 'suspended'
]]

local SQL_REMOVE = [[
UPDATE `identity_office`
SET `status` = 'removed', `removed_reason` = NULLIF(?, '')
WHERE `office_id` = ? AND `status` IN ('active', 'suspended')
]]

local SQL_EXPIRE_ONE = [[
UPDATE `identity_office`
SET `status` = 'expired', `removed_reason` = 'expired'
WHERE `office_id` = ? AND `status` IN ('active', 'suspended')
  AND `expires_at` IS NOT NULL AND `expires_at` <= NOW()
]]

local SQL_SELECT_DUE = [[
SELECT `office_id`, `citizenid`, `agency`, `ref`, `status`, `rank_name`, `jurisdiction`
FROM `identity_office`
WHERE `status` IN ('active', 'suspended')
  AND `expires_at` IS NOT NULL
  AND `expires_at` <= NOW()
LIMIT 1000
]]

local SQL_SELECT_ACTIVE_FOR_RECONCILE = [[
SELECT `office_id`, `citizenid`, `agency`
FROM `identity_office`
WHERE `citizenid` = ? AND `status` = 'active'
LIMIT 20
]]

local SQL_SELECT_OTHER_AGENCY_OFFICE = [[
SELECT `office_id`
FROM `identity_office`
WHERE `citizenid` = ? AND `agency` = ? AND `office_id` <> ?
  AND `status` IN ('active', 'suspended')
LIMIT 1
]]

local SQL_AUDIT = [[
INSERT IGNORE INTO `authority_audit`
    (`ref`, `verb`, `target_type`, `target_id`, `decision`, `reason`, `context_json`)
VALUES (?, ?, 'office', ?, 'allow', ?, ?)
]]

local SQL_SELECT_PLAYERS = [[
SELECT `citizenid`, `job`
FROM `players`
ORDER BY `citizenid`
LIMIT ? OFFSET ?
]]

local SQL_SELECT_UNITS = [[
SELECT `citizenid`, `status`
FROM `police_units`
LIMIT 5000
]]

local refSequence = 0
local auditSequence = 0
local dutyCache = {}

local function nextRef(citizenid)
    refSequence = refSequence + 1
    return ('office:%s:%d:%d'):format(
        tostring(citizenid or ''):sub(1, 11), os.time(), refSequence)
end

local function normalizeExpires(value)
    if value == nil or value == '' then
        return ''
    end
    local text
    if type(value) == 'number' then
        text = os.date('%Y-%m-%d %H:%M:%S', value)
    elseif type(value) == 'string' then
        text = value
    else
        return nil
    end
    if not text:match('^%d%d%d%d%-%d%d%-%d%d[ T]%d%d:%d%d:%d%d$') then
        return nil
    end
    return text
end

local function validCitizenId(citizenid)
    return type(citizenid) == 'string' and citizenid ~= '' and #citizenid <= 11
end

local function decodeJson(value)
    if type(value) == 'table' then return value end
    if type(value) ~= 'string' or value == '' then return nil end
    local ok, decoded = pcall(json.decode, value)
    if ok and type(decoded) == 'table' then return decoded end
    return nil
end

local function refreshCitizen(citizenid)
    if type(IdentityMain) ~= 'table'
        or type(IdentityMain.RefreshProjection) ~= 'function' then
        return
    end
    pcall(function()
        local QBCore = exports['qb-core']:GetCoreObject()
        local player = QBCore.Functions.GetPlayerByCitizenId(citizenid)
        if player then
            IdentityMain.RefreshProjection(player)
        end
    end)
end

---写一条 office 变更审计。context 只放状态与机关快照，不放 PII。
---@param office table { office_id, ref, agency, rank_name, jurisdiction }
---@param action string
---@param fromStatus string|nil
---@param toStatus string|nil
local function writeAudit(office, action, fromStatus, toStatus)
    if type(office) ~= 'table' then return false end
    auditSequence = auditSequence + 1
    local ref = IdentityCore.AuditRef(
        'officechange',
        office.office_id or office.ref or '-',
        action,
        fromStatus or '-',
        toStatus or '-',
        os.time(),
        auditSequence
    )
    -- 白名单字段：from / to / agency / rank / jurisdiction。citizenid 只可能在
    -- authority_audit 的独立列，不进 context_json。
    local context = json.encode({
        from = fromStatus or false,
        to = toStatus or false,
        agency = office.agency,
        rank = office.rank_name,
        jurisdiction = office.jurisdiction,
    })
    local affected, err = Db.Update(SQL_AUDIT, {
        ref,
        'identity.office.' .. tostring(action),
        tostring(office.office_id or office.ref or '-'),
        tostring(action),
        context,
    })
    if err then
        return false
    end
    return (tonumber(affected) or 0) > 0
end

local function agencyDefinition(agency)
    return IdentityCore.AgencyConfig(agency)
end

---确保 agency 组织存在（LSSD/FIB 的独立种子；LSPD 由 S3 的 org 种子负责）。
---@param agency string
---@return boolean ok, string|nil err
local function ensureAgencyOrg(agency)
    local definition = agencyDefinition(agency)
    if not definition or definition.org_type ~= 'agency' then
        return true, nil
    end
    if type(IdentityOrg) ~= 'table' or type(IdentityOrg.UpsertSeed) ~= 'function' then
        return false, 'org_unavailable'
    end
    local _, err = IdentityOrg.UpsertSeed({
        org_id = definition.org,
        label = definition.label,
        type = 'agency',
        status = 'active',
    })
    if err then
        return false, err
    end
    return true, nil
end

---office 绑定校验：agency org 必须 active，成员必须 active。
---@param citizenid string
---@param agency string
---@return boolean ok, string|nil err
local function checkBinding(citizenid, agency)
    if type(IdentityOrg) ~= 'table'
        or type(IdentityOrg.GetOrg) ~= 'function'
        or type(IdentityOrg.GetMemberRow) ~= 'function' then
        return false, 'org_unavailable'
    end
    local orgId = IdentityOffice.AgencyOrg(agency)
    if type(orgId) ~= 'string' then
        return false, 'orphan_office'
    end
    local org, orgError = IdentityOrg.GetOrg(orgId)
    if orgError then
        return false, orgError
    end
    if type(org) ~= 'table' or org.status ~= 'active' then
        return false, 'orphan_office'
    end
    local member, memberError = IdentityOrg.GetMemberRow(citizenid, orgId)
    if memberError then
        return false, memberError
    end
    if type(member) ~= 'table' or member.status ~= 'active' then
        return false, 'orphan_office'
    end
    return true, nil
end

---agency 型 org 的成员桥：appoint/reinstate 时确保 active 成员行。
---@param citizenid string
---@param agency string
---@param rankName string
---@return boolean ok, string|nil err
local function ensureAgencyMember(citizenid, agency, rankName)
    local definition = agencyDefinition(agency)
    if not definition or definition.org_type ~= 'agency' then
        return true, nil
    end
    if type(IdentityOrg) ~= 'table'
        or type(IdentityOrg.EnsureMember) ~= 'function' then
        return false, 'org_unavailable'
    end
    local _, err = IdentityOrg.EnsureMember(citizenid, definition.org, {
        status = 'active',
        post = 'officer',
        rank_name = rankName,
        is_primary = 0,
    }, 'office')
    if err then
        return false, err
    end
    return true, nil
end

---remove / expire 后把 agency 型成员行置 left（同一 agency 还有其他
---active/suspended office 时保留成员，避免新任期被旧任期带走）。
---@param office table
local function leaveAgencyMember(office)
    local definition = agencyDefinition(type(office) == 'table' and office.agency or nil)
    if not definition or definition.org_type ~= 'agency' then
        return
    end
    local other, err = Db.Single(SQL_SELECT_OTHER_AGENCY_OFFICE, {
        office.citizenid,
        office.agency,
        office.office_id,
    })
    if not err and type(other) == 'table' then
        return
    end
    if type(IdentityOrg) == 'table' and type(IdentityOrg.LeaveMember) == 'function' then
        IdentityOrg.LeaveMember(office.citizenid, definition.org)
    end
end

---Q5=A：法官任命时自动 suspend `bar`（法官 × 律师冲突矩阵）。
---没有 bar 行 / 已 suspended / revoked / expired 都视为「没有 active bar」，
---不阻塞任命；active 但 suspend 失败（DB 错误/并发冲突）→ fail-closed。
---不写 office 自己的审计：资质 suspend 已由 qualification.lua 写一条
---`identity.qualification.suspend`（issuer='office:conflict'）。
---@param citizenid string
---@param agency string
---@return boolean ok, string|nil err
local function suspendBarForCourt(citizenid, agency)
    if agency ~= 'court' then
        return true, nil
    end
    if type(IdentityQualification) ~= 'table'
        or type(IdentityQualification.Suspend) ~= 'function' then
        -- 拿不到资质写路径时不放行：任命法官却无法确认 bar 冲突，等于留孤儿权力。
        return false, 'conflict'
    end
    local ok, detail = IdentityQualification.Suspend(
        citizenid, 'bar', 'office:conflict', 'judge/bar conflict')
    if ok then
        return true, nil
    end
    if detail == 'no_row' or detail == 'already_suspended'
        or detail == 'revoked' or detail == 'expired' then
        return true, nil
    end
    return false, 'conflict'
end

---任命：none → active。ref 幂等（同目标重复返回 duplicate）；
---必须绑定 agency org（LSPD 由 job 镜像，LSSD/FIB 由本文件写成员行）。
---@return boolean ok, string detail, number|nil officeId
function IdentityOffice.Appoint(citizenid, agency, rankName, issuer, ref,
                                jurisdiction, expiresAt, evidenceRef)
    if not validCitizenId(citizenid) then
        return false, 'bad_citizenid'
    end
    local definition = agencyDefinition(agency)
    if not definition then
        return false, 'unknown_agency'
    end
    local canonicalRank = IdentityCore.CanonicalRankName(agency, rankName)
    if canonicalRank == nil then
        return false, 'unknown_rank'
    end
    rankName = canonicalRank

    local resolvedJurisdiction = jurisdiction
    if resolvedJurisdiction == nil then
        resolvedJurisdiction = definition.default_jurisdiction
    end
    if type(resolvedJurisdiction) ~= 'string'
        or not containsValue(definition.jurisdictions, resolvedJurisdiction) then
        return false, 'bad_jurisdiction'
    end

    local normalizedIssuer = normalizeText(issuer, 64)
    if not normalizedIssuer then
        return false, 'missing_issuer'
    end

    local normalizedRef = IdentityOffice.NormalizeRef(ref) or nextRef(citizenid)
    local normalizedExpires = normalizeExpires(expiresAt)
    if normalizedExpires == nil then
        return false, 'bad_expires'
    end
    local normalizedEvidence = normalizeText(evidenceRef, 128) or ''

    local existing, refError = Db.Single(SQL_SELECT_BY_REF, { normalizedRef })
    if refError then
        return false, refError
    end
    if type(existing) == 'table' then
        if existing.citizenid == citizenid and existing.agency == agency then
            return false, 'duplicate'
        end
        return false, 'ref_conflict'
    end

    local branchRow, branchError = Db.Single(SQL_SELECT_BRANCH, {
        citizenid, definition.branch,
    })
    if branchError then
        return false, branchError
    end
    if type(branchRow) == 'table' then
        if branchRow.status == 'active' then
            return false, 'already_active'
        end
        return false, 'use_reinstate'
    end

    local orgReady, orgErr = ensureAgencyOrg(agency)
    if not orgReady then
        return false, orgErr or 'org_unavailable'
    end
    local memberReady, memberErr = ensureAgencyMember(citizenid, agency, rankName)
    if not memberReady then
        return false, memberErr or 'org_unavailable'
    end
    local bound, bindErr = checkBinding(citizenid, agency)
    if not bound then
        return false, bindErr or 'orphan_office'
    end

    -- Q5=A：所有前置检查都过了才 suspend bar；失败则拒绝任命（不 Insert）。
    -- suspend 成功但 Insert 失败时不自动 reinstate（Q5：免职/失败后由发证机关手工恢复）。
    local conflictOk, conflictErr = suspendBarForCourt(citizenid, agency)
    if not conflictOk then
        return false, conflictErr or 'conflict'
    end

    local officeId, insertError = Db.Insert(SQL_INSERT, {
        normalizedRef,
        citizenid,
        definition.branch,
        agency,
        rankName,
        resolvedJurisdiction,
        normalizedIssuer,
        normalizedExpires,
        normalizedEvidence,
    })
    if not officeId then
        if type(insertError) == 'string'
            and (insertError:find('uplicate') or insertError:find('1062')) then
            return false, 'conflict'
        end
        return false, insertError or 'db_error'
    end

    writeAudit({
        office_id = officeId,
        ref = normalizedRef,
        agency = agency,
        rank_name = rankName,
        jurisdiction = resolvedJurisdiction,
    }, 'appoint', false, 'active')
    refreshCitizen(citizenid)
    return true, 'active', officeId
end

---suspend / reinstate / remove / expire 的统一入口。
---@param officeId number|string
---@param action string
---@param issuer string
---@param reason string
---@param opts table|nil { ref, expires_at, evidence_ref }
---@return boolean ok, string detail
local function changeStatus(officeId, action, issuer, reason, opts)
    opts = type(opts) == 'table' and opts or {}
    local normalizedAction = type(action) == 'string' and action:lower() or ''
    if not IdentityOffice.ACTIONS[normalizedAction] then
        return false, 'unknown_action'
    end
    local id = tonumber(officeId)
    if not id then
        return false, 'bad_office_id'
    end

    local row, readError = Db.Single(SQL_SELECT_BY_ID, { id })
    if readError then
        return false, readError
    end
    if type(row) ~= 'table' then
        return false, 'no_row'
    end

    local effective = IdentityOffice.EffectiveStatus(row, os.time())
    local plan = IdentityOffice.PlanTransition(
        { status = effective, ref = row.ref, expires_at = row.expires_at },
        normalizedAction,
        {
            issuer = normalizeText(issuer, 64) or '',
            reason = normalizeText(reason, 255) or '',
            ref = opts.ref,
            now = os.time(),
        })
    if plan.action == 'reject' then
        return false, plan.reason or 'invalid_transition'
    end
    if plan.action == 'noop' then
        return false, plan.reason or 'noop'
    end

    if normalizedAction == 'reinstate' then
        local orgReady, orgErr = ensureAgencyOrg(row.agency)
        if not orgReady then
            return false, orgErr or 'org_unavailable'
        end
        local memberReady, memberErr = ensureAgencyMember(
            row.citizenid, row.agency, row.rank_name)
        if not memberReady then
            return false, memberErr or 'org_unavailable'
        end
        local bound, bindErr = checkBinding(row.citizenid, row.agency)
        if not bound then
            return false, bindErr or 'orphan_office'
        end
    end

    local affected, updateError
    if normalizedAction == 'suspend' then
        affected, updateError = Db.Update(SQL_SUSPEND, {
            normalizeText(reason, 255) or normalizedAction, id,
        })
    elseif normalizedAction == 'reinstate' then
        local normalizedExpires = normalizeExpires(opts.expires_at)
        if normalizedExpires == nil then
            return false, 'bad_expires'
        end
        affected, updateError = Db.Update(SQL_REINSTATE, {
            IdentityOffice.NormalizeRef(opts.ref),
            normalizeText(opts.evidence_ref, 128) or '',
            normalizedExpires,
            id,
        })
    elseif normalizedAction == 'remove' then
        affected, updateError = Db.Update(SQL_REMOVE, {
            normalizeText(reason, 255) or normalizedAction, id,
        })
    else
        affected, updateError = Db.Update(SQL_EXPIRE_ONE, { id })
    end
    if updateError then
        return false, updateError
    end
    if (tonumber(affected) or 0) == 0 then
        return false, 'conflict'
    end

    if normalizedAction == 'remove' or normalizedAction == 'expire' then
        leaveAgencyMember(row)
    end

    writeAudit(row, normalizedAction, effective, plan.to)
    refreshCitizen(row.citizenid)
    return true, plan.to
end

---暂停 office（active → suspended）。需要操作者与理由。
---@return boolean ok, string detail
function IdentityOffice.Suspend(officeId, issuer, reason)
    return changeStatus(officeId, 'suspend', issuer, reason)
end

---恢复 office（suspended → active）。必须新 ref + 操作者 + 理由。
---@return boolean ok, string detail
function IdentityOffice.Reinstate(officeId, issuer, reason, ref, expiresAt, evidenceRef)
    return changeStatus(officeId, 'reinstate', issuer, reason, {
        ref = ref,
        expires_at = expiresAt,
        evidence_ref = evidenceRef,
    })
end

---免职（active/suspended → removed，不可逆）。需要操作者与理由。
---@return boolean ok, string detail
function IdentityOffice.Remove(officeId, issuer, reason)
    return changeStatus(officeId, 'remove', issuer, reason)
end

---读时过期的有效 office 行（只返回 active/suspended 且未到期）。
---@param citizenid string
---@return table|nil row, string|nil err
function IdentityOffice.GetEffective(citizenid)
    if not validCitizenId(citizenid) then
        return nil, nil
    end
    return Db.Single(SQL_SELECT_EFFECTIVE, { citizenid })
end

---读一条 office 行（不判读时过期）。命令/排障用。
---@param officeId number|string
---@return table|nil row, string|nil err
function IdentityOffice.GetById(officeId)
    local id = tonumber(officeId)
    if not id then return nil, nil end
    return Db.Single(SQL_SELECT_BY_ID, { id })
end

---按 citizenid 或 source 读 office：在线优先返回投影，离线回退 DB。
---@param target number|string
---@return table|nil office
function IdentityOffice.Get(target)
    local citizenid = nil
    local player = nil
    if type(target) == 'string' then
        citizenid = target
        pcall(function()
            local QBCore = exports['qb-core']:GetCoreObject()
            player = QBCore.Functions.GetPlayerByCitizenId(target)
        end)
    elseif type(target) == 'number' then
        pcall(function()
            local QBCore = exports['qb-core']:GetCoreObject()
            player = QBCore.Functions.GetPlayer(target)
        end)
        if player and type(player.PlayerData) == 'table' then
            citizenid = player.PlayerData.citizenid
        end
    end
    if not validCitizenId(citizenid) then
        return nil
    end
    if player and type(player.PlayerData) == 'table'
        and type(player.PlayerData.metadata) == 'table'
        and type(player.PlayerData.metadata.identity) == 'table'
        and type(player.PlayerData.metadata.identity.office) == 'table' then
        return player.PlayerData.metadata.identity.office
    end
    local row = IdentityOffice.GetEffective(citizenid)
    return row
end

---一个玩家的全部 office（含历史行，status 已按读时判定）。
---@param citizenid string
---@return table[] rows, string|nil err
function IdentityOffice.List(citizenid)
    if not validCitizenId(citizenid) then
        return {}, nil
    end
    local rows, err = Db.Query(SQL_SELECT_LIST, { citizenid })
    if not rows then
        return {}, err
    end
    for _, row in ipairs(rows) do
        row.stored_status = row.stored_status or row.status
    end
    return rows, nil
end

---每日对账：把到期的 active/suspended office 落 expired，成员行走 left，
---每个 office 写一条审计。返回落库条数。
---@return number|nil expired, string|nil err
function IdentityOffice.ExpireDue()
    local rows, selectError = Db.Query(SQL_SELECT_DUE, {})
    if not rows then
        return nil, selectError
    end

    local count = 0
    for _, row in ipairs(rows) do
        local affected, updateError = Db.Update(SQL_EXPIRE_ONE, { row.office_id })
        if updateError then
            return nil, updateError
        end
        if (tonumber(affected) or 0) > 0 then
            count = count + 1
            leaveAgencyMember(row)
            writeAudit(row, 'expire', row.status, 'expired')
            refreshCitizen(row.citizenid)
        end
    end
    return count, nil
end

---成员行变化后的 office 级联：org 非 active 或成员非 active 时 suspend。
---org_member 恢复不会自动恢复 office（必须显式 reinstate）。
---@param citizenid string
---@return number suspended, string|nil err
function IdentityOffice.ReconcileMembership(citizenid)
    if not validCitizenId(citizenid) then
        return 0, nil
    end
    local rows, queryError = Db.Query(SQL_SELECT_ACTIVE_FOR_RECONCILE, { citizenid })
    if not rows then
        return 0, queryError
    end

    local suspended = 0
    for _, row in ipairs(rows) do
        if agencyDefinition(row.agency) then
            local bound = checkBinding(citizenid, row.agency)
            if not bound then
                local ok = IdentityOffice.Suspend(
                    row.office_id, 'system:cascade', 'org_member_inactive')
                if ok then suspended = suspended + 1 end
            end
        end
    end
    return suspended, nil
end

-- ==============================================================
-- duty 缓存（Q4=A）
-- ==============================================================

---custom-police 在写 police_units 后推送；只更新缓存，不写 DB。
---@param citizenid string
---@param onDuty boolean
---@return boolean ok, string|nil err
function IdentityOffice.SetDuty(citizenid, onDuty)
    if not validCitizenId(citizenid) then
        return false, 'bad_citizenid'
    end
    if type(onDuty) ~= 'boolean' then
        return false, 'bad_duty'
    end
    dutyCache[citizenid] = onDuty
    return true, nil
end

---返回缓存里的 duty；nil = 没有 police_units 行（回退 job.onduty）。
---@param citizenid string
---@return boolean|nil
function IdentityOffice.GetDuty(citizenid)
    if type(citizenid) ~= 'string' then return nil end
    return dutyCache[citizenid]
end

---启动时从 police_units 建缓存（police_units.status ~= 'off_duty' 即上班）。
---@return number|nil loaded, string|nil err
function IdentityOffice.LoadDutyCache()
    local rows, queryError = Db.Query(SQL_SELECT_UNITS, {})
    if not rows then
        return nil, queryError
    end
    local loaded = 0
    for _, row in ipairs(rows) do
        if type(row) == 'table' and type(row.citizenid) == 'string' then
            dutyCache[row.citizenid] = row.status ~= 'off_duty'
            loaded = loaded + 1
        end
    end
    return loaded, nil
end

---测试/排障用：当前缓存人数。
---@return number
function IdentityOffice.DutyCacheSize()
    local count = 0
    for _ in pairs(dutyCache) do count = count + 1 end
    return count
end

-- ==============================================================
-- 启动回填（Q3=A）
-- ==============================================================

---独立回填 agency org（LSSD/FIB）。不碰 Config.Orgs / 25 条种子契约。
---@return table summary, string|nil err
function IdentityOffice.BackfillAgencies()
    local summary = { seeded = 0, failed = 0 }
    local firstError = nil
    if type(Config) ~= 'table' or type(Config.Agencies) ~= 'table' then
        return summary, nil
    end
    for agency, definition in pairs(Config.Agencies) do
        if type(definition) == 'table' and definition.org_type == 'agency' then
            local _, err = IdentityOrg.UpsertSeed({
                org_id = definition.org or agency,
                label = definition.label or agency,
                type = 'agency',
                status = 'active',
            })
            if err then
                summary.failed = summary.failed + 1
                firstError = firstError or err
            else
                summary.seeded = summary.seeded + 1
            end
        end
    end
    return summary, firstError
end

---启动幂等回填：job='police' 的现役角色 → LSPD active office。
---按 ref `s6:backfill:<cid>` 是否已存在跳过；**不按「没有 active office」判断**
---（否则被 remove 的 office 会在重启后复活）。rank 按 job grade 0–4 映射。
---@param reason string 'startup'|'command'
---@return table summary, string|nil err
function IdentityOffice.BackfillOffices(reason)
    local pageSize = tonumber(Config and Config.BackfillPageSize) or PAGE_SIZE_FALLBACK
    local summary = {
        scanned = 0,
        candidates = 0,
        appointed = 0,
        skipped = 0,
        failed = 0,
        reason = reason or 'startup',
    }
    local firstError = nil

    local seen = {}
    local existing, refError = Db.Query(
        'SELECT `ref` FROM `identity_office` WHERE `ref` LIKE ? LIMIT 10000',
        { 's6:backfill:%' })
    if existing then
        for _, row in ipairs(existing) do
            if type(row) == 'table' and type(row.ref) == 'string' then
                seen[row.ref] = true
            end
        end
    elseif refError then
        return nil, refError
    end

    local offset = 0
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
            local job = decodeJson(row.job)
            local citizenid = row.citizenid
            if type(job) == 'table' and job.name == 'police'
                and type(citizenid) == 'string' and citizenid ~= '' then
                summary.candidates = summary.candidates + 1
                local grade = tonumber(type(job.grade) == 'table' and job.grade.level or job.grade) or 0
                if grade < 0 then grade = 0 end
                if grade > 4 then grade = 4 end
                local rankName = IdentityCore.RankName('lspd', grade) or 'Recruit'
                local ref = 's6:backfill:' .. citizenid
                if seen[ref] then
                    summary.skipped = summary.skipped + 1
                else
                    local ok, detail = IdentityOffice.Appoint(
                        citizenid, 'lspd', rankName, 'migration:s6', ref,
                        'city', nil, 's6:backfill')
                    seen[ref] = true
                    if ok then
                        summary.appointed = summary.appointed + 1
                    elseif detail == 'duplicate' or detail == 'already_active'
                        or detail == 'use_reinstate' or detail == 'ref_conflict' then
                        summary.skipped = summary.skipped + 1
                    else
                        summary.failed = summary.failed + 1
                        firstError = firstError or detail
                    end
                end
            end
        end

        offset = offset + #rows
        if #rows < pageSize then break end
    end

    return summary, firstError
end

---S7（Q1=A）启动幂等回填：`job=judge` → court office、`job=mayor` → city office。
---按 ref `s7:backfill:<cid>` 是否存在跳过（不按「没有 active office」判断，
---否则被 remove 的 office 会在重启后复活）。rank 按 job grade 映射：
---  * court ladder 0–4（grade 2 = Magistrate）；
---  * city ladder 0–2（grade 2 = Mayor）。
---@param reason string 'startup'|'command'
---@return table summary, string|nil err
function IdentityOffice.BackfillCivilOffices(reason)
    local pageSize = tonumber(Config and Config.BackfillPageSize) or PAGE_SIZE_FALLBACK
    local summary = {
        scanned = 0,
        candidates = 0,
        appointed = 0,
        skipped = 0,
        failed = 0,
        reason = reason or 'startup',
    }
    local firstError = nil

    -- job 名 → 法律/行政分支的起点。只有这两类 job 会被回填。
    local targets = {
        judge = {
            agency = 'court',
            jurisdiction = 'state',
            maxGrade = 4,
            issuer = 'migration:s7',
            evidence = 's7:backfill:judge',
        },
        mayor = {
            agency = 'city',
            jurisdiction = 'city',
            maxGrade = 4,
            issuer = 'migration:s7',
            evidence = 's7:backfill:mayor',
        },
    }

    local seen = {}
    local existing, refError = Db.Query(
        'SELECT `ref` FROM `identity_office` WHERE `ref` LIKE ? LIMIT 10000',
        { 's7:backfill:%' })
    if existing then
        for _, row in ipairs(existing) do
            if type(row) == 'table' and type(row.ref) == 'string' then
                seen[row.ref] = true
            end
        end
    elseif refError then
        return nil, refError
    end

    local offset = 0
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
            local job = decodeJson(row.job)
            local citizenid = row.citizenid
            local target = type(job) == 'table' and targets[job.name] or nil
            if target and validCitizenId(citizenid) then
                summary.candidates = summary.candidates + 1
                local grade = tonumber(type(job.grade) == 'table' and job.grade.level or job.grade) or 0
                if grade < 0 then grade = 0 end
                if grade > target.maxGrade then grade = target.maxGrade end
                local rankName = IdentityCore.RankName(target.agency, grade)
                    or IdentityCore.RankName(target.agency, 0)
                local ref = 's7:backfill:' .. citizenid
                if seen[ref] then
                    summary.skipped = summary.skipped + 1
                else
                    local ok, detail = IdentityOffice.Appoint(
                        citizenid, target.agency, rankName, target.issuer, ref,
                        target.jurisdiction, nil, target.evidence)
                    seen[ref] = true
                    if ok then
                        summary.appointed = summary.appointed + 1
                    elseif detail == 'duplicate' or detail == 'already_active'
                        or detail == 'use_reinstate' or detail == 'ref_conflict' then
                        summary.skipped = summary.skipped + 1
                    else
                        summary.failed = summary.failed + 1
                        firstError = firstError or detail
                    end
                end
            end
        end

        offset = offset + #rows
        if #rows < pageSize then break end
    end

    return summary, firstError
end
