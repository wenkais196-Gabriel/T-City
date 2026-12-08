-- euro_logistics_probe.lua — S6a（#584）货单/押金/三层验收的真源码探针
--
-- 用法:
--   lua5.4 euro_logistics_probe.lua <quest_logistics_validators.lua> <quest_settle.lua>
--
-- 做法：不复制实现，直接 load 真实源码；只桩掉 FiveM / QBCore / 实体/市场等外部符号。
-- 输出最后一行是 JSON：{ ok, failed, results = [{ name, ok, detail }] }。
--
-- 覆盖：
--   1. bind 步生成 manifest（字段来自模板 logistics_manifest）；
--   2. 押金真的从银行扣（euro-rental-deposit），重复 bind 不重复扣；
--   3. 押金不足拒绝接单且提示差额；自有车不扣押金；
--   4. 退押金只退一次（euro-rental-deposit-refund）；
--   5. 件数 2/12 → 扣 1/6；品质 50 → 按比例；品质 <30 / 超硬上限 → 拒收；
--   6. 货损+超时合计封顶 40%；
--   7. 件数只认服务端事实：客户端 clientData.units 不能改变 deliveredUnits；
--   8. 交付步才记验收；归还步不记（deliveredAt 不在 cleanup 里）；
--   9. 账单行与 [euro] 结算日志字段一一对应。

local VALIDATORS = arg[1]
local SETTLE = arg[2]
if not VALIDATORS or not SETTLE then
    error('用法: lua5.4 euro_logistics_probe.lua <validators.lua> <settle.lua>')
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
GetVehicleClass = function() return 10 end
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
local cleanup = assert(QuestValidators._validators['validate_rental_cleanup'])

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
            { id = 'step_deliver', type = 'validator', data = {} },
            { id = 'step_unload', type = 'interact', data = { duration = 1000 } },
        },
        logistics_manifest = manifest,
        rewards = { money = { min = 120, max = 120, type = 'bank' } },
    }
    for key, value in pairs(extra or {}) do template[key] = value end
    return template
end

local function bindQuest(citizenid, questId, deposit, bank)
    resetPlayer(citizenid, bank or 1000)
    local ok, msg = bind(1, {
        allowed_classes = { 10 },
        rental_fee_percent = 20,
        rental_deposit = deposit or 0,
    }, { questId = questId, citizenid = citizenid, vehicleNetId = 77 })
    return ok, msg, currentCalls
end

-- ==============================================================
-- 1. manifest + 押金扣/退
-- ==============================================================

local CID = 'CID_MANIFEST'
local QID = 'quest_manifest'
templates[QID] = makeTemplate(QID, {
    cargo = 'steel_coil', units = 12, weight_kg = 24000, hazard = 0,
    quality = 100, par_min = 12, hard_limit_min = 20, consignee = 'market',
}, { entity_tracking = { trailer = { bind_step = 'step_hook' } } })

local okBind, msgBind, callsBind = bindQuest(CID, QID, 500, 1000)
check('manifest_bind_ok', okBind == true, tostring(msgBind))

local manifest = GetLogisticsManifest(CID, QID)
check('manifest_fields',
    manifest ~= nil
        and manifest.cargo == 'steel_coil'
        and manifest.units == 12
        and manifest.weight_kg == 24000
        and manifest.par_min == 12
        and manifest.hard_limit_min == 20
        and manifest.consignee == 'market',
    manifest and ('%s/%d'):format(manifest.cargo, manifest.units) or 'nil')

local binding = GetLogisticsBinding(CID, QID)
check('binding_has_manifest',
    binding ~= nil and binding.manifest ~= nil and binding.manifest.units == 12,
    binding and 'ok' or 'nil')

check('deposit_charged_once',
    #callsBind.remove == 1
        and callsBind.remove[1].account == 'bank'
        and callsBind.remove[1].amount == 500
        and callsBind.remove[1].reason == 'euro-rental-deposit',
    ('n=%d'):format(#callsBind.remove))

local deposit = GetLogisticsDeposit(CID, QID)
check('deposit_state_held',
    deposit ~= nil and deposit.charged == true and deposit.refunded == false
        and deposit.amount == 500,
    deposit and tostring(deposit.amount) or 'nil')

-- 同一 quest 再 bind 一次：货单可重建，但押金绝不重复扣
local okAgain = bind(1, {
    allowed_classes = { 10 }, rental_fee_percent = 20, rental_deposit = 500,
}, { questId = QID, citizenid = CID, vehicleNetId = 77 })
check('deposit_idempotent_on_rebind',
    okAgain == true and #callsBind.remove == 1,
    ('n=%d'):format(#callsBind.remove))

local okRefund, refunded = SettleLogisticsDeposit(CID, QID, 'completed')
check('deposit_refund_once',
    okRefund == true and refunded == 500 and #callsBind.add == 1
        and callsBind.add[1].amount == 500
        and callsBind.add[1].reason == 'euro-rental-deposit-refund',
    ('refund=%s n=%d'):format(tostring(refunded), #callsBind.add))

local okRefund2, refunded2 = SettleLogisticsDeposit(CID, QID, 'failed')
check('deposit_refund_idempotent',
    okRefund2 == true and refunded2 == 0 and #callsBind.add == 1,
    ('refund2=%s n=%d'):format(tostring(refunded2), #callsBind.add))
ClearLogisticsManifest(CID, QID)

-- ==============================================================
-- 2. 押金不足 → 拒绝接单；自有车 → 不扣
-- ==============================================================

local SHORT_CID = 'CID_SHORT'
local SHORT_QID = 'quest_short'
templates[SHORT_QID] = makeTemplate(SHORT_QID, { units = 1, par_min = 10, hard_limit_min = 20, quality = 100 })
local okShort, msgShort, shortCalls = bindQuest(SHORT_CID, SHORT_QID, 500, 100)
check('deposit_shortfall_rejects',
    okShort == false
        and tostring(msgShort):find('还差', 1, true) ~= nil
        and tostring(msgShort):find('400', 1, true) ~= nil,
    tostring(msgShort))
check('deposit_shortfall_no_binding',
    GetLogisticsBinding(SHORT_CID, SHORT_QID) == nil and #shortCalls.remove == 0,
    ('remove=%d'):format(#shortCalls.remove))

local OWNED_CID = 'CID_OWNED'
local OWNED_QID = 'quest_owned'
templates[OWNED_QID] = makeTemplate(OWNED_QID, { units = 1, par_min = 10, hard_limit_min = 20, quality = 100 })
ownedOwner = OWNED_CID
local okOwned, msgOwned, ownedCalls = bindQuest(OWNED_CID, OWNED_QID, 500, 1000)
ownedOwner = nil
local ownedBinding = GetLogisticsBinding(OWNED_CID, OWNED_QID)
check('owned_vehicle_no_deposit',
    okOwned == true and #ownedCalls.remove == 0
        and ownedBinding ~= nil and ownedBinding.rentalDeposit == 0
        and ownedBinding.isRental == false,
    ('remove=%d deposit=%s'):format(#ownedCalls.remove,
        ownedBinding and tostring(ownedBinding.rentalDeposit) or 'nil'))
ClearLogisticsManifest(OWNED_CID, OWNED_QID)

-- ==============================================================
-- 3. 三层验收纯计算
-- ==============================================================

local baseManifest = { units = 12, quality = 100, par_min = 12, hard_limit_min = 20 }

local aUnits = QuestLogistics.ComputeAcceptance(baseManifest, {
    deliveredUnits = 10, damagePct = 0, elapsedMin = 12,
})
check('units_missing_2_of_12_is_sixth',
    math.abs(aUnits.unitsRatio - (2 / 12)) < 1e-9,
    tostring(aUnits.unitsRatio))
local sUnits = QuestLogistics.ComputeSettlement(aUnits, 1200)
check('units_deduction_sixth_of_freight',
    sUnits.damageDeduction == 200 and sUnits.finalAmount == 1000,
    ('dmg=%d final=%d'):format(sUnits.damageDeduction, sUnits.finalAmount))

local aQuality = QuestLogistics.ComputeAcceptance(baseManifest, {
    deliveredUnits = 12, damagePct = 50, elapsedMin = 12,
})
check('quality_50_proportional',
    math.abs(aQuality.cargoRatio - (10 / 60)) < 1e-9 and aQuality.rejected == nil,
    tostring(aQuality.cargoRatio))

local aReject = QuestLogistics.ComputeAcceptance(baseManifest, {
    deliveredUnits = 12, damagePct = 71, elapsedMin = 12,
})
check('quality_below_30_rejects', aReject.rejected == 'cargo_rejected', tostring(aReject.rejected))

local aLate = QuestLogistics.ComputeAcceptance(baseManifest, {
    deliveredUnits = 12, damagePct = 0, elapsedMin = 20.5,
})
check('over_hard_limit_rejects', aLate.rejected == 'delivery_overdue', tostring(aLate.rejected))

local aCap = QuestLogistics.ComputeAcceptance(baseManifest, {
    deliveredUnits = 12, damagePct = 70, elapsedMin = 20,
})
check('cargo_time_deduction_capped_at_40pct',
    (aCap.cargoRatio + aCap.timeRatio) <= 0.4000001,
    tostring(aCap.cargoRatio + aCap.timeRatio))

local aEmpty = QuestLogistics.ComputeAcceptance(baseManifest, {
    deliveredUnits = 0, damagePct = 0, elapsedMin = 12,
})
check('all_units_missing_full_deduction', aEmpty.unitsRatio == 1, tostring(aEmpty.unitsRatio))

-- ==============================================================
-- 4. 件数只认服务端事实（客户端 clientData.units 不生效）
-- ==============================================================

local UNIT_CID = 'CID_UNITS'
local UNIT_QID = 'quest_units'
templates[UNIT_QID] = makeTemplate(UNIT_QID, {
    units = 12, quality = 100, par_min = 12, hard_limit_min = 20,
}, { entity_tracking = { trailer = { bind_step = 'step_hook' } } })
bindQuest(UNIT_CID, UNIT_QID, 0, 1000)
registryTrailerNetId = nil  -- 服务端没有登记到的挂车 → 0 件
local okDelivery = delivery(1, {}, {
    questId = UNIT_QID,
    citizenid = UNIT_CID,
    clientData = { units = 12, deliveredUnits = 12 },  -- 伪造的客户端件数
})
local unitAcceptance = GetLogisticsAcceptance(UNIT_CID, UNIT_QID)
check('delivery_step_completes_without_trailer',
    okDelivery == true and unitAcceptance ~= nil,
    tostring(okDelivery))
check('units_ignore_client_report',
    unitAcceptance ~= nil
        and unitAcceptance.deliveredUnits == 0
        and unitAcceptance.missingUnits == 12,
    unitAcceptance and ('delivered=%d missing=%d'):format(
        unitAcceptance.deliveredUnits, unitAcceptance.missingUnits) or 'nil')

local unitSettlement = BuildLogisticsSettlement(UNIT_CID, UNIT_QID, 120)
check('client_units_cannot_restore_pay',
    unitSettlement ~= nil and unitSettlement.finalAmount == 0,
    unitSettlement and tostring(unitSettlement.finalAmount) or 'nil')
ClearLogisticsManifest(UNIT_CID, UNIT_QID)

-- 货单没写 par_min 时的默认路径（#584）：先 logistics_ext，再按里程推算；
-- 只借用校验器的航空模板没有 manifest/ext → 时效层必须关闭，不能误判航班超时。
local derivedExt = QuestLogistics.BuildManifest({
    logistics_manifest = { units = 2 },
    logistics_ext = { time_limit_min = 7 },
}, 'quest_derive_ext')
check('manifest_par_from_logistics_ext',
    derivedExt.par_min == 7 and derivedExt.hard_limit_min == 12,
    ('par=%s hard=%s'):format(tostring(derivedExt.par_min), tostring(derivedExt.hard_limit_min)))

local derivedDistance = QuestLogistics.BuildManifest({
    logistics_manifest = { units = 2 },
    steps = {
        { data = { coords = { x = 0, y = 0, z = 0 } } },
        { data = { coords = { x = 1500, y = 0, z = 0 } } },
    },
}, 'quest_derive_distance')
check('manifest_par_from_distance',
    derivedDistance.par_min == 3 and derivedDistance.hard_limit_min == 5,
    ('par=%s hard=%s'):format(tostring(derivedDistance.par_min), tostring(derivedDistance.hard_limit_min)))

local aviationManifest = QuestLogistics.BuildManifest({
    steps = {
        { data = { coords = { x = 0, y = 0, z = 0 } } },
        { data = { coords = { x = 1500, y = 0, z = 0 } } },
    },
}, 'aviation_probe')
check('non_manifest_template_disables_time_layer',
    aviationManifest.par_min == 0 and aviationManifest.hard_limit_min == 0,
    ('par=%s hard=%s'):format(tostring(aviationManifest.par_min), tostring(aviationManifest.hard_limit_min)))

-- ==============================================================
-- 5. 交付步记验收；归还步不记
-- ==============================================================

local CLEAN_CID = 'CID_CLEAN'
local CLEAN_QID = 'quest_clean'
templates[CLEAN_QID] = makeTemplate(CLEAN_QID, { units = 1, quality = 100, par_min = 10, hard_limit_min = 20 })
bindQuest(CLEAN_CID, CLEAN_QID, 0, 1000)
local okCleanup = cleanup(1, {}, { questId = CLEAN_QID, citizenid = CLEAN_CID })
check('cleanup_step_does_not_record_acceptance',
    okCleanup == true and GetLogisticsAcceptance(CLEAN_CID, CLEAN_QID) == nil
        and GetLogisticsDeliveryTime(CLEAN_CID, CLEAN_QID) == nil,
    tostring(okCleanup))
ClearLogisticsManifest(CLEAN_CID, CLEAN_QID)

local DELIVER_CID = 'CID_DELIVER'
local DELIVER_QID = 'quest_deliver'
templates[DELIVER_QID] = makeTemplate(DELIVER_QID, { units = 1, quality = 100, par_min = 10, hard_limit_min = 20 })
bindQuest(DELIVER_CID, DELIVER_QID, 0, 1000)
local okDeliver = delivery(1, {}, { questId = DELIVER_QID, citizenid = DELIVER_CID })
local deliverAcceptance = GetLogisticsAcceptance(DELIVER_CID, DELIVER_QID)
check('delivery_step_records_acceptance',
    okDeliver == true and deliverAcceptance ~= nil and deliverAcceptance.rejected == nil
        and GetLogisticsDeliveryTime(DELIVER_CID, DELIVER_QID) ~= nil,
    tostring(okDeliver))
ClearLogisticsManifest(DELIVER_CID, DELIVER_QID)

-- ==============================================================
-- 5b. 超 hard_limit → 交付步拒收；manager 会退押金（这里直接验退款函数）
-- ==============================================================

local LATE_CID = 'CID_LATE'
local LATE_QID = 'quest_late'
templates[LATE_QID] = makeTemplate(LATE_QID, {
    units = 1, quality = 100, par_min = 10, hard_limit_min = 20,
})

local realOsTime = os.time
local fakeNow = 1700000000
os.time = function() return fakeNow end
local okLateBind, _, lateCalls = bindQuest(LATE_CID, LATE_QID, 500, 1000)
os.time = function() return fakeNow + 21 * 60 end
local okLate, msgLate = delivery(1, {}, { questId = LATE_QID, citizenid = LATE_CID })
os.time = realOsTime

local lateAcceptance = GetLogisticsAcceptance(LATE_CID, LATE_QID)
check('hard_limit_delivery_rejected',
    okLateBind == true and okLate == false
        and tostring(msgLate):find('拒收', 1, true) ~= nil,
    tostring(msgLate))
check('hard_limit_acceptance_marks_reject',
    lateAcceptance ~= nil and lateAcceptance.rejected == 'delivery_overdue'
        and lateAcceptance.elapsedMin > 20,
    lateAcceptance and tostring(lateAcceptance.elapsedMin) or 'nil')

local okLateRefund, lateRefund = SettleLogisticsDeposit(LATE_CID, LATE_QID, 'delivery_overdue')
check('hard_limit_deposit_refunded',
    okLateRefund == true and lateRefund == 500 and #lateCalls.add == 1,
    ('refund=%s n=%d'):format(tostring(lateRefund), #lateCalls.add))
ClearLogisticsManifest(LATE_CID, LATE_QID)

-- ==============================================================
-- 6. 账单行 ↔ 日志字段一一对应
-- ==============================================================

local billAcceptance = QuestLogistics.ComputeAcceptance(baseManifest, {
    deliveredUnits = 10, damagePct = 50, elapsedMin = 17,
})
local billSettlement = QuestLogistics.ComputeSettlement(billAcceptance, 1200, {
    charge = 500, refund = 500,
})
local receipt = QuestSettle.ComputeFreight(billSettlement)
local fields = QuestLogistics.SettlementFields(billSettlement)

local function rowOf(id)
    for _, row in ipairs(receipt.rows) do
        if row.id == id then return row end
    end
    return nil
end

local freightRow = rowOf('freight')
local damageRow = rowOf('damage')
local timeRow = rowOf('time_deduction')
local chargeRow = rowOf('deposit_charge')
local refundRow = rowOf('deposit_refund')

check('bill_rows_exist',
    freightRow ~= nil and damageRow ~= nil and timeRow ~= nil
        and chargeRow ~= nil and refundRow ~= nil,
    receipt.rows[1] and tostring(#receipt.rows) or '0')
check('bill_freight_matches_field',
    freightRow ~= nil and freightRow.amount == 1200
        and fields:find('运费=$1200', 1, true) ~= nil,
    fields)
check('bill_damage_matches_field',
    damageRow ~= nil and math.abs(damageRow.amount) == billSettlement.damageDeduction
        and fields:find(('货损扣减=$%d'):format(billSettlement.damageDeduction), 1, true) ~= nil,
    ('row=%s field=%s'):format(damageRow and tostring(damageRow.amount) or 'nil', fields))
check('bill_time_matches_field',
    timeRow ~= nil and math.abs(timeRow.amount) == billSettlement.timeDeduction
        and fields:find(('超时扣减=$%d'):format(billSettlement.timeDeduction), 1, true) ~= nil,
    ('row=%s field=%s'):format(timeRow and tostring(timeRow.amount) or 'nil', fields))
check('bill_deposit_matches_field',
    chargeRow ~= nil and refundRow ~= nil
        and math.abs(chargeRow.amount) == 500 and refundRow.amount == 500
        and fields:find('押金扣除=$500', 1, true) ~= nil
        and fields:find('押金退回=$500', 1, true) ~= nil,
    fields)
check('bill_net_matches_field',
    receipt.net == billSettlement.finalAmount
        and fields:find(('净=$%d'):format(billSettlement.finalAmount), 1, true) ~= nil,
    ('net=%s field=%s'):format(tostring(receipt.net), fields))

local cleanSettlement = QuestLogistics.ComputeSettlement(
    QuestLogistics.ComputeAcceptance(baseManifest, {
        deliveredUnits = 12, damagePct = 0, elapsedMin = 12,
    }), 1200, { charge = 0, refund = 0 })
local cleanFields = QuestLogistics.SettlementFields(cleanSettlement)
check('untouched_deductions_log_none',
    cleanFields:find('货损扣减=none', 1, true) ~= nil
        and cleanFields:find('超时扣减=none', 1, true) ~= nil
        and cleanFields:find('押金扣除=none', 1, true) ~= nil
        and cleanFields:find('押金退回=none', 1, true) ~= nil,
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
