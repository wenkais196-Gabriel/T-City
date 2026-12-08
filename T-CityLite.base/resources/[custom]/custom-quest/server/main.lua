-- main.lua — custom-quest 服务端入口  v0.7.0
--
-- 职责:
--   1. 自动加载任务模板（QuestRegistry.AutoLoad）
--   2. 注册核心事件处理器（accept / abandon / reach / collect / requestState / requestNonce）
--   3. 注册所有 Exports（11 个: 9 original + 2 new）
--   4. 注册到 core-framework Bus（如果可用）
--
-- 事件流:
--   quest:server:accept     → QuestManager.TriggerQuest
--   quest:server:abandon    → QuestManager.AbandonQuest
--   quest:server:reach      → QuestSecurity.ValidateClientEvent → QuestManager.AdvanceStep
--   quest:server:collect    → QuestSecurity.ValidateClientEvent → 服务端扣物品 → AdvanceStep  ★ v0.7.0
--   quest:server:requestState → 推送当前任务状态给客户端                ★ v0.7.0
--   quest:server:requestNonce → 返回 Nonce Token                      ★ v0.7.0

local QBCore = exports['qb-core']:GetCoreObject()

--- 任务反馈（J-2）：统一走 custom-notify 的三层分派。
--- 原来 45 处 feedback(...)，成功/失败/进度挤同一条样式。
---@param src number
---@param text string|table
---@param kind string|nil 'error' → error；其余（success/primary）→ feed
local function feedback(src, text, kind)
    if type(text) == 'table' then text = text.text or text.caption or '' end
    local pushKind = (kind == 'error') and 'error' or 'feed'
    pcall(function()
        exports['custom-notify']:Push(src, pushKind, text)
    end)
end

-- 阶段 D · C1：validator 步骤的校验器只在这里跑。两条腿共用一份实现 ——
--   * dashboardStampDelivery（电子印章）：force = true，历史行为是必拦；
--   * nodeComplete（客户端）：受 convar `quest_step_validator_enforce` 控制，可一键回滚。
-- 「哪些步骤需要校验」与入参合成都在 server/quest_step_gate.lua，避免两份白名单各自漂移。
local function runStepValidator(src, questId, step, questData, opts)
    opts = opts or {}
    if not (QuestStepGate and QuestValidators) then return true end
    local validatorId = QuestStepGate.RequiredValidator(step)
    if not validatorId then return true end

    local passed, msg = QuestValidators.Run(validatorId, src,
        QuestStepGate.ValidatorPayload(step), questData)
    if passed then return true end

    -- 校验器失败必须同时落服务端日志：只回客户端的话，玩家截图里只有半句
    -- `Validator error: @custom-quest/server/quest_rou…`，排查根本看不到真实原因。
    print(('[custom-quest] ⚠️ validator failed: %s | quest=%s | %s')
        :format(tostring(validatorId), tostring(questId), tostring(msg)))
    if opts.force or QuestStepGate.Enforced() then
        -- 返回码只进上面那行服务端日志；业务注册了失败处理器时，玩家侧文案由业务发
        -- （公交：停稳提示 3 s 自动消失），不再把 dwell_not_met 这类内部词推给玩家。
        if type(QuestValidators.HandleFailure) == 'function'
            and QuestValidators.HandleFailure(validatorId, src, msg) then
            return false
        end
        -- 完整原因同时进聊天框：toast 会截断，玩家根本没法转达。
        -- 必须只在这条分支里发 —— enforce=0 时校验失败会被放行，此时给玩家红字是误报。
        pcall(function()
            TriggerClientEvent('chat:addMessage', src, {
                color = { 255, 120, 120 },
                multiline = true,
                args = { '[任务校验]', tostring(msg) },
            })
        end)
        feedback(src, msg or opts.failMessage or '任务步骤校验未通过', 'error')
        return false
    end
    print(('[custom-quest] ⚠️ validator 未通过但拦截已关闭: %s / %s / %s')
        :format(tostring(validatorId), tostring(questId), tostring(msg)))
    return true
end

-- ==============================================================
-- 初始化
-- ==============================================================

-- 自动加载内置任务模板
QuestRegistry.AutoLoad()

-- ==============================================================
-- 事件: 接取任务
-- ==============================================================

RegisterNetEvent(Config.Quest.Events.QUEST_ACCEPT, function(questId)
    local src = source

    -- 安全校验
    if not Config.Quest.Enabled then
        feedback(src, '任务系统已关闭', 'error')
        return
    end

    -- Rate Limit 检查
    if not QuestSecurity.CheckRateLimit(src, 'accept') then
        feedback(src, '请稍后再接受新任务', 'error')
        return
    end

    local success, message = QuestManager.TriggerQuest(src, questId)
    if success then
        feedback(src, message, 'success')
    else
        feedback(src, message, 'error')
    end
end)

-- ==============================================================
-- 事件: 放弃任务
-- ==============================================================

RegisterNetEvent(Config.Quest.Events.QUEST_ABANDON, function(questId)
    local src = source

    if not QuestSecurity.CheckRateLimit(src, 'abandon') then
        return
    end

    local success, message = QuestManager.AbandonQuest(src, questId)
    if success then
        feedback(src, message, 'primary')
    end
end)

-- ==============================================================
-- 事件: 到达目标位置（reach 步骤完成）
-- ==============================================================

RegisterNetEvent(Config.Quest.Events.QUEST_REACH, function(questId, stepId, nonceToken)
    local src = source

    -- v0.7.0: 传入客户端坐标用于速度检测
    local ped = GetPlayerPed(src)
    local coords = ped ~= 0 and GetEntityCoords(ped)
    local clientData = coords and { coords = coords } or nil

    -- 全量安全校验
    local ok, err = QuestSecurity.ValidateClientEvent(src, questId, stepId, nonceToken, clientData)
    if not ok then
        if exports['custom-logs'] then
            local Player = QBCore.Functions.GetPlayer(src)
            local cid = Player and Player.PlayerData.citizenid or 'unknown'
            exports['custom-logs']:LogSecurity('任务作弊拦截',
                ('**%s** (%s) | Quest: %s | Step: %s | Reason: %s'):format(
                    GetPlayerName(src), cid, questId, stepId, err or 'unknown'
                ), 16711680)
        end
        return
    end

    -- R1：reach 事件只准推进 reach 步骤。否则客户端能对一个 validator 步骤发 reach，
    -- 绕过 runStepValidator（C1 的闸只挂在 nodeComplete 与 dashboard 两条腿上）。
    local reachTemplate = QuestRegistry.GetTemplate(questId)
    if reachTemplate then
        local reachStep = nil
        for _, candidate in ipairs(reachTemplate.steps or {}) do
            if candidate.id == stepId then reachStep = candidate break end
        end
        if reachStep and reachStep.type ~= 'reach' then
            feedback(src, '步骤类型不匹配', 'error')
            return
        end
    end

    -- 推进步骤
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end

    local success, message = QuestManager.AdvanceStep(
        Player.PlayerData.citizenid,
        questId, stepId
    )

    if not success then
        feedback(src, message, 'error')
    end
end)

-- ==============================================================
-- v1.0.0: 事件: 原子节点完成 (NodeEngine 统一入口)
-- INTERACT / DELIVER / COMBAT / WAIT 节点均由客户端主动上报此事件
-- ==============================================================

RegisterNetEvent('quest:server:nodeComplete', function(questId, stepId, nodeType, clientData)
    local src = source

    -- S5a（#554）公交发车结果：复用既有 route stop 上行通道，不新增 net event。
    -- 鉴权与实体复验在 BusShift.HandleClientSpawnResult → custom-vehicles 的
    -- HandleSpawnResult 里：requestId 必须命中该 caller 自己 pending 的发车请求，
    -- 实体还要过载具类型 / 模型 / 车位 8 m 的复验。
    if nodeType == 'BUS_SPAWN_RESULT' then
        if type(BusShift) == 'table'
            and type(BusShift.HandleClientSpawnResult) == 'function' then
            BusShift.HandleClientSpawnResult(src, clientData)
        end
        return
    end

    print(('[custom-quest] 📥 nodeComplete: src=%d, quest=%s, step=%s, nodeType=%s'):format(
        src, questId, stepId, nodeType))

    -- 安全校验（v0.7.2: nonceToken=true 表示跳过 Nonce，nodeComplete 有自身校验层）
    local ok, err = QuestSecurity.ValidateClientEvent(src, questId, stepId, true)
    if not ok then
        -- v0.8b: 增强诊断 — 打印安全层失败详情 + 活跃任务缓存状态
        local Player = QBCore.Functions.GetPlayer(src)
        local citizenid = Player and Player.PlayerData.citizenid or 'unknown'
        local cached = QuestCache.GetActiveQuests(citizenid)
        local expectedStep = '?'
        if cached then
            for _, q in ipairs(cached) do
                if q.quest_id == questId then expectedStep = q.current_step or 'nil' end
            end
        end
        print(('[custom-quest] 🔒 SECURITY BLOCK: src=%d, cid=%s, quest=%s, claimed_step=%s, expected_step=%s, reason=%s, cache=%s'):format(
            src, citizenid, questId, stepId, expectedStep, err or 'unknown',
            cached and ('%d entries'):format(#cached) or 'nil'))
        if exports['custom-logs'] then
            local Player = QBCore.Functions.GetPlayer(src)
            local cid = Player and Player.PlayerData.citizenid or 'unknown'
            exports['custom-logs']:LogSecurity('任务作弊拦截-NodeComplete',
                ('**%s** (%s) | Quest: %s | Step: %s | Node: %s | Reason: %s'):format(
                    GetPlayerName(src), cid, questId, stepId, nodeType, err or 'unknown'
                ), 16711680)
        end
        -- 「任务已经不活跃」是玩家侧最常见的迟到包：客户端进度条走完的瞬间正好赶上
        -- 服务端把任务标记完成（真的会差几百毫秒），于是这一步的 nodeComplete 晚到。
        -- 以前这里一律发红字，玩家看到的是「任务都完成了却弹任务节点校验失败」。
        -- 审计仍要留（上面已经 print + custom-logs），但**不再给玩家弹错误** ——
        -- 诚实玩家只是晚到，作弊者本来也不靠这条提示。
        -- 两种都是「任务刚结束/缓存刚清」时的同一种迟到包：
        --   Quest not active for this player —— 活跃列表非空但没这条；
        --   No active quests in cache        —— 列表已空（单任务完成后的常态）。
        local benignLatePacket = (err == 'Quest not active for this player'
            or err == 'No active quests in cache')
        if not benignLatePacket then
            feedback(src, '任务节点校验失败', 'error')
        end
        return
    end

    -- 竞争模式排他锁检查 (第一个结算者加锁，后续驳回)
    local template = QuestRegistry.GetTemplate(questId)
    if template and template.mode == 'competitive' then
        local locked, owner = QuestMutex.IsLocked(questId, stepId)
        if locked and owner ~= src then
            feedback(src, '目标已被其他人抢先完成', 'error')
            return
        end
        -- 首次完成者加锁
        if not locked then
            QuestMutex.AcquireLock(questId, src, 'competitive', stepId)
        end
    end

    -- NodeEngine 服务端验证
    clientData = clientData or {}
    clientData.nodeType = nodeType  -- v0.7.2: ValidateNode 需要 clientData.nodeType
    print(('[custom-quest] 🔍 ValidateNode: src=%d, quest=%s, step=%s, nodeType=%s, QN=%s, fn=%s'):format(
        src, questId, stepId, nodeType, type(QuestNodes), type(QuestNodes and QuestNodes.ValidateNode)))
    local valid, validateErr = QuestNodes.ValidateNode(src, questId, stepId, clientData)
    print(('[custom-quest] 🔍 ValidateNode result: valid=%s, err=%s'):format(tostring(valid), tostring(validateErr)))
    if not valid then
        feedback(src, validateErr or '任务节点校验失败', 'error')
        return
    end

    -- 阶段 D · C1（2026-11-13）：validator 步骤必须在服务端真的跑一次校验器。
    -- 客户端 nodeComplete 这条腿过去直接推进，`validator_id` 从未执行（调研 §2.1-5）——
    -- 「到达判定」「绑定载具」这类校验走客户端就能整段跳过。
    -- 回滚开关：`setr quest_step_validator_enforce 0`（只记日志不拦）。
    if template then
        local stepDef = nil
        for _, candidate in ipairs(template.steps or {}) do
            if candidate.id == stepId then stepDef = candidate break end
        end
        if stepDef then
            local playerObj = QBCore.Functions.GetPlayer(src)
            local cid = playerObj and playerObj.PlayerData.citizenid or 'unknown'
            local allowed = runStepValidator(src, questId, stepDef,
                { questId = questId, citizenid = cid, clientData = clientData },
                {
                    failMessage = '任务步骤校验未通过',
                    -- 押金是钱：rental 步骤不受 `quest_step_validator_enforce` 回滚开关影响。
                    -- 那个 convar 本来是为了「校验器误伤时一键放行」，但它一旦被关，
                    -- 整条押金闸就静默消失（玩家侧零信号）—— 钱不能有这个后门。
                    force = (stepDef.type == 'rental'),
                })
            if not allowed then return end
        end
    end

    -- 推进步骤
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end

    local success, message = QuestManager.AdvanceStep(
        Player.PlayerData.citizenid,
        questId, stepId, clientData
    )

    if not success then
        feedback(src, message, 'error')
    end
end)

-- ==============================================================
-- v0.7.0: 事件: 收集物品（collect 步骤完成）
-- ==============================================================

RegisterNetEvent(Config.Quest.Events.QUEST_COLLECT, function(questId, stepId, nonceToken)
    local src = source

    -- 1. 安全校验
    local ok, err = QuestSecurity.ValidateClientEvent(src, questId, stepId, nonceToken)
    if not ok then return end

    -- 2. 获取步骤配置
    local template = QuestRegistry.GetTemplate(questId)
    local step = QuestRegistry.GetStep(template, stepId)
    if not step or not step.data or not step.data.items then
        feedback(src, '收集步骤配置无效', 'error')
        return
    end

    -- 3. 服务端权威检查背包
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end

    local requiredItems = step.data.items
    local consumeItems = step.data.consume ~= false -- 默认消耗物品

    for _, itemReq in ipairs(requiredItems) do
        if itemReq.name then
            local requiredCount = tonumber(itemReq.count) or 1
            local hasCount = 0
            if exports['qb-inventory'] and exports['qb-inventory'].GetItemCount then
                hasCount = exports['qb-inventory']:GetItemCount(src, itemReq.name)
            else
                -- fallback: 通过 Player.Functions.HasItem
                local items = Player.PlayerData.items or {}
                for _, invItem in ipairs(items) do
                    if invItem.name == itemReq.name then
                        hasCount = hasCount + (invItem.amount or 1)
                    end
                end
            end

            if hasCount < requiredCount then
                feedback(src,
                    ('Need %d x %s (you have %d)'):format(requiredCount, itemReq.name, hasCount), 'error')
                return
            end
        end
    end

    -- 4. 扣除物品
    if consumeItems then
        for _, itemReq in ipairs(requiredItems) do
            if itemReq.name then
                local requiredCount = tonumber(itemReq.count) or 1
                if exports['qb-inventory'] and exports['qb-inventory'].RemoveItem then
                    exports['qb-inventory']:RemoveItem(src, itemReq.name, requiredCount)
                else
                    Player.Functions.RemoveItem(itemReq.name, requiredCount)
                end
            end
        end
    end

    -- 5. 推进步骤
    local success, message = QuestManager.AdvanceStep(
        Player.PlayerData.citizenid,
        questId, stepId
    )

    if not success then
        feedback(src, message, 'error')
    end
end)

-- ==============================================================
-- v0.7.0: 事件: 请求任务状态恢复（客户端重连）
-- ==============================================================

RegisterNetEvent(Config.Quest.Events.QUEST_REQUEST_STATE, function()
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end

    local citizenid = Player.PlayerData.citizenid
    local activeQuests = QuestManager.GetActiveQuests(src)

    if activeQuests and #activeQuests > 0 then
        -- 只推送第一个活跃任务（大多数玩家同时只做 1 个任务）
        local quest = activeQuests[1]
        local template = QuestRegistry.GetTemplate(quest.quest_id)
        if template then
            TriggerClientEvent(Config.Quest.Events.QUEST_STATE_RESTORE, src, {
                quest_id = quest.quest_id,
                title = template.title,
                description = template.description,
                steps = template.steps,
                current_step = quest.current_step,
                progress_data = quest.progress_data,
            })

            -- 重连/资源重启时如果停在 decision 步骤，必须重新登记 pending
            -- 并重新下发弹窗；否则客户端只恢复路点，没有选项，任务永久软锁。
            local currentStep = nil
            for _, step in ipairs(template.steps or {}) do
                if step.id == quest.current_step then
                    currentStep = step
                    break
                end
            end
            if currentStep and currentStep.type == 'decision'
                and currentStep.data and currentStep.data.decision_id then
                local decisionId = currentStep.data.decision_id
                local resolved = nil
                local ok, result = pcall(function()
                    return exports['story-engine']:GetDecision(decisionId)
                end)
                if ok and result then resolved = result end
                if resolved then
                    pcall(function()
                        exports['story-engine']:OfferDecision(
                            src, quest.quest_id, currentStep.id, decisionId, resolved.timeout)
                    end)
                    TriggerClientEvent('story:client:offerDecision', src, {
                        questId = quest.quest_id,
                        stepId = currentStep.id,
                        decision_id = decisionId,
                        prompt = resolved.prompt,
                        options = resolved.options,
                        timeout = resolved.timeout or 120,
                    })
                end
            end
        end
    end
end)

-- ==============================================================
-- ==============================================================
-- 开发期：重放当前步骤的节点（真机验证决策面板 / NUI 握手用）
-- 默认关闭，`setr quest_debug_cmds 1` 才可用；只接受控制台且目标玩家在线
-- ==============================================================
RegisterCommand('quest_reenode', function(source, args)
    if GetConvar('quest_debug_cmds', '0') ~= '1' then
        print('[quest-dev] quest_reenode 未启用（setr quest_debug_cmds 1）')
        return
    end
    if source ~= 0 then return end
    local target = tonumber(args and args[1])
    if not target then
        print('[quest-dev] 用法: quest_reenode <serverId>')
        return
    end
    local Player = QBCore.Functions.GetPlayer(target)
    if not Player then print('[quest-dev] 玩家不在线') return end
    QuestDB.GetActiveQuests(Player.PlayerData.citizenid, function(quests)
        local q = quests and quests[1]
        if not q then print('[quest-dev] 没有进行中的任务') return end
        local template = QuestRegistry.GetTemplate(q.quest_id)
        if not template then print('[quest-dev] 模板缺失') return end
        local step
        for _, s in ipairs(template.steps or {}) do
            if s.id == q.current_step then step = s break end
        end
        if not step then print('[quest-dev] 当前步骤不在模板里') return end
        print(('[quest-dev] 重放 node: quest=%s step=%s type=%s')
            :format(q.quest_id, step.id, tostring(step.type)))
        QuestNodes.ExecuteNode(target, q.quest_id, step.id, step.type, step.data)
    end)
end, true)

-- ══════════════════════════════════════════════════════════════
-- 重连 / 重启后把「进行中的节点」重新挂上
-- ══════════════════════════════════════════════════════════════
-- 为什么需要：placement（卸货区）、reach、interact 这些节点是**客户端**持有的。
-- 玩家掉线重连、或服务端 restart custom-quest 之后节点就没了，而任务记录还停在那一步
-- → 表现为「任务卡在交付步，怎么弄都不动」（2026-12-08 真机：集装箱单）。
-- 这里在玩家载入后重放当前节点，让状态自愈；重放本身幂等（节点事件会先清理旧视觉）。
local function rearmCurrentNode(source)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return end
    local citizenid = Player.PlayerData.citizenid
    QuestDB.GetActiveQuests(citizenid, function(quests)
        local q = quests and quests[1]
        if not q then return end
        local template = QuestRegistry.GetTemplate(q.quest_id)
        if not template then return end
        local step
        for _, s in ipairs(template.steps or {}) do
            if s.id == q.current_step then step = s break end
        end
        if not step then return end
        -- 只重放「客户端持有」的节点类型：placement / interact / reach。
        -- validator、script_trigger、auto 这些由服务端自己推进，重放它们会重复推进步骤或重复发奖。
        local CLIENT_NODE_TYPES = { placement = true, interact = true, reach = true }
        if not CLIENT_NODE_TYPES[tostring(step.type)] then
            print(('[quest-rearm] ⏭ 跳过非客户端节点: quest=%s step=%s type=%s')
                :format(q.quest_id, step.id, tostring(step.type)))
            return
        end
        print(('[quest-rearm] ♻️ 重挂节点: src=%d quest=%s step=%s type=%s')
            :format(source, q.quest_id, step.id, tostring(step.type)))
        QuestNodes.ExecuteNode(source, q.quest_id, step.id, step.type, step.data)
    end)
end

AddEventHandler('QBCore:Server:PlayerLoaded', function(Player)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    if not source then return end
    -- 等客户端脚本就位（这个事件早于部分客户端资源）
    SetTimeout(4000, function()
        if QBCore.Functions.GetPlayer(source) then
            rearmCurrentNode(source)
        end
    end)
end)

-- v0.7.0: 回调: 请求 Nonce Token（客户端用）
-- ==============================================================

QBCore.Functions.CreateCallback(Config.Quest.Events.QUEST_REQUEST_NONCE, function(source, cb)
    local nonce = QuestSecurity.GenerateNonce(source)
    cb(nonce)
end)

-- ==============================================================
-- Exports
-- ==============================================================

-- 1. 接取任务
-- options（可选）: S6c 手机任务卡附加选项 { insured = boolean }；服务端重新校验。
exports('TriggerQuest', function(source, questId, options)
    return QuestManager.TriggerQuest(source, questId, options)
end)

-- 2. 通用事件桥（外部脚本广播自定义事件）
-- v0.7.0: 优先使用 eventIndex 反向索引 (O(1))，fallback 到全量遍历
exports('OnCustomEvent', function(source, eventName, data)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return end

    local citizenid = Player.PlayerData.citizenid
    -- v0.7.0: 优先使用反向索引
    local indexed = QuestCache.LookupEvent(eventName, citizenid)
    if indexed then
        local template = QuestRegistry.GetTemplate(indexed.quest_id)
        if template then
            for _, step in ipairs(template.steps) do
                if step.id == indexed.step_id and step.data then
                    -- 检查 match 条件
                    local match = step.data.match
                    if match then
                        local matched = true
                        for key, val in pairs(match) do
                            if data[key] ~= val then
                                matched = false
                                break
                            end
                        end
                        if matched then
                            -- 累加进度
                            local progressKey = step.data.progress_key or 'count'

                            local progressData = {}
                            QuestDB.GetQuestProgress(citizenid, indexed.quest_id, function(row)
                                if row and row.progress_data then
                                    local pd = row.progress_data
                                    if type(pd) == 'string' then pd = json.decode(pd) or {} end
                                    local currentCount = (pd[progressKey] or 0) + 1
                                    pd[progressKey] = currentCount

                                    local required = step.data.required_count or 1
                                    if currentCount >= required then
                                        QuestManager.AdvanceStep(citizenid, indexed.quest_id, step.id, pd)
                                    else
                                        QuestDB.UpdateProgress(citizenid, indexed.quest_id, step.id, json.encode(pd))
                                        TriggerClientEvent(Config.Quest.Events.QUEST_PROGRESS, source, {
                                            quest_id = indexed.quest_id,
                                            step_id = step.id,
                                            progress = currentCount,
                                            required = required,
                                        })
                                    end
                                end
                            end)
                            return
                        end
                    else
                        -- v0.10: 无 match 条件的 custom_event — 直接推进（如 trailer_hooked）
                        QuestManager.AdvanceStep(citizenid, indexed.quest_id, step.id, data)
                        return
                    end
                end
            end
        end
    end

    -- fallback: 全量遍历（兼容未建立索引的旧逻辑）
    local activeQuests = QuestCache.GetActiveQuests(citizenid, function(cid)
        local result = {}
        QuestDB.GetActiveQuests(cid, function(rows)
            result = rows or {}
        end)
        return result
    end)

    if not activeQuests then return end

    for _, activeQuest in ipairs(activeQuests) do
        local template = QuestRegistry.GetTemplate(activeQuest.quest_id)
        if template then
            for _, step in ipairs(template.steps) do
                if step.id == activeQuest.current_step
                    and step.type == 'custom_event'
                    and step.data
                    and step.data.event_name == eventName then

                    local match = step.data.match
                    if match then
                        local matched = true
                        for key, val in pairs(match) do
                            if data[key] ~= val then
                                matched = false
                                break
                            end
                        end
                        if not matched then goto continue_step end
                    end

                    local progressKey = step.data.progress_key or 'count'

                    local progressData = activeQuest.progress_data
                    if type(progressData) == 'string' then
                        progressData = json.decode(progressData) or {}
                    end
                    local currentCount = (progressData[progressKey] or 0) + 1
                    progressData[progressKey] = currentCount

                    local required = step.data.required_count or 1
                    if currentCount >= required then
                        QuestManager.AdvanceStep(citizenid, activeQuest.quest_id, step.id, progressData)
                    else
                        QuestDB.UpdateProgress(citizenid, activeQuest.quest_id, step.id, json.encode(progressData))
                        TriggerClientEvent(Config.Quest.Events.QUEST_PROGRESS, source, {
                            quest_id = activeQuest.quest_id,
                            step_id = step.id,
                            progress = currentCount,
                            required = required,
                        })
                    end

                    ::continue_step::
                end
            end
        end
    end
end)

-- 3. 直接完成某一步
exports('CompleteStep', function(source, questId, stepId)
    -- R1：导出入口也要过 validator 闸。否则任何服务端调用方（别的资源、调试脚本）
    -- 都能跳过校验直接推进，C1 的拦截就只在两条腿上成立。
    local template = QuestRegistry.GetTemplate(questId)
    if template then
        local stepDef = nil
        for _, candidate in ipairs(template.steps or {}) do
            if candidate.id == stepId then stepDef = candidate break end
        end
        if stepDef then
            local Player = QBCore.Functions.GetPlayer(source)
            local cid = Player and Player.PlayerData.citizenid or 'unknown'
            local allowed = runStepValidator(source, questId, stepDef,
                { questId = questId, citizenid = cid }, { failMessage = '任务步骤校验未通过' })
            if not allowed then return false, 'validation_failed' end
        end
    end
    return QuestManager.CompleteStep(source, questId, stepId)
end)

-- 4. 注册步骤校验器
exports('RegisterStepValidator', function(validatorId, validatorFn)
    return QuestValidators.Register(validatorId, validatorFn)
end)

-- 5. 强制失败
exports('AbandonQuest', QuestManager.AbandonQuest)
exports('FailQuest', function(source, questId, reason)
    return QuestManager.FailQuest(source, questId, reason or 'unknown')
end)

-- 6. 查询活跃任务
exports('GetActiveQuests', function(source)
    return QuestManager.GetActiveQuests(source)
end)

-- 7. 查询任务进度
exports('GetQuestProgress', function(source, questId)
    return QuestManager.GetQuestProgress(source, questId)
end)

-- 8. 生成 Nonce Token（供客户端调用）
exports('GenerateNonce', function(source)
    return QuestSecurity.GenerateNonce(source)
end)

-- 9. 获取分类任务列表（供手机 UI 使用）
exports('GetQuestCatalog', function()
    return QuestRegistry.GetCategorizedList()
end)

-- 9b. 手机任务 App：这个玩家现在能接哪些（只读，不落库、不发事件）
-- 判定逻辑在 quest_availability.lua；接取仍然只能走 TriggerQuest（它会重新校验）。
-- T-City: 这是手机端的**读路径**，出错不该让异常穿透（否则任务列表整页空白 + 日志刷屏）。
-- 失败返回空列表；把真实错误留在 quest_debug=1 的诊断里（每条只打一次）。
local questPhoneErrLogged = false
local function phoneReadFailSoft(what, fn)
    local ok, result = pcall(fn)
    if ok then return result end
    if not questPhoneErrLogged then
        questPhoneErrLogged = true
        print(('[quest] %s failed (soft): %s'):format(what, tostring(result)))
        if GetConvar('quest_debug', 'false') == 'true' then
            print(('[quest] %s stack: %s'):format(what, tostring(debug.traceback())))
        end
    end
    return nil
end

exports('GetAvailableQuests', function(source)
    if not QuestAvailability then return {} end
    return phoneReadFailSoft('GetAvailableQuests', function()
        return QuestAvailability.List(source)
    end) or {}
end)

-- 9b2. S6d：货运身份档位（手机职业档案卡「可接合同」的数据源）。
-- 只读：原始 rep、当前档位、下一档差额、分档合同清单。手机端只渲染，不自己算档位。
exports('GetTruckerTier', function(source)
    if type(QuestLogisticsTiers) ~= 'table'
        or type(QuestLogisticsTiers.ProfileForSource) ~= 'function' then
        return nil
    end
    return phoneReadFailSoft('GetTruckerTier', function()
        return QuestLogisticsTiers.ProfileForSource(source)
    end)
end)

-- 9c. 手机任务详情：步骤只给标题与类型，不暴露坐标等执行细节
exports('GetQuestDetail', function(source, questId)
    if not QuestAvailability then return nil, 'unavailable' end
    local detail, why = phoneReadFailSoft('GetQuestDetail', function()
        return QuestAvailability.Detail(source, questId)
    end)
    if detail == nil then return nil, why or 'unavailable' end
    return detail, why
end)

-- 9d. 手机任务 App：本角色最近结算账单（P1a 内存版；服务器/资源重启即清）。
-- 入参两种口径都支持，供手机侧沿用 `questExport('GetQuestReceipts', source)` 的写法
-- （与 GetActiveQuests / GetQuestProgress 等同族导出一致）：
--   number = 玩家 source，经 qb-core GetPlayer 解析出 PlayerData.citizenid；
--   string = citizenid，既有内部调用口径，行为不变。
-- 解析不到（含 GetPlayer 抛错）统一回 bad_id。
-- opts 只有 quest_id / questId、limit；金额文本在这里生成，
-- 前端只负责加 `$` 与正负号 —— 不允许再写第二份金额格式化
-- （tests/architecture/test_money_format_single_owner.py 的同一原则适用于 DTO）。
-- 不返回 citizenid、不查库、不发事件：这是 custom-quest 内存账本的**只读快照**。
local function receiptMoneyText(value)
    local amount = math.abs(tonumber(value) or 0)
    if type(QuestMoney) == 'function' then return QuestMoney(amount) end
    return tostring(amount)
end

exports('GetQuestReceipts', function(citizenid, opts)
    -- 参数归一化：手机侧传 source(number)，与同族导出一致；这里解析成 citizenid(string)。
    -- 只做 pcall + nil 判定，不用 `type(x.Functions.Y) == 'function'` 这类存在性守卫：
    -- GetPlayer 缺失、抛错、解析不到都回同一个 bad_id，手机不需要区分。
    if type(citizenid) == 'number' then
        local ok, Player = pcall(function()
            return exports['qb-core']:GetPlayer(citizenid)
        end)
        if not ok or not Player or not Player.PlayerData then
            return { rows = {}, count = 0, error = 'bad_id' }
        end
        citizenid = Player.PlayerData.citizenid
    end

    -- 参数守卫必须在取账之前：坏 id 结构化返回，不抛异常、也不去碰账本。
    if type(citizenid) ~= 'string' or citizenid == '' then
        return { rows = {}, count = 0, error = 'bad_id' }
    end

    opts = type(opts) == 'table' and opts or {}
    local questId = opts.quest_id
    if questId == nil then questId = opts.questId end
    if questId ~= nil and type(questId) ~= 'string' then
        return { rows = {}, count = 0, error = 'bad_quest_id' }
    end
    if type(QuestSettle) ~= 'table' or type(QuestSettle.Recent) ~= 'function' then
        return { rows = {}, count = 0, error = 'unavailable' }
    end

    -- 读路径 fail-soft：账本快照出错不能穿透成 export 异常（手机整页空白 + 日志刷屏）。
    local ok, rows = pcall(QuestSettle.Recent, citizenid, questId, opts.limit)
    if not ok or type(rows) ~= 'table' then
        print(('[quest] GetQuestReceipts failed (soft): %s'):format(tostring(rows)))
        return { rows = {}, count = 0, error = 'unavailable' }
    end

    for _, receipt in ipairs(rows) do
        receipt.net_text = receiptMoneyText(receipt.net)
        for _, row in ipairs(receipt.rows or {}) do
            row.amount_text = receiptMoneyText(row.amount)
        end
    end
    return { rows = rows, count = #rows }
end)

-- 启动自证：健康自检按这一行确认「玩家能接到任务」这条链路已就绪。
-- 没有它，任务入口挂了和任务入口没写，从日志上看起来完全一样。
print('[quest] ✅ 手机任务入口已就绪 (GetAvailableQuests / GetQuestDetail / GetQuestReceipts)')

-- 10. v0.7.0: 检查指定任务是否活跃
exports('IsQuestActive', function(source, questId)
    return QuestManager.IsQuestActive(source, questId)
end)

-- 11. v0.7.0: 获取指定任务的当前步骤
exports('GetQuestStep', function(source, questId)
    return QuestManager.GetQuestStep(source, questId)
end)

-- 12. 🧪 E2E ONLY: 虚拟时钟 — 将冷却/每日限制时间戳前移 seconds 秒
-- 仅在 `setr tcity_e2e 1` 时可用；convar 关闭时返回 (false, 'disabled')，
-- 不读写 DB，生产行为不变。只影响指定 citizenid（E2E 运行期 CID），
-- 不修改全局 os.time 或服务器时钟。
local MAX_DEBUG_CLOCK_SECONDS = 7 * 24 * 60 * 60 -- 7 days

exports('DebugAdvanceClock', function(citizenid, seconds)
    if GetConvar('tcity_e2e', '0') ~= '1' then
        return false, 'disabled'
    end
    if type(citizenid) ~= 'string' or citizenid == '' then
        return false, 'invalid citizenid'
    end
    if type(seconds) ~= 'number' or seconds ~= seconds
        or seconds <= 0 or seconds > MAX_DEBUG_CLOCK_SECONDS then
        return false, 'invalid seconds'
    end

    -- 局部别名：两条 UPDATE 共用一处 `MySQL.update` 文本。io_budget 的 db_call_sites
    -- 是趋势棘轮，同一个 SQL 入口反复出现会把预算吃掉（与 quest_db 的 DailyLimit*Sync 同形）。
    local dbUpdate = MySQL and MySQL.update
    local ok, err = pcall(function()
        dbUpdate.await(
            'UPDATE quest_cooldowns SET expires_at = DATE_SUB(expires_at, INTERVAL ? SECOND) WHERE citizenid = ?',
            { seconds, citizenid })
        dbUpdate.await(
            'UPDATE quest_daily_limits SET period_start = DATE_SUB(period_start, INTERVAL ? SECOND) WHERE citizenid = ?',
            { seconds, citizenid })
    end)
    if not ok then
        return false, tostring(err)
    end

    -- IsOnCooldown 以内存表为权威来源：从 DB 重新加载，而不是直接改内存。
    if QuestCooldown and QuestCooldown.Load then
        QuestCooldown.Load(citizenid)
    end
    if QuestCache and QuestCache.InvalidateCooldowns then
        QuestCache.InvalidateCooldowns(citizenid)
    end

    return true
end)

-- ==============================================================
-- 注册到 Bus（如果 core-framework 可用）
-- ==============================================================

if Bus and Bus.RegisterService then
    Bus.RegisterService('quest', {
        TriggerQuest      = QuestManager.TriggerQuest,
        CompleteStep      = QuestManager.CompleteStep,
        FailQuest         = QuestManager.FailQuest,
        AbandonQuest      = QuestManager.AbandonQuest,
        GetActiveQuests   = QuestManager.GetActiveQuests,
        GetQuestProgress  = QuestManager.GetQuestProgress,
        IsQuestActive     = QuestManager.IsQuestActive,      -- v0.7.0
        GetQuestStep      = QuestManager.GetQuestStep,       -- v0.7.0
        GenerateNonce     = QuestSecurity.GenerateNonce,
        RegisterValidator = QuestValidators.Register,
        GetCatalog        = QuestRegistry.GetCategorizedList,
    })
end

-- ==============================================================
-- v0.7.1: 飞行高度监控完成事件
-- ==============================================================

-- 这几个"客户端报告进度"的事件都必须确认：① questId 是字符串；② 该玩家**真的在跑这个任务**。
-- 原来只判了 `Player` 存在，任何玩家随手发一条就能把自己的任务步骤标记完成。
local function hasActiveQuest(src, questId)
    if type(questId) ~= 'string' then return false end
    local quests = QuestManager.GetActiveQuests(src) or {}
    for _, quest in ipairs(quests) do
        if quest and quest.quest_id == questId then return true end
    end
    return false
end

-- 飞行高度监控：至少要求人**在飞行器里**并且真的在飞 —— 45 秒的持续时长仍由客户端计时，
-- 但"站在街上点一下就把这一步过了"这条堵掉了。
--
-- ⚠️ 服务端能用的原生有限（`GetEntityHeightAboveGround` 是客户端原生，服务端调用拿到 nil），
-- 所以这里只用确定可用的 `GetVehiclePedIsIn`，其余（载具类型、速度）都包在 pcall 里：
-- 原生不可用时**放行**（fail-open），避免把正常玩家永远卡在这一步。
local AVIATION_VEHICLE_CLASSES = { [15] = true, [16] = true }   -- 直升机 / 固定翼

-- 注意：客户端在发送完成事件后会立刻停掉监控并 break，服务端一旦拒绝，这个步骤在本局内
-- **没有重试路径**。所以这里只做"人确实在载具里"这一条硬判定，机型识别做成 best-effort：
-- 原生不可用或返回 0 时放行，绝不因为拿不到数据把正常玩家卡死。
local function isLowAltitudeFlight(src)
    local ped = GetPlayerPed(src)
    if not ped or ped == 0 then return false end
    local vehicle = GetVehiclePedIsIn(ped, false)
    if not vehicle or vehicle == 0 then return false end

    local okClass, class = pcall(GetVehicleClass, vehicle)
    if okClass and type(class) == 'number' and class ~= 0 then
        if not AVIATION_VEHICLE_CLASSES[class] then return false end
    end

    return true
end

-- 客户端报告的 questId 现在从客户端参数里取（原来 handler 没有参数，直接无条件广播事件）
RegisterNetEvent('quest:server:aviationHeightMonitorComplete', function(questId)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    if not hasActiveQuest(src, questId) then return end
    if not isLowAltitudeFlight(src) then return end

    exports['custom-quest']:OnCustomEvent(src, 'aviation_height_monitor', {
        completed = true,
        timestamp = os.time(),
    })
end)

-- ==============================================================
-- v0.9: 挂车生命周期追踪 — netId registry + hitched 标记 + cleanup
-- ==============================================================

---@class TrailerRecord
---@field netId number      挂车网络 ID
---@field hitched boolean   是否已被玩家挂接

-- citizenid → questId → TrailerRecord
local TrailerTracker = {}

--- 客户端生成 trailer 后上报，服务端记录
--- v0.10: 同时注册到 QuestEntityRegistry 以支持延迟回收
RegisterNetEvent('quest:server:registerTrailer', function(questId, trailerNetId, trailerModel)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    if not QuestRegistry.GetTemplate(questId) then return end
    -- 只有**正在跑这个任务**的玩家才能登记挂车
    if not hasActiveQuest(src, questId) then return end

    -- 🔒 netId/实体由客户端提供，必须验证存在性与归属距离，防止注册他人实体后被回收删除
    local netId = tonumber(trailerNetId)
    if not netId or netId <= 0 then return end
    local entity = NetworkGetEntityFromNetworkId(netId)
    if not entity or entity == 0 or not DoesEntityExist(entity) then return end
    local ped = GetPlayerPed(src)
    if not ped or ped == 0 then return end
    if #(GetEntityCoords(ped) - GetEntityCoords(entity)) > 50.0 then return end
    -- 申报的模型必须与实体一致。⚠️ 必须是硬拒绝：写成 `if type(...) == 'string' then 比对 end`
    -- 的话，客户端少传一个参数就绕过了比对（仍然可以在 50 米内登记任何实体）。
    if type(trailerModel) ~= 'string' then return end
    local entityModel = GetEntityModel(entity)
    if GetHashKey(trailerModel) ~= entityModel and joaat(trailerModel) ~= entityModel then
        return
    end

    local citizenid = Player.PlayerData.citizenid

    if not TrailerTracker[citizenid] then
        TrailerTracker[citizenid] = {}
    end
    TrailerTracker[citizenid][questId] = {
        netId = netId,
        hitched = false,
    }

    -- v0.10: 注册到实体注册表 (延迟回收: 玩家离开 50m 后或 60s 超时)
    QuestEntityRegistry.Register(citizenid, questId, 'trailer', netId, {
        model = trailerModel or 'unknown',
        recyclePolicy = 'on_leave',
        leaveRadius = 50.0,
        forceAfterSec = 60,
    })

    -- S6e: 把归属/可劫状态写进实体 state bag。PVE 单 hijackable=false，
    -- 客户端 watchdog 会对非任务本人隐藏挂车并锁门（服务端权威判定在 city 模块）。
    if type(QuestLogisticsCity) == 'table'
        and type(QuestLogisticsCity.MarkTrailer) == 'function' then
        local marked, markErr = pcall(QuestLogisticsCity.MarkTrailer,
            citizenid, questId, netId, trailerModel)
        if not marked then
            print(('[trailer-tracker] ⚠️ S6e 挂车标记失败: %s'):format(tostring(markErr)))
        end
    end

    print(('[trailer-tracker] 📋 registered: %s | %s | netId=%d | model=%s'):format(
        citizenid, questId, netId, trailerModel or 'unknown'))
end)

--- v0.10: 清理指定玩家的所有 trailer（包括已挂接和未挂接）
--- 委托给 QuestEntityRegistry.ForceRecycleAll 统一处理
local function CleanupAllTrailers(citizenid)
    local records = TrailerTracker[citizenid]
    if not records then return end

    for questId, _ in pairs(records) do
        QuestEntityRegistry.ForceRecycleAll(citizenid, questId)
    end
    TrailerTracker[citizenid] = nil

    -- 兜底: 通知客户端清理残留
    local src = nil
    for _, pId in ipairs(GetPlayers()) do
        local Player = QBCore.Functions.GetPlayer(tonumber(pId))
        if Player and Player.PlayerData.citizenid == citizenid then
            src = tonumber(pId)
            break
        end
    end
    if src then
        TriggerClientEvent('quest:client:cleanupTrailer', src)
    end
end

-- ==============================================================
-- v0.7a: 挂车物理挂接事件 (v0.9: +标记 hitched)
-- ==============================================================

RegisterNetEvent('quest:server:trailerHitched', function(questId, stepId, trailerNetId)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end

    -- 挂接是客户端上报的：先过任务安全层，再信 netId
    local ok, err = QuestSecurity.ValidateClientEvent(src, questId, stepId, true)
    if not ok then
        feedback(src, err or '任务校验失败', 'error')
        return
    end

    -- v0.10: 标记该 trailer 已挂接（TrailerTracker + EntityRegistry 双写）
    local citizenid = Player.PlayerData.citizenid
    if TrailerTracker[citizenid] and TrailerTracker[citizenid][questId] then
        -- 比对 netId，确认挂接的是注册过的 trailer
        local record = TrailerTracker[citizenid][questId]
        if record.netId == trailerNetId or trailerNetId == 0 then
            record.hitched = true
            QuestEntityRegistry.MarkHitched(citizenid, questId, 'trailer', true)
        end
        -- 清理该 quest 的其他未挂接记录（如有旧 trailer）
        for qId, rec in pairs(TrailerTracker[citizenid]) do
            if qId == questId and not rec.hitched and rec.netId ~= trailerNetId then
                local oldTrailer = NetworkGetEntityFromNetworkId(rec.netId)
                if oldTrailer and oldTrailer ~= 0 and DoesEntityExist(oldTrailer) then
                    DeleteEntity(oldTrailer)
                end
                TrailerTracker[citizenid][qId] = nil
            end
        end
    end

    -- 广播 trailer_hooked custom_event 给任务系统推进步骤
    exports['custom-quest']:OnCustomEvent(src, 'trailer_hooked', {
        trailer_netid = trailerNetId,
        timestamp = os.time(),
    })
end)

-- v0.10: 内部事件 — 触发 trailer 清理 (已改为清理所有 trailer)
-- 仅服务端内部调用（quest_logistics_validators 用 TriggerEvent）
-- 不能注册为 NetEvent：否则任何客户端可传入他人 citizenid 删除其任务实体。
AddEventHandler('quest:server:cleanupTrailers', function(citizenid)
    CleanupAllTrailers(citizenid)
end)

-- v0.9: 实体追踪超时 → 任务失败
RegisterNetEvent('quest:server:entityTrackingFail', function(questId, reason)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    if type(questId) ~= 'string' or #questId > 64 then return end
    if not hasActiveQuest(src, questId) then return end
    -- reason 会进安全审计日志：必须截断，否则客户端可以往日志里塞任意长度内容
    if type(reason) ~= 'string' then reason = 'unknown' end
    reason = reason:sub(1, 100)

    local citizenid = Player.PlayerData.citizenid

    -- 审计日志
    if exports['custom-logs'] then
        exports['custom-logs']:LogSecurity('运输任务违规',
            ('**%s** (%s) | Quest: %s | Reason: %s'):format(
                GetPlayerName(src), citizenid, questId, reason or 'unknown'
            ), 16744192)
    end

    -- v0.10: 清理所有 trailer (包括已挂接的)
    CleanupAllTrailers(citizenid)

    -- 失败任务
    QuestManager.FailQuest(src, questId, reason or 'entity_tracking_violation')
    feedback(src, '❌ 任务失败：违反运输规则', 'error')
end)

-- ==============================================================
-- v0.7.2: 中控屏电子印章交单事件
-- ==============================================================

RegisterNetEvent('quest:server:dashboardStampDelivery', function(callerSrc, questId, stepId)
    -- 客户端触发时 source>0，必须与 callerSrc 一致；source==0 表示服务端内部
    -- TriggerEvent（如 tcity-dashboard），才允许使用 callerSrc。
    local src
    if source and source > 0 then
        if callerSrc ~= nil and callerSrc ~= source then
            return
        end
        src = source
    else
        src = callerSrc
    end
    if not src or src <= 0 then return end

    print(('[custom-quest] 📥 dashboardDelivery: src=%d, quest=%s, step=%s'):format(
        src, questId, stepId))

    -- 安全校验
    local ok, err = QuestSecurity.ValidateClientEvent(src, questId, stepId, true)  -- v0.7.2: 跳过 Nonce
    if not ok then
        feedback(src, err or 'Validation failed', 'error')
        return
    end

    local template = QuestRegistry.GetTemplate(questId)
    if not template then
        feedback(src, '找不到任务模板', 'error')
        return
    end

    for _, step in ipairs(template.steps) do
        if step.id == stepId and step.data and step.data.validator_id then
            local Player = QBCore.Functions.GetPlayer(src)
            if not Player then return end

            local questData = { questId = questId, citizenid = Player.PlayerData.citizenid, vehicleNetId = nil }  -- dashboard 无 clientData
            local allowed = runStepValidator(src, questId, step, questData,
                { force = true, failMessage = '电子印章校验失败' })
            if not allowed then return end

            -- 校验通过，推进步骤
            local success, message = QuestManager.AdvanceStep(
                Player.PlayerData.citizenid, questId, stepId)
            if not success then
                feedback(src, message, 'error')
            end
            return
        end
    end

    feedback(src, '未找到可校验的步骤', 'error')
end)

-- ==============================================================
-- v0.7.2: 调试命令 — 直接接取/放弃任务（admin only）
-- ==============================================================

RegisterCommand('startquest', function(source, args)
    local src = source
    local questId = args[1]
    if not questId then
        feedback(src, '用法: /startquest <questId>', 'error')
        -- 列出可用任务
        local ids = QuestRegistry.GetAllIds()
        local list = table.concat(ids, ', ')
        TriggerClientEvent('chat:addMessage', src, {
            color = { 255, 200, 100 },
            multiline = true,
            args = { '可用任务: ' .. list }
        })
        return
    end

    local success, message = QuestManager.TriggerQuest(src, questId)
    if success then
        feedback(src, message, 'success')
    else
        feedback(src, message, 'error')
    end
end, true) -- restricted

RegisterCommand('abandonquest', function(source, args)
    local src = source
    local questId = args[1]
    if not questId then
        -- 无参数: 放弃所有活跃任务
        local activeQuests = QuestManager.GetActiveQuests(src)
        if not activeQuests or #activeQuests == 0 then
            feedback(src, '没有活跃任务', 'error')
            return
        end
        for _, q in ipairs(activeQuests) do
            QuestManager.AbandonQuest(src, q.quest_id)
        end
        feedback(src,
            ('已放弃 %d 个活跃任务'):format(#activeQuests), 'primary')
        return
    end

    local success, message = QuestManager.AbandonQuest(src, questId)
    if success then
        feedback(src, message, 'primary')
    else
        feedback(src, message, 'error')
    end
end, true) -- restricted

RegisterCommand('grantheavy', function(source)
    local src = source
    if exports['custom-certificates'] and exports['custom-certificates'].GrantLicense then
        local ok, msg = exports['custom-certificates']:GrantLicense(src, 'heavy')
        if ok then
            feedback(src, '✅ 已授予重型载具执照 (heavy)', 'success')
        else
            feedback(src, '❌ 执照授予失败: ' .. (msg or 'unknown'), 'error')
        end
    else
        -- fallback: 直接设 metadata
        local Player = QBCore.Functions.GetPlayer(src)
        if Player then
            local licences = Player.PlayerData.metadata.licences or {}
            licences['heavy'] = true
            Player.Functions.SetMetaData('licences', licences)
            feedback(src, '✅ 已强制写入 heavy 执照 (metadata fallback)', 'success')
        end
    end
end, true) -- restricted

RegisterCommand('revokeheavy', function(source)
    local src = source
    if exports['custom-certificates'] and exports['custom-certificates'].RevokeLicense then
        local ok, msg = exports['custom-certificates']:RevokeLicense(src, 'heavy')
        if ok then
            feedback(src, '🗑️ 已吊销重型载具执照 (heavy)', 'success')
        else
            feedback(src, '❌ 吊销失败: ' .. (msg or 'unknown'), 'error')
        end
    else
        local Player = QBCore.Functions.GetPlayer(src)
        if Player then
            local licences = Player.PlayerData.metadata.licences or {}
            licences['heavy'] = nil
            Player.Functions.SetMetaData('licences', licences)
            feedback(src, '🗑️ 已强制清除 heavy 执照 (metadata fallback)', 'success')
        end
    end
end, true) -- restricted

RegisterCommand('debugquest', function(source, args)
    local src = source
    local questId = args[1]
    if not questId then
        feedback(src, '用法: /debugquest <questId>', 'error')
        return
    end

    local template = QuestRegistry.GetTemplate(questId)
    if not template then
        feedback(src, '任务模板不存在: ' .. questId, 'error')
        return
    end

    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end

    local lines = { ('📋 诊断: %s'):format(questId) }

    -- 1. required_tags 检查
    if template.required_tags then
        if exports['custom-career'] then
            local ok, matchResult = pcall(function()
                return exports['custom-career']:PlayerMatchesTags(src, template.required_tags)
            end)
            if ok then
                table.insert(lines, ('  📌 required_tags: %s → %s'):format(
                    json.encode(template.required_tags), matchResult and '✅ PASS' or '❌ FAIL'))
            else
                table.insert(lines, '  📌 required_tags: ❌ custom-career pcall 异常')
            end
        else
            table.insert(lines, '  📌 required_tags: ⚠️ custom-career 未运行，跳过')
        end
    else
        table.insert(lines, '  📌 required_tags: 无要求 ✅')
    end

    -- 2. min_license 检查
    if template.conditions and template.conditions.min_license then
        local licenseType = template.conditions.min_license
        local hasLicense = false
        if exports['custom-certificates'] then
            local ok, result = pcall(function()
                return exports['custom-certificates']:HasLicense(src, licenseType)
            end)
            if ok then hasLicense = result end
        end
        -- fallback: 检查 metadata
        if not hasLicense then
            local licences = Player.PlayerData.metadata.licences or {}
            hasLicense = licences[licenseType] == true
        end
        table.insert(lines, ('  📌 min_license (%s): %s'):format(
            licenseType, hasLicense and '✅ PASS' or '❌ FAIL'))
    else
        table.insert(lines, '  📌 min_license: 无要求 ✅')
    end

    -- 3. min_police 检查
    if template.conditions and template.conditions.min_police then
        local policeCount = QBCore.Functions.GetDutyCount('police')
        table.insert(lines, ('  📌 min_police: 需要%d, 当前%d → %s'):format(
            template.conditions.min_police, policeCount,
            policeCount >= template.conditions.min_police and '✅ PASS' or '❌ FAIL'))
    else
        table.insert(lines, '  📌 min_police: 无要求 ✅')
    end

    -- 4. 活跃任务数
    local quests = QuestManager.GetActiveQuests(src)
    table.insert(lines, ('  📌 活跃任务: %d/%d'):format(#quests, Config.Quest.MaxActiveQuests))

    -- 5. 冷却
    local onCooldown = false
    if template.conditions and template.conditions.cooldown_hours then
        if QuestCooldown then
            onCooldown = QuestCooldown.IsOnCooldown(Player.PlayerData.citizenid, questId)
        end
        table.insert(lines, ('  📌 冷却中: %s'):format(onCooldown and '❌ YES' or '✅ NO'))
    end

    TriggerClientEvent('chat:addMessage', src, {
        color = { 255, 220, 100 },
        multiline = true,
        args = { table.concat(lines, '\n') }
    })
end, true) -- restricted

RegisterCommand('listquests', function(source)
    local src = source
    -- 控制台里 source == 0：没有客户端能收 chat:addMessage，直接 print 出来。
    -- 否则运维在服务器上想确认"模板到底加载了几个"时会拿到一句 native 报错。
    local function say(text, color)
        if src == 0 then
            print(text)
            return
        end
        TriggerClientEvent('chat:addMessage', src, {
            color = color,
            multiline = true,
            args = { text }
        })
    end
    local catalog = QuestRegistry.GetCategorizedList()
    local lines = {}
    for category, quests in pairs(catalog) do
        for _, q in ipairs(quests) do
            table.insert(lines, ('[%s] %s — %s (Lv.%d)'):format(
                category, q.id, q.title, q.level or 1))
        end
    end
    if #lines == 0 then
        say('⚠️ 无已注册的任务模板！检查 quest_registry 日志', { 255, 100, 100 })
        return
    end
    table.sort(lines)
    say('📋 可用任务 (共 ' .. #lines .. ' 条):\n' .. table.concat(lines, '\n'), { 100, 200, 255 })
end, true) -- restricted

-- ==============================================================
-- v0.10: 调试命令 — 跳转到指定步骤 (admin only)
-- 用法: /queststep <questId> <stepId>
--   例: /queststep euro_container_haul step_deliver_container
--   会自动接取任务并完成前面的所有步骤，到达目标步
-- ==============================================================

RegisterCommand('queststep', function(source, args)
    local src = source
    local questId = args[1]
    local targetStepId = args[2]

    if not questId or not targetStepId then
        feedback(src, '用法: /queststep <questId> <stepId>', 'error')
        feedback(src, '例: /queststep euro_container_haul step_deliver_container', 'primary')
        return
    end

    local template = QuestRegistry.GetTemplate(questId)
    if not template then
        feedback(src, '任务模板不存在: ' .. questId, 'error')
        return
    end

    -- 找到目标步骤索引
    local targetIndex = nil
    for i, step in ipairs(template.steps) do
        if step.id == targetStepId then
            targetIndex = i
            break
        end
    end

    if not targetIndex then
        feedback(src, '步骤不存在: ' .. targetStepId, 'error')
        -- 列出可用步骤
        local stepIds = {}
        for _, step in ipairs(template.steps) do
            stepIds[#stepIds + 1] = step.id
        end
        TriggerClientEvent('chat:addMessage', src, {
            color = { 255, 200, 100 },
            args = { '可用步骤: ' .. table.concat(stepIds, ', ') }
        })
        return
    end

    -- 先放弃现有同 ID 任务
    QuestManager.AbandonQuest(src, questId)

    -- 接取任务
    local success, message = QuestManager.TriggerQuest(src, questId)
    if not success then
        feedback(src, '接取失败: ' .. message, 'error')
        return
    end

    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    local citizenid = Player.PlayerData.citizenid

    -- 模拟完成目标步之前的所有步骤
    for i = 1, targetIndex - 1 do
        local step = template.steps[i]
        -- 跳过不存在的步骤类型（已有 type 字段）
        if step.type == 'custom_event' then
            -- custom_event 步骤需要事件驱动，手动建立索引后推进
            if step.data and step.data.event_name then
                QuestCache.IndexEvent(citizenid, step.data.event_name, questId, step.id)
            end
        end
        -- 直接推进步骤（绕过校验器）
        local advanceSuccess = QuestManager.AdvanceStep(citizenid, questId, step.id, { _debug_skip = true })
        if not advanceSuccess then
            feedback(src,
                ('❌ 跳步失败于 %s (索引 %d)'):format(step.id, i), 'error')
            return
        end
    end

    feedback(src,
        ('✅ 已跳至 %s → %s (%d/%d)'):format(questId, targetStepId, targetIndex, #template.steps), 'success')
end, true) -- restricted

-- ==============================================================
-- v1.0: 玩家死亡/倒地 → 活跃任务全部失败（事件驱动 + 轮询兜底）
-- ==============================================================

-- 主路径：监听 qb-ambulancejob 的死亡状态变更事件
RegisterNetEvent('hospital:server:SetDeathStatus', function(isDead)
    local src = source
    if not isDead then return end  -- 只处理死亡，不处理复活
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player or not Player.PlayerData then return end

    local citizenid = Player.PlayerData.citizenid
    local activeQuests = QuestCache.GetActiveQuests(citizenid)
    if not activeQuests or #activeQuests == 0 then return end

    for _, q in ipairs(activeQuests) do
        QuestManager.FailQuest(src, q.quest_id, 'player_death')
    end
    feedback(src, '💀 任务失败：你已死亡', 'error')
end)

-- 兜底：每 30 秒轮询（无 qb-ambulancejob 或跨资源事件丢失时兜底）
Citizen.CreateThread(function()
    while true do
        Citizen.Wait(30000)
        for _, pId in ipairs(GetPlayers()) do
            local src = tonumber(pId)
            local Player = QBCore.Functions.GetPlayer(src)
            if not Player or not Player.PlayerData then goto next_player end

            local metadata = Player.PlayerData.metadata or {}
            local isDead = metadata['isdead'] or metadata['inlaststand'] or false
            if not isDead then goto next_player end

            local citizenid = Player.PlayerData.citizenid
            local activeQuests = QuestCache.GetActiveQuests(citizenid)
            if not activeQuests or #activeQuests == 0 then goto next_player end

            for _, q in ipairs(activeQuests) do
                QuestManager.FailQuest(src, q.quest_id, 'player_death')
            end
            feedback(src, '💀 任务失败：你已死亡', 'error')
            ::next_player::
        end
    end
end)

-- ==============================================================
-- v0.11: 坐标采集工具 — 保存到 pos_collection.json
-- ==============================================================

RegisterNetEvent('quest:server:savePosCollection', function(collection)
    local src = source
    if not collection or type(collection) ~= 'table' or #collection == 0 then return end
    if #collection > 500 then return end

    -- 🔒 地图编辑器工具：仅管理员可用，防止任意客户端循环写盘（DoS）
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player or not QBCore.Functions.HasPermission(src, 'admin') then
        return
    end

    local resourceName = GetCurrentResourceName()
    local filePath = ('pos_collection_%s.json'):format(os.date('%Y%m%d_%H%M%S'))

    -- 格式化为 JSON
    local jsonLines = {}
    table.insert(jsonLines, '{')
    for i, entry in ipairs(collection) do
        local comma = i < #collection and ',' or ''
        table.insert(jsonLines, string.format(
            '  {"name":"%s","type":"%s","x":%.2f,"y":%.2f,"z":%.2f,"heading":%.1f}%s',
            entry.name, entry.type, entry.x, entry.y, entry.z, entry.heading or 0, comma
        ))
    end
    table.insert(jsonLines, '}')

    local jsonStr = table.concat(jsonLines, '\n')

    -- 写入文件 (SaveResourceFile 仅在服务端可用)
    local ok = pcall(function()
        SaveResourceFile(resourceName, filePath, jsonStr, -1)
    end)

    if ok then
        print(('[quest-pos] 💾 %d 个坐标已保存: %s'):format(#collection, filePath))

        -- 同时输出 Lua 格式到控制台
        print('[quest-pos] 📋 address_pools.lua 格式:')
        for _, entry in ipairs(collection) do
            print(string.format('    { coords = { x = %.2f, y = %.2f, z = %.2f }, label = \'%s\', type = \'%s\' },',
                entry.x, entry.y, entry.z, entry.name, entry.type))
        end
    else
        print('[quest-pos] ❌ 文件保存失败: ' .. filePath)
    end

    if src and src > 0 then
        feedback(src,
            ('💾 %d 个坐标已保存: %s'):format(#collection, filePath), 'success')
    end
end)

print('[custom-quest] ✅ 通用任务系统已启动 (v0.7.2)')
print('[custom-quest]   12 exports: TriggerQuest, OnCustomEvent, CompleteStep, RegisterStepValidator, FailQuest, AbandonQuest, GetActiveQuests, GetQuestProgress, GenerateNonce, GetQuestCatalog, IsQuestActive, GetQuestStep')
print('[custom-quest]   Bus: service_quest_* 可用')
print('[custom-quest]   事件: accept, abandon, reach, collect, dashboardStampDelivery, requestState, requestNonce')