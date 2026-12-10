-- euro_city_probe.lua — S6e（#588）城市关系的真源码探针
--
-- 用法:
--   lua5.4 euro_city_probe.lua <validators.lua> <tiers.lua> <city.lua>
--
-- 做法：不复制实现，直接 load 真实源码；只桩掉 FiveM / QBCore / DB / 实体。
-- 输出最后一行是 JSON：{ ok, failed, results = [{ name, ok, detail }] }。
--
-- 覆盖：
--   1. 路检触发条件（超载 / 危险品无证 / 罚没 / 普通不触发）；
--   2. 罚没单只派一次警、同一单去重、玩家级 10 分钟冷却；
--   3. heat metadata 写入/读取，heat 提高抽查概率；
--   4. 代运：押金 A 退 B 扣、里程从转移点重新计（不是原点）、每单最多一次；
--   5. 劫货：PVE 单拒绝；黑市单作废且押金不退；
--   6. 挂车 state bag：PVE hijackable=false，黑市 true。

local VALIDATORS = arg[1]
local TIERS = arg[2]
local CITY = arg[3]
if not VALIDATORS or not TIERS or not CITY then
    error('用法: lua5.4 euro_city_probe.lua <validators> <tiers> <city>')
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

local fakeTime = 1000
local realTime = os.time
os.time = function() return fakeTime end

local players = {}
local coordsBySource = {
    [1] = { x = 0.0, y = 0.0, z = 0.0 },
    [2] = { x = 5000.0, y = 0.0, z = 0.0 },
    [3] = { x = 6000.0, y = 0.0, z = 0.0 },
}

local function makePlayer(source, citizenid, bank, rep)
    local money = { bank = bank or 0, cash = 0 }
    local player = {}
    player.PlayerData = {
        source = source,
        citizenid = citizenid,
        money = money,
        metadata = { rep = { trucker = rep or 0 } },
        job = {
            name = 'unemployed', label = 'Civilian', type = 'none',
            grade = { name = 'Freelancer', level = 0 },
        },
    }
    player.Functions = {
        RemoveMoney = function(account, amount, reason)
            if (money[account] or 0) < amount then return false end
            money[account] = money[account] - amount
            player.lastRemove = { account = account, amount = amount, reason = reason }
            return true
        end,
        AddMoney = function(account, amount, reason)
            money[account] = (money[account] or 0) + amount
            player.lastAdd = { account = account, amount = amount, reason = reason }
            return true
        end,
        SetMetaData = function(key, value)
            player.PlayerData.metadata[key] = value
            return true
        end,
        GetRep = function(key)
            return player.PlayerData.metadata.rep[key] or 0
        end,
    }
    players[source] = player
    return player
end

makePlayer(1, 'CID_A', 1000, 0)
makePlayer(2, 'CID_B', 1000, 5000)
makePlayer(3, 'CID_C', 1000, 5000)

local licenses = {
    [1] = { heavy = true, hazmat = true, driver = true },
    [2] = { heavy = true, hazmat = true, driver = true },
    [3] = { heavy = true, hazmat = true, driver = true },
}

local qbCore = {
    Functions = {
        GetPlayer = function(source) return players[tonumber(source)] end,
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
        elseif resource == 'custom-certificates' then
            return {
                HasLicense = function(_, source, licenseType)
                    local row = licenses[tonumber(source)]
                    return row ~= nil and row[licenseType] == true
                end,
            }
        end
        return nil
    end,
})

local handledEvents = {}
AddEventHandler = function(name, fn) handledEvents[name] = fn end
RegisterNetEvent = function(name, fn) handledEvents[name] = fn end
RegisterCommand = function() end
TriggerClientEvent = function() end
SetTimeout = function(_, fn) if type(fn) == 'function' then fn() end end
GetPlayers = function() return { 1, 2, 3 } end
GetPlayerPed = function(source) return tonumber(source) or 0 end
GetEntityCoords = function(ped)
    return coordsBySource[tonumber(ped)] or { x = 0.0, y = 0.0, z = 0.0 }
end
NetworkGetEntityFromNetworkId = function(netId) return 500 + (tonumber(netId) or 0) end
DoesEntityExist = function() return true end
NetworkGetNetworkIdFromEntity = function() return 77 end
GetVehicleNumberPlateText = function() return 'TEST123' end
GetEntityModel = function() return 1 end
GetVehicleClass = function() return 10 end
GetVehiclePedIsIn = function() return 77 end
GetVehicleTrailerVehicle = function() return 77 end
KeyManager = { GetOwner = function() return nil end }
MySQL = nil
QuestMoney = function(value) return tostring(value) end
GetResourceState = function() return 'started' end
json = { encode = function(value) return tostring(value) end }

local entityStates = {}
Entity = function(handle)
    entityStates[handle] = entityStates[handle] or { state = {} }
    return entityStates[handle]
end

local templates = {}
QuestRegistry = {
    GetTemplate = function(id) return templates[id] end,
    GetAllIds = function()
        local ids = {}
        for id in pairs(templates) do ids[#ids + 1] = id end
        table.sort(ids)
        return ids
    end,
}

local activeQuests = {}
local currentSteps = {}
local failCalls = {}
QuestManager = {
    _resolvedTemplates = {},
    _currentSteps = {},
    GetQuestStep = function(source, questId)
        return currentSteps[source] and currentSteps[source][questId] or nil
    end,
    IsQuestActive = function(source, questId)
        return activeQuests[source] and activeQuests[source][questId] == true
    end,
    GetActiveQuests = function(source)
        local rows = {}
        for questId, active in pairs(activeQuests[source] or {}) do
            if active then rows[#rows + 1] = { quest_id = questId } end
        end
        return rows
    end,
    FailQuest = function(source, questId, reason)
        failCalls[#failCalls + 1] = { source = source, questId = questId, reason = reason }
        return true
    end,
}

local cache = {}
QuestCache = {
    GetActiveQuests = function(citizenid) return cache[citizenid] or {} end,
    SetActiveQuests = function(citizenid, quests) cache[citizenid] = quests end,
}

local dbCalls = {}
QuestDB = {
    LogEvent = function(citizenid, questId, eventType)
        dbCalls[#dbCalls + 1] = { citizenid = citizenid, questId = questId, eventType = eventType }
    end,
    AbandonQuest = function() return true end,
    CreateQuest = function() return true end,
}

local triggerEvents = {}
TriggerEvent = function(name, first, second)
    triggerEvents[#triggerEvents + 1] = { name = name, first = first, second = second }
end

QuestValidators = {
    _validators = {},
    Register = function(id, fn) QuestValidators._validators[id] = fn end,
}

local registryNetIds = {}
QuestEntityRegistry = {
    GetNetId = function(citizenid, questId, entityType)
        return registryNetIds[citizenid .. '_' .. questId .. '_' .. entityType]
    end,
    TransferOwner = function(from, to, questId)
        local key = from .. '_' .. questId .. '_trailer'
        if registryNetIds[key] then
            registryNetIds[to .. '_' .. questId .. '_trailer'] = registryNetIds[key]
            registryNetIds[key] = nil
            return true
        end
        return false
    end,
}

QuestNodes = { ExecuteNode = function() end }

-- print 在源码加载期会打很多行；先静音，结果用 io.write 输出 JSON。
local realPrint = print
print = function() end

assert(load(readFile(VALIDATORS), '@quest_logistics_validators'))()
assert(load(readFile(TIERS), '@quest_logistics_tiers'))()
assert(load(readFile(CITY), '@quest_logistics_city'))()
print = realPrint

local bind = assert(QuestValidators._validators['validate_logistics_vehicle'])

-- ==============================================================
-- 断言收集
-- ==============================================================

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = { name = name, ok = ok == true, detail = detail or '' }
end

local function stepsFor()
    return {
        { id = 'step_bind', type = 'validator', data = { coords = { x = 0.0, y = 0.0, z = 0.0 } } },
        { id = 'step_load', type = 'interact', data = { coords = { x = 0.0, y = 0.0, z = 0.0 }, duration = 1000 } },
        {
            id = 'step_deliver', type = 'validator',
            data = {
                coords = { x = 1000.0, y = 0.0, z = 0.0 },
                destCoords = { x = 1000.0, y = 0.0, z = 0.0 },
                validator_id = 'validate_delivery_arrival',
            },
        },
        { id = 'step_unload', type = 'interact', data = { coords = { x = 1000.0, y = 0.0, z = 0.0 }, duration = 1000 } },
    }
end

local function makeTemplate(id, manifest, extra)
    local template = {
        id = id,
        title = id,
        level = 1,
        logistics_tier = 'apprentice',
        steps = stepsFor(),
        logistics_manifest = manifest,
        conditions = { cooldown_hours = 0, min_license = 'heavy' },
        rewards = { money = { min = 120, max = 120, type = 'bank' } },
    }
    for key, value in pairs(extra or {}) do template[key] = value end
    return template
end

templates.q_steel = makeTemplate('q_steel', {
    cargo = 'steel_coil', units = 12, weight_kg = 24000,
    max_weight_kg = 32000, class_limits = { [10] = 32000 },
    hazard = 0, quality = 100, par_min = 12, hard_limit_min = 20, consignee = 'market',
})

templates.q_black = makeTemplate('q_black', {
    cargo = 'seized_goods', units = 1, weight_kg = 18000,
    max_weight_kg = 22000, class_limits = { [10] = 22000 },
    hazard = 0, quality = 100, par_min = 20, hard_limit_min = 32, consignee = 'police_seized',
}, { hijackable = true })

templates.q_steel_pve = makeTemplate('q_steel_pve', {
    cargo = 'steel_coil', units = 12, weight_kg = 24000,
    max_weight_kg = 32000, class_limits = { [10] = 32000 },
    hazard = 0, quality = 100, par_min = 12, hard_limit_min = 20, consignee = 'market',
})

local function bindQuest(source, citizenid, questId)
    activeQuests[source] = activeQuests[source] or {}
    activeQuests[source][questId] = true
    currentSteps[source] = currentSteps[source] or {}
    currentSteps[source][questId] = 'step_deliver'
    return bind(source, {
        allowed_classes = { 10, 11 },
        rental_fee_percent = 20,
        rental_deposit = 500,
    }, { questId = questId, citizenid = citizenid, vehicleNetId = 77 })
end

-- ==============================================================
-- 1. 路检触发条件（纯计算）
-- ==============================================================

local overloadManifest = {
    cargo = 'bridge_beam', units = 1, weight_kg = 80000,
    max_weight_kg = 60000, class_limits = { [10] = 60000 },
    hazard = 0, quality = 100, consignee = 'market',
}
check('road_check_reason_overload',
    QuestLogisticsCity.RoadCheckReason(overloadManifest, { vehicleClass = 10 }) == 'overload',
    tostring(QuestLogisticsCity.RoadCheckReason(overloadManifest, { vehicleClass = 10 })))

local hazardManifest = {
    cargo = 'aviation_fuel', units = 1, weight_kg = 30000,
    max_weight_kg = 34000, class_limits = { [10] = 34000 },
    hazard = 2, quality = 100, consignee = 'market',
}
check('road_check_reason_hazard_without_license',
    QuestLogisticsCity.RoadCheckReason(hazardManifest, { vehicleClass = 10, hasHazmat = false }) == 'hazmat',
    tostring(QuestLogisticsCity.RoadCheckReason(hazardManifest, { vehicleClass = 10, hasHazmat = false })))
check('road_check_reason_hazard_with_license_is_clear',
    QuestLogisticsCity.RoadCheckReason(hazardManifest, { vehicleClass = 10, hasHazmat = true }) == nil,
    tostring(QuestLogisticsCity.RoadCheckReason(hazardManifest, { vehicleClass = 10, hasHazmat = true })))

local seizedManifest = {
    cargo = 'seized_goods', units = 1, weight_kg = 18000,
    max_weight_kg = 22000, class_limits = { [10] = 22000 },
    hazard = 0, quality = 100, consignee = 'police_seized',
}
check('road_check_reason_seized',
    QuestLogisticsCity.RoadCheckReason(seizedManifest, { vehicleClass = 10, hasHazmat = true }) == 'seized',
    tostring(QuestLogisticsCity.RoadCheckReason(seizedManifest, { vehicleClass = 10, hasHazmat = true })))

local plainManifest = {
    cargo = 'steel_coil', units = 12, weight_kg = 24000,
    max_weight_kg = 32000, class_limits = { [10] = 32000 },
    hazard = 0, quality = 100, consignee = 'market',
}
check('road_check_reason_plain_cargo_is_clear',
    QuestLogisticsCity.RoadCheckReason(plainManifest, { vehicleClass = 10, hasHazmat = true }) == nil,
    tostring(QuestLogisticsCity.RoadCheckReason(plainManifest, { vehicleClass = 10, hasHazmat = true })))

-- ==============================================================
-- 2. 频控：罚没单只派一次警 + 10 分钟冷却
-- ==============================================================

local function policeAlertCount()
    local count = 0
    for _, event in ipairs(triggerEvents) do
        if event.name == 'police:server:autoAlert' then count = count + 1 end
    end
    return count
end

local firstTrigger, firstReason = QuestLogisticsCity.TriggerRoadCheck(
    1, 'CID_A', 'q_alert_one', seizedManifest,
    { vehicleClass = 10, hasHazmat = true },
    { now = 1000, coords = { x = 10.0, y = 20.0, z = 30.0 } })
check('seized_order_triggers_police_once',
    firstTrigger == true and firstReason == 'seized' and policeAlertCount() == 1,
    ('trigger=%s reason=%s alerts=%d'):format(tostring(firstTrigger), tostring(firstReason), policeAlertCount()))

local secondTrigger, secondReason = QuestLogisticsCity.TriggerRoadCheck(
    1, 'CID_A', 'q_alert_one', seizedManifest,
    { vehicleClass = 10, hasHazmat = true },
    { now = 1001, coords = { x = 10.0, y = 20.0, z = 30.0 } })
check('same_order_never_triggers_twice',
    secondTrigger == false and secondReason == 'already_checked' and policeAlertCount() == 1,
    ('trigger=%s reason=%s alerts=%d'):format(tostring(secondTrigger), tostring(secondReason), policeAlertCount()))

local cooledTrigger, cooledReason = QuestLogisticsCity.TriggerRoadCheck(
    1, 'CID_A', 'q_alert_two', seizedManifest,
    { vehicleClass = 10, hasHazmat = true },
    { now = 1002, coords = { x = 10.0, y = 20.0, z = 30.0 } })
check('road_check_player_cooldown_blocks_new_order',
    cooledTrigger == false and cooledReason == 'cooldown' and policeAlertCount() == 1,
    ('trigger=%s reason=%s alerts=%d'):format(tostring(cooledTrigger), tostring(cooledReason), policeAlertCount()))

local afterCooldown, afterReason = QuestLogisticsCity.TriggerRoadCheck(
    1, 'CID_A', 'q_alert_two', seizedManifest,
    { vehicleClass = 10, hasHazmat = true },
    { now = 1601, coords = { x = 10.0, y = 20.0, z = 30.0 } })
check('road_check_cooldown_expires_after_ten_minutes',
    afterCooldown == true and afterReason == 'seized' and policeAlertCount() == 2,
    ('trigger=%s reason=%s alerts=%d'):format(tostring(afterCooldown), tostring(afterReason), policeAlertCount()))

-- ==============================================================
-- 3. heat：metadata 标记 + 概率提升
-- ==============================================================

check('heat_metadata_written_and_read',
    QuestLogisticsCity.MarkPlayerHeat('CID_C') == true
        and QuestLogisticsCity.ReadHeat(players[3]) == true,
    tostring(players[3].PlayerData.metadata.heat))

check('heat_raises_inspection_chance',
    QuestLogisticsCity.InspectionChance(nil, false) == 0.0
        and QuestLogisticsCity.InspectionChance(nil, true) == 0.5
        and QuestLogisticsCity.InspectionChance('seized', false) == 1.0,
    ('normal=%s heat=%s seized=%s'):format(
        tostring(QuestLogisticsCity.InspectionChance(nil, false)),
        tostring(QuestLogisticsCity.InspectionChance(nil, true)),
        tostring(QuestLogisticsCity.InspectionChance('seized', false))))

local heatHit = QuestLogisticsCity.ShouldTriggerRoadCheck(
    'CID_C', 'q_heat', plainManifest, { vehicleClass = 10, hasHazmat = true },
    { now = 2000, heat = true, roll = 0.49 })
local heatMiss = QuestLogisticsCity.ShouldTriggerRoadCheck(
    'CID_C', 'q_heat', plainManifest, { vehicleClass = 10, hasHazmat = true },
    { now = 2000, heat = true, roll = 0.51 })
check('heat_roll_is_probabilistic',
    heatHit == true and heatMiss == false,
    ('hit=%s miss=%s'):format(tostring(heatHit), tostring(heatMiss)))

-- ==============================================================
-- 4. 代运：押金随单 + 里程重新计 + 每单一次
-- ==============================================================

fakeTime = 1000
local bindOk = bindQuest(1, 'CID_A', 'q_steel')
local aBinding = GetLogisticsBinding('CID_A', 'q_steel')
local aManifest = GetLogisticsManifest('CID_A', 'q_steel')
local aDeposit = GetLogisticsDeposit('CID_A', 'q_steel')
check('transfer_setup_bind_charges_deposit',
    bindOk == true and aBinding ~= nil and aManifest ~= nil
        and aDeposit ~= nil and aDeposit.amount == 500 and players[1].PlayerData.money.bank == 500,
    ('bind=%s deposit=%s bank=%.0f'):format(
        tostring(bindOk), tostring(aDeposit and aDeposit.amount), players[1].PlayerData.money.bank))

fakeTime = 1300
local transferOk, transferMessage, transferSummary = QuestLogisticsCity.TransferQuest(
    1, 2, 'q_steel')
local bRecord = GetLogisticsRecord('CID_B', 'q_steel')
local bDeposit = GetLogisticsDeposit('CID_B', 'q_steel')
check('transfer_moves_deposit_from_a_to_b',
    transferOk == true and bDeposit ~= nil and bDeposit.amount == 500
        and players[1].PlayerData.money.bank == 1000
        and players[2].PlayerData.money.bank == 500,
    ('ok=%s msg=%s aBank=%.0f bBank=%.0f bDeposit=%s'):format(
        tostring(transferOk), tostring(transferMessage),
        players[1].PlayerData.money.bank, players[2].PlayerData.money.bank,
        tostring(bDeposit and bDeposit.amount)))

check('transfer_restarts_clock_and_mileage_from_transfer_point',
    type(bRecord) == 'table'
        and bRecord.startedAt == 1300
        and bRecord.transferCount == 1
        and math.abs((bRecord.routeKm or 0) - 5.6) < 0.001
        and bRecord.manifest.transfer_count == 1,
    bRecord and ('startedAt=%s transferCount=%s routeKm=%s manifestCount=%s'):format(
        tostring(bRecord.startedAt), tostring(bRecord.transferCount),
        tostring(bRecord.routeKm), tostring(bRecord.manifest.transfer_count)) or 'nil')

check('transfer_binding_follows_the_order',
    GetLogisticsBinding('CID_A', 'q_steel') == nil
        and GetLogisticsBinding('CID_B', 'q_steel') ~= nil
        and GetLogisticsBinding('CID_B', 'q_steel').plate == 'TEST123',
    tostring(GetLogisticsBinding('CID_B', 'q_steel') and 'moved' or 'missing'))

-- 每单最多一次：B 已经是当前所有者，再转给 C 必须拒绝。
currentSteps[2] = { q_steel = 'step_deliver' }
local secondTransferOk, secondTransferMessage = QuestLogisticsCity.TransferQuest(
    2, 3, 'q_steel')
check('transfer_is_limited_to_once_per_order',
    secondTransferOk == false
        and tostring(secondTransferMessage):find('只能代运一次', 1, true) ~= nil,
    tostring(secondTransferMessage))

-- 装货前不能转移：current step = step_load。
currentSteps[2] = { q_steel = 'step_load' }
local preLoadOk, preLoadMessage = QuestLogisticsCity.TransferQuest(2, 3, 'q_steel')
check('transfer_rejected_before_cargo_loaded',
    preLoadOk == false and tostring(preLoadMessage):find('装货前', 1, true) ~= nil,
    tostring(preLoadMessage))

-- ==============================================================
-- 5. 劫货：PVE 拒绝 / 黑市作废且押金不退
-- ==============================================================

fakeTime = 2000
bindQuest(1, 'CID_A', 'q_black')
local blackManifest = GetLogisticsManifest('CID_A', 'q_black')
check('blackmarket_order_is_hijackable',
    QuestLogisticsCity.IsHijackable(templates.q_black, blackManifest) == true,
    tostring(QuestLogisticsCity.IsHijackable(templates.q_black, blackManifest)))

local hijackOk, forfeited = QuestLogisticsCity.HijackCargo(3, 1, 'q_black')
local blackDeposit = GetLogisticsDeposit('CID_A', 'q_black')
check('hijack_voids_blackmarket_order_and_forfeits_deposit',
    hijackOk == true and forfeited == 500
        and blackDeposit ~= nil and blackDeposit.forfeited == true
        and failCalls[#failCalls] and failCalls[#failCalls].reason == 'cargo_hijacked',
    ('ok=%s forfeited=%s failReason=%s'):format(
        tostring(hijackOk), tostring(forfeited),
        tostring(failCalls[#failCalls] and failCalls[#failCalls].reason)))

-- 任务终结算路会再调 SettleLogisticsDeposit：没收的押金必须退 0。
local bankBefore = players[1].PlayerData.money.bank
local settledOk, settledAmount = SettleLogisticsDeposit('CID_A', 'q_black', 'cargo_hijacked')
check('forfeited_deposit_is_not_refunded_at_terminal_settlement',
    settledOk == true and settledAmount == 0
        and players[1].PlayerData.money.bank == bankBefore
        and blackDeposit.refunded == true and blackDeposit.refundAmount == 0,
    ('settled=%s amount=%s bank=%.0f'):format(
        tostring(settledOk), tostring(settledAmount), players[1].PlayerData.money.bank))

-- PVE 单：同样窗口内也必须拒绝。
fakeTime = 3000
bindQuest(1, 'CID_A', 'q_steel_pve')
local pveManifest = GetLogisticsManifest('CID_A', 'q_steel_pve')
local pveOk, pveForfeit = QuestLogisticsCity.HijackCargo(3, 1, 'q_steel_pve')
check('pve_order_cannot_be_hijacked',
    pveOk == false and pveForfeit == 0
        and QuestLogisticsCity.IsHijackable(templates.q_steel, pveManifest) == false,
    ('ok=%s forfeited=%s hijackable=%s'):format(
        tostring(pveOk), tostring(pveForfeit),
        tostring(QuestLogisticsCity.IsHijackable(templates.q_steel, pveManifest))))

-- ==============================================================
-- 6. 挂车 state bag
-- ==============================================================

local markedPve, pveHijackable = QuestLogisticsCity.MarkTrailer(
    'CID_A', 'q_steel_pve', 77, 'trailers3')
local pveState = Entity(500 + 77).state
check('pve_trailer_state_bag_is_not_hijackable',
    markedPve == true and pveHijackable == false
        and pveState.questMission == true
        and pveState.questOwner == 'CID_A'
        and pveState.questHijackable == false,
    ('marked=%s hijackable=%s owner=%s'):format(
        tostring(markedPve), tostring(pveHijackable), tostring(pveState.questOwner)))

local markedBlack, blackHijackable = QuestLogisticsCity.MarkTrailer(
    'CID_C', 'q_black', 78, 'trailers3')
local blackState = Entity(500 + 78).state
check('blackmarket_trailer_state_bag_is_hijackable',
    markedBlack == true and blackHijackable == true
        and blackState.questHijackable == true
        and blackState.questOwner == 'CID_C',
    ('marked=%s hijackable=%s owner=%s'):format(
        tostring(markedBlack), tostring(blackHijackable), tostring(blackState.questOwner)))

-- ==============================================================
-- 输出
-- ==============================================================

os.time = realTime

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
