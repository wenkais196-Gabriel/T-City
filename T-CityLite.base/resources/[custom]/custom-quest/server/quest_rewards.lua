-- quest_rewards.lua — 任务奖励分发器
--
-- 统一通过 AddScaledMoney 出口发放奖励
-- 支持: 金钱 + 物品 + （未来）经验/技能
--
-- 设计原则: 100% 经统一经济出口，带审计日志

QuestRewards = QuestRewards or {}

local QBCore = exports['qb-core']:GetCoreObject()

--- 发放任务奖励
---@param source number 玩家 source
---@param rewards table 奖励配置 { money = {...}, items = {...} }
---@param questId string 任务 ID（审计用）
---@return boolean success
function QuestRewards.GrantRewards(source, rewards, questId)
    if not rewards then return true end

    -- 动态结算（S5b）：模板声明 rewards.dynamic = true 时，钱/物品/rep 由对应班次模块
    -- 按结算账单发放（bus_v1_* 走 server/bus_shift.lua 的 6 行账单 + 准点率 rep）。
    -- 这里的静态 rewards 只给 tools/dev/quest_econ.py 做估算，不能再发第二遍。
    if rewards.dynamic == true then return true end

    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return false end

    local citizenid = Player.PlayerData.citizenid
    local granted = {}

    -- 1. 金钱奖励（v0.7.2: 物流非自有车抽成）
    if rewards.money then
        local minAmount = rewards.money.min or 0
        local maxAmount = rewards.money.max or minAmount
        local amount = minAmount
        if maxAmount > minAmount then
            amount = math.random(minAmount, maxAmount)
        end
        local accountType = rewards.money.type or Config.Quest.Rewards.DefaultAccountType

        -- v0.7.2: 物流任务非自有车收益打折
        if GetLogisticsBinding then
            local binding = GetLogisticsBinding(citizenid, questId)
            if binding and binding.isRental and binding.rentalFeePct > 0 then
                local cut = math.floor(amount * binding.rentalFeePct / 100)
                amount = amount - cut
                TriggerClientEvent('QBCore:Notify', source,
                    ('📋 非自有车抽成 %d%% (-$%s)'):format(binding.rentalFeePct, QuestMoney(cut)), 'primary')
            end
        end

        -- S6a：货单三层验收（件数/品质/时限）由 logistics_validators 统一算。
        -- 有 manifest 时不再叠加旧的 CalculateCargoDamagePenalty / CalculateTimeBonus（会双扣）。
        local logisticsSettlement = nil
        if type(BuildLogisticsSettlement) == 'function' then
            local ok, value = pcall(BuildLogisticsSettlement, citizenid, questId, amount)
            if ok then logisticsSettlement = value end
        end

        local finalAmount
        if type(logisticsSettlement) == 'table' then
            finalAmount = math.max(0, math.floor(tonumber(logisticsSettlement.finalAmount) or 0))
            if finalAmount ~= amount then
                local note
                if logisticsSettlement.rejected then
                    note = '收货方拒收：本趟运费为 $0'
                else
                    local formatMoney = type(QuestMoney) == 'function' and QuestMoney or tostring
                    note = ('📊 货单验收：运费 $%s → 净 $%s'):format(
                        formatMoney(amount), formatMoney(finalAmount))
                end
                TriggerClientEvent('QBCore:Notify', source, note,
                    finalAmount < amount and 'error' or 'success')
            end
        else
            -- 旧口径：损伤 + 时效倍率（没有 manifest 的模板保持原行为）。
            local damageMultiplier = 1.0
            if CalculateCargoDamagePenalty then
                local dmgMult, dmgNote = CalculateCargoDamagePenalty(citizenid, questId)
                if dmgMult and dmgMult < 1.0 then
                    damageMultiplier = dmgMult
                    if dmgNote then
                        TriggerClientEvent('QBCore:Notify', source, dmgNote, 'error')
                    end
                end
            end

            local timeMultiplier = 1.0
            if CalculateTimeBonus then
                local timeMult, timeNote = CalculateTimeBonus(citizenid, questId)
                if timeMult then
                    timeMultiplier = timeMult
                    if timeNote then
                        local notifyType = timeMult >= 1.0 and 'success' or 'error'
                        TriggerClientEvent('QBCore:Notify', source, timeNote, notifyType)
                    end
                end
            end

            finalAmount = math.floor(amount * damageMultiplier * timeMultiplier + 0.5)
            if finalAmount < 1 then finalAmount = 1 end

            if finalAmount ~= amount then
                local delta = finalAmount - amount
                if delta > 0 then
                    TriggerClientEvent('QBCore:Notify', source,
                        ('📊 时效+货物修正：+$%s'):format(QuestMoney(delta)), 'success')
                else
                    TriggerClientEvent('QBCore:Notify', source,
                        ('📊 时效+货物修正：-$%s'):format(QuestMoney(math.abs(delta))), 'error')
                end
            end
        end

        if finalAmount > 0 then
            -- v0.7.2: 统一走 core_economy 奖励网关；失败才回退 QBCore
            local useScaled = false
            local rewardReason = ('quest:%s'):format(questId)
            if Config.Quest.Rewards.UseAddScaledMoney then
                local gateway = exports['core_economy']
                if gateway and gateway.TriggerReward then
                    local gatewayOk, gatewayResult = pcall(function()
                        return exports['core_economy']:TriggerReward(source, rewardReason, finalAmount, {
                            moneytype = accountType,
                            reason = rewardReason,
                            skipHeat = true,
                        })
                    end)
                    if gatewayOk and gatewayResult then
                        useScaled = true
                    else
                        print(('[quest-rewards] ❌ core_economy failed for %s: %s'):format(
                            rewardReason, tostring(gatewayResult)))
                    end
                end
            end
            if not useScaled then
                print(('[quest-rewards] ⚠️ fallback AddMoney %s $%s'):format(rewardReason, QuestMoney(finalAmount)))
                Player.Functions.AddMoney(accountType, finalAmount, rewardReason)
            end
            table.insert(granted, ('$%s (%s)'):format(QuestMoney(finalAmount), accountType))
        end
    end

    -- 2. 物品奖励
    if rewards.items then
        for _, itemReward in ipairs(rewards.items) do
            if itemReward.name and itemReward.count then
                local count = tonumber(itemReward.count) or 1
                if count > 0 then
                    Player.Functions.AddItem(itemReward.name, count)
                    table.insert(granted, ('%s x%d'):format(itemReward.name, count))
                end
            end
        end
    end

    -- 3. v0.7.0: 声望（Reputation）奖励
    if rewards.rep then
        for repType, amount in pairs(rewards.rep) do
            local repAmount = tonumber(amount) or 0
            if repAmount > 0 then
                Player.Functions.AddRep(repType, repAmount)
                table.insert(granted, ('%s rep +%d'):format(repType, repAmount))
            end
        end
    end

    -- 4. 审计日志
    if #granted > 0 then
        -- 控制台留一行：奖励只发去 Discord webhook，没配 webhook 时"到底发了多少"在本地
        -- 完全不可核对 —— 玩家说没收到钱，运维只能翻 memory 猜。
        print(('[quest-rewards] 💰 %s (%s) quest=%s → %s'):format(
            GetPlayerName(source), citizenid, questId, table.concat(granted, ', ')))
        local logText = ('**%s** (%s) | Quest: %s | Rewards: %s'):format(
            GetPlayerName(source), citizenid, questId,
            table.concat(granted, ', ')
        )
        if exports['custom-logs'] then
            exports['custom-logs']:LogGeneric('任务奖励发放', logText, 65280)
        end

        -- J-3：结算不再占屏（"任务完成"已经说过一次），改成手机凭证可回查
        pcall(function()
            exports['custom-notify']:Push(source, 'phone', '任务结算',
                table.concat(granted, ' | '), { appId = 'quests' })
        end)
    end

    return true
end

print('[quest-rewards] ✅ 任务奖励分发器已加载 (v0.7.0)')
print('[quest-rewards]   统一出口: AddScaledMoney + AddItem + AddRep')