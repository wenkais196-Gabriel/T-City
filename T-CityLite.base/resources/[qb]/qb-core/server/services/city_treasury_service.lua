-- ============================================================================
-- CityTreasuryService — 市政账户（S3 / #434）
-- ============================================================================
-- 存储：`bank_accounts` 的 `account_type = 'city'` + `account_name = 'city_treasury'`。
-- **为什么复用而不是新建 city_treasury 表**：
--   1) qb-banking 启动时 `SELECT * FROM bank_accounts` 全量载入 `Accounts`，
--      `GetAccount` / `GetAccountBalance` / `AddMoney` / `RemoveMoney` 立即可用；
--      玩家 UI 的 `CanUseAccount` 对 city 类型 fail closed，市政账户不会出现在
--      玩家自己的账户列表里（刻意边界）；管理面/手机端按 `account_type='city'` 取。
--   2) 三个余额出口已经存在，规则与新表相比不需要复制一份；
--   3) 新建同构表会让公共资金变成第三套账本（`org_treasury` 已是第二套）。
-- 代价：`account_balance` 是 int(11)，约 21 亿上限；跨过该量级前应先迁移列类型。
--
-- 变更流水：`city_treasury_audit.ref` 是唯一键 —— Deposit/Spend 重放不会二次改余额。
-- 注意本仓 oxmysql 后端没有 `transaction` 导出，审计行与余额更新不是跨表原子操作：
-- 先写审计（claim ref）→ 再改余额；余额失败时删审计行让调用方可重试。进程在两步之间
-- 崩溃会留下 `balance_after = NULL` 的审计行，重放按“已受理”处理（宁可不重复入账，
-- 也不凭空多钱）。这是无事务后端的既定取舍，不是遗漏。
--
-- 金额入口统一走 `_G.Bus.SecurityService.ValidateAmount`（唯一实现，拒绝而不是 clamp）。
-- 本文件不新增 net event；`/cityfund` 只有 source=0 或 admin。
-- ============================================================================

-- 局部实现表命名为 City：公开契约仍是 `_G.Bus.CityTreasury.Deposit / .Spend`。
-- （tests/unit/layer3_business 的“净增组织货币点”闸门用 `Treasury.Deposit` 字面量
--  扫描 custom-industry；本服务是**市政**账户，不是组织金库，不应被登记进那张表。）
local City = {}

local CITY_ACCOUNT = 'city_treasury'
local CITY_ACCOUNT_TYPE = 'city'
local MAX_REF_LEN = 96
local MAX_REASON_LEN = 96

-- ── DB 适配 ───────────────────────────────────────────────────────────
-- 与 LedgerService 同一形状：MySQL 不存在时返回结构化错误，不把 nil 调用抛给调用方。
-- 走 `MySQL[method]` 而不是逐处 `MySQL.xxx`，也让“DB 是否可用”只有一种判法。

--- oxmysql 的 `MySQL.insert/query/update` 是**可调用 table**（lib/MySQL.lua:90 用
--- setmetatable 包了 method/await，入口是 mt.__call），不是 function。
--- 只判 `type(fn) == 'function'` 会让真机上的市政入账一律 db_unavailable（#455，与 #444 同型）。
local function isCallable(fn)
    if type(fn) == 'function' then return true end
    if type(fn) == 'table' then
        local mt = getmetatable(fn)
        return mt ~= nil and type(mt.__call) == 'function'
    end
    return false
end

local function dbFn(method)
    if type(MySQL) ~= 'table' then return nil end
    local fn = MySQL[method]
    if not isCallable(fn) then return nil end
    return fn
end

local function safeCall(fn, ...)
    if not isCallable(fn) then return end
    pcall(fn, ...)
end

local function say(message)
    print('[CityTreasury] ' .. message)
end

---金额展示：整数不带小数点、小数两位（`%d` 遇到小数会直接抛 format 错）。
local function fmtMoney(value)
    local num = tonumber(value) or 0
    if num % 1 == 0 then
        return ('%d'):format(num)
    end
    return ('%.2f'):format(num)
end

---按 UTF-8 字符截断（金额/原因列是 utf8mb4，半个序列会直接写库失败）。
local function truncateUtf8(value, maxChars)
    if type(value) ~= 'string' then return nil end
    if utf8 and utf8.len then
        local ok, length = pcall(utf8.len, value)
        if ok and length then
            if length <= maxChars then return value end
            local offset = utf8.offset(value, maxChars + 1)
            if offset then return value:sub(1, offset - 1) end
            return value
        end
    end
    local cut = value:sub(1, maxChars)
    while #cut > 0 do
        local last = cut:byte(-1)
        if last < 0x80 then break end
        local start = #cut
        while start > 1 and cut:byte(start) >= 0x80 and cut:byte(start) < 0xC0 do
            start = start - 1
        end
        local lead = cut:byte(start)
        local needed = 1
        if lead >= 0xF0 then
            needed = 4
        elseif lead >= 0xE0 then
            needed = 3
        elseif lead >= 0xC0 then
            needed = 2
        end
        if #cut - start + 1 >= needed then break end
        cut = cut:sub(1, start - 1)
    end
    return cut
end

---金额校验：唯一实现是 SecurityService.ValidateAmount。拿不到服务时 fail closed。
local function validateAmount(amount, opts)
    local Security = _G.Bus and _G.Bus.SecurityService
    if type(Security) ~= 'table' or type(Security.ValidateAmount) ~= 'function' then
        say('⚠️ SecurityService 未注册，拒绝所有市政资金操作')
        return false, nil
    end
    return Security.ValidateAmount(amount, opts or {})
end

local function validateRef(ref)
    if type(ref) ~= 'string' or ref == '' then return nil end
    local cleaned = truncateUtf8(ref, MAX_REF_LEN)
    if not cleaned or cleaned == '' then return nil end
    return cleaned
end

-- ── 审计行（ref 幂等）─────────────────────────────────────────────────

---写入审计行；已存在同 ref 时回调 `duplicate`（不报错）。
---@param ref string 已清洗
---@param direction string 'in'|'out'
---@param amount number 整数
---@param reason string
---@param actor string|nil
---@param cb function(ok:boolean, state:string, detail:string|nil)
local function claimAudit(ref, direction, amount, reason, actor, cb)
    local insertFn = dbFn('insert')
    if not insertFn then
        safeCall(cb, false, 'db_unavailable', 'MySQL.insert 不可用')
        return false
    end

    local sql = 'INSERT IGNORE INTO city_treasury_audit '
        .. '(ref, direction, amount, reason, actor) VALUES (?, ?, ?, ?, ?)'
    -- oxmysql 用 msgpack 编码参数数组：末尾的 nil 会被当成"数组到此为止"，
    -- 于是 5 个占位符只收到 4 个参数 → ER_WRONG_ARGUMENTS → db_error。
    -- SinkService 调用时不带 actor（系统发起），这里统一落成 NULL 而不是丢参数。
    local ok, callErr = pcall(insertFn, sql, { ref, direction, amount, reason, actor or '' },
        function(result, err)
            if err then
                safeCall(cb, false, 'db_error', tostring(err))
                return
            end

            local affected = nil
            if type(result) == 'table' then affected = tonumber(result.affectedRows) end
            if affected == nil then affected = 1 end
            if affected >= 1 then
                safeCall(cb, true, 'inserted', nil)
                return
            end

            -- INSERT IGNORE 撞到 uniq_ref：区分“已完成的同 ref”与“从来不存在”。
            local queryFn = dbFn('query')
            if not queryFn then
                safeCall(cb, false, 'db_error', 'duplicate ref and query unavailable')
                return
            end
            pcall(queryFn,
                'SELECT balance_after FROM city_treasury_audit WHERE ref = ?',
                { ref },
                function(rows, queryErr)
                    if queryErr then
                        safeCall(cb, false, 'db_error', tostring(queryErr))
                        return
                    end
                    if type(rows) == 'table' and #rows > 0 then
                        safeCall(cb, true, 'duplicate', rows[1].balance_after)
                    else
                        safeCall(cb, false, 'db_error', 'duplicate reported but row missing')
                    end
                end)
        end)
    if not ok then
        safeCall(cb, false, 'db_error', tostring(callErr))
        return false
    end
    return true
end

---补偿：余额更新失败时撤掉本函数的审计 claim，允许调用方用同一 ref 重试。
local function releaseAudit(ref, cb)
    local updateFn = dbFn('update')
    if not updateFn then safeCall(cb) return false end
    local ok, err = pcall(updateFn,
        'DELETE FROM city_treasury_audit WHERE ref = ? AND balance_after IS NULL',
        { ref },
        function(_, callErr)
            if callErr then say(('releaseAudit failed ref=%s err=%s'):format(ref, tostring(callErr))) end
            safeCall(cb)
        end)
    if not ok then
        say(('releaseAudit pcall failed ref=%s err=%s'):format(ref, tostring(err)))
        safeCall(cb)
        return false
    end
    return true
end

---把最新余额写回审计行（尽力而为；失败只记日志，不影响已完成的资金动作）。
local function stampAuditBalance(ref, cb)
    local queryFn = dbFn('query')
    local updateFn = dbFn('update')
    if not queryFn or not updateFn then safeCall(cb) return end

    pcall(queryFn,
        'SELECT account_balance FROM bank_accounts WHERE account_name = ? AND account_type = ?',
        { CITY_ACCOUNT, CITY_ACCOUNT_TYPE },
        function(rows, queryErr)
            if queryErr or type(rows) ~= 'table' or #rows == 0 then
                safeCall(cb)
                return
            end
            local balance = tonumber(rows[1].account_balance)
            pcall(updateFn,
                'UPDATE city_treasury_audit SET balance_after = ? WHERE ref = ?',
                { balance, ref },
                function() safeCall(cb) end)
        end)
end

-- ── 公开 API ──────────────────────────────────────────────────────────

---市政入账（税改道的 80% 等）。
---@param amount number
---@param reason string
---@param ref string 幂等键
---@param cb function|nil cb(ok, err, info)
---@return boolean dispatched
function City.Deposit(amount, reason, ref, cb)
    local okAmount, cleaned = validateAmount(amount, { allowZero = false })
    if not okAmount then
        safeCall(cb, false, 'bad_amount')
        return false
    end
    local cleanedRef = validateRef(ref)
    if not cleanedRef then
        safeCall(cb, false, 'missing_ref')
        return false
    end

    local reasonText = truncateUtf8(reason or 'city_deposit', MAX_REASON_LEN) or 'city_deposit'

    return claimAudit(cleanedRef, 'in', cleaned, reasonText, nil, function(claimed, state, detail)
        if not claimed then
            safeCall(cb, false, state, detail)
            return
        end
        if state == 'duplicate' then
            -- 同 ref 重放：不碰余额，回调成功（幂等）。
            safeCall(cb, true, nil, { duplicate = true, balance_after = detail, ref = cleanedRef })
            return
        end

        local updateFn = dbFn('update')
        if not updateFn then
            releaseAudit(cleanedRef, function() safeCall(cb, false, 'db_unavailable') end)
            return
        end

        local updateOk, callErr = pcall(updateFn,
            'UPDATE bank_accounts SET account_balance = account_balance + ? '
            .. 'WHERE account_name = ? AND account_type = ?',
            { cleaned, CITY_ACCOUNT, CITY_ACCOUNT_TYPE },
            function(result, err)
                local affected = nil
                if type(result) == 'table' then affected = tonumber(result.affectedRows) end
                if err or (affected ~= nil and affected < 1) then
                    releaseAudit(cleanedRef, function()
                        safeCall(cb, false, 'account_unavailable')
                    end)
                    return
                end
                stampAuditBalance(cleanedRef, function()
                    safeCall(cb, true, nil, { ref = cleanedRef })
                end)
            end)
        if not updateOk then
            releaseAudit(cleanedRef, function() safeCall(cb, false, 'db_error', tostring(callErr)) end)
        end
    end)
end

---市政支出（仅管理员命令调用）。资金从市政账户扣除后写一条 city:out 流水。
---@param amount number
---@param reason string
---@param ref string 幂等键
---@param actor string|nil 操作者描述
---@param cb function|nil cb(ok, err, info)
---@return boolean dispatched
function City.Spend(amount, reason, ref, actor, cb)
    if type(actor) == 'function' then
        cb, actor = actor, nil
    end

    local okAmount, cleaned = validateAmount(amount, { allowZero = false })
    if not okAmount then
        safeCall(cb, false, 'bad_amount')
        return false
    end
    local cleanedRef = validateRef(ref)
    if not cleanedRef then
        safeCall(cb, false, 'missing_ref')
        return false
    end
    local reasonText = truncateUtf8(reason or 'city_spend', MAX_REASON_LEN) or 'city_spend'
    local actorText = truncateUtf8(actor, 64)

    return claimAudit(cleanedRef, 'out', cleaned, reasonText, actorText, function(claimed, state, detail)
        if not claimed then
            safeCall(cb, false, state, detail)
            return
        end
        if state == 'duplicate' then
            safeCall(cb, true, nil, { duplicate = true, balance_after = detail, ref = cleanedRef })
            return
        end

        local updateFn = dbFn('update')
        if not updateFn then
            releaseAudit(cleanedRef, function() safeCall(cb, false, 'db_unavailable') end)
            return
        end

        -- 余额守卫与扣款在同一条 UPDATE：affectedRows = 0 表示账户不存在或余额不足。
        local updateOk, callErr = pcall(updateFn,
            'UPDATE bank_accounts SET account_balance = account_balance - ? '
            .. 'WHERE account_name = ? AND account_type = ? AND account_balance >= ?',
            { cleaned, CITY_ACCOUNT, CITY_ACCOUNT_TYPE, cleaned },
            function(result, err)
                local affected = nil
                if type(result) == 'table' then affected = tonumber(result.affectedRows) end
                if err or (affected ~= nil and affected < 1) then
                    releaseAudit(cleanedRef, function()
                        safeCall(cb, false, 'insufficient_or_missing')
                    end)
                    return
                end

                -- 余额已经扣掉；流水失败不能把结果改成失败（否则管理员会重试二次扣款）。
                local Ledger = _G.Bus and _G.Bus.Ledger
                local ledgerErr = nil
                if type(Ledger) == 'table' and type(Ledger.RecordEntry) == 'function' then
                    local _, errCode = Ledger.RecordEntry('city', 'out', cleaned,
                        'cityfund_spend:' .. reasonText, cleanedRef, { actor = actorText })
                    ledgerErr = errCode
                else
                    ledgerErr = 'ledger_unavailable'
                end

                stampAuditBalance(cleanedRef, function()
                    safeCall(cb, true, nil, {
                        ref = cleanedRef,
                        ledger_error = ledgerErr,
                    })
                end)
            end)
        if not updateOk then
            releaseAudit(cleanedRef, function() safeCall(cb, false, 'db_error', tostring(callErr)) end)
        end
    end)
end

---读取市政余额。
---@param cb function(balance:number|nil, err:string|nil)
function City.GetBalance(cb)
    local queryFn = dbFn('query')
    if not queryFn then safeCall(cb, nil, 'db_unavailable') return end

    pcall(queryFn,
        'SELECT account_balance FROM bank_accounts WHERE account_name = ? AND account_type = ?',
        { CITY_ACCOUNT, CITY_ACCOUNT_TYPE },
        function(rows, err)
            if err then safeCall(cb, nil, tostring(err)) return end
            if type(rows) ~= 'table' or #rows == 0 then
                safeCall(cb, nil, 'account_missing')
                return
            end
            safeCall(cb, tonumber(rows[1].account_balance) or 0, nil)
        end)
end

-- ── /cityfund 管理命令（source = 0 或 admin）──────────────────────────

local commandSeq = 0

local function nextCommandRef(kind, source)
    commandSeq = commandSeq + 1
    return ('cityfund:%s:%s:%d:%d'):format(kind, tostring(source), os.time(), commandSeq)
end

local function reply(source, message)
    if source == 0 then
        print('[CityTreasury] ' .. message)
        return
    end
    TriggerClientEvent('chat:addMessage', source, {
        color = { 255, 200, 50 },
        multiline = true,
        args = { 'City Fund', message },
    })
end

local function audit(title, message)
    TriggerEvent('qb-log:server:CreateLog', 'cityfund', title, 'red', message, true)
end

RegisterCommand('cityfund', function(source, args)
    -- source = 0 是服务端控制台；玩家必须带 admin。判定直接写在这里，
    -- 让 tools/dev/scan_commands.py 能把权限来源读进管理员命令清单。
    if source ~= 0 then
        local allowed = false
        if type(QBCore) == 'table' and type(QBCore.Functions) == 'table'
            and type(QBCore.Functions.HasPermission) == 'function' then
            allowed = QBCore.Functions.HasPermission(source, 'admin') == true
        end
        if not allowed then
            reply(source, '❌ /cityfund 仅管理员可用')
            return
        end
    end

    local action = tostring(args[1] or ''):lower()

    if action == 'balance' then
        City.GetBalance(function(balance, err)
            if err or balance == nil then
                reply(source, ('❌ 读取市政余额失败：%s'):format(tostring(err or 'unknown')))
                return
            end
            reply(source, ('🏛️ 市政余额：$%s'):format(fmtMoney(balance)))
        end)
        return
    end

    if action == 'spend' then
        local amount = tonumber(args[2])
        local reason = table.concat(args, ' ', 3)
        if not amount or reason == '' or reason == nil then
            reply(source, '用法：/cityfund spend <amount> <reason>')
            return
        end

        local ref = nextCommandRef('spend', source)
        -- 审计里优先记 citizenid（source 会随重连漂移）；控制台记 console。
        local actor = 'console'
        if source ~= 0 then
            local Player = QBCore.Functions.GetPlayer(source)
            if Player then
                actor = Player.PlayerData.citizenid or ('src:' .. tostring(source))
            else
                actor = 'src:' .. tostring(source)
            end
        end
        City.Spend(amount, reason, ref, actor, function(ok, err, info)
            if not ok then
                reply(source, ('❌ 支出失败：%s'):format(tostring(err or 'unknown')))
                audit('City Fund Spend Rejected',
                    ('actor=%s amount=%s reason=%s error=%s')
                        :format(actor, tostring(amount), tostring(reason), tostring(err)))
                return
            end
            reply(source, ('✅ 市政支出 $%s：%s（ref: %s）')
                :format(fmtMoney(amount), reason, tostring(info and info.ref or ref)))
            audit('City Fund Spend',
                ('actor=%s amount=%s reason=%s ref=%s ledger_error=%s')
                    :format(actor, fmtMoney(amount), tostring(reason), tostring(info and info.ref or ref),
                        tostring(info and info.ledger_error or 'none')))
        end)
        return
    end

    reply(source, '用法：/cityfund balance | /cityfund spend <amount> <reason>')
end, false)

-- ── 自注册 ────────────────────────────────────────────────────────────

if not _G.Bus then _G.Bus = {} end
_G.Bus.CityTreasury = City

AddEventHandler('onResourceStart', function(resourceName)
    if resourceName ~= GetCurrentResourceName() then return end
    if not _G.Bus then _G.Bus = {} end
    _G.Bus.CityTreasury = City
    print('[CityTreasury] ✅ 市政账户已注册（account_name = city_treasury）')
end)

exports('CityTreasuryBalance', function(cb)
    return City.GetBalance(cb)
end)

-- 跨资源市政入账（如 custom-quest 的出租车抽成）：复用同一套 Deposit（审计 + ref 幂等），
-- 不新写 SQL，也不允许别的资源直接写 bank_accounts 的 city 行。
exports('CityTreasuryDeposit', function(amount, reason, ref, cb)
    return City.Deposit(amount, reason, ref, cb)
end)

-- S7（#545）：市长预算（core-identity administration.lua）复用同一套 Spend。
-- 只暴露“走 City.Spend”的入口，**不新增余额写路径**；单笔/每日 cap 是调用方策略，
-- 本服务仍只负责 ValidateAmount + ref 幂等 + city_treasury_audit。
exports('CityTreasurySpend', function(amount, reason, ref, actor, cb)
    return City.Spend(amount, reason, ref, actor, cb)
end)
