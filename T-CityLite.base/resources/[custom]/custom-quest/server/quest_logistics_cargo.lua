-- quest_logistics_cargo.lua — 欧卡 S6b：交付去向三分支 + 货场仓单
--
-- 交付步（validate_delivery_arrival）验收通过后按 manifest.consignee 分流：
--   market        → 货入 custom-storage 的 trucking_co 货场仓单 + market 供给指数 +3%
--   storage       → 只入 trucking_co 货场仓单，不注入供给
--   police_seized → 货入 lspd 组织仓（既有 storage 容器，作为证物暂存）；
--                   玩家按黑市价结算（S6e 接警力前只做结算差异）
--
-- 约束（#585）：
--   * 0 新 net event / 0 新表；仓储复用 custom-storage 既有 org，不新增 owner。
--   * trucking_co / lspd 都已登记在 custom-storage/config.lua，不需要改 table_owners.json。
--   * 货单的 cargo id 需要是 qb-inventory 认识的物品；这里在启动时用 qb-core 既有的
--     AddItems export 注册缺失条目（不改 [qb] 上游 items.lua）。
--   * 同一趟只结算一次（record.outletSettled），校验器重试/多站经停不会重复入仓/注入。

local QBCore = exports['qb-core']:GetCoreObject()

QuestLogisticsCargo = QuestLogisticsCargo or {}

-- 交付去向 → custom-storage 的 orgId。两个 org 都已在 custom-storage/config.lua 登记：
--   trucking_co = 洛圣都货运物流（jobs = { 'trucker' }）
--   lspd        = 洛圣都警察局（jobs = { 'police' }）
local CONSIGNEE_ORG = {
    market = 'trucking_co',
    storage = 'trucking_co',
    police_seized = 'lspd',
}

local MARKET_INJECT_PERCENT = 3
-- 黑市价系数：S6e 接警力/罚没机制前只体现结算差异（1.5× 运费）。
-- 真正的黑市价格表属于 S6e，这里保持单一常量，避免与市场行情双算。
local BLACK_MARKET_MULTIPLIER = 1.5

-- ==============================================================
-- 货种物品定义（交付入仓需要 qb-inventory 能识别 itemName）
-- ==============================================================
-- 重量是背包/仓容口径的展示值；真实货重看 manifest.weight_kg（超载判定在 S6c）。
local function cargoItem(name, label, weight, description)
    return {
        name = name,
        label = label,
        weight = weight,
        type = 'item',
        image = 'placeholder.png',
        unique = false,
        useable = false,
        shouldClose = false,
        description = description,
    }
end

QuestLogisticsCargo.ITEMS = {
    steel_coil      = cargoItem('steel_coil', '钢卷', 200, '欧卡工业钢材货单'),
    bridge_girder   = cargoItem('bridge_girder', '桥梁箱梁', 500, '欧卡重型工程货单'),
    aviation_fuel   = cargoItem('aviation_fuel', '航空燃油', 500, '欧卡危险品货单'),
    container_goods = cargoItem('container_goods', '集装箱货物', 500, '欧卡港运货单'),
    vehicles        = cargoItem('vehicles', '车辆批次', 500, '欧卡商品车货单'),
    fresh_produce   = cargoItem('fresh_produce', '冷链生鲜', 200, '欧卡温控货单'),
    bridge_beam     = cargoItem('bridge_beam', '桥梁预制梁段', 500, '欧卡超大件货单'),
    timber          = cargoItem('timber', '原木', 500, '欧卡木材货单'),
    parcels         = cargoItem('parcels', '快递包裹', 100, '欧卡多站快递货单'),
    -- S6d 分档合同：新货种必须在这里登记，否则交付入仓 AddItem 会静默失败。
    frozen_goods    = cargoItem('frozen_goods', '医药冷链', 200, '欧卡冷链专线货单'),
    hazmat_chemicals = cargoItem('hazmat_chemicals', '危险化学品', 500, '欧卡危险品专线货单'),
    seized_goods    = cargoItem('seized_goods', '罚没物资', 500, '欧卡黑市货源货单'),
}

--- 把缺失的货种物品注册进 QBShared.Items（qb-core 既有 AddItems export）。
--- 返回本次新注册的数量；qb-core 不在/没有该 export 时静默返回 0。
---@return number added
function QuestLogisticsCargo.EnsureItems()
    if type(QBCore) ~= 'table' or type(QBCore.Shared) ~= 'table'
        or type(QBCore.Shared.Items) ~= 'table' then
        return 0
    end

    local missing = {}
    local count = 0
    for name, item in pairs(QuestLogisticsCargo.ITEMS) do
        if not QBCore.Shared.Items[name] then
            missing[name] = item
            count = count + 1
        end
    end
    if count == 0 then return 0 end

    local addItems = type(QBCore.Functions) == 'table' and QBCore.Functions.AddItems or nil
    if type(addItems) ~= 'function' then return 0 end
    local ok = pcall(addItems, missing)
    if not ok then return 0 end
    print(('[euro] 货种物品已注册: %d 个'):format(count))
    return count
end

-- 资源加载时兜底注册一次；S6a 离线探针没有 QBCore.Shared 时会静默跳过。
pcall(QuestLogisticsCargo.EnsureItems)

-- ==============================================================
-- 内部 helper
-- ==============================================================

local function resourceStarted(name)
    if type(GetResourceState) ~= 'function' then return false end
    local ok, state = pcall(GetResourceState, name)
    return ok and state == 'started'
end

--- 确保 orgstorage-* 在 qb-inventory 内存里存在。
--- qb-inventory 的 AddItem 对从未打开过的组织仓库会返回 false（Inventories 里没有条目）；
--- 先 CreateInventory（已存在时是 no-op），否则第一次交付会静默丢货。
---@param orgId string
---@return string|nil storageId
local function ensureStorageInventory(orgId)
    if not resourceStarted('custom-storage') then return nil end

    local storageId = ('orgstorage-%s'):format(orgId)
    local okId, id = pcall(function()
        return exports['custom-storage']:service_storage_GetStorageId(orgId)
    end)
    if okId and type(id) == 'string' and id ~= '' then storageId = id end

    if resourceStarted('qb-inventory') then
        local data = nil
        local okOrg, org = pcall(function()
            return exports['custom-storage']:service_storage_GetOrgConfig(orgId)
        end)
        if okOrg and type(org) == 'table' and type(org.storage) == 'table' then
            data = {
                label = org.label or orgId,
                maxweight = tonumber(org.storage.maxWeight),
                slots = tonumber(org.storage.maxSlots),
            }
        end
        pcall(function()
            exports['qb-inventory']:CreateInventory(storageId, data)
        end)
    end
    return storageId
end

--- 入仓：custom-storage 的 AddItem（owner 是 orgId，不是直接写表）。
---@return boolean stored
---@return string|nil reason
local function storeCargo(orgId, cargo, units, info)
    if units <= 0 then return false, 'no_units' end
    if not resourceStarted('custom-storage') then return false, 'storage_unavailable' end
    ensureStorageInventory(orgId)

    local ok, added = pcall(function()
        return exports['custom-storage']:service_storage_AddItem(orgId, cargo, units, nil, info)
    end)
    if not ok then return false, 'storage_error' end
    if added ~= true then return false, 'storage_rejected' end
    return true, nil
end

--- 市场注入：custom-market 的 InjectSupply（服务端只允许 custom-quest 调用）。
---@return boolean injected
---@return string|nil reason
local function injectMarket(cargo, percent, hazard)
    if not resourceStarted('custom-market') then return false, 'market_unavailable' end

    local ok, applied, _effective, reason = pcall(function()
        return exports['custom-market']:service_market_InjectSupply(cargo, percent, {
            hazard = tonumber(hazard) or 0,
        })
    end)
    if not ok then return false, 'market_error' end
    if applied ~= true then return false, reason or 'market_rejected' end
    return true, nil
end

--- 交付去向（未知/缺失一律按 market，保持向后兼容）。
---@param manifest table|nil
---@return string
function QuestLogisticsCargo.ConsigneeOf(manifest)
    local consignee = type(manifest) == 'table' and tostring(manifest.consignee or '') or ''
    if CONSIGNEE_ORG[consignee] then return consignee end
    return 'market'
end

--- 结算基准运费：police_seized 按黑市价（当前为 1.5×），其余去向原价。
--- 这个函数是纯计算，供 BuildLogisticsSettlement 在随机运费确定后调用。
---@param manifest table|nil
---@param baseAmount number
---@return number
function QuestLogisticsCargo.OutletBaseAmount(manifest, baseAmount)
    local base = math.max(0, math.floor(tonumber(baseAmount) or 0))
    if QuestLogisticsCargo.ConsigneeOf(manifest) ~= 'police_seized' then
        return base
    end
    return math.floor(base * BLACK_MARKET_MULTIPLIER + 0.5)
end

--- 交付步结算入口：入仓 + 按去向决定是否注入供给。
--- 幂等：同一趟只执行一次（record.outletSettled）。
---@param citizenid string
---@param questId string
---@param record table 货单记录（validators 的 ManifestRecords 条目）
---@param acceptance table|nil QuestLogistics.ComputeAcceptance 的结果
---@return table|nil outlet 结算摘要（审计/日志用）
function QuestLogisticsCargo.SettleDelivery(citizenid, questId, record, acceptance)
    if type(record) ~= 'table' or type(record.manifest) ~= 'table' then return nil end
    -- 没有声明货单/物流时限的模板（航空等）不进入交付去向结算。
    if record.enforced == false then return nil end
    if record.outletSettled then return record.outlet end

    local manifest = record.manifest
    local consignee = QuestLogisticsCargo.ConsigneeOf(manifest)
    local units = math.max(0, math.floor(tonumber(acceptance and acceptance.deliveredUnits) or 0))
    local cargo = tostring(manifest.cargo or '')
    local hazard = math.max(0, math.floor(tonumber(manifest.hazard) or 0))
    local quality = math.max(0, math.floor(tonumber(acceptance and acceptance.quality) or 100))

    local outlet = {
        consignee = consignee,
        owner = CONSIGNEE_ORG[consignee],
        cargo = cargo,
        units = units,
        quality = quality,
        hazard = hazard,
        settledAt = os.time(),
    }
    record.outletSettled = true
    record.outlet = outlet

    if acceptance and acceptance.rejected then
        outlet.skipped = 'rejected'
    elseif units <= 0 or cargo == '' then
        outlet.skipped = 'no_cargo'
    else
        QuestLogisticsCargo.EnsureItems()
        local info = {
            cargo = cargo,
            units = units,
            quality = quality,
            hazard = hazard,
            consignee = consignee,
            questId = questId,
        }
        local stored, storeReason = storeCargo(outlet.owner, cargo, units, info)
        outlet.stored = stored
        outlet.storeReason = storeReason

        -- 只有真正入仓成功才注入供给：仓单与供给指数必须是同一件事。
        if stored and consignee == 'market' then
            local injected, injectReason = injectMarket(cargo, MARKET_INJECT_PERCENT, hazard)
            outlet.injected = injected
            outlet.injectPercent = MARKET_INJECT_PERCENT
            outlet.injectReason = injectReason
        end
    end

    -- S6e：罚没货源交付 = 进警局证物 + 玩家进「关注名单」（metadata.heat）。
    -- heat 只影响下一次路检概率，不新表；即使证物仓入仓失败也照样标记（货已经交出）。
    if consignee == 'police_seized' and not (acceptance and acceptance.rejected) then
        outlet.evidence = true
        if type(QuestLogisticsCity) == 'table'
            and type(QuestLogisticsCity.MarkPlayerHeat) == 'function' then
            local okHeat, heated = pcall(QuestLogisticsCity.MarkPlayerHeat, citizenid)
            outlet.heat = okHeat and heated == true
        end
    end

    print(('[euro] 交付去向 cid=%s quest=%s consignee=%s owner=%s cargo=%s units=%d '
        .. 'stored=%s injected=%s skipped=%s'):format(
        tostring(citizenid), tostring(questId), consignee, tostring(outlet.owner),
        cargo, units, tostring(outlet.stored), tostring(outlet.injected),
        tostring(outlet.skipped)))

    if type(QuestDB) == 'table' and type(QuestDB.LogEvent) == 'function' then
        pcall(QuestDB.LogEvent, citizenid, questId, 'delivery_outlet', nil, outlet)
    end

    return outlet
end

print('[quest-logistics-cargo] 📦 S6b 交付去向三分支已加载（market / storage / police_seized）')
