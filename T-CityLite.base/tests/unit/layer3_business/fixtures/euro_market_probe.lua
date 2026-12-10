-- euro_market_probe.lua — S6b（#585）市场出口/交付去向三分支的真源码探针
--
-- 用法:
--   lua5.4 euro_market_probe.lua <market_config.lua> <market_main.lua> <cargo.lua> <validators.lua>
--
-- 做法：不复制实现，直接 load 真实源码；只桩掉 FiveM / QBCore / 仓储 / 市场 export。
-- 输出最后一行是 JSON：{ ok, failed, results = [{ name, ok, detail }] }。
--
-- 覆盖：
--   1. GetSupply 默认 1.00；InjectSupply 单次钳制 ±5 并打日志；
--   2. 同日正向注入累计 ≤ +15%，超限只打日志、supply 不再上涨；跨天重置；
--   3. 非任务服务端调用拒绝；非法 delta 拒绝；
--   4. 供给系数影响 GetPrice/Buy（±5%），冷链 hazard=1 在 supply<0.95 时有缺货溢价；
--   5. 交付 consignee=market → trucking_co 入仓 + InjectSupply(+3)；
--   6. consignee=storage → 只入仓、不注入；consignee=police_seized → lspd 入仓、黑市价结算；
--   7. 同一趟重复交付不重复入仓/注入；品质 <30 拒收时不入仓。

local MARKET_CONFIG = arg[1]
local MARKET_MAIN = arg[2]
local CARGO = arg[3]
local VALIDATORS = arg[4]
if not MARKET_CONFIG or not MARKET_MAIN or not CARGO or not VALIDATORS then
    error('用法: lua5.4 euro_market_probe.lua <market_config> <market_main> <cargo> <validators>')
end

local function readFile(path)
    local file = assert(io.open(path, 'r'))
    local text = file:read('a')
    file:close()
    return text
end

-- ==============================================================
-- print 捕获（日志断言用；最终 JSON 用 io.write）
-- ==============================================================

local logs = {}
local realPrint = print
print = function(...)
    local parts = {}
    for index = 1, select('#', ...) do
        parts[#parts + 1] = tostring(select(index, ...))
    end
    logs[#logs + 1] = table.concat(parts, ' ')
end

local function logsContain(needle)
    for _, line in ipairs(logs) do
        if line:find(needle, 1, true) then return true, line end
    end
    return false, nil
end

-- ==============================================================
-- 外部依赖桩
-- ==============================================================

-- 日期可伪造：日上限/跨天重置用例。
local fakeDay = '2026-12-08'
local realOsDate = os.date
os.date = function(fmt, t)
    if fmt == '%Y-%m-%d' then return fakeDay end
    return realOsDate(fmt, t)
end

-- export 调用方（GetInvokingResource 口径）。
local invokingResource = 'custom-quest'
GetInvokingResource = function() return invokingResource end
local function setInvoker(name) invokingResource = name end

GetConvar = function(_, default) return default end
Money = function(value) return tostring(value) end
GetResourceState = function() return 'started' end
TriggerClientEvent = function() end
CreateThread = function() end
GetPlayerName = function() return 'probe' end
AddEventHandler = function() end
Wait = function() end

local netHandlers = {}
RegisterNetEvent = function(name, fn) netHandlers[name] = fn end

local players = {}
local function resetPlayer(citizenid, bank)
    local money = { bank = bank or 0 }
    local removeCalls, addCalls = {}, {}
    players[1] = {
        PlayerData = {
            citizenid = citizenid,
            source = 1,
            money = money,
            metadata = { rep = {} },
            job = { name = 'unemployed', label = 'Civilian', grade = { name = 'Freelancer', level = 0 } },
        },
        Functions = {
            RemoveMoney = function(account, amount, reason)
                if (money[account] or 0) < amount then return false end
                money[account] = money[account] - amount
                removeCalls[#removeCalls + 1] = { account = account, amount = amount, reason = reason }
                return true
            end,
            AddMoney = function(account, amount, reason)
                money[account] = (money[account] or 0) + amount
                addCalls[#addCalls + 1] = { account = account, amount = amount, reason = reason }
                return true
            end,
            GetRep = function() return 0 end,
        },
    }
    return players[1], { remove = removeCalls, add = addCalls, money = money }
end

local storageCalls, marketCalls, createCalls = {}, {}, {}

local qbCore = {
    Shared = {
        Round = function(value) return math.floor((tonumber(value) or 0) + 0.5) end,
        Items = {},
    },
    Functions = {
        GetPlayer = function(src) return players[src] end,
        GetPlayerByCitizenId = function(citizenid)
            for _, player in pairs(players) do
                if player.PlayerData.citizenid == citizenid then return player end
            end
            return nil
        end,
        HasItem = function() return true end,
        HasPermission = function() return true end,
        AddItems = function(items)
            for name, def in pairs(items) do qbCore.Shared.Items[name] = def end
            return true, 'success'
        end,
    },
    Commands = { Add = function() end },
}

exports = setmetatable({}, {
    __index = function(_, resource)
        if resource == 'qb-core' then
            return { GetCoreObject = function() return qbCore end }
        elseif resource == 'qb-inventory' then
            return {
                AddItem = function() return true end,
                CreateInventory = function(_, identifier, data)
                    createCalls[#createCalls + 1] = { identifier = identifier, data = data }
                end,
            }
        elseif resource == 'custom-storage' then
            return {
                service_storage_GetStorageId = function(_, orgId)
                    return 'orgstorage-' .. tostring(orgId)
                end,
                service_storage_GetOrgConfig = function(_, orgId)
                    return {
                        label = tostring(orgId),
                        storage = { maxSlots = 80, maxWeight = 500000 },
                    }
                end,
                -- 冒号调用会把 exports 代理表作为第一个参数传进来，桩要吃掉它。
                service_storage_AddItem = function(_, orgId, item, amount, slot, info)
                    storageCalls[#storageCalls + 1] = {
                        orgId = orgId, item = item, amount = amount, slot = slot, info = info,
                    }
                    return true
                end,
            }
        elseif resource == 'custom-market' then
            return {
                service_market_InjectSupply = function(_, cargo, delta, opts)
                    marketCalls[#marketCalls + 1] = {
                        cargo = cargo, delta = delta, opts = opts,
                    }
                    -- 转调真实实现：交付步的注入要真的改到 market 供给状态。
                    if MarketService and type(MarketService.InjectSupply) == 'function' then
                        return MarketService.InjectSupply(cargo, delta, opts)
                    end
                    return true, delta, nil
                end,
                service_market_GetPrice = function(_, itemName) return 0 end,
            }
        end
        return nil
    end,
})

local registeredServices = {}
Bus = {
    RegisterService = function(name, methods)
        registeredServices[name] = methods
    end,
}

local templates = {}

QuestValidators = {
    _validators = {},
    Register = function(id, fn) QuestValidators._validators[id] = fn end,
}
QuestManager = {
    _resolvedTemplates = {},
    FailQuest = function() end,
}
QuestRegistry = { GetTemplate = function(id) return templates[id] end }
QuestCache = {
    GetActiveQuests = function() return {} end,
    SetActiveQuests = function() end,
}
QuestDB = { LogEvent = function() end }
QuestMoney = function(value) return tostring(value) end

NetworkGetEntityFromNetworkId = function(netId) return 1000 + (tonumber(netId) or 0) end
NetworkGetNetworkIdFromEntity = function(entity) return entity end
DoesEntityExist = function() return true end
GetVehicleNumberPlateText = function() return 'PROBE01' end
GetEntityModel = function() return 1 end
GetVehicleClass = function() return 10 end
GetPlayerPed = function() return 1 end
GetVehiclePedIsIn = function() return 77 end
GetVehicleTrailerVehicle = function() return 0 end
SetVehicleDoorsLocked = function() end
SetVehicleEngineOn = function() end
SetVehicleHasBeenOwnedByPlayer = function() end
DeleteEntity = function() end
GetVehicleFuelLevel = function() return 100 end
GetPlayers = function() return { 1 } end
SetTimeout = function() return 0 end
KeyManager = { GetOwner = function() return nil end }
MySQL = nil

-- ==============================================================
-- 加载真实源码
-- ==============================================================

assert(load(readFile(MARKET_CONFIG), '@market_config'))()
assert(load(readFile(MARKET_MAIN), '@market_main'))()
assert(load(readFile(CARGO), '@quest_logistics_cargo'))()
assert(load(readFile(VALIDATORS), '@quest_logistics_validators'))()

local market = assert(MarketService, 'MarketService 没有注册')
local inject = assert(market.InjectSupply, 'InjectSupply 缺失')
local getSupply = assert(market.GetSupply, 'GetSupply 缺失')
local marketRegistered = assert(registeredServices.market, 'market service 没有注册')
local bind = assert(QuestValidators._validators['validate_logistics_vehicle'], 'bind validator 缺失')
local delivery = assert(QuestValidators._validators['validate_delivery_arrival'], 'delivery validator 缺失')

-- ==============================================================
-- 断言收集
-- ==============================================================

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = { name = name, ok = ok == true, detail = detail or '' }
end

local function findLog(needle)
    local found, line = logsContain(needle)
    return found, line or ''
end

-- ==============================================================
-- 1. 市场供给指数：默认值、钳制、日上限、调用方、价格回馈
-- ==============================================================

setInvoker('custom-quest')

local initial = getSupply('steel_coil')
check('supply_default_is_one',
    initial.cargo == 'steel_coil' and initial.supply == 1.00 and initial.trend == 0,
    ('%s/%s/%s'):format(tostring(initial.cargo), tostring(initial.supply), tostring(initial.trend)))

local okClamp, deltaClamp = inject('steel_coil', 200)
local clampLogOk, clampLog = findLog('参数钳制')
local steelAfterClamp = getSupply('steel_coil')
check('inject_clamped_to_five',
    okClamp == true and deltaClamp == 5 and steelAfterClamp.supply == 1.05,
    ('ok=%s delta=%s supply=%s'):format(tostring(okClamp), tostring(deltaClamp),
        tostring(steelAfterClamp.supply)))
check('inject_clamp_logs',
    clampLogOk and clampLog:find('200.00') ~= nil and clampLog:find('5.00') ~= nil,
    clampLog)

inject('steel_coil', 5)   -- 1.10
inject('steel_coil', 5)   -- 1.15
local okOverCap, deltaOverCap, reasonOverCap = inject('steel_coil', 5)
local capLogOk, capLog = findLog('日上限')
local steelAtCap = getSupply('steel_coil')
check('daily_cap_rejects_extra_inject',
    okOverCap == false and deltaOverCap == 0 and reasonOverCap == 'daily_cap',
    ('ok=%s delta=%s reason=%s'):format(
        tostring(okOverCap), tostring(deltaOverCap), tostring(reasonOverCap)))
check('daily_cap_keeps_supply_flat',
    steelAtCap.supply == 1.15,
    tostring(steelAtCap.supply))
check('daily_cap_logs_only',
    capLogOk and capLog:find('15') ~= nil,
    capLog)

fakeDay = '2026-12-09'
local okNextDay, deltaNextDay = inject('steel_coil', 5)
local steelNextDay = getSupply('steel_coil')
check('daily_cap_resets_next_day',
    okNextDay == true and deltaNextDay == 5 and steelNextDay.supply == 1.20,
    ('ok=%s delta=%s supply=%s'):format(
        tostring(okNextDay), tostring(deltaNextDay), tostring(steelNextDay.supply)))

setInvoker('custom-cartel')
local okForbidden, _, reasonForbidden = inject('timber', 5)
local timberState = getSupply('timber')
check('inject_rejects_foreign_caller',
    okForbidden == false and reasonForbidden == 'forbidden_caller' and timberState.supply == 1.00,
    ('ok=%s reason=%s supply=%s'):format(
        tostring(okForbidden), tostring(reasonForbidden), tostring(timberState.supply)))

setInvoker('custom-quest')
local okBadDelta, _, reasonBadDelta = inject('timber', 'abc')
check('inject_rejects_invalid_delta',
    okBadDelta == false and reasonBadDelta == 'invalid_delta',
    ('ok=%s reason=%s'):format(tostring(okBadDelta), tostring(reasonBadDelta)))

local okFallback = inject('cargo_not_in_market_config', 5)
local fallbackSupply = getSupply('cargo_not_in_market_config')
check('supply_fallback_for_non_commodity_cargo',
    okFallback == true and fallbackSupply.cargo == 'cargo_not_in_market_config'
        and fallbackSupply.supply == 1.05,
    ('ok=%s supply=%s'):format(tostring(okFallback), tostring(fallbackSupply.supply)))

-- 价格回馈：供给 < 1 抬价，供给部分封顶 +5%；冷链缺货再 +5%。
local baseIronPrice = Config.Market.Commodities.iron_ingot.basePrice
inject('iron_ingot', -5)
inject('iron_ingot', -5)
local ironPrice = market.GetPrice('iron_ingot')
check('supply_shortage_raises_price_capped_five',
    ironPrice == math.floor(baseIronPrice * 1.05 + 0.5),
    ('price=%s base=%s'):format(tostring(ironPrice), tostring(baseIronPrice)))

inject('iron_ingot', -5, { hazard = 1 })
local coldPrice = market.GetPrice('iron_ingot')
check('cold_chain_shortage_premium',
    coldPrice == math.floor(baseIronPrice * 1.10 + 0.5),
    ('coldPrice=%s base=%s'):format(tostring(coldPrice), tostring(baseIronPrice)))

local buyer, buyerCalls = resetPlayer('CID_BUYER', 1000)
local okBuy, buyPrice = market.Buy(1, 'iron_ingot', 1)
check('buy_uses_supply_adjusted_price',
    okBuy == true and buyPrice == coldPrice and buyerCalls.money.bank == 1000 - coldPrice,
    ('ok=%s price=%s bank=%s'):format(
        tostring(okBuy), tostring(buyPrice), tostring(buyerCalls.money.bank)))

-- ==============================================================
-- 2. 交付去向三分支
-- ==============================================================

local function makeTemplate(id, manifest)
    return {
        id = id,
        steps = {
            { id = 'step_bind', type = 'validator', data = { coords = { x = 0.0, y = 0.0, z = 0.0 } } },
            { id = 'step_deliver', type = 'validator', data = {} },
        },
        logistics_manifest = manifest,
    }
end

local function bindQuest(citizenid, questId)
    resetPlayer(citizenid, 1000)
    local ok, msg = bind(1, {
        allowed_classes = { 10 },
        rental_fee_percent = 0,
        rental_deposit = 0,
    }, { questId = questId, citizenid = citizenid, vehicleNetId = 77 })
    return ok, msg
end

local function deliverQuest(citizenid, questId)
    return delivery(1, {}, { questId = questId, citizenid = citizenid })
end

-- 2a. market：trucking_co 入仓 + InjectSupply(+3)
local MARKET_CID, MARKET_QID = 'CID_OUTLET_MARKET', 'quest_outlet_market'
templates[MARKET_QID] = makeTemplate(MARKET_QID, {
    cargo = 'steel_coil', units = 12, weight_kg = 24000, hazard = 0, quality = 100,
    par_min = 12, hard_limit_min = 20, consignee = 'market',
})
resetPlayer(MARKET_CID, 1000)
local okMarketBind = bindQuest(MARKET_CID, MARKET_QID)
local storageBefore = #storageCalls
local marketBefore = #marketCalls
local okMarketDelivery = deliverQuest(MARKET_CID, MARKET_QID)

local marketStore = storageCalls[storageBefore + 1]
local marketInject = marketCalls[marketBefore + 1]
check('market_delivery_completes',
    okMarketBind == true and okMarketDelivery == true,
    ('bind=%s deliver=%s'):format(tostring(okMarketBind), tostring(okMarketDelivery)))
check('market_delivery_stores_to_trucking_co',
    marketStore ~= nil and marketStore.orgId == 'trucking_co'
        and marketStore.item == 'steel_coil' and marketStore.amount == 12
        and type(marketStore.info) == 'table' and marketStore.info.hazard == 0,
    marketStore and ('%s/%s/%s'):format(marketStore.orgId, marketStore.item,
        tostring(marketStore.amount)) or 'nil')
local createdStore = createCalls[#createCalls]
check('market_delivery_creates_storage_container',
    createdStore ~= nil and createdStore.identifier == 'orgstorage-trucking_co'
        and type(createdStore.data) == 'table' and createdStore.data.maxweight == 500000,
    createdStore and tostring(createdStore.identifier) or 'nil')
check('market_delivery_injects_supply_three',
    marketInject ~= nil and marketInject.cargo == 'steel_coil'
        and marketInject.delta == 3 and marketInject.opts.hazard == 0,
    marketInject and ('%s/%s'):format(marketInject.cargo, tostring(marketInject.delta)) or 'nil')

local steelAfterDelivery = getSupply('steel_coil')
local steelPriceAfterDelivery = market.GetPrice('steel_coil')
local steelBasePrice = Config.Market.Commodities.steel_coil.basePrice
check('market_delivery_updates_supply_state',
    steelAfterDelivery.supply == 1.23,
    tostring(steelAfterDelivery.supply))
check('market_delivery_moves_price_down',
    steelPriceAfterDelivery < steelBasePrice,
    ('price=%s base=%s'):format(tostring(steelPriceAfterDelivery), tostring(steelBasePrice)))

-- 重复交付：幂等，不再入仓/注入
local okMarketAgain = deliverQuest(MARKET_CID, MARKET_QID)
check('delivery_is_idempotent',
    okMarketAgain == true and #storageCalls == storageBefore + 1
        and #marketCalls == marketBefore + 1,
    ('storage=%d market=%d'):format(#storageCalls - storageBefore, #marketCalls - marketBefore))

-- 2b. storage：只入仓，不注入
local STORAGE_CID, STORAGE_QID = 'CID_OUTLET_STORAGE', 'quest_outlet_storage'
templates[STORAGE_QID] = makeTemplate(STORAGE_QID, {
    cargo = 'timber', units = 1, weight_kg = 25000, hazard = 0, quality = 100,
    par_min = 18, hard_limit_min = 30, consignee = 'storage',
})
bindQuest(STORAGE_CID, STORAGE_QID)
local storageBeforeStorage = #storageCalls
local marketBeforeStorage = #marketCalls
local okStorageDelivery = deliverQuest(STORAGE_CID, STORAGE_QID)
local storageStore = storageCalls[storageBeforeStorage + 1]
check('storage_delivery_stores_only',
    okStorageDelivery == true and storageStore ~= nil
        and storageStore.orgId == 'trucking_co' and storageStore.item == 'timber'
        and storageStore.amount == 1,
    storageStore and ('%s/%s'):format(storageStore.orgId, storageStore.item) or 'nil')
check('storage_delivery_does_not_inject',
    #marketCalls == marketBeforeStorage,
    ('marketCalls=%d'):format(#marketCalls - marketBeforeStorage))

-- 2c. police_seized：入 lspd 仓、不注入、黑市价结算
local POLICE_CID, POLICE_QID = 'CID_OUTLET_POLICE', 'quest_outlet_police'
templates[POLICE_QID] = makeTemplate(POLICE_QID, {
    cargo = 'fresh_produce', units = 1, weight_kg = 12000, hazard = 1, quality = 100,
    par_min = 15, hard_limit_min = 25, consignee = 'police_seized',
})
bindQuest(POLICE_CID, POLICE_QID)
local storageBeforePolice = #storageCalls
local marketBeforePolice = #marketCalls
local okPoliceDelivery = deliverQuest(POLICE_CID, POLICE_QID)
local policeStore = storageCalls[storageBeforePolice + 1]
check('police_delivery_stores_to_lspd',
    okPoliceDelivery == true and policeStore ~= nil
        and policeStore.orgId == 'lspd' and policeStore.item == 'fresh_produce'
        and policeStore.info.hazard == 1,
    policeStore and ('%s/%s'):format(policeStore.orgId, policeStore.item) or 'nil')
check('police_delivery_does_not_inject',
    #marketCalls == marketBeforePolice,
    ('marketCalls=%d'):format(#marketCalls - marketBeforePolice))

local policeSettlement = BuildLogisticsSettlement(POLICE_CID, POLICE_QID, 1000)
check('police_delivery_black_market_price',
    type(policeSettlement) == 'table' and policeSettlement.outlet == 'police_seized'
        and policeSettlement.baseAmount == 1500
        and policeSettlement.blackMarketBonus == 500
        and policeSettlement.finalAmount == 1500,
    policeSettlement and ('outlet=%s base=%s bonus=%s final=%s'):format(
        tostring(policeSettlement.outlet), tostring(policeSettlement.baseAmount),
        tostring(policeSettlement.blackMarketBonus), tostring(policeSettlement.finalAmount))
        or 'nil')

local marketSettlement = BuildLogisticsSettlement(MARKET_CID, MARKET_QID, 1000)
check('market_delivery_keeps_normal_price',
    type(marketSettlement) == 'table' and marketSettlement.outlet == 'market'
        and marketSettlement.baseAmount == 1000 and marketSettlement.blackMarketBonus == 0,
    marketSettlement and ('outlet=%s base=%s'):format(
        tostring(marketSettlement.outlet), tostring(marketSettlement.baseAmount)) or 'nil')

-- 2d. 拒收：品质 <30 不入仓、不注入
local REJECT_CID, REJECT_QID = 'CID_OUTLET_REJECT', 'quest_outlet_reject'
templates[REJECT_QID] = makeTemplate(REJECT_QID, {
    cargo = 'bridge_beam', units = 1, weight_kg = 80000, hazard = 0, quality = 100,
    par_min = 25, hard_limit_min = 40, consignee = 'market',
})
bindQuest(REJECT_CID, REJECT_QID)
local storageBeforeReject = #storageCalls
local marketBeforeReject = #marketCalls
source = 1  -- net event 处理器读 source 全局
netHandlers['quest:server:cargoDamageResult']({
    questId = REJECT_QID, damagePct = 71, collisionCount = 10,
})
local okReject, msgReject = deliverQuest(REJECT_CID, REJECT_QID)
check('rejected_delivery_does_not_store',
    okReject == false and tostring(msgReject):find('拒收', 1, true) ~= nil
        and #storageCalls == storageBeforeReject and #marketCalls == marketBeforeReject,
    ('ok=%s storage=%d market=%d msg=%s'):format(tostring(okReject),
        #storageCalls - storageBeforeReject, #marketCalls - marketBeforeReject,
        tostring(msgReject)))

-- ==============================================================
-- 输出
-- ==============================================================

local failures = 0
local encoded = {}
for _, row in ipairs(results) do
    if not row.ok then failures = failures + 1 end
    encoded[#encoded + 1] = ('{"name":%q,"ok":%s,"detail":%q}'):format(
        row.name, row.ok and 'true' or 'false', row.detail)
end
io.write(('{"ok":%s,"failed":%d,"results":[%s]}\n'):format(
    failures == 0 and 'true' or 'false', failures, table.concat(encoded, ',')))
os.exit(failures == 0 and 0 or 1)
