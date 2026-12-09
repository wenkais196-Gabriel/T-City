-- server/administration.lua — S7（#545）市长预算
--
-- 决策 Q3=A：
--   * `city.budget.spend` 先走 Can()（city office + rank>=Mayor + city 辖区）；
--   * 单笔 > per_spend、当日累计 + 本笔 > per_day 一律拒绝（不 clamp）；
--   * 当日累计 = authority_audit 中 verb='city.budget.spend' 且 decision='allow'
--     的 context_json.amount 之和（DB 派生，跨重启不清零）；
--   * 余额仍只由 qb-core 的 `City.Spend` 写：本文件只调
--     `exports['qb-core']:CityTreasurySpend`，**不碰 bank_accounts**；
--   * 成功后写 authority_audit（amount + office 快照），context 不含 PII。
--
-- admin `/cityfund spend` 保持旁路：它不调本文件、不写 authority_audit，
-- 因此不占市长日额度（只有 city_treasury_audit 流水）。
--
-- 命令：/citybudget spend <amount> <reason>（任何玩家，Can 决定）
--       /citybudget balance（city office 或 admin，只读）

IdentityAdministration = IdentityAdministration or {}

local DEFAULT_PER_SPEND = 50000
local DEFAULT_PER_DAY = 200000

---读取 Config.Budget；缺失/畸形时退回 brief 的默认值。
---@return table { per_spend, per_day }
local function budgetCaps()
    local budget = type(Config) == 'table' and Config.Budget or nil
    local perSpend = type(budget) == 'table' and tonumber(budget.per_spend) or nil
    local perDay = type(budget) == 'table' and tonumber(budget.per_day) or nil
    return {
        per_spend = perSpend or DEFAULT_PER_SPEND,
        per_day = perDay or DEFAULT_PER_DAY,
    }
end

---纯 cap 校验（探针直接测）。金额必须是正整数；拒绝语义，不 clamp。
---@param amount any
---@param spentToday any
---@param budget table|nil
---@return boolean ok, number|string detail
function IdentityAdministration.CheckCaps(amount, spentToday, budget)
    local value = tonumber(amount)
    if not value or value ~= value or value == math.huge or value == -math.huge then
        return false, 'bad_amount'
    end
    if value <= 0 or value % 1 ~= 0 then
        return false, 'bad_amount'
    end
    local caps = type(budget) == 'table' and budget or budgetCaps()
    local perSpend = tonumber(caps.per_spend) or DEFAULT_PER_SPEND
    local perDay = tonumber(caps.per_day) or DEFAULT_PER_DAY
    if value > perSpend then
        return false, 'over_per_spend_cap'
    end
    local spent = tonumber(spentToday) or 0
    if spent < 0 then spent = 0 end
    if spent + value > perDay then
        return false, 'over_daily_cap'
    end
    return true, value
end

if type(Db) ~= 'table' or type(exports) ~= 'table' then
    return
end

local QBCore = exports['qb-core']:GetCoreObject()

local SQL_SUM_SPEND_TODAY = [[
SELECT COALESCE(SUM(CAST(JSON_UNQUOTE(JSON_EXTRACT(`context_json`, '$.amount'))
                         AS DECIMAL(20, 0))), 0) AS `total`
FROM `authority_audit`
WHERE `verb` = 'city.budget.spend'
  AND `decision` = 'allow'
  AND `created_at` >= CURDATE()
LIMIT 1
]]

local SQL_AUDIT = [[
INSERT IGNORE INTO `authority_audit`
    (`ref`, `actor_citizenid`, `actor_office_id`, `verb`,
     `target_type`, `target_id`, `decision`, `reason`, `context_json`)
VALUES (?, ?, NULLIF(?, 0), 'city.budget.spend', 'city_treasury', ?,
        'allow', 'spent', ?)
]]

local sequence = 0

local function reply(source, message)
    if source == 0 then
        print('[core-identity] ' .. message)
        return
    end
    TriggerClientEvent('QBCore:Notify', source, message, 'primary')
end

local function resolveActor(source)
    local player = QBCore.Functions.GetPlayer(tonumber(source) or 0)
    if not player or type(player.PlayerData) ~= 'table' then
        return nil
    end
    local metadata = type(player.PlayerData.metadata) == 'table'
        and player.PlayerData.metadata or {}
    local dutyOverride = nil
    if type(IdentityOffice) == 'table' and type(IdentityOffice.GetDuty) == 'function' then
        dutyOverride = IdentityOffice.GetDuty(player.PlayerData.citizenid)
    end
    return IdentityCore.ResolveActor(player.PlayerData, metadata.identity, dutyOverride)
end

local function isAdmin(source)
    if source == 0 then
        return true
    end
    local ok, allowed = pcall(function()
        return QBCore.Functions.HasPermission(source, 'admin')
    end)
    return ok and allowed == true
end

local function hasCityOffice(actor)
    local office = type(actor) == 'table' and actor.office or nil
    return type(office) == 'table'
        and office.status == 'active'
        and office.branch == 'administration'
        and office.agency == 'city'
end

-- 单航班：cap 是「先读当日总额、再放款」的 TOCTOU；同一服务器的命令协程会在
-- Db.Scalar 处让出，两个并发 spend 可能都读到旧总额。串行化后第二笔返回 busy，
-- 让调用方重试（宁可拒绝，也不超每日 cap）。
local spendInFlight = false

---当天 city.budget.spend 的 allow 总额（DB 派生）。错误返回 nil, err。
---@return number|nil total, string|nil err
local function sumSpentToday()
    local value, err = Db.Scalar(SQL_SUM_SPEND_TODAY, {})
    if err then
        return nil, err
    end
    return tonumber(value) or 0, nil
end

---写一条成功支出审计。context 只放白名单字段。
---@return boolean ok, string|nil err
local function writeSpendAudit(actor, office, ref, amount)
    local context = json.encode({
        from = false,
        to = 'spent',
        agency = office and office.agency or nil,
        rank = office and (office.rank_name or office.rank) or nil,
        jurisdiction = office and office.jurisdiction or nil,
        amount = amount,
    })
    local _, err = Db.Update(SQL_AUDIT, {
        ref,
        actor.citizenid,
        office and tonumber(office.office_id) or 0,
        ref,
        context,
    })
    if err then
        return false, err
    end
    return true, nil
end

---市长支出。cb(ok, detail, info)；不传 cb 时只打日志。
---@param source number
---@param amount any
---@param reason string|nil
---@param cb function|nil
---@return boolean dispatched
function IdentityAdministration.Spend(source, amount, reason, cb)
    local function finishSpend(ok, detail, info)
        spendInFlight = false
        if type(cb) == 'function' then
            pcall(cb, ok, detail, info)
        elseif not ok then
            print(('[core-identity] citybudget spend 失败：%s'):format(tostring(detail)))
        end
    end

    if spendInFlight then
        -- 不能用 finishSpend：它会把第一笔的 in-flight 标记清掉。
        if type(cb) == 'function' then
            pcall(cb, false, 'busy')
        else
            print('[core-identity] citybudget spend 失败：busy')
        end
        return false
    end
    spendInFlight = true

    local actor = resolveActor(source)
    if not actor or type(actor.citizenid) ~= 'string' or actor.citizenid == '' then
        finishSpend(false, 'no_player')
        return false
    end
    local decision, denyReason = IdentityCore.Can(
        actor, 'city.budget.spend', nil, { region = 'city' }, Config.Policy)
    if decision ~= 'allow' then
        finishSpend(false, denyReason or 'not_allowed')
        return false
    end

    local reasonText = type(reason) == 'string' and reason:match('^%s*(.-)%s*$') or ''
    if reasonText == '' then
        finishSpend(false, 'bad_reason')
        return false
    end
    if #reasonText > 96 then
        reasonText = reasonText:sub(1, 96)
    end

    local spent, sumError = sumSpentToday()
    if spent == nil then
        finishSpend(false, 'db_error', { err = sumError })
        return false
    end

    local capsOk, capDetail = IdentityAdministration.CheckCaps(amount, spent)
    if not capsOk then
        finishSpend(false, capDetail)
        return false
    end
    local value = capDetail

    sequence = sequence + 1
    local ref = IdentityCore.AuditRef(
        'citybudget', actor.citizenid, os.time(), sequence)
    local office = type(actor.office) == 'table' and actor.office or nil
    local actorLabel = actor.citizenid
    local function onSpent(ok, err, info)
        if not ok then
            finishSpend(false, err or 'citytreasury_failed', info)
            return
        end
        local audited = writeSpendAudit(actor, office, ref, value)
        local auditError = nil
        if not audited then
            auditError = 'audit_failed'
        end
        finishSpend(true, nil, {
            ref = info and info.ref or ref,
            amount = value,
            balance_after = info and info.balance_after or nil,
            audit_error = auditError,
        })
    end

    local called, dispatched = pcall(function()
        return exports['qb-core']:CityTreasurySpend(
            value, reasonText, ref, actorLabel, onSpent)
    end)
    if not called then
        finishSpend(false, 'city_treasury_unavailable')
        return false
    end
    return dispatched ~= false
end

---只读余额：city office 或 admin。
---@param source number
---@param cb function(ok:boolean, detail:string|nil, balance:number|nil)
function IdentityAdministration.Balance(source, cb)
    local function finishBalance(ok, detail, balance)
        if type(cb) == 'function' then
            pcall(cb, ok, detail, balance)
        end
    end

    if not isAdmin(source) and not hasCityOffice(resolveActor(source)) then
        finishBalance(false, 'not_authorized')
        return
    end

    local called = pcall(function()
        return exports['qb-core']:CityTreasuryBalance(function(balance, err)
            if err or balance == nil then
                finishBalance(false, err or 'balance_unavailable')
                return
            end
            finishBalance(true, nil, tonumber(balance) or 0)
        end)
    end)
    if not called then
        finishBalance(false, 'city_treasury_unavailable')
    end
end

-- ==============================================================
-- 命令：/citybudget spend <amount> <reason> | /citybudget balance
-- 注册成 user（任何玩家可以敲）；真正的授权在 Can() 里。
-- ==============================================================

local function joinFrom(args, first)
    local parts = {}
    for index = first, #args do
        parts[#parts + 1] = tostring(args[index])
    end
    return table.concat(parts, ' ')
end

QBCore.Commands.Add('citybudget',
    '市长预算：/citybudget spend <amount> <reason> | /citybudget balance',
    {
        { name = 'action', help = 'spend | balance' },
        { name = 'amount', help = '金额（spend）' },
        { name = 'reason', help = '用途（spend）' },
    },
    true,
    function(source, args)
        local action = tostring(args[1] or ''):lower()
        if action == 'spend' then
            local amount = tonumber(args[2])
            local reason = joinFrom(args, 3)
            if not amount or reason == '' then
                reply(source, '用法：/citybudget spend <amount> <reason>')
                return
            end
            IdentityAdministration.Spend(source, amount, reason, function(ok, detail, info)
                if not ok then
                    reply(source, ('❌ 预算支出失败：%s'):format(tostring(detail)))
                    return
                end
                -- 金额只用 $%s：预算金额是整数，但 $%d 会被 money-format 闸门判红。
                reply(source, ('✅ 市政支出 $%s：%s（ref: %s）'):format(
                    tostring(tonumber(info and info.amount) or amount),
                    reason,
                    tostring(info and info.ref or '-')))
            end)
            return
        end
        if action == 'balance' then
            IdentityAdministration.Balance(source, function(ok, detail, balance)
                if not ok then
                    reply(source, ('❌ 读取市政余额失败：%s'):format(tostring(detail)))
                    return
                end
                reply(source, ('🏛️ 市政余额：$%s'):format(tostring(balance or 0)))
            end)
            return
        end
        reply(source, '用法：/citybudget spend <amount> <reason> | /citybudget balance')
    end,
    'user')
