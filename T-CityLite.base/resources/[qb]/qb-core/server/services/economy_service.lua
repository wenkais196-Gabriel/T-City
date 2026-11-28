-- ============================================================================
-- EconomyService — 内存优先经济操作层
-- ============================================================================
-- 职责:
--   1. 所有金钱操作 100% 在内存中完成 (操作 QBCore.Players[src].PlayerData.money)
--   2. 绝不直接同步 SQL 写入 — 只标记 IsDirty=true 交由 PersistenceManager 异步刷盘
--   3. 触发原有事件链 (QBCore:Server:OnMoneyChange, QBCore:Client:OnMoneyChange 等)
--   4. 大额变动 (>100k) 触发 qb-log 审计日志
--
-- 调用方式:
--   外部: exports['qb-core']:GetCoreObject() ... 仍走 Player.Functions.AddMoney (桥接层)
--   内部: EconomyService.AddMoney(citizenid, moneytype, amount, reason)
-- ============================================================================

local EconomyService = {}

-- security_service.lua 在 fxmanifest 里排在前面，且在文件尾部就挂到 _G.Bus.SecurityService；
-- 这里直接取，**不写 fallback** —— 有 fallback 就等于有了第二份金额规则。
local Security = _G.Bus and _G.Bus.SecurityService
if type(Security) ~= 'table' or type(Security.ValidateAmount) ~= 'function' then
    -- 不 assert：assert 会让整个 player.lua（QBCore.Player 全部定义）加载失败，
    -- 故障面远大于经济模块。改成"告警 + 全拒绝"桩 —— 宁可一分钱都动不了，也不要未校验地写钱。
    print('[economy_service] ⚠️ SecurityService 未注册（检查 fxmanifest 加载顺序）—— 本会话拒绝所有金额变动')
    Security = { ValidateAmount = function() return false end }
end

-- ── 内部辅助 ──────────────────────────────────────────────────────────

---通过 citizenid 查找在线玩家对象
---@param citizenid string
---@return table|nil Player 对象 (含 .Functions 和 .PlayerData)
local function getPlayerByCitizenId(citizenid)
    if not citizenid then return nil end
    for _, player in pairs(QBCore.Players) do
        if player.PlayerData and player.PlayerData.citizenid == citizenid then
            return player
        end
    end
    return nil
end

---触发经济变动事件链 (保持与原有 QBCore 完全一致的事件广播)
---@param player table Player 对象
---@param moneytype string
---@param amount number 变动金额
---@param operation string 'add' | 'remove' | 'set'
---@param reason string
local function fireMoneyEvents(player, moneytype, amount, operation, reason)
    local src = player.PlayerData.source
    if not src then return end

    -- 触发客户端 HUD 更新
    local isRemove = (operation == 'remove')
    TriggerClientEvent('hud:client:OnMoneyChange', src, moneytype, amount, isRemove)

    -- 触发客户端通用金钱变动
    TriggerClientEvent('QBCore:Client:OnMoneyChange', src, moneytype, amount, operation, reason)

    -- 触发服务端通用金钱变动
    TriggerEvent('QBCore:Server:OnMoneyChange', src, moneytype, amount, operation, reason)

    -- 银行扣款时额外通知手机
    if operation == 'remove' and moneytype == 'bank' then
        TriggerClientEvent('qb-phone:client:RemoveBankMoney', src, amount)
    end
end

---金额格式化：金额可能是小数（工资佣金按比例会给 0.5 这类值），
---用 %d 会直接抛 `bad argument #4 to 'format' (number has no integer representation)`
---——而抛错发生在**写内存之后**，结果是"钱加了、审计没写、调用方收到错误"。
---真机证据：2026-11-01 控制台 `givemoney 1 cash 0.5` 连续 10 次全部抛这个错。
local function fmtAmount(value)
    local num = tonumber(value) or 0
    if num % 1 == 0 then
        return ('%d'):format(num)
    end
    return ('%.2f'):format(num)
end

---触发大额审计日志
---@param player table
---@param moneytype string
---@param amount number
---@param operation string
---@param newBalance number
---@param reason string
local function fireAuditLog(player, moneytype, amount, operation, newBalance, reason)
    local playerName = player.PlayerData.name or GetPlayerName(player.PlayerData.source)
    local citizenid = player.PlayerData.citizenid
    local src = player.PlayerData.source

    local color = (operation == 'add' or operation == 'set') and 'lightgreen' or 'red'
    local opLabel = operation == 'add' and 'AddMoney' or (operation == 'remove' and 'RemoveMoney' or 'SetMoney')

    local message = ('**%s** (citizenid: %s | id: %s)** $%s (%s) %s, new %s balance: %s reason: %s')
        :format(playerName, citizenid, src, fmtAmount(amount), moneytype,
                operation == 'add' and 'added' or (operation == 'remove' and 'removed' or 'set'),
                moneytype, fmtAmount(newBalance), reason)

    if amount > 100000 then
        TriggerEvent('qb-log:server:CreateLog', 'playermoney', opLabel, color, message, true)
    else
        TriggerEvent('qb-log:server:CreateLog', 'playermoney', opLabel, color, message)
    end
end

-- ── 公开 API ──────────────────────────────────────────────────────────

---增加金钱 (内存操作)
---@param citizenid string 玩家 citizenid
---@param moneytype string 货币类型 (cash/bank/crypto/...)
---@param amount number 金额 (必须为正数)
---@param reason string 变动原因
---@return boolean success
function EconomyService.AddMoney(citizenid, moneytype, amount, reason)
    reason = reason or 'unknown'
    if type(moneytype) ~= 'string' then return false end
    moneytype = moneytype:lower()

    -- 参数校验：非数字 / NaN / inf / 负数 / 0 / 超单笔阈值一律拒绝（唯一实现在 security_service）
    local amountOk, cleanedAmount = Security.ValidateAmount(amount, { allowZero = false })
    if not amountOk then return false end
    amount = cleanedAmount

    local player = getPlayerByCitizenId(citizenid)
    if not player then return false end

    local money = player.PlayerData.money
    if not money[moneytype] then return false end

    -- 内存操作
    money[moneytype] = money[moneytype] + amount
    player.IsDirty = true

    -- 更新客户端
    player.Functions.UpdatePlayerData()

    -- 事件链
    fireMoneyEvents(player, moneytype, amount, 'add', reason)
    fireAuditLog(player, moneytype, amount, 'add', money[moneytype], reason)

    return true
end

---扣除金钱 (内存操作)
---@param citizenid string 玩家 citizenid
---@param moneytype string 货币类型
---@param amount number 金额 (必须为正数)
---@param reason string 变动原因
---@return boolean success
function EconomyService.RemoveMoney(citizenid, moneytype, amount, reason)
    reason = reason or 'unknown'
    if type(moneytype) ~= 'string' then return false end
    moneytype = moneytype:lower()

    -- 参数校验：与 AddMoney 同一条（原来这里放行 NaN/inf 和超阈值）
    local amountOk, cleanedAmount = Security.ValidateAmount(amount, { allowZero = false })
    if not amountOk then return false end
    amount = cleanedAmount

    local player = getPlayerByCitizenId(citizenid)
    if not player then return false end

    local money = player.PlayerData.money
    if not money[moneytype] then return false end

    -- Don'tAllowMinus 检查
    for _, mtype in pairs(QBCore.Config.Money.DontAllowMinus) do
        if mtype == moneytype then
            if (money[moneytype] - amount) < 0 then
                return false
            end
        end
    end

    -- MinusLimit 检查
    if money[moneytype] - amount < QBCore.Config.Money.MinusLimit then
        return false
    end

    -- 内存操作
    money[moneytype] = money[moneytype] - amount
    player.IsDirty = true

    -- 更新客户端
    player.Functions.UpdatePlayerData()

    -- 事件链
    fireMoneyEvents(player, moneytype, amount, 'remove', reason)
    fireAuditLog(player, moneytype, amount, 'remove', money[moneytype], reason)

    return true
end

---设置金钱 (内存操作) — 包含安全校验
---@param citizenid string 玩家 citizenid
---@param moneytype string 货币类型
---@param amount number 目标金额
---@param reason string 变动原因
---@return boolean success
function EconomyService.SetMoney(citizenid, moneytype, amount, reason)
    reason = reason or 'unknown'
    if type(moneytype) ~= 'string' then return false end
    moneytype = moneytype:lower()

    -- 参数校验：SetMoney 允许设为 0（清空），其余规则与 Add/Remove 同一条
    local amountOk, cleanedSetAmount = Security.ValidateAmount(amount, { allowZero = true })
    if not amountOk then return false end
    amount = cleanedSetAmount

    local player = getPlayerByCitizenId(citizenid)
    if not player then return false end

    local money = player.PlayerData.money
    if not money[moneytype] then return false end

    -- 安全校验 (SecurityService)
    if Bus and Bus.SecurityService then
        local ok, cleaned = Bus.SecurityService.ValidateMoneyEvent(
            player.PlayerData.source, amount, moneytype, reason
        )
        if not ok then return false end
        amount = cleaned
    end

    -- 内存操作
    local difference = amount - money[moneytype]
    money[moneytype] = amount
    player.IsDirty = true

    -- 更新客户端
    player.Functions.UpdatePlayerData()

    -- 事件链
    fireMoneyEvents(player, moneytype, amount, 'set', reason)
    fireAuditLog(player, moneytype, amount, 'set', money[moneytype], reason)

    return true
end

---获取金钱 (纯内存读取)
---@param citizenid string 玩家 citizenid
---@param moneytype string 货币类型
---@return number|nil
function EconomyService.GetMoney(citizenid, moneytype)
    if not citizenid or not moneytype then return nil end
    moneytype = moneytype:lower()

    local player = getPlayerByCitizenId(citizenid)
    if not player then return nil end

    return player.PlayerData.money[moneytype]
end

---转账: 从一个玩家扣款，给另一个玩家加款 (原子性尽力保证)
---@param fromCitizenId string 付款方 citizenid
---@param toCitizenId string 收款方 citizenid
---@param moneytype string 货币类型
---@param amount number 转账金额
---@param reason string 原因
---@return boolean success
function EconomyService.TransferMoney(fromCitizenId, toCitizenId, moneytype, amount, reason)
    reason = reason or 'transfer'
    amount = tonumber(amount)
    if not amount or amount <= 0 then return false end

    -- 先扣款
    local removed = EconomyService.RemoveMoney(fromCitizenId, moneytype, amount, reason)
    if not removed then return false end

    -- 再加款
    local added = EconomyService.AddMoney(toCitizenId, moneytype, amount, reason)
    if not added then
        -- 回滚: 把扣掉的钱加回去
        EconomyService.AddMoney(fromCitizenId, moneytype, amount, 'rollback: ' .. reason)
        return false
    end

    return true
end

-- ── 离线入账（唯一允许直接写 players.money 的入口） ──────────────────
--
-- 为什么必须收口在这里：在线玩家的钱只存在于内存 (QBCore.Players[src].PlayerData.money)，
-- 由 PersistenceManager 异步刷盘；但收款人离线时内存里没有对象，只能改 DB。历史上
-- 这个"改 DB"被抄了三份（core-framework 的 Transfer、custom-phone 的汇款、qb-crypto 的
-- 转账），其中一份用 `SET money = ?` 整块覆盖——先 SELECT 再 UPDATE，中间任何人动过
-- bank/cash 都会被无声回滚，属于丢钱/凭空生钱那一类。
--
-- 这里用 JSON_SET + 算术，行级锁保证并发安全；不发内存事件（对方不在线，没人听）。

---@param citizenid string 收款人
---@param moneytype string 'cash'|'bank'|'crypto'
---@param amount number 必须 > 0
---@param reason string
---@param cb function|nil cb(ok:boolean)
local VALID_MONEY_TYPES = { cash = true, bank = true, crypto = true }

function EconomyService.AddMoneyOffline(citizenid, moneytype, amount, reason, cb)
    cb = cb or function() end
    moneytype = type(moneytype) == 'string' and moneytype:lower() or ''
    amount = tonumber(amount)

    if type(citizenid) ~= 'string' or citizenid == '' then return cb(false) end
    if not VALID_MONEY_TYPES[moneytype] then
        print(('[EconomyService] ❌ AddMoneyOffline 拒绝未知货币类型: %s'):format(tostring(moneytype)))
        return cb(false)
    end
    if not amount or amount <= 0 or amount ~= amount then return cb(false) end

    MySQL.update(
        -- ROUND(..., 2)：参数以 DOUBLE 绑定，DECIMAL + 浮点会漂成 100.5499999999999545。
        -- 钱一旦存成这种值，前端显示和后续加总都会带垃圾。
        ('UPDATE players SET money = JSON_SET(money, "$.%s", ' ..
         'ROUND(COALESCE(CAST(JSON_EXTRACT(money, "$.%s") AS DECIMAL(20,2)), 0) + ?, 2)) WHERE citizenid = ?'):format(
            moneytype, moneytype),
        { amount, citizenid },
        function(affectedRows)
            local changed = type(affectedRows) == 'table' and (affectedRows.affectedRows or 0) or tonumber(affectedRows) or 0
            if changed <= 0 then
                print(('[EconomyService] ❌ AddMoneyOffline 未命中行: %s %s %s'):format(citizenid, moneytype, reason or '-'))
                return cb(false)
            end
            TriggerEvent('QBCore:Server:OnMoneyChange', -1, moneytype, amount, 'add', reason or 'offline', citizenid)
            -- 不能复用 fireAuditLog：它要 GetPlayerName(source) 和数值型 newBalance，
            -- 离线玩家两者都没有（source=-1 → nil → %s/%d 直接抛错）。这里单独写一行审计。
            TriggerEvent('qb-log:server:CreateLog', 'playermoney', 'AddMoneyOffline', 'lightgreen',
                ('**离线入账** (citizenid: %s) $%s (%s) added. reason: %s'):format(
                    citizenid, fmtAmount(amount), moneytype, reason or '-'),
                amount > 100000)
            cb(true)
        end
    )
end

-- ── 自注册 ────────────────────────────────────────────────────────────

AddEventHandler('onResourceStart', function(resourceName)
    if resourceName == GetCurrentResourceName() then
        if not _G.Bus then _G.Bus = {} end
        _G.Bus.EconomyService = EconomyService
        print('[EconomyService] Registered to _G.Bus.EconomyService')
    end
end)

-- 立即可用
if not _G.Bus then _G.Bus = {} end
_G.Bus.EconomyService = EconomyService

exports('EconomyAddMoneyOffline', function(citizenid, moneytype, amount, reason, cb)
    return EconomyService.AddMoneyOffline(citizenid, moneytype, amount, reason, cb)
end)
