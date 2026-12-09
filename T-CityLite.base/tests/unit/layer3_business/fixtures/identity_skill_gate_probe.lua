-- identity_skill_gate_probe.lua — S5（#543）技能门禁 + 每日配额 + miner 回填探针
--
-- 用法:
--   lua5.4 identity_skill_gate_probe.lua <core-identity 资源目录>
--
-- 做法：真加载 config.lua / server/identity.lua / server/qualification.lua /
-- server/skill_gate.lua。假 Db 只实现本探针用到的 SQL 形状，验证的是
-- skill_gate.lua 的**决策与参数**，不是 MariaDB 的行为（真库幂等由迁移工具验）。
--
-- 关键语义：`identity_skill_usage` 的 UPSERT 由假 DB 按 SQL 里是否真的写了
-- 条件 `units + VALUES(units) <= ?` 求值 —— 删掉条件，超限用例必须真的变红。
--
-- 输出最后一行 JSON：{ ok, failed, results = [{ name, ok, detail }] }。

local RESOURCE = arg[1]
if not RESOURCE then
    error('用法: lua5.4 identity_skill_gate_probe.lua <core-identity 资源目录>')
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
local clock = 1790000000
os = setmetatable({
    time = function(value)
        if value ~= nil then return realTime(value) end
        return clock
    end,
}, { __index = os })

local state = {
    today = '2026-12-09',
    usage = {},       -- citizenid|skill|day -> units
    quals = {},       -- citizenid|qual -> row
    miners = {},      -- { citizenid, ... }
    audits = {},
    nextQualId = 0,
    failQualRead = false,
    refreshCalls = {},
}

local function usageKey(citizenid, skillKey, day)
    return tostring(citizenid) .. '|' .. tostring(skillKey) .. '|' .. tostring(day)
end

local function qualKey(citizenid, qualId)
    return tostring(citizenid) .. '|' .. tostring(qualId)
end

local function putQual(citizenid, qualId, status)
    local row = {
        id = state.nextQualId + 1,
        ref = 'seed:' .. qualId .. ':' .. tostring(#state.audits + 1),
        citizenid = citizenid,
        qual_id = qualId,
        kind = 'skill',
        status = status,
        issuer = 'seed',
        issued_at = '2026-01-01 00:00:00',
        expires_at = nil,
        evidence_ref = 'seed',
        grandfathered = 0,
    }
    state.nextQualId = row.id
    state.quals[qualKey(citizenid, qualId)] = row
    return row
end

local function audit(ref, verb, targetId, reason, context)
    for _, entry in ipairs(state.audits) do
        if entry.ref == ref then
            entry.reason = reason
            entry.context = context
            return 1
        end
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
    if sql:find('FROM `players`', 1, true) then
        local pageSize = tonumber(params[1]) or 500
        local offset = tonumber(params[2]) or 0
        local rows = {}
        for index = offset + 1, math.min(offset + pageSize, #state.miners) do
            rows[#rows + 1] = { citizenid = state.miners[index] }
        end
        return rows, nil
    end
    if sql:find('FROM `identity_qualification`', 1, true) then
        local rows = {}
        for _, row in pairs(state.quals) do
            if row.citizenid == params[1] then rows[#rows + 1] = row end
        end
        return rows, nil
    end
    return {}, nil
end

function Db.Single(sql, params)
    params = params or {}
    if sql:find('FROM `identity_skill_usage`', 1, true) then
        local key = usageKey(params[1], params[2], state.today)
        local units = state.usage[key]
        if units == nil then return nil, nil end
        return { units = units }, nil
    end
    if sql:find('WHERE `ref` = ?', 1, true) then
        for _, row in pairs(state.quals) do
            if row.ref == params[1] then
                return { citizenid = row.citizenid, qual_id = row.qual_id, ref = row.ref }, nil
            end
        end
        return nil, nil
    end
    if sql:find('WHERE `citizenid` = ? AND `qual_id` = ?', 1, true) then
        if state.failQualRead then return nil, 'db_error' end
        local row = state.quals[qualKey(params[1], params[2])]
        return row, nil
    end
    return nil, nil
end

function Db.Update(sql, params)
    params = params or {}

    if sql:find('INSERT INTO `identity_qualification`', 1, true) then
        local ref, citizenid, qualId, kind = params[1], params[2], params[3], params[4]
        local issuer, expiresAt, evidence = params[5], params[6], params[7]
        local key = qualKey(citizenid, qualId)
        local existing = state.quals[key]
        if existing then
            if existing.status == 'active' then
                existing.issuer = issuer
                existing.expires_at = (expiresAt ~= '' and expiresAt) or nil
                existing.evidence_ref = (evidence ~= '' and evidence) or nil
                return 1
            end
            return 0
        end
        state.nextQualId = state.nextQualId + 1
        state.quals[key] = {
            id = state.nextQualId,
            ref = ref,
            citizenid = citizenid,
            qual_id = qualId,
            kind = kind,
            status = 'active',
            issuer = issuer,
            issued_at = '2026-12-09 12:00:00',
            expires_at = (expiresAt ~= '' and expiresAt) or nil,
            evidence_ref = (evidence ~= '' and evidence) or nil,
            grandfathered = 0,
        }
        return 1
    end

    if sql:find('UPDATE `identity_skill_usage`', 1, true) then
        local amount = tonumber(params[1])
        local citizenid, skillKey = params[2], params[3]
        local limit = tonumber(params[5])
        local key = usageKey(citizenid, skillKey, state.today)
        local current = state.usage[key]
        if current == nil then return 0 end
        -- 条件必须在 SQL 文本里真的存在；没有它就是「无条件累加」的回归。
        local guarded = sql:find('`units` + ? <= ?', 1, true) ~= nil
        if guarded and current + amount > limit then
            return 0
        end
        state.usage[key] = current + amount
        return 2
    end

    if sql:find('INSERT IGNORE INTO `identity_skill_usage`', 1, true) then
        local citizenid, skillKey, amount = params[1], params[2], tonumber(params[3])
        local key = usageKey(citizenid, skillKey, state.today)
        if state.usage[key] ~= nil then return 0 end
        state.usage[key] = amount
        return 1
    end

    if sql:find('authority_audit', 1, true) then
        -- 回填汇总只有 (ref, reason, context)；按 verb 字面量区分两种形状。
        if sql:find("'identity.skill.backfill'", 1, true) then
            return audit(params[1], 'identity.skill.backfill', nil, params[2], params[3])
        end
        return audit(params[1], params[2], params[3], params[4], params[5])
    end

    return 0
end

MySQL = {}
json = {
    encode = function(value)
        if type(value) ~= 'table' then return tostring(value) end
        local keys = {}
        for key in pairs(value) do keys[#keys + 1] = tostring(key) end
        table.sort(keys)
        local parts = {}
        for _, key in ipairs(keys) do
            parts[#parts + 1] = ('"%s":%s'):format(key, tostring(value[key]))
        end
        return '{' .. table.concat(parts, ',') .. '}'
    end,
}

local online = { PlayerData = { citizenid = 'CIDSAME' } }
local QBCoreMock = {
    Functions = {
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
loadSource('config/policy.lua')
loadSource('server/identity.lua')
loadSource('server/qualification.lua')
loadSource('server/skill_gate.lua')

assert(type(IdentitySkill) == 'table', 'skill_gate.lua 没有导出 IdentitySkill')
assert(type(IdentitySkill.Check) == 'function', 'skill_gate.lua 没有实现 Check')
assert(type(IdentitySkill.Consume) == 'function', 'skill_gate.lua 没有实现 Consume')

-- ==============================================================
-- 1. 配置
-- ==============================================================

check('limit_defaults_are_300_150',
    IdentitySkill.Limit('mining.ore') == 300
        and IdentitySkill.Limit('mining.bar') == 150,
    ('ore=%s bar=%s'):format(
        tostring(IdentitySkill.Limit('mining.ore')),
        tostring(IdentitySkill.Limit('mining.bar'))))
check('limit_unknown_skill_is_nil',
    IdentitySkill.Limit('mining.nope') == nil and IdentitySkill.Limit(nil) == nil,
    'unknown/nil must be nil')
check('policy_skill_mining_reads_qual_id',
    type(Config.Policy) == 'table'
        and type(Config.Policy['skill.mining']) == 'table'
        and Config.Policy['skill.mining'].qualification.param == 'qual_id',
    'skill.mining policy missing')

-- ==============================================================
-- 2. Check：active / 缺失 / 停用 / 吊销 / 过期 / DB 错误
-- ==============================================================

putQual('CIDACTIVE', 'mining', 'active')
putQual('CIDSUSP', 'mining', 'suspended')
putQual('CIDREV', 'mining', 'revoked')
putQual('CIDEXP', 'mining', 'expired')

check('check_active_allows',
    IdentitySkill.Check('CIDACTIVE', 'mining') == true,
    tostring(IdentitySkill.Check('CIDACTIVE', 'mining')))
check('check_defaults_to_mining',
    IdentitySkill.Check('CIDACTIVE') == true,
    tostring(IdentitySkill.Check('CIDACTIVE')))
check('check_missing_denies',
    select(2, IdentitySkill.Check('CIDNONE', 'mining')) == 'qual_missing',
    tostring(select(2, IdentitySkill.Check('CIDNONE', 'mining'))))
check('check_suspended_denies',
    select(2, IdentitySkill.Check('CIDSUSP', 'mining')) == 'qual_suspended',
    tostring(select(2, IdentitySkill.Check('CIDSUSP', 'mining'))))
check('check_revoked_denies',
    select(2, IdentitySkill.Check('CIDREV', 'mining')) == 'qual_revoked',
    tostring(select(2, IdentitySkill.Check('CIDREV', 'mining'))))
check('check_expired_reads_as_missing',
    select(2, IdentitySkill.Check('CIDEXP', 'mining')) == 'qual_missing',
    tostring(select(2, IdentitySkill.Check('CIDEXP', 'mining'))))

state.failQualRead = true
local dbOk, dbReason = IdentitySkill.Check('CIDACTIVE', 'mining')
state.failQualRead = false
check('check_db_error_denies',
    dbOk == false and dbReason == 'db_error',
    ('ok=%s reason=%s'):format(tostring(dbOk), tostring(dbReason)))

-- ==============================================================
-- 3. Consume：首次 / 累加 / 到限 / 超限 / 单次超限
-- ==============================================================

check('usage_zero_without_row', IdentitySkill.Usage('CIDUSER', 'mining.ore') == 0,
    tostring(IdentitySkill.Usage('CIDUSER', 'mining.ore')))

local ok, reason, used, limit = IdentitySkill.Consume('CIDUSER', 'mining.ore', 5)
check('consume_first_inserts',
    ok == true and reason == nil and used == 5 and limit == 300,
    ('ok=%s reason=%s used=%s limit=%s'):format(
        tostring(ok), tostring(reason), tostring(used), tostring(limit)))

ok, reason, used, limit = IdentitySkill.Consume('CIDUSER', 'mining.ore', 10)
check('consume_accumulates',
    ok == true and used == 15,
    ('ok=%s used=%s'):format(tostring(ok), tostring(used)))

ok, reason, used, limit = IdentitySkill.Consume('CIDCAP', 'mining.ore', 10, 10)
check('consume_exact_limit_allows',
    ok == true and used == 10 and limit == 10,
    ('ok=%s reason=%s used=%s'):format(tostring(ok), tostring(reason), tostring(used)))

ok, reason, used, limit = IdentitySkill.Consume('CIDCAP', 'mining.ore', 1, 10)
check('consume_over_limit_rejected',
    ok == false and reason == 'daily_limit' and used == 10 and limit == 10,
    ('ok=%s reason=%s used=%s limit=%s'):format(
        tostring(ok), tostring(reason), tostring(used), tostring(limit)))
check('consume_over_limit_does_not_increase',
    state.usage[usageKey('CIDCAP', 'mining.ore', state.today)] == 10,
    tostring(state.usage[usageKey('CIDCAP', 'mining.ore', state.today)]))

ok, reason, used = IdentitySkill.Consume('CIDUSER', 'mining.ore', 9999)
check('consume_single_request_over_cap_rejected',
    ok == false and reason == 'daily_limit' and used == 15,
    ('ok=%s reason=%s used=%s'):format(tostring(ok), tostring(reason), tostring(used)))

ok, reason = IdentitySkill.Consume('CIDUSER', 'mining.ore', 0)
check('consume_bad_units_rejected', ok == false and reason == 'bad_units',
    tostring(reason))
ok, reason = IdentitySkill.Consume('CIDUSER', 'mining.nope', 1)
check('consume_unknown_skill_rejected', ok == false and reason == 'no_limit',
    tostring(reason))

-- ==============================================================
-- 4. 并发不变式（顺序模拟 100 次原子 UPSERT）
-- ==============================================================

local successes = 0
for _ = 1, 100 do
    local granted = IdentitySkill.Consume('CIDRACE', 'mining.bar', 1, 10)
    if granted then successes = successes + 1 end
end
local raceUsed = IdentitySkill.Usage('CIDRACE', 'mining.bar')
check('concurrent_upsert_never_exceeds_limit',
    successes == 10 and raceUsed == 10,
    ('successes=%d used=%s'):format(successes, tostring(raceUsed)))

-- ==============================================================
-- 5. day 边界：跨天重新计数
-- ==============================================================

state.today = '2026-12-10'
local nextDayUsed = IdentitySkill.Usage('CIDCAP', 'mining.ore')
local nextDayOk = IdentitySkill.Consume('CIDCAP', 'mining.ore', 300, 300)
check('day_boundary_resets_usage',
    nextDayUsed == 0 and nextDayOk == true,
    ('used=%s ok=%s'):format(tostring(nextDayUsed), tostring(nextDayOk)))
state.today = '2026-12-09'

-- ==============================================================
-- 6. BackfillMiners：miner 无行授予 / 已有行不动 / 非 miner 不授予
-- ==============================================================

state.miners = { 'CIDMINER1', 'CIDMINER2', 'CIDSUSP' }
putQual('CIDSUSP', 'mining', 'suspended')

local summary, backfillError = IdentitySkill.BackfillMiners('test')
check('backfill_scans_only_miners',
    summary and summary.scanned == 3 and backfillError == nil,
    ('scanned=%s err=%s'):format(
        tostring(summary and summary.scanned), tostring(backfillError)))
check('backfill_grants_missing_rows',
    summary and summary.granted == 2
        and state.quals[qualKey('CIDMINER1', 'mining')] ~= nil
        and state.quals[qualKey('CIDMINER1', 'mining')].status == 'active',
    ('granted=%s'):format(tostring(summary and summary.granted)))
check('backfill_uses_migration_issuer_and_evidence',
    state.quals[qualKey('CIDMINER1', 'mining')].issuer == 'migration:s5'
        and state.quals[qualKey('CIDMINER1', 'mining')].evidence_ref == 's5:backfill',
    ('issuer=%s evidence=%s'):format(
        tostring(state.quals[qualKey('CIDMINER1', 'mining')].issuer),
        tostring(state.quals[qualKey('CIDMINER1', 'mining')].evidence_ref)))
check('backfill_skips_existing_without_reviving',
    summary and summary.skipped == 1
        and state.quals[qualKey('CIDSUSP', 'mining')].status == 'suspended',
    ('skipped=%s status=%s'):format(
        tostring(summary and summary.skipped),
        tostring(state.quals[qualKey('CIDSUSP', 'mining')].status)))

local second, secondError = IdentitySkill.BackfillMiners('test')
check('backfill_is_idempotent',
    second and second.granted == 0 and second.skipped == 3 and secondError == nil,
    ('granted=%s skipped=%s err=%s'):format(
        tostring(second and second.granted), tostring(second and second.skipped),
        tostring(secondError)))

-- 审计只放计数：context 里不能出现任何 citizenid。
local lastAudit = state.audits[#state.audits]
local auditBlob = tostring(lastAudit and lastAudit.context)
local leaked = false
for _, cid in ipairs({ 'CIDMINER1', 'CIDMINER2', 'CIDSUSP' }) do
    if auditBlob:find(cid, 1, true) then leaked = true end
end
check('backfill_audit_is_counts_only',
    lastAudit ~= nil
        and lastAudit.verb == 'identity.skill.backfill'
        and auditBlob:find('"scanned":3', 1, true) ~= nil
        and auditBlob:find('"granted":0', 1, true) ~= nil
        and not leaked,
    auditBlob)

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
