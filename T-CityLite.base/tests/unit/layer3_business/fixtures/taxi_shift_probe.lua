-- taxi_shift_probe.lua — 真加载 custom-quest 的 server/taxi_trip.lua（不复制实现）
--
-- 覆盖 #522 的三个缺口：
--   1. 报到推进 → 服务端生成 1 辆班次出租车 + 临时钥匙 + entity-registry 登记 1 次；
--      再推进一次仍是 1 辆（幂等）；
--   2. IsDriverOnShift 不再看 job.name / onduty：活跃班次 + 已发车（或人在车里）成立；
--      职业是 miner 的回归用例也必须为 true；任务不在 / 没车 → false；
--   3. StartNpcShift 重试 5 次耗尽 → 一行 `[taxi] 班次未启动 …` + QBCore:Notify。
--
-- 骨架（读源码 / 断言 / JSON 输出 / native 桩）统一走 probe_lib.lua。
-- 用法：lua5.4 taxi_shift_probe.lua <custom-quest 资源目录>

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local RES = arg[1] or error('用法: lua5.4 taxi_shift_probe.lua <custom-quest资源目录>')
local source = lib.load_source(RES .. '/server/taxi_trip.lua')
local results = {}

-- ── FiveM 外部符号的桩 ───────────────────────────────────────────────
local state = {
    players = {}, peds = {}, coords = {}, vehicles = {}, exists = {},
    timers = {}, clientEvents = {}, handlers = {}, activeQuests = {},
    created = 0, createdModels = {}, plates = {}, lastEntity = nil,
    netToEntity = {}, entityToNet = {}, registerCalls = {}, recycleCalls = {},
    keys = {},
}

local vec3 = lib.vector3
local makePlayer = lib.make_player
local qbCore = lib.qb_core_stub(state)

local customVehicles = {
    GiveTempKeys = function(_, plate, citizenid)
        state.keys[#state.keys + 1] = { plate = plate, citizenid = citizenid, keyType = 'temp' }
        return true
    end,
}

exports = lib.exports_stub({ ['qb-core'] = qbCore, ['custom-vehicles'] = customVehicles })

local function netIdFor(entity)
    local netId = state.entityToNet[entity]
    if netId then return netId end
    netId = 700 + entity
    state.entityToNet[entity] = netId
    state.netToEntity[netId] = entity
    return netId
end

-- entity-registry：只记调用，并按生产语义在 ForceRecycleAll 时删实体。
QuestEntityRegistry = {
    Register = function(citizenid, questId, entityType, netId, opts)
        state.registerCalls[#state.registerCalls + 1] = {
            citizenid = citizenid, questId = questId, entityType = entityType,
            netId = netId, opts = opts,
        }
    end,
    ForceRecycleAll = function(citizenid, questId)
        state.recycleCalls[#state.recycleCalls + 1] = { citizenid = citizenid, questId = questId }
        for _, call in ipairs(state.registerCalls) do
            if call.citizenid == citizenid and call.questId == questId then
                local entity = state.netToEntity[call.netId]
                if entity then state.exists[entity] = false end
            end
        end
    end,
}

-- 车行坐标从模板步骤读（与生产 config/quests/taxi_shift.lua 的结构一致）。
QuestRegistry = {
    GetTemplate = function(questId)
        if questId ~= 'taxi_shift' then return nil end
        return {
            id = 'taxi_shift',
            conditions = { max_minutes = 20 },
            steps = {
                { id = 'step_report_in', type = 'interact',
                    data = { coords = { x = 200.0, y = -1000.0, z = 29.0 }, radius = 6.0 } },
                { id = 'step_serve_trips', type = 'custom_event', data = {} },
                { id = 'step_return_depot', type = 'reach', data = {} },
            },
        }
    end,
}

local entitySeq = 900
local function newVehicleEntity(x, y, z)
    entitySeq = entitySeq + 1
    state.exists[entitySeq] = true
    state.coords[entitySeq] = vec3(x, y, z)
    state.lastEntity = entitySeq
    return entitySeq
end

local captured = lib.stub({
    GetPlayers = function()
        local list = {}
        for sourceId in pairs(state.players) do list[#list + 1] = tostring(sourceId) end
        table.sort(list)
        return list
    end,
    GetPlayerPed = function(sourceId) return state.peds[sourceId] or 0 end,
    GetPlayerName = function(sourceId) return 'P' .. tostring(sourceId) end,
    GetVehiclePedIsIn = function(ped) return state.vehicles[ped] or 0 end,
    GetEntityCoords = function(entity) return state.coords[entity] or vec3(0, 0, 0) end,
    GetEntitySpeed = function() return 0 end,
    DoesEntityExist = function(entity) return state.exists[entity] == true end,
    DeleteEntity = function(entity) state.exists[entity] = false end,
    TriggerClientEvent = function(name, sourceId, payload, ...)
        state.clientEvents[#state.clientEvents + 1] = {
            name = name, source = sourceId, payload = payload, extra = { ... },
        }
    end,
    SetTimeout = function(ms, fn) state.timers[#state.timers + 1] = { ms = ms, fn = fn } end,
    RegisterNetEvent = function() end,
    AddEventHandler = function(name, fn)
        state.handlers[name] = state.handlers[name] or {}
        table.insert(state.handlers[name], fn)
    end,
    GetGameTimer = function() return 1000 end,
    Wait = function() end,
    CreateVehicleServerSetter = function(model, _, x, y, z)
        state.created = state.created + 1
        state.createdModels[#state.createdModels + 1] = model
        return newVehicleEntity(x, y, z)
    end,
    GetAllVehicles = function() return {} end,
    GetClosestVehicle = function() return 0 end,
    IsPointClearOfEntity = function() return true end,
    SetVehicleNumberPlateText = function(entity, plate) state.plates[entity] = plate end,
    NetworkGetNetworkIdFromEntity = function(entity) return netIdFor(entity) end,
    NetworkGetEntityFromNetworkId = function(netId) return state.netToEntity[netId] or 0 end,
    vector3 = vec3,
    QuestMoney = function(value) return ('%.2f'):format(tonumber(value) or 0) end,
    QuestDB = {
        GetActiveQuestsSync = function(citizenid) return state.activeQuests[citizenid] or {} end,
    },
    QuestSettle = {
        Issue = function(_, _, _, receipt)
            receipt.replayed = false
            return receipt
        end,
    },
})

assert(load(source, 'taxi_trip.lua'))()

-- ── 探针辅助 ─────────────────────────────────────────────────────────
local function fire(name, ...)
    for _, handler in ipairs(state.handlers[name] or {}) do handler(...) end
end

local function drainTimers(limit)
    local count = 0
    while #state.timers > 0 and count < (limit or 30) do
        local timer = table.remove(state.timers, 1)
        count = count + 1
        timer.fn()
    end
    return count
end

local function logsSince(startIndex, needle)
    local out = {}
    for index = startIndex + 1, #captured.output do
        local line = captured.output[index]
        if not needle or line:find(needle, 1, true) then out[#out + 1] = line end
    end
    return out
end

local function notifyCount(sourceId, needle)
    local count = 0
    for _, event in ipairs(state.clientEvents) do
        if event.name == 'QBCore:Notify' and (sourceId == nil or event.source == sourceId) then
            if not needle or tostring(event.payload):find(needle, 1, true) then count = count + 1 end
        end
    end
    return count
end

local function setupPlayer(sourceId, citizenid, jobName)
    state.players[sourceId] = makePlayer(sourceId, citizenid, { name = jobName, onduty = true }, 0)
    local ped = 10000 + sourceId
    state.peds[sourceId] = ped
    state.coords[ped] = vec3(200.0, -1000.0, 29.0)
    state.vehicles[ped] = 0
    return state.players[sourceId], ped
end

local function setActiveQuest(citizenid, step)
    if step then
        state.activeQuests[citizenid] = {
            {
                quest_id = 'taxi_shift',
                current_step = step,
                started_at = os.date('%Y-%m-%d %H:%M:%S'),
            },
        }
    else
        state.activeQuests[citizenid] = {}
    end
end

-- ── 1. 报到发车 + 幂等 ───────────────────────────────────────────────
local cidA = 'cid-miner0001'
local _, pedA = setupPlayer(3, cidA, 'miner')
setActiveQuest(cidA, 'step_serve_trips')
local logStart = #captured.output
fire('quest:server:onStepCompleted:taxi_shift:step_report_in', cidA)

lib.check(results, 'SHIFT_REPORT_SPAWNS_ONE_TAXI', state.created == 1,
    ('created=%d'):format(state.created))
lib.check(results, 'SHIFT_SPAWN_MODEL_IS_TAXI',
    state.createdModels[1] == 'taxi',
    ('model=%s'):format(tostring(state.createdModels[1])))

local registered = state.registerCalls[1]
lib.check(results, 'SHIFT_SPAWN_ENTITY_REGISTERED_ONCE',
    #state.registerCalls == 1
        and registered ~= nil
        and registered.citizenid == cidA
        and registered.questId == 'taxi_shift'
        and registered.entityType == 'shift_taxi',
    ('registered=%d type=%q entity=%s'):format(#state.registerCalls,
        tostring(registered and registered.entityType), tostring(registered and registered.questId)))
lib.check(results, 'SHIFT_SPAWN_REGISTRY_POLICY_ON_QUEST_END',
    registered ~= nil and registered.opts ~= nil
        and registered.opts.recyclePolicy == 'on_quest_end',
    ('policy=%s'):format(tostring(registered and registered.opts and registered.opts.recyclePolicy)))
lib.check(results, 'SHIFT_SPAWN_KEYS_GIVEN',
    #state.keys == 1 and state.keys[1].plate == 'TX00001'
        and state.keys[1].citizenid == cidA and state.keys[1].keyType == 'temp',
    ('keys=%d plate=%s'):format(#state.keys, tostring(state.keys[1] and state.keys[1].plate)))

local spawnLogs = logsSince(logStart, '[taxi] 发车')
lib.check(results, 'SHIFT_SPAWN_LOG_LINE',
    #spawnLogs == 1
        and spawnLogs[1]:find('cid=**0001', 1, true) ~= nil
        and spawnLogs[1]:find('车牌=TX00001', 1, true) ~= nil
        and spawnLogs[1]:find('车行=(200,-1000,29)', 1, true) ~= nil,
    ('lines=%d: %s'):format(#spawnLogs, table.concat(spawnLogs, ' | ')))

local spawnCoords = state.coords[state.lastEntity]
local spawnDistance = #(vec3(spawnCoords.x, spawnCoords.y, spawnCoords.z) - vec3(200.0, -1000.0, 29.0))
lib.check(results, 'SHIFT_SPAWN_RING_8_TO_20M',
    spawnDistance >= 8.0 and spawnDistance <= 20.0,
    ('distance=%.1fm'):format(spawnDistance))

fire('quest:server:onStepCompleted:taxi_shift:step_report_in', cidA)
lib.check(results, 'SHIFT_REPORT_IDEMPOTENT_NO_SECOND_TAXI',
    state.created == 1 and #state.registerCalls == 1 and #state.keys == 1,
    ('created=%d registered=%d keys=%d'):format(
        state.created, #state.registerCalls, #state.keys))
lib.check(results, 'SHIFT_REPORT_RETURNS_ALREADY_SPAWNED',
    TaxiTrip.SpawnShiftTaxi(cidA) == true and state.created == 1,
    ('created=%d'):format(state.created))

-- ── 2. IsDriverOnShift：职业锁已放开 ─────────────────────────────────
local minerOnShift = TaxiTrip.IsDriverOnShift(3)
lib.check(results, 'SHIFT_MINER_JOB_STILL_ON_SHIFT', minerOnShift == true,
    ('job=miner on_shift=%s'):format(tostring(minerOnShift)))

setActiveQuest(cidA, nil)
local noQuestOnShift = TaxiTrip.IsDriverOnShift(3)
lib.check(results, 'SHIFT_NO_ACTIVE_QUEST_IS_OFF_SHIFT', noQuestOnShift == false,
    ('on_shift=%s'):format(tostring(noQuestOnShift)))

local cidB = 'cid-intaxi0002'
local _, pedB = setupPlayer(4, cidB, 'miner')
setActiveQuest(cidB, 'step_serve_trips')
state.vehicles[pedB] = 555
state.exists[555] = true
lib.check(results, 'SHIFT_IN_VEHICLE_WITHOUT_SPAWN_IS_ON_SHIFT',
    TaxiTrip.IsDriverOnShift(4) == true, '活跃班次 + 人在车里 → 在班')

local cidC = 'cid-noveh0003'
local _, pedC = setupPlayer(5, cidC, 'miner')
setActiveQuest(cidC, 'step_serve_trips')
state.vehicles[pedC] = 0
local noVehicleOk, noVehicleReason = TaxiTrip.IsDriverOnShift(5)
lib.check(results, 'SHIFT_ACTIVE_NO_VEHICLE_REASON',
    noVehicleOk == false and noVehicleReason == 'no_vehicle',
    ('ok=%s reason=%s'):format(tostring(noVehicleOk), tostring(noVehicleReason)))

-- ── 3. StartNpcShift 失败可见 ────────────────────────────────────────
-- 清掉上一阶段 NPC 定时器与在班标记（不发网络事件、不删实体）。
TaxiTrip.Reset()
state.timers = {}

local cidD = 'cid-notshift0004'
setupPlayer(6, cidD, 'miner')
setActiveQuest(cidD, nil)
local failureLogStart = #captured.output
TaxiTrip.StartNpcShift(cidD)
drainTimers(12)
local failureLogs = logsSince(failureLogStart, '[taxi] 班次未启动')
lib.check(results, 'SHIFT_START_FAILURE_LOG',
    #failureLogs == 1
        and failureLogs[1]:find('cid=**0004', 1, true) ~= nil
        and failureLogs[1]:find('原因=not_on_shift', 1, true) ~= nil,
    ('lines=%d: %s'):format(#failureLogs, table.concat(failureLogs, ' | ')))
lib.check(results, 'SHIFT_START_FAILURE_NOTIFY',
    notifyCount(6, '班次没启动') == 1,
    ('notify=%d'):format(notifyCount(6, '班次没启动')))

local cidE = 'cid-noveh0005'
local _, pedE = setupPlayer(7, cidE, 'miner')
setActiveQuest(cidE, 'step_serve_trips')
state.vehicles[pedE] = 0
local noVehicleLogStart = #captured.output
TaxiTrip.StartNpcShift(cidE)
drainTimers(12)
local noVehicleLogs = logsSince(noVehicleLogStart, '[taxi] 班次未启动')
lib.check(results, 'SHIFT_START_FAILURE_NO_VEHICLE_LOG',
    #noVehicleLogs == 1
        and noVehicleLogs[1]:find('cid=**0005', 1, true) ~= nil
        and noVehicleLogs[1]:find('原因=no_vehicle', 1, true) ~= nil,
    ('lines=%d: %s'):format(#noVehicleLogs, table.concat(noVehicleLogs, ' | ')))

local cidF = 'cid-offline0006'
local offlineLogStart = #captured.output
TaxiTrip.StartNpcShift(cidF)
drainTimers(12)
local offlineLogs = logsSince(offlineLogStart, '[taxi] 班次未启动')
lib.check(results, 'SHIFT_START_FAILURE_NO_PLAYER_LOG',
    #offlineLogs == 1
        and offlineLogs[1]:find('cid=**0006', 1, true) ~= nil
        and offlineLogs[1]:find('原因=no_player', 1, true) ~= nil,
    ('lines=%d: %s'):format(#offlineLogs, table.concat(offlineLogs, ' | ')))

-- ── 4. 任务结束 → 收车（entity-registry 回收） ───────────────────────
local cidG = 'cid-release0007'
setupPlayer(8, cidG, 'miner')
setActiveQuest(cidG, 'step_serve_trips')
local spawnedOk = TaxiTrip.SpawnShiftTaxi(cidG)
local entityG = state.lastEntity
fire('quest:server:onQuestCompleted', cidG, 'taxi_shift')
lib.check(results, 'SHIFT_RELEASE_RECYCLES_REGISTERED_ENTITY',
    spawnedOk == true and #state.recycleCalls == 1
        and state.recycleCalls[1].citizenid == cidG
        and state.recycleCalls[1].questId == 'taxi_shift'
        and state.exists[entityG] == false,
    ('recycle=%d exists=%s'):format(#state.recycleCalls, tostring(state.exists[entityG])))
local releaseAgain = TaxiTrip.ReleaseShiftTaxi(cidG, 'again')
lib.check(results, 'SHIFT_RELEASE_IS_IDEMPOTENT', releaseAgain == false,
    ('second_release=%s'):format(tostring(releaseAgain)))

lib.emit(results)
