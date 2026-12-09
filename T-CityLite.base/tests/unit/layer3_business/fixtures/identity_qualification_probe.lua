-- identity_qualification_probe.lua — S4b（#542）资质状态机 + DB 服务探针
--
-- 用法:
--   lua5.4 identity_qualification_probe.lua <core-identity 资源目录>
--
-- 做法：真加载 config.lua / server/identity.lua / server/qualification.lua。
-- 上半部分（纯函数）不需要桩；下半部分需要一个假 Db + MySQL 表 + qb-core export。
-- 假 Db 只实现本探针用到的 SQL 形状，验证的是 qualification.lua 的**决策与参数**，
-- 不是 MariaDB 的行为（真库幂等由 tools/dev/migrations_double_apply.py 验）。
--
-- 输出最后一行 JSON：{ ok, failed, results = [{ name, ok, detail }] }。

local RESOURCE = arg[1]
if not RESOURCE then
    error('用法: lua5.4 identity_qualification_probe.lua <core-identity 资源目录>')
end

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = {
        name = name,
        ok = ok and true or false,
        detail = tostring(detail or ''),
    }
end

local function loadSource(relative)
    local path = RESOURCE .. '/' .. relative
    local chunk, err = loadfile(path)
    assert(chunk, '无法加载 ' .. path .. ': ' .. tostring(err))
    return chunk()
end

-- ==============================================================
-- 0. 固定时钟 + 假 DB
-- ==============================================================

local realTime = os.time
local clock = 1790000000 -- 2026-09-21 左右，具体值不重要，只要固定
os = setmetatable({
    time = function(value)
        if value ~= nil then return realTime(value) end
        return clock
    end,
}, { __index = os })

local state = {
    rows = {},
    audits = {},
    nextId = 0,
    refreshCalls = {},
}

local function rowId()
    state.nextId = state.nextId + 1
    return state.nextId
end

local function parseDue(value)
    if type(value) == 'number' then return value end
    if type(value) ~= 'string' or value == '' then return nil end
    local year, month, day, hour, minute, second =
        value:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)[ T](%d%d):(%d%d):(%d%d)')
    if not year or year == '0000' then return nil end
    return realTime({
        year = tonumber(year), month = tonumber(month), day = tonumber(day),
        hour = tonumber(hour), min = tonumber(minute), sec = tonumber(second),
    })
end

local function isDue(value)
    local timestamp = parseDue(value)
    return timestamp ~= nil and timestamp <= clock
end

local function findRow(citizenid, qualId)
    for _, row in ipairs(state.rows) do
        if row.citizenid == citizenid and row.qual_id == qualId then
            return row
        end
    end
    return nil
end

local function findRef(ref)
    for _, row in ipairs(state.rows) do
        if row.ref == ref then return row end
    end
    return nil
end

local function effective(row)
    if (row.status == 'active' or row.status == 'suspended')
        and isDue(row.expires_at) then
        return 'expired'
    end
    return row.status
end

local function snapshot(row)
    local copy = {}
    for key, value in pairs(row) do copy[key] = value end
    copy.stored_status = row.status
    copy.status = effective(row)
    return copy
end

local function putRow(citizenid, qualId, status, ref, expiresAt)
    local row = {
        id = rowId(),
        ref = ref or ('seed:' .. qualId .. ':' .. tostring(#state.rows + 1)),
        citizenid = citizenid,
        qual_id = qualId,
        kind = 'permit',
        level = nil,
        status = status,
        issuer = 'seed',
        issued_at = '2026-01-01 00:00:00',
        expires_at = expiresAt,
        evidence_ref = 'seed',
        grandfathered = 0,
    }
    state.rows[#state.rows + 1] = row
    return row
end

local function audit(ref, verb, targetId, reason, context)
    for _, entry in ipairs(state.audits) do
        if entry.ref == ref then return 1 end
    end
    state.audits[#state.audits + 1] = {
        ref = ref, verb = verb, target_id = targetId,
        reason = reason, context = context,
    }
    return 1
end

Db = {}

function Db.Query(sql, params)
    params = params or {}
    if sql:find('SELECT DISTINCT `citizenid`', 1, true) then
        local rows, seen = {}, {}
        for _, row in ipairs(state.rows) do
            if (row.status == 'active' or row.status == 'suspended')
                and isDue(row.expires_at) and not seen[row.citizenid] then
                seen[row.citizenid] = true
                rows[#rows + 1] = { citizenid = row.citizenid }
            end
        end
        return rows, nil
    end
    if sql:find('FROM `identity_qualification`', 1, true) then
        local rows = {}
        for _, row in ipairs(state.rows) do
            if row.citizenid == params[1] then
                rows[#rows + 1] = snapshot(row)
            end
        end
        return rows, nil
    end
    return {}, nil
end

function Db.Single(sql, params)
    params = params or {}
    if sql:find('WHERE `ref` = ?', 1, true) then
        local row = findRef(params[1])
        return row and { citizenid = row.citizenid, qual_id = row.qual_id, ref = row.ref } or nil, nil
    end
    if sql:find('WHERE `citizenid` = ? AND `qual_id` = ?', 1, true) then
        local row = findRow(params[1], params[2])
        return row and snapshot(row) or nil, nil
    end
    return nil, nil
end

function Db.Update(sql, params)
    params = params or {}
    if sql:find('INSERT INTO `identity_qualification`', 1, true) then
        local ref, citizenid, qualId, kind = params[1], params[2], params[3], params[4]
        local issuer, expiresAt, evidence = params[5], params[6], params[7]
        local existing = findRow(citizenid, qualId)
        if existing then
            -- ON DUPLICATE KEY UPDATE 的条件式：只有 active 行会被刷新。
            if existing.status == 'active' then
                existing.issuer = issuer
                existing.expires_at = (expiresAt ~= '' and expiresAt) or nil
                existing.evidence_ref = (evidence ~= '' and evidence) or nil
                return 1
            end
            return 0
        end
        state.rows[#state.rows + 1] = {
            id = rowId(), ref = ref, citizenid = citizenid, qual_id = qualId,
            kind = kind, level = nil, status = 'active', issuer = issuer,
            issued_at = '2026-12-09 12:00:00',
            expires_at = (expiresAt ~= '' and expiresAt) or nil,
            evidence_ref = (evidence ~= '' and evidence) or nil,
            grandfathered = 0,
        }
        return 1
    end

    if sql:find('authority_audit', 1, true) then
        if sql:find("'identity.qualification.expire'", 1, true) then
            return audit(params[1], 'identity.qualification.expire', nil, 'reconcile', params[2])
        end
        return audit(params[1], params[2], params[3], params[4], params[5])
    end

    if sql:find('UPDATE `identity_qualification`', 1, true) then
        if sql:find("SET `status` = 'expired'", 1, true) then
            local affected = 0
            for _, row in ipairs(state.rows) do
                if (row.status == 'active' or row.status == 'suspended')
                    and isDue(row.expires_at) then
                    row.status = 'expired'
                    affected = affected + 1
                end
            end
            return affected
        end

        local ref, status, issuer = params[1], params[2], params[3]
        local expiresAt, evidence = params[4], params[5]
        local id, expected = tonumber(params[6]), params[7]
        for _, row in ipairs(state.rows) do
            if row.id == id then
                if row.status ~= expected then return 0 end
                row.ref = ref
                row.status = status
                row.issuer = issuer
                row.expires_at = (expiresAt ~= '' and expiresAt) or nil
                row.evidence_ref = (evidence ~= '' and evidence) or nil
                return 1
            end
        end
        return 0
    end

    return 0
end

-- 假 FiveM 运行时：qualification.lua 的 DB 层只依赖这些。
MySQL = {}
json = {
    encode = function(value)
        if type(value) ~= 'table' then return tostring(value) end
        local keys = {}
        for key in pairs(value) do keys[#keys + 1] = tostring(key) end
        table.sort(keys)
        local parts = {}
        for _, key in ipairs(keys) do
            local entry = value[key]
            if type(entry) == 'string' then
                parts[#parts + 1] = ('"%s":"%s"'):format(key, entry)
            else
                parts[#parts + 1] = ('"%s":%s'):format(key, tostring(entry))
            end
        end
        return '{' .. table.concat(parts, ',') .. '}'
    end,
}

local online = {
    PlayerData = { citizenid = 'CIDSAME' },
}
local QBCoreMock = {
    -- QBCore.Functions.* 在服务端是点调用（不带 self），与 exports 的冒号调用不同。
    Functions = {
        GetPlayer = function(source)
            if source == 7 then return online end
            return nil
        end,
        GetPlayerByCitizenId = function(citizenid)
            if citizenid == 'CIDSAME' then return online end
            return nil
        end,
    },
}
exports = {
    ['qb-core'] = {
        GetCoreObject = function(_) return QBCoreMock end,
    },
}
IdentityMain = {
    RefreshProjection = function(player)
        state.refreshCalls[#state.refreshCalls + 1] = player.PlayerData.citizenid
        return true
    end,
}

loadSource('config.lua')
loadSource('server/identity.lua')
loadSource('server/qualification.lua')

assert(type(IdentityQualification) == 'table', 'qualification.lua 没有导出 IdentityQualification')
assert(type(IdentityCore.ProjectLegacyMetadata) == 'function',
    'qualification.lua 没有导出 ProjectLegacyMetadata')

-- ==============================================================
-- 1. 纯函数：NormalizeRef / EffectiveStatus
-- ==============================================================

local longRef = string.rep('x', 129)
check('normalize_ref_trims',
    IdentityQualification.NormalizeRef('  ref-a  ') == 'ref-a',
    tostring(IdentityQualification.NormalizeRef('  ref-a  ')))
check('normalize_ref_rejects_empty',
    IdentityQualification.NormalizeRef('') == nil
        and IdentityQualification.NormalizeRef('   ') == nil
        and IdentityQualification.NormalizeRef(nil) == nil,
    'empty/nil must be rejected')
check('normalize_ref_rejects_over_128',
    IdentityQualification.NormalizeRef(longRef) == nil
        and IdentityQualification.NormalizeRef(string.rep('x', 128)) ~= nil,
    'length boundary')

check('effective_status_active_is_active',
    IdentityQualification.EffectiveStatus({ status = 'active' }) == 'active',
    'active')
check('effective_status_past_expiry_is_expired',
    IdentityQualification.EffectiveStatus({
        status = 'active', expires_at = '2026-01-01 00:00:00',
    }) == 'expired',
    'active + past must read expired')
check('effective_status_future_expiry_stays_active',
    IdentityQualification.EffectiveStatus({
        status = 'active', expires_at = '2030-01-01 00:00:00',
    }) == 'active',
    'active + future must stay active')
check('effective_status_suspended_past_reads_expired',
    IdentityQualification.EffectiveStatus({
        status = 'suspended', expires_at = '2026-01-01 00:00:00',
    }) == 'expired',
    'suspended + past must read expired (Q4)')
check('effective_status_revoked_past_stays_revoked',
    IdentityQualification.EffectiveStatus({
        status = 'revoked', expires_at = '2026-01-01 00:00:00',
    }) == 'revoked',
    'revoked is terminal')
check('effective_status_nil_is_safe',
    IdentityQualification.EffectiveStatus(nil) == nil
        and IdentityQualification.EffectiveStatus('bad') == nil,
    'nil/non-table safe')

-- ==============================================================
-- 2. 纯函数：PlanTransition 全矩阵
-- ==============================================================

local function plan(current, action, opts)
    local result = IdentityQualification.PlanTransition(current, action, opts or {})
    return result
end

local grantNone = plan(nil, 'grant', { issuer = 'tester' })
check('plan_grant_none_inserts',
    grantNone.action == 'insert' and grantNone.to == 'active',
    ('action=%s to=%s'):format(tostring(grantNone.action), tostring(grantNone.to)))
check('plan_grant_requires_issuer',
    plan(nil, 'grant', {}).reason == 'missing_issuer',
    tostring(plan(nil, 'grant', {}).reason))
check('plan_grant_active_is_noop',
    plan({ status = 'active' }, 'grant', { issuer = 'tester' }).reason == 'already_active',
    'active grant must be already_active')
check('plan_grant_suspended_use_reinstate',
    plan({ status = 'suspended' }, 'grant', { issuer = 'tester' }).reason == 'use_reinstate',
    'suspended grant must use reinstate')
check('plan_grant_revoked_rejected',
    plan({ status = 'revoked' }, 'grant', { issuer = 'tester' }).reason == 'use_reinstate',
    'revoked grant must use reinstate')
check('plan_grant_expired_rejected',
    plan({ status = 'expired' }, 'grant', { issuer = 'tester' }).reason == 'use_reinstate',
    'expired grant must use reinstate')

check('plan_suspend_active_updates',
    plan({ status = 'active' }, 'suspend', {}).to == 'suspended',
    'active -> suspended')
check('plan_suspend_suspended_noop',
    plan({ status = 'suspended' }, 'suspend', {}).reason == 'already_suspended',
    'suspended -> noop')
check('plan_suspend_revoked_rejected',
    plan({ status = 'revoked' }, 'suspend', {}).reason == 'revoked',
    'revoked -> reject')
check('plan_suspend_no_row_rejected',
    plan(nil, 'suspend', {}).reason == 'no_row',
    'no row -> reject')

check('plan_revoke_active_updates',
    plan({ status = 'active' }, 'revoke', {}).to == 'revoked',
    'active -> revoked')
check('plan_revoke_suspended_updates',
    plan({ status = 'suspended' }, 'revoke', {}).to == 'revoked',
    'suspended -> revoked')
check('plan_revoke_revoked_noop',
    plan({ status = 'revoked' }, 'revoke', {}).reason == 'already_revoked',
    'revoked -> noop')
check('plan_revoke_no_row_rejected',
    plan(nil, 'revoke', {}).reason == 'no_row',
    'no row -> reject')

check('plan_reinstate_active_noop',
    plan({ status = 'active', ref = 'old' }, 'reinstate', {
        issuer = 'tester', evidence_ref = 'ev', ref = 'new',
    }).reason == 'already_active',
    'active reinstate -> noop')

local stale = plan({ status = 'suspended', ref = 'old' }, 'reinstate', {
    issuer = 'tester', evidence_ref = 'ev', ref = 'old',
})
check('plan_reinstate_same_ref_is_stale',
    stale.reason == 'stale_ref',
    tostring(stale.reason))
check('plan_reinstate_requires_new_ref',
    plan({ status = 'suspended', ref = 'old' }, 'reinstate', {
        issuer = 'tester', evidence_ref = 'ev',
    }).reason == 'missing_ref',
    'missing ref must be rejected')
check('plan_reinstate_requires_evidence',
    plan({ status = 'suspended', ref = 'old' }, 'reinstate', {
        issuer = 'tester', ref = 'new',
    }).reason == 'missing_evidence',
    'missing evidence must be rejected')
check('plan_reinstate_requires_issuer',
    plan({ status = 'suspended', ref = 'old' }, 'reinstate', {
        evidence_ref = 'ev', ref = 'new',
    }).reason == 'missing_issuer',
    'missing issuer must be rejected')
check('plan_reinstate_any_terminal_allows_new_ref',
    plan({ status = 'revoked', ref = 'old' }, 'reinstate', {
        issuer = 'tester', evidence_ref = 'ev', ref = 'new',
    }).to == 'active'
        and plan({ status = 'expired', ref = 'old' }, 'reinstate', {
            issuer = 'tester', evidence_ref = 'ev', ref = 'new',
        }).to == 'active',
    'revoked/expired with new ref -> active')

check('plan_expire_due_updates',
    plan({ status = 'active', expires_at = '2026-01-01 00:00:00' }, 'expire', {
        now = clock,
    }).to == 'expired',
    'due active -> expired')
check('plan_expire_not_due_noop',
    plan({ status = 'active', expires_at = '2030-01-01 00:00:00' }, 'expire', {
        now = clock,
    }).reason == 'not_due',
    'future expiry -> not_due')
check('plan_expire_revoked_noop',
    plan({ status = 'revoked' }, 'expire', {}).reason == 'already_revoked',
    'revoked -> noop')
check('plan_unknown_action_rejected',
    plan({ status = 'active' }, 'explode', {}).reason == 'unknown_action',
    'unknown action -> reject')

-- ==============================================================
-- 3. 纯函数：ProjectLegacyMetadata
-- ==============================================================

local projected = IdentityCore.ProjectLegacyMetadata({
    { qual_id = 'drive.light', status = 'active' },
    { qual_id = 'weapon', status = 'suspended' },
    { qual_id = 'air.fixed', status = 'revoked' },
    { qual_id = 'boat', status = 'expired' },
})
check('projection_legacy_licences',
    projected.licences.driver == true
        and projected.licences.weapon == false
        and projected.licences.pilot == false
        and projected.licences.boat == false
        and projected.licences.heavy == false
        and projected.licences.hazmat == false,
    ('driver=%s weapon=%s pilot=%s boat=%s'):format(
        tostring(projected.licences.driver), tostring(projected.licences.weapon),
        tostring(projected.licences.pilot), tostring(projected.licences.boat)))
check('projection_legacy_cert_status',
    projected.cert_status.driver == 'held'
        and projected.cert_status.weapon == 'suspended'
        and projected.cert_status.pilot == 'revoked'
        and projected.cert_status.boat == 'expired'
        and projected.cert_status.heavy == 'unclaimed'
        and projected.cert_status.hazmat == 'unclaimed',
    ('driver=%s weapon=%s pilot=%s boat=%s heavy=%s'):format(
        tostring(projected.cert_status.driver), tostring(projected.cert_status.weapon),
        tostring(projected.cert_status.pilot), tostring(projected.cert_status.boat),
        tostring(projected.cert_status.heavy)))
check('projection_legacy_has_no_business',
    projected.licences.business == nil and projected.cert_status.business == nil,
    'business must not appear')
check('projection_legacy_accepts_map',
    IdentityCore.ProjectLegacyMetadata({
        ['drive.light'] = { status = 'active' },
    }).cert_status.driver == 'held',
    'map form')
check('projection_legacy_empty_safe',
    #IdentityCore.MapLegacyCertificates(nil) == 0
        and IdentityCore.ProjectLegacyMetadata(nil).cert_status.driver == 'unclaimed',
    'nil safe')

-- players.certs 是死存储：不能反向影师资质的派生。
check('map_player_certs_list_is_ignored',
    #IdentityCore.MapLegacyCertificates({ certs = { 'pilot_license', 'heavy_vehicle' } }) == 0,
    'players.certs must not feed qualifications')

-- ==============================================================
-- 4. DB 服务：grant / ref 幂等 / 状态机
-- ==============================================================

local function lastAudit()
    return state.audits[#state.audits]
end

local beforeAudits = #state.audits
local ok, detail = IdentityQualification.Grant('CIDSAME', 'drive.light', 'tester', 'ref-a')
check('db_grant_new_row_active',
    ok == true and detail == 'active'
        and findRow('CIDSAME', 'drive.light') ~= nil
        and findRow('CIDSAME', 'drive.light').status == 'active'
        and #state.audits == beforeAudits + 1,
    ('ok=%s detail=%s rows=%d audits=%d'):format(
        tostring(ok), tostring(detail), #state.rows, #state.audits))
check('db_grant_refreshes_online_projection',
    #state.refreshCalls == 1 and state.refreshCalls[1] == 'CIDSAME',
    ('calls=%s'):format(tostring(#state.refreshCalls)))
check('db_audit_verb_is_qualification_grant',
    lastAudit() and lastAudit().verb == 'identity.qualification.grant',
    lastAudit() and lastAudit().verb or 'nil')

local auditsAfterGrant = #state.audits
ok, detail = IdentityQualification.Grant('CIDSAME', 'drive.light', 'tester', 'ref-a')
check('db_grant_duplicate_ref_same_target',
    ok == false and detail == 'duplicate' and #state.audits == auditsAfterGrant,
    ('ok=%s detail=%s audits=%d'):format(tostring(ok), tostring(detail), #state.audits))
check('db_duplicate_does_not_change_ref',
    findRow('CIDSAME', 'drive.light').ref == 'ref-a',
    findRow('CIDSAME', 'drive.light').ref)

ok, detail = IdentityQualification.Grant('CIDOTHER', 'weapon', 'tester', 'ref-a')
check('db_grant_ref_conflict_other_target',
    ok == false and detail == 'ref_conflict' and findRow('CIDOTHER', 'weapon') == nil,
    ('ok=%s detail=%s'):format(tostring(ok), tostring(detail)))

ok, detail = IdentityQualification.Grant('CIDSAME', 'drive.light', 'tester', 'ref-b')
check('db_grant_active_is_already_active',
    ok == false and detail == 'already_active'
        and findRow('CIDSAME', 'drive.light').ref == 'ref-a',
    ('ok=%s detail=%s ref=%s'):format(
        tostring(ok), tostring(detail), tostring(findRow('CIDSAME', 'drive.light').ref)))

check('db_grant_unknown_qual_rejected',
    IdentityQualification.Grant('CIDSAME', 'drive.spaceship', 'tester') == false,
    'unknown qual')
check('db_grant_missing_issuer_rejected',
    IdentityQualification.Grant('CIDSAME', 'boat', nil) == false,
    'missing issuer')

-- revoked 只能 reinstate，不能 grant（自助买回被堵住）
putRow('CIDREV', 'weapon', 'revoked', 'ref-rev')
ok, detail = IdentityQualification.Grant('CIDREV', 'weapon', 'tester')
check('db_grant_revoked_use_reinstate',
    ok == false and detail == 'use_reinstate'
        and findRow('CIDREV', 'weapon').status == 'revoked',
    ('ok=%s detail=%s status=%s'):format(
        tostring(ok), tostring(detail), tostring(findRow('CIDREV', 'weapon').status)))

ok, detail = IdentityQualification.Suspend('CIDSAME', 'drive.light', 'police', 'checkpoint')
check('db_suspend_active_updates',
    ok == true and detail == 'suspended'
        and findRow('CIDSAME', 'drive.light').status == 'suspended',
    ('ok=%s detail=%s'):format(tostring(ok), tostring(detail)))

local auditsAfterSuspend = #state.audits
ok, detail = IdentityQualification.Suspend('CIDSAME', 'drive.light', 'police', 'again')
check('db_suspend_twice_is_noop',
    ok == false and detail == 'already_suspended' and #state.audits == auditsAfterSuspend,
    ('ok=%s detail=%s audits=%d'):format(tostring(ok), tostring(detail), #state.audits))

ok, detail = IdentityQualification.Grant('CIDSAME', 'drive.light', 'tester')
check('db_grant_after_suspend_blocked',
    ok == false and detail == 'use_reinstate',
    ('ok=%s detail=%s'):format(tostring(ok), tostring(detail)))

ok, detail = IdentityQualification.Reinstate(
    'CIDSAME', 'drive.light', 'police', 'ref-a', 'evidence-1')
check('db_reinstate_same_ref_stale',
    ok == false and detail == 'stale_ref',
    ('ok=%s detail=%s'):format(tostring(ok), tostring(detail)))
ok, detail = IdentityQualification.Reinstate(
    'CIDSAME', 'drive.light', 'police', nil, 'evidence-1')
check('db_reinstate_missing_ref_rejected',
    ok == false and detail == 'missing_ref',
    ('ok=%s detail=%s'):format(tostring(ok), tostring(detail)))
ok, detail = IdentityQualification.Reinstate(
    'CIDSAME', 'drive.light', 'police', 'ref-new', nil)
check('db_reinstate_missing_evidence_rejected',
    ok == false and detail == 'missing_evidence',
    ('ok=%s detail=%s'):format(tostring(ok), tostring(detail)))

ok, detail = IdentityQualification.Reinstate(
    'CIDSAME', 'drive.light', 'police', 'ref-new', 'evidence-1')
check('db_reinstate_new_ref_reactivates',
    ok == true and detail == 'active'
        and findRow('CIDSAME', 'drive.light').status == 'active'
        and findRow('CIDSAME', 'drive.light').ref == 'ref-new',
    ('ok=%s detail=%s ref=%s'):format(
        tostring(ok), tostring(detail), tostring(findRow('CIDSAME', 'drive.light').ref)))

-- 过期读时：revoked/expired 的 reinstate 可以救活（新 ref），但 grant 不行
putRow('CIDEXP', 'boat', 'suspended', 'ref-exp', '2026-01-01 00:00:00')
local expiredRow = IdentityQualification.Get('CIDEXP', 'boat')
check('db_expired_is_read_as_expired',
    expiredRow ~= nil and expiredRow.status == 'expired'
        and expiredRow.stored_status == 'suspended',
    ('status=%s stored=%s'):format(
        tostring(expiredRow and expiredRow.status),
        tostring(expiredRow and expiredRow.stored_status)))
ok, detail = IdentityQualification.Suspend('CIDEXP', 'boat', 'police', 'too late')
check('db_suspend_expired_rejected',
    ok == false and detail == 'expired',
    ('ok=%s detail=%s'):format(tostring(ok), tostring(detail)))
ok, detail = IdentityQualification.Grant('CIDEXP', 'boat', 'tester')
check('db_grant_expired_use_reinstate',
    ok == false and detail == 'use_reinstate',
    ('ok=%s detail=%s'):format(tostring(ok), tostring(detail)))
ok, detail = IdentityQualification.Reinstate(
    'CIDEXP', 'boat', 'police', 'ref-exp-new', 'evidence-exp')
check('db_reinstate_expired_allowed',
    ok == true and findRow('CIDEXP', 'boat').status == 'active',
    ('ok=%s detail=%s'):format(tostring(ok), tostring(detail)))

-- ==============================================================
-- 5. DB 服务：每日过期扫描 + 审计不落 PII
-- ==============================================================

putRow('CIDDUE', 'hazmat', 'active', 'ref-due', '2026-01-02 00:00:00')
putRow('CIDFUTURE', 'hazmat', 'active', 'ref-future', '2030-01-02 00:00:00')
local beforeExpireAudits = #state.audits
local expiredCount, expireError = IdentityQualification.ExpireDue()
check('db_expire_due_count',
    expiredCount == 1 and expireError == nil
        and findRow('CIDDUE', 'hazmat').status == 'expired'
        and findRow('CIDFUTURE', 'hazmat').status == 'active',
    ('count=%s err=%s due=%s future=%s'):format(
        tostring(expiredCount), tostring(expireError),
        tostring(findRow('CIDDUE', 'hazmat').status),
        tostring(findRow('CIDFUTURE', 'hazmat').status)))
local expireAudit = state.audits[#state.audits]
check('db_expire_audit_is_summary',
    #state.audits == beforeExpireAudits + 1
        and expireAudit.verb == 'identity.qualification.expire'
        and expireAudit.context:find('"expired":1', 1, true) ~= nil,
    expireAudit and tostring(expireAudit.context) or 'nil')
check('db_expire_refreshes_online_only',
    #state.refreshCalls >= 2
        and state.refreshCalls[#state.refreshCalls] == 'CIDSAME',
    ('calls=%d last=%s'):format(
        #state.refreshCalls, tostring(state.refreshCalls[#state.refreshCalls])))

local leaked = false
for _, entry in ipairs(state.audits) do
    local blob = table.concat({
        tostring(entry.ref), tostring(entry.verb),
        tostring(entry.target_id), tostring(entry.reason), tostring(entry.context),
    }, '|')
    if blob:find('CIDSAME', 1, true) or blob:find('CIDREV', 1, true)
        or blob:find('CIDEXP', 1, true) or blob:find('CIDDUE', 1, true) then
        leaked = true
    end
end
check('db_audit_context_has_no_citizenid', not leaked, 'audit rows must not contain citizenid')

-- ==============================================================
-- 输出
-- ==============================================================

local failures = 0
local encoded = {}
for _, row in ipairs(results) do
    if not row.ok then failures = failures + 1 end
    encoded[#encoded + 1] = ('{"name":%q,"ok":%s,"detail":%q}'):format(
        row.name, row.ok and 'true' or 'false', row.detail)
end
io.write(('{"ok":%s,"failed":%d,"results":[%s]}\n'):format(
    failures == 0 and 'true' or 'false', failures, table.concat(encoded, ',')))
os.exit(failures == 0 and 0 or 1)
