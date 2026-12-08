-- quest_manager.lua — 任务核心状态机  v0.7.0
--
-- 7 状态流转:
--   Not Started → [TriggerQuest] → In Progress (Step 0)
--     → [AdvanceStep] → In Progress (Step 1..N)
--     → [CompleteQuest] → Completed
--     → [FailQuest] → Failed
--     → [AbandonQuest] → Abandoned
--
-- 状态机保证:
--   - 同一 quest_id 同一时间只能有一个 'in_progress' (DB UNIQUE 约束)
--   - 步骤严格顺序执行（可配置 EnforceStepOrder）
--   - 每步完成后自动推进到下一步
--   - 最后一步完成后自动触发 CompleteQuest
--

-- 🔒 Security: 调试日志开关 — 生产环境设为 false
local QUEST_DEBUG = GetConvar('quest_debug', 'false') == 'true'
local function QuestPrint(msg, ...)
    if QUEST_DEBUG then
        print(string.format('[quest-manager] %s', ... and string.format(msg, ...) or msg))
    end
end
-- v0.7.0 增强:
--   - 修复 TriggerQuest 冷却/活跃检查的异步竞态
--   - script_trigger 步骤类型执行路径
--   - 步骤完成后广播全局事件（供外部脚本监听）
--   - custom_event 步骤自动建立 eventName 反向索引

QuestManager = QuestManager or {}

-- v0.8b: 地址池解析后模板缓存 — citizenid_questId → resolved_template
QuestManager._resolvedTemplates = {}

-- v1.1: 内存当前步骤 — citizenid_questId → stepId（缓存空窗期步骤顺序校验的同步兜底）
QuestManager._currentSteps = {}

-- v1.1: 完成去重锁 — citizenid_questId → true（DB 完成回调返回前有效，防止重复发奖）
QuestManager._completing = {}

-- 单趟计时：TriggerQuest 时记开始时间。
--   QuestRunStarted — 当前这趟，takeRunElapsed 取走即清（耗时日志用）；
--   QuestRunLatest  — 最近一趟的起点，**不随 take 清掉**，结算幂等键用它区分
--                     「同一班的重复结算」与「下一班的新账」。
-- 必须声明在文件顶部：issueSettleReceipt 在 ≈100 行就要用 QuestRunLatest，
-- 而 Lua 的 local 只在声明之后可见（声明在 400 行 = 那里读到的是全局 nil）。
local QuestRunStarted = {}
local QuestRunLatest = {}

-- ══════════════════════════════════════════════════════════════
-- 任务终结时的清理助手
--
-- 必须定义在**文件顶部**：Lua 的 local 只在词法作用域内可见，这两段原本写在
-- FailQuest 之前（≈1160 行），而完成路径在 911 行就调用了 closeRentalFor ——
-- 于是完成时找不到它，直接 SCRIPT ERROR（真机会看到任务结算到一半崩掉）。
-- ══════════════════════════════════════════════════════════════
-- 任务终结时把租借会话关掉（押金按已用时长结算后退回）。
-- 与 clearLogisticsFor 分开：那个清的是「载具绑定」，这个清的是「押金会话」。
local function closeRentalFor(source, reason, questId)
    if type(QuestRental) ~= 'table' or type(QuestRental.Close) ~= 'function' then return end
    -- ⚠️ 这里**不能**用文件局部的 QBCore：它在本文件第 244 行才声明，
    -- 而本函数在第 50 行 —— 同一条街上的坑已经踩过两次（rental helper 一次、这里一次）。
    -- 走 export 是与加载顺序无关的取法。
    local okPlayer, Player = pcall(function() return exports['qb-core']:GetPlayer(source) end)
    if not okPlayer or not Player then
        print(('[quest-manager] ⚠️ closeRentalFor: 取不到玩家 (source=%s)'):format(tostring(source)))
        return
    end
    -- QuestRental.Close 是两返回值 (ok, receipt)；pcall 会多返回一个 ok，
    -- 只接两个变量会把 success 当 receipt → `attempt to index a boolean value`，
    -- 完成路径的押金结算从这里中断（真机 #495：日志里没有一行 rental closed）。
    local ok, success, receipt = pcall(QuestRental.Close, Player, reason, os.time(), questId)
    if not ok then
        -- pcall 本身失败：success 是错误串，receipt 为 nil
        print(('[quest-manager] ❌ rental close error (%s): %s'):format(
            tostring(reason), tostring(success)))
        return nil
    end
    if not success then
        -- 业务失败：QuestRental.Close 返回 (false, { reason = ... })
        local why = type(receipt) == 'table' and receipt.reason or receipt
        print(('[quest-manager] ⚠️ rental close failed (%s): %s'):format(
            tostring(reason), tostring(why)))
        return nil
    end
    if type(receipt) ~= 'table' or receipt.idempotent then
        -- 幂等（会话已关 / 任务不符）：不重复退钱，也不打 warn
        return nil
    end
    print(('[quest-manager] 🏁 rental closed (%s): refund=$%s rent=$%s %smin'):format(
        tostring(reason), tostring(receipt.refund), tostring(receipt.rent), tostring(receipt.minutes)))
    return receipt
end
local function clearLogisticsFor(citizenid, questId)
    if type(ClearLogisticsBinding) ~= 'function' then return end
    local ok, err = pcall(ClearLogisticsBinding, citizenid, questId)
    if not ok then
        QuestPrint('⚠️ ClearLogisticsBinding failed: %s → %s (%s)', citizenid, questId, tostring(err))
    end
end

-- S6a：物流押金在 bind 步扣，完成/失败/放弃都要退（幂等由 validators 的账本保证）。
-- 与 clearLogisticsFor 分开：那个清的是载具绑定，这个动的是钱。
local function settleLogisticsFor(citizenid, questId, reason)
    if type(SettleLogisticsDeposit) ~= 'function' then return end
    local ok, err = pcall(SettleLogisticsDeposit, citizenid, questId, reason or 'terminal')
    if not ok then
        QuestPrint('⚠️ SettleLogisticsDeposit failed: %s → %s (%s)',
            citizenid, questId, tostring(err))
    end
end

local function clearLogisticsManifestFor(citizenid, questId)
    if type(ClearLogisticsManifest) ~= 'function' then return end
    local ok, err = pcall(ClearLogisticsManifest, citizenid, questId)
    if not ok then
        QuestPrint('⚠️ ClearLogisticsManifest failed: %s → %s (%s)',
            citizenid, questId, tostring(err))
    end
end
-- 摊位实体回收：登记在 QuestEntityRegistry 里的 netId 必须在这里一起清，
-- 否则玩家下线后那条记录还在，下一位用同一 citizenid 的会话会拿到一个死句柄。
-- 客户端也会自己删实体（它知道句柄），两边都删是幂等的 —— 服务端这一侧负责**记录**。
-- 顾客会话也必须随任务结束关掉：会话留着 → Tick 还在跑 → 定期给一个
-- 已经不在摊位上的玩家推报价（玩家看到「顾客来了」但摊位已经没了）。
--- 从模板里找价格表（摊位那一步的 vendor.prices）
local function vendorPricesOf(questId)
    if type(QuestRegistry) ~= 'table' or type(QuestRegistry.GetTemplate) ~= 'function' then return nil end
    local template = QuestRegistry.GetTemplate(questId)
    for _, step in ipairs(template and template.steps or {}) do
        local vendor = step.data and step.data.vendor
        if type(vendor) == 'table' and type(vendor.prices) == 'table' then
            return vendor.prices
        end
    end
    return nil
end

--- 本班结算 token：同一班内稳定、跨班必须不同。
--- 优先用租赁会话的 startedAt（QuestRental.Close 的返回值）；同一流程被重复调用时
--- 会话已关、拿不到 startedAt，回落到接取时记下的最近一趟起点。
--- **绝不能用 os.time()**：同一次完成被调用两次会算出两个 token → 两张账。
---@param citizenid string
---@param questId string
---@param rentalResult table|nil
---@return string|nil
local function settleRunToken(citizenid, questId, rentalResult)
    local key = tostring(citizenid) .. ':' .. tostring(questId)
    local startedAt = type(rentalResult) == 'table' and tonumber(rentalResult.startedAt) or nil
    if startedAt then
        -- 固定本班身份：同一流程的第二次调用（rentalResult 为 nil）也必须命中同一个 key。
        QuestRunLatest[key] = startedAt
        return tostring(startedAt)
    end
    local latest = QuestRunLatest[key]
    if latest then return tostring(latest) end
    return nil
end

local ROUTE_ITEM_LABELS = {
    metalscrap = '废金属',
    glass = '废玻璃',
}

local function marketSellPriceOf(itemName)
    if not exports or not exports['custom-market'] then return 0 end
    local ok, price = pcall(function()
        return exports['custom-market']:service_market_GetPrice(itemName)
    end)
    local num = ok and tonumber(price) or nil
    if not num or num <= 0 then return 0 end
    return math.floor(num * 0.95 * 100 + 0.5) / 100
end

--- 结算回执：六行明细（或路线按件明细）推到玩家聊天框。
-- 为什么用 chat 而不是新开一条 net event：S5 只负责「算对 + 只发一次」，
-- 账单 UI（手机里的卡片）属于 S6 的 UX 收口；先让数据能到玩家眼前，
-- 而且 chat:addMessage 是全仓既有的通道，不增加事件面。
local function issueSettleReceipt(src, citizenid, questId, rentalResult, vendorSummary)
    if type(QuestSettle) ~= 'table' or type(QuestSettle.Compute) ~= 'function' then return end

    local template = nil
    if type(QuestRegistry) == 'table' and type(QuestRegistry.GetTemplate) == 'function' then
        local ok, resolved = pcall(QuestRegistry.GetTemplate, questId)
        if ok then template = resolved end
    end

    -- S5b：dynamic 模板由班次模块自己出账单（bus 的 6 行由 server/bus_shift.lua 发）。
    -- 这里再发一张 0 元回执会让玩家看到两张互相矛盾的「本班账单」。
    if type(template) == 'table' and type(template.rewards) == 'table'
        and template.rewards.dynamic == true then
        return
    end

    local routeSummary = (QuestRouteValidators and type(QuestRouteValidators.GetSessionSummary) == 'function')
        and QuestRouteValidators.GetSessionSummary(citizenid, questId) or nil
    local hasRouteItems = type(routeSummary) == 'table'
        and type(routeSummary.loadedItems) == 'table'
        and next(routeSummary.loadedItems) ~= nil

    -- S6a：物流运费单。GrantRewards 先把真实随机运费和三层验收扣减算好写进 settlement，
    -- 这里只取同一份数字出行，绝不在账单里重算（否则账单与实发会各算一套）。
    local logisticsSettlement = nil
    if type(GetLogisticsSettlement) == 'function' then
        local ok, value = pcall(GetLogisticsSettlement, citizenid, questId)
        if ok then logisticsSettlement = value end
    end

    local receipt
    if type(logisticsSettlement) == 'table'
        and type(QuestSettle.ComputeFreight) == 'function' then
        receipt = QuestSettle.ComputeFreight(logisticsSettlement)
    elseif hasRouteItems and type(QuestSettle.ComputeRoute) == 'function' and not vendorSummary and not rentalResult then
        local itemPrices = {}
        for itemName in pairs(routeSummary.loadedItems) do
            itemPrices[itemName] = marketSellPriceOf(itemName)
        end
        local moneyCfg = type(template) == 'table' and type(template.rewards) == 'table' and template.rewards.money
        local cashBase = type(moneyCfg) == 'table' and tonumber(moneyCfg.min) or 0
        receipt = QuestSettle.ComputeRoute({
            cashBase = cashBase,
            items = routeSummary.loadedItems,
            itemPrices = itemPrices,
            itemLabels = ROUTE_ITEM_LABELS,
            taxRate = 0,
        })
    else
        receipt = QuestSettle.Compute({
            depositRefund = rentalResult and rentalResult.refund or 0,
            rent = rentalResult and rentalResult.rent or 0,
            soldTotal = vendorSummary and vendorSummary.revenue or 0,
            leftover = vendorSummary and vendorSummary.stock or nil,
            prices = vendorPricesOf(questId),
            raw = vendorSummary and vendorSummary.raw or 0,
            taxRate = 0,   -- 还没有税率来源；有税率时这里换成配置
        })
    end

    -- 账单上下文：手机端只渲染这些字段，不自己算钱、也不自己格式化金额。
    -- Compute 保持纯钱计算；展示所需的事实由调用方组装（A19 的净额口径不受影响）。
    local logisticsAcceptance = type(logisticsSettlement) == 'table'
        and logisticsSettlement.acceptance or nil
    receipt.context = {
        quest_title = (type(template) == 'table' and template.title) or questId,
        minutes = logisticsAcceptance and tonumber(logisticsAcceptance.elapsedMin)
            or (rentalResult and tonumber(rentalResult.minutes)) or 0,
        sold_count = vendorSummary and tonumber(vendorSummary.sold) or 0,
        leftover = vendorSummary and vendorSummary.stock or nil,
        raw_count = vendorSummary and tonumber(vendorSummary.raw) or 0,
        -- 只有真的开了摊 / 真的结算了租借 / 按站产出了废料 / 真的交付了货单，
        -- 才算一张「已结算」历史账单；纯剧情任务的 0 元回执仍进聊天框，但不进 Recent 列表。
        billable = (vendorSummary ~= nil)
            or (type(rentalResult) == 'table' and rentalResult.idempotent == false)
            or hasRouteItems
            or (type(logisticsSettlement) == 'table'),
        -- 手机端只读渲染这些事实，不参与件数/品质/时限判定。
        manifest = type(logisticsSettlement) == 'table' and logisticsSettlement.manifest or nil,
        quality = logisticsAcceptance and tonumber(logisticsAcceptance.quality) or nil,
        delivered_units = logisticsAcceptance and tonumber(logisticsAcceptance.deliveredUnits) or nil,
    }

    local runToken = settleRunToken(citizenid, questId, rentalResult)
    local settleKey = questId .. ':complete:' .. (runToken or 'unknown')
    local issued = QuestSettle.Issue(citizenid, questId, settleKey, receipt)
    if not issued then return end

    local lines = { '**本班账单**' }
    for _, row in ipairs(issued.rows) do
        local sign = row.amount < 0 and '-' or '+'
        local label = row.label
        if row.detail then label = ('%s（%s）'):format(label, row.detail) end
        local text = ('%s  %s$%s'):format(label, sign,
            type(QuestMoney) == 'function' and QuestMoney(math.abs(row.amount)) or tostring(math.abs(row.amount)))
        if row.counted == false then
            text = text .. '   （已付现，不计入净额）'
        elseif row.muted then
            text = text .. (row.id == 'tax' and '   （未启用）' or '   （未触发）')
        end
        lines[#lines + 1] = text
    end
    lines[#lines + 1] = ('**净额 %s$%s**'):format(
        issued.net < 0 and '-' or '+',
        type(QuestMoney) == 'function' and QuestMoney(math.abs(issued.net)) or tostring(math.abs(issued.net)))
    if issued.replayed then lines[#lines + 1] = '（这张回执之前已经开过，金额不会重复计入）' end

    pcall(function()
        TriggerClientEvent('chat:addMessage', src, {
            color = { 120, 220, 150 },
            multiline = true,
            args = { '[任务结算]', table.concat(lines, '\n') },
        })
    end)

    QuestPrint('🧾 settle issued: %s | %s | net=$%s | sold=$%s',
        tostring(citizenid), tostring(questId), tostring(issued.net), tostring(issued.soldTotal))
end

--- 租赁超时账单（#509）：任务已失败，但玩家仍应看到与正常完成同一张 6 行回执
--- （押金退回 0、租金 = 全额押金）。收摊汇总由 quest_rental.HandleTimeout 先取好传进来，
--- 避免 FailQuest 内部的第二次 CloseFor 把桥的一次性缓存消费掉。
function QuestManager.IssueRentalTimeoutReceipt(source, citizenid, questId, rentalResult, vendorSummary)
    issueSettleReceipt(source, citizenid, questId, rentalResult, vendorSummary)
end
local function closeVendorFor(citizenid, questId, reason)
    if type(QuestVendorBridge) ~= 'table' or type(QuestVendorBridge.CloseFor) ~= 'function' then return nil end
    local ok, summary = pcall(QuestVendorBridge.CloseFor, citizenid, questId, reason)
    if not ok then
        QuestPrint('⚠️ CloseVendor failed: %s → %s (%s)', tostring(citizenid), tostring(questId), tostring(summary))
        return nil
    end
    -- 摊主先按 E 收摊时，CloseFor 已经销毁会话并返回过 summary（桥里留了一份一次性缓存）。
    -- 完成路径再调 CloseFor 只会拿到 nil；不从缓存补这一手，账单的售出 / 成品回收 /
    -- 原料回收行就全是 0。取走即删，同一份收摊数据不会开出第二张账单。
    if not summary and type(QuestVendorBridge.TakeLastSummary) == 'function' then
        local okCached, cached = pcall(QuestVendorBridge.TakeLastSummary, citizenid, questId)
        if okCached then summary = cached end
    end
    return summary
end
local function closeBoothFor(citizenid, questId, reason)
    if type(QuestBooth) ~= 'table' or type(QuestBooth.RemoveBooth) ~= 'function' then return end
    local ok, removed = pcall(QuestBooth.RemoveBooth, citizenid, questId, reason)
    if not ok then
        QuestPrint('⚠️ RemoveBooth failed: %s → %s (%s)', tostring(citizenid), tostring(questId), tostring(removed))
    end
end

-- ══════════════════════════════════════════════════════════════
-- v0.8a: QuestNodes 兼容层 — 原 quest_nodes.lua 已移除，
-- atom_nodes 使用不同事件名。此 shim 将旧 API 桥接到客户端现有事件。
-- ══════════════════════════════════════════════════════════════
QuestNodes = {
    --- 节点类型 → 客户端事件名映射
    _eventMap = {
        GOTO      = 'quest:client:nodeGoto',
        -- 模板里的 reach 步骤（序章「前往 Davis 警署」等）必须走同一条下发路径，
        -- 否则 _eventMap 查不到 → 客户端拿不到 blip/触发区 → 玩家永远卡在第一步。
        REACH     = 'quest:client:nodeGoto',
        INTERACT  = 'quest:client:nodeInteract',
        VALIDATOR = 'quest:client:nodeValidator',
        -- rental 复用 interact 的客户端表现（提示 + 进度条 + nodeComplete）：
        -- 押金在服务端校验器里扣，客户端这一步只负责「站到点上按 E」。
        RENTAL    = 'quest:client:nodeInteract',
        BOOTH     = 'quest:client:nodeInteract',   -- 摆摊：客户端画交互点，放下即上报
        -- VENDOR 的推进只走服务端收摊分支（quest_vendor_bridge.lua 的 close）。
        -- 模板里**不要**再给 vendor 步骤 coords/radius/duration：通用 interact
        -- 会画点并报 nodeComplete，与收摊各推进一次（真机 Step order violation）。
        -- 保留这条映射只是为了不让 ExecuteNode 打 "Unknown node type"；正常无 payload。
        VENDOR    = 'quest:client:nodeInteract',
        DELIVER   = 'quest:client:nodeDeliver',
        COMBAT    = 'quest:client:nodeCombat',
        WAIT      = 'quest:client:nodeWait',
        PLACEMENT = 'quest:client:nodePlacement',   -- v0.10: 实体放置回收节点
        DECISION  = 'story:client:offerDecision', -- v0.7 story-engine: 决策弹窗
    },

    --- 服务端自洽、不需要客户端节点的步骤类型。
    --- collect 由 quest:server:collect 驱动（玩家交物品），custom_event 由外部事件驱动，
    --- 两者都没有客户端指引可下发 —— 这里显式登记，避免日志里出现吓人的 "Unknown node type"。
    _serverOnly = {
        COLLECT      = true,
        CUSTOM_EVENT = true,
    },

    --- 向客户端下发原子节点
    ExecuteNode = function(source, questId, stepId, nodeType, payload)
        -- 规范化: 模板中使用小写 (validator/interact)，映射表使用大写
        local normalizedType = nodeType and string.upper(tostring(nodeType))
        local eventName = QuestNodes._eventMap[normalizedType]
        if not eventName and QuestNodes._serverOnly[normalizedType] then
            -- 这类步骤没有客户端表现，静默跳过（别当成错误）
            return
        end
        if not eventName then
            print(('[quest-nodes] ⚠️ Unknown node type: %s → %s (quest=%s, step=%s)'):format(
                tostring(nodeType), normalizedType, questId, stepId))
            return
        end
        -- 将 questId/stepId 注入 payload，客户端事件处理器自行解构
        local data = { questId = questId, stepId = stepId }
        if payload then
            for k, v in pairs(payload) do data[k] = v end
        end

        -- 决策弹窗的重试封装：story-engine 不在（资源被 restart 连坐停掉）时不要静默软锁
        local function offerWithRetry(src, qid, sid, decisionId, timeout, attempt)
            if attempt > 6 then
                TriggerClientEvent('QBCore:Notify', src,
                    '剧情服务暂不可用，任务已暂停；请重新连接后继续', 'error', 8000)
                print(('[quest-nodes] ❌ OfferDecision 彻底失败（已重试 6 次）quest=%s step=%s')
                    :format(tostring(qid), tostring(sid)))
                return
            end
            SetTimeout(5000, function()
                local ok2, res2 = pcall(function()
                    return exports['story-engine']:OfferDecision(src, qid, sid, decisionId, timeout)
                end)
                if ok2 and res2 ~= false then
                    TriggerClientEvent('story:client:offerDecision', src, {
                        questId = qid, stepId = sid, decision_id = decisionId,
                        prompt = res2 and res2.prompt, options = res2 and res2.options,
                        timeout = (res2 and res2.timeout) or timeout or 120,
                    })
                    print(('[quest-nodes] ✅ 决策弹窗已补发 quest=%s step=%s (第 %d 次重试)')
                        :format(tostring(qid), tostring(sid), attempt))
                    return
                end
                offerWithRetry(src, qid, sid, decisionId, timeout, attempt + 1)
            end)
        end

        -- v0.7 story-engine: 决策步骤由服务端先登记 pending，再让客户端弹窗，
        -- 防止客户端伪造 questId/stepId 推进任意任务，也为超时提供兜底。
        if normalizedType == 'DECISION' and data.decision_id then
            local ok, result = pcall(function()
                return exports['story-engine']:OfferDecision(
                    source, questId, stepId, data.decision_id, data.timeout)
            end)
            -- 决策定义里的 prompt/options/timeout 必须并进 payload：
            -- 模板里只写了 decision_id，客户端拿不到 options 就只能走 skip 兜底
            -- （真机 telemetry: decision.offer 之后紧跟 decision.no_options）。
            -- OfferDecision 返回的是 (true, 'offered')，**不是**表；
            -- 定义要另外用 GetDecision 取（真机 telemetry: option_count=0 → no_options）。
            if ok and result ~= false then
                local ok2, def = pcall(function()
                    return exports['story-engine']:GetDecision(data.decision_id)
                end)
                if ok2 and type(def) == 'table' then
                    data.prompt = def.prompt or data.prompt
                    data.options = def.options or data.options
                    data.timeout = def.timeout or data.timeout
                else
                    print(('[quest-nodes] ⚠️ GetDecision 取不到定义: %s'):format(tostring(data.decision_id)))
                end
            end
            if not ok or result == false then
                -- 真机事故：restart custom-quest 会连带停掉 story-engine（依赖方向是
                -- story-engine -> custom-quest），restart 不会把它们拉回来，
                -- 于是决策步骤永远拿不到弹窗 → 任务软锁在 step_decision。
                -- 这里不再只打一行日志：重试 + 明确告知玩家，别静默卡死。
                local reason = tostring(ok and 'decision not registered' or result)
                print(('[quest-nodes] ⚠️ OfferDecision failed: quest=%s, step=%s (%s) — 5s 后重试')
                    :format(tostring(questId), tostring(stepId), reason))
                offerWithRetry(source, questId, stepId, data.decision_id, data.timeout, 1)
            end
            -- NODE_EVENTS[DECISION] 本身就是 'story:client:offerDecision'：
            -- 这里自己发一次并提前返回，避免走到底部通用派发时同一决策下发两遍
            -- （第二遍会收界面重开，第一块面板的看门狗照旧计时 → 面板在但点不动）。
            TriggerClientEvent(eventName, source, data)
            return
        end

        TriggerClientEvent(eventName, source, data)
    end,

    --- 清理客户端所有节点（客户端自行管理 activeNode 生命周期）
    CancelAllNodes = function(source, questId)
        -- 客户端通过 ClearZone / ClearBlip 自行清理
        -- 此处发送一个清理事件作为兜底
        TriggerClientEvent('quest:client:clearAllNodes', source, { questId = questId })
        pcall(function() exports['story-engine']:ClearDecision(source) end)
    end,

    --- 服务端节点验证：类型必须与模板步骤一致；带坐标的步骤由服务端复核距离
    ValidateNode = function(source, questId, stepId, clientData)
        local template = QuestRegistry.GetTemplate(questId)
        if not template then
            return false, 'Quest not found'
        end

        local step = nil
        for _, s in ipairs(template.steps or {}) do
            if s.id == stepId then step = s; break end
        end
        if not step then
            return false, 'Step not found'
        end

        local claimed = clientData and string.upper(tostring(clientData.nodeType or '')) or ''
        local expected = string.upper(tostring(step.type or ''))
        if claimed ~= '' and expected ~= '' then
            -- RENTAL 借用 INTERACT 的节点事件，所以客户端上报的 nodeType 是 INTERACT；
            -- 不登记这条别名，服务端会判 'Node type mismatch: expected RENTAL, got INTERACT'。
            local alias = { REACH = 'GOTO', RENTAL = 'INTERACT', BOOTH = 'INTERACT', VENDOR = 'INTERACT' }
            if claimed ~= expected and alias[expected] ~= claimed then
                return false, ('Node type mismatch: expected %s, got %s'):format(expected, claimed)
            end
        end

        -- 不信任客户端坐标：模板带坐标时，以服务端 PlayerPed 位置复核
        local coords = step.data and step.data.coords
        if coords and coords.x and source and source > 0 then
            local ped = GetPlayerPed(source)
            if ped and ped ~= 0 then
                local pc = GetEntityCoords(ped)
                local dist = #(pc - vector3(coords.x, coords.y, coords.z))
                local radius = (step.data.radius or 10.0) + 5.0
                if dist > radius then
                    return false, ('Too far from step target (%.1fm, max %.1fm)'):format(dist, radius)
                end
            end
        end

        return true, 'ok'
    end,
}

local QBCore = exports['qb-core']:GetCoreObject()

--- 失败原因中文（J-3）：玩家看不懂 player_death / validation_exhausted 这种内部词
local REASON_ZH = {
    player_death = '你死亡了',
    entity_timeout = '运输超时',
    entity_tracking_violation = '运输违规（载具被毁或远离路线）',
    validation_exhausted = '校验多次失败',
    vehicle_destroyed = '载具被毁',
    rental_timeout = '租借超时，押金已没收',
    shift_timeout = '班次超时未收班，押金已没收',
    deposit_missing = '押金不足，班次未发车',
    bus_spawn_failed = '班次车辆没准备好',
    cargo_rejected = '货物品质不达标，收货方拒收（押金已退）',
    delivery_overdue = '超过硬性时限，收货方拒收（押金已退）',
    cargo_hijacked = '货物被劫，货单作废（押金不退）',
    unknown = '未知原因',
}
local function reasonZh(reason)
    return REASON_ZH[reason] or ('任务失败（%s）'):format(tostring(reason))
end


-- ==============================================================
-- 内部辅助
-- ==============================================================

--- 通过 source 获取 citizenid
local function getCidFromSource(source)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player or not Player.PlayerData then return nil end
    return Player.PlayerData.citizenid
end

--- 通过 citizenid 获取 source
local function getSourceFromCid(citizenid)
    local Player = QBCore.Functions.GetPlayerByCitizenId(citizenid)
    if not Player then return nil end
    return Player.PlayerData.source
end

-- ==============================================================
-- 任务生命周期 API
-- ==============================================================

--- 接取任务（v0.7.0: 修复异步竞态）
---@param source number
---@param questId string
---@return boolean success
---@return string message
-- ── 单趟耗时（数值卡的真实数据源）──────────────────────────────────────────
-- 04-numbers.md 的时薪是「站数 × 单站耗时 × 收益」三条假设叠出来的，任何一条错，定价整体偏。
-- 这里只记内存 + 一行日志（0 新表 / 0 新事件），键与其它内存态一致：citizenid:questId。
-- QuestRunStarted / QuestRunLatest 的声明在文件顶部（issueSettleReceipt 要用）。

--- 记一趟的开始时间（TriggerQuest 成功时）
local function markRunStart(citizenid, questId)
    local key = tostring(citizenid) .. ':' .. tostring(questId)
    local startedAt = os.time()
    QuestRunStarted[key] = startedAt
    QuestRunLatest[key] = startedAt
end

--- 取走这趟的耗时（分钟，保留一位小数）；没有记录时返回 nil
local function takeRunElapsed(citizenid, questId)
    local key = tostring(citizenid) .. ':' .. tostring(questId)
    local startedAt = QuestRunStarted[key]
    QuestRunStarted[key] = nil
    if not startedAt then return nil end
    return (os.time() - startedAt) / 60
end

---@param options table|nil 手机任务卡附加选项（S6c: { insured = boolean }）
function QuestManager.TriggerQuest(source, questId, options)
    local citizenid = getCidFromSource(source)
    if not citizenid then
        return false, 'Player not found'
    end

    -- 1. 系统开关
    if not Config.Quest.Enabled then
        return false, 'Quest system is disabled'
    end

    -- 2. 模板存在性
    local template = QuestRegistry.GetTemplate(questId)
    if not template then
        return false, ('Quest not found: %s'):format(questId)
    end

    -- R1（2026-11-13）：接单时校验「必须持有某个职业」。
    -- 起因（CC 在 R1 复核里指出）：garbage/bus 的 required_tags 只写了 role=civilian，
    -- 而服务端校验器要求 job=garbage/bus —— 平民能接、走第 1 站必被判 wrong_job 卡死。
    -- 这里只认**显式声明**的 conditions.require_job：不动既有模板的语义
    -- （对它们一律放宽，避免把帮派成员做矿工任务这类正常路径一并关掉）。
    local requireJob = type(template.conditions) == 'table' and template.conditions.require_job or nil
    if type(requireJob) == 'string' and requireJob ~= '' then
        local Player = QBCore.Functions.GetPlayer(source)
        local job = Player and Player.PlayerData and Player.PlayerData.job
        if type(job) ~= 'table' or job.name ~= requireJob then
            return false, ('需要职业：%s'):format(requireJob)
        end
    end
    -- v0.8b: 地址池解析 — 如果模板有 address_pool 引用，深克隆并替换为真实坐标
    local hasAddressPools = false
    for _, step in ipairs(template.steps) do
        if step.data and step.data.address_pool then
            hasAddressPools = true
            break
        end
    end
    if hasAddressPools then
        -- 深克隆模板（避免污染原始注册模板）
        local cloned = {}
        for k, v in pairs(template) do
            if k == 'steps' then
                cloned.steps = {}
                for i, step in ipairs(v) do
                    cloned.steps[i] = {}
                    for sk, sv in pairs(step) do
                        if sk == 'data' and type(sv) == 'table' then
                            cloned.steps[i].data = {}
                            for dk, dv in pairs(sv) do cloned.steps[i].data[dk] = dv end
                        else
                            cloned.steps[i][sk] = sv
                        end
                    end
                end
            elseif k == 'rewards' and type(v) == 'table' then
                cloned.rewards = {}
                for rk, rv in pairs(v) do cloned.rewards[rk] = rv end
            elseif k == 'conditions' and type(v) == 'table' then
                cloned.conditions = {}
                for ck, cv in pairs(v) do cloned.conditions[ck] = cv end
            elseif k == 'logistics_ext' and type(v) == 'table' then
                cloned.logistics_ext = {}
                for lk, lv in pairs(v) do cloned.logistics_ext[lk] = lv end
            else
                cloned[k] = v
            end
        end

        -- 使用第一个 validator 步骤的坐标作为取货点
        local pickupCoords = { x = 0, y = 0, z = 0 }
        for _, step in ipairs(cloned.steps) do
            if step.data and step.data.coords then
                pickupCoords = step.data.coords
                break
            end
        end
        QuestAddressResolver.ResolveQuestAddresses(cloned, pickupCoords)
        template = cloned
        QuestManager._resolvedTemplates[citizenid .. '_' .. questId] = cloned
        print(('[quest-manager] 📍 Address pools resolved for quest: %s'):format(questId))
    end

    -- 2b. v0.11: Mixed 航空路线 — 根据玩家载具 class 选择 airport/helipad 路线
    if template.aviation_routes then
        local selectedRoute = nil

        -- 服务端获取载具 class（GetVehicleClass 可能不可用，用 model hash 推断）
        local ped = GetPlayerPed(source)
        local veh = ped ~= 0 and IsPedInAnyVehicle(ped, false) and GetVehiclePedIsIn(ped, false) or 0
        local vehClass = nil
        if veh and veh ~= 0 then
            -- 尝试 GetVehicleClass (服务端可用则直接取)
            local ok, cls = pcall(GetVehicleClass, veh)
            if ok and type(cls) == 'number' and cls > 0 then
                vehClass = cls
            else
                -- fallback: 用 model hash 推断
                -- 注: 部分服务端 GetVehicleClass 不可用，用 hash 表兜底
                -- airplane hash → 15 或 16 (匹配 vehicle_classes {15,16})
                -- helicopter hash → 17, 18, 19 (匹配 vehicle_classes {17,18,19})
                local model = GetEntityModel(veh)
                local airplanes = {
                    [GetHashKey('duster')] = 16,     [GetHashKey('stunt')] = 16,
                    [GetHashKey('mammatus')] = 15,   [GetHashKey('velum')] = 15,
                    [GetHashKey('velum2')] = 15,     [GetHashKey('nimbus')] = 16,
                    [GetHashKey('shamal')] = 16,     [GetHashKey('luxor')] = 16,
                    [GetHashKey('luxor2')] = 16,     [GetHashKey('miljet')] = 16,
                    [GetHashKey('titan')] = 16,      [GetHashKey('cuban800')] = 15,
                    [GetHashKey('jet')] = 15,        [GetHashKey('besra')] = 16,
                    [GetHashKey('cargoplane')] = 16, [GetHashKey('howard')] = 15,
                    [GetHashKey('alphaz1')] = 15,    [GetHashKey('mogul')] = 15,
                    [GetHashKey('rogue')] = 15,      [GetHashKey('seabreeze')] = 15,
                    [GetHashKey('microlight')] = 15, [GetHashKey('nokota')] = 15,
                    [GetHashKey('pyro')] = 16,       [GetHashKey('starling')] = 15,
                    [GetHashKey('bombushka')] = 16,  [GetHashKey('volatol')] = 16,
                    [GetHashKey('tula')] = 15,       [GetHashKey('avenger')] = 16,
                    -- 新增: 之前缺失的固定翼
                    [GetHashKey('dodo')] = 16,       [GetHashKey('lazer')] = 16,
                    [GetHashKey('hydra')] = 16,      [GetHashKey('molotok')] = 16,
                    [GetHashKey('vestra')] = 16,     [GetHashKey('blimp')] = 16,
                    [GetHashKey('blimp2')] = 16,     [GetHashKey('blimp3')] = 16,
                }
                local helicopters = {
                    [GetHashKey('maverick')] = 17,   [GetHashKey('frogger')] = 17,
                    [GetHashKey('frogger2')] = 17,   [GetHashKey('buzzard')] = 17,
                    [GetHashKey('buzzard2')] = 17,   [GetHashKey('annihilator')] = 18,
                    [GetHashKey('cargobob')] = 19,   [GetHashKey('cargobob2')] = 19,
                    [GetHashKey('cargobob3')] = 19,  [GetHashKey('cargobob4')] = 19,
                    [GetHashKey('supervolito')] = 17,[GetHashKey('supervolito2')] = 17,
                    [GetHashKey('swift')] = 17,      [GetHashKey('swift2')] = 17,
                    [GetHashKey('volatus')] = 17,    [GetHashKey('seasparrow')] = 17,
                    [GetHashKey('valkyrie')] = 18,   [GetHashKey('valkyrie2')] = 18,
                    [GetHashKey('skylift')] = 19,    [GetHashKey('havok')] = 17,
                    [GetHashKey('hunter')] = 18,     [GetHashKey('akula')] = 18,
                    [GetHashKey('savage')] = 18,     [GetHashKey('seasparrow2')] = 17,
                    [GetHashKey('seasparrow3')] = 17,[GetHashKey('annihilator2')] = 18,
                }
                vehClass = airplanes[model] or helicopters[model]
            end
        end

        if vehClass then
            QuestPrint('🔍 Vehicle detected: class=%d, model=%s', vehClass, veh and GetEntityModel(veh) or 0)
            for routeName, route in pairs(template.aviation_routes) do
                if route.vehicle_classes then
                    for _, cls in ipairs(route.vehicle_classes) do
                        if cls == vehClass then
                            selectedRoute = route
                            template._selectedAviationRoute = routeName
                            break
                        end
                    end
                end
                if selectedRoute then break end
            end
        end

        if not selectedRoute then
            -- 玩家不在载具中或载具类型不匹配 → 尝试 fallback
            -- 如果只有一个 route，默认选中
            local routeNames = {}
            for k, _ in pairs(template.aviation_routes) do table.insert(routeNames, k) end
            if #routeNames == 1 then
                selectedRoute = template.aviation_routes[routeNames[1]]
                template._selectedAviationRoute = routeNames[1]
            else
                return false, 'You must be in a valid aircraft (airplane or helicopter) to start this quest'
            end
        end

        if selectedRoute then
            -- 解析 departure + arrival (一次性，供航路点动态计算)
            local depCoords = selectedRoute.departure
                and QuestAddressResolver.ResolveSingleAddress(selectedRoute.departure) or nil
            local arrCoords = selectedRoute.arrival
                and QuestAddressResolver.ResolveSingleAddress(selectedRoute.arrival) or nil

            -- v0.11: 防止同机场内互飞 (LSIA→LSIA无意义)
            -- same_airport_allowed=false 时 arrival 池排除 departure 所在机场
            if selectedRoute.same_airport_allowed == false and depCoords then
                local depPrefix = depCoords.label and depCoords.label:match('^(%S+)')
                if depPrefix then
                    arrCoords = QuestAddressResolver.ResolveSingleAddress(
                        selectedRoute.arrival, depPrefix)
                    QuestPrint('🛬 Arrival: %s (excluded prefix: %s)',
                        arrCoords and arrCoords.label or 'nil', depPrefix)
                end
            end

            -- 注入 departure → 第一个 validator (绑定载具) + 紧随的 interact (装载)
            if depCoords then
                local foundValidator = false
                for _, step in ipairs(template.steps) do
                    if step.type == 'validator' and step.data and step.data.validator_id == 'validate_logistics_vehicle' then
                        step.data.coords = { x = depCoords.x, y = depCoords.y, z = depCoords.z }
                        step.data.validator_data = step.data.validator_data or {}
                        if selectedRoute.vehicle_classes then
                            step.data.validator_data.allowed_classes = selectedRoute.vehicle_classes
                        end
                        foundValidator = true
                    elseif foundValidator and step.type == 'interact' and step.data then
                        -- 紧随 validator 的 interact = 装载步骤，坐标跟随 departure
                        step.data.coords = { x = depCoords.x, y = depCoords.y, z = depCoords.z }
                        break
                    end
                end
            end

            -- 注入 arrival → validator (送达校验)
            if arrCoords then
                for _, step in ipairs(template.steps) do
                    if step.type == 'validator' and step.data and step.data.validator_id == 'validate_delivery_arrival' then
                        step.data.coords = { x = arrCoords.x, y = arrCoords.y, z = arrCoords.z }
                        step.data.validator_data = step.data.validator_data or {}
                        step.data.validator_data.destCoords = { x = arrCoords.x, y = arrCoords.y, z = arrCoords.z }
                        break
                    end
                end
            end

            -- v0.11: 动态航路点 — 根据 dep→arr 直线 + pct/alt 计算实际坐标
            if selectedRoute.waypoints and #selectedRoute.waypoints > 0 and depCoords and arrCoords then
                local wpIndex = 1
                for _, step in ipairs(template.steps) do
                    if step.type == 'reach' and wpIndex <= #selectedRoute.waypoints then
                        local wp = selectedRoute.waypoints[wpIndex]
                        local px = depCoords.x + (arrCoords.x - depCoords.x) * wp.pct
                        local py = depCoords.y + (arrCoords.y - depCoords.y) * wp.pct
                        local pz = wp.alt
                        if pz < 0 then
                            -- alt=-1 标记: 使用 arrival 高度 + 5m (着陆区上方)
                            pz = arrCoords.z + 5
                        end
                        step.data.coords = { x = px, y = py, z = pz }
                        if wp.checkpoint then
                            step.data.checkpoint = wp.checkpoint
                        end
                        QuestPrint('  📍 Waypoint %d: (%.0f, %.0f, %.0f) pct=%.2f alt=%.0f',
                            wpIndex, px, py, pz, wp.pct, wp.alt)
                        wpIndex = wpIndex + 1
                    end
                end
            end

            -- 注入归还步骤 (回到 departure)
            if depCoords then
                for _, step in ipairs(template.steps) do
                    if step.type == 'validator' and step.data and step.data.validator_id == 'validate_rental_cleanup' then
                        step.data.coords = { x = depCoords.x, y = depCoords.y, z = depCoords.z }
                        step.data.validator_data = step.data.validator_data or {}
                        step.data.validator_data.returnCoords = { x = depCoords.x, y = depCoords.y, z = depCoords.z }
                        break
                    end
                end
            end

            -- 注入卸载步骤坐标 (跟随 arrival)
            if arrCoords then
                local foundDelivery = false
                for _, step in ipairs(template.steps) do
                    if step.type == 'validator' and step.data and step.data.validator_id == 'validate_delivery_arrival' then
                        foundDelivery = true
                    elseif foundDelivery and step.type == 'interact' and step.data then
                        step.data.coords = { x = arrCoords.x, y = arrCoords.y, z = arrCoords.z }
                        break
                    end
                end
            end

            -- 奖励差异化
            if selectedRoute.rewards then
                template.rewards = selectedRoute.rewards
            end

            QuestPrint('🛩️ Aviation route selected: %s → %s',
                template._selectedAviationRoute, selectedRoute.departure and selectedRoute.departure.pool or '?')
            TriggerEvent('quest:server:onRouteSelected', citizenid, questId, template._selectedAviationRoute)
        end
    end

    -- 3. 职业/标签条件检查（同步，尽早失败）
    if template.required_tags then
        local Player = QBCore.Functions.GetPlayer(source)
        if Player and exports['custom-career'] then
            local ok, matchResult = pcall(function()
                return exports['custom-career']:PlayerMatchesTags(source, template.required_tags)
            end)
            if not ok or not matchResult then
                return false, 'You do not meet the requirements for this quest'
            end
        end
    end

    -- 3b. S6d 货运档位（trucker 四档）：未达 logistics_tier 的合同在接单时拒绝。
    -- 手机列表用同一套 QuestLogisticsTiers 描述差额，玩家不会点下去才知道接不了。
    if type(template.logistics_tier) == 'string'
        and type(QuestLogisticsTiers) == 'table'
        and type(QuestLogisticsTiers.CheckAccess) == 'function' then
        local Player = QBCore.Functions.GetPlayer(source)
        local allowed, tierMessage = QuestLogisticsTiers.CheckAccess(Player, template)
        if not allowed then
            return false, tierMessage
        end
    end

    -- 4. 警察数量条件（同步）
    if template.conditions and template.conditions.min_police then
        local policeCount = QBCore.Functions.GetDutyCount('police')
        if policeCount < template.conditions.min_police then
            return false, ('Requires at least %d police officers on duty'):format(template.conditions.min_police)
        end
    end

    -- 4b. 🔧 P0 修复: 执照准入守卫（对接 custom-certificates）
    if template.conditions and template.conditions.min_license then
        local licenseType = template.conditions.min_license
        local hasLicense = false
        if exports['custom-certificates'] then
            local ok, result = pcall(function()
                return exports['custom-certificates']:HasLicense(source, licenseType)
            end)
            if ok then hasLicense = result end
        end
        if not hasLicense then
            local licenseLabels = { heavy = '重型载具执照', pilot = '飞行执照', boat = '船舶执照', driver = '驾照' }
            local label = licenseLabels[licenseType] or licenseType
            return false, ('接单失败：你需要持有 %s 且处于激活状态！'):format(label)
        end
    end

    -- 4b2. S6c 危险品许可：manifest.hazard >= 2 的货单必须持 hazmat 许可。
    -- 在接单时拒绝（而不是装货点），玩家不会白跑一趟。
    -- 查询复用 custom-certificates:HasLicense；许可由 custom-career 的 certs 体系授予
    -- （hazmat_license ↔ licences.hazmat，迁移/回滚见
    -- docs/plan/jobs-content/20-euro-s6c-hazmat-migration.md）。
    local manifestCfg = type(template.logistics_manifest) == 'table'
        and template.logistics_manifest or nil
    local hazardLevel = manifestCfg and (tonumber(manifestCfg.hazard) or 0) or 0
    if hazardLevel >= 2 then
        local hasHazmat = false
        if exports['custom-certificates'] then
            local ok, result = pcall(function()
                return exports['custom-certificates']:HasLicense(source, 'hazmat')
            end)
            if ok then hasHazmat = result == true end
        end
        if not hasHazmat then
            return false, '需要危险品运输许可（hazmat）'
        end
    end

    -- 4c. v0.7 story-engine: 一次性门控 — 已完成剧情线禁止重玩
    if template.conditions and template.conditions.story_arc then
        local arcId = template.conditions.story_arc
        if exports['story-engine'] then
            local ok, completed = pcall(function()
                return exports['story-engine']:IsArcCompleted(source, arcId)
            end)
            if ok and completed then
                local arcNames = { cartel = '洛圣都地下帝国', police = '蓝墙内外', civilian = '洛圣都浮世绘' }
                local name = arcNames[arcId] or arcId
                return false, ('你已完成剧情线「%s」。创建新角色可重新体验。'):format(name)
            end
        end
    end

    -- 4c2. v0.7 DLC 框架: Arc 总开关检查
    if template.conditions and template.conditions.story_arc then
        local arcId = template.conditions.story_arc
        if exports['story-engine'] then
            local ok, enabled = pcall(function()
                return exports['story-engine']:IsArcEnabled(arcId)
            end)
            if ok and enabled == false then
                return false, '此剧情线暂未开放。'
            end
        end
    end

    -- 4c3. v0.7 DLC 框架: 前置 arc 依赖检查
    if template.conditions and template.conditions.prerequisite_arc then
        local prereqArc = template.conditions.prerequisite_arc
        if exports['story-engine'] then
            local ok, prereqCompleted = pcall(function()
                return exports['story-engine']:IsArcCompleted(source, prereqArc)
            end)
            if ok and not prereqCompleted then
                local arcNames = { cartel = '洛圣都地下帝国', police = '蓝墙内外', civilian = '洛圣都浮世绘' }
                local name = arcNames[prereqArc] or prereqArc
                return false, ('你需要先完成剧情线「%s」。'):format(name)
            end
        end
    end

    -- 4d. v0.7 story-engine: 剧情抉择条件检查（同步，读取 metadata story_flag_*）
    if template.conditions and template.conditions.player_choices then
        local Player = QBCore.Functions.GetPlayer(source)
        if Player then
            for _, pc in ipairs(template.conditions.player_choices) do
                local metaKey = ('story_flag_%s'):format(pc.flag)
                if Player.PlayerData.metadata[metaKey] ~= true then
                    local flagLabels = {
                        cartel_mercy = '饶恕 Aztecas 头目',
                        cartel_ruthless = '赶尽杀绝',
                        cartel_calculated = '搜集证据后再行动',
                        cartel_paranoid = '宁可错杀',
                        police_justice = '提交证据给 IA',
                        police_pragmatic = '保留证据当筹码',
                        police_whistleblower = '向媒体曝光',
                        police_insider = '接受交易',
                        civ_defiant = '拒绝交保护费',
                        civ_pragmatic = '交了保护费',
                        civ_ambitious = '贷款扩张',
                        civ_cautious = '稳扎稳打',
                    }
                    local label = flagLabels[pc.flag] or pc.flag
                    return false, ('剧情条件未满足：需要先做出选择「%s」'):format(label)
                end
            end
        end
    end

    -- 5. 活跃任务数 + 重复检查（DB 行是唯一真相；DB 不可用时回退内存缓存）
    local activeQuests = QuestManager.GetActiveQuests(source) or {}

    if activeQuests then
        -- 最大活跃数检查
        if #activeQuests >= Config.Quest.MaxActiveQuests then
            return false, ('Maximum active quests reached (%d)'):format(Config.Quest.MaxActiveQuests)
        end

        -- 重复接取检查
        for _, q in ipairs(activeQuests) do
            if q.quest_id == questId then
                return false, 'Quest already in progress'
            end
        end
    end

    -- 6. v0.7.0: 冷却检查（通过 DB 异步回调处理）
    local cooldownHours = template.conditions and template.conditions.cooldown_hours or 0
    if cooldownHours > 0 then
        local onCooldown, remaining = QuestCooldown.IsOnCooldown(citizenid, questId)
        if onCooldown then
            local remainingMinutes = math.ceil(remaining / 60)
            return false, ('Quest on cooldown for %d more minutes'):format(remainingMinutes)
        end
    end
    -- R2：每日/每周次数上限。模板早就写了 conditions.daily_limit，但 CheckDailyLimit
    -- 与 UpdateDailyLimit 都没有调用点 —— 同一条路线曾可以一天刷无限次。
    local dailyLimit = template.conditions and tonumber(template.conditions.daily_limit) or 0
    if dailyLimit > 0 and QuestDailyLimit then
        local limitType = (template.conditions and template.conditions.limit_type) or 'daily'
        local allowed, done = QuestDailyLimit.Allowed(citizenid, questId, dailyLimit, limitType)
        if not allowed then
            local scope = limitType == 'weekly' and '本周' or '今天'
            return false, ('%s已经做过 %d 次了（上限 %d），换个活干吧'):format(scope, done, dailyLimit)
        end
    end

    -- 7. v1.0.0: 竞争/组队模式 → 先抢排他锁；失败则不落库，避免幽灵 in_progress
    if template.mode == 'competitive' then
        local acquired, _, rejectReason = QuestMutex.AcquireLock(questId, source, 'competitive')
        if not acquired then
            return false, rejectReason or 'Quest target already locked'
        end
    elseif template.mode == 'group' then
        -- CreateGroupInstance 内部会抢 group 锁；这里不能再抢一次
        local ok, instanceId, rejectReason = QuestGroup.CreateGroupInstance(source, questId)
        if not ok then
            return false, rejectReason or 'Failed to create group'
        end
        print(('[quest-manager] Group instance created: %s'):format(instanceId or 'unknown'))
    end

    -- 7b. S6c：物流货单的保险勾选（手机任务卡）。选择先记在服务端内存，
    -- bind 步生成 manifest 时写入 manifest.insured=true；任务终结时随货单账本清掉。
    -- 每次接单都显式覆盖（包括取消勾选），避免上一趟的残留选择带进来。
    if type(template.logistics_manifest) == 'table'
        and type(SetLogisticsInsurance) == 'function' then
        local wantInsurance = type(options) == 'table' and options.insured == true
        local ok, err = pcall(SetLogisticsInsurance, citizenid, questId, wantInsurance)
        if not ok then
            QuestPrint('⚠️ SetLogisticsInsurance failed: %s → %s (%s)',
                citizenid, questId, tostring(err))
        end
    end

    -- 7c. S6d：运费系数在**接单时**快照。bind 生成 manifest 时写进去，结算只读 manifest；
    -- 接单之后 rep 升/降都不影响这一趟（"在结算时按实时 rep 算"是明确的反向用例）。
    if type(template.logistics_manifest) == 'table'
        and type(QuestLogisticsTiers) == 'table'
        and type(QuestLogisticsTiers.SnapshotAccept) == 'function' then
        local Player = QBCore.Functions.GetPlayer(source)
        local ok, err = pcall(QuestLogisticsTiers.SnapshotAccept, citizenid, Player, questId)
        if not ok then
            QuestPrint('⚠️ SnapshotAccept failed: %s → %s (%s)',
                citizenid, questId, tostring(err))
        end
    end

    -- 8. 创建任务记录（锁成功后）
    local firstStep = template.steps[1] and template.steps[1].id or nil
    QuestDB.CreateQuest(citizenid, questId, firstStep)
    -- v1.1: 记录内存当前步骤（缓存空窗期 ValidateStepOrder 兜底）
    QuestManager._currentSteps[citizenid .. '_' .. questId] = firstStep

    QuestDB.LogEvent(citizenid, questId, 'trigger', firstStep, {
        action = 'start',
        category = template.category,
        steps_total = #template.steps,
    })

    -- 9. v0.7.0: 为 custom_event 步骤建立反向索引
    for _, step in ipairs(template.steps) do
        if step.type == 'custom_event' and step.data and step.data.event_name then
            QuestCache.IndexEvent(citizenid, questId, step.id, step.data.event_name)
        end
    end

    -- 10. v0.7.2: 更新缓存而非清空（支持无 MySQL 环境下运行）
    -- ⚠️ 必须 append，不能覆盖：覆盖会把其他活跃任务挤出缓存，导致其步骤校验失败
    local activeList = QuestCache.GetActiveQuests(citizenid) or {}
    local merged = {}
    for _, q in ipairs(activeList) do
        if q.quest_id ~= questId then merged[#merged + 1] = q end
    end
    merged[#merged + 1] = {
        quest_id = questId,
        status = 'in_progress',
        current_step = firstStep,
        progress_data = '{}',
        started_at = os.date('%Y-%m-%d %H:%M:%S'),
    }
    QuestCache.SetActiveQuests(citizenid, merged)

    -- R1：每次接单都清掉多站路线的会话。
    -- 不清会有个很难查的死锁：玩家在第 3 站放弃/失败/掉线后会话停在 3，重新接单从第 1 站开始，
    -- 校验器按"只能完成下一站"拒掉第 1 站 —— 这个任务从此再也做不了。
    if QuestRouteValidators and QuestRouteValidators.ResetSession then
        QuestRouteValidators.ResetSession(citizenid, questId)
    end

    -- 10b. v1.0.0: 如果第一步是节点类型，初始化节点
    if firstStep then
        local firstNodeType = template.steps[1] and template.steps[1].type
        local firstPayload = template.steps[1] and template.steps[1].data
        if firstNodeType and QuestNodes then
            -- v0.7 story-engine: 解析 decision 步骤（从 decisions.lua 注入 prompt/options）
            local effectivePayload = firstPayload or {}
            if firstNodeType == 'decision' and effectivePayload.decision_id then
                local resolved = nil
                if exports['story-engine'] then
                    local ok, result = pcall(function()
                        return exports['story-engine']:GetDecision(effectivePayload.decision_id)
                    end)
                    if ok and result then resolved = result end
                end
                if resolved then
                    effectivePayload.prompt = resolved.prompt
                    effectivePayload.options = resolved.options
                    effectivePayload.timeout = effectivePayload.timeout or resolved.timeout or 120
                end
            end
            print(('[quest-manager] 🔗 ExecuteNode (first): quest=%s, step=%s, type=%s'):format(
                questId, firstStep, firstNodeType))
            QuestNodes.ExecuteNode(source, questId, firstStep, firstNodeType, effectivePayload)
        end
    end

    -- 11. 通知客户端
    local src = getSourceFromCid(citizenid)
    if src then
        TriggerClientEvent(Config.Quest.Events.QUEST_ACCEPTED, src, {
            quest_id = questId,
            title = template.title,
            description = template.description,
            steps = template.steps,
            current_step = firstStep,
        })
    end

    QuestPrint('🚀 Quest started: %s → %s', citizenid, questId)
    markRunStart(citizenid, questId)
    return true, ('Quest accepted: %s'):format(template.title)
end

--- 推进任务到下一步（v0.7.0: 新增 script_trigger 处理 + 事件广播）
---@param citizenid string
---@param questId string
---@param stepId string 当前（刚完成）的步骤 ID
---@param data table|nil 步骤相关数据
---@return boolean success
---@return string message
function QuestManager.AdvanceStep(citizenid, questId, stepId, data)
    -- v0.8b: 优先使用地址池解析后的模板（坐标已替换为真实地址）
    local template = QuestManager._resolvedTemplates[citizenid .. '_' .. questId]
        or QuestRegistry.GetTemplate(questId)
    if not template then
        return false, 'Quest template not found'
    end

    -- 1. 找到当前步骤索引
    local currentIndex = nil
    local currentStep = nil
    for i, step in ipairs(template.steps) do
        if step.id == stepId then
            currentIndex = i
            currentStep = step
            break
        end
    end
    if not currentIndex then
        return false, ('Step not found: %s'):format(stepId)
    end

    -- 步骤即将被推进 → 清零该步尝试次数（可重复任务不会跑满上限后永久锁死）
    QuestSecurity.ResetStepAttempts(citizenid, questId, stepId)

    -- 2. 判断下一步
    local nextIndex = currentIndex + 1
    local nextStep = template.steps[nextIndex]

    -- 3. 更新进度数据
    local progressData = '{}'
    if data then
        progressData = json.encode(data)
    end

    -- v0.7.2: 如果下一步是 reward 类型，直接跳过到完成（reward是透明步骤）
    if nextStep and nextStep.type == 'reward' then
        nextStep = nil
    end

    -- 4. 如果没有下一步 → 任务完成
    if not nextStep then
        local lockKey = citizenid .. '_' .. questId
        -- v1.1: 内存级完成锁 — DB 回调返回前拒绝重复完成请求（防止重复发奖）
        if QuestManager._completing[lockKey] then
            return false, 'Quest already completing'
        end
        -- 用唯一 token 而非 true：超时兜底与迟到的回调都不会误清新持有者的锁
        local lockToken = {}
        QuestManager._completing[lockKey] = lockToken
        -- 兜底：DB 回调因异常未触发时释放锁，避免该玩家该任务永久卡死
        if SetTimeout then
            SetTimeout(10000, function()
                if QuestManager._completing[lockKey] == lockToken then
                    QuestManager._completing[lockKey] = nil
                    print(('[quest-manager] ⏱️ Complete lock timeout released: %s'):format(lockKey))
                end
            end)
        end

        -- 触发完成：仅 affectedRows > 0（真正从 in_progress 迁移）才执行副作用
        QuestDB.CompleteQuest(citizenid, questId, function(affected)
            -- 无论成功/affected=0 都释放完成锁（仅当仍持有本 token 时）
            if QuestManager._completing[lockKey] == lockToken then
                QuestManager._completing[lockKey] = nil
            end
            -- 任务已终结（无论本次是否迁移成功）：先把内存里的"进行中"清掉，再跑副作用。
            -- DB 行已是唯一真相 —— 结算/奖励/播报任何一步抛错都不能让 Quests 页继续
            -- 声称任务在跑（真机 #491：行是 completed，缓存却还留着 in_progress）。
            QuestManager._currentSteps[lockKey] = nil
            QuestManager._resolvedTemplates[lockKey] = nil
            QuestCache.UnindexEvent(citizenid, questId)
            QuestCache.InvalidateActive(citizenid)

            if not affected or affected <= 0 then
                print(('[quest-manager] ⚠️ CompleteQuest affected=0, side effects skipped: %s / %s'):format(
                    citizenid, questId))
                return
            end

            QuestDB.LogEvent(citizenid, questId, 'complete', stepId, data)

            -- 发放奖励
            local src = getSourceFromCid(citizenid)
            local elapsedMin = takeRunElapsed(citizenid, questId)
            print(('[quest-manager] 🏁 COMPLETING quest: %s, citizenid=%s, src=%s, 用时=%s 分钟'):format(
                questId, citizenid, tostring(src),
                elapsedMin and ('%.1f'):format(elapsedMin) or '?'))
            if src then
                TriggerClientEvent(Config.Quest.Events.QUEST_COMPLETED, src, {
                    quest_id = questId,
                    title = template.title,
                    rewards = template.rewards,
                })

                -- 完成任务 = 正常归还：租借会话必须在这里关掉（退押金按已用时长结算）。
                -- 少了这一条，happy path 上押金永远退不回来 —— 失败/放弃/断线都关了，只有成功没关。
                local vendorSummary = closeVendorFor(citizenid, questId, 'completed')
                closeBoothFor(citizenid, questId, 'completed')
                local rentalResult = closeRentalFor(src, 'returned', questId)
                -- S6a：押金在出账前退，账单才能同时看到「押金扣除/押金退回」两行。
                settleLogisticsFor(citizenid, questId, 'completed')
                if QuestRouteValidators and QuestRouteValidators.ResetSession then
                    QuestRouteValidators.ResetSession(citizenid, questId)
                end

                -- v0.7.2: 奖励在完成事件之后发放，避免奖励异常阻断客户端清理
                local rewardOk, rewardErr = xpcall(function()
                    return QuestRewards.GrantRewards(src, template.rewards, questId)
                end, function(err)
                    return debug.traceback(tostring(err), 2)
                end)
                if not rewardOk then
                    print(('[quest-manager] ❌ GrantRewards failed: %s'):format(tostring(rewardErr)))
                end

                -- S6a：奖励先算出真实扣减（GrantRewards 写入 settlement），再出账单。
                -- 顺序反了的话账单读不到本趟运费/扣减，只剩一张 0 元回执。
                issueSettleReceipt(src, citizenid, questId, rentalResult, vendorSummary)

                -- J-3：完成的唯一一条屏上回执（原来的 client/main.lua 与 quest_rewards 各发一条是重复）
                TriggerClientEvent('QBCore:Notify', src,
                    ('✅ 任务完成：%s'):format(template.title), 'success')
            else
                print('[quest-manager] ❌ getSourceFromCid returned nil — cannot send completion to client!')
            end

            -- 设置冷却（必须走 QuestCooldown.SetCooldown：同时更新 DB + 内存 + 缓存，
            -- 否则刚完成的任务在内存里仍是无冷却，玩家可以立刻重接）
            local cooldownHours = template.conditions and template.conditions.cooldown_hours or 0
            if cooldownHours > 0 then
                QuestCooldown.SetCooldown(citizenid, questId, cooldownHours)
            end

            -- R2：完成一次记一次，供 daily_limit 判定（内存即时 + DB 异步）
            if QuestDailyLimit and template.conditions and tonumber(template.conditions.daily_limit) then
                QuestDailyLimit.Increment(citizenid, questId,
                    (template.conditions.limit_type) or 'daily')
            end

            -- v1.0.0: 释放排他锁 + 清理节点
            -- 注意: 此处必须用独立变量，避免遮蔽上面地址池解析后的 template
            local registryTemplate = QuestRegistry.GetTemplate(questId)
            if registryTemplate then
                if registryTemplate.mode == 'competitive' or registryTemplate.mode == 'group' then
                    if src then QuestMutex.ReleaseLock(questId, src) end
                end
                -- 清理客户端节点
                if src then QuestNodes.CancelAllNodes(src, questId) end
            end

            -- v0.7.0: 广播任务完成事件
            TriggerEvent('quest:server:onQuestCompleted', citizenid, questId)
            TriggerEvent(('quest:server:onQuestCompleted:%s'):format(questId), citizenid)

            -- 🌍 Phase 1: 发射漏斗社交信号 (玩家完成任务 = 社交活跃度+1)
            if EventTypes and EventTypes.Publish then
                EventTypes.Publish(EventTypes.FUNNEL.SOCIAL_SIGNAL,
                    citizenid, 'quest_completed', { quest_id = questId, timestamp = os.time() })
            end
        end)

        QuestPrint('✅ Quest completed: %s → %s', citizenid, questId)
        return true, 'Quest completed'
    end

    -- 5. 更新 DB 进度到下一步
    QuestDB.UpdateProgress(citizenid, questId, nextStep.id, progressData)
    -- v1.1: 同步内存当前步骤（缓存空窗期兜底）
    QuestManager._currentSteps[citizenid .. '_' .. questId] = nextStep.id
    QuestDB.LogEvent(citizenid, questId, 'advance', stepId, {
        from_step = stepId,
        to_step = nextStep.id,
        data = data,
    })

    -- v0.10: 已移除 InvalidateActive — 改为直接更新缓存，避免无 MySQL 环境下缓存空窗期

    -- 6. v0.7.0: 广播步骤完成事件（供外部脚本监听）
    TriggerEvent('quest:server:onStepCompleted', citizenid, questId, stepId, nextStep.id)
    TriggerEvent(('quest:server:onStepCompleted:%s:%s'):format(questId, stepId), citizenid)

    -- 6b. v1.0.0: 初始化下一步的原子节点 (如果适用)
    if nextStep and nextStep.type then
        local nodeType = nextStep.type:upper()
        local nodePayload = nextStep.data or nextStep.payload or {}
        -- v0.7.2: validator → interact 自动触发（装货/卸货无需再按E）
        if currentStep and currentStep.type == 'validator' and nextStep.type == 'interact' then
            local orig = nodePayload
            nodePayload = {}
            for k, v in pairs(orig) do nodePayload[k] = v end
            nodePayload.autoTrigger = true
        end
        -- v0.10: placement 节点预处理 — 生成回收区坐标
        if nodeType == 'PLACEMENT' then
            local dropzoneCfg = nodePayload.dropzone
            if dropzoneCfg and dropzoneCfg.relative_to_step then
                -- 从模板中查找参考步骤的坐标
                local originCoords = nil
                for _, s in ipairs(template.steps) do
                    if s.id == dropzoneCfg.relative_to_step and s.data and s.data.coords then
                        originCoords = s.data.coords
                        break
                    end
                end
                if originCoords then
                    -- 方案 B：货种决定泊位（manifest.cargo → 泊位 cargo 分类）；
                    -- 无 manifest 的旧任务传 nil，GenerateDropZone 会退化为「最近泊位」。
                    local manifest = type(template.logistics_manifest) == 'table'
                        and template.logistics_manifest or nil
                    local zone = QuestEntityPlacement.GenerateDropZone(
                        originCoords,
                        dropzoneCfg.search_radius and dropzoneCfg.search_radius.min or 15,
                        dropzoneCfg.search_radius and dropzoneCfg.search_radius.max or 40,
                        dropzoneCfg.zone_radius or 10.0,
                        manifest and manifest.cargo or nil
                    )
                    if zone then
                        -- 客户端要用 dockId/length/width 画旋转矩形与判定颜色；这里只下发
                        -- 客户端需要的字段（0 新 net event，沿用 nodePlacement 的 payload）。
                        nodePayload.dropzone = {
                            x = zone.x, y = zone.y, z = zone.z,
                            heading = zone.heading,
                            radius = zone.radius,
                            dockId = zone.dockId,
                            length = zone.length,
                            width = zone.width,
                        }
                        QuestEntityPlacement.CacheDropZone(citizenid, questId, zone)
                        print(('[quest-manager] 📍 DropZone cached for %s | %s'):format(citizenid, questId))
                    end
                end
            end
            -- 注入 action 字段（客户端需要知道做什么操作）
            nodePayload.action = nodePayload.action or 'detach_trailer'
        end

        local atomTypes = { GOTO = true, INTERACT = true, DELIVER = true, COMBAT = true, WAIT = true, VALIDATOR = true, RENTAL = true, BOOTH = true, VENDOR = true, PLACEMENT = true, DECISION = true }
        if atomTypes[nodeType] and QuestNodes then
            local src = getSourceFromCid(citizenid)
            if src then
                -- v0.7 story-engine: 解析 decision 步骤（从 decisions.lua 注入 prompt/options）
                if nodeType == 'DECISION' and nodePayload.decision_id then
                    local resolved = nil
                    if exports['story-engine'] then
                        local ok, result = pcall(function()
                            return exports['story-engine']:GetDecision(nodePayload.decision_id)
                        end)
                        if ok and result then resolved = result end
                    end
                    if resolved then
                        nodePayload.prompt = resolved.prompt
                        nodePayload.options = resolved.options
                        nodePayload.timeout = nodePayload.timeout or resolved.timeout or 120
                    end
                end
                print(('[quest-manager] 🔗 ExecuteNode: src=%d, quest=%s, step=%s, type=%s, auto=%s'):format(
                    src, questId, nextStep.id, nodeType, tostring(nodePayload.autoTrigger)))
                QuestNodes.ExecuteNode(src, questId, nextStep.id, nodeType, nodePayload)
            end
        end
    end

    -- 7. v0.7.0: 处理 script_trigger 类型步骤
    if nextStep.type == 'script_trigger' and nextStep.data and nextStep.data.export_path then
        local exportPath = nextStep.data.export_path
        local exportArgs = nextStep.data.args or {}

        -- 安全检查：export 路径白名单
        if not QuestSecurity.IsExportAllowed(exportPath) then
            print(('[quest-manager] ⚠️ Script trigger blocked: %s not in whitelist'):format(exportPath))
            return false, 'Script trigger not allowed'
        end

        local resource, method = exportPath:match('^(.-):(.+)$')
        if not resource or not exports[resource] then
            print(('[quest-manager] ⚠️ Script trigger failed: resource %s not available'):format(tostring(resource)))
            return false, 'Export resource not available'
        end

        -- 异步调用外部 export，等待外部脚本通过 CompleteStep 回传完成信号
        local src = getSourceFromCid(citizenid)
        pcall(function()
            exports[resource][method](src, table.unpack(exportArgs))
        end)

        print(('[quest-manager] 🔗 Script trigger fired: %s → %s'):format(exportPath, nextStep.id))
        -- 不自动推进！等待外部脚本回调 CompleteStep
    end

    -- 8. 通知客户端步骤变更
    local src = getSourceFromCid(citizenid)
    if src then
        TriggerClientEvent(Config.Quest.Events.QUEST_STEP_ADVANCED, src, {
            quest_id = questId,
            from_step = stepId,
            to_step = nextStep.id,
            next_step_title = nextStep.title,
            next_step_description = nextStep.description,
            next_step_type = nextStep.type,
            next_step_data = nextStep.data,
        })

        -- J-3：步骤推进的唯一一条（客户端原来还发一条 "Step: xxx"）
        TriggerClientEvent('QBCore:Notify', src,
            ('➡️ 进入下一步：%s'):format(nextStep.title), 'primary')
    end

    -- v0.8b: 更新缓存为新的当前步骤（缓存过期/无MySQL 时兜底重建）
    local quests = QuestCache.GetActiveQuests(citizenid)
    if quests and #quests > 0 then
        for _, q in ipairs(quests) do
            if q.quest_id == questId then
                q.current_step = nextStep.id
                q.progress_data = progressData
                break
            end
        end
        QuestCache.SetActiveQuests(citizenid, quests)
    else
        -- 缓存空窗期兜底：直接写入最小条目，确保 ValidateStepOrder 不失败
        QuestCache.SetActiveQuests(citizenid, {{
            quest_id = questId,
            status = 'in_progress',
            current_step = nextStep.id,
            progress_data = progressData,
            started_at = os.date('%Y-%m-%d %H:%M:%S'),
        }})
    end

    return true, ('Advanced to step: %s'):format(nextStep.title)
end

--- 直接完成指定步骤（外部脚本调用）
---@param source number
---@param questId string
---@param stepId string
---@return boolean success
---@return string message
function QuestManager.CompleteStep(source, questId, stepId)
    local citizenid = getCidFromSource(source)
    if not citizenid then
        return false, 'Player not found'
    end

    return QuestManager.AdvanceStep(citizenid, questId, stepId)
end

--- 强制失败任务
---@param source number
---@param questId string
---@param reason string
---@return boolean success
---@return string message
--- 放弃任务（v1.2 补：这个函数之前只出现在注释和调用点，实际没定义，
--- 导致 quest:server:abandon、Bus.AbandonQuest 和手机的 exports['custom-quest']:AbandonQuest
--- 全部落空——玩家卡在坏掉的任务里还没法退出）。
---@param source number
---@param questId string
---@return boolean success
---@return string message

-- 任务终结（失败/放弃）必须把物流绑定一起清掉。
-- 否则 plate / netId / rentalFeePct 会残留到下一趟：玩家可能按上一趟的费率结算，
-- 或者一辆已经不属于他的车仍被当成「已绑定任务载具」。

function QuestManager.FailQuest(source, questId, reason)
    local citizenid = getCidFromSource(source)
    if not citizenid then
        return false, 'Player not found'
    end

    takeRunElapsed(citizenid, questId)  -- 失败也清计时
    QuestDB.FailQuest(citizenid, questId, reason)
    QuestDB.LogEvent(citizenid, questId, 'fail', nil, { reason = reason })

    -- v1.0.0: 释放排他锁 + 清理节点
    local template = QuestRegistry.GetTemplate(questId)
    if template then
        if template.mode == 'competitive' or template.mode == 'group' then
            QuestMutex.ReleaseLock(questId, source)
        end
        QuestNodes.CancelAllNodes(source, questId)
    end

    -- v0.7.0: 清理事件反向索引
    QuestCache.UnindexEvent(citizenid, questId)
    QuestCache.InvalidateActive(citizenid)
    QuestManager._resolvedTemplates[citizenid .. '_' .. questId] = nil
    -- v1.1: 任务终结 → 清理内存步骤与完成锁
    QuestManager._currentSteps[citizenid .. '_' .. questId] = nil
    QuestManager._completing[citizenid .. '_' .. questId] = nil
    closeVendorFor(citizenid, questId, 'failed')
    closeBoothFor(citizenid, questId, 'failed')
    settleLogisticsFor(citizenid, questId, reason or 'failed')
    clearLogisticsFor(citizenid, questId)
    clearLogisticsManifestFor(citizenid, questId)
    closeRentalFor(source, 'failed', questId)
    if QuestRouteValidators and QuestRouteValidators.ResetSession then
        QuestRouteValidators.ResetSession(citizenid, questId)
    end

    local src = getSourceFromCid(citizenid)
    if src then
        TriggerClientEvent(Config.Quest.Events.QUEST_FAILED, src, {
            quest_id = questId,
            reason = reason,
        })
        -- J-3：失败的唯一一条（原来 client/main.lua:287 还重复发一条英文 Quest failed）
        TriggerClientEvent('QBCore:Notify', src,
            ('❌ 任务失败：%s'):format(reasonZh(reason)), 'error')
    end

    -- v0.7.0: 广播任务失败事件
    TriggerEvent('quest:server:onQuestFailed', citizenid, questId, reason)

    QuestPrint('❌ Quest failed: %s → %s (%s)', citizenid, questId, reason)
    return true, ('Quest failed: %s'):format(reason)
end

--- AbandonQuest 在「不在活跃列表」时的原因判定。
--- 读 player_quests 行区分「已经结束」和「根本没有这单」；DB 不可用时不谎报 not found。
---@param citizenid string
---@param questId string
---@return string message
---@return string code
local function abandonedQuestReason(citizenid, questId)
    local latest, dbOk = nil, false
    if type(QuestDB) == 'table' and type(QuestDB.GetLatestQuestStatusSync) == 'function' then
        latest, dbOk = QuestDB.GetLatestQuestStatusSync(citizenid, questId)
    end
    if not dbOk then
        return 'Quest service unavailable', 'unavailable'
    end
    if latest == 'completed' then
        return 'Quest already completed', 'not_active'
    elseif latest == 'abandoned' then
        return 'Quest already abandoned', 'not_active'
    elseif latest == 'failed' then
        return 'Quest already failed', 'not_active'
    elseif not latest then
        return 'Quest not found', 'not_found'
    end
    return 'Quest is not active', 'not_active'
end

--- 放弃任务
---@param source number
---@param questId string
---@return boolean success
---@return string message 可读原因（手机侧原样展示；非 active 时不抛异常）
---@return string|nil code 机器可读原因：not_active / not_found / unavailable / bad_id
-- 说明：这里**只能有一份** AbandonQuest。历史上有两份同名定义，后一份静默覆盖前一份，
-- 前一份里的入参校验（questId 类型 / 是否真的在进行中）就此失效 —— 传 nil 也会走到 QuestDB。
-- 已合并为一份：保留校验 + 保留日志。
--
-- 四态（active / completed / abandoned / 不存在）都必须返回 (false, 可读原因)，
-- 不能把 Lua 异常抛给调用方：手机 appQuery/appAction 只能把异常折成一句 "rejected"，
-- 玩家看到的是空白错误。判定与 GetActiveQuests 读同一份真相：player_quests 行。
function QuestManager.AbandonQuest(source, questId)
    local citizenid = getCidFromSource(source)
    if not citizenid then
        return false, 'Player not found', 'bad_id'
    end
    if type(questId) ~= 'string' or questId == '' then
        return false, 'Invalid quest', 'bad_id'
    end
    if not QuestManager.IsQuestActive(source, questId) then
        local message, code = abandonedQuestReason(citizenid, questId)
        return false, message, code
    end

    takeRunElapsed(citizenid, questId)  -- 清掉单趟计时（放弃也要清，否则内存留垃圾）
    -- 写状态必须失败可见：手机 action 是同步调用，DB（oxmysql）不可用时若让异常穿透，
    -- 玩家只会看到 "An error occurred while calling export"。宁可回一句可读的原因。
    local writeOk, writeErr = pcall(function()
        return QuestDB.AbandonQuest(citizenid, questId)
    end)
    if not writeOk then
        print(('[quest-manager] ⚠️ AbandonQuest DB write failed: %s'):format(tostring(writeErr)))
        return false, 'Quest service unavailable', 'unavailable'
    end
    pcall(function() QuestDB.LogEvent(citizenid, questId, 'abandon', nil, {}) end)

    -- v1.0.0: 释放排他锁 + 清理节点
    local template = QuestRegistry.GetTemplate(questId)
    if template then
        if template.mode == 'competitive' or template.mode == 'group' then
            QuestMutex.ReleaseLock(questId, source)
        end
        QuestNodes.CancelAllNodes(source, questId)
    end

    -- v0.7.0: 清理事件反向索引
    QuestCache.UnindexEvent(citizenid, questId)
    QuestCache.InvalidateActive(citizenid)
    QuestManager._resolvedTemplates[citizenid .. '_' .. questId] = nil
    -- v1.1: 任务终结 → 清理内存步骤与完成锁
    QuestManager._currentSteps[citizenid .. '_' .. questId] = nil
    QuestManager._completing[citizenid .. '_' .. questId] = nil
    closeVendorFor(citizenid, questId, 'abandoned')
    closeBoothFor(citizenid, questId, 'abandoned')
    settleLogisticsFor(citizenid, questId, 'abandoned')
    clearLogisticsFor(citizenid, questId)
    clearLogisticsManifestFor(citizenid, questId)
    closeRentalFor(source, 'abandoned', questId)
    if QuestRouteValidators and QuestRouteValidators.ResetSession then
        QuestRouteValidators.ResetSession(citizenid, questId)
    end

    local src = getSourceFromCid(citizenid)
    if src then
        TriggerClientEvent(Config.Quest.Events.QUEST_ABANDONED, src, {
            quest_id = questId,
        })
    end

    -- 服务端内部事件（**不是** net event）：手机 App 的放弃走
    -- exports['custom-quest']:AbandonQuest，不经过 quest:server:abandon 的 net handler；
    -- 班次模块（server/bus_shift.lua）靠这条事件收车并按「主动放弃退半」结算押金。
    TriggerEvent('quest:server:onQuestAbandoned', citizenid, questId)

    QuestPrint('🏳️ Quest abandoned: %s → %s', citizenid, questId)
    return true, 'Quest abandoned'
end

-- ==============================================================
-- 查询 API
-- ==============================================================

--- 获取玩家活跃任务列表
--- 单一真相源是 player_quests 行（status='in_progress'）；DB 不可用时才回退内存缓存。
--- 为什么不能反过来：MySQL.Async.* 的回调要等查询函数返回后才执行，把它当同步
--- fallback 用永远是空表 —— 活跃列表只剩缓存，重启后读不到进行中的任务，
--- 旧缓存也不会被 DB 纠正（#491 任务已完成却仍显示进行中）。
---@param source number
---@return table[] quests
function QuestManager.GetActiveQuests(source)
    local citizenid = getCidFromSource(source)
    if not citizenid then return {} end

    local rows = type(QuestDB) == 'table' and type(QuestDB.GetActiveQuestsSync) == 'function'
        and QuestDB.GetActiveQuestsSync(citizenid) or nil
    if rows then
        local quests = {}
        for _, row in ipairs(rows) do
            local tmpl = QuestRegistry.GetTemplate(row.quest_id)
            quests[#quests + 1] = {
                quest_id = row.quest_id,
                title = tmpl and tmpl.title or row.quest_id,
                status = row.status,
                current_step = row.current_step,
                progress_data = row.progress_data,
                started_at = row.started_at,
            }
        end
        -- 缓存跟着真相走：节点校验、死亡失败扫描等缓存读者看到的是同一份列表。
        if type(QuestCache) == 'table' and type(QuestCache.SetActiveQuests) == 'function' then
            QuestCache.SetActiveQuests(citizenid, quests)
        end
        return quests
    end

    local cached = type(QuestCache) == 'table' and type(QuestCache.GetActiveQuests) == 'function'
        and QuestCache.GetActiveQuests(citizenid) or nil
    return cached or {}
end

--- 获取指定任务进度
---@param source number
---@param questId string
---@return table|nil progress
function QuestManager.GetQuestProgress(source, questId)
    local citizenid = getCidFromSource(source)
    if not citizenid then return nil end

    local template = QuestRegistry.GetTemplate(questId)
    local progress = nil

    QuestDB.GetQuestProgress(citizenid, questId, function(row)
        if not row then return end

        local steps = {}
        if template then
            local currentStepId = row.current_step
            local passedCurrent = false
            for _, step in ipairs(template.steps) do
                table.insert(steps, {
                    id = step.id,
                    title = step.title,
                    done = passedCurrent,
                    current = step.id == currentStepId,
                })
                if step.id == currentStepId then
                    passedCurrent = true
                end
            end
        end

        progress = {
            quest_id = row.quest_id,
            title = template and template.title or row.quest_id,
            status = row.status,
            current_step = row.current_step,
            progress_data = row.progress_data,
            started_at = row.started_at,
            completed_at = row.completed_at,
            steps = steps,
        }
    end)

    return progress
end

--- v0.7.0: 检查玩家是否有指定活跃任务
---@param source number
---@param questId string
---@return boolean
function QuestManager.IsQuestActive(source, questId)
    local citizenid = getCidFromSource(source)
    if not citizenid then return false end

    -- 与 GetActiveQuests 共用同一条 DB 真相读路径，避免"列表说没有、放弃说在跑"。
    for _, q in ipairs(QuestManager.GetActiveQuests(source)) do
        if q.quest_id == questId then
            return true
        end
    end
    return false
end

--- v0.7.0: 获取指定任务的当前步骤 ID
---@param source number
---@param questId string
---@return string|nil stepId
function QuestManager.GetQuestStep(source, questId)
    local citizenid = getCidFromSource(source)
    if not citizenid then return nil end

    for _, q in ipairs(QuestManager.GetActiveQuests(source)) do
        if q.quest_id == questId then
            return q.current_step
        end
    end
    return nil
end

print('[quest-manager] ✅ 任务状态机已加载 (v0.7.0)')
print('[quest-manager]   7-State FSM: Not Started → In Progress → Completed / Failed / Abandoned')
print('[quest-manager]   script_trigger + 步骤事件广播 + 事件反向索引')