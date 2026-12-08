-- euro_risk_probe.lua — S6c（#586）超载罚款 / 危险品许可 / 保险的真源码探针
--
-- 用法:
--   lua5.4 euro_risk_probe.lua <quest_logistics_validators.lua> <quest_settle.lua>
--
-- 做法：不复制实现，直接 load 真实源码；只桩掉 FiveM / QBCore / 实体等外部符号。
-- 输出最后一行是 JSON：{ ok, failed, results = [{ name, ok, detail }] }。
--
-- 覆盖：
--   1. 载重上限表（max_weight_kg / class_limits）从模板进 manifest；
--   2. 超载罚款 = ceil(超载 kg / 1000) × 路线 km × $3；未超载 / 未知车型不罚；
--   3. 罚款在结算扣，账单新增「超载罚款」行；
--   4. 保险勾选写进 manifest.insured=true；保费 = 运费 8%；货损扣减减半；
--   5. 拒收时运费为 0，不叠超载罚款/保费；
--   6. 结算日志字段与账单行一一对应（含新增两行）。

local VALIDATORS = arg[1]
local SETTLE = arg[2]
if not VALIDATORS or not SETTLE then
    error('用法: lua5.4 euro_risk_probe.lua <validators.lua> <settle.lua>')
end

local function readFile(path)
    local file = assert(io.open(path, 'r'))
    local text = file:read('a')
    file:close()
    return text
end

-- ==============================================================
-- 外部依赖桩
-- ==============================================================

local players = {}
local currentCalls = { remove = {}, add = {}, money = { bank = 0 } }
local templates = {}
local netHandlers = {}
local ownedOwner = nil
local registryTrailerNetId = nil
local trailerAttachedNetId = 77
local trailerNetworkId = 77
local vehicleClass = 10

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
    currentCalls = { remove = removeCalls, add = addCalls, money = money }
    return players[1], currentCalls
end

local qbCore = {
    Functions = {
        GetPlayer = function(src) return players[src] end,
        GetPlayerByCitizenId = function(citizenid)
            for _, player in pairs(players) do
                if player.PlayerData.citizenid == citizenid then return player end
            end
            return nil
        end,
    },
}

exports = setmetatable({}, {
    __index = function(_, resource)
        if resource == 'qb-core' then
            return { GetCoreObject = function() return qbCore end }
        end
        return nil
    end,
})

QuestValidators = {
    _validators = {},
    Register = function(id, fn) QuestValidators._validators[id] = fn end,
}

AddEventHandler = function() end
RegisterNetEvent = function(name, fn) netHandlers[name] = fn end
TriggerClientEvent = function() end
GetPlayers = function() return { 1 } end
SetTimeout = function() return 0 end
KeyManager = { GetOwner = function() return ownedOwner end }
MySQL = nil
QuestMoney = function(value) return tostring(value) end
QuestRegistry = { GetTemplate = function(id) return templates[id] end }
QuestManager = { _resolvedTemplates = {}, FailQuest = function() end }
QuestCache = {
    GetActiveQuests = function() return {} end,
    SetActiveQuests = function() end,
}
QuestDB = { LogEvent = function() end }

NetworkGetEntityFromNetworkId = function(netId) return 1000 + (tonumber(netId) or 0) end
DoesEntityExist = function() return true end
GetVehicleNumberPlateText = function() return 'TEST123' end
NetworkGetNetworkIdFromEntity = function() return trailerNetworkId end
GetEntityModel = function() return 1 end
GetVehicleClass = function() return vehicleClass end
GetPlayerPed = function() return 1 end
GetVehiclePedIsIn = function() return 77 end
GetVehicleTrailerVehicle = function() return trailerAttachedNetId end
SetVehicleDoorsLocked = function() end
SetVehicleEngineOn = function() end
SetVehicleHasBeenOwnedByPlayer = function() end
DeleteEntity = function() end
GetVehicleFuelLevel = function() return 100 end

QuestEntityRegistry = {
    GetNetId = function() return registryTrailerNetId end,
    IsRecycled = function() return false end,
}

-- print 在源码加载期会打很多行；先静音，结果用 io.write 输出 JSON。
local realPrint = print
print = function() end

assert(load(readFile(VALIDATORS), '@quest_logistics_validators'))()
assert(load(readFile(SETTLE), '@quest_settle'))()
print = realPrint

local bind = assert(QuestValidators._validators['validate_logistics_vehicle'])
local delivery = assert(QuestValidators._validators['validate_delivery_arrival'])

-- ==============================================================
-- 断言收集
-- ==============================================================

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = { name = name, ok = ok == true, detail = detail or '' }
end

local function makeTemplate(id, manifest, extra)
    local template = {
        id = id,
        steps = {
            { id = 'step_bind', type = 'validator', data = { coords = { x = 0.0, y = 0.0, z = 0.0 } } },
            { id = 'step_load', type = 'interact', data = { duration = 1000 } },
            { id = 'step_deliver', type = 'validator', data = { coords = { x = 1000.0, y = 0.0, z = 0.0 } } },
            { id = 'step_unload', type = 'interact', data = { duration = 1000 } },
        },
        logistics_manifest = manifest,
        rewards = { money = { min = 120, max = 120, type = 'bank' } },
    }
    for key, value in pairs(extra or {}) do template[key] = value end
    return template
end

local function bindQuest(citizenid, questId, deposit, bank, class)
    resetPlayer(citizenid, bank or 1000)
    vehicleClass = class or 10
    local ok, msg = bind(1, {
        allowed_classes = { 10, 11 },
        rental_fee_percent = 20,
        rental_deposit = deposit or 0,
    }, { questId = questId, citizenid = citizenid, vehicleNetId = 77 })
    return ok, msg, currentCalls
end

-- ==============================================================
-- 1. 载重上限表进 manifest + 超载罚款纯计算
-- ==============================================================

local OVER_CID = 'CID_OVER'
local OVER_QID = 'quest_overload'
templates[OVER_QID] = makeTemplate(OVER_QID, {
    cargo = 'bridge_beam', units = 1, weight_kg = 80000,
    max_weight_kg = 60000, class_limits = { [10] = 60000, [11] = 12000 },
    hazard = 0, quality = 100, par_min = 10, hard_limit_min = 20, consignee = 'market',
})

local okOverBind, msgOverBind = bindQuest(OVER_CID, OVER_QID, 0, 1000, 10)
local overManifest = GetLogisticsManifest(OVER_CID, OVER_QID)
check('manifest_carries_weight_limits',
    okOverBind == true and overManifest ~= nil
        and overManifest.max_weight_kg == 60000
        and type(overManifest.class_limits) == 'table'
        and overManifest.class_limits[10] == 60000
        and overManifest.class_limits[11] == 12000,
    overManifest and ('max=%s'):format(tostring(overManifest.max_weight_kg)) or 'nil')

check('route_km_estimated_at_bind',
    QuestLogistics.EstimateRouteKm(templates[OVER_QID]) == 1.4,
    tostring(QuestLogistics.EstimateRouteKm(templates[OVER_QID])))

local overAcceptance = QuestLogistics.ComputeAcceptance(overManifest, {
    deliveredUnits = 1, damagePct = 0, elapsedMin = 5,
    distanceKm = 1.4, vehicleClass = 10,
})
check('overload_fine_per_tonne_km',
    overAcceptance.overloadKg == 20000
        and overAcceptance.overloadTonnes == 20
        and overAcceptance.overloadFine == 84,
    ('excess=%s tonnes=%s fine=%s'):format(
        tostring(overAcceptance.overloadKg), tostring(overAcceptance.overloadTonnes),
        tostring(overAcceptance.overloadFine)))

local underAcceptance = QuestLogistics.ComputeAcceptance({
    weight_kg = 10000, max_weight_kg = 60000, class_limits = { [10] = 60000 },
    units = 1, quality = 100, par_min = 10, hard_limit_min = 20,
}, { deliveredUnits = 1, damagePct = 0, elapsedMin = 5, distanceKm = 1.4, vehicleClass = 10 })
check('no_fine_when_under_limit',
    underAcceptance.overloadKg == 0 and underAcceptance.overloadFine == 0,
    ('excess=%s fine=%s'):format(
        tostring(underAcceptance.overloadKg), tostring(underAcceptance.overloadFine)))

-- 不足 1,000 kg 按比例：超载 500 kg × 2 km × $3 = $3（不是按整档 $6）。
local partialAcceptance = QuestLogistics.ComputeAcceptance({
    weight_kg = 10500, max_weight_kg = 10000, class_limits = { [10] = 10000 },
    units = 1, quality = 100, par_min = 10, hard_limit_min = 20,
}, { deliveredUnits = 1, damagePct = 0, elapsedMin = 5, distanceKm = 2.0, vehicleClass = 10 })
check('overload_fine_prorates_partial_tonnes',
    partialAcceptance.overloadKg == 500 and partialAcceptance.overloadFine == 3,
    ('excess=%s fine=%s'):format(
        tostring(partialAcceptance.overloadKg), tostring(partialAcceptance.overloadFine)))

-- 未知车型（没有 bind 记录/服务端取不到 class）：取表内最大值，按最宽松上限判定。
local unknownAcceptance = QuestLogistics.ComputeAcceptance(overManifest, {
    deliveredUnits = 1, damagePct = 0, elapsedMin = 5, distanceKm = 1.4,
})
check('unknown_vehicle_class_uses_max_limit',
    unknownAcceptance.maxWeightKg == 60000
        and unknownAcceptance.overloadKg == 20000
        and unknownAcceptance.overloadFine == 84,
    ('limit=%s excess=%s fine=%s'):format(
        tostring(unknownAcceptance.maxWeightKg), tostring(unknownAcceptance.overloadKg),
        tostring(unknownAcceptance.overloadFine)))

local class11Acceptance = QuestLogistics.ComputeAcceptance(overManifest, {
    deliveredUnits = 1, damagePct = 0, elapsedMin = 5, distanceKm = 1.4, vehicleClass = 11,
})
check('class_limits_are_per_vehicle_class',
    class11Acceptance.maxWeightKg == 12000 and class11Acceptance.overloadKg == 68000
        and class11Acceptance.overloadFine == 286,
    ('limit=%s excess=%s fine=%s'):format(
        tostring(class11Acceptance.maxWeightKg), tostring(class11Acceptance.overloadKg),
        tostring(class11Acceptance.overloadFine)))

-- ==============================================================
-- 2. 结算扣罚款 + 账单行
-- ==============================================================

local okOverDelivery = delivery(1, {}, { questId = OVER_QID, citizenid = OVER_CID })
local overSettlement = BuildLogisticsSettlement(OVER_CID, OVER_QID, 200)
check('settlement_deducts_overload_fine',
    okOverDelivery == true and overSettlement ~= nil
        and overSettlement.overloadFine == 84
        and overSettlement.finalAmount == 116,
    overSettlement and ('fine=%s final=%s'):format(
        tostring(overSettlement.overloadFine), tostring(overSettlement.finalAmount)) or 'nil')

local overReceipt = QuestSettle.ComputeFreight(overSettlement)
local function rowOf(receipt, id)
    for _, row in ipairs(receipt.rows) do
        if row.id == id then return row end
    end
    return nil
end
local overRow = rowOf(overReceipt, 'overload_fine')
check('bill_has_overload_row',
    overRow ~= nil and overRow.label == '超载罚款'
        and math.abs(overRow.amount) == 84,
    overRow and tostring(overRow.amount) or 'nil')
local overFields = QuestLogistics.SettlementFields(overSettlement)
check('settlement_fields_match_overload_bill',
    overFields:find('超载罚款=$84', 1, true) ~= nil
        and overFields:find(('净=$%d'):format(overSettlement.finalAmount), 1, true) ~= nil,
    overFields)
ClearLogisticsManifest(OVER_CID, OVER_QID)

-- ==============================================================
-- 3. 保险：勾选 → manifest.insured；保费 8%；货损扣减减半
-- ==============================================================

local INS_CID = 'CID_INSURED'
local INS_QID = 'quest_insured'
templates[INS_QID] = makeTemplate(INS_QID, {
    cargo = 'fresh_produce', units = 12, weight_kg = 12000,
    max_weight_kg = 16000, class_limits = { [10] = 16000 },
    hazard = 1, quality = 100, par_min = 10, hard_limit_min = 20, consignee = 'market',
})

SetLogisticsInsurance(INS_CID, INS_QID, true)
local okInsBind = bindQuest(INS_CID, INS_QID, 0, 1000, 10)
local insManifest = GetLogisticsManifest(INS_CID, INS_QID)
check('insured_choice_written_to_manifest',
    okInsBind == true and insManifest ~= nil and insManifest.insured == true,
    insManifest and tostring(insManifest.insured) or 'nil')

-- 直接喂验收比例：缺 2/12 + 品质扣减，验「减半」只作用在货损（缺件+品质）上。
local insAcceptance = QuestLogistics.ComputeAcceptance(insManifest, {
    deliveredUnits = 10, damagePct = 50, elapsedMin = 5,
    distanceKm = 1.4, vehicleClass = 10,
})
local insSettlement = QuestLogistics.ComputeSettlement(insAcceptance, 1200, nil, {
    insured = true,
    overloadFine = insAcceptance.overloadFine,
})
-- 未保险时：缺件 2/12 = $200、品质 50 → (60-50)/60 = $200，合计 $400。
-- 保险后两项各减半 = $100 + $100 = $200；保费 = $1200 × 8% = $96。
check('insurance_premium_is_eight_percent',
    insSettlement.insurancePremium == 96 and insSettlement.insured == true,
    ('premium=%s'):format(tostring(insSettlement.insurancePremium)))
check('insurance_halves_damage_deduction',
    insSettlement.damageDeduction == 200
        and insSettlement.unitsDeduction == 100
        and insSettlement.cargoDeduction == 100,
    ('damage=%s units=%s cargo=%s'):format(
        tostring(insSettlement.damageDeduction), tostring(insSettlement.unitsDeduction),
        tostring(insSettlement.cargoDeduction)))
check('insurance_applies_at_settlement',
    insSettlement.finalAmount == 1200 - 200 - 96,
    tostring(insSettlement.finalAmount))

local uninsuredAcceptance = QuestLogistics.ComputeAcceptance(insManifest, {
    deliveredUnits = 10, damagePct = 50, elapsedMin = 5,
    distanceKm = 1.4, vehicleClass = 10,
})
local uninsuredSettlement = QuestLogistics.ComputeSettlement(uninsuredAcceptance, 1200, nil, {
    insured = false,
    overloadFine = uninsuredAcceptance.overloadFine,
})
check('uninsured_keeps_full_deduction',
    uninsuredSettlement.damageDeduction == 400
        and uninsuredSettlement.insurancePremium == 0
        and uninsuredSettlement.finalAmount == 800,
    ('damage=%s premium=%s final=%s'):format(
        tostring(uninsuredSettlement.damageDeduction),
        tostring(uninsuredSettlement.insurancePremium),
        tostring(uninsuredSettlement.finalAmount)))

local insReceipt = QuestSettle.ComputeFreight(insSettlement)
local insuranceRow = rowOf(insReceipt, 'insurance')
check('bill_has_insurance_row',
    insuranceRow ~= nil and insuranceRow.label == '保险费'
        and math.abs(insuranceRow.amount) == 96,
    insuranceRow and tostring(insuranceRow.amount) or 'nil')
check('bill_insurance_net_matches_settlement',
    insReceipt.net == insSettlement.finalAmount,
    ('net=%s settlement=%s'):format(tostring(insReceipt.net), tostring(insSettlement.finalAmount)))

ClearLogisticsManifest(INS_CID, INS_QID)
check('insurance_choice_cleared_with_manifest',
    GetLogisticsInsurance(INS_CID, INS_QID) == false, 'clear')

-- 未勾选保险：manifest.insured 必须是 false（结算也不会扣保费）。
local PLAIN_CID = 'CID_PLAIN'
local PLAIN_QID = 'quest_plain'
templates[PLAIN_QID] = makeTemplate(PLAIN_QID, {
    cargo = 'fresh_produce', units = 1, weight_kg = 12000,
    max_weight_kg = 16000, class_limits = { [10] = 16000 },
    hazard = 0, quality = 100, par_min = 10, hard_limit_min = 20, consignee = 'market',
})
bindQuest(PLAIN_CID, PLAIN_QID, 0, 1000, 10)
local plainManifest = GetLogisticsManifest(PLAIN_CID, PLAIN_QID)
check('uninsured_manifest_defaults_false',
    plainManifest ~= nil and plainManifest.insured == false,
    plainManifest and tostring(plainManifest.insured) or 'nil')
ClearLogisticsManifest(PLAIN_CID, PLAIN_QID)

-- ==============================================================
-- 4. 拒收：运费归零，不叠罚款/保费
-- ==============================================================

local REJ_CID = 'CID_REJECT'
local REJ_QID = 'quest_reject'
SetLogisticsInsurance(REJ_CID, REJ_QID, true)
templates[REJ_QID] = makeTemplate(REJ_QID, {
    cargo = 'fresh_produce', units = 1, weight_kg = 12000,
    max_weight_kg = 16000, class_limits = { [10] = 16000 },
    hazard = 1, quality = 100, par_min = 10, hard_limit_min = 20, consignee = 'market',
})
bindQuest(REJ_CID, REJ_QID, 0, 1000, 10)
local rejManifest = GetLogisticsManifest(REJ_CID, REJ_QID)
local rejAcceptance = QuestLogistics.ComputeAcceptance(rejManifest, {
    deliveredUnits = 1, damagePct = 100, elapsedMin = 5,
    distanceKm = 1.4, vehicleClass = 10,
})
local rejSettlement = QuestLogistics.ComputeSettlement(rejAcceptance, 1200, nil, {
    insured = true,
    overloadFine = 999,
})
check('rejected_run_has_no_fine_or_premium',
    rejAcceptance.rejected == 'cargo_rejected'
        and rejSettlement.finalAmount == 0
        and rejSettlement.overloadFine == 0
        and rejSettlement.insurancePremium == 0,
    ('rejected=%s final=%s fine=%s premium=%s'):format(
        tostring(rejAcceptance.rejected), tostring(rejSettlement.finalAmount),
        tostring(rejSettlement.overloadFine), tostring(rejSettlement.insurancePremium)))
ClearLogisticsManifest(REJ_CID, REJ_QID)

-- ==============================================================
-- 5. 未触发时日志写 none（账单行不亮）
-- ==============================================================

local cleanAcceptance = QuestLogistics.ComputeAcceptance({
    units = 1, quality = 100, par_min = 10, hard_limit_min = 20,
    weight_kg = 1000, max_weight_kg = 1000, class_limits = { [10] = 1000 },
}, { deliveredUnits = 1, damagePct = 0, elapsedMin = 5, distanceKm = 1.4, vehicleClass = 10 })
local cleanSettlement = QuestLogistics.ComputeSettlement(cleanAcceptance, 100, nil, {
    insured = false,
})
local cleanFields = QuestLogistics.SettlementFields(cleanSettlement)
check('untouched_fine_and_premium_log_none',
    cleanFields:find('超载罚款=none', 1, true) ~= nil
        and cleanFields:find('保险费=none', 1, true) ~= nil,
    cleanFields)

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
