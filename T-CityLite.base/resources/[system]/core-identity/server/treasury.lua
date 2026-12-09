-- server/treasury.lua — S7（#545）州财政监管
--
-- 决策 Q4=A：
--   * `treasury.audit` 只读：余额走 `exports['qb-core']:CityTreasuryBalance`
--     （city_treasury 的唯一 owner），流水只 SELECT `city_treasury_audit`；
--     本文件没有任何 UPDATE bank_accounts / INSERT bank_accounts；
--   * `treasury.rate.set` 只写 `world_state`（region_id='state'、
--     state_key='treasury_rate'）与 authority_audit，**永不写余额**；
--   * 费率只是政策值，不自动改利息（没有消费者；见 CHANGELOG/手册）。
--
-- 命令：/treasury audit、/treasury rate <pct>（Can 决定，注册成 user）。

IdentityTreasury = IdentityTreasury or {}

---费率校验：0–100 的数字（允许两位小数）。非法返回 nil。
---@param pct any
---@return number|nil
function IdentityTreasury.ValidateRate(pct)
    local value = tonumber(pct)
    if not value or value ~= value or value == math.huge or value == -math.huge then
        return nil
    end
    if value < 0 or value > 100 then
        return nil
    end
    return value
end

if type(Db) ~= 'table' or type(exports) ~= 'table' then
    return
end

local QBCore = exports['qb-core']:GetCoreObject()

local RATE_REGION = 'state'
local RATE_KEY = 'treasury_rate'

-- 只读流水摘要：最近 30 天按方向计数/求和。city_treasury_audit 的 owner 是 qb-core，
-- 这里只 SELECT，不写。LIMIT 防止异常数据把命令输出撑爆。
local SQL_RECENT_FLOW = [[
SELECT `direction`, COUNT(*) AS `entries`, COALESCE(SUM(`amount`), 0) AS `total`
FROM `city_treasury_audit`
WHERE `created_at` >= DATE_SUB(NOW(), INTERVAL 30 DAY)
GROUP BY `direction`
ORDER BY `direction`
LIMIT 10
]]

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

local function can(source, verb)
    local actor = resolveActor(source)
    if not actor or type(actor.citizenid) ~= 'string' or actor.citizenid == '' then
        return false, 'no_player', nil
    end
    local decision, reason = IdentityCore.Can(
        actor, verb, nil, { region = RATE_REGION }, Config.Policy)
    return decision == 'allow', reason, actor
end

---写财政动作审计。context 只放白名单字段（from/to 是费率值，不是 PII）。
---@param actor table
---@param verb string
---@param fromValue any
---@param toValue any
---@param decision string
---@param reason string
---@return boolean ok, string|nil err
local function writeAudit(actor, verb, fromValue, toValue, decision, reason)
    local office = type(actor.office) == 'table' and actor.office or nil
    local context = json.encode({
        from = fromValue,
        to = toValue,
        agency = office and office.agency or nil,
        rank = office and (office.rank_name or office.rank) or nil,
        jurisdiction = office and office.jurisdiction or nil,
    })
    local ref = IdentityCore.AuditRef(
        'treasury', verb, actor.citizenid or '-', os.time(),
        tostring(fromValue), tostring(toValue))
    local _, err = Db.Update([[
INSERT IGNORE INTO `authority_audit`
    (`ref`, `actor_citizenid`, `actor_office_id`, `verb`,
     `target_type`, `target_id`, `decision`, `reason`, `context_json`)
VALUES (?, ?, NULLIF(?, 0), ?, 'world_state', ?, ?, ?, ?)
]], {
        ref,
        actor.citizenid,
        office and tonumber(office.office_id) or 0,
        verb,
        RATE_KEY,
        decision,
        reason,
        context,
    })
    if err then
        return false, err
    end
    return true, nil
end

-- ==============================================================
-- 只读审计
-- ==============================================================

---财政审计：Can('treasury.audit') + 余额（owner 导出）+ 最近流水摘要（只读 SQL）。
---cb(ok, detail, { balance = number, recent = rows })
---@param source number
---@param cb function|nil
function IdentityTreasury.Audit(source, cb)
    local function finishAudit(ok, detail, result)
        if type(cb) == 'function' then
            pcall(cb, ok, detail, result)
        end
    end

    local allowed, reason = can(source, 'treasury.audit')
    if not allowed then
        finishAudit(false, reason or 'not_allowed')
        return
    end

    local rows, queryError = Db.Query(SQL_RECENT_FLOW, {})
    if not rows then
        finishAudit(false, queryError or 'db_error')
        return
    end

    local called = pcall(function()
        return exports['qb-core']:CityTreasuryBalance(function(balance, err)
            if err or balance == nil then
                finishAudit(false, err or 'balance_unavailable')
                return
            end
            finishAudit(true, nil, {
                balance = tonumber(balance) or 0,
                recent = rows,
            })
        end)
    end)
    if not called then
        finishAudit(false, 'city_treasury_unavailable')
    end
end

-- ==============================================================
-- 费率：只写 world_state + 审计
-- ==============================================================

---设置 treasury_rate。绝不写 bank_accounts；费率不自动改利息。
---cb(ok, detail, { rate = number, previous = number|nil })
---@param source number
---@param pct any
---@param cb function|nil
function IdentityTreasury.SetRate(source, pct, cb)
    local function finishRate(ok, detail, result)
        if type(cb) == 'function' then
            pcall(cb, ok, detail, result)
        end
    end

    local allowed, reason, actor = can(source, 'treasury.rate.set')
    if not allowed then
        finishRate(false, reason or 'not_allowed')
        return
    end

    local value = IdentityTreasury.ValidateRate(pct)
    if value == nil then
        finishRate(false, 'bad_rate')
        return
    end

    local previous = nil
    pcall(function()
        previous = exports['core-framework']:service_world_state_GetRegionState(
            RATE_REGION, RATE_KEY)
    end)

    local called = pcall(function()
        return exports['core-framework']:service_world_state_SetRegionState(
            RATE_REGION, RATE_KEY, value, actor.citizenid,
            function(ok, code)
                if not ok then
                    finishRate(false, code or 'state_write_failed')
                    return
                end
                local audited = writeAudit(
                    actor, 'treasury.rate.set', previous, value, 'allow', 'rate_set')
                local auditError = nil
                if not audited then
                    auditError = 'audit_failed'
                end
                finishRate(true, nil, {
                    rate = value,
                    previous = previous,
                    audit_error = auditError,
                })
            end)
    end)
    if not called then
        finishRate(false, 'world_state_unavailable')
    end
end

-- ==============================================================
-- 命令：/treasury audit | /treasury rate <pct>
-- 注册成 user（Can 决定）；source=0 控制台没有 office，会被 Can 拒绝。
-- ==============================================================

QBCore.Commands.Add('treasury',
    '财政监管：/treasury audit | /treasury rate <pct>',
    {
        { name = 'action', help = 'audit | rate' },
        { name = 'pct', help = '费率 0–100（rate）' },
    },
    true,
    function(source, args)
        local action = tostring(args[1] or ''):lower()
        if action == 'audit' then
            IdentityTreasury.Audit(source, function(ok, detail, result)
                if not ok then
                    reply(source, ('❌ 财政审计失败：%s'):format(tostring(detail)))
                    return
                end
                reply(source, ('🏦 市政余额：$%s'):format(tostring(result.balance or 0)))
                for _, row in ipairs(result.recent or {}) do
                    local direction = row.direction == 'in' and '入账' or '支出'
                    reply(source, ('  - 近30天%s：%d 笔 / $%s'):format(
                        direction,
                        tonumber(row.entries) or 0,
                        tostring(tonumber(row.total) or 0)))
                end
            end)
            return
        end
        if action == 'rate' then
            local pct = tonumber(args[2])
            if not pct then
                reply(source, '用法：/treasury rate <pct>')
                return
            end
            IdentityTreasury.SetRate(source, pct, function(ok, detail, result)
                if not ok then
                    reply(source, ('❌ 设置费率失败：%s'):format(tostring(detail)))
                    return
                end
                reply(source, ('✅ treasury_rate = %s%%（prev: %s）'):format(
                    tostring(result.rate),
                    tostring(result.previous or 'nil')))
            end)
            return
        end
        reply(source, '用法：/treasury audit | /treasury rate <pct>')
    end,
    'user')
