-- vehicle_spawn_client_probe.lua — 真加载 custom-vehicles/client/spawn_at_spots.lua。
--
-- 判据（2026-12-06 真机 entity_missing 的直接教训）：
--   1. 按 qb-core SpawnVehicle 的序列创建：CreateVehicle(..., isNetwork=true)；
--   2. 拿到 netId 后必须调用 SetNetworkIdCanMigrate(netId, true) —— 删掉这一行，
--      服务端会对已经存在的车一直 NetworkGetEntityFromNetworkId -> 0；
--   3. 写车牌 + SetVehicleHasBeenOwnedByPlayer + 关热线 + 满油；
--   4. 回报调用方已有的 resultEvent（不注册新 net event）；
--   5. netId 一直拿不到 → 删本地实体 + 回报 netid_not_ready；DespawnSpawned 能按牌清理。
--
-- 骨架统一走 probe_lib.lua（#515）。
-- 用法：lua5.4 vehicle_spawn_client_probe.lua <custom-vehicles 资源目录>

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local MODULE = arg[1] or error('用法: lua5.4 vehicle_spawn_client_probe.lua <custom-vehicles资源目录>')
local source = lib.load_source(MODULE .. '/client/spawn_at_spots.lua')

local results = {}

local state = {
    clock = 0, timers = {}, reports = {}, deleted = {}, vehicles = {},
    exists = {}, plates = {}, owned = {}, hotwire = {}, fuel = {}, canMigrate = {},
    vehicleSeq = 900, netId = 42, modelLoaded = true, modelFreed = 0,
    createArgs = nil, requestedModels = {},
}

local function schedule(ms, fn)
    state.timers[#state.timers + 1] = {
        ms = ms, due = (state.clock or 0) + (ms or 0), fn = fn,
    }
end

local function stepTimers(limit)
    local count = 0
    while #state.timers > 0 and count < (limit or 2000) do
        local bestIndex, best = nil, nil
        for index, timer in ipairs(state.timers) do
            if not best or timer.due < best.due then bestIndex, best = index, timer end
        end
        table.remove(state.timers, bestIndex)
        if best.due > state.clock then state.clock = best.due end
        count = count + 1
        best.fn()
    end
    return count
end

local moduleExports = {}
exports = lib.exports_registry_stub({ ['custom-vehicles'] = moduleExports }, 'custom-vehicles')

local captured = lib.stub({
    GetGameTimer = function() return state.clock or 0 end,
    SetTimeout = schedule,
    RequestModel = function(model) state.requestedModels[#state.requestedModels + 1] = model end,
    HasModelLoaded = function() return state.modelLoaded end,
    SetModelAsNoLongerNeeded = function() state.modelFreed = state.modelFreed + 1 end,
    joaat = function(name) return 12345 end,
    CreateVehicle = function(model, x, y, z, h, isNetwork, netMission)
        state.vehicleSeq = state.vehicleSeq + 1
        local vehicle = state.vehicleSeq
        state.exists[vehicle] = true
        state.vehicles[#state.vehicles + 1] = vehicle
        state.createArgs = {
            model = model, x = x, y = y, z = z, h = h,
            isNetwork = isNetwork, netMission = netMission, vehicle = vehicle,
        }
        return vehicle
    end,
    DoesEntityExist = function(entity) return state.exists[entity] == true end,
    DeleteEntity = function(entity)
        state.exists[entity] = false
        state.deleted[#state.deleted + 1] = entity
    end,
    NetworkGetNetworkIdFromEntity = function() return state.netId end,
    SetNetworkIdCanMigrate = function(netId, allowed) state.canMigrate[netId] = allowed end,
    SetVehicleNumberPlateText = function(entity, plate) state.plates[entity] = plate end,
    SetVehicleHasBeenOwnedByPlayer = function(entity, owned) state.owned[entity] = owned end,
    SetVehicleNeedsToBeHotwired = function(entity, needs) state.hotwire[entity] = needs end,
    SetVehicleFuelLevel = function(entity, level) state.fuel[entity] = level end,
    SetEntityAsMissionEntity = function() end,
    SetVehicleOnGroundProperly = function() end,
    SetVehRadioStation = function() end,
    GetAllVehicles = function()
        local list = {}
        for _, vehicle in ipairs(state.vehicles) do
            if state.exists[vehicle] then list[#list + 1] = vehicle end
        end
        return list
    end,
    GetVehicleNumberPlateText = function(entity) return state.plates[entity] or '' end,
    TriggerServerEvent = function(name, ...)
        state.reports[#state.reports + 1] = {
            name = name, n = select('#', ...), args = { ... },
        }
    end,
})

assert(load(source, 'spawn_at_spots.lua'))()
local Spawn = moduleExports.SpawnAtSpots
local Despawn = moduleExports.DespawnSpawned

local function check(name, ok, detail) lib.check(results, name, ok, detail) end

local function request(id, timeoutMs)
    return {
        request_id = id,
        model = 'taxi',
        plate = 'TX00001',
        spot = { x = 1.0, y = 2.0, z = 3.0, h = 4.0 },
        timeout_ms = timeoutMs or 15000,
    }
end

-- ── 1. 正常生成：CreateVehicle → netId → SetNetworkIdCanMigrate → 回报 ────
local spawnOk = Spawn(request('r1'), 'taxi:server:shiftSpawnResult')
stepTimers(20)
local args = state.createArgs
local report = state.reports[1]
check('VEHICLE_SPAWN_CREATE_ARGS',
    spawnOk == true and args ~= nil and args.isNetwork == true
        and args.x == 1.0 and args.y == 2.0 and args.z == 3.5 and args.h == 4.0,
    ('ok=%s args=%s'):format(tostring(spawnOk),
        args and ('(%.1f,%.1f,%.1f,%.1f) net=%s'):format(
            args.x, args.y, args.z, args.h, tostring(args.isNetwork)) or 'nil'))
check('VEHICLE_SPAWN_CAN_MIGRATE',
    args ~= nil and state.canMigrate[42] == true,
    ('canMigrate[42]=%s'):format(tostring(state.canMigrate[42])))
check('VEHICLE_SPAWN_OWNS_VEHICLE', args ~= nil and state.owned[args.vehicle] == true,
    ('owned=%s'):format(tostring(args and state.owned[args.vehicle])))
check('VEHICLE_SPAWN_NOT_HOTWIRE', args ~= nil and state.hotwire[args.vehicle] == false,
    ('needsHotwire=%s'):format(tostring(args and state.hotwire[args.vehicle])))
check('VEHICLE_SPAWN_FUEL_FULL', args ~= nil and state.fuel[args.vehicle] == 100.0,
    ('fuel=%s'):format(tostring(args and state.fuel[args.vehicle])))
check('VEHICLE_SPAWN_PLATE_WRITTEN', args ~= nil and state.plates[args.vehicle] == 'TX00001',
    ('plate=%s'):format(tostring(args and state.plates[args.vehicle])))
check('VEHICLE_SPAWN_REPORTS_RESULT',
    report ~= nil and report.name == 'taxi:server:shiftSpawnResult'
        and report.args[1] == 'r1' and report.args[2] == true and report.args[3] == 42,
    ('report=%s'):format(report and ('%s %s %s'):format(
        tostring(report.args[1]), tostring(report.args[2]), tostring(report.args[3])) or 'nil'))
check('VEHICLE_SPAWN_MODEL_UNLOADED', state.modelFreed >= 1,
    ('freed=%d'):format(state.modelFreed))

-- ── 2. 服务端 cleanup 转进来：按车牌删本地实体 ──────────────────────
local removed = Despawn('TX00001', 'r1')
check('VEHICLE_SPAWN_DESPAWN_BY_PLATE',
    args ~= nil and state.exists[args.vehicle] == false and removed >= 1,
    ('removed=%d exists=%s'):format(removed, tostring(args and state.exists[args.vehicle])))

-- ── 3. netId 一直拿不到 → 删本地实体 + 回报 netid_not_ready ──────────
state.netId = 0
state.reports = {}
local timeoutSpawnOk = Spawn(request('r2'), 'taxi:server:shiftSpawnResult')
stepTimers(1000)
local timeoutReport = state.reports[1]
check('VEHICLE_SPAWN_TIMEOUT_DELETES',
    timeoutSpawnOk == true and #state.deleted >= 2
        and state.createArgs ~= nil and state.exists[state.createArgs.vehicle] == false,
    ('deleted=%d vehicle=%s'):format(#state.deleted,
        tostring(state.createArgs and state.createArgs.vehicle)))
check('VEHICLE_SPAWN_TIMEOUT_REPORTS',
    timeoutReport ~= nil and timeoutReport.args[2] == false
        and timeoutReport.args[4] == 'netid_not_ready',
    ('report=%s'):format(timeoutReport and tostring(timeoutReport.args[4]) or 'nil'))

-- ── 4. 模型加载失败 → 回报 model_load_failed，不创建实体 ─────────────
state.modelLoaded = false
state.reports = {}
local modelSpawnOk = Spawn(request('r3'), 'taxi:server:shiftSpawnResult')
stepTimers(1000)
local modelReport = state.reports[1]
check('VEHICLE_SPAWN_MODEL_TIMEOUT',
    modelSpawnOk == true and modelReport ~= nil and modelReport.args[2] == false
        and modelReport.args[4] == 'model_load_failed',
    ('report=%s'):format(modelReport and tostring(modelReport.args[4]) or 'nil'))

lib.emit(results)
