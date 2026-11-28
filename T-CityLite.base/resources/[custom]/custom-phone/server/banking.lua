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
