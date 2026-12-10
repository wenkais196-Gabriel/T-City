-- server/main.lua — S1 回填 / 登录补全 / 投影入口 + S2 影子模式接线
--
-- 行为不变量：S2 不切换任何判定。identity_authority_mode 默认 shadow：
-- 旧判定继续决定结果，影子探针只并行计算并写差异审计。
-- off = 探针完全不跑；enforce 在 S2 未实现，只打 warning 并按 shadow 运行。
--
-- 回填口径（D9）：只从 metadata.cert_status / metadata.licences 生成 qualification；
-- identity_office 保持 0 行（D8），job/gang → office 留给 S6。
-- 对账口径（D10）：登录时只对账 qualification，差异写 authority_audit，只记录不修正。

IdentityMain = IdentityMain or {}

local mode = GetConvar('identity_authority_mode', 'shadow')
if mode == 'enforce' then
    print('[core-identity] identity_authority_mode=enforce 在 S2 未实现，按 shadow 运行（不改变任何判定）')
    mode = 'shadow'
elseif mode ~= 'off' and mode ~= 'shadow' then
    print(('[core-identity] identity_authority_mode=%s 未知，按 off 运行'):format(
        tostring(mode)))
    mode = 'off'
end
IdentityMain.mode = mode
IdentityShadow.SetMode(mode)

local PAGE_SIZE_FALLBACK = 500

local QBCore = exports['qb-core']:GetCoreObject()

local SQL_SELECT_PLAYERS = [[
SELECT `citizenid`, `job`, `gang`, `metadata`
FROM `players`
ORDER BY `citizenid`
LIMIT ? OFFSET ?
]]

local SQL_INSERT_QUAL = [[
INSERT IGNORE INTO `identity_qualification`
    (`ref`, `citizenid`, `qual_id`, `kind`, `status`, `issuer`,
     `issued_at`, `evidence_ref`, `grandfathered`)
VALUES (?, ?, ?, ?, ?, ?, NOW(), ?, ?)
]]

local SQL_SELECT_QUALS = [[
SELECT `qual_id`, `kind`, `status`, `level`, `expires_at`, `grandfathered`
FROM `identity_qualification`
WHERE `citizenid` = ?
ORDER BY `qual_id`
]]

local SQL_BACKFILL_AUDIT = [[
INSERT INTO `authority_audit` (`ref`, `verb`, `decision`, `reason`, `context_json`)
VALUES (?, 'identity.backfill', 'info', ?, ?)
ON DUPLICATE KEY UPDATE
    `context_json` = VALUES(`context_json`),
    `reason` = VALUES(`reason`)
]]

---metadata 列在不同驱动下可能是 JSON 字符串，也可能已被解码成表。
---@param value any
---@return table|nil
local function decodeMetadata(value)
    if type(value) == 'table' then
        return value
    end
    if type(value) ~= 'string' or value == '' then
        return nil
    end
    local ok, decoded = pcall(json.decode, value)
    if not ok or type(decoded) ~= 'table' then
        return nil
    end
    return decoded
end

---幂等写入一条 legacy 资质：唯一键 (citizenid, qual_id) 与 ref 共同兜底。
---@param citizenid string
---@param row table
---@return number affected, string|nil err
local function insertQualification(citizenid, row)
    local ref = IdentityCore.AuditRef('qual', citizenid, row.qual_id, 'legacy')
    local affected, err = Db.Update(SQL_INSERT_QUAL, {
        ref,
        citizenid,
        row.qual_id,
        row.kind,
        row.status,
        'migration:v4.10',
        row.evidence_ref,
        row.grandfathered or 0,
    })
    if err then
        return 0, err
    end
    return affected or 0, nil
end

---@param citizenid string
---@return table|nil rows, string|nil err
local function fetchQualifications(citizenid)
    local rows, err = Db.Query(SQL_SELECT_QUALS, { citizenid })
    if not rows then
        return nil, err
    end
    return rows, nil
end

---登录/重连时补资质行、写投影、记录对账差异。
---@param player table QBCore player object
---@return table|nil summary, string|nil err
function IdentityMain.EnsurePlayer(player)
    if type(player) ~= 'table' or type(player.PlayerData) ~= 'table' then
        return nil, 'no_player'
    end

    local citizenid = player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then
        return nil, 'no_citizenid'
    end

    local legacyRows = IdentityCore.MapLegacyCertificates(player.PlayerData.metadata)
    local inserted = 0
    for _, row in ipairs(legacyRows) do
        local affected = insertQualification(citizenid, row)
        if affected > 0 then
            inserted = inserted + 1
        end
    end

    local dbRows, err = fetchQualifications(citizenid)
    if not dbRows then
        print(('[core-identity] 读取资质失败（cid 尾号 %s）：%s'):format(
            citizenid:sub(-4), tostring(err)))
        return nil, err
    end

    -- S3：先跟随 job/gang 镜像成员行，再把 active 组织写进 metadata.identity.orgs。
    -- 成员同步失败不阻塞 S1 的资质投影：迁移没跑时仍保留旧行为。
    local orgSummary, orgError = IdentityOrg.SyncFromPlayer(player)

    -- S6：job/gang 变化可能让 office 的 agency 成员行变 left；级联 suspend，
    -- 但恢复必须显式 reinstate（不在这里自动恢复）。
    if type(IdentityOffice) == 'table'
        and type(IdentityOffice.ReconcileMembership) == 'function' then
        pcall(IdentityOffice.ReconcileMembership, citizenid)
    end

    local memberships = IdentityOrg.ListMemberships(citizenid) or {}
    local office = nil
    if type(IdentityOffice) == 'table'
        and type(IdentityOffice.GetEffective) == 'function' then
        office = IdentityOffice.GetEffective(citizenid)
    end

    local applied, applyError = IdentityProjection.Apply(player, dbRows, memberships, office)
    if not applied then
        print(('[core-identity] 投影写入失败（cid 尾号 %s）：%s'):format(
            citizenid:sub(-4), tostring(applyError)))
    end
    local diffs, audited = IdentityReconcile.Compare(citizenid, legacyRows, dbRows)

    return {
        inserted = inserted,
        qualifications = #dbRows,
        diffs = #diffs,
        audited = audited,
        orgs = #memberships,
        org_sync = orgSummary,
        org_error = orgError,
    }
end

---job/gang 事件后刷新组织投影：跨资源的 PlayerData 是快照，不能只改 orgs，
---必须从 DB 重读资质并整表重写（否则会把 quals/version 覆盖掉）。
---@param player table QBCore player object
---@param memberships table[]|nil
---@return boolean
function IdentityMain.ApplyOrgProjection(player, memberships)
    if type(player) ~= 'table' or type(player.PlayerData) ~= 'table' then
        return false
    end
    local citizenid = player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then
        return false
    end
    local qualifications = {}
    if type(IdentityQualification) == 'table'
        and type(IdentityQualification.List) == 'function' then
        qualifications = IdentityQualification.List(citizenid) or {}
    end
    local office = nil
    if type(IdentityOffice) == 'table'
        and type(IdentityOffice.GetEffective) == 'function' then
        office = IdentityOffice.GetEffective(citizenid)
    end
    return IdentityProjection.Apply(player, qualifications, memberships, office)
end

---刷新在线玩家的完整投影（资质 + 组织）。资质写入后的唯一刷新入口。
---@param player table
---@return boolean
function IdentityMain.RefreshProjection(player)
    if type(player) ~= 'table' or type(player.PlayerData) ~= 'table' then
        return false
    end
    local citizenid = player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then
        return false
    end

    local qualifications = nil
    if type(IdentityQualification) == 'table'
        and type(IdentityQualification.List) == 'function' then
        qualifications = IdentityQualification.List(citizenid)
    end
    local memberships = IdentityOrg.ListMemberships(citizenid) or {}
    local office = nil
    if type(IdentityOffice) == 'table'
        and type(IdentityOffice.GetEffective) == 'function' then
        office = IdentityOffice.GetEffective(citizenid)
    end
    return IdentityProjection.Apply(player, qualifications or {}, memberships, office)
end

local backfillRunning = false

---全量回填（启动一次；命令可重跑）。分页读 players，禁止 SELECT *。
---@param reason string 'startup'|'command'
---@return table|nil summary, string|nil err
function IdentityMain.RunBackfill(reason)
    if backfillRunning then
        return nil, 'already_running'
    end
    backfillRunning = true

    local pageSize = tonumber(Config and Config.BackfillPageSize) or PAGE_SIZE_FALLBACK
    local summary = {
        scanned = 0,
        characters_with_quals = 0,
        qualifications = 0,
        inserted = 0,
        failed = 0,
    }
    local offset = 0
    local queryError = nil

    while true do
        local rows, err = Db.Query(SQL_SELECT_PLAYERS, { pageSize, offset })
        if not rows then
            queryError = err or 'query_failed'
            summary.failed = summary.failed + 1
            break
        end
        if #rows == 0 then
            break
        end

        for _, row in ipairs(rows) do
            summary.scanned = summary.scanned + 1
            local legacyRows = IdentityCore.MapLegacyCertificates(
                decodeMetadata(row.metadata))
            if #legacyRows > 0 then
                summary.characters_with_quals = summary.characters_with_quals + 1
            end
            for _, qual in ipairs(legacyRows) do
                summary.qualifications = summary.qualifications + 1
                local affected, insertError = insertQualification(row.citizenid, qual)
                if insertError then
                    summary.failed = summary.failed + 1
                elseif affected > 0 then
                    summary.inserted = summary.inserted + 1
                end
            end
        end

        offset = offset + #rows
        if #rows < pageSize then
            break
        end
    end

    -- context_json 只放计数：citizenid / 姓名 / 车牌都不进审计上下文。
    local _, auditError = Db.Update(SQL_BACKFILL_AUDIT, {
        'backfill:v4.10',
        tostring(reason or 'startup'),
        json.encode(summary),
    })
    backfillRunning = false

    return summary, queryError or auditError
end

---只读身份投影：优先返回 PlayerData.metadata.identity；未投影时用 legacy 现算（不写库）。
---@param source number
---@return table|nil
local function getIdentity(source)
    local player = QBCore.Functions.GetPlayer(source)
    if not player or type(player.PlayerData) ~= 'table' then
        return nil
    end
    local metadata = player.PlayerData.metadata
    if type(metadata) == 'table' and type(metadata.identity) == 'table' then
        return metadata.identity
    end
    local legacyRows = IdentityCore.MapLegacyCertificates(metadata)
    return IdentityCore.BuildProjection(player.PlayerData.job, legacyRows)
end

---S5：跨资源门禁入口。actor 从 qb-core 的 PlayerData + identity 投影现场解析，
---不信任调用方传来的身份字段（服务端权威）。
---@param source number
---@param verb string
---@param target table|nil
---@param ctx table|nil
---@return string decision, string|nil reason
local function can(source, verb, target, ctx)
    local player = QBCore.Functions.GetPlayer(tonumber(source) or 0)
    if not player or type(player.PlayerData) ~= 'table' then
        return 'deny', 'no_player'
    end
    local metadata = type(player.PlayerData.metadata) == 'table'
        and player.PlayerData.metadata or {}
    local citizenid = player.PlayerData.citizenid
    -- Q4=A：duty 优先 police_units 缓存，查不到才回退 job.onduty；这里是
    -- 同步 export，不能在游戏线程 await DB。缓存由启动加载 + SetDuty 推送维护。
    local dutyOverride = nil
    if type(IdentityOffice) == 'table'
        and type(IdentityOffice.GetDuty) == 'function' then
        dutyOverride = IdentityOffice.GetDuty(citizenid)
    end
    local actor = IdentityCore.ResolveActor(
        player.PlayerData, metadata.identity, dutyOverride)
    return IdentityCore.Can(actor, verb, target, ctx, Config.Policy)
end

if Bus and Bus.RegisterService then
    Bus.RegisterService('identity', {
        Get = getIdentity,
        Mode = function() return mode end,
        Shadow = IdentityShadow.Check,
        -- S5：技能门禁与日配额。Consume 是唯一写路径；调用方只 pcall + fail closed。
        Can = can,
        SkillUsage = IdentitySkill.Usage,
        SkillConsume = IdentitySkill.Consume,
        -- S3：读者（custom-storage / custom-industry）先调这个；未命中再回退 legacy。
        GetOrgMembership = IdentityOrg.GetMembership,
        ListMemberships = IdentityOrg.ListMemberships,
        SyncMember = IdentityOrg.SyncMember,
        -- S4b：资质的唯一写入路径。target 可以是 source（number）或 citizenid。
        GetQualification = IdentityQualification.Get,
        ListQualifications = IdentityQualification.List,
        GrantQualification = IdentityQualification.Grant,
        SuspendQualification = IdentityQualification.Suspend,
        RevokeQualification = IdentityQualification.Revoke,
        ReinstateQualification = IdentityQualification.Reinstate,
        -- S6：office 生命周期与 duty 缓存。SetDuty 由 custom-police 在写
        -- police_units 后推送；其余是任命机关的写路径 + 只读查询。
        SetDuty = IdentityOffice.SetDuty,
        GetOffice = IdentityOffice.Get,
        ListOffices = IdentityOffice.List,
        AppointOffice = IdentityOffice.Appoint,
        SuspendOffice = IdentityOffice.Suspend,
        ReinstateOffice = IdentityOffice.Reinstate,
        RemoveOffice = IdentityOffice.Remove,
        -- S7：法律动作审计的唯一写入口。custom-justice 不能直接写 authority_audit
        -- （FIT-02）；判决/辩护通过这个 Bus 方法落 owner 审计。
        RecordLegalAction = IdentityLegal.RecordAction,
        -- S9b：航校（custom-flight-school）的会话入口。判定只信服务端采样；
        -- 这 4 个方法是跨资源边界，Start 会再校验 source 与 citizenid 一致。
        ExamStart = IdentityExam.Start,
        ExamCheckpoint = IdentityExam.Checkpoint,
        ExamAbort = IdentityExam.Abort,
        ExamGet = IdentityExam.Get,
    })
end

AddEventHandler('QBCore:Server:PlayerLoaded', function(player)
    IdentityMain.EnsurePlayer(player)
end)

---资源重启/晚启动时的补偿：客户端自动重连可能早于本资源注册 PlayerLoaded，
---导致在线玩家的 metadata.identity 一直是空的（S4b 真机取证发现）。
---`onResourceStart` 在脚本注册 handler 之前就可能已经触发，所以这里用启动线程
---等 3 秒后对已在线玩家补跑一次 EnsurePlayer；幂等，不会重复写行。
CreateThread(function()
    Wait(3000)
    local players = QBCore.Functions.GetQBPlayers()
    if type(players) ~= 'table' then return end
    local count = 0
    for _, player in pairs(players) do
        if type(player) == 'table' and type(player.PlayerData) == 'table' then
            count = count + 1
            local summary, err = IdentityMain.EnsurePlayer(player)
            if not summary then
                print(('[core-identity] 启动补偿失败（cid 尾号 %s）：%s'):format(
                    tostring(player.PlayerData.citizenid):sub(-4), tostring(err)))
            end
        end
    end
    print(('[core-identity] 启动补偿：在线 %d 人'):format(count))
end)

local mirrorErrorAt = 0

---job/gang 事件 → 成员行镜像。只跟随 qb-core 的写入，不接管 SetJob/SetGang。
---@param source number
local function mirrorMembership(source)
    local player = QBCore.Functions.GetPlayer(source)
    if not player then return end

    local summary, err = IdentityOrg.SyncFromPlayer(player)
    if not summary then
        local now = os.time()
        if now - mirrorErrorAt > 60 then
            mirrorErrorAt = now
            print(('[core-identity] 成员镜像失败（source %s）：%s'):format(
                tostring(source), tostring(err)))
        end
        return
    end

    if type(IdentityOffice) == 'table'
        and type(IdentityOffice.ReconcileMembership) == 'function'
        and type(player.PlayerData) == 'table' then
        pcall(IdentityOffice.ReconcileMembership, player.PlayerData.citizenid)
    end
    IdentityMain.RefreshProjection(player)
end

AddEventHandler('QBCore:Server:OnJobUpdate', function(source)
    mirrorMembership(source)
end)

AddEventHandler('QBCore:Server:OnGangUpdate', function(source)
    mirrorMembership(source)
end)

---过期对账：只落库 + 刷在线投影；失败只打一行，不阻塞启动。
---S6 起同时把到期的 office 落 expired（成员行走 left）。
---@param reason string
local function runExpireSweep(reason)
    local expired, expireError = IdentityReconcile.ExpireQualifications()
    if expired == nil then
        print(('[core-identity] 过期对账未执行（%s）：%s'):format(
            tostring(reason), tostring(expireError)))
    elseif expired > 0 then
        print(('[core-identity] 过期对账（%s）：%d 条资质落 expired'):format(
            tostring(reason), expired))
    end

    if type(IdentityOffice) == 'table'
        and type(IdentityOffice.ExpireDue) == 'function' then
        local offices, officeError = IdentityOffice.ExpireDue()
        if offices == nil then
            print(('[core-identity] office 过期对账未执行（%s）：%s'):format(
                tostring(reason), tostring(officeError)))
        elseif offices > 0 then
            print(('[core-identity] office 过期对账（%s）：%d 条落 expired'):format(
                tostring(reason), offices))
        end
    end
end

MySQL.ready(function()
    -- S3：先把组织种子写进 identity_org，再把每个角色的 job/gang 镜像成成员行。
    local orgSummary, orgError = IdentityOrg.BackfillOrgs()
    if orgSummary then
        print(('[core-identity] 组织种子：写入 %d，失败 %d%s'):format(
            orgSummary.seeded, orgSummary.failed,
            orgError and ('（首个错误：' .. tostring(orgError) .. '）') or ''))
    end

    local memberSummary, memberError = IdentityOrg.BackfillMembers()
    if memberSummary then
        print(('[core-identity] 成员回填：角色 %d，写入 %d，失败 %d%s'):format(
            memberSummary.scanned, memberSummary.members, memberSummary.failed,
            memberError and ('（首个错误：' .. tostring(memberError) .. '）') or ''))
    end

    -- S6：agency org 必须在 office 任命之前存在；office 回填必须在 org 成员
    -- 回填之后（LSPD 的绑定校验读 identity_org_member）。
    local agencySummary, agencyError = IdentityOffice.BackfillAgencies()
    print(('[core-identity] agency 种子：写入 %d，失败 %d%s'):format(
        agencySummary.seeded, agencySummary.failed,
        agencyError and ('（首个错误：' .. tostring(agencyError) .. '）') or ''))

    local officeSummary, officeError = IdentityOffice.BackfillOffices('startup')
    if officeSummary then
        print(('[core-identity] office 回填：角色 %d，police %d，新任命 %d，跳过 %d，失败 %d%s'):format(
            officeSummary.scanned, officeSummary.candidates, officeSummary.appointed,
            officeSummary.skipped, officeSummary.failed,
            officeError and ('（首个错误：' .. tostring(officeError) .. '）') or ''))
    else
        print(('[core-identity] office 回填未执行：%s'):format(tostring(officeError)))
    end

    -- S7：job=judge → court、job=mayor → city；同样必须在 org 成员回填之后。
    local civilSummary, civilError = IdentityOffice.BackfillCivilOffices('startup')
    if civilSummary then
        print(('[core-identity] 法律/行政 office 回填：角色 %d，候选 %d，新任命 %d，跳过 %d，失败 %d%s'):format(
            civilSummary.scanned, civilSummary.candidates, civilSummary.appointed,
            civilSummary.skipped, civilSummary.failed,
            civilError and ('（首个错误：' .. tostring(civilError) .. '）') or ''))
    else
        print(('[core-identity] 法律/行政 office 回填未执行：%s'):format(tostring(civilError)))
    end

    local dutyCount, dutyError = IdentityOffice.LoadDutyCache()
    if dutyCount then
        print(('[core-identity] duty 缓存：%d 条 police_units'):format(dutyCount))
    else
        print(('[core-identity] duty 缓存未加载：%s'):format(tostring(dutyError)))
    end

    local summary, err = IdentityMain.RunBackfill('startup')
    if summary then
        print(('[core-identity] 回填完成：角色 %d，资质 %d，新写入 %d，失败 %d'):format(
            summary.scanned, summary.qualifications, summary.inserted, summary.failed))
    else
        print(('[core-identity] 回填未执行：%s'):format(tostring(err)))
    end

    -- S5：现有 miner job 角色没有 mining 资质，上线即断档；启动回填一次。
    local skillSummary, skillError = IdentitySkill.BackfillMiners('startup')
    if skillSummary then
        print(('[core-identity] 采矿技能回填：角色 %d，授予 %d，跳过 %d，失败 %d%s'):format(
            skillSummary.scanned, skillSummary.granted, skillSummary.skipped,
            skillSummary.failed,
            skillError and ('（首个错误：' .. tostring(skillError) .. '）') or ''))
    else
        print(('[core-identity] 采矿技能回填未执行：%s'):format(tostring(skillError)))
    end

    -- 资源 restart 时对在线玩家补一次（启动序列保证 qb-core 已经加载）。
    for _, player in pairs(QBCore.Players or {}) do
        IdentityMain.EnsurePlayer(player)
    end

    -- S4b：启动先扫一次过期行，之后每日一次（不跑常驻高频计时器）。
    runExpireSweep('startup')
    CreateThread(function()
        while true do
            -- 常量表达式（86400000ms）让预算闸门能判定节奏，不算 unknown interval。
            Wait(24 * 60 * 60 * 1000)
            runExpireSweep('daily')
        end
    end)
end)
