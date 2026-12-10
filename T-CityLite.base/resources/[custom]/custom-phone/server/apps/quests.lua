-- server/apps/quests.lua — 任务 App（所有职业可见）
--
-- 数据源是 custom-quest 的两个只读导出：
--   GetAvailableQuests(source) → 这个玩家现在能接什么（含不可接的原因）
--   GetQuestDetail(source, id) → 单条任务的步骤标题
-- 接取/放弃走 TriggerQuest / AbandonQuest —— 判定权威始终在 quest_manager，
-- 这里只做「参数清洗 + 结果规范化」，不复制任何规则。
--
-- 为什么参数要在这里清洗：quest_id 完全由客户端给，直接 string.format 进日志或
-- 传给别的资源都属于把客户端输入当可信数据。这里只放行长 ≤64 的 [A-Za-z0-9_] 。

local MAX_ID_LEN = 64

local function validQuestId(value)
    if type(value) ~= 'string' then return nil end
    if #value == 0 or #value > MAX_ID_LEN then return nil end
    if not value:match('^[%w_]+$') then return nil end
    return value
end

--- 行程 id 由服务端生成（taxi:<epoch>:<seq>），只回传、不参与 SQL/文件路径。
local function validTripId(value)
    if type(value) ~= 'string' then return nil end
    if #value == 0 or #value > MAX_ID_LEN then return nil end
    if not value:match('^[%w:_%-]+$') then return nil end
    return value
end

--- 出租车动作的返回值统一成手机 action 的形状；服务端仍然完整校验一遍。
local function taxiAction(ok, detail, extra)
    if ok == true then
        local result = { ok = true }
        if type(extra) == 'string' and extra ~= '' then result.trip_id = extra end
        return result
    end
    return { ok = false, error = 'rejected', detail = tostring(detail or extra or 'rejected') }
end

--- 调用另一个资源的导出，失败时返回 nil（不让一次异常打掉整个手机请求）。
--- 第三个返回值是可选的机器可读原因（AbandonQuest 用它区分 not_active / not_found）。
local function questExport(method, ...)
    local ok, result, extra, code = pcall(function(...)
        return exports['custom-quest'][method](exports['custom-quest'], ...)
    end, ...)
    if not ok then
        print(('[custom-phone][apps] quests %s failed: %s'):format(method, tostring(result)))
        return nil, nil, nil
    end
    return result, extra, code
end

PhoneApps.Register({
    id = 'quests',
    label = '任务',
    icon = '📜',
    audience = {},  -- 平民也有平民线（quest_civilian_*），不要按职业锁死
    queries = {
        list = function(source)
            local rows = questExport('GetAvailableQuests', source)
            if type(rows) ~= 'table' then return { rows = {}, count = 0, error = 'quest_unavailable' } end
            return { rows = rows, count = #rows }
        end,
        active = function(source)
            local rows = questExport('GetActiveQuests', source)
            if type(rows) ~= 'table' then return { rows = {}, count = 0, error = 'quest_unavailable' } end
            return { rows = rows, count = #rows }
        end,
        -- S6d：货运身份档位 + 分档合同解锁状态（职业档案卡「可接合同」一行）。
        -- 只读投影：档位/差额/系数都由 custom-quest 计算，手机端不复制规则。
        trucker = function(source)
            local tier = questExport('GetTruckerTier', source)
            if type(tier) ~= 'table' then return { error = 'tier_unavailable' } end
            return tier
        end,
        detail = function(source, params)
            local questId = validQuestId(params and params.quest_id)
            if not questId then return { rows = {}, count = 0, error = 'bad_id' } end
            local detail, err = questExport('GetQuestDetail', source, questId)
            if type(detail) ~= 'table' then
                return { rows = {}, count = 0, error = err or 'not_found' }
            end
            return { rows = { detail }, count = 1 }
        end,
        -- 出租车：司机在班状态 + 当前行程 / 最近一条派单（只含显示所需字段，无 citizenid）。
        taxi = function(source)
            local status = questExport('TaxiStatus', source)
            if type(status) ~= 'table' then
                return { driver = { on_shift = false }, passenger = {}, error = 'taxi_unavailable' }
            end
            return status
        end,
        -- 已结算账单：custom-quest 内存账本的只读快照（本次服务器运行期间可回看）。
        -- questId 可选；不传就是该角色全部任务的账。金额文本（amount_text / net_text）
        -- 由服务端生成，这里原样透传 —— 手机端只加 $ 与正负号，不重新格式化。
        receipts = function(source, params)
            local opts
            if type(params) == 'table' and params.questId ~= nil then
                local questId = validQuestId(params.questId)
                if not questId then return { rows = {}, count = 0, error = 'bad_id' } end
                opts = { quest_id = questId }
            end
            local result = questExport('GetQuestReceipts', source, opts)
            if type(result) ~= 'table' or type(result.rows) ~= 'table' then
                return { rows = {}, count = 0, error = 'receipt_unavailable' }
            end
            return result
        end,
    },
    actions = {
        accept = function(source, params)
            local questId = validQuestId(params and params.quest_id)
            if not questId then return { ok = false, error = 'bad_id' } end
            -- S6c：保险开关（任务卡勾选）。只认显式 true —— 字符串/数字一律不算，
            -- 具体这个任务适不适用由 custom-quest 的 manifest 决定。
            local options = nil
            if type(params) == 'table' and params.insured == true then
                options = { insured = true }
            end
            local ok, message = questExport('TriggerQuest', source, questId, options)
            if ok == true then
                return { ok = true, quest_id = questId, insured = options ~= nil }
            end
            -- TriggerQuest 的第二个返回值是给玩家看的句子（例如 "Quest on cooldown for 9 more minutes"）
            return { ok = false, error = 'rejected', detail = tostring(message or '') }
        end,
        abandon = function(source, params)
            local questId = validQuestId(params and params.quest_id)
            if not questId then return { ok = false, error = 'bad_id' } end
            local ok, message, code = questExport('AbandonQuest', source, questId)
            if ok == true then return { ok = true, quest_id = questId } end
            if ok == nil then
                -- 导出异常/资源不在：结构化返回，UI 不会拿到一句空白的 export 异常
                return { ok = false, error = 'quest_unavailable' }
            end
            if code == 'not_active' or code == 'not_found' then
                -- 任务已经结束或根本不存在：带可读原因回去，UI 显示「任务已结束」
                return { ok = false, error = code, detail = tostring(message or '') }
            end
            if code == 'unavailable' then
                return { ok = false, error = 'quest_unavailable', detail = tostring(message or '') }
            end
            return { ok = false, error = 'rejected', detail = tostring(message or '') }
        end,

        -- 出租车三动作：与 net event 共用 custom-quest 的同一套服务端函数。
        taxi_request = function(source)
            local ok, result = questExport('TaxiRequest', source)
            return taxiAction(ok, result, result)
        end,
        taxi_accept = function(source, params)
            local tripId = validTripId(params and params.trip_id)
            if not tripId then return { ok = false, error = 'bad_id' } end
            local ok, result = questExport('TaxiAccept', source, tripId)
            return taxiAction(ok, result, tripId)
        end,
        taxi_cancel = function(source, params)
            local tripId = validTripId(params and params.trip_id)
            if not tripId then return { ok = false, error = 'bad_id' } end
            local ok, result = questExport('TaxiCancel', source, tripId)
            return taxiAction(ok, result, tripId)
        end,
    },
})

print('[phone-apps] ✅ quests app registered (audience = all jobs)')
