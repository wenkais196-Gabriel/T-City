local QBCore = exports['qb-core']:GetCoreObject()

-- Phone banking only allows Wire Transfer (转账). Deposit and withdrawal must be done physically.
--
-- S4 / #435 —— 手机与柜台共用一套规则（qb-core/server/services/bank_rules_service.lua）：
--   * 单笔上限 / 每日累计 / 每日次数 / 冷却只由 BankRules.CanTransfer 判定一次；
--     本文件不再保留 $100,000 这类金额常量，也没有本地冷却表。
--   * ref 由服务端生成（客户端重试可带 idempotency key），先占位再动钱：
--     同 ref 重放返回 duplicate_ref，余额只动一次。
--   * 在线 / 离线收款都写 economy_ledger 的 bank:out + bank:in 成对两行。
--   * 离线按手机号查询走 players.phone_number 虚拟列 + idx_players_phone
--     （v2.1_perf_indexes.sql 已存在，本片不新增迁移）。

local function ruleMessage(errcode)
    if errcode == 'cooldown' then
        return 'Please wait a moment before transferring again'
    elseif errcode == 'amount_over_transfer_limit' then
        return 'Single transfer exceeds the bank limit'
    elseif errcode == 'daily_limit_exceeded' then
        return 'Daily transfer limit reached'
    elseif errcode == 'daily_count_exceeded' then
        return 'Daily transfer count reached'
    elseif errcode == 'duplicate_ref' then
        return 'Duplicate transfer request'
    end
    return 'Bank transfer is temporarily unavailable'
end

local function newTransferRef(fromCitizenId, toIdentifier, idempotencyKey)
    local called, ref = pcall(function()
        return exports['qb-core']:BankRulesNewTransferRef(
            fromCitizenId, toIdentifier, idempotencyKey)
    end)
    if not called or type(ref) ~= 'string' or ref == '' then return nil end
    return ref
end

local function claimTransferRef(ref)
    local called, claimed, errcode = pcall(function()
        return exports['qb-core']:BankRulesClaimTransferRef(ref)
    end)
    if not called then return false, 'bank_rules_unavailable' end
    return claimed == true, errcode
end

local function releaseTransferRef(ref)
    pcall(function()
        exports['qb-core']:BankRulesReleaseTransferRef(ref)
    end)
end

local function canTransfer(source, amount)
    local called, allowed, errcode = pcall(function()
        return exports['qb-core']:BankRulesCanTransfer(source, amount, 'transfer', 'out')
    end)
    if not called then return false, 'bank_rules_unavailable' end
    return allowed == true, errcode
end

local function commitTransfer(source, amount)
    pcall(function()
        exports['qb-core']:BankRulesCommitTransfer(source, amount)
    end)
end

local function recordTransferPair(fromCitizenId, toCitizenId, amount, reason, ref)
    pcall(function()
        exports['qb-core']:BankRulesRecordTransfer(
            fromCitizenId, toCitizenId, amount, reason, ref)
    end)
end

local function findOnlineByPhone(toPhoneNumber)
    for _, playerId in ipairs(QBCore.Functions.GetPlayers()) do
        local Target = QBCore.Functions.GetPlayer(playerId)
        if Target and Target.PlayerData.charinfo.phone == toPhoneNumber then
            return Target
        end
    end
    return nil
end

local function transferAuditText(prefix, Player, fromCitizenId, targetLabel, amount, reason, ref)
    return ("**%s汇款人**: %s (%s)\n**%s**: %s\n**金额**: $%s\n**说明**: %s\n**流水号**: %s"):format(
        prefix, GetPlayerName(Player.PlayerData.source), fromCitizenId,
        prefix == '[离线]' and '离线收款人' or '收款人', targetLabel,
        PhoneMoney(amount), reason or "None", ref)
end

-- 3. Wire Transfer from my checking account to another player's phone number (Online & Offline Capable)
QBCore.Functions.CreateCallback('phone:server:bankTransfer', function(source, cb, toPhoneNumber, amount, reason, idempotencyKey)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false, message = 'Invalid player' }) end

    amount = tonumber(amount) or 0
    if amount <= 0 then return cb({ success = false, message = 'Invalid transfer amount' }) end
    if type(toPhoneNumber) ~= 'string' or toPhoneNumber == '' then
        return cb({ success = false, message = 'Invalid recipient phone number' })
    end
    if toPhoneNumber == Player.PlayerData.charinfo.phone then
        return cb({ success = false, message = 'Cannot transfer money to yourself' })
    end

    local fromCitizenId = Player.PlayerData.citizenid
    local ref = newTransferRef(fromCitizenId, toPhoneNumber, idempotencyKey)
    if not ref then
        return cb({ success = false, message = 'Bank transfer is temporarily unavailable' })
    end

    -- 先占位再动钱：并发/重放请求在碰余额之前就被挡住。
    local claimed, claimErr = claimTransferRef(ref)
    if not claimed then
        return cb({ success = false, code = claimErr, message = ruleMessage(claimErr) })
    end

    -- 1. Try to find the target player online first
    local targetPlayer = findOnlineByPhone(toPhoneNumber)

    if targetPlayer then
        -- Recipient is ONLINE: manual deduct+add
        if Player.PlayerData.money.bank < amount then
            releaseTransferRef(ref)
            return cb({ success = false, code = 'insufficient_balance', message = 'Insufficient checking balance' })
        end

        local rulesOk, ruleErr = canTransfer(source, amount)
        if not rulesOk then
            releaseTransferRef(ref)
            return cb({ success = false, code = ruleErr, message = ruleMessage(ruleErr) })
        end

        -- `pair:` 前缀告诉 ledger 采集层：这笔已由 recordTransferPair 显式成对记账，不要再记一遍（#448）。
        local debitReason = ('pair:Transfer to %s'):format(toPhoneNumber)
        if reason and reason ~= '' then debitReason = debitReason .. ': ' .. reason end
        if not Player.Functions.RemoveMoney('bank', amount, debitReason) then
            releaseTransferRef(ref)
            return cb({ success = false, code = 'debit_failed', message = 'Deduction failed' })
        end

        local creditReason = ('pair:Transfer from %s'):format(Player.PlayerData.charinfo.phone)
        if reason and reason ~= '' then creditReason = creditReason .. ': ' .. reason end
        if not targetPlayer.Functions.AddMoney('bank', amount, creditReason) then
            Player.Functions.AddMoney('bank', amount, 'rollback: phone transfer credit failed')
            releaseTransferRef(ref)
            return cb({ success = false, code = 'credit_failed', message = 'Recipient credit failed. Rollback triggered.' })
        end

        commitTransfer(source, amount)
        recordTransferPair(fromCitizenId, targetPlayer.PlayerData.citizenid,
            amount, reason or 'phone transfer', ref)

        -- Persisted server-originated notification (pushed once to recipient).
        PhoneNotify(targetPlayer.PlayerData.source, {
            title = "🏦 Wire Inbound",
            content = ("Received $%s from %s %s. Memo: %s"):format(
                PhoneMoney(amount), Player.PlayerData.charinfo.firstname,
                Player.PlayerData.charinfo.lastname, reason or "None"
            ),
        })

        -- Audit Logs
        exports['custom-main']:LogEconomy("手机银行转账", transferAuditText(
            '[在线]', Player, fromCitizenId,
            ('%s (%s)'):format(GetPlayerName(targetPlayer.PlayerData.source),
                targetPlayer.PlayerData.citizenid),
            amount, reason, ref), 65535)

        return cb({ success = true, newBalances = Player.PlayerData.money, ref = ref,
            message = ('Successfully transferred $%s to %s!'):format(
                PhoneMoney(amount), targetPlayer.PlayerData.charinfo.firstname) })
    end

    -- Recipient is OFFLINE: exact lookup on the generated phone_number column.
    -- [PERF] v2.1 迁移已建 phone_number 虚拟列 + idx_players_phone；
    -- 不再对 charinfo 做 JSON 解析的全表扫描。
    MySQL.Async.fetchAll([[
        SELECT citizenid, charinfo FROM players
        WHERE phone_number = ? LIMIT 1
    ]], { toPhoneNumber }, function(results)
        local foundCitizen = nil
        local dbChar = nil

        if results and #results > 0 then
            local char = json.decode(results[1].charinfo)
            if char and char.phone == toPhoneNumber then
                foundCitizen = results[1].citizenid
                dbChar = char
            end
        end

        if not foundCitizen or not dbChar then
            releaseTransferRef(ref)
            return cb({ success = false, code = 'recipient_not_found',
                message = 'Active citizen with this number not found' })
        end

        if Player.PlayerData.money.bank < amount then
            releaseTransferRef(ref)
            return cb({ success = false, code = 'insufficient_balance', message = 'Insufficient checking balance' })
        end

        local rulesOk, ruleErr = canTransfer(source, amount)
        if not rulesOk then
            releaseTransferRef(ref)
            return cb({ success = false, code = ruleErr, message = ruleMessage(ruleErr) })
        end

        -- `pair:` 前缀告诉 ledger 采集层：这笔已由 recordTransferPair 显式成对记账，不要再记一遍（#448）。
        local debitReason = ('pair:Transfer to %s'):format(toPhoneNumber)
        if reason and reason ~= '' then debitReason = debitReason .. ': ' .. reason end
        if not Player.Functions.RemoveMoney('bank', amount, debitReason) then
            releaseTransferRef(ref)
            return cb({ success = false, code = 'debit_failed', message = 'Deduction failed' })
        end

        local creditReason = ('pair:Transfer from %s'):format(Player.PlayerData.charinfo.phone)
        if reason and reason ~= '' then creditReason = creditReason .. ': ' .. reason end
        -- 离线收款人不在内存里，只能改 DB —— 但这条 SQL 只允许 owner 写。
        exports['qb-core']:EconomyAddMoneyOffline(foundCitizen, 'bank', amount,
            creditReason, function(ok)
                if not ok then
                    -- 没入账 → 把发送方刚扣掉的钱退回去，绝不能吞掉
                    Player.Functions.AddMoney('bank', amount, "Transfer Rollback (offline credit failed)")
                    releaseTransferRef(ref)
                    return cb({ success = false, code = 'credit_failed',
                        message = 'Offline credit failed. Rollback triggered.' })
                end

                commitTransfer(source, amount)
                recordTransferPair(fromCitizenId, foundCitizen,
                    amount, reason or 'phone transfer', ref)

                exports['custom-main']:LogEconomy("手机银行转账", transferAuditText(
                    '[离线]', Player, fromCitizenId,
                    ('%s %s (%s)'):format(dbChar.firstname, dbChar.lastname, foundCitizen),
                    amount, reason, ref), 65535)

                cb({ success = true, newBalances = Player.PlayerData.money, ref = ref,
                    message = ('Successfully wired $%s to %s (Offline)!'):format(
                        PhoneMoney(amount), dbChar.firstname) })
            end)
    end)
end)

-- ============================================================================
-- #643 / D-ux-4 —— 手机拖车费：独立银行直扣出口
-- ----------------------------------------------------------------------------
-- 为什么不能复用 bankWithdraw：手机端把它注册成恒失败（client/main.lua:707），
-- 玩家点「AI 拖车」永远拿到 "Insufficient funds"，钱没扣、车没派，错误还指向余额。
--
-- 这个出口只做四件事，顺序固定：
--   1. 读余额（服务端唯一事实源）；
--   2. 幂等锁：同一 citizenid 在 TOW_LOCK_MS 内只受理一次
--      （core-framework 的 RateLimitWindow，不自己维护冷却表）；
--   3. 扣款（Player.Functions.RemoveMoney）→ 派发（custom-vehicles:SpawnAtSpots）；
--   4. 回执：成功/失败原因与玩家可见文案都由服务端判定，前端只渲染 message。
--
-- 失败语义：
--   * 余额不足 → 不扣款、不派发；
--   * 余额足够但底层拒绝扣款 → 视为账户冻结（QBCore 没有独立 frozen 字段，
--     服务端判定口径就是「余额充足但 RemoveMoney 返回 false」），不派发；
--   * 扣款成功但派发失败 → AddMoney 退回 + LogEconomy 记录 + 手机通知；
--   * 任何前置设施不可用 → 未扣款，回 system_unavailable。
--
-- 派发的成功边界是「SpawnAtSpots 接受了请求」；实体复验是异步的
-- （eagerVerify），复验失败会走同一个退款回调。NUI 回执已经发出、无法撤回，
-- 所以异步失败用手机通知告知玩家。
-- ============================================================================

local TOW_FEE = 500
local TOW_LOCK_MS = 30000
local TOW_REFUND_REASON = 'rollback: phone ai tow fee'
local TOW_PLATE_PREFIX = 'TOW'

local towSequence = 0
-- [citizenid] = { source, citizenid, reportedOk, settle } —— 等待客户端生成回报的派发。
-- 同一玩家同时只允许一个（由上面的 TOW_LOCK_MS 保证）。
local towPending = {}

local function nextTowRequestId()
    towSequence = towSequence + 1
    return ('TOW-%s-%s'):format(os.time(), towSequence)
end

local function towAudit(title, message, color)
    pcall(function()
        exports['custom-main']:LogEconomy(title, message, color)
    end)
end

---@param Player table|nil
---@return number|nil
local function playerBankBalance(Player)
    if type(Player) ~= 'table' or type(Player.PlayerData) ~= 'table' then return nil end
    local money = Player.PlayerData.money
    if type(money) ~= 'table' then return nil end
    return tonumber(money.bank)
end

---扣款成功但派发失败时原路退回。离线玩家走 qb-core 的唯一离线入账出口。
---@param source number
---@param citizenid string
---@param reason string
---@return boolean ok
---@return string via
local function refundTowFee(source, citizenid, reason)
    local Player = QBCore.Functions.GetPlayer(source)
    if Player and type(Player.Functions) == 'table' and Player.Functions.AddMoney then
        local okCall, refunded = pcall(Player.Functions.AddMoney, 'bank', TOW_FEE, TOW_REFUND_REASON)
        if okCall and refunded == true then return true, 'online' end
        print(('[phone][tow] 在线退款失败 cid=%s src=%s reason=%s'):format(
            tostring(citizenid), tostring(source), tostring(reason)))
        return false, 'online_failed'
    end

    local okCall = pcall(function()
        exports['qb-core']:EconomyAddMoneyOffline(citizenid, 'bank', TOW_FEE,
            TOW_REFUND_REASON, function(ok)
                if ok ~= true then
                    print(('[phone][tow] 离线退款落库失败 cid=%s reason=%s'):format(
                        tostring(citizenid), tostring(reason)))
                end
            end)
    end)
    if not okCall then
        print(('[phone][tow] 离线退款调用失败 cid=%s reason=%s'):format(
            tostring(citizenid), tostring(reason)))
        return false, 'offline_failed'
    end
    return true, 'offline'
end

---在玩家周围挑一圈候选车位；custom-vehicles 的服务端模块会做占用检测与实体复验。
---@param coords vector3
---@return table spots
local function towCandidateSpots(coords)
    local spots = {}
    for index = 1, 8 do
        local angle = (index - 1) * (math.pi / 4)
        spots[index] = {
            x = coords.x + math.cos(angle) * 10.0,
            y = coords.y + math.sin(angle) * 10.0,
            z = coords.z,
            h = math.deg(angle) + 180.0,
        }
    end
    return spots
end

---把派发交给 custom-vehicles 的唯一生成模块。同步返回是否受理；
---实体复验失败会通过 onFailure 回调（可能同步、也可能异步）。
---@param source number
---@param citizenid string
---@param onFailure fun(reason: string)
---@return boolean accepted
---@return string|nil reason
local function dispatchAiTow(source, citizenid, onFailure)
    if type(source) ~= 'number' or source <= 0 then return false, 'no_player' end
    local ped = GetPlayerPed(source)
    if not ped or ped == 0 then return false, 'no_player' end
    local okCoords, coords = pcall(GetEntityCoords, ped)
    if not okCoords or not coords then return false, 'no_coords' end

    local okCall, accepted, reason = pcall(function()
        return exports['custom-vehicles']:SpawnAtSpots('flatbed', towCandidateSpots(coords), {
            source = source,
            citizenid = citizenid,
            platePrefix = TOW_PLATE_PREFIX,
            -- 复用手机已有的服务端→客户端通道，不新增 net event。
            requestEvent = 'phone:client:towSpawn',
            phase = 'tow',
            cleanupPhase = 'tow_cleanup',
            radius = 3.5,
            verifyRadius = 12.0,
            timeoutMs = 15000,
            verifyTimeoutMs = 15000,
        }, function(ok, reasonOrPlate)
            if ok ~= true then
                onFailure(tostring(reasonOrPlate or 'spawn_failed'))
            end
        end)
    end)
    if not okCall then return false, 'dispatch_error' end
    if accepted ~= true then return false, tostring(reason or 'dispatch_rejected') end
    return true, nil
end

local function releaseTowLock(key)
    pcall(function()
        exports['core-framework']:RateLimitReset(key)
    end)
end

QBCore.Functions.CreateCallback('phone:server:requestAiTow', function(source, cb)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player or type(Player.PlayerData) ~= 'table' then
        return cb({ success = false, code = 'system_unavailable',
            message = '系统未响应：角色尚未加载，未扣款。请稍后重试。' })
    end

    local citizenid = Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then
        return cb({ success = false, code = 'system_unavailable',
            message = '系统未响应：账号信息不完整，未扣款。请稍后重试。' })
    end
    -- 本 build 的 Functions.* 是可调用表，禁止用 type() == 'function' 判（闸门
    -- test_qbcore_callable_table_guards 会红）；只判 nil。
    if type(Player.Functions) ~= 'table' or not Player.Functions.RemoveMoney
        or not Player.Functions.AddMoney then
        return cb({ success = false, code = 'system_unavailable',
            message = '系统未响应：银行接口暂时不可用，未扣款。请稍后重试。' })
    end

    local balance = playerBankBalance(Player)
    if not balance then
        return cb({ success = false, code = 'system_unavailable',
            message = '系统未响应：银行余额暂时读不到，未扣款。请稍后重试。' })
    end

    -- 幂等/防连点：同一玩家一个窗口内只受理一次。失败时释放，成功后保留到窗口结束。
    local lockKey = ('phone:tow:%s'):format(citizenid)
    local okLimit, allowed = pcall(function()
        return exports['core-framework']:RateLimitWindow(lockKey, 1, TOW_LOCK_MS)
    end)
    if not okLimit then
        return cb({ success = false, code = 'system_unavailable',
            message = '系统未响应：银行直扣暂时不可用，未扣款。请稍后重试。' })
    end
    if allowed ~= true then
        return cb({ success = false, code = 'duplicate',
            message = '拖车已在派发途中，请勿重复下单。本次未扣款。' })
    end

    if balance < TOW_FEE then
        releaseTowLock(lockKey)
        return cb({ success = false, code = 'insufficient_funds',
            message = ('余额不足：拖车费 $%s，当前银行余额 $%s。未扣款，拖车未派发。'):format(
                PhoneMoney(TOW_FEE), PhoneMoney(balance)) })
    end

    local requestId = nextTowRequestId()
    local debitReason = ('phone ai tow fee %s'):format(requestId)
    local okDebit, removed = pcall(Player.Functions.RemoveMoney, 'bank', TOW_FEE, debitReason)

    local afterDebit = playerBankBalance(Player)
    if not okDebit or removed ~= true then
        -- 兜底：万一底层先动了钱再报错，把差额补回去，绝不吞钱。
        if afterDebit and afterDebit < balance then
            pcall(Player.Functions.AddMoney, 'bank', balance - afterDebit, TOW_REFUND_REASON)
        end
        releaseTowLock(lockKey)
        -- 余额够却被拒绝 → 账户冻结/资金锁定（QBCore 无独立 frozen 字段）。
        if okDebit and removed ~= true and afterDebit == balance then
            towAudit('手机拖车费拒绝', ('账户冻结：%s (%s) 余额 $%s，银行直扣被拒'):format(
                tostring(GetPlayerName(source)), citizenid, PhoneMoney(balance)), 16711680)
            return cb({ success = false, code = 'account_frozen',
                message = '账户冻结：银行拒绝本次直扣。未扣款，拖车未派发。请联系银行柜台处理。' })
        end
        return cb({ success = false, code = 'system_unavailable',
            message = '系统未响应：银行直扣失败，未扣款。请稍后重试。' })
    end

    local newBalance = afterDebit or (balance - TOW_FEE)
    local refunded = false

    local function rollbackTowDebit(reason)
        if refunded then return end
        refunded = true
        local okRefund, via = refundTowFee(source, citizenid, reason)
        releaseTowLock(lockKey)
        towAudit('手机拖车费回滚', ('%s (%s) 派发失败（%s），退款 $%s（%s）'):format(
            tostring(GetPlayerName(source)), citizenid, tostring(reason),
            PhoneMoney(TOW_FEE), okRefund and via or 'failed'), 16711680)
        if okRefund then
            PhoneNotify(source, {
                title = '🚚 拖车派发失败',
                content = ('拖车费 $%s 已退回银行。'):format(PhoneMoney(TOW_FEE)),
            })
        end
    end

    -- 客户端生成回报（phone:server:towSpawnResult）与 custom-vehicles 自己的
    -- 实体复验回调都收敛到同一个 settle：失败只退一次；成功保留记录等复验结束。
    local pending = { source = source, citizenid = citizenid }
    pending.settle = function(ok, reason)
        if towPending[citizenid] ~= pending then return end
        -- 成功不立刻清记录：实体复验（custom-vehicles 的异步回调）可能稍后才判失败。
        if ok == true then return end
        towPending[citizenid] = nil
        rollbackTowDebit(tostring(reason or 'dispatch_failed'))
    end
    towPending[citizenid] = pending

    local accepted, dispatchReason = dispatchAiTow(source, citizenid, pending.settle)
    if not accepted then
        towPending[citizenid] = nil
        rollbackTowDebit(tostring(dispatchReason or 'dispatch_failed'))
        return cb({ success = false, code = 'system_unavailable',
            message = ('系统未响应：拖车派发失败，拖车费 $%s 已原路退回。请稍后重试。'):format(
                PhoneMoney(TOW_FEE)) })
    end

    -- 兜底清理：客户端与生成模块都没回报时，别让 pending 表无限增长。
    SetTimeout(30000, function()
        if towPending[citizenid] == pending then towPending[citizenid] = nil end
    end)

    towAudit('手机拖车费', ('%s (%s) 银行直扣 $%s，工单 %s'):format(
        tostring(GetPlayerName(source)), citizenid, PhoneMoney(TOW_FEE), requestId), 65535)
    return cb({
        success = true,
        code = 'ok',
        request_id = requestId,
        new_balance = newBalance,
        message = ('拖车已派发，工单 %s。已从银行扣除拖车费 $%s，当前余额 $%s。'):format(
            requestId, PhoneMoney(TOW_FEE), PhoneMoney(newBalance)),
    })
end)

-- 客户端生成回报 → 转发给 custom-vehicles 的服务端复验；失败走同一个退款出口。
-- 只信 source 解析出的 citizenid：requestId 必须属于该玩家自己的 pending 请求，
-- 所以伪造别人的 requestId 既退不了自己的款，也影响不到别人。
QBCore.Functions.CreateCallback('phone:server:towSpawnResult', function(source, cb, requestId, spawnOk, netId, reason)
    cb({ success = true })

    if type(requestId) ~= 'string' or requestId == '' then return end
    local Player = QBCore.Functions.GetPlayer(source)
    local citizenid = Player and Player.PlayerData and Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return end

    local pending = towPending[citizenid]
    if pending then
        pending.settle(spawnOk == true, tostring(reason or 'client_spawn_failed'))
    end

    pcall(function()
        exports['custom-vehicles']:HandleSpawnResult(
            source, citizenid, requestId, spawnOk == true,
            tonumber(netId) or 0, tostring(reason or ''))
    end)
end)
