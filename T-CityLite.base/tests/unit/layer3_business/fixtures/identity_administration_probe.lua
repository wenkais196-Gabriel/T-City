-- identity_administration_probe.lua — S7（#545）市长预算 + 财政监管探针
--
-- 用法:
--   lua5.4 identity_administration_probe.lua <core-identity 资源目录>
--
-- 做法：真加载 config.lua + config/{agencies,legal,administration,treasury,policy}.lua
-- + server/identity.lua + server/can.lua + server/administration.lua + server/treasury.lua。
-- 假 Db / 假 qb-core 导出覆盖：
--   * cap 纯函数（单笔 / 每日 / 非法金额）；
--   * Spend 的 Can、cap、CityTreasurySpend 调用与 authority_audit 快照；
--   * treasury Audit 只读；SetRate 只写 world_state + 审计；
--   * 所有执行过的 SQL 都不含 bank_accounts 写。
--
-- 输出最后一行 JSON：{ ok, failed, results = [{ name, ok, detail }] }。

local RESOURCE = arg[1]
if not RESOURCE then
    error('用法: lua5.4 identity_administration_probe.lua <core-identity 资源目录>')
end

local function loadSource(relative)
    local path = RESOURCE .. '/' .. relative
    local chunk, err = loadfile(path)
    assert(chunk, '无法加载 ' .. path .. ': ' .. tostring(err))
    return chunk()
end

-- ==============================================================
-- 0. 假 json / Db / QBCore / exports
-- ==============================================================

local function encodeJson(value)
    if type(value) == 'table' then
        local keys = {}
        for key in pairs(value) do keys[#keys + 1] = key end
        table.sort(keys)
        local parts = {}
        for _, key in ipairs(keys) do
            parts[#parts + 1] = ('"%s":%s'):format(tostring(key), encodeJson(value[key]))
        end
        return '{' .. table.concat(parts, ',') .. '}'
    elseif type(value) == 'string' then
        return ('%q'):format(value)
    elseif type(value) == 'boolean' or type(value) == 'number' then
        return tostring(value)
    end
    return 'null'
end

json = { encode = encodeJson, decode = function() return nil end }

local state = {
    spentToday = 0,
    recentRows = {},
    balance = 0,
    balanceError = nil,
    spendResult = 'ok',
    spendHold = false,
    pendingSpendCb = nil,
    previousRate = nil,
    stateWriteOk = true,
    spends = {},
    stateWrites = {},
    audits = {},
    auditRefs = {},
    sql = {},
    allSql = {},
}

Db = {}

local function remember(sql)
    state.sql[#state.sql + 1] = tostring(sql)
    state.allSql[#state.allSql + 1] = tostring(sql)
end

function Db.Scalar(sql, params)
    remember(sql)
    return state.spentToday, nil
end

function Db.Query(sql, params)
    remember(sql)
    if tostring(sql):find('city_treasury_audit', 1, true) then
        local rows = {}
        for _, row in ipairs(state.recentRows) do
            local copy = {}
            for key, value in pairs(row) do copy[key] = value end
            rows[#rows + 1] = copy
        end
        return rows, nil
    end
    return {}, nil
end

function Db.Update(sql, params)
    remember(sql)
    params = params or {}
    local text = tostring(sql)
    if text:find('authority_audit', 1, true) then
        local ref = params[1]
        if state.auditRefs[ref] then return 0, nil end
        state.auditRefs[ref] = true
        local row = {
            ref = ref,
            actor_citizenid = params[2],
            actor_office_id = params[3],
        }
        if text:find("'city.budget.spend'", 1, true) then
            -- 5 个占位符：ref, cid, office_id, target_id, context
            row.verb = 'city.budget.spend'
            row.target_id = params[4]
            row.context = params[5]
        elseif text:find("'world_state'", 1, true) then
            -- 8 个占位符：ref, cid, office_id, verb, target_id, decision, reason, context
            row.verb = params[4]
            row.target_id = params[5]
            row.decision = params[6]
            row.reason = params[7]
            row.context = params[8]
        else
            row.verb = params[4]
            row.target_id = params[5]
            row.context = params[6]
        end
        state.audits[#state.audits + 1] = row
        return 1, nil
    end
    return 1, nil
end

function Db.Insert(sql, params)
    remember(sql)
    return 1, nil
end

local players = {}
local adminSources = {}

local QBCore = {
    Functions = {
        GetPlayer = function(source)
            return players[tonumber(source) or 0]
        end,
        HasPermission = function(source)
            return adminSources[tonumber(source) or 0] == true
        end,
    },
    Commands = {
        Add = function() end,
    },
}

---FiveM 的 exports['res'] 是代理：`exports['res']:Method(...)` 不会把代理自己
---传给方法。假 exports 也用 __index 代理模拟这一点，否则探针会把 self 当第一个参数
---（看起来像“导出签名全错”）。
local function exportProxy(methods)
    return setmetatable({}, {
        __index = function(_, key)
            local fn = methods[key]
            if type(fn) ~= 'function' then return nil end
            return function(_, ...)
                return fn(...)
            end
        end,
    })
end

exports = {
    ['qb-core'] = exportProxy({
        GetCoreObject = function() return QBCore end,
        CityTreasurySpend = function(amount, reason, ref, actor, cb)
            state.spends[#state.spends + 1] = {
                amount = amount,
                reason = reason,
                ref = ref,
                actor = actor,
            }
            if state.spendHold then
                state.pendingSpendCb = cb
                return true
            end
            if state.spendResult ~= 'ok' then
                if cb then cb(false, state.spendResult) end
                return true
            end
            if cb then cb(true, nil, { ref = ref, balance_after = state.balance - amount }) end
            return true
        end,
        CityTreasuryBalance = function(cb)
            if cb then cb(state.balance, state.balanceError) end
            return true
        end,
    }),
    ['core-framework'] = exportProxy({
        service_world_state_GetRegionState = function(region, key)
            return state.previousRate
        end,
        service_world_state_SetRegionState = function(region, key, value, changedBy, cb)
            state.stateWrites[#state.stateWrites + 1] = {
                region = region,
                key = key,
                value = value,
                changedBy = changedBy,
            }
            if state.stateWriteOk then
                if cb then cb(true) end
            else
                if cb then cb(false, 'save_failed') end
            end
            return true
        end,
    }),
}

-- office.lua 的 DB 段不在本探针加载；只桩 duty（这些 verb duty=false）。
IdentityOffice = {
    GetDuty = function() return nil end,
}

-- ==============================================================
-- 1. 加载真实源码
-- ==============================================================

loadSource('config.lua')
loadSource('config/agencies.lua')
loadSource('config/legal.lua')
loadSource('config/administration.lua')
loadSource('config/treasury.lua')
loadSource('config/policy.lua')
loadSource('server/identity.lua')
loadSource('server/can.lua')
loadSource('server/administration.lua')
loadSource('server/treasury.lua')

assert(type(IdentityAdministration) == 'table', 'administration.lua 没有导出 IdentityAdministration')
assert(type(IdentityAdministration.CheckCaps) == 'function', '缺少 CheckCaps')
assert(type(IdentityAdministration.Spend) == 'function', '缺少 Spend')
assert(type(IdentityTreasury) == 'table', 'treasury.lua 没有导出 IdentityTreasury')
assert(type(IdentityTreasury.Audit) == 'function', '缺少 Audit')
assert(type(IdentityTreasury.SetRate) == 'function', '缺少 SetRate')

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = {
        name = name,
        ok = ok and true or false,
        detail = tostring(detail or ''),
    }
end

local function officeRow(officeId, branch, agency, rankName, rank, jurisdiction)
    return {
        office_id = officeId,
        ref = 'probe:office:' .. tostring(officeId),
        branch = branch,
        agency = agency,
        rank = rank,
        rank_name = rankName,
        jurisdiction = jurisdiction,
        status = 'active',
    }
end

local function setPlayer(source, citizenid, office)
    players[source] = {
        PlayerData = {
            citizenid = citizenid,
            job = { name = 'unemployed', grade = { level = 0 }, onduty = false },
            metadata = {
                identity = {
                    class = office and 'public_office' or 'civilian',
                    office = office,
                    orgs = {},
                    quals = {},
                },
            },
        },
    }
end

local function resetRun()
    state.spentToday = 0
    state.recentRows = {}
    state.balance = 0
    state.balanceError = nil
    state.spendResult = 'ok'
    state.spendHold = false
    state.pendingSpendCb = nil
    state.previousRate = nil
    state.stateWriteOk = true
    state.spends = {}
    state.stateWrites = {}
    state.audits = {}
    state.auditRefs = {}
    state.sql = {}
    players = {}
    adminSources = {}
end

-- ==============================================================
-- 2. cap 纯函数
-- ==============================================================

check('caps_allow_below_limits',
    IdentityAdministration.CheckCaps(30000, 100000) == true,
    '30000/100000')

check('caps_allow_exactly_per_spend',
    IdentityAdministration.CheckCaps(50000, 0) == true,
    '50000 exact')

local okOverSpend, overSpendReason = IdentityAdministration.CheckCaps(50001, 0)
check('caps_reject_over_per_spend',
    okOverSpend == false and overSpendReason == 'over_per_spend_cap',
    ('ok=%s reason=%s'):format(tostring(okOverSpend), tostring(overSpendReason)))

local okOverDay, overDayReason = IdentityAdministration.CheckCaps(50000, 150001)
check('caps_reject_over_daily',
    okOverDay == false and overDayReason == 'over_daily_cap',
    ('ok=%s reason=%s'):format(tostring(okOverDay), tostring(overDayReason)))

check('caps_allow_exactly_per_day',
    IdentityAdministration.CheckCaps(50000, 150000) == true,
    '50000 + 150000 = 200000')

-- 括号截断多返回值：只保留 ok（否则最后一个调用会把 reason 也塞进数组）。
local badAmounts = {
    (IdentityAdministration.CheckCaps(0, 0)),
    (IdentityAdministration.CheckCaps(-1, 0)),
    (IdentityAdministration.CheckCaps(1.5, 0)),
    (IdentityAdministration.CheckCaps('abc', 0)),
    (IdentityAdministration.CheckCaps(0 / 0, 0)),
}
local allBad = true
for _, pair in ipairs(badAmounts) do
    if pair ~= false then allBad = false end
end
check('caps_reject_bad_amount', allBad, '0/-1/1.5/abc/NaN')

-- ==============================================================
-- 3. 市长预算 Spend
-- ==============================================================

resetRun()
setPlayer(1, 'CIDMAYOR0001', officeRow(1, 'administration', 'city', 'Mayor', 2, 'city'))
state.spentToday = 10000
local spendResult = nil
IdentityAdministration.Spend(1, 30000, 'roads repair', function(ok, detail, info)
    spendResult = { ok = ok, detail = detail, info = info }
end)
local spendRow = state.spends[1] or {}
local spendAudit = state.audits[1] or {}
check('spend_below_caps_calls_treasury',
    spendResult and spendResult.ok == true
        and #state.spends == 1
        and spendRow.amount == 30000
        and spendRow.reason == 'roads repair'
        and spendRow.actor == 'CIDMAYOR0001'
        and type(spendRow.ref) == 'string' and spendRow.ref ~= '',
    ('ok=%s amount=%s actor=%s ref=%s'):format(
        tostring(spendResult and spendResult.ok), tostring(spendRow.amount),
        tostring(spendRow.actor), tostring(spendRow.ref)))

check('spend_writes_audit_with_office_snapshot',
    #state.audits == 1
        and spendAudit.verb == 'city.budget.spend'
        and spendAudit.actor_citizenid == 'CIDMAYOR0001'
        and tonumber(spendAudit.actor_office_id) == 1
        and type(spendAudit.context) == 'string'
        and spendAudit.context:find('"amount":30000', 1, true) ~= nil
        and spendAudit.context:find('"agency":"city"', 1, true) ~= nil
        and spendAudit.context:find('"rank":"Mayor"', 1, true) ~= nil
        and spendAudit.context:find('"jurisdiction":"city"', 1, true) ~= nil
        and spendAudit.context:find('citizenid', 1, true) == nil,
    ('rows=%d context=%s'):format(#state.audits, tostring(spendAudit.context)))

resetRun()
setPlayer(2, 'CIDCIVILIAN01', nil)
local civilianResult = nil
IdentityAdministration.Spend(2, 1000, 'x', function(ok, detail)
    civilianResult = { ok = ok, detail = detail }
end)
check('spend_without_office_is_denied',
    civilianResult and civilianResult.ok == false
        and civilianResult.detail == 'no_office'
        and #state.spends == 0,
    ('ok=%s detail=%s calls=%d'):format(
        tostring(civilianResult and civilianResult.ok),
        tostring(civilianResult and civilianResult.detail), #state.spends))

resetRun()
setPlayer(3, 'CIDMAYOR0003', officeRow(3, 'administration', 'city', 'Mayor', 2, 'city'))
local overSpendResult = nil
IdentityAdministration.Spend(3, 50001, 'x', function(ok, detail)
    overSpendResult = { ok = ok, detail = detail }
end)
check('spend_over_per_spend_does_not_call_treasury',
    overSpendResult and overSpendResult.ok == false
        and overSpendResult.detail == 'over_per_spend_cap'
        and #state.spends == 0 and #state.audits == 0,
    ('detail=%s calls=%d'):format(
        tostring(overSpendResult and overSpendResult.detail), #state.spends))

resetRun()
setPlayer(4, 'CIDMAYOR0004', officeRow(4, 'administration', 'city', 'Mayor', 2, 'city'))
state.spentToday = 190000
local overDayResult = nil
IdentityAdministration.Spend(4, 20000, 'x', function(ok, detail)
    overDayResult = { ok = ok, detail = detail }
end)
check('spend_over_daily_does_not_call_treasury',
    overDayResult and overDayResult.ok == false
        and overDayResult.detail == 'over_daily_cap'
        and #state.spends == 0 and #state.audits == 0,
    ('detail=%s calls=%d'):format(
        tostring(overDayResult and overDayResult.detail), #state.spends))

resetRun()
setPlayer(5, 'CIDMAYOR0005', officeRow(5, 'administration', 'city', 'Mayor', 2, 'city'))
state.spendResult = 'insufficient_or_missing'
local failedSpend = nil
IdentityAdministration.Spend(5, 1000, 'x', function(ok, detail)
    failedSpend = { ok = ok, detail = detail }
end)
check('spend_treasury_failure_writes_no_audit',
    failedSpend and failedSpend.ok == false
        and failedSpend.detail == 'insufficient_or_missing'
        and #state.audits == 0,
    ('detail=%s audits=%d'):format(
        tostring(failedSpend and failedSpend.detail), #state.audits))

-- 并发 cap 守卫：第一笔挂起时第二笔必须 busy；释放第一笔后可以再花。
resetRun()
setPlayer(14, 'CIDMAYOR0014', officeRow(14, 'administration', 'city', 'Mayor', 2, 'city'))
state.spendHold = true
local firstPending = nil
local firstDispatched = IdentityAdministration.Spend(14, 1000, 'first', function(ok, detail)
    firstPending = { ok = ok, detail = detail }
end)
local busyResult = nil
local busyDispatched = IdentityAdministration.Spend(14, 1000, 'second', function(ok, detail)
    busyResult = { ok = ok, detail = detail }
end)
check('spend_concurrent_is_busy',
    firstDispatched == true and busyDispatched == false
        and busyResult and busyResult.ok == false and busyResult.detail == 'busy'
        and #state.spends == 1,
    ('first=%s busy=%s detail=%s calls=%d'):format(
        tostring(firstDispatched), tostring(busyDispatched),
        tostring(busyResult and busyResult.detail), #state.spends))

-- 释放第一笔（失败回调）→ in-flight 标记清掉；第三笔可以正常派发。
state.spendHold = false
if state.pendingSpendCb then
    state.pendingSpendCb(false, 'released')
end
local thirdDispatched = IdentityAdministration.Spend(14, 1000, 'third', function() end)
check('spend_after_release_is_not_busy',
    thirdDispatched == true and #state.spends == 2,
    ('dispatched=%s calls=%d'):format(tostring(thirdDispatched), #state.spends))

-- 余额：city office / admin 可读，平民拒绝。
resetRun()
setPlayer(6, 'CIDMAYOR0006', officeRow(6, 'administration', 'city', 'Clerk', 0, 'city'))
state.balance = 123456
local officeBalance = nil
IdentityAdministration.Balance(6, function(ok, detail, balance)
    officeBalance = { ok = ok, detail = detail, balance = balance }
end)
check('balance_city_office_allowed',
    officeBalance and officeBalance.ok == true and officeBalance.balance == 123456,
    ('ok=%s balance=%s'):format(
        tostring(officeBalance and officeBalance.ok),
        tostring(officeBalance and officeBalance.balance)))

resetRun()
setPlayer(7, 'CIDCIVILIAN07', nil)
local adminBalance = nil
adminSources[7] = true
IdentityAdministration.Balance(7, function(ok, detail, balance)
    adminBalance = { ok = ok, detail = detail, balance = balance }
end)
check('balance_admin_allowed',
    adminBalance and adminBalance.ok == true,
    ('ok=%s'):format(tostring(adminBalance and adminBalance.ok)))

resetRun()
setPlayer(8, 'CIDCIVILIAN08', nil)
local deniedBalance = nil
IdentityAdministration.Balance(8, function(ok, detail)
    deniedBalance = { ok = ok, detail = detail }
end)
check('balance_civilian_denied',
    deniedBalance and deniedBalance.ok == false
        and deniedBalance.detail == 'not_authorized',
    ('detail=%s'):format(tostring(deniedBalance and deniedBalance.detail)))

-- ==============================================================
-- 4. 财政监管
-- ==============================================================

resetRun()
setPlayer(9, 'CIDCIVILIAN09', nil)
local deniedAudit = nil
IdentityTreasury.Audit(9, function(ok, detail)
    deniedAudit = { ok = ok, detail = detail }
end)
check('treasury_audit_requires_office',
    deniedAudit and deniedAudit.ok == false and deniedAudit.detail == 'no_office',
    ('detail=%s'):format(tostring(deniedAudit and deniedAudit.detail)))

resetRun()
setPlayer(10, 'CIDAUDITOR001', officeRow(10, 'treasury', 'treasury', 'Auditor', 0, 'state'))
state.balance = 777000
state.recentRows = {
    { direction = 'in', entries = 3, total = 90000 },
    { direction = 'out', entries = 2, total = 40000 },
}
local auditResult = nil
IdentityTreasury.Audit(10, function(ok, detail, result)
    auditResult = { ok = ok, detail = detail, result = result }
end)
check('treasury_audit_returns_balance_and_flow',
    auditResult and auditResult.ok == true
        and auditResult.result.balance == 777000
        and #auditResult.result.recent == 2
        and state.spends[1] == nil,
    ('ok=%s balance=%s rows=%d'):format(
        tostring(auditResult and auditResult.ok),
        tostring(auditResult and auditResult.result and auditResult.result.balance),
        auditResult and auditResult.result and #auditResult.result.recent or -1))

resetRun()
setPlayer(11, 'CIDAUDITOR011', officeRow(11, 'treasury', 'treasury', 'Auditor', 0, 'state'))
local deniedRate = nil
IdentityTreasury.SetRate(11, 5, function(ok, detail)
    deniedRate = { ok = ok, detail = detail }
end)
check('treasury_rate_requires_director',
    deniedRate and deniedRate.ok == false and deniedRate.detail == 'rank_too_low'
        and #state.stateWrites == 0,
    ('detail=%s writes=%d'):format(
        tostring(deniedRate and deniedRate.detail), #state.stateWrites))

resetRun()
setPlayer(12, 'CIDDIRECTOR12', officeRow(12, 'treasury', 'treasury', 'Director', 2, 'state'))
state.previousRate = 2.5
local rateResult = nil
IdentityTreasury.SetRate(12, 3.25, function(ok, detail, result)
    rateResult = { ok = ok, detail = detail, result = result }
end)
local stateWrite = state.stateWrites[1] or {}
local rateAudit = state.audits[1] or {}
check('treasury_set_rate_writes_world_state',
    rateResult and rateResult.ok == true
        and #state.stateWrites == 1
        and stateWrite.region == 'state'
        and stateWrite.key == 'treasury_rate'
        and stateWrite.value == 3.25
        and stateWrite.changedBy == 'CIDDIRECTOR12',
    ('ok=%s region=%s key=%s value=%s by=%s'):format(
        tostring(rateResult and rateResult.ok), tostring(stateWrite.region),
        tostring(stateWrite.key), tostring(stateWrite.value),
        tostring(stateWrite.changedBy)))

check('treasury_set_rate_writes_audit_snapshot',
    #state.audits == 1
        and rateAudit.verb == 'treasury.rate.set'
        and tonumber(rateAudit.actor_office_id) == 12
        and type(rateAudit.context) == 'string'
        and rateAudit.context:find('"from":2.5', 1, true) ~= nil
        and rateAudit.context:find('"to":3.25', 1, true) ~= nil
        and rateAudit.context:find('"agency":"treasury"', 1, true) ~= nil
        and rateAudit.context:find('"rank":"Director"', 1, true) ~= nil
        and rateAudit.context:find('citizenid', 1, true) == nil,
    ('rows=%d context=%s'):format(#state.audits, tostring(rateAudit.context)))

resetRun()
setPlayer(13, 'CIDDIRECTOR13', officeRow(13, 'treasury', 'treasury', 'Director', 2, 'state'))
local badRates = { 101, -1, 'abc' }
local allBadRates = true
for _, pct in ipairs(badRates) do
    local seen = nil
    IdentityTreasury.SetRate(13, pct, function(ok, detail)
        seen = { ok = ok, detail = detail }
    end)
    if not seen or seen.ok ~= false or seen.detail ~= 'bad_rate' then
        allBadRates = false
    end
end
check('treasury_set_rate_rejects_bad_rate',
    allBadRates and #state.stateWrites == 0,
    ('writes=%d'):format(#state.stateWrites))

-- 只读铁律：treasury 的余额读取只走 owner 导出，任何 SQL 都不许出现 bank_accounts
-- （写就更不行）。反向注入在 Python 测试里追加一条 UPDATE 验证本用例会红。
local function bankTableProblems(sqlList)
    local problems = {}
    for _, sql in ipairs(sqlList) do
        local text = tostring(sql)
        if text:lower():find('bank_accounts', 1, true) then
            problems[#problems + 1] = text
        end
    end
    return problems
end
check('treasury_never_touches_bank_accounts',
    #bankTableProblems(state.allSql) == 0,
    ('sql=%d'):format(#state.allSql))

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
