-- server/quest_logistics_city.lua — 欧卡 S6e：城市关系（路检 / 罚没 / 代运 / 劫货隔离）
--
-- 约束（#588）：
--   * 0 新 net event：路检复用 custom-police 既有的服务端事件
--     `police:server:autoAlert`（src == 0 = 可信服务端来源，会建警情单并通知在勤警察）；
--     代运/劫货由既有服务端命令与 export 触发，不新增事件面。
--   * 0 新表：heat 是玩家 metadata 的一个键；路检频控与货单转移状态都在内存账本里。
--   * 服务端权威：超载按 S6c 的载重上限表重算，危险品按 custom-certificates 现查，
--     罚没按交付去向判定；客户端只负责挂车可见性表现。
--
-- 路检口径：
--   触发条件（任一）：manifest 超载 / hazard >= 2 且无 hazmat 许可 / consignee = police_seized；
--   同一玩家同一单最多 1 次；命中后玩家级 10 分钟冷却（跨单也生效）。
--   命中后调用 police:server:autoAlert，坐标由服务端从玩家 ped 取，客户端不发坐标。
--
-- 代运口径：
--   仅在「装货后、交付前」允许；B 必须满足同一档位与执照（含 hazard >= 2 的 hazmat）；
--   押金 A 退、B 扣（同一金额）；B 的计时/里程从转移点重新计；每单最多转移 1 次。
--
-- 劫货口径：
--   只有 hijackable 的单（黑市 / consignee = police_seized）能被劫；
--   存量 9 条 + euro_v2_reefer 等 PVE 单在挂车 state bag 上标成不可劫，
--   客户端 watchdog 对非任务本人隐藏挂车并锁门。劫走后任务作废、押金不退。

QuestLogisticsCity = QuestLogisticsCity or {}

-- [quest-logistics-city-config] begin
local ROAD_CHECK_COOLDOWN_SEC = 10 * 60
-- 常规货单不做随机路检；只有罚没过/被关注（metadata.heat）的司机才会被抽查。
local ROAD_CHECK_BASE_CHANCE = 0.0
local ROAD_CHECK_HEAT_CHANCE = 0.50
local HEAT_METADATA_KEY = 'heat'
local SEIZED_CONSIGNEE = 'police_seized'
local REASON_LABELS = {
    overload = '超载',
    hazmat = '危险品无证',
    seized = '罚没货源',
    heat = '关注名单',
}
-- [quest-logistics-city-config] end

-- [quest-logistics-city-store] begin
-- citizenid → { at = os.time(), quests = { [questId] = true } }
local RoadCheckBook = {}
-- [quest-logistics-city-store] end

-- ==============================================================
-- 基础 helper
-- ==============================================================

--- 玩家查找复用 validators 的 QuestLogistics.FindPlayer（同一份可调用表守卫）。
--- city 模块加载在 validators 之前，所以调用时再解析，不能缓存函数引用。
local function resolvePlayer(source, citizenid)
    if type(QuestLogistics) ~= 'table'
        or type(QuestLogistics.FindPlayer) ~= 'function' then
        return nil
    end
    local ok, Player = pcall(QuestLogistics.FindPlayer, source, citizenid)
    if ok then return Player end
    return nil
end

local function sourceFromCitizenId(citizenid)
    if type(GetPlayers) ~= 'function' then return nil end
    for _, playerId in ipairs(GetPlayers()) do
        local Player = resolvePlayer(tonumber(playerId), nil)
        if Player and Player.PlayerData and Player.PlayerData.citizenid == citizenid then
            return tonumber(playerId)
        end
    end
    return nil
end

local function logEvent(citizenid, questId, eventType, stepId, metadata)
    if type(QuestDB) == 'table' and type(QuestDB.LogEvent) == 'function' then
        pcall(QuestDB.LogEvent, citizenid, questId, eventType, stepId, metadata)
    end
end

local function notify(source, message, kind)
    if type(TriggerClientEvent) ~= 'function' then return end
    local src = tonumber(source)
    if not src or src <= 0 then return end
    TriggerClientEvent('QBCore:Notify', src, tostring(message or ''), kind or 'primary')
end

--- custom-certificates 现查；资源不在/调用失败一律按「没有许可」处理（路检宁严勿松）。
local function hasLicense(source, licenseType)
    local src = tonumber(source)
    if not src or src <= 0 or type(licenseType) ~= 'string' or licenseType == '' then
        return false
    end
    if type(exports) ~= 'table' then return false end
    local okTarget, target = pcall(function() return exports['custom-certificates'] end)
    if not okTarget or target == nil then return false end
    local ok, result = pcall(function() return target:HasLicense(src, licenseType) end)
    return ok and result == true
end

--- 对外只读许可查询（validators / 测试共用同一口径）。
function QuestLogisticsCity.HasLicense(source, licenseType)
    return hasLicense(source, licenseType)
end

--- 模板：优先取接单时地址池解析后的那一份（目的地在解析时才固定）。
function QuestLogisticsCity.TemplateFor(citizenid, questId)
    if type(QuestManager) == 'table' and type(QuestManager._resolvedTemplates) == 'table' then
        local resolved = QuestManager._resolvedTemplates[
            tostring(citizenid) .. '_' .. tostring(questId)]
        if resolved then return resolved end
    end
    if type(QuestRegistry) == 'table' and type(QuestRegistry.GetTemplate) == 'function' then
        local ok, template = pcall(QuestRegistry.GetTemplate, questId)
        if ok then return template end
    end
    return nil
end

--- 服务端货单记录里的 manifest（validators 的账本；探针/结算只读）。
--- validators 把读取入口定义成全局 `GetLogisticsManifest`，不是 QuestLogistics 的方法；
--- 两个名字都认，避免加载顺序/命名差异把它变成"货单数据丢失"。
function QuestLogisticsCity.ManifestFor(citizenid, questId)
    local getter = nil
    if type(QuestLogistics) == 'table'
        and type(QuestLogistics.GetLogisticsManifest) == 'function' then
        getter = QuestLogistics.GetLogisticsManifest
    elseif type(GetLogisticsManifest) == 'function' then
        getter = GetLogisticsManifest
    end
    if not getter then return nil end
    local ok, manifest = pcall(getter, citizenid, questId)
    if ok then return manifest end
    return nil
end

--- 当前步骤（服务端权威：player_quests 行 / QuestManager 同步读）。
function QuestLogisticsCity.CurrentStepFor(source, questId)
    if type(QuestManager) == 'table' and type(QuestManager.GetQuestStep) == 'function' then
        local ok, stepId = pcall(QuestManager.GetQuestStep, source, questId)
        if ok then return stepId end
    end
    return nil
end

-- ==============================================================
-- 路检：触发条件 / 概率 / 频控
-- ==============================================================

--- 路检触发原因（纯计算，探针直接断言）。
--- 顺序：罚没 > 危险品无证 > 超载。返回 nil = 没有硬性触发条件。
---@param manifest table|nil
---@param facts table|nil { vehicleClass, hasHazmat }
---@return string|nil reason
function QuestLogisticsCity.RoadCheckReason(manifest, facts)
    if type(manifest) ~= 'table' then return nil end
    facts = type(facts) == 'table' and facts or {}

    if tostring(manifest.consignee or '') == SEIZED_CONSIGNEE then
        return 'seized'
    end

    local hazard = math.floor(tonumber(manifest.hazard) or 0)
    if hazard >= 2 and facts.hasHazmat ~= true then
        return 'hazmat'
    end

    local weight = math.max(0, tonumber(manifest.weight_kg) or 0)
    local limit = 0
    if type(QuestLogistics) == 'table'
        and type(QuestLogistics.WeightLimitFor) == 'function' then
        local ok, value = pcall(QuestLogistics.WeightLimitFor, manifest, facts.vehicleClass)
        if ok then limit = math.max(0, tonumber(value) or 0) end
    else
        limit = math.max(0, tonumber(manifest.max_weight_kg) or 0)
    end
    if limit > 0 and weight > limit then
        return 'overload'
    end

    return nil
end

--- 抽查概率：硬性触发 = 1；heat 司机 = 50%；普通货单 = 0。
---@param reason string|nil
---@param heat boolean
---@return number chance 0..1
function QuestLogisticsCity.InspectionChance(reason, heat)
    if reason then return 1.0 end
    if heat == true then return ROAD_CHECK_HEAT_CHANCE end
    return ROAD_CHECK_BASE_CHANCE
end

--- 玩家 metadata 的 heat 标记（只读；不创建新键以外的结构）。
---@param Player table|nil
---@return boolean
function QuestLogisticsCity.ReadHeat(Player)
    if type(Player) ~= 'table' or type(Player.PlayerData) ~= 'table' then return false end
    local metadata = Player.PlayerData.metadata
    if type(metadata) ~= 'table' then return false end
    local value = metadata[HEAT_METADATA_KEY]
    if value == true then return true end
    local number = tonumber(value)
    return number ~= nil and number > 0
end

--- 写 heat 标记（罚没交付后调用）。metadata 走 Player.Functions.SetMetaData，
--- 由 qb-core 落库，不新建表。
---@param citizenid string|nil
---@param source number|nil
---@return boolean ok
function QuestLogisticsCity.MarkPlayerHeat(citizenid, source)
    if type(citizenid) == 'number' and source == nil then
        source, citizenid = citizenid, nil
    end
    local Player = resolvePlayer(tonumber(source) or nil,
        type(citizenid) == 'string' and citizenid ~= '' and citizenid or nil)
    if not Player or type(Player.Functions) ~= 'table' then return false end
    local setMetaData = Player.Functions.SetMetaData
    if setMetaData == nil then return false end
    local ok = pcall(setMetaData, HEAT_METADATA_KEY, true)
    if not ok then return false end
    print(('[euro] heat 标记已写入 cid=%s'):format(tostring(Player.PlayerData.citizenid)))
    return true
end

--- 路检命中后清 heat：关注名单只影响「下一次」抽查。
---@param citizenid string|nil
---@param source number|nil
---@return boolean ok
function QuestLogisticsCity.ClearHeat(citizenid, source)
    if type(citizenid) == 'number' and source == nil then
        source, citizenid = citizenid, nil
    end
    local Player = resolvePlayer(tonumber(source) or nil,
        type(citizenid) == 'string' and citizenid ~= '' and citizenid or nil)
    if not Player or type(Player.Functions) ~= 'table' then return false end
    local setMetaData = Player.Functions.SetMetaData
    if setMetaData == nil then return false end
    local ok = pcall(setMetaData, HEAT_METADATA_KEY, false)
    return ok
end

--- 频控：同一玩家同一单最多 1 次；命中后玩家级 10 分钟冷却。
---@param citizenid string
---@param questId string
---@param now number|nil
---@return boolean allowed
---@return string|nil reason
function QuestLogisticsCity.FrequencyStatus(citizenid, questId, now)
    if type(citizenid) ~= 'string' or citizenid == '' then
        return false, 'bad_citizenid'
    end
    local book = RoadCheckBook[citizenid]
    if not book then return true, nil end
    if type(book.quests) == 'table' and questId and book.quests[questId] then
        return false, 'already_checked'
    end
    local lastAt = tonumber(book.at) or 0
    local current = tonumber(now) or os.time()
    if lastAt > 0 and current - lastAt < ROAD_CHECK_COOLDOWN_SEC then
        return false, 'cooldown'
    end
    return true, nil
end

---@param citizenid string
---@param questId string
---@param now number|nil
function QuestLogisticsCity.MarkChecked(citizenid, questId, now)
    RoadCheckBook[citizenid] = RoadCheckBook[citizenid] or { quests = {} }
    local book = RoadCheckBook[citizenid]
    book.at = tonumber(now) or os.time()
    book.quests = type(book.quests) == 'table' and book.quests or {}
    if questId then book.quests[questId] = true end
end

--- 纯判定：现在这次采样要不要派路检。
---@param citizenid string
---@param questId string
---@param manifest table|nil
---@param facts table|nil
---@param opts table|nil { now, heat, roll }
---@return boolean trigger
---@return string|nil reason 'overload'/'hazmat'/'seized'/'heat'/'already_checked'/'cooldown'
function QuestLogisticsCity.ShouldTriggerRoadCheck(citizenid, questId, manifest, facts, opts)
    opts = type(opts) == 'table' and opts or {}
    local now = tonumber(opts.now) or os.time()
    local allowed, why = QuestLogisticsCity.FrequencyStatus(citizenid, questId, now)
    if not allowed then return false, why end

    local reason = QuestLogisticsCity.RoadCheckReason(manifest, facts)
    local chance = QuestLogisticsCity.InspectionChance(reason, opts.heat == true)
    if chance <= 0 then return false, reason or 'no_reason' end

    local roll = tonumber(opts.roll)
    if roll == nil then roll = math.random() end
    if roll >= chance then return false, reason or 'chance' end
    return true, reason or 'heat'
end

--- 路检入口：判定 → 派警（既有事件）→ 记频控。
--- 坐标由服务端从玩家 ped 取（tests 可传 opts.coords 固定）。
---@param source number|nil
---@param citizenid string|nil
---@param questId string
---@param manifest table|nil
---@param facts table|nil
---@param opts table|nil { now, roll, coords }
---@return boolean triggered
---@return string|nil reason
function QuestLogisticsCity.TriggerRoadCheck(source, citizenid, questId, manifest, facts, opts)
    opts = type(opts) == 'table' and opts or {}
    facts = type(facts) == 'table' and facts or {}

    local Player = resolvePlayer(tonumber(source) or nil,
        type(citizenid) == 'string' and citizenid ~= '' and citizenid or nil)
    if not Player then return false, 'no_player' end
    citizenid = Player.PlayerData and Player.PlayerData.citizenid or citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end

    local now = tonumber(opts.now) or os.time()
    local heat = QuestLogisticsCity.ReadHeat(Player)
    local should, reason = QuestLogisticsCity.ShouldTriggerRoadCheck(
        citizenid, questId, manifest, facts, { now = now, heat = heat, roll = opts.roll })
    if not should then return false, reason end

    local coords = opts.coords
    if type(coords) ~= 'table' then
        local src = tonumber(source)
        local ped = src and src > 0 and GetPlayerPed(src) or nil
        if not ped or ped == 0 then return false, 'no_coords' end
        local position = GetEntityCoords(ped)
        coords = { x = position.x, y = position.y, z = position.z }
    end

    -- 先记频控再派警：即使 police 资源不在，也不能让下一次采样重复触发。
    QuestLogisticsCity.MarkChecked(citizenid, questId, now)
    if heat and (reason == 'heat' or reason == nil) then
        QuestLogisticsCity.ClearHeat(citizenid)
    end

    local label = REASON_LABELS[reason] or '例行'
    local cargo = type(manifest) == 'table' and tostring(manifest.cargo or '货物') or '货物'
    local text = ('路检：%s（%s）'):format(label, cargo)
    TriggerEvent('police:server:autoAlert', coords, text)

    print(('[euro] 路检触发 cid=%s quest=%s reason=%s cargo=%s'):format(
        citizenid, tostring(questId), tostring(reason), cargo))
    logEvent(citizenid, questId, 'road_check', nil, {
        reason = reason, cargo = cargo,
        x = tonumber(coords.x), y = tonumber(coords.y), z = tonumber(coords.z),
    })
    return true, reason
end

--- validators / 其它模块用的别名（语义与 TriggerRoadCheck 相同）。
function QuestLogisticsCity.MaybeRoadCheck(source, citizenid, questId, manifest, facts, opts)
    return QuestLogisticsCity.TriggerRoadCheck(source, citizenid, questId, manifest, facts, opts)
end

-- ==============================================================
-- 代运：窗口 / 里程重新计 / 转移
-- ==============================================================

--- 载货步骤之后的第一个交付校验步骤的 index。
---@param template table|nil
---@return number|nil loadIndex
---@return number|nil deliveryIndex
local function logisticsStepIndexes(template)
    if type(template) ~= 'table' or type(template.steps) ~= 'table' then
        return nil, nil
    end
    local loadIndex, deliveryIndex = nil, nil
    for index, step in ipairs(template.steps) do
        if type(step) == 'table' then
            local data = type(step.data) == 'table' and step.data or {}
            if not deliveryIndex then
                local isDelivery = step.type == 'validator'
                    and (data.validator_id == 'validate_delivery_arrival'
                        or data.destCoords ~= nil)
                if isDelivery then
                    deliveryIndex = index
                elseif step.type == 'interact' or step.type == 'custom_event' then
                    -- 重型挂车等模板没有 interact 装货步，挂接（trailer_hooked）就是装货。
                    loadIndex = index
                end
            end
        end
    end
    return loadIndex, deliveryIndex
end

--- 载货步骤 id（最后一步交付前 interact）。
function QuestLogisticsCity.LoadStepId(template)
    local loadIndex = logisticsStepIndexes(template)
    return loadIndex and template.steps[loadIndex].id or nil
end

--- 第一个交付步骤 id。
function QuestLogisticsCity.DeliveryStepId(template)
    local _, deliveryIndex = logisticsStepIndexes(template)
    return deliveryIndex and template.steps[deliveryIndex].id or nil
end

--- 代运窗口：装货后、交付前（含当前停在交付步骤、尚未完成）。
---@param template table|nil
---@param currentStepId string|nil
---@return boolean ok
---@return string|nil reason
function QuestLogisticsCity.TransferWindow(template, currentStepId)
    local loadIndex, deliveryIndex = logisticsStepIndexes(template)
    if not loadIndex or not deliveryIndex then return false, 'not_logistics' end
    if type(currentStepId) ~= 'string' or currentStepId == '' then
        return false, 'unknown_step'
    end
    local currentIndex = nil
    for index, step in ipairs(template.steps) do
        if type(step) == 'table' and step.id == currentStepId then
            currentIndex = index
            break
        end
    end
    if not currentIndex then return false, 'unknown_step' end
    if currentIndex <= loadIndex then return false, 'cargo_not_loaded' end
    if currentIndex > deliveryIndex then return false, 'delivery_started' end
    return true, nil
end

--- 从 (x, y) 到当前步骤之后第一个目的地/坐标点的公里数（×1.4 绕路，与 quest_econ 同口径）。
---@param x number|nil
---@param y number|nil
---@param template table|nil
---@param stepId string|nil
---@return number km
function QuestLogisticsCity.RouteKmFrom(x, y, template, stepId)
    x, y = tonumber(x), tonumber(y)
    if not x or not y or type(template) ~= 'table' or type(template.steps) ~= 'table' then
        return 0
    end
    local started = stepId == nil
    local destination = nil
    for _, step in ipairs(template.steps) do
        if type(step) == 'table' then
            if not started and step.id == stepId then started = true end
            if started and type(step.data) == 'table' then
                local point = step.data.destCoords or step.data.coords
                if type(point) == 'table' and tonumber(point.x) and tonumber(point.y) then
                    destination = point
                    break
                end
            end
        end
    end
    if not destination then return 0 end
    local dx = tonumber(destination.x) - x
    local dy = tonumber(destination.y) - y
    return math.sqrt(dx * dx + dy * dy) * 1.4 / 1000.0
end

--- 转移点的服务端坐标（B 的 ped）。
local function transferOrigin(source)
    local src = tonumber(source)
    if not src or src <= 0 or type(GetPlayerPed) ~= 'function' then return nil end
    local ped = GetPlayerPed(src)
    if not ped or ped == 0 then return nil end
    local coords = GetEntityCoords(ped)
    if not coords then return nil end
    return coords.x, coords.y
end

--- QuestNodes shim 存在且客户端可下发时才挂当前节点。
local function nodesAvailable()
    return type(QuestNodes) == 'table' and type(QuestNodes.ExecuteNode) == 'function'
end

--- 把 A 的货单转给 B。所有校验都在服务端做，手机/命令只传 source 与 questId。
---@param sourceA number
---@param targetSource number
---@param questId string
---@param opts table|nil { fromCoords = {x,y} }（探针可固定转移点）
---@return boolean ok
---@return string message
---@return table|nil summary
function QuestLogisticsCity.TransferQuest(sourceA, targetSource, questId, opts)
    opts = type(opts) == 'table' and opts or {}
    if type(questId) ~= 'string' or questId == '' then
        return false, '转移失败：货单无效'
    end
    local A = resolvePlayer(tonumber(sourceA) or nil, nil)
    local B = resolvePlayer(tonumber(targetSource) or nil, nil)
    if not A or not B then return false, '转移失败：玩家不在线' end

    local aCid = A.PlayerData and A.PlayerData.citizenid
    local bCid = B.PlayerData and B.PlayerData.citizenid
    if type(aCid) ~= 'string' or type(bCid) ~= 'string' then
        return false, '转移失败：玩家数据不可用'
    end
    if aCid == bCid then return false, '转移失败：不能转给自己' end

    local currentStepId = QuestLogisticsCity.CurrentStepFor(tonumber(sourceA), questId)
    if not currentStepId then return false, '转移失败：这单不在进行中' end

    local template = QuestLogisticsCity.TemplateFor(aCid, questId)
    if type(template) ~= 'table' or type(template.logistics_manifest) ~= 'table' then
        return false, '转移失败：不是货单任务'
    end
    local windowOk, windowReason = QuestLogisticsCity.TransferWindow(template, currentStepId)
    if not windowOk then
        local labels = {
            cargo_not_loaded = '装货前不能转移',
            delivery_started = '交付后不能转移',
            not_logistics = '不是货单任务',
            unknown_step = '当前步骤不可转移',
        }
        return false, ('转移失败：%s'):format(labels[windowReason] or '不在可转移窗口')
    end

    local manifest = QuestLogisticsCity.ManifestFor(aCid, questId)
    if type(manifest) ~= 'table' then return false, '转移失败：货单数据丢失' end

    local record = nil
    if type(QuestLogistics) == 'table' and type(QuestLogistics.GetRunRecord) == 'function' then
        local ok, value = pcall(QuestLogistics.GetRunRecord, aCid, questId)
        if ok then record = value end
    end
    if type(record) ~= 'table' then return false, '转移失败：货单账本丢失' end
    local transferCount = tonumber(record.transferCount or manifest.transfer_count) or 0
    if transferCount >= 1 then return false, '转移失败：每单只能代运一次' end

    -- B 的档位与执照（与接单同口径，缺资源时按不满足处理）。
    if type(QuestLogisticsTiers) == 'table'
        and type(QuestLogisticsTiers.CheckAccess) == 'function' then
        local allowed, tierMessage = QuestLogisticsTiers.CheckAccess(B, template)
        if not allowed then
            return false, ('转移失败：%s'):format(tostring(tierMessage or 'B 的货运档位不足'))
        end
    end
    local conditions = type(template.conditions) == 'table' and template.conditions or {}
    if type(conditions.min_license) == 'string'
        and not hasLicense(tonumber(targetSource), conditions.min_license) then
        return false, '转移失败：B 不持有该货单要求的执照'
    end
    if (tonumber(manifest.hazard) or 0) >= 2
        and not hasLicense(tonumber(targetSource), 'hazmat') then
        return false, '转移失败：B 不持有危险品运输许可'
    end

    if type(QuestManager) == 'table' and type(QuestManager.IsQuestActive) == 'function' then
        local ok, active = pcall(QuestManager.IsQuestActive, tonumber(targetSource), questId)
        if ok and active then return false, '转移失败：B 已经在跑这单' end
    end

    -- 押金随单：先确认 B 付得起，再从 B 扣、退 A；B 扣失败时 A 的钱不动。
    local depositAmount = 0
    local depositRecord = nil
    if type(GetLogisticsDeposit) == 'function' then
        local ok, value = pcall(GetLogisticsDeposit, aCid, questId)
        if ok then depositRecord = value end
    end
    if type(depositRecord) == 'table' and depositRecord.charged
        and not depositRecord.refunded and not depositRecord.forfeited then
        depositAmount = math.max(0, math.floor(tonumber(depositRecord.amount) or 0))
    end
    local targetBank = tonumber(B.PlayerData.money and B.PlayerData.money.bank) or 0
    if depositAmount > targetBank then
        return false, ('转移失败：B 押金不足（需要 $%.0f，银行余额 $%.0f）'):format(
            depositAmount, targetBank)
    end
    if depositAmount > 0 then
        local chargeOk = false
        if type(ChargeLogisticsDeposit) == 'function' then
            local ok, charged = pcall(ChargeLogisticsDeposit, bCid, questId, depositAmount, B)
            chargeOk = ok and charged == true
        end
        if not chargeOk then return false, '转移失败：无法从 B 的银行扣除押金' end
    end

    -- 先取挂车 netId（转移登记表后还能用它更新 state bag 归属）。
    local trailerNetId = nil
    if type(QuestEntityRegistry) == 'table'
        and type(QuestEntityRegistry.GetNetId) == 'function' then
        local ok, value = pcall(QuestEntityRegistry.GetNetId, aCid, questId, 'trailer')
        if ok then trailerNetId = tonumber(value) end
    end

    local refundOk = false
    if type(SettleLogisticsDeposit) == 'function' then
        local ok = pcall(SettleLogisticsDeposit, aCid, questId, 'transferred')
        refundOk = ok
    end
    if not refundOk then
        -- B 已扣、A 没退：不静默吞掉，写审计让运维按 cid+quest 补。
        print(('[euro] 代运退款异常 a=%s b=%s quest=%s 金额=$%.0f'):format(
            aCid, bCid, questId, depositAmount))
        logEvent(aCid, questId, 'transfer_refund_failed', nil, {
            target = bCid, amount = depositAmount,
        })
    end

    local now = os.time()
    local originX, originY = opts.fromCoords and tonumber(opts.fromCoords.x) or nil,
        opts.fromCoords and tonumber(opts.fromCoords.y) or nil
    if not originX or not originY then originX, originY = transferOrigin(tonumber(targetSource)) end
    local routeKm = QuestLogisticsCity.RouteKmFrom(originX, originY, template, currentStepId)

    -- 内存账本：manifest 跟着单走；理赔/时效从转移点重新计。
    manifest.transfer_count = (tonumber(manifest.transfer_count) or 0) + 1
    manifest.transferred_from = aCid
    manifest.transferred_to = bCid
    if type(QuestLogistics) == 'table' and type(QuestLogistics.MoveRunRecord) == 'function' then
        local ok, moved = pcall(QuestLogistics.MoveRunRecord, aCid, bCid, questId, {
            startedAt = now,
            routeKm = routeKm,
            transferCount = transferCount + 1,
            transfer_count = transferCount + 1,
            transferred = true,
            transferredFrom = aCid,
            transferredTo = bCid,
            transferredAt = now,
            transportStarted = true,
        })
        if not ok or type(moved) ~= 'table' then
            print(('[euro] 代运账本迁移失败 %s → %s quest=%s: %s'):format(
                aCid, bCid, questId, tostring(ok and 'record_missing' or moved)))
            return false, '转移失败：货单账本迁移失败'
        end
        -- 交付点以后的状态不可继承：B 从转移点重新计时/重新验收。
        moved.deliveredAt = nil
        moved.deliveryStepId = nil
        moved.acceptance = nil
        moved.settlement = nil
    end
    if type(QuestLogistics) == 'table' and type(QuestLogistics.MoveRunBinding) == 'function' then
        pcall(QuestLogistics.MoveRunBinding, aCid, bCid, questId)
    end

    -- 解析后的模板也要跟着 B 走，否则下一步仍按 A 的随机目的地/坐标判定。
    if type(QuestManager) == 'table' and type(QuestManager._resolvedTemplates) == 'table' then
        local keyA = aCid .. '_' .. questId
        local keyB = bCid .. '_' .. questId
        QuestManager._resolvedTemplates[keyB] = QuestManager._resolvedTemplates[keyA] or template
        QuestManager._resolvedTemplates[keyA] = nil
    end
    if type(QuestEntityRegistry) == 'table'
        and type(QuestEntityRegistry.TransferOwner) == 'function' then
        pcall(QuestEntityRegistry.TransferOwner, aCid, bCid, questId)
    end

    -- DB：A 的 in_progress 行结束，B 以「当前步骤」开新行（0 新表；沿用既有 DAO）。
    if type(QuestDB) == 'table' then
        if type(QuestDB.AbandonQuest) == 'function' then
            pcall(QuestDB.AbandonQuest, aCid, questId)
        end
        if type(QuestDB.CreateQuest) == 'function' then
            pcall(QuestDB.CreateQuest, bCid, questId, currentStepId)
        end
    end

    -- 缓存同步（README 口径：DB 行是唯一真相，缓存只是投影）。
    if type(QuestCache) == 'table' then
        local aQuests = type(QuestCache.GetActiveQuests) == 'function'
            and QuestCache.GetActiveQuests(aCid) or {}
        local kept = {}
        for _, quest in ipairs(aQuests or {}) do
            if type(quest) == 'table' and quest.quest_id ~= questId then
                kept[#kept + 1] = quest
            end
        end
        if type(QuestCache.SetActiveQuests) == 'function' then
            QuestCache.SetActiveQuests(aCid, kept)
        end
        local bQuests = type(QuestCache.GetActiveQuests) == 'function'
            and QuestCache.GetActiveQuests(bCid) or {}
        local merged = {}
        for _, quest in ipairs(bQuests or {}) do
            if type(quest) == 'table' and quest.quest_id ~= questId then
                merged[#merged + 1] = quest
            end
        end
        merged[#merged + 1] = {
            quest_id = questId,
            status = 'in_progress',
            current_step = currentStepId,
            progress_data = '{}',
            started_at = os.date('%Y-%m-%d %H:%M:%S'),
        }
        if type(QuestCache.SetActiveQuests) == 'function' then
            QuestCache.SetActiveQuests(bCid, merged)
        end
    end
    if type(QuestManager) == 'table' and type(QuestManager._currentSteps) == 'table' then
        QuestManager._currentSteps[aCid .. '_' .. questId] = nil
        QuestManager._currentSteps[bCid .. '_' .. questId] = currentStepId
    end

    -- 挂车归属/可见性跟着 B；PVE 单对 A 及其他玩家隐藏，B 可见。
    if trailerNetId then
        pcall(QuestLogisticsCity.MarkTrailer, bCid, questId, trailerNetId)
    end

    -- 客户端收尾：A 结束、B 接续当前步骤（复用既有事件名，0 新 net event）。
    if type(Config) == 'table' and type(Config.Quest) == 'table'
        and type(Config.Quest.Events) == 'table'
        and type(TriggerClientEvent) == 'function' then
        local events = Config.Quest.Events
        notify(sourceA, '货单已转出，押金已退回', 'primary')
        if events.QUEST_ABANDONED then
            TriggerClientEvent(events.QUEST_ABANDONED, tonumber(sourceA), { quest_id = questId })
        end
        if events.QUEST_ACCEPTED then
            TriggerClientEvent(events.QUEST_ACCEPTED, tonumber(targetSource), {
                quest_id = questId,
                title = template.title,
                description = template.description,
                steps = template.steps,
                current_step = currentStepId,
            })
        end
        -- A 的运输 HUD/损伤监控停下；B 从转移点重新开始计时与货损监控。
        TriggerClientEvent('quest:client:transportHudDeactivate', tonumber(sourceA))
        TriggerClientEvent('quest:client:entityTrackStop', tonumber(sourceA))
        TriggerClientEvent('quest:client:transportHudActivate', tonumber(targetSource), {
            questId = questId,
            timeLimitMin = tonumber(manifest.par_min) or 0,
            manifest = manifest,
        })
        TriggerClientEvent('quest:client:cargoDamageStart', tonumber(targetSource), {
            questId = questId,
            maxPenaltyPct = 100,
        })
    end
    if nodesAvailable() and type(SetTimeout) == 'function' then
        -- 放到下一拍：客户端先收到 QUEST_ACCEPTED，再挂节点。
        SetTimeout(0, function()
            local currentStep = nil
            for _, step in ipairs(template.steps or {}) do
                if step.id == currentStepId then currentStep = step; break end
            end
            if currentStep then
                QuestNodes.ExecuteNode(tonumber(targetSource), questId, currentStep.id,
                    currentStep.type, currentStep.data)
            end
        end)
    end
    notify(targetSource, ('已接手货单：%s（押金 $%.0f 已扣除）'):format(
        tostring(template.title or questId), depositAmount), 'success')

    logEvent(bCid, questId, 'transfer', currentStepId, {
        from = aCid, to = bCid, deposit = depositAmount, route_km = routeKm,
    })
    print(('[euro] 代运 %s → %s quest=%s step=%s 押金=$%.0f 里程=%.1fkm'):format(
        aCid, bCid, questId, tostring(currentStepId), depositAmount, routeKm))
    return true, ('货单已转给 %s'):format(bCid), {
        quest_id = questId,
        from = aCid,
        to = bCid,
        deposit = depositAmount,
        route_km = routeKm,
        current_step = currentStepId,
    }
end

-- ==============================================================
-- 劫货：只对可劫单开放；劫走后作废且押金不退
-- ==============================================================

--- 是否允许被劫：黑市/罚没单（consignee = police_seized）或模板显式 hijackable=true。
--- PVE 单（存量 9 条 + euro_v2_reefer 等）默认 false。
---@param template table|nil
---@param manifest table|nil
---@return boolean
function QuestLogisticsCity.IsHijackable(template, manifest)
    if type(manifest) == 'table'
        and tostring(manifest.consignee or '') == SEIZED_CONSIGNEE then
        return true
    end
    if type(template) == 'table' and template.hijackable == true then
        return true
    end
    return false
end

-- 语义别名：外部（custom-crime / 探针）用哪个名字都能问到同一个判定。
QuestLogisticsCity.CanBeHijacked = function(template, manifest)
    return QuestLogisticsCity.IsHijackable(template, manifest)
end

--- 找目标玩家手上第一张可劫货单。
---@param victimSource number
---@return string|nil questId
---@return table|nil manifest
function QuestLogisticsCity.FindHijackableQuest(victimSource)
    local Victim = resolvePlayer(tonumber(victimSource) or nil, nil)
    if not Victim or type(QuestManager) ~= 'table'
        or type(QuestManager.GetActiveQuests) ~= 'function' then
        return nil, nil
    end
    local citizenid = Victim.PlayerData and Victim.PlayerData.citizenid
    local ok, quests = pcall(QuestManager.GetActiveQuests, tonumber(victimSource))
    if not ok or type(quests) ~= 'table' then return nil, nil end
    for _, quest in ipairs(quests) do
        if type(quest) == 'table' and type(quest.quest_id) == 'string' then
            local template = QuestLogisticsCity.TemplateFor(citizenid, quest.quest_id)
            local manifest = QuestLogisticsCity.ManifestFor(citizenid, quest.quest_id)
            if QuestLogisticsCity.IsHijackable(template, manifest) then
                return quest.quest_id, manifest
            end
        end
    end
    return nil, nil
end

--- 劫货入口。由既有犯罪流程/命令调用；不新增 net event。
--- 成功 = 受害单作废（FailQuest）+ 押金没收；货单实体由任务清理线程回收。
---@param hijackerSource number
---@param victimSource number
---@param questId string
---@return boolean ok
---@return number forfeited
function QuestLogisticsCity.HijackCargo(hijackerSource, victimSource, questId)
    local Hijacker = resolvePlayer(tonumber(hijackerSource) or nil, nil)
    local Victim = resolvePlayer(tonumber(victimSource) or nil, nil)
    if not Hijacker or not Victim then return false, 0 end
    if type(questId) ~= 'string' or questId == '' then return false, 0 end

    local victimCid = Victim.PlayerData and Victim.PlayerData.citizenid
    if type(victimCid) ~= 'string' then return false, 0 end

    if type(QuestManager) == 'table' and type(QuestManager.IsQuestActive) == 'function' then
        local ok, active = pcall(QuestManager.IsQuestActive, tonumber(victimSource), questId)
        if not ok or not active then return false, 0 end
    end

    local template = QuestLogisticsCity.TemplateFor(victimCid, questId)
    local manifest = QuestLogisticsCity.ManifestFor(victimCid, questId)
    if not QuestLogisticsCity.IsHijackable(template, manifest) then
        return false, 0
    end

    -- 劫货也只在装货后、交付前成立：空车/已交付没有货可劫。
    local currentStepId = QuestLogisticsCity.CurrentStepFor(tonumber(victimSource), questId)
    local windowOk = QuestLogisticsCity.TransferWindow(template, currentStepId)
    if not windowOk then return false, 0 end

    -- 押金不退：先标 forfeit，随后 FailQuest 里的 SettleLogisticsDeposit 会看到并跳过退款。
    local forfeited = 0
    if type(ForfeitLogisticsDeposit) == 'function' then
        -- pcall 会在真实返回值前多一个 ok：`ok, _, amount`，第二个 true 不是金额。
        local called, _, amount = pcall(ForfeitLogisticsDeposit, victimCid, questId, 'cargo_hijacked')
        if called then forfeited = math.max(0, math.floor(tonumber(amount) or 0)) end
    end

    local failed = false
    if type(QuestManager) == 'table' and type(QuestManager.FailQuest) == 'function' then
        local ok, result = pcall(QuestManager.FailQuest, tonumber(victimSource), questId, 'cargo_hijacked')
        failed = ok and result == true
    end

    notify(hijackerSource, ('货已劫走：押金 $%.0f 不退还'):format(forfeited), 'success')
    notify(victimSource, '货单被劫，任务作废；押金不退', 'error')
    logEvent(victimCid, questId, 'hijack', nil, {
        hijacker = Hijacker.PlayerData and Hijacker.PlayerData.citizenid or nil,
        forfeited = forfeited,
    })
    print(('[euro] 劫货 hijacker=%s victim=%s quest=%s 押金没收=$%.0f failed=%s'):format(
        tostring(Hijacker.PlayerData and Hijacker.PlayerData.citizenid), victimCid,
        questId, forfeited, tostring(failed)))
    return failed or forfeited > 0, forfeited
end

-- ==============================================================
-- 挂车 state bag：归属 + 可劫标记（客户端 watchdog 只读表现）
-- ==============================================================

--- 给挂车实体写 state bag：questMission / questOwner / questId / questHijackable。
--- PVE 单 hijackable=false → 非任务本人的客户端会把挂车本地隐藏并锁门。
---@param citizenid string
---@param questId string
---@param netId number
---@param trailerModel string|nil
---@return boolean ok
---@return boolean hijackable
function QuestLogisticsCity.MarkTrailer(citizenid, questId, netId, trailerModel)
    local template = QuestLogisticsCity.TemplateFor(citizenid, questId)
    local manifest = QuestLogisticsCity.ManifestFor(citizenid, questId)
    local hijackable = QuestLogisticsCity.IsHijackable(template, manifest)

    local id = tonumber(netId)
    if not id or id <= 0
        or type(NetworkGetEntityFromNetworkId) ~= 'function'
        or type(DoesEntityExist) ~= 'function' then
        return false, hijackable
    end
    local entity = NetworkGetEntityFromNetworkId(id)
    if not entity or entity == 0 or not DoesEntityExist(entity) then
        return false, hijackable
    end
    if type(Entity) ~= 'function' then return false, hijackable end

    local ok = pcall(function()
        local state = Entity(entity).state
        state.questMission = true
        state.questOwner = citizenid
        state.questId = questId
        state.questHijackable = hijackable
        if type(trailerModel) == 'string' and trailerModel ~= '' then
            state.questTrailerModel = trailerModel
        end
    end)
    if ok then
        print(('[euro] 挂车归属标记 quest=%s owner=%s hijackable=%s netId=%d'):format(
            tostring(questId), tostring(citizenid), tostring(hijackable), id))
    end
    return ok, hijackable
end

--- 代运/状态变化后刷新挂车归属（按注册表里当前 quest 的 netId 重写 state bag）。
function QuestLogisticsCity.RefreshTrailerOwner(citizenid, questId)
    if type(QuestEntityRegistry) ~= 'table'
        or type(QuestEntityRegistry.GetNetId) ~= 'function' then
        return false
    end
    local ok, netId = pcall(QuestEntityRegistry.GetNetId, citizenid, questId, 'trailer')
    if not ok or not netId then return false end
    local marked, hijackable = QuestLogisticsCity.MarkTrailer(citizenid, questId, netId)
    return marked, hijackable
end

-- ==============================================================
-- 事件接线：装货完成 = 路检采样一次
-- ==============================================================

local function roadCheckFacts(source, citizenid, questId)
    local facts = { hasHazmat = hasLicense(source, 'hazmat') }
    local binding = nil
    if type(GetLogisticsBinding) == 'function' then
        local ok, value = pcall(GetLogisticsBinding, citizenid, questId)
        if ok then binding = value end
    end
    if type(binding) == 'table' then facts.vehicleClass = binding.vehicleClass end
    return facts
end

if type(AddEventHandler) == 'function' then
    AddEventHandler('quest:server:onStepCompleted', function(citizenid, questId, stepId)
        local template = QuestLogisticsCity.TemplateFor(citizenid, questId)
        if type(template) ~= 'table' or type(template.logistics_manifest) ~= 'table' then
            return
        end
        local loadStepId = QuestLogisticsCity.LoadStepId(template)
        if not loadStepId or stepId ~= loadStepId then return end

        local source = sourceFromCitizenId(citizenid)
        if not source then return end
        local manifest = QuestLogisticsCity.ManifestFor(citizenid, questId)
        if type(manifest) ~= 'table' then return end
        QuestLogisticsCity.TriggerRoadCheck(source, citizenid, questId, manifest,
            roadCheckFacts(source, citizenid, questId))
    end)

    -- 任务结束清掉该单的「已查」记录；玩家级冷却保留（跨单生效）。
    for _, eventName in ipairs({
        'quest:server:onQuestCompleted',
        'quest:server:onQuestFailed',
        'quest:server:onQuestAbandoned',
    }) do
        AddEventHandler(eventName, function(citizenid, questId)
            local book = RoadCheckBook[citizenid]
            if book and type(book.quests) == 'table' and questId then
                book.quests[questId] = nil
            end
        end)
    end
end

-- ==============================================================
-- 命令入口（0 新 net event）：真机两人配合代运 / 抢劫流程可调 export
-- ==============================================================

local function notifyCommand(source, message, kind)
    notify(source, message, kind)
    if tonumber(source) == 0 then print(('[euro] %s'):format(tostring(message))) end
end

if type(RegisterCommand) == 'function' then
    RegisterCommand('transfercargo', function(source, args)
        if tonumber(source) == 0 then
            print('[euro] 用法: transfercargo <目标serverId> [questId]')
            return
        end
        local target = tonumber(args and args[1])
        if not target then
            notifyCommand(source, '用法：/transfercargo <目标serverId> [questId]', 'error')
            return
        end
        local questId = type(args and args[2]) == 'string' and args[2] or nil
        if not questId then
            local player = resolvePlayer(tonumber(source), nil)
            local citizenid = player and player.PlayerData and player.PlayerData.citizenid
            if citizenid and type(QuestManager) == 'table'
                and type(QuestManager.GetActiveQuests) == 'function' then
                local ok, quests = pcall(QuestManager.GetActiveQuests, tonumber(source))
                for _, quest in ipairs(ok and quests or {}) do
                    local template = QuestLogisticsCity.TemplateFor(citizenid, quest.quest_id)
                    if type(template) == 'table'
                        and type(template.logistics_manifest) == 'table' then
                        questId = quest.quest_id
                        break
                    end
                end
            end
        end
        if not questId then
            notifyCommand(source, '没有可转移的货单', 'error')
            return
        end
        local ok, message = QuestLogisticsCity.TransferQuest(source, target, questId)
        notifyCommand(source, message, ok and 'success' or 'error')
    end, false)

    RegisterCommand('hijackcargo', function(source, args)
        if tonumber(source) == 0 then
            print('[euro] 用法: hijackcargo <目标serverId> [questId]')
            return
        end
        local victim = tonumber(args and args[1])
        if not victim then
            notifyCommand(source, '用法：/hijackcargo <目标serverId> [questId]', 'error')
            return
        end
        local questId = type(args and args[2]) == 'string' and args[2] or nil
        if not questId then
            questId = QuestLogisticsCity.FindHijackableQuest(victim)
        end
        if not questId then
            notifyCommand(source, '目标没有可劫的货单（PVE 货单受保护）', 'error')
            return
        end
        -- 服务端量距离：隔着地图发命令不算劫货。
        local aPed, bPed = GetPlayerPed(tonumber(source)), GetPlayerPed(victim)
        if aPed and aPed ~= 0 and bPed and bPed ~= 0 then
            local distance = #(GetEntityCoords(aPed) - GetEntityCoords(bPed))
            if distance > 10.0 then
                notifyCommand(source, ('距离太远（%.0f 米，需 10 米内）'):format(distance), 'error')
                return
            end
        end
        local ok, forfeited = QuestLogisticsCity.HijackCargo(source, victim, questId)
        if ok then
            notifyCommand(source, ('劫货成功：对方押金 $%.0f 不退'):format(forfeited), 'success')
        else
            notifyCommand(source, '劫货失败：目标货单不受保护或不在可劫窗口', 'error')
        end
    end, false)
end

-- 外部（custom-crime 等）可调的服务端导出；调用失败不阻断资源加载。
local exportCalls = {
    { 'HijackLogisticsCargo', function(hijackerSource, victimSource, questId)
        return QuestLogisticsCity.HijackCargo(hijackerSource, victimSource, questId)
    end },
    { 'TransferLogisticsQuest', function(source, targetSource, questId)
        return QuestLogisticsCity.TransferQuest(source, targetSource, questId)
    end },
}
for _, entry in ipairs(exportCalls) do
    pcall(function() exports(entry[1], entry[2]) end)
end

-- 语义别名：外部模块/探针用不同措辞时仍指向同一实现（不改变判定）。
QuestLogisticsCity.TryRoadsideCheck = QuestLogisticsCity.TriggerRoadCheck
QuestLogisticsCity.TransferCargo = QuestLogisticsCity.TransferQuest
QuestLogisticsCity.CanHijack = QuestLogisticsCity.IsHijackable
QuestLogisticsCity.OnCargoHijacked = QuestLogisticsCity.HijackCargo
QuestLogisticsCity.IsPveProtected = function(template, manifest)
    return not QuestLogisticsCity.IsHijackable(template, manifest)
end

print('[quest-logistics-city] 🚔 S6e 城市关系已加载（路检 freq=1/单 · 冷却 10min · 代运/劫货隔离）')
