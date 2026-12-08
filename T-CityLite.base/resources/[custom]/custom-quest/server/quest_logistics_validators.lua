-- quest_logistics_validators.lua — 物流货运任务自定义校验器
--
-- 为 quest_logistics.lua 中的 3 个货运任务提供步骤级校验逻辑:
--   1. validate_logistics_vehicle — 自有车绑定 / 3次机会 / 失败自动取消
--   2. validate_delivery_arrival  — 送达地点 + 绑定车辆校验
--   3. validate_rental_cleanup     — 租用车回收 / 押金退还
--
-- 依赖: qb-vehiclekeys (现有) 或 custom-vehicles (新版)
--        qb-garages / player_vehicles 表

local QBCore = exports['qb-core']:GetCoreObject()

-- ==============================================================
-- 内部状态: 玩家物流任务绑定追踪
-- ==============================================================

---@class LogisticsBinding
---@field plate string         车牌号
---@field netId number         车辆网络 ID
---@field model string         车辆模型名
---@field isRental boolean     是否为租用车辆
---@field rentalDeposit number 租车押金
---@field rentalFeePct number  租车抽成比例 (0-100)

-- [quest-logistics-binding-store] begin
-- citizenid → questId → LogisticsBinding
local PlayerBindings = {}

-- v0.7.2: 验证尝试计数 — citizenid → questId → attempts
local ValidationAttempts = {}
local MAX_VALIDATION_ATTEMPTS = 3

-- ==============================================================
-- 辅助: 验证失败处理（累加次数，满3次自动取消任务）
-- ==============================================================

local function recordValidationFailure(citizenid, questId, src)
    if not ValidationAttempts[citizenid] then
        ValidationAttempts[citizenid] = {}
    end
    local attempts = (ValidationAttempts[citizenid][questId] or 0) + 1
    ValidationAttempts[citizenid][questId] = attempts

    local remaining = MAX_VALIDATION_ATTEMPTS - attempts
    if remaining <= 0 then
        -- 3次失败 → 自动取消任务
        ValidationAttempts[citizenid][questId] = nil
        TriggerClientEvent('QBCore:Notify', src,
            '❌ 验证失败 3 次，任务已自动取消', 'error')
        QuestManager.FailQuest(src, questId, 'validation_exhausted')
    end
    return attempts, remaining
end

local function clearValidationAttempts(citizenid, questId)
    if ValidationAttempts[citizenid] then
        ValidationAttempts[citizenid][questId] = nil
    end
end

--- 获取或创建玩家绑定
local function getBinding(citizenid, questId)
    if not PlayerBindings[citizenid] then
        PlayerBindings[citizenid] = {}
    end
    return PlayerBindings[citizenid][questId]
end

local function setBinding(citizenid, questId, binding)
    if not PlayerBindings[citizenid] then
        PlayerBindings[citizenid] = {}
    end
    PlayerBindings[citizenid][questId] = binding
end

local function clearBinding(citizenid, questId)
    if PlayerBindings[citizenid] then
        PlayerBindings[citizenid][questId] = nil
    end
end
-- [quest-logistics-binding-store] end

-- ==============================================================
-- S6a: 货单 manifest（服务端事实源）+ 三层验收 + 押金账本
-- ==============================================================
-- 关键约束（#584）：
--   * 货单在 bind 步生成并挂到 quest 记录（binding + QuestCache 活动项 + quest_event_log），
--     客户端只渲染，不参与件数/品质/时限判定；
--   * 押金在 bind 步真的从银行扣（`euro-rental-deposit`），完成/失败/放弃全额退回；
--     同一 questId 只扣一次、只退一次（记录带 charged/refunded 状态）；
--   * 不新增表：manifest 与押金状态都是 citizenid → questId 的内存账本，
--     审计复用既有 quest_event_log（manifest / deposit_charge / deposit_refund）。

---@class LogisticsManifest
---@field cargo string
---@field units number
---@field weight_kg number
---@field max_weight_kg number|nil
---@field class_limits table|nil  车型 class → 载重上限（kg）
---@field hazard number
---@field temp_c number|nil
---@field quality number
---@field par_min number
---@field hard_limit_min number
---@field consignee string
---@field insured boolean|nil

QuestLogistics = QuestLogistics or {}

-- [quest-logistics-manifest-store] begin
-- citizenid → questId → LogisticsManifestRecord
local ManifestRecords = {}
-- citizenid → questId → { amount, account, charged, refunded, refundAmount, ... }
local DepositRecords = {}
-- S6c: citizenid → questId → true（接单时勾选的保险；bind 时写进 manifest.insured）
local InsuranceChoices = {}

-- v0.8a 的货物损伤记录（声明提前到货单账本旁边：结算函数要用它兜底读最新损伤）。
-- citizenid → questId → CargoDamageRecord
local CargoDamageRecords = {}

local function maskCitizenid(citizenid)
    local text = tostring(citizenid or '')
    if #text <= 4 then return '**' .. text end
    return '**' .. text:sub(-4)
end

local function clampNumber(value, lo, hi)
    local num = tonumber(value) or lo
    if num < lo then return lo end
    if num > hi then return hi end
    return num
end

local function questTemplate(citizenid, questId)
    if type(QuestManager) == 'table' and type(QuestManager._resolvedTemplates) == 'table' then
        local resolved = QuestManager._resolvedTemplates[tostring(citizenid) .. '_' .. tostring(questId)]
        if resolved then return resolved end
    end
    if type(QuestRegistry) == 'table' and type(QuestRegistry.GetTemplate) == 'function' then
        return QuestRegistry.GetTemplate(questId)
    end
    return nil
end

--- 步骤间直线距离（米）：模板既没有 manifest.par_min 也没有 logistics_ext 时用来估算。
local function routeDistanceM(template)
    if type(template) ~= 'table' or type(template.steps) ~= 'table' then return 0 end
    local points = {}
    for _, step in ipairs(template.steps) do
        local data = type(step) == 'table' and step.data or nil
        local point = data and data.destCoords or data and data.coords
        if type(point) == 'table' and tonumber(point.x) and tonumber(point.y) then
            points[#points + 1] = { x = tonumber(point.x), y = tonumber(point.y) }
        end
    end
    local distance = 0
    for index = 2, #points do
        local dx = points[index].x - points[index - 1].x
        local dy = points[index].y - points[index - 1].y
        distance = distance + math.sqrt(dx * dx + dy * dy)
    end
    return distance
end

--- 模板没写 par_min 时：优先 logistics_ext.time_limit_min，再按里程/交互时长估算。
local function deriveParMinutes(template)
    if type(template) ~= 'table' then return 0 end
    local ext = type(template.logistics_ext) == 'table' and template.logistics_ext or {}
    local explicit = tonumber(ext.time_limit_min)
    if explicit and explicit > 0 then return explicit end
    local distance = routeDistanceM(template)
    if distance <= 0 then return 0 end
    local interactSec = 0
    for _, step in ipairs(template.steps or {}) do
        local data = type(step) == 'table' and step.data or nil
        interactSec = interactSec + (tonumber(data and data.duration) or 0) / 1000
    end
    -- 与 quest_econ 的默认口径一致：直线 × 1.4 绕路 / 15 m/s + 交互 + 25s 固定开销。
    local minutes = (distance * 1.4 / 15.0 + interactSec + 25.0) / 60.0
    return math.max(1, math.ceil(minutes))
end

--- 从模板生成货单。模板写了 logistics_manifest 就用它（缺字段补默认），
--- 没写就按现有 logistics_ext / 里程推算。
---@param template table|nil
---@param questId string
---@param citizenid string|nil 传了就按接单快照写运费系数（S6d）；省略 = ×1.00
---@return LogisticsManifest
function QuestLogistics.BuildManifest(template, questId, citizenid)
    local cfg = type(template) == 'table' and type(template.logistics_manifest) == 'table'
        and template.logistics_manifest or {}
    local ext = type(template) == 'table' and type(template.logistics_ext) == 'table'
        and template.logistics_ext or {}
    -- S6c：载重上限表按货种写在 manifest 里（class → kg）；复制一份避免记录改动配置表。
    local classLimits = nil
    if type(cfg.class_limits) == 'table' then
        classLimits = {}
        for classId, limit in pairs(cfg.class_limits) do
            local key = tonumber(classId) or classId
            local value = tonumber(limit)
            if value and value > 0 then classLimits[key] = value end
        end
    end
    local par = tonumber(cfg.par_min)
    if not par or par < 0 then
        -- 只有「声明了货单」或「原本就有 logistics_ext 时限」的模板才推算时长。
        -- 航空等只借用了物流校验器的模板没有这两者：par/hard 留 0 = 时效层不启用，
        -- 否则按地面 15 m/s 推出来的几分钟会把正常航班误判成超硬上限。
        if type(template) == 'table' and type(template.logistics_manifest) == 'table' then
            par = deriveParMinutes(template)
        elseif ext.time_limit_min then
            par = deriveParMinutes(template)
        else
            par = 0
        end
    end
    par = math.max(0, par)
    local hard = tonumber(cfg.hard_limit_min)
    if not hard or hard < 0 then
        -- 12 → 20、15 → 25、18 → 30：5/3 是计划里 par/hard 的默认比例。
        hard = par > 0 and math.max(par + 1, math.ceil(par * 5 / 3)) or 0
    end
    local temp = tonumber(cfg.temp_c)
    if temp == nil then temp = tonumber(ext.temp_c) end

    -- S6d：运费系数取接单时快照（TriggerQuest 写入），bind 只负责落进 manifest。
    -- 没有快照（重启后续跑 / 探针直接 bind）时由 tiers 模块按当前 rep 补一份。
    local freight = nil
    if type(template) == 'table' and type(template.logistics_manifest) == 'table'
        and type(QuestLogisticsTiers) == 'table'
        and type(QuestLogisticsTiers.FreightFields) == 'function' then
        local ok, fields = pcall(QuestLogisticsTiers.FreightFields, citizenid, questId)
        if ok and type(fields) == 'table' then freight = fields end
    end

    return {
        cargo = cfg.cargo or ext.cargo or tostring(questId),
        units = math.max(0, math.floor(tonumber(cfg.units) or 1)),
        weight_kg = math.max(0, tonumber(cfg.weight_kg) or 0),
        max_weight_kg = math.max(0, tonumber(cfg.max_weight_kg) or 0),
        class_limits = classLimits,
        hazard = math.max(0, math.floor(tonumber(cfg.hazard) or 0)),
        temp_c = temp,
        quality = clampNumber(cfg.quality or 100, 0, 100),
        par_min = par,
        hard_limit_min = math.max(par, hard),
        consignee = cfg.consignee or 'market',
        insured = cfg.insured == true,
        freight_multiplier = freight and tonumber(freight.multiplier) or 1.0,
        freight_tier = freight and freight.tier or nil,
        freight_tier_label = freight and freight.tier_label or nil,
        freight_rep = freight and freight.rep or nil,
    }
end

--- 车型载重上限（kg）：先按实际绑定的车型 class 查 manifest.class_limits；
--- 未登记的 class 取表内最大值（不拿未知车型开刀），最后回退 manifest.max_weight_kg。
---@param manifest table|nil
---@param vehicleClass number|string|nil
---@return number
function QuestLogistics.WeightLimitFor(manifest, vehicleClass)
    manifest = type(manifest) == 'table' and manifest or {}
    local limits = type(manifest.class_limits) == 'table' and manifest.class_limits or nil
    local classId = tonumber(vehicleClass)
    if limits and classId then
        local exact = tonumber(limits[classId])
        if exact and exact > 0 then return exact end
    end
    if limits then
        local maxLimit = 0
        for _, value in pairs(limits) do
            local num = tonumber(value) or 0
            if num > maxLimit then maxLimit = num end
        end
        if maxLimit > 0 then return maxLimit end
    end
    return math.max(0, tonumber(manifest.max_weight_kg) or 0)
end

--- 路线公里数（服务端估算）：直线距离 × 1.4 绕路系数，与 par_min 推算/quest_econ 同口径。
--- bind 时地址池已解析，所以随机目的地的距离也能算进来。
---@param template table|nil
---@return number
function QuestLogistics.EstimateRouteKm(template)
    local meters = routeDistanceM(template)
    if meters <= 0 then return 0 end
    return meters * 1.4 / 1000.0
end

--- S6c：接单时的保险勾选（内存态，真正落点是 bind 生成的 manifest.insured）。
---@param citizenid string
---@param questId string
---@param insured boolean
---@return boolean
function SetLogisticsInsurance(citizenid, questId, insured)
    if type(citizenid) ~= 'string' or citizenid == ''
        or type(questId) ~= 'string' or questId == '' then
        return false
    end
    InsuranceChoices[citizenid] = InsuranceChoices[citizenid] or {}
    InsuranceChoices[citizenid][questId] = insured == true or nil
    return true
end

---@param citizenid string
---@param questId string
---@return boolean
function GetLogisticsInsurance(citizenid, questId)
    local row = InsuranceChoices[citizenid]
    return row ~= nil and row[questId] == true
end

local function getManifestRecord(citizenid, questId)
    return ManifestRecords[citizenid] and ManifestRecords[citizenid][questId] or nil
end

local function setManifestRecord(citizenid, questId, record)
    ManifestRecords[citizenid] = ManifestRecords[citizenid] or {}
    ManifestRecords[citizenid][questId] = record
end

--- 货单也挂一份到 quest 记录（活动任务缓存项）并写审计；客户端只读。
local function publishManifestToQuestRecord(citizenid, questId, manifest)
    if type(QuestCache) == 'table' and type(QuestCache.GetActiveQuests) == 'function' then
        local quests = QuestCache.GetActiveQuests(citizenid)
        if type(quests) == 'table' then
            for _, quest in ipairs(quests) do
                if type(quest) == 'table' and quest.quest_id == questId then
                    quest.manifest = manifest
                    quest.logistics_manifest = manifest
                    break
                end
            end
        end
    end
    if type(QuestDB) == 'table' and type(QuestDB.LogEvent) == 'function' then
        pcall(QuestDB.LogEvent, citizenid, questId, 'manifest', nil, manifest)
    end
end

local function getDepositRecord(citizenid, questId)
    return DepositRecords[citizenid] and DepositRecords[citizenid][questId] or nil
end

local function setDepositRecord(citizenid, questId, record)
    DepositRecords[citizenid] = DepositRecords[citizenid] or {}
    DepositRecords[citizenid][questId] = record
end

local function findPlayer(source, citizenid)
    if type(QBCore) ~= 'table' or type(QBCore.Functions) ~= 'table' then return nil end
    if source then
        local ok, Player = pcall(QBCore.Functions.GetPlayer, source)
        if ok and Player then return Player end
    end
    if citizenid then
        -- 本 build 的 Functions 是可调用表：只判 nil + pcall，不用 type(...) == 'function'。
        local lookup = QBCore.Functions.GetPlayerByCitizenId
        if lookup ~= nil then
            local ok, Player = pcall(lookup, citizenid)
            if ok and Player then return Player end
        end
    end
    return nil
end

--- S6e：city 模块复用同一份玩家查找（不再复制第 4 份 findPlayer）。
function QuestLogistics.FindPlayer(source, citizenid)
    return findPlayer(source, citizenid)
end

--- 调 Player.Functions.*：本 build 的 Functions 可能是可调用表，只判 nil + pcall。
local function callMoney(Player, method, ...)
    if type(Player) ~= 'table' or Player.Functions == nil then return false, 'no_player' end
    local ok, result = pcall(Player.Functions[method], ...)
    if not ok then return false, tostring(result) end
    return result == true, result
end

--- 扣押金（银行）。幂等：同一 questId 已 charged 且未 refunded 时不再扣。
---@return boolean ok
---@return number shortfall
---@return string|nil reason
local function chargeDeposit(citizenid, questId, amount, Player)
    local value = math.max(0, math.floor(tonumber(amount) or 0))
    if value <= 0 then
        local existingZero = getDepositRecord(citizenid, questId)
        if existingZero and existingZero.refunded then
            setDepositRecord(citizenid, questId, nil)
        end
        return true, 0, nil
    end
    local existing = getDepositRecord(citizenid, questId)
    if existing and existing.charged and not existing.refunded then
        -- 同一趟重复校验/重进判定点：沿用已扣押金，绝不重复扣。
        return true, 0, nil
    end
    Player = Player or findPlayer(nil, citizenid)
    if not Player or type(Player.PlayerData) ~= 'table' then
        return false, value, 'no_player'
    end
    local bank = tonumber(Player.PlayerData.money and Player.PlayerData.money.bank) or 0
    local shortfall = math.max(0, value - bank)
    if shortfall > 0 then
        -- 押金不足：拒绝接单，给出差额；此时不写绑定、不扣钱。
        return false, shortfall, 'deposit_missing'
    end
    local ok = callMoney(Player, 'RemoveMoney', 'bank', value, 'euro-rental-deposit')
    if not ok then
        local bankNow = tonumber(Player.PlayerData.money and Player.PlayerData.money.bank) or 0
        return false, math.max(1, value - bankNow), 'deposit_missing'
    end
    setDepositRecord(citizenid, questId, {
        amount = value,
        account = 'bank',
        charged = true,
        refunded = false,
        chargedAt = os.time(),
        reason = 'euro-rental-deposit',
    })
    if type(QuestDB) == 'table' and type(QuestDB.LogEvent) == 'function' then
        pcall(QuestDB.LogEvent, citizenid, questId, 'deposit_charge', nil, {
            amount = value, account = 'bank', reason = 'euro-rental-deposit',
        })
    end
    print(('[euro] 押金收取 cid=%s quest=%s 金额=$%.0f 银行余额=$%.0f'):format(
        maskCitizenid(citizenid), tostring(questId), value,
        tonumber(Player.PlayerData.money and Player.PlayerData.money.bank) or 0))
    return true, 0, nil
end

--- 退押金（银行）。幂等：同一 questId 只退一次；未扣过则直接返回。
--- 完成/失败/放弃都退全额（#584 的既有口径）。
---@param citizenid string
---@param questId string
---@param reason string
---@return boolean ok
---@return number refunded
function SettleLogisticsDeposit(citizenid, questId, reason)
    local record = getDepositRecord(citizenid, questId)
    if not record or not record.charged then return true, 0 end
    if record.refunded then return true, 0 end

    -- S6e 劫货：押金已被 ForfeitLogisticsDeposit 标成没收，FailQuest 的终结算路
    -- 仍会调到这里 —— 必须退 0，且写审计说明是「没收」而不是「已退」。
    if record.forfeited then
        record.refunded = true
        record.refundedAt = os.time()
        record.refundReason = tostring(reason or 'forfeited')
        record.refundAmount = 0
        if type(QuestDB) == 'table' and type(QuestDB.LogEvent) == 'function' then
            pcall(QuestDB.LogEvent, citizenid, questId, 'deposit_refund', nil, {
                amount = 0, forfeited = true,
                reason = tostring(record.forfeitReason or reason or 'forfeit'),
            })
        end
        print(('[euro] 押金不退（已没收）cid=%s quest=%s 原因=%s'):format(
            maskCitizenid(citizenid), tostring(questId),
            tostring(record.forfeitReason or reason or 'forfeit')))
        return true, 0
    end

    local amount = math.max(0, math.floor(tonumber(record.amount) or 0))
    record.refunded = true
    record.refundedAt = os.time()
    record.refundReason = tostring(reason or 'terminal')
    record.refundAmount = amount

    if amount > 0 then
        local Player = findPlayer(nil, citizenid)
        local ok = Player ~= nil
            and callMoney(Player, 'AddMoney', 'bank', amount, 'euro-rental-deposit-refund')
        if not ok then
            -- 退不了（玩家不在线/入账被拒）：保持 refunded=true，避免重复退；
            -- 扣款与退款都写了审计，运维可按 cid+quest 人工补。
            record.refundFailed = true
            print(('[euro] 押金退回失败 cid=%s quest=%s 金额=$%.0f 原因=%s'):format(
                maskCitizenid(citizenid), tostring(questId), amount, tostring(reason)))
        else
            print(('[euro] 押金退回 cid=%s quest=%s 金额=$%.0f 原因=%s'):format(
                maskCitizenid(citizenid), tostring(questId), amount, tostring(reason)))
            local src = Player.PlayerData and Player.PlayerData.source
            if src then
                TriggerClientEvent('QBCore:Notify', src,
                    ('押金已退：$%s'):format(('%.0f'):format(amount)), 'success')
            end
        end
    end

    if type(QuestDB) == 'table' and type(QuestDB.LogEvent) == 'function' then
        pcall(QuestDB.LogEvent, citizenid, questId, 'deposit_refund', nil, {
            amount = amount, reason = tostring(reason or 'terminal'),
            failed = record.refundFailed == true,
        })
    end
    return true, amount
end

--- S6e 劫货：押金没收（不退）。标 forfeit 后，后续 SettleLogisticsDeposit 不会再退钱。
--- 幂等：重复调用返回当前状态，不重复写审计。
---@param citizenid string
---@param questId string
---@param reason string|nil
---@return boolean ok
---@return number forfeited
function ForfeitLogisticsDeposit(citizenid, questId, reason)
    local record = getDepositRecord(citizenid, questId)
    if not record or not record.charged or record.refunded then return false, 0 end
    if record.forfeited then
        return true, math.max(0, math.floor(tonumber(record.amount) or 0))
    end
    record.forfeited = true
    record.forfeitedAt = os.time()
    record.forfeitReason = tostring(reason or 'forfeit')
    local amount = math.max(0, math.floor(tonumber(record.amount) or 0))
    if type(QuestDB) == 'table' and type(QuestDB.LogEvent) == 'function' then
        pcall(QuestDB.LogEvent, citizenid, questId, 'deposit_forfeit', nil, {
            amount = amount, reason = record.forfeitReason,
        })
    end
    print(('[euro] 押金没收 cid=%s quest=%s 金额=$%.0f 原因=%s'):format(
        maskCitizenid(citizenid), tostring(questId), amount, record.forfeitReason))
    return true, amount
end

--- S6e 代运：从 B 的银行扣押金（复用 bind 步的同一套幂等账本）。
---@param citizenid string
---@param questId string
---@param amount number
---@param Player table|nil
---@return boolean ok
---@return number shortfall
---@return string|nil reason
function ChargeLogisticsDeposit(citizenid, questId, amount, Player)
    return chargeDeposit(citizenid, questId, amount, Player)
end

--- S6e 代运：与服务端账本同名的只读入口（探针/其它模块读当前 run 记录）。
---@param citizenid string
---@param questId string
---@return table|nil
function GetLogisticsRecord(citizenid, questId)
    return getManifestRecord(citizenid, questId)
end

function QuestLogistics.GetRunRecord(citizenid, questId)
    return getManifestRecord(citizenid, questId)
end

--- S6e 代运：把货单记录从 A 移到 B，并应用转移补丁（计时/里程/次数）。
--- 只动内存账本；审计/DB 由调用方负责。
---@param fromCitizenid string
---@param toCitizenid string
---@param questId string
---@param patch table|nil
---@return table|nil record
function QuestLogistics.MoveRunRecord(fromCitizenid, toCitizenid, questId, patch)
    local record = getManifestRecord(fromCitizenid, questId)
    if not record then return nil end
    if type(patch) == 'table' then
        for key, value in pairs(patch) do record[key] = value end
    end
    ManifestRecords[fromCitizenid][questId] = nil
    setManifestRecord(toCitizenid, questId, record)

    -- 货损累计跟着货走（B 接手的是同一车货，不能在这里清零）。
    local damageRow = CargoDamageRecords[fromCitizenid]
        and CargoDamageRecords[fromCitizenid][questId]
    if damageRow then
        CargoDamageRecords[toCitizenid] = CargoDamageRecords[toCitizenid] or {}
        CargoDamageRecords[toCitizenid][questId] = damageRow
        CargoDamageRecords[fromCitizenid][questId] = nil
    end
    InsuranceChoices[fromCitizenid] = InsuranceChoices[fromCitizenid] or {}
    InsuranceChoices[fromCitizenid][questId] = nil
    return record
end

--- S6e 代运：载具绑定（车牌/netId/车型/租车费率）跟着单走。
---@param fromCitizenid string
---@param toCitizenid string
---@param questId string
---@param patch table|nil
---@return table|nil binding
function QuestLogistics.MoveRunBinding(fromCitizenid, toCitizenid, questId, patch)
    local binding = getBinding(fromCitizenid, questId)
    if binding then
        if type(patch) == 'table' then
            for key, value in pairs(patch) do binding[key] = value end
        end
        setBinding(toCitizenid, questId, binding)
        clearBinding(fromCitizenid, questId)
    end
    clearValidationAttempts(fromCitizenid, questId)
    clearValidationAttempts(toCitizenid, questId)
    return binding
end

--- 任务终结后清掉货单/押金账本（审计已在收取/退回时落库）。
function ClearLogisticsManifest(citizenid, questId)
    if ManifestRecords[citizenid] then ManifestRecords[citizenid][questId] = nil end
    if DepositRecords[citizenid] then DepositRecords[citizenid][questId] = nil end
    if InsuranceChoices[citizenid] then InsuranceChoices[citizenid][questId] = nil end
    -- S6d：接单时的运费系数快照随货单一起清，下一趟重新按当时的 rep 快照。
    if type(QuestLogisticsTiers) == 'table'
        and type(QuestLogisticsTiers.ClearSnapshot) == 'function' then
        pcall(QuestLogisticsTiers.ClearSnapshot, citizenid, questId)
    end
end
-- [quest-logistics-manifest-store] end

-- ==============================================================
-- S6a: 三层验收（纯计算，探针直接断言）
-- ==============================================================

--- 货损+超时合计封顶 40%：只加扣减行，正常完成至少拿到 60% 运费（#584）。
local MAX_CARGO_TIME_DEDUCTION = 0.40

--- S6c 超载罚款：每超 1,000 kg 每公里 $3（按比例折算，最后取整到美元）。
local OVERLOAD_FINE_PER_TONNE_KM = 3
local OVERLOAD_FINE_TONNE_KG = 1000

--- 纯计算：货单 + 服务端事实 → 验收结论。
--- `facts.deliveredUnits` 必须由服务端自己算（挂车实体/注册表），绝不从客户端读。
---@param manifest table
---@param facts table { deliveredUnits, damagePct, elapsedMin }
---@return table
function QuestLogistics.ComputeAcceptance(manifest, facts)
    manifest = type(manifest) == 'table' and manifest or {}
    facts = type(facts) == 'table' and facts or {}

    local units = math.max(0, math.floor(tonumber(manifest.units) or 0))
    local delivered = math.floor(tonumber(facts.deliveredUnits) or 0)
    if delivered < 0 then delivered = 0 end
    if delivered > units then delivered = units end
    local unitsRatio = units > 0 and ((units - delivered) / units) or 0

    local baseQuality = clampNumber(manifest.quality or 100, 0, 100)
    local damagePct = clampNumber(facts.damagePct or 0, 0, 100)
    local quality = math.max(0, baseQuality - damagePct)

    local rejected = nil
    if quality < 30 then rejected = 'cargo_rejected' end

    local cargoRatio = 0
    if quality < 60 then cargoRatio = (60 - quality) / 60 end

    local par = math.max(0, tonumber(manifest.par_min) or 0)
    local hard = math.max(0, tonumber(manifest.hard_limit_min) or 0)
    local elapsedMin = math.max(0, tonumber(facts.elapsedMin) or 0)
    local overMin = 0
    local timeRatio = 0
    if par > 0 and elapsedMin > par then
        overMin = elapsedMin - par
        timeRatio = 0.02 * overMin
        if hard > 0 and elapsedMin > hard then
            rejected = rejected or 'delivery_overdue'
        end
    end

    -- 货损 + 超时合计封顶 40%；缺件按比例单独计。叠加后总扣减不超过 100%。
    local cargoTime = cargoRatio + timeRatio
    if cargoTime > MAX_CARGO_TIME_DEDUCTION then
        local scale = MAX_CARGO_TIME_DEDUCTION / cargoTime
        cargoRatio = cargoRatio * scale
        timeRatio = timeRatio * scale
    end
    local totalRatio = unitsRatio + cargoRatio + timeRatio
    if totalRatio > 1 then
        local scale = 1 / totalRatio
        unitsRatio = unitsRatio * scale
        cargoRatio = cargoRatio * scale
        timeRatio = timeRatio * scale
    end

    -- S6c 超载：服务端按绑定车型的载重上限与本次路线公里数计罚。
    -- distanceKm 由 bind 时用地址池解析后的模板估算（见 EstimateRouteKm）。
    local weightKg = math.max(0, tonumber(manifest.weight_kg) or 0)
    local vehicleClass = tonumber(facts.vehicleClass)
    local limitKg = QuestLogistics.WeightLimitFor(manifest, vehicleClass)
    local distanceKm = math.max(0, tonumber(facts.distanceKm) or 0)
    local overloadKg = 0
    local overloadTonnes = 0
    local overloadFine = 0
    if limitKg > 0 and weightKg > limitKg then
        overloadKg = weightKg - limitKg
        if distanceKm > 0 then
            overloadTonnes = overloadKg / OVERLOAD_FINE_TONNE_KG
            overloadFine = math.floor(
                overloadTonnes * distanceKm * OVERLOAD_FINE_PER_TONNE_KM + 0.5)
        end
    end

    return {
        units = units,
        deliveredUnits = delivered,
        missingUnits = units - delivered,
        unitsRatio = unitsRatio,
        damagePct = damagePct,
        quality = quality,
        cargoRatio = cargoRatio,
        elapsedMin = elapsedMin,
        parMin = par,
        hardLimitMin = hard,
        overMin = overMin,
        timeRatio = timeRatio,
        totalRatio = unitsRatio + cargoRatio + timeRatio,
        rejected = rejected,
        weightKg = weightKg,
        maxWeightKg = limitKg,
        overloadKg = overloadKg,
        overloadTonnes = overloadTonnes,
        distanceKm = distanceKm,
        overloadFine = overloadFine,
    }
end

--- S6c 保费：运费的 8%；货损扣减（缺件 + 品质）减半。
local INSURANCE_PREMIUM_RATE = 0.08

--- 扣减合计不得超过运费：按「货损 → 超时 → 超载罚款 → 保险费」顺序吸收溢出，
--- 保证净额不为负且账单行加总与净额一致。
local function clampDeductions(base, units, cargo, time, overload, insurance)
    local total = units + cargo + time + overload + insurance
    if total <= base then
        return units, cargo, time, overload, insurance
    end
    local overflow = total - base
    local function absorb(value)
        local take = math.min(value, overflow)
        overflow = overflow - take
        return value - take
    end
    units = absorb(units)
    cargo = absorb(cargo)
    time = absorb(time)
    overload = absorb(overload)
    insurance = absorb(insurance)
    return units, cargo, time, overload, insurance
end

--- 纯计算：验收比例 → 金额账单（整数美元；行与 [euro] 结算日志一一对应）。
---@param acceptance table
---@param baseAmount number
---@param deposit table|nil { charge, refund }
---@param extras table|nil { insured = boolean, overloadFine = number }
---@return table
function QuestLogistics.ComputeSettlement(acceptance, baseAmount, deposit, extras)
    acceptance = type(acceptance) == 'table' and acceptance or {}
    extras = type(extras) == 'table' and extras or {}
    local base = math.max(0, math.floor(tonumber(baseAmount) or 0))
    local function amountOf(ratio)
        local value = math.floor(base * (tonumber(ratio) or 0) + 0.5)
        if value < 0 then return 0 end
        return value
    end

    local insured = extras.insured == true
    local unitsDeduction = amountOf(acceptance.unitsRatio)
    local cargoDeduction = amountOf(acceptance.cargoRatio)
    local timeDeduction = amountOf(acceptance.timeRatio)
    -- 保险：货损扣减（缺件 + 品质）减半；保费按运费 8% 单独扣。
    if insured then
        unitsDeduction = math.floor(unitsDeduction / 2 + 0.5)
        cargoDeduction = math.floor(cargoDeduction / 2 + 0.5)
    end
    -- 超载罚款默认取验收层算好的值（acceptance.overloadFine）；调用方显式传值则以调用方为准。
    local overloadFine = extras.overloadFine
    if overloadFine == nil then overloadFine = acceptance.overloadFine end
    overloadFine = math.max(0, math.floor(tonumber(overloadFine) or 0))
    local insurancePremium = insured
        and math.floor(base * INSURANCE_PREMIUM_RATE + 0.5) or 0

    local charge, refund = 0, 0
    if type(deposit) == 'table' then
        charge = math.max(0, math.floor(tonumber(deposit.charge) or 0))
        refund = math.max(0, math.floor(tonumber(deposit.refund) or 0))
    end

    local rejection = acceptance.rejected
    if rejection then
        -- 拒收：运费全扣，押金仍按记录退（押金不参与运费净额）；
        -- 运费为 0 时超载罚款与保费也没有可扣的基数。
        unitsDeduction, cargoDeduction, timeDeduction = base, 0, 0
        overloadFine, insurancePremium = 0, 0
    end

    unitsDeduction, cargoDeduction, timeDeduction, overloadFine, insurancePremium =
        clampDeductions(base, unitsDeduction, cargoDeduction, timeDeduction,
            overloadFine, insurancePremium)

    local damageDeduction = unitsDeduction + cargoDeduction
    local finalAmount = rejection and 0
        or math.max(0, base - damageDeduction - timeDeduction
            - overloadFine - insurancePremium)

    return {
        baseAmount = base,
        unitsDeduction = unitsDeduction,
        cargoDeduction = cargoDeduction,
        damageDeduction = damageDeduction,
        timeDeduction = timeDeduction,
        overloadFine = overloadFine,
        overloadKg = math.max(0, math.floor(tonumber(acceptance.overloadKg) or 0)),
        overloadTonnes = math.max(0, math.floor(tonumber(acceptance.overloadTonnes) or 0)),
        insurancePremium = insurancePremium,
        insured = insured,
        depositCharge = charge,
        depositRefund = refund,
        finalAmount = finalAmount,
        rejected = rejection,
        acceptance = acceptance,
    }
end

local function moneyOrNone(value)
    local amount = math.floor(tonumber(value) or 0)
    if amount <= 0 then return 'none' end
    return ('$%.0f'):format(amount)
end

--- 结算日志字段（#551 口径）：账单行与这里一一对应；金额 %.0f，未触发写 none。
--- S6c 增加「超载罚款 / 保险费」两行；S6d 增加货运档位与运费系数（×1.00–1.15）。
---@param settlement table
---@return string
function QuestLogistics.SettlementFields(settlement)
    settlement = type(settlement) == 'table' and settlement or {}
    return ('运费=$%.0f 档位=%s 系数=×%.2f 货损扣减=%s 超时扣减=%s 超载罚款=%s 保险费=%s '
        .. '押金扣除=%s 押金退回=%s 净=$%.0f'):format(
        math.floor(tonumber(settlement.baseAmount) or 0),
        settlement.freightTierLabel or settlement.freightTier or 'none',
        tonumber(settlement.freightMultiplier) or 1.0,
        moneyOrNone(settlement.damageDeduction),
        moneyOrNone(settlement.timeDeduction),
        moneyOrNone(settlement.overloadFine),
        moneyOrNone(settlement.insurancePremium),
        moneyOrNone(settlement.depositCharge),
        moneyOrNone(settlement.depositRefund),
        math.floor(tonumber(settlement.finalAmount) or 0))
end

--- 没有交付步验收记录时的兜底：按服务端已知事实（缺省满件、损伤累计）算。
local function acceptanceFor(citizenid, questId, record)
    if type(record.acceptance) == 'table' then return record.acceptance end
    local manifest = record.manifest or {}
    local deliveredUnits = record.deliveredUnits
    if deliveredUnits == nil then deliveredUnits = tonumber(manifest.units) or 0 end
    local damagePct = record.damagePct or 0
    local latest = CargoDamageRecords[citizenid] and CargoDamageRecords[citizenid][questId]
    if latest and (tonumber(latest.damagePct) or 0) > damagePct then
        damagePct = tonumber(latest.damagePct) or damagePct
    end
    local elapsedMin = 0
    if record.deliveredAt and record.startedAt then
        elapsedMin = math.max(0, (record.deliveredAt - record.startedAt) / 60)
    end
    return QuestLogistics.ComputeAcceptance(manifest, {
        deliveredUnits = deliveredUnits,
        damagePct = damagePct,
        elapsedMin = elapsedMin,
        -- S6c：超载按 bind 时记录的车型与路线公里数判定。
        distanceKm = record.routeKm,
        vehicleClass = record.vehicleClass,
    })
end

--- 由奖励分发器调用：用真实随机运费算最终扣减，并记住这次结算供账单读取。
---@param citizenid string
---@param questId string
---@param baseAmount number
---@return table|nil settlement
function BuildLogisticsSettlement(citizenid, questId, baseAmount)
    local record = getManifestRecord(citizenid, questId)
    if not record or type(record.manifest) ~= 'table' then return nil end
    -- 未声明货单/物流时限的模板（航空等）不进入三层验收，仍走原奖励路径。
    if record.enforced == false then return nil end

    local acceptance = acceptanceFor(citizenid, questId, record)
    record.acceptance = acceptance

    -- S6d：运费系数在**接单时**快照并写进 manifest，这里只读 manifest。
    -- 绝不按实时 rep 重算：接单后升档/掉档不能让这一趟的账单漂移。
    local multiplier = tonumber(record.manifest.freight_multiplier) or 1.0
    if multiplier < 0 then multiplier = 0 end
    local rawBase = math.max(0, math.floor(tonumber(baseAmount) or 0))
    local freightBase = math.floor(rawBase * multiplier + 0.5)

    -- S6b：交付去向影响结算基数（police_seized 拿黑市价）。仓单/供给注入已在
    -- 交付步由 QuestLogisticsCargo.SettleDelivery 完成，这里只算钱。
    local outletBase = freightBase
    local outlet = record.manifest.consignee or 'market'
    if type(QuestLogisticsCargo) == 'table'
        and type(QuestLogisticsCargo.OutletBaseAmount) == 'function' then
        local ok, value = pcall(QuestLogisticsCargo.OutletBaseAmount, record.manifest, freightBase)
        if ok and tonumber(value) then outletBase = math.max(0, math.floor(value)) end
        if type(QuestLogisticsCargo.ConsigneeOf) == 'function' then
            local okName, name = pcall(QuestLogisticsCargo.ConsigneeOf, record.manifest)
            if okName and type(name) == 'string' then outlet = name end
        end
    end

    local deposit = getDepositRecord(citizenid, questId)
    local settled = QuestLogistics.ComputeSettlement(acceptance, outletBase, {
        charge = deposit and deposit.charged and deposit.amount or 0,
        refund = deposit and deposit.refunded and deposit.refundAmount or 0,
    }, {
        -- S6c：保险选择在 bind 时写进 manifest；超载罚款由验收层按路线算好。
        insured = record.manifest.insured == true,
        overloadFine = acceptance.overloadFine,
    })
    settled.manifest = record.manifest
    settled.questId = questId
    settled.citizenid = citizenid
    settled.outlet = outlet
    settled.marketBaseAmount = outletBase
    -- S6d：账单/日志要能看出这趟按哪一档计算；blackMarketBonus 只算去向溢价。
    settled.rawBaseAmount = rawBase
    settled.freightMultiplier = multiplier
    settled.freightTier = record.manifest.freight_tier
    settled.freightTierLabel = record.manifest.freight_tier_label
    settled.blackMarketBonus = math.max(0, outletBase - freightBase)

    local detail = {}
    if acceptance.missingUnits and acceptance.missingUnits > 0 then
        detail[#detail + 1] = ('缺件 %d/%d'):format(acceptance.missingUnits, acceptance.units)
    end
    if acceptance.quality < 60 then
        detail[#detail + 1] = ('品质 %d'):format(math.floor(acceptance.quality))
    end
    if #detail > 0 then settled.damageDetail = table.concat(detail, '，') end
    if acceptance.overMin and acceptance.overMin > 0 then
        settled.timeDetail = ('超 par %.1f 分钟'):format(acceptance.overMin)
    end
    if (settled.overloadFine or 0) > 0 then
        settled.overloadDetail = ('超载 %.0f kg / %.1f km'):format(
            math.floor(tonumber(acceptance.overloadKg) or 0),
            tonumber(acceptance.distanceKm) or 0)
    end
    if (settled.insurancePremium or 0) > 0 then
        settled.insuranceDetail = '运费 8%'
    end
    if (settled.freightMultiplier or 1.0) ~= 1.0 then
        settled.freightDetail = ('%s档 ×%.2f'):format(
            record.manifest.freight_tier_label or record.manifest.freight_tier or '货运',
            settled.freightMultiplier)
    end

    record.settlement = settled
    print(('[euro] 结算 cid=%s quest=%s %s'):format(
        maskCitizenid(citizenid), tostring(questId), QuestLogistics.SettlementFields(settled)))
    return settled
end

--- 读已算好的结算（账单用；不重新计算，保证账单与奖励是同一份数字）。
function GetLogisticsSettlement(citizenid, questId)
    local record = getManifestRecord(citizenid, questId)
    return record and record.settlement or nil
end

function GetLogisticsManifest(citizenid, questId)
    local record = getManifestRecord(citizenid, questId)
    return record and record.manifest or nil
end

--- 已记录的交付验收（交付步写入；探针/账单只读）。
function GetLogisticsAcceptance(citizenid, questId)
    local record = getManifestRecord(citizenid, questId)
    return record and record.acceptance or nil
end

--- 押金账本（探针断言扣/退状态；运维排查用）。
function GetLogisticsDeposit(citizenid, questId)
    return getDepositRecord(citizenid, questId)
end

--- 交付步记下的 deliveredAt；归还步不许写（S6a 时效口径）。
function GetLogisticsDeliveryTime(citizenid, questId)
    local record = getManifestRecord(citizenid, questId)
    return record and record.deliveredAt or nil
end

-- ==============================================================
-- 辅助函数: 安全获取玩家当前车辆信息
-- ==============================================================

--- 获取玩家当前驾驶的车辆信息
--- v0.7.2: 使用客户端传来的 vehicleNetId（GetVehiclePedIsIn 服务端不可用）
---@param src number
---@param vehicleNetId number|nil 客户端上传的车辆网络ID
---@return table|nil { plate, netId, model, class }
local function getPlayerVehicle(src, vehicleNetId)
    local veh = nil
    if vehicleNetId then
        veh = NetworkGetEntityFromNetworkId(vehicleNetId)
    end
    if not veh or veh == 0 then
        local ped = GetPlayerPed(src)
        if ped and ped ~= 0 then
            veh = GetVehiclePedIsIn(ped, false)
        end
    end
    if not veh or veh == 0 then return nil end

    local plate = 'UNKNOWN'
    if GetVehicleNumberPlateText then
        plate = tostring(GetVehicleNumberPlateText(veh)):gsub('^%s+', ''):gsub('%s+$', '')
    end

    local netId = 0
    if NetworkGetNetworkIdFromEntity then
        netId = NetworkGetNetworkIdFromEntity(veh) or 0
    end

    local model = 0
    if GetEntityModel then
        model = GetEntityModel(veh) or 0
    end

    local vehClass = 0
    if GetVehicleClass then
        vehClass = GetVehicleClass(veh) or 0
    end

    return { plate = plate, netId = netId, model = model, class = vehClass }
end

--- 检查玩家是否拥有指定车牌的载具（优先内存 KeyManager，回退 DB）
local function playerOwnsVehicle(citizenid, plate)
    if KeyManager and KeyManager.GetOwner then
        local owner = KeyManager.GetOwner(plate)
        if owner == citizenid then return true end
    end
    if not MySQL then return false end
    local owned = false
    local p = promise.new()
    MySQL.query('SELECT plate FROM player_vehicles WHERE citizenid = ? AND plate = ?', {
        citizenid, plate
    }, function(result)
        owned = result and #result > 0
        p:resolve(owned)
    end)
    Citizen.Await(p)
    return owned
end

-- ==============================================================
-- 校验器 1: validate_logistics_vehicle (含3次机会)
-- ==============================================================

local function validate_logistics_vehicle(src, stepData, questData)
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return false, 'Player not found' end

    local citizenid = Player.PlayerData.citizenid
    local questId = questData.questId

    -- 1. 检查玩家是否在车内
    local vehicleNetId = questData.vehicleNetId
    local vehInfo = getPlayerVehicle(src, vehicleNetId)
    if not vehInfo then
        local attempts, remaining = recordValidationFailure(citizenid, questId, src)
        if remaining >= 0 then
            return false, ('你必须坐进一辆载具中（剩余 %d/%d 次）'):format(remaining, MAX_VALIDATION_ATTEMPTS)
        end
        return false, '验证机会已用完'
    end

    -- 2. 检查载具类别
    local allowedClasses = stepData.allowed_classes or {}
    if #allowedClasses > 0 and vehInfo.class > 0 then
        local classOk = false
        for _, c in ipairs(allowedClasses) do
            if vehInfo.class == c then classOk = true; break end
        end
        if not classOk then
            local attempts, remaining = recordValidationFailure(citizenid, questId, src)
            if remaining >= 0 then
                return false, ('载具类型不符（剩余 %d/%d 次）'):format(remaining, MAX_VALIDATION_ATTEMPTS)
            end
            return false, '验证机会已用完'
        end
    end

    -- 3. 验证通过 → 清除尝试计数 + 真扣押金 + 生成货单 + 记录绑定
    clearValidationAttempts(citizenid, questId)
    local isOwned = playerOwnsVehicle(citizenid, vehInfo.plate)
    local rentalFeePct = tonumber(stepData.rental_fee_percent) or 20
    local rentalDeposit = tonumber(stepData.rental_deposit) or 0
    rentalDeposit = isOwned and 0 or rentalDeposit
    local depositAmount = math.max(0, math.floor(rentalDeposit))

    -- B2（#584）：押金必须在 bind 步真的扣（银行账户），不足时拒绝接单并提示差额。
    local charged, shortfall, chargeReason = chargeDeposit(citizenid, questId, depositAmount, Player)
    if not charged then
        if chargeReason == 'no_player' then
            return false, '玩家数据不可用，无法收取押金'
        end
        local bank = tonumber(Player.PlayerData.money and Player.PlayerData.money.bank) or 0
        -- 金额一律 $%s（整数用 %.0f）：$ 与 %d 同串会被 money_format 闸门判红
        -- （%d 遇到小数金额直接抛错）。
        return false, ('押金不足：需要 $%s，银行余额 $%s，还差 $%s'):format(
            ('%.0f'):format(depositAmount), ('%.0f'):format(bank),
            ('%.0f'):format(math.max(1, shortfall or 0)))
    end

    -- S6a：货单在 bind 步生成，挂到 quest 记录（服务端事实源；客户端只读渲染）。
    local template = questTemplate(citizenid, questId)
    local manifest = QuestLogistics.BuildManifest(template, questId, citizenid)
    -- S6c：接单时勾选的保险写进 manifest（审计与账单都以这条记录为准）。
    if GetLogisticsInsurance(citizenid, questId) then
        manifest.insured = true
    end
    local record = {
        manifest = manifest,
        template = template,
        -- 只有真的声明了货单/物流时限的模板才执行三层验收；航空等只借用校验器的
        -- 模板仍按原奖励口径（manifest 只做展示，不参与扣款/拒收）。
        enforced = type(template) == 'table'
            and (type(template.logistics_manifest) == 'table'
                or type(template.logistics_ext) == 'table'),
        startedAt = os.time(),
        damagePct = 0,
        -- S6c：超载按绑定车型的载重上限判定；路线公里数在 bind 时由解析后的模板估算。
        routeKm = QuestLogistics.EstimateRouteKm(template),
        vehicleClass = vehInfo.class,
    }
    setManifestRecord(citizenid, questId, record)
    -- 新一趟从 0 损伤开始：上一趟（尤其掉线/迟到包留下）的记录不能带进来。
    if CargoDamageRecords[citizenid] then
        CargoDamageRecords[citizenid][questId] = nil
    end
    publishManifestToQuestRecord(citizenid, questId, manifest)

    setBinding(citizenid, questId, {
        plate    = vehInfo.plate,
        netId    = vehInfo.netId,
        model    = vehInfo.model,
        vehicleClass = vehInfo.class,
        isRental = not isOwned,
        rentalDeposit = depositAmount,
        rentalFeePct  = isOwned and 0 or rentalFeePct,
        manifest = manifest,
    })

    TriggerClientEvent('vehiclekeys:client:SetOwner', src, vehInfo.plate)

    if isOwned then
        return true, ('✅ 已绑定私家车 [%s] — 享受 100%% 收益'):format(vehInfo.plate)
    else
        local msg = ('📋 已登记运输载具 [%s] — 收益抽成 %d%%'):format(vehInfo.plate, rentalFeePct)
        if depositAmount > 0 then
            msg = ('%s，押金 $%s 已从银行扣除（完成/失败/放弃全退）'):format(
                msg, QuestMoney and QuestMoney(depositAmount) or tostring(depositAmount))
        end
        return true, msg
    end
end

-- ==============================================================
-- S6a: 件数层 — 服务端事实（挂车注册表 / 实体存活 / 与当前挂接一致）
-- ==============================================================
-- 绝不读 questData.clientData：客户端只渲染，不参与件数判定（#584 反向用例）。
local function serverDeliveredUnits(src, citizenid, questId, manifest, stepData)
    local units = math.max(0, math.floor(tonumber(manifest and manifest.units) or 0))
    if units <= 0 then return 0, false end

    local template = questTemplate(citizenid, questId)
    local expectsTrailer = (type(stepData) == 'table' and stepData.require_trailer == true)
        or (type(template) == 'table' and type(template.entity_tracking) == 'table'
            and type(template.entity_tracking.trailer) == 'table')
    if not expectsTrailer then return units, false end

    if type(QuestEntityRegistry) ~= 'table'
        or type(QuestEntityRegistry.GetNetId) ~= 'function' then
        return 0, true
    end
    if type(QuestEntityRegistry.IsRecycled) == 'function'
        and QuestEntityRegistry.IsRecycled(citizenid, questId, 'trailer') then
        return 0, true
    end
    local netId = QuestEntityRegistry.GetNetId(citizenid, questId, 'trailer')
    if type(netId) ~= 'number' or netId <= 0 then return 0, true end
    local entity = NetworkGetEntityFromNetworkId(netId)
    if not entity or entity == 0 or not DoesEntityExist(entity) then return 0, true end

    -- 换柜：当前挂着的必须就是登记的那一节挂车。
    local ped = GetPlayerPed(src)
    local veh = ped and ped ~= 0 and GetVehiclePedIsIn(ped, false) or 0
    if not veh or veh == 0 then return 0, true end
    if type(GetVehicleTrailerVehicle) == 'function' then
        local trailer = GetVehicleTrailerVehicle(veh)
        if not trailer or trailer == 0 then return 0, true end
        local attachedNetId = 0
        if type(NetworkGetNetworkIdFromEntity) == 'function' then
            attachedNetId = NetworkGetNetworkIdFromEntity(trailer) or 0
        end
        if attachedNetId ~= netId then return 0, true end
    end
    return units, false
end

-- ==============================================================
-- 校验器 2: validate_delivery_arrival
-- ==============================================================

local function validate_delivery_arrival(src, stepData, questData)
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return false, 'Player not found' end

    local citizenid = Player.PlayerData.citizenid
    local questId = questData.questId

    local binding = getBinding(citizenid, questId)
    print(('[logistics-validator] DELIVERY: citizenid=%s, quest=%s, binding=%s'):format(
        citizenid, questId, binding and ('plate='..binding.plate) or 'nil'))
    if not binding then
        return false, '没有绑定的载具，请先完成车辆验证步骤'
    end

    if stepData.use_bound_vehicle then
        local vehicleNetId = questData.vehicleNetId
        print(('[logistics-validator] DELIVERY: vehicleNetId=%s'):format(tostring(vehicleNetId)))
        local vehInfo = getPlayerVehicle(src, vehicleNetId)
        if not vehInfo then
            return false, '你必须坐在绑定的载具中'
        end
        print(('[logistics-validator] DELIVERY: current plate=%s, bound plate=%s'):format(vehInfo.plate, binding.plate))
        if vehInfo.plate ~= binding.plate then
            return false, ('载具不匹配！必须使用 [%s]'):format(binding.plate)
        end
    end

    local manifestRecord = getManifestRecord(citizenid, questId)
    if stepData.require_trailer then
        local vehicleNetId = questData.vehicleNetId
        local vehInfo = getPlayerVehicle(src, vehicleNetId)
        if vehInfo then
            local ped = GetPlayerPed(src)
            local veh = GetVehiclePedIsIn(ped, false)
            local trailer = GetVehicleTrailerVehicle(veh)
            if not trailer or trailer == 0 then
                if not manifestRecord then
                    return false, '拖车斗丢失！请重新挂接挂车后再交付'
                end
                -- S6a：挂车没了不再软锁 —— 件数层按服务端事实记 0 件，按比例扣运费。
                print(('[logistics-validator] DELIVERY: trailer missing, units=0 | quest=%s'):format(questId))
            end
        end
    end

    if stepData.destCoords then
        local ped = GetPlayerPed(src)
        local playerCoords = GetEntityCoords(ped)
        local dest = vector3(stepData.destCoords.x, stepData.destCoords.y, stepData.destCoords.z)
        local dist = #(playerCoords - dest)
        local radius = stepData.radius or 10.0
        if dist > radius then
            return false, ('距离卸货点还有 %.0f 米（需要 %.0f 米以内）'):format(dist, radius)
        end
    end

    -- S6a 三层验收（交付步）：deliveredAt 只在这里记，归还步不计时。
    local record = manifestRecord
    if not record then
        -- 兜底（重启后续跑等）：补建货单；没有开始时间 → 时效层不判定。
        local template = questTemplate(citizenid, questId)
        local fallbackManifest = QuestLogistics.BuildManifest(template, questId, citizenid)
        if GetLogisticsInsurance(citizenid, questId) then
            fallbackManifest.insured = true
        end
        record = {
            manifest = fallbackManifest,
            template = template,
            enforced = type(template) == 'table'
                and (type(template.logistics_manifest) == 'table'
                    or type(template.logistics_ext) == 'table'),
            startedAt = nil,
            damagePct = 0,
            -- 没有 bind 记录时车型未知：WeightLimitFor 取上限表最大值（不误罚）。
            routeKm = QuestLogistics.EstimateRouteKm(template),
        }
        setManifestRecord(citizenid, questId, record)
        publishManifestToQuestRecord(citizenid, questId, record.manifest)
    end

    -- S6e：交付点是路检的兜底采样。装货完成时 city 模块已经采过一次；
    -- 频控/去重在同一处（同一玩家同一单最多 1 次 + 10 分钟冷却），
    -- 这里重复调用不会重复派警，但能覆盖「装货事件漏了/重启后续跑」的情况。
    if type(QuestLogisticsCity) == 'table'
        and type(QuestLogisticsCity.MaybeRoadCheck) == 'function' then
        local facts = {
            vehicleClass = binding and binding.vehicleClass or record.vehicleClass,
        }
        if type(QuestLogisticsCity.HasLicense) == 'function' then
            facts.hasHazmat = QuestLogisticsCity.HasLicense(src, 'hazmat')
        end
        local okRoad, roadErr = pcall(QuestLogisticsCity.MaybeRoadCheck,
            src, citizenid, questId, record.manifest, facts)
        if not okRoad then
            print(('[logistics-validator] 路检采样失败 quest=%s: %s'):format(
                questId, tostring(roadErr)))
        end
    end

    local deliveryStepId = stepData.nodeId or stepData.stepId or nil
    local deliveredUnits, unitsMissing = serverDeliveredUnits(
        src, citizenid, questId, record.manifest, stepData)
    local damageRecord = CargoDamageRecords[citizenid] and CargoDamageRecords[citizenid][questId]
    local damagePct = math.max(tonumber(record.damagePct) or 0,
        damageRecord and tonumber(damageRecord.damagePct) or 0)

    record.deliveredAt = os.time()
    record.deliveryStepId = deliveryStepId
    record.deliveredUnits = deliveredUnits
    record.damagePct = damagePct

    local elapsedMin = 0
    if record.startedAt then
        elapsedMin = math.max(0, (record.deliveredAt - record.startedAt) / 60)
    end
    local acceptance = QuestLogistics.ComputeAcceptance(record.manifest, {
        deliveredUnits = deliveredUnits,
        damagePct = damagePct,
        elapsedMin = elapsedMin,
        distanceKm = record.routeKm,
        vehicleClass = record.vehicleClass,
    })
    record.acceptance = acceptance

    print(('[logistics-validator] ACCEPT: quest=%s units=%d/%d quality=%d elapsed=%.1f/%s reject=%s'):format(
        questId, acceptance.deliveredUnits, acceptance.units, math.floor(acceptance.quality),
        acceptance.elapsedMin, tostring(acceptance.hardLimitMin), tostring(acceptance.rejected)))

    -- S6b：交付去向三分支（market / storage / police_seized）。幂等由货单记录保证；
    -- 拒绝/无货单的模板（航空等）由 SettleDelivery 自己跳过。
    if type(QuestLogisticsCargo) == 'table'
        and type(QuestLogisticsCargo.SettleDelivery) == 'function' then
        local okOutlet, outletOrErr = pcall(QuestLogisticsCargo.SettleDelivery,
            citizenid, questId, record, acceptance)
        if not okOutlet then
            print(('[logistics-validator] 交付去向结算失败 quest=%s: %s'):format(
                questId, tostring(outletOrErr)))
        end
    end

    if record.enforced ~= false and acceptance.rejected == 'cargo_rejected' then
        if type(QuestManager) == 'table' and type(QuestManager.FailQuest) == 'function' then
            pcall(QuestManager.FailQuest, src, questId, 'cargo_rejected')
        end
        return false, ('收货方拒收：货物品质 %d 低于 30，押金已退'):format(
            math.floor(acceptance.quality))
    elseif record.enforced ~= false and acceptance.rejected == 'delivery_overdue' then
        if type(QuestManager) == 'table' and type(QuestManager.FailQuest) == 'function' then
            pcall(QuestManager.FailQuest, src, questId, 'delivery_overdue')
        end
        return false, ('收货方拒收：用时 %.1f 分钟超过硬上限 %.0f 分钟，押金已退'):format(
            acceptance.elapsedMin, acceptance.hardLimitMin)
    end

    if unitsMissing then
        return true, ('已到达卸货点（缺件 %d/%d，按比例扣运费）'):format(
            acceptance.missingUnits, acceptance.units)
    end
    return true, ('已到达卸货点（品质 %d，用时 %.1f 分钟）'):format(
        math.floor(acceptance.quality), acceptance.elapsedMin)
end

-- ==============================================================
-- 校验器 3: validate_rental_cleanup
-- ==============================================================

local function validate_rental_cleanup(src, stepData, questData)
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return false, 'Player not found' end

    local citizenid = Player.PlayerData.citizenid
    local questId = questData.questId

    local binding = getBinding(citizenid, questId)
    if not binding then return true, '自有载具无需归还' end
    if not binding.isRental then
        clearBinding(citizenid, questId)
        return true, '私家车已释放'
    end

    if stepData.returnCoords then
        local ped = GetPlayerPed(src)
        local playerCoords = GetEntityCoords(ped)
        local ret = vector3(stepData.returnCoords.x, stepData.returnCoords.y, stepData.returnCoords.z)
        local radius = stepData.radius or 10.0
        local dist = #(playerCoords - ret)
        if dist > radius then
            return false, ('距离还车点还有 %.0f 米'):format(dist)
        end
    end

    if binding.netId then
        local veh = NetworkGetEntityFromNetworkId(binding.netId)
        if veh and veh ~= 0 and DoesEntityExist(veh) then
            SetVehicleDoorsLocked(veh, 0)
            SetVehicleEngineOn(veh, false, true, true)
            SetVehicleHasBeenOwnedByPlayer(veh, false)
            local returnPlate = binding.plate
            SetTimeout(600000, function()
                if DoesEntityExist(veh) then
                    local occupied = false
                    for _, pId in ipairs(GetPlayers()) do
                        local pPed = GetPlayerPed(tonumber(pId))
                        if pPed and IsPedInVehicle(pPed, veh, false) then occupied = true; break end
                    end
                    if not occupied then DeleteEntity(veh) end
                end
            end)
        end
    end

    clearBinding(citizenid, questId)
    return true, '租用车已归还'
end

-- ==============================================================
-- 导出
-- ==============================================================

-- [quest-logistics-binding-api] begin
function GetLogisticsBinding(citizenid, questId)
    return getBinding(citizenid, questId)
end

function ClearLogisticsBinding(citizenid, questId)
    clearBinding(citizenid, questId)
    clearValidationAttempts(citizenid, questId)
end

--- 玩家下线时调用：该玩家**所有**任务的绑定与尝试计数一起清掉。
--- 绑定的键是 citizenid → questId（questId 在断线时已经不可知），所以只能整表清。
---@param citizenid string
---@return number cleared 清掉的绑定数（用于日志/测试断言）
function ClearAllLogisticsBindings(citizenid)
    local cleared = 0
    if PlayerBindings[citizenid] then
        for _ in pairs(PlayerBindings[citizenid]) do cleared = cleared + 1 end
        PlayerBindings[citizenid] = nil
    end
    ValidationAttempts[citizenid] = nil
    return cleared
end
-- [quest-logistics-binding-api] end

-- ==============================================================
-- 注册
-- ==============================================================

if QuestValidators then
    QuestValidators.Register('validate_logistics_vehicle', validate_logistics_vehicle)
    QuestValidators.Register('validate_delivery_arrival', validate_delivery_arrival)
    QuestValidators.Register('validate_rental_cleanup', validate_rental_cleanup)
end

-- ==============================================================
-- 任务完成: 清理绑定 + 城市KPI
-- ==============================================================

local logisticsProgressMap = {
    euro_trucking_steel = { category = 'infrastructure', points = 5 },
    euro_trucking_heavy_trailer = { category = 'infrastructure', points = 12 },
    aviation_medical_airlift = { category = 'healthcare', points = 8 },
}

AddEventHandler('quest:server:onQuestCompleted', function(citizenid, questId)
    -- v0.10: 租用载具仅记录、不影响任务结算之外的逻辑
    -- 租赁费抽成在 QuestRewards.GrantRewards 中通过 binding.rentalFeePct 自动扣除
    -- 载具归还是玩家自己的事，quest 系统不干预
    clearBinding(citizenid, questId)
    clearValidationAttempts(citizenid, questId)
    -- 账单/奖励已经读过货单与押金记录，这里才清内存账本（审计已落 quest_event_log）。
    ClearLogisticsManifest(citizenid, questId)
    TriggerEvent('quest:server:cleanupTrailers', citizenid)  -- v0.10: trailer cleanup
    local progress = logisticsProgressMap[questId]
    if progress then
        TriggerEvent('city:server:addProgress', progress.category, progress.points)
    end
end)

-- ==============================================================
-- v0.7.2: 任务失败 → 赔付基础收益的 50%
-- ==============================================================

-- 收货方拒收（品质 <30 / 超硬上限）不是违约：运费已经归零，不再叠 50% 失败罚金。
-- 押金仍由 manager 的 SettleLogisticsDeposit 全额退回。
local NO_FAILURE_PENALTY = {
    cargo_rejected = true,
    delivery_overdue = true,
}

AddEventHandler('quest:server:onQuestFailed', function(citizenid, questId, reason)
    local binding = getBinding(citizenid, questId)
    if binding and binding.isRental and binding.netId then
        local veh = NetworkGetEntityFromNetworkId(binding.netId)
        if veh and veh ~= 0 and DoesEntityExist(veh) then DeleteEntity(veh) end
    end
    clearBinding(citizenid, questId)
    clearValidationAttempts(citizenid, questId)
    TriggerEvent('quest:server:cleanupTrailers', citizenid)  -- v0.9: trailer cleanup

    -- 失败赔付: 扣除基础收益的 50%（拒收原因除外）
    local template = QuestRegistry.GetTemplate(questId)
    if not NO_FAILURE_PENALTY[reason]
        and template and template.rewards and template.rewards.money then
        local baseAvg = math.floor(((template.rewards.money.min or 0) + (template.rewards.money.max or 0)) / 2)
        local penalty = math.floor(baseAvg * 0.5)
        if penalty > 0 then
            local src = nil
            for _, pId in ipairs(GetPlayers()) do
                local Player = QBCore.Functions.GetPlayer(tonumber(pId))
                if Player and Player.PlayerData.citizenid == citizenid then
                    src = tonumber(pId)
                    break
                end
            end
            if src then
                local Player = QBCore.Functions.GetPlayer(src)
                if Player then
                    local accountType = template.rewards.money.type or 'bank'
                    Player.Functions.RemoveMoney(accountType, penalty, ('quest_fail:%s'):format(questId))
                    TriggerClientEvent('QBCore:Notify', src,
                        ('💸 任务失败，扣除基础收益 50%% (-$%s)'):format(QuestMoney(penalty)), 'error')
                end
            end
        end
    end
end)

-- ==============================================================
-- v0.8a: 货物损伤追踪 — 接收客户端损伤回传
-- ==============================================================

---@class CargoDamageRecord
---@field questId string
---@field collisionCount number
---@field damagePct number
---@field bodyHealthDelta number
---@field engineHealthDelta number

-- citizenid → questId → CargoDamageRecord（表在文件顶部声明，货单结算要读它兜底）
-- 客户端上报的货运损伤：只写**自己**的记录，但内容必须校验 ——
-- `data` 为 nil 时 `data.questId` 会直接抛错；数值不夹取的话可以上报负数/天文数字影响结算评分。
local MAX_COLLISIONS = 500
local MAX_DAMAGE_PCT = 100
local MAX_HEALTH_DELTA = 2000

local function clampLimit(value, limit)
    local number = tonumber(value)
    if not number then return 0 end
    if number < 0 then return 0 end
    if number > limit then return limit end
    return number
end

RegisterNetEvent('quest:server:cargoDamageResult', function(data)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    if type(data) ~= 'table' or type(data.questId) ~= 'string' or #data.questId > 64 then return end

    local citizenid = Player.PlayerData.citizenid
    -- 既有契约：这个事件只负责把损伤写进记录（管理闸门另有测试）。
    -- 任务结束后迟到的回传最多留下一条记录；下一趟 bind 会把它清掉，
    -- 且结算读的是 manifest 记录上的 damagePct，不会被迟到包改价。
    local manifestRecord = getManifestRecord(citizenid, data.questId)

    local previous = CargoDamageRecords[citizenid] and CargoDamageRecords[citizenid][data.questId]
    -- 统一落成整数：下游 CalculateCargoDamagePenalty 还有 %d 文案，浮点会抛错。
    local damagePct = math.floor(clampLimit(data.damagePct, MAX_DAMAGE_PCT))
    local collisionCount = math.floor(clampLimit(data.collisionCount, MAX_COLLISIONS))
    -- 损伤是**碰撞累计**，只能增不能减：修车/重连/客户端回滚都不能把品质修回来。
    if previous then
        damagePct = math.max(damagePct, tonumber(previous.damagePct) or 0)
        collisionCount = math.max(collisionCount, tonumber(previous.collisionCount) or 0)
    end
    if not CargoDamageRecords[citizenid] then
        CargoDamageRecords[citizenid] = {}
    end
    CargoDamageRecords[citizenid][data.questId] = {
        questId = data.questId,
        collisionCount = collisionCount,
        damagePct = damagePct,
        bodyHealthDelta = clampLimit(data.bodyHealthDelta, MAX_HEALTH_DELTA),
        engineHealthDelta = clampLimit(data.engineHealthDelta, MAX_HEALTH_DELTA),
    }
    if manifestRecord and damagePct > (tonumber(manifestRecord.damagePct) or 0) then
        manifestRecord.damagePct = damagePct
    end

    -- 金额/计数统一 %.0f：客户端可能上报小数，%d 遇到非整数会直接抛错。
    print(('[logistics-damage] 📦 %s | 任务: %s | 碰撞: %.0f 次 | 损伤: %.0f%%'):format(
        citizenid, data.questId, collisionCount, damagePct))
end)

-- ==============================================================
-- v0.8a: 时效追踪 — 记录任务开始时间 + 计算时效奖惩
-- ==============================================================

-- citizenid → questId → { startTime (os.time), timeLimitMin, earlyBonusPct, latePenaltyPct }
local TimeTrackers = {}

--- 当物流任务开始时记录时间（由 quest:server:onQuestCompleted 事件触发时已太晚）
--- 改为在 quest:server:onQuestStarted 或步骤推进时记录
---@param citizenid string
---@param questId string
---@param logisticsExt table|nil 来自 quest 模板的 logistics_ext
function TrackQuestStartTime(citizenid, questId, logisticsExt)
    if not logisticsExt or not logisticsExt.time_limit_min then return end

    if not TimeTrackers[citizenid] then
        TimeTrackers[citizenid] = {}
    end
    TimeTrackers[citizenid][questId] = {
        startTime = os.time(),
        timeLimitMin = logisticsExt.time_limit_min or 15,
        earlyBonusPct = logisticsExt.early_bonus_pct or 20,
        latePenaltyPct = logisticsExt.late_penalty_pct or 10,
    }
end

--- 计算时效奖励倍率（由奖励分发器调用）
---@param citizenid string
---@param questId string
---@return number timeMultiplier (1.0 = 基准, >1.0 = 提前奖励, <1.0 = 超时罚款)
---@return string|nil timeNote
function CalculateTimeBonus(citizenid, questId)
    if not TimeTrackers[citizenid] or not TimeTrackers[citizenid][questId] then
        return 1.0, nil
    end

    local tracker = TimeTrackers[citizenid][questId]
    local elapsedSec = os.time() - tracker.startTime
    local elapsedMin = elapsedSec / 60
    local limitMin = tracker.timeLimitMin

    if elapsedMin <= limitMin * 0.5 then
        -- 提前 50%+ 完成 → 额外奖励
        local bonus = 1.0 + (tracker.earlyBonusPct / 100)
        TimeTrackers[citizenid][questId] = nil  -- 清理
        return bonus, ('⏱ 极速送达！提前 %.0f 分钟 (+%d%%)'):format(limitMin - elapsedMin, tracker.earlyBonusPct)
    elseif elapsedMin <= limitMin then
        -- 按时完成
        TimeTrackers[citizenid][questId] = nil
        return 1.0, ('⏱ 准时送达 (%.0f/%.0f 分钟)'):format(elapsedMin, limitMin)
    else
        -- 超时 → 罚款
        local overMin = elapsedMin - limitMin
        local penaltySteps = math.floor(overMin / (limitMin * 0.1)) + 1
        local penaltyPct = math.min(50, penaltySteps * tracker.latePenaltyPct)
        local multiplier = 1.0 - (penaltyPct / 100)
        TimeTrackers[citizenid][questId] = nil
        return multiplier, ('⏱ 超时 %.0f 分钟！扣除 %d%%'):format(overMin, penaltyPct)
    end
end

--- 获取货物损伤扣减倍率（由奖励分发器调用）
---@param citizenid string
---@param questId string
---@return number damageMultiplier (1.0 = 无损, <1.0 = 有损)
---@return string|nil damageNote
function CalculateCargoDamagePenalty(citizenid, questId)
    if not CargoDamageRecords[citizenid] or not CargoDamageRecords[citizenid][questId] then
        return 1.0, nil
    end

    local record = CargoDamageRecords[citizenid][questId]
    CargoDamageRecords[citizenid][questId] = nil  -- 清理

    if record.damagePct <= 0 then
        return 1.0, '📦 货物完好无损'
    end

    local penaltyPct = math.min(record.damagePct, 50)  -- 封顶 50%
    local multiplier = 1.0 - (penaltyPct / 100)
    local note = ('📦 货物损伤 %d%% (%d 次碰撞) — 扣除 %d%%'):format(
        record.damagePct, record.collisionCount, penaltyPct)
    return multiplier, note
end

-- ==============================================================
-- v0.8a: 校验器 — validate_fuel_departure（出发前燃料检查）
-- ==============================================================

local function validate_fuel_departure(src, stepData, questData)
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return false, 'Player not found' end

    local minFuel = stepData.min_fuel_percent or 25  -- 默认要求 ≥ 25% 油量
    local ped = GetPlayerPed(src)
    local veh = GetVehiclePedIsIn(ped, false)

    if not veh or veh == 0 then
        return false, '你必须坐在载具中'
    end

    -- 通过 qb-fuel export 获取油量
    local fuelLevel = nil
    if exports['qb-fuel'] then
        local ok, result = pcall(function()
            return exports['qb-fuel']:GetFuel(veh)
        end)
        if ok then fuelLevel = result end
    end

    -- Fallback: 通过原生 FiveM 装饰器读取
    if not fuelLevel then
        fuelLevel = Entity(veh).state.fuel or GetVehicleFuelLevel(veh)
    end

    if type(fuelLevel) ~= 'number' then fuelLevel = 100 end

    -- fuelLevel 通常为 0–100 百分比
    if fuelLevel < minFuel then
        return false, ('⛽ 燃料不足！当前 %.0f%%，需要 ≥ %d%%'):format(fuelLevel, minFuel)
    end

    return true, ('⛽ 燃料充足 (%.0f%%)'):format(fuelLevel)
end

-- ==============================================================
-- v0.8a: 注册新校验器
-- ==============================================================

if QuestValidators then
    QuestValidators.Register('validate_fuel_departure', validate_fuel_departure)
end

-- ==============================================================
-- v0.8a: 物流任务开始时自动启动时效追踪 + 货物损伤监控
-- ==============================================================

AddEventHandler('quest:server:onStepCompleted', function(citizenid, questId, stepId, nextStepId)
    local template = QuestRegistry.GetTemplate(questId)
    if not template then return end
    local ext = type(template.logistics_ext) == 'table' and template.logistics_ext or nil
    local manifestRecord = getManifestRecord(citizenid, questId)
    if not ext and not manifestRecord then return end

    -- 只有第一步（bind）完成 = 真正开始运输。之前每一步都重发 HUD/损伤启动，
    -- 会把计时和碰撞累计不断重置（#584 的交付步口径要求从 bind 起算）。
    local firstStep = type(template.steps) == 'table' and template.steps[1] or nil
    local startTransport = manifestRecord ~= nil and firstStep and firstStep.id == stepId
        and not manifestRecord.transportStarted
    if not startTransport then return end
    manifestRecord.transportStarted = true
    manifestRecord.startedAt = manifestRecord.startedAt or os.time()

    -- 旧口径的 TimeTrackers 只为没有 manifest 的模板保留；manifest 任务走
    -- startedAt/deliveredAt（交付步记时，归还步不计）。
    if ext and ext.time_limit_min and not manifestRecord.manifest then
        TrackQuestStartTime(citizenid, questId, ext)
    end

    local src = nil
    for _, pId in ipairs(GetPlayers()) do
        local Player = QBCore.Functions.GetPlayer(tonumber(pId))
        if Player and Player.PlayerData.citizenid == citizenid then
            src = tonumber(pId)
            break
        end
    end
    if not src then return end

    local limit = (manifestRecord.manifest and tonumber(manifestRecord.manifest.par_min))
        or (ext and tonumber(ext.time_limit_min)) or 0
    if limit > 0 then
        TriggerClientEvent('quest:client:transportHudActivate', src, {
            questId = questId,
            timeLimitMin = limit,
            manifest = manifestRecord.manifest or nil,
        })
    end

    TriggerClientEvent('quest:client:fatigueActivate', src)

    -- 有货单就开损伤监控（品质层对整单货物生效）；旧模板仍尊重 cargo_fragile。
    if (manifestRecord.enforced ~= false and manifestRecord.manifest)
        or (ext and ext.cargo_fragile) then
        local binding = getBinding(citizenid, questId)
        TriggerClientEvent('quest:client:cargoDamageStart', src, {
            questId = questId,
            plate = binding and binding.plate or nil,
            maxPenaltyPct = 100,
        })
    end
end)

-- v0.8a: 任务完成时停止客户端损伤监控 + 清理时效追踪
AddEventHandler('quest:server:onQuestCompleted', function(citizenid, questId)
    -- 停止客户端模块
    local src = nil
    for _, pId in ipairs(GetPlayers()) do
        local Player = QBCore.Functions.GetPlayer(tonumber(pId))
        if Player and Player.PlayerData.citizenid == citizenid then
            src = tonumber(pId)
            break
        end
    end
    if src then
        TriggerClientEvent('quest:client:cargoDamageStop', src)
        TriggerClientEvent('quest:client:transportHudDeactivate', src)
        TriggerClientEvent('quest:client:fatigueDeactivate', src)
        TriggerClientEvent('quest:client:entityTrackStop', src)  -- v0.9
    end

    -- 清理
    clearBinding(citizenid, questId)
    clearValidationAttempts(citizenid, questId)
    TriggerEvent('quest:server:cleanupTrailers', citizenid)  -- v0.10: trailer cleanup
    if TimeTrackers[citizenid] then
        TimeTrackers[citizenid][questId] = nil
    end
    if CargoDamageRecords[citizenid] then
        CargoDamageRecords[citizenid][questId] = nil
    end
end)

-- v0.8a: onQuestFailed 仅处理 cargo/time 清理，罚款逻辑由原处理器负责
AddEventHandler('quest:server:onQuestFailed', function(citizenid, questId, reason)
    -- 停止客户端模块
    local src = nil
    for _, pId in ipairs(GetPlayers()) do
        local Player = QBCore.Functions.GetPlayer(tonumber(pId))
        if Player and Player.PlayerData.citizenid == citizenid then
            src = tonumber(pId)
            break
        end
    end
    if src then
        TriggerClientEvent('quest:client:cargoDamageStop', src)
        TriggerClientEvent('quest:client:transportHudDeactivate', src)
        TriggerClientEvent('quest:client:fatigueDeactivate', src)
        TriggerClientEvent('quest:client:entityTrackStop', src)  -- v0.9
    end

    -- 清理时效追踪 + 损伤记录（罚款/车辆清理由原 AddEventHandler 处理）
    TriggerEvent('quest:server:cleanupTrailers', citizenid)  -- v0.9: trailer cleanup
    if TimeTrackers[citizenid] then
        TimeTrackers[citizenid][questId] = nil
    end
    if CargoDamageRecords[citizenid] then
        CargoDamageRecords[citizenid][questId] = nil
    end
end)

print('[quest-logistics-validators] ✅ 5 个物流校验器已注册 (v0.9: +trailer_cleanup +fuel_departure +damage_tracking +time_bonus)')