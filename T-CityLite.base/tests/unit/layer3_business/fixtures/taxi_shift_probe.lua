-- taxi_shift_probe.lua — 真加载 server/taxi_trip.lua + custom-vehicles 的 SpawnAtSpots 模块，
-- 覆盖 #522/#526 的班次发车（最终实现：服务端选位 + 15 s 非阻塞实体复验）。
--
-- 判据：
--   1. 报到推进 → 服务端生成请求带固定车位表（taxi:client:state / phase=spawn_taxi）；
--      客户端回报后登记 1 次 + 临时钥匙 + `[taxi] 发车 车位=<n>`；重复报到不请求第二辆；
--   2. 客户端回报失败 / 20 s 无回报 / 15 s 内服务端看不到实体 →
--      `[taxi] 发车失败 原因=…` + 玩家通知；每轮等待都打「第 N 轮 / netId 解析 / 车牌命中」；
--      超时按车牌删车 + 给客户端发 cleanup（复用 taxi:client:state）；
--   3. 固定车位：服务端按顺序挑第一个空的（服务端可见载具 + 3.5 m），全占 → all_spots_busy；
--      复验实体距所选车位 ≤ 8 m（12 m 必须拒绝）；
--   4. netId 解析不到时按车牌（去尾空格）兜底；
--   5. IsDriverOnShift：活跃 taxi_shift + 已发车（或人在车里）→ true；任务不在 → false；
--      **职业是 miner 也必须 true**；
--   6. 任务结束 → entity-registry 回收。
--
-- 骨架统一走 probe_lib.lua（#515）；不复制被测实现。
-- 用法：lua5.4 taxi_shift_probe.lua <custom-quest 资源目录> [custom-vehicles 资源目录]

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local RES = arg[1] or error('用法: lua5.4 taxi_shift_probe.lua <custom-quest资源目录> [custom-vehicles] [config资源目录]')
local MODULE_DIR = arg[2] or (RES .. '/../custom-vehicles')
local CONFIG_RES = arg[3] or RES
local taxiSource = lib.load_source(RES .. '/server/taxi_trip.lua')
local moduleSource = lib.load_source(MODULE_DIR .. '/server/spawn_at_spots.lua')
-- #531/#532：客户端纯函数块（状态机 + HUD 数字格式），不执行客户端文件、不碰 native。
local clientSource = lib.load_source(RES .. '/client/quest_taxi_client.lua')
local npcFsm = lib.load_block(clientSource, 'quest-taxi-npc-fsm', {
    'NewNpcFsm', 'NpcFsmStep', 'NewNpcAlight', 'NpcAlightStep',
    'NPC_FSM_WALK_TIMEOUT_MS', 'NPC_FSM_BOARD_TIMEOUT_MS',
    'NPC_ALIGHT_TIMEOUT_MS', 'NPC_ALIGHT_WANDER_MS',
})
local taxiReadout = lib.load_block(clientSource, 'quest-taxi-readout', {
    'FormatFare', 'FormatTripTime', 'FormatDistance',
})

--- 真配置：生成请求里的车位表必须与 config/quests/taxi_shift.lua 一致，不在探针里抄一份。
--- 反向注入 taxi_trip.lua 时 RES 是临时目录，所以配置文件目录单独传（默认与 RES 相同）。
local templates = assert(loadfile(CONFIG_RES .. '/config/quests/taxi_shift.lua'))()
local shiftTemplate = nil
for _, template in ipairs(templates) do
    if template.id == 'taxi_shift' then shiftTemplate = template end
end
assert(shiftTemplate, 'taxi_shift 模板不存在')
local CAB_SPAWNS = shiftTemplate.cabSpawns
assert(type(CAB_SPAWNS) == 'table' and #CAB_SPAWNS == 4, 'taxi_shift 应有 4 个实测车位')

local results = {}

local state = lib.taxi_state()
state.clock = 0
state.owners = {}
local newVehicleEntity = lib.taxi_vehicle_factory(state)

--- 服务端可见载具（探针里就是已创建且未删除的 900+ 实体）。
local function currentVehicles()
    local list = {}
    for entity, exists in pairs(state.exists) do
        if exists ~= false and type(entity) == 'number' and entity >= 900 then
            list[#list + 1] = entity
        end
    end
    return list
end

--- 真实一点的定时器队列：按 due 时间排序，drain 时推进假时钟。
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

--- custom-vehicles 服务端模块把自己导出到 ['custom-vehicles']，taxi_trip 再跨资源调用。
local moduleExports = {}
local resources = {
    ['qb-core'] = lib.qb_core_stub(state),
    ['custom-vehicles'] = moduleExports,
}
exports = lib.exports_registry_stub(resources, 'custom-vehicles')

KeyManager = {
    GiveTempKeys = function(plate, citizenid)
        state.keys[#state.keys + 1] = {
            plate = plate, citizenid = citizenid, keyType = 'temp',
        }
        return true
    end,
}

-- custom-vehicles/server/main.lua 的 GiveTempKeys export。
-- 生成模块必须走 export（它内部会把钥匙推给客户端缓存，直接调 KeyManager 只会写服务端，
-- 真机表现就是「钥匙=ok 但车门打不开」）。
exports('GiveTempKeys', function(plate, citizenid)
    state.keys[#state.keys + 1] = {
        plate = plate, citizenid = citizenid, keyType = 'temp', via = 'export',
    }
    return true
end)

QuestEntityRegistry = lib.taxi_shift_registry(state)
QuestRegistry = {
    GetTemplate = function(questId)
        if questId ~= 'taxi_shift' then return nil end
        return shiftTemplate
    end,
}

local captured = lib.stub(lib.taxi_stubs(state, {
    GetGameTimer = function() return state.clock or 0 end,
    SetTimeout = schedule,
    GetAllVehicles = currentVehicles,
    GetVehicleNumberPlateText = function(entity) return state.plates[entity] or '' end,
    NetworkGetEntityOwner = function(entity) return state.owners[entity] or 0 end,
}))

assert(load(moduleSource, 'spawn_at_spots.lua'))()
assert(load(taxiSource, 'taxi_trip.lua'))()

local function check(name, ok, detail) lib.check(results, name, ok, detail) end

local function spawnRequests()
    local list = {}
    for _, event in ipairs(state.clientEvents) do
        if event.name == 'taxi:client:state' and type(event.payload) == 'table'
            and event.payload.phase == 'spawn_taxi' then
            list[#list + 1] = event
        end
    end
    return list
end

local function lastSpawnRequest()
    local list = spawnRequests()
    return list[#list]
end

local function cleanupRequests()
    local list = {}
    for _, event in ipairs(state.clientEvents) do
        if event.name == 'taxi:client:state' and type(event.payload) == 'table'
            and event.payload.phase == 'spawn_taxi_cleanup' then
            list[#list + 1] = event
        end
    end
    return list
end

--- 模拟客户端成功生成：在请求里的车位（可偏移）造实体并回报 netId。
--- netIdOverride ~= nil 时故意不建立服务端映射（复现「客户端拿到 netId、服务端解析不到」）。
local function simulateClientSpawn(src, request, dx, dy, dz, plateOverride, netIdOverride)
    assert(type(request) == 'table', '缺少 spawn 请求')
    local payload = request.payload
    local spot = payload.spot
    assert(type(spot) == 'table', 'spawn 请求没带车位')
    local entity = newVehicleEntity(spot.x + (dx or 0), spot.y + (dy or 0), spot.z + (dz or 0))
    state.plates[entity] = plateOverride or payload.plate
    state.owners[entity] = src
    local netId = netIdOverride
    if netId == nil then netId = lib.taxi_netid(state, entity) end
    if netIdOverride ~= nil and netIdOverride > 0 then
        state.netToEntity[netId] = nil
    end
    local handled, code = TaxiTrip.HandleShiftSpawnResult(
        src, payload.request_id, true, netId, nil)
    return handled, entity, netId, code
end

-- ── 1. 报到 → 服务端选位并下发请求 → 客户端回报成功 ──────────────────
local cidA = 'cid-miner0001'
lib.taxi_player(state, 3, cidA, 'miner')
lib.taxi_quest(state, cidA, 'step_serve_trips')
local logStart = #captured.output
lib.fire(state, 'quest:server:onStepCompleted:taxi_shift:step_report_in', cidA)

local request = lastSpawnRequest()
check('SHIFT_REPORT_REQUESTS_CLIENT_SPAWN',
    request ~= nil and request.source == 3 and type(request.payload.request_id) == 'string'
        and request.payload.request_id ~= '' and request.payload.model == 'taxi'
        and request.payload.plate == 'TX00001' and type(request.payload.spot) == 'table',
    ('requests=%d source=%s plate=%s spot=%s'):format(#spawnRequests(),
        tostring(request and request.source), tostring(request and request.payload.plate),
        tostring(request and type(request.payload.spot))))
check('SHIFT_SPAWN_REQUEST_USES_DEPOT',
    request ~= nil and type(request.payload.depot) == 'table'
        and math.abs(request.payload.depot.x - 902.8) < 0.01
        and math.abs(request.payload.depot.y + 163.3) < 0.01
        and math.abs(request.payload.depot.z - 74.0) < 0.01,
    ('depot=%s'):format(request and request.payload.depot
        and ('%.1f,%.1f,%.1f'):format(request.payload.depot.x, request.payload.depot.y,
            request.payload.depot.z) or 'nil'))
check('SHIFT_SPAWN_REQUEST_HAS_CAB_BAYS',
    request ~= nil and type(request.payload.cab_spawns) == 'table'
        and #request.payload.cab_spawns == 4
        and math.abs(request.payload.cab_spawns[1].x - 916.1802) < 0.0001
        and type(request.payload.cab_spawns[1].h) == 'number'
        and request.payload.spot_index == 1,
    ('bays=%s spot_index=%s'):format(
        tostring(request and request.payload.cab_spawns and #request.payload.cab_spawns),
        tostring(request and request.payload.spot_index)))

local spawnHandled, spawnedEntity, spawnedNetId = simulateClientSpawn(3, request)
local registered = state.registerCalls[1]
check('SHIFT_CLIENT_SPAWN_COMPLETES',
    spawnHandled == true and spawnedEntity ~= nil and spawnedNetId ~= nil
        and state.exists[spawnedEntity] == true,
    ('handled=%s entity=%s netId=%s'):format(tostring(spawnHandled), tostring(spawnedEntity),
        tostring(spawnedNetId)))

check('SHIFT_SPAWN_ENTITY_REGISTERED_ONCE',
    #state.registerCalls == 1 and registered ~= nil
        and registered.citizenid == cidA and registered.questId == 'taxi_shift'
        and registered.entityType == 'shift_taxi' and registered.netId == spawnedNetId,
    ('registered=%d type=%s'):format(#state.registerCalls,
        tostring(registered and registered.entityType)))
check('SHIFT_SPAWN_REGISTRY_POLICY_ON_QUEST_END',
    registered ~= nil and registered.opts ~= nil
        and registered.opts.recyclePolicy == 'on_quest_end',
    ('policy=%s'):format(tostring(registered and registered.opts and registered.opts.recyclePolicy)))
check('SHIFT_SPAWN_KEYS_GIVEN',
    #state.keys == 1 and state.keys[1].plate == 'TX00001'
        and state.keys[1].citizenid == cidA and state.keys[1].keyType == 'temp',
    ('keys=%d plate=%s'):format(#state.keys, tostring(state.keys[1] and state.keys[1].plate)))

local spawnLogs = lib.logs(captured, '[taxi] 发车', logStart)
check('SHIFT_SPAWN_LOG_LINE',
    #spawnLogs == 1
        and spawnLogs[1]:find('cid=**0001', 1, true) ~= nil
        and spawnLogs[1]:find('车位=1', 1, true) ~= nil
        and spawnLogs[1]:find('车牌=TX00001', 1, true) ~= nil
        and spawnLogs[1]:find('车行=(903,-163,74)', 1, true) ~= nil,
    ('lines=%d: %s'):format(#spawnLogs, table.concat(spawnLogs, ' | ')))

-- 等待期间必须每轮打「第 N 轮 / netId 是否可解析 / 车牌是否命中」。
local waitLogs = lib.logs(captured, '[vehicles] 发车等待', logStart)
check('SHIFT_SPAWN_WAIT_LOG_ROUNDS',
    #waitLogs == 1 and waitLogs[1]:find('第 1 轮', 1, true) ~= nil
        and waitLogs[1]:find('netId解析=true', 1, true) ~= nil
        and waitLogs[1]:find('车牌命中=', 1, true) ~= nil,
    ('lines=%d: %s'):format(#waitLogs, table.concat(waitLogs, ' | ')))

-- 重复报到：不再请求第二辆；同一个 request 重复回报也不重复登记。
local requestsBefore = #spawnRequests()
lib.fire(state, 'quest:server:onStepCompleted:taxi_shift:step_report_in', cidA)
check('SHIFT_REPORT_IDEMPOTENT_NO_SECOND_TAXI',
    state.created == 1 and #state.registerCalls == 1 and #state.keys == 1
        and #spawnRequests() == requestsBefore,
    ('created=%d registered=%d keys=%d requests=%d'):format(
        state.created, #state.registerCalls, #state.keys, #spawnRequests()))
check('SHIFT_REPORT_RETURNS_ALREADY_SPAWNED',
    TaxiTrip.SpawnShiftTaxi(cidA) == true and state.created == 1,
    ('created=%d'):format(state.created))
check('SHIFT_DUPLICATE_CLIENT_REPORT_IGNORED',
    TaxiTrip.HandleShiftSpawnResult(3, request.payload.request_id, true, spawnedNetId, nil) == false
        and #state.registerCalls == 1,
    ('registered=%d'):format(#state.registerCalls))

-- ── 2. IsDriverOnShift：职业锁已放开 ─────────────────────────────────
check('SHIFT_MINER_JOB_STILL_ON_SHIFT', TaxiTrip.IsDriverOnShift(3) == true,
    'job=miner on_shift=true')
lib.taxi_quest(state, cidA, nil)
check('SHIFT_NO_ACTIVE_QUEST_IS_OFF_SHIFT', TaxiTrip.IsDriverOnShift(3) == false,
    '无活跃班次 → 不在班')

local cidB = 'cid-intaxi0002'
local _, pedB = lib.taxi_player(state, 4, cidB, 'miner')
lib.taxi_quest(state, cidB, 'step_serve_trips')
state.vehicles[pedB] = 555
state.exists[555] = true
check('SHIFT_IN_VEHICLE_WITHOUT_SPAWN_IS_ON_SHIFT', TaxiTrip.IsDriverOnShift(4) == true,
    '活跃班次 + 人在车里 → 在班')

local cidC = 'cid-noveh0003'
local _, pedC = lib.taxi_player(state, 5, cidC, 'miner')
lib.taxi_quest(state, cidC, 'step_serve_trips')
state.vehicles[pedC] = 0
local noVehicleOk, noVehicleReason = TaxiTrip.IsDriverOnShift(5)
check('SHIFT_ACTIVE_NO_VEHICLE_REASON',
    noVehicleOk == false and noVehicleReason == 'no_vehicle',
    ('ok=%s reason=%s'):format(tostring(noVehicleOk), tostring(noVehicleReason)))

-- ── 3. StartNpcShift 失败可见 ────────────────────────────────────────
TaxiTrip.Reset()
state.timers = {}

local cidD = 'cid-notshift0004'
lib.taxi_player(state, 6, cidD, 'miner')
lib.taxi_quest(state, cidD, nil)
local dStart = #captured.output
TaxiTrip.StartNpcShift(cidD)
stepTimers(200)
local dLogs = lib.logs(captured, '[taxi] 班次未启动', dStart)
check('SHIFT_START_FAILURE_LOG',
    #dLogs == 1 and dLogs[1]:find('cid=**0004', 1, true) ~= nil
        and dLogs[1]:find('原因=not_on_shift', 1, true) ~= nil,
    ('lines=%d: %s'):format(#dLogs, table.concat(dLogs, ' | ')))
check('SHIFT_START_FAILURE_NOTIFY', lib.notify_count(state, 6, '班次没启动') == 1,
    ('notify=%d'):format(lib.notify_count(state, 6, '班次没启动')))

local cidE = 'cid-noveh0005'
local _, pedE = lib.taxi_player(state, 7, cidE, 'miner')
lib.taxi_quest(state, cidE, 'step_serve_trips')
state.vehicles[pedE] = 0
local eStart = #captured.output
TaxiTrip.StartNpcShift(cidE)
stepTimers(200)
local eLogs = lib.logs(captured, '[taxi] 班次未启动', eStart)
check('SHIFT_START_FAILURE_NO_VEHICLE_LOG',
    #eLogs == 1 and eLogs[1]:find('cid=**0005', 1, true) ~= nil
        and eLogs[1]:find('原因=no_vehicle', 1, true) ~= nil,
    ('lines=%d: %s'):format(#eLogs, table.concat(eLogs, ' | ')))

local fStart = #captured.output
TaxiTrip.StartNpcShift('cid-offline0006')
stepTimers(200)
local fLogs = lib.logs(captured, '[taxi] 班次未启动', fStart)
check('SHIFT_START_FAILURE_NO_PLAYER_LOG',
    #fLogs == 1 and fLogs[1]:find('cid=**0006', 1, true) ~= nil
        and fLogs[1]:find('原因=no_player', 1, true) ~= nil,
    ('lines=%d: %s'):format(#fLogs, table.concat(fLogs, ' | ')))

-- ── 3.5 服务端复验：实体必须落在所选车位 8 m 内 ─────────────────────
-- 5 m 通过；12 m 拒绝。随机路口生成的坐标过不了这一条。
local cidJ = 'cid-baynear0010'
lib.taxi_player(state, 11, cidJ, 'miner')
lib.taxi_quest(state, cidJ, 'step_serve_trips')
local jStart = #captured.output
local jRequested = TaxiTrip.SpawnShiftTaxi(cidJ)
local jRequest = lastSpawnRequest()
check('SHIFT_SPAWN_SERVER_PICKS_FIRST_FREE',
    jRequested == true and jRequest ~= nil
        and jRequest.payload.spot_index == 2,
    ('requested=%s spot=%s'):format(tostring(jRequested),
        tostring(jRequest and jRequest.payload.spot_index)))
local jHandled, jEntity = simulateClientSpawn(11, jRequest, 3.0, 4.0, 0.0)   -- 5 m
local jLogs = lib.logs(captured, '[taxi] 发车', jStart)
check('SHIFT_SPAWN_NEAR_BAY_ACCEPTED',
    jHandled == true and #jLogs == 1
        and jLogs[1]:find('车位=2', 1, true) ~= nil
        and state.exists[jEntity] == true,
    ('handled=%s lines=%d: %s'):format(tostring(jHandled), #jLogs,
        table.concat(jLogs, ' | ')))

local cidK = 'cid-bayfar0011'
lib.taxi_player(state, 12, cidK, 'miner')
lib.taxi_quest(state, cidK, 'step_serve_trips')
local kStart = #captured.output
local kRequested = TaxiTrip.SpawnShiftTaxi(cidK)
local kRequest = lastSpawnRequest()
local kRegisteredBefore = #state.registerCalls
local kHandled, kEntity = simulateClientSpawn(12, kRequest, 12.0, 0.0, 0.0)   -- 12 m
stepTimers(300)
local kLogs = lib.logs(captured, '[taxi] 发车失败', kStart)
check('SHIFT_SPAWN_FAR_BAY_REJECTED',
    kRequested == true and kHandled == true
        and #state.registerCalls == kRegisteredBefore
        and #kLogs == 1 and kLogs[1]:find('原因=off_bay', 1, true) ~= nil
        and state.exists[kEntity] == false,
    ('requested=%s handled=%s registered=%d lines=%d: %s'):format(
        tostring(kRequested), tostring(kHandled), #state.registerCalls,
        #kLogs, table.concat(kLogs, ' | ')))

-- ── 3.6 车位全占满 → all_spots_busy（不叠加、不发请求） ──────────────
local occupancy = {}
for _, bay in ipairs(CAB_SPAWNS) do
    occupancy[#occupancy + 1] = newVehicleEntity(bay.x, bay.y, bay.z)
end
local cidL = 'cid-allbusy0012'
lib.taxi_player(state, 13, cidL, 'miner')
lib.taxi_quest(state, cidL, 'step_serve_trips')
local lRequestsBefore = #spawnRequests()
local lStart = #captured.output
local lOk, lReason = TaxiTrip.SpawnShiftTaxi(cidL)
local lLogs = lib.logs(captured, '[taxi] 发车失败', lStart)
check('SHIFT_SPAWN_ALL_SPOTS_BUSY',
    lOk == false and lReason == 'all_spots_busy'
        and #spawnRequests() == lRequestsBefore
        and #lLogs == 1 and lLogs[1]:find('原因=all_spots_busy', 1, true) ~= nil
        and lib.notify_count(state, 13, '车位都占满了') == 1,
    ('ok=%s reason=%s requests=%d lines=%d: %s'):format(
        tostring(lOk), tostring(lReason), #spawnRequests(), #lLogs,
        table.concat(lLogs, ' | ')))
for _, entity in ipairs(occupancy) do state.exists[entity] = false end

-- ── 4. 任务结束 → 收车（entity-registry 回收） ───────────────────────
local cidG = 'cid-release0007'
lib.taxi_player(state, 8, cidG, 'miner')
lib.taxi_quest(state, cidG, 'step_serve_trips')
local spawnedOk = TaxiTrip.SpawnShiftTaxi(cidG)
local gRequest = lastSpawnRequest()
local gSpawnOk, entityG = simulateClientSpawn(8, gRequest)
lib.fire(state, 'quest:server:onQuestCompleted', cidG, 'taxi_shift')
check('SHIFT_RELEASE_RECYCLES_REGISTERED_ENTITY',
    spawnedOk == true and gSpawnOk == true and #state.recycleCalls == 1
        and state.recycleCalls[1].citizenid == cidG
        and state.recycleCalls[1].questId == 'taxi_shift'
        and state.exists[entityG] == false,
    ('recycle=%d exists=%s'):format(#state.recycleCalls, tostring(state.exists[entityG])))
check('SHIFT_RELEASE_IS_IDEMPOTENT', TaxiTrip.ReleaseShiftTaxi(cidG, 'again') == false,
    '第二次收车应返回 not_spawned')

-- ── 5. 客户端回报失败 → 发车失败日志 + 通知 ──────────────────────────
local cidH = 'cid-broken0008'
lib.taxi_player(state, 9, cidH, 'miner')
lib.taxi_quest(state, cidH, 'step_serve_trips')
local hStart = #captured.output
local hRequested = TaxiTrip.SpawnShiftTaxi(cidH)
local hRequest = lastSpawnRequest()
local hOk, hCode = TaxiTrip.HandleShiftSpawnResult(
    9, hRequest.payload.request_id, false, 0, 'model_load_failed')
local hLogs = lib.logs(captured, '[taxi] 发车失败', hStart)
check('SHIFT_SPAWN_FAILURE_LOG',
    hRequested == true and hOk == false and hCode == 'model_load_failed'
        and #hLogs == 1 and hLogs[1]:find('cid=**0008', 1, true) ~= nil
        and hLogs[1]:find('原因=model_load_failed', 1, true) ~= nil,
    ('ok=%s code=%s lines=%d: %s'):format(tostring(hOk), tostring(hCode),
        #hLogs, table.concat(hLogs, ' | ')))
check('SHIFT_SPAWN_FAILURE_NOTIFY',
    lib.notify_count(state, 9, '班次车辆没准备好') == 1,
    ('notify=%d'):format(lib.notify_count(state, 9, '班次车辆没准备好')))

-- ── 6. 20 s 无回报 → 超时失败 ───────────────────────────────────────
local cidI = 'cid-timeout0009'
lib.taxi_player(state, 10, cidI, 'miner')
lib.taxi_quest(state, cidI, 'step_serve_trips')
local iStart = #captured.output
local iRequested = TaxiTrip.SpawnShiftTaxi(cidI)
stepTimers(500)
local iLogs = lib.logs(captured, '[taxi] 发车失败', iStart)
check('SHIFT_CLIENT_TIMEOUT_LOG',
    iRequested == true and #iLogs == 1
        and iLogs[1]:find('cid=**0009', 1, true) ~= nil
        and iLogs[1]:find('原因=client_timeout', 1, true) ~= nil,
    ('lines=%d: %s'):format(#iLogs, table.concat(iLogs, ' | ')))
check('SHIFT_CLIENT_TIMEOUT_NOTIFY',
    lib.notify_count(state, 10, '班次车辆没准备好') == 1,
    ('notify=%d'):format(lib.notify_count(state, 10, '班次车辆没准备好')))

-- ── 7. 客户端回报成功但服务端 15 s 看不到 → net_sync_timeout + 清理 ──
local cidN = 'cid-netsync0013'
lib.taxi_player(state, 14, cidN, 'miner')
lib.taxi_quest(state, cidN, 'step_serve_trips')
local nStart = #captured.output
local nRequested = TaxiTrip.SpawnShiftTaxi(cidN)
local nRequest = lastSpawnRequest()
local nSpot = nRequest.payload.spot
local nEntity = newVehicleEntity(nSpot.x, nSpot.y, nSpot.z)
state.plates[nEntity] = 'NOT-THIS-PLATE'   -- 车牌也不命中，服务端只能等
local nHandled = TaxiTrip.HandleShiftSpawnResult(14, nRequest.payload.request_id, true, 987654, nil)
stepTimers(400)
local nLogs = lib.logs(captured, '[taxi] 发车失败', nStart)
local nCleanup = cleanupRequests()[#cleanupRequests()]
check('SHIFT_SPAWN_NET_SYNC_TIMEOUT',
    nRequested == true and nHandled == true and #nLogs == 1
        and nLogs[1]:find('原因=net_sync_timeout', 1, true) ~= nil,
    ('requested=%s handled=%s lines=%d: %s'):format(tostring(nRequested),
        tostring(nHandled), #nLogs, table.concat(nLogs, ' | ')))
check('SHIFT_SPAWN_TIMEOUT_CLEANUP_REQUEST',
    nCleanup ~= nil and nCleanup.source == 14
        and nCleanup.payload.plate == nRequest.payload.plate
        and nCleanup.payload.request_id == nRequest.payload.request_id,
    ('cleanup=%s plate=%s'):format(tostring(nCleanup ~= nil),
        tostring(nCleanup and nCleanup.payload.plate)))
state.exists[nEntity] = false

-- ── 8. netId 解析不到时按车牌兜底（原生车牌带尾空格） ────────────────
local cidP = 'cid-plate0014'
lib.taxi_player(state, 15, cidP, 'miner')
lib.taxi_quest(state, cidP, 'step_serve_trips')
local pRequested = TaxiTrip.SpawnShiftTaxi(cidP)
local pRequest = lastSpawnRequest()
local pRegisteredBefore = #state.registerCalls
local pHandled, pEntity = simulateClientSpawn(
    15, pRequest, 0.0, 0.0, 0.0, pRequest.payload.plate .. '   ', 987654)
local pRegistered = state.registerCalls[#state.registerCalls]
check('SHIFT_SPAWN_PLATE_FALLBACK',
    pRequested == true and pHandled == true
        and #state.registerCalls == pRegisteredBefore + 1
        and pRegistered.citizenid == cidP
        and state.exists[pEntity] == true,
    ('requested=%s handled=%s registered=%d'):format(tostring(pRequested),
        tostring(pHandled), #state.registerCalls - pRegisteredBefore))

-- ── 9. NPC 上下车状态机（#531）：真跑客户端纯函数块 ──────────────────
local t0 = 100000
do
    local machine = npcFsm.NewNpcFsm(t0)
    local walk = npcFsm.NpcFsmStep(machine, t0, { driverArrived = true })
    local board = npcFsm.NpcFsmStep(machine, t0 + 100, { atDoor = true })
    local seated = npcFsm.NpcFsmStep(machine, t0 + 200, { seated = true })
    check('NPC_FSM_SPAWN_WALK_BOARD_SEATED',
        walk == 'walk_to_car' and board == 'board' and seated == 'seated'
            and machine.state == 'seated' and machine.retryUsed == false,
        ('actions=%s,%s,%s state=%s'):format(walk, board, seated, tostring(machine.state)))

    local retryFsm = npcFsm.NewNpcFsm(t0)
    npcFsm.NpcFsmStep(retryFsm, t0, { driverArrived = true })
    local retry = npcFsm.NpcFsmStep(retryFsm, t0 + npcFsm.NPC_FSM_WALK_TIMEOUT_MS + 1, {})
    check('NPC_FSM_WALK_TIMEOUT_RETRY_ONCE',
        retry == 'retry' and retryFsm.state == 'walking_to_car'
            and retryFsm.retryUsed == true,
        ('action=%s state=%s'):format(retry, tostring(retryFsm.state)))
    local cancel = npcFsm.NpcFsmStep(
        retryFsm, t0 + npcFsm.NPC_FSM_WALK_TIMEOUT_MS * 2 + 2, {})
    check('NPC_FSM_RETRY_THEN_CANCEL',
        cancel == 'cancel' and retryFsm.state == 'cancelled',
        ('action=%s state=%s'):format(cancel, tostring(retryFsm.state)))

    local boardFsm = npcFsm.NewNpcFsm(t0)
    npcFsm.NpcFsmStep(boardFsm, t0, { driverArrived = true })
    npcFsm.NpcFsmStep(boardFsm, t0 + 100, { atDoor = true })
    local boardRetry = npcFsm.NpcFsmStep(
        boardFsm, t0 + 100 + npcFsm.NPC_FSM_BOARD_TIMEOUT_MS + 1, {})
    check('NPC_FSM_BOARD_TIMEOUT_RETRY_ONCE',
        boardRetry == 'retry' and boardFsm.state == 'walking_to_car',
        ('action=%s state=%s'):format(boardRetry, tostring(boardFsm.state)))

    local goneFsm = npcFsm.NewNpcFsm(t0)
    npcFsm.NpcFsmStep(goneFsm, t0, { driverArrived = true })
    local gone = npcFsm.NpcFsmStep(goneFsm, t0 + 100, { vehicleGone = true })
    check('NPC_FSM_VEHICLE_GONE_BACK_TO_WAIT',
        gone == 'wait' and goneFsm.state == 'ped_spawned',
        ('action=%s state=%s'):format(gone, tostring(goneFsm.state)))

    local alight = npcFsm.NewNpcAlight(t0)
    local leave = npcFsm.NpcAlightStep(alight, t0, { inVehicle = true })
    local walkedOut = npcFsm.NpcAlightStep(alight, t0 + 100, { inVehicle = false })
    local wander = npcFsm.NpcAlightStep(alight, t0 + 200, { atExit = true })
    local deleted = npcFsm.NpcAlightStep(alight, t0 + 200 + 1001, { atExit = true })
    check('NPC_ALIGHT_OK_WITHIN_2S',
        leave == 'wait_leave' and walkedOut == 'walk_away' and wander == 'wander'
            and deleted == 'delete' and alight.state == 'done',
        ('actions=%s,%s,%s,%s'):format(leave, walkedOut, wander, deleted))

    local timeoutAlight = npcFsm.NewNpcAlight(t0)
    local stillIn = npcFsm.NpcAlightStep(timeoutAlight, t0, { inVehicle = true })
    local timedOut = npcFsm.NpcAlightStep(
        timeoutAlight, t0 + npcFsm.NPC_ALIGHT_TIMEOUT_MS + 1, { inVehicle = true })
    check('NPC_ALIGHT_TIMEOUT_DELETES',
        stillIn == 'wait_leave' and timedOut == 'timeout_delete'
            and timeoutAlight.state == 'done',
        ('actions=%s,%s'):format(stillIn, timedOut))
end

-- ── 10. HUD 数字格式（#532）：与热狗同套路，Lua 侧只此一份 ───────────
check('TAXI_FORMAT_FARE',
    taxiReadout.FormatFare(128.5) == '$128.50'
        and taxiReadout.FormatFare(0) == '$0.00'
        and taxiReadout.FormatFare(nil) == '$0.00',
    ('fare=%s zero=%s nil=%s'):format(
        taxiReadout.FormatFare(128.5), taxiReadout.FormatFare(0), taxiReadout.FormatFare(nil)))
check('TAXI_FORMAT_TRIP_TIME',
    taxiReadout.FormatTripTime(0) == '00:00'
        and taxiReadout.FormatTripTime(65) == '01:05'
        and taxiReadout.FormatTripTime(3661) == '1:01:01'
        and taxiReadout.FormatTripTime(nil) == '--:--',
    ('0=%s 65=%s 3661=%s nil=%s'):format(
        taxiReadout.FormatTripTime(0), taxiReadout.FormatTripTime(65),
        taxiReadout.FormatTripTime(3661), taxiReadout.FormatTripTime(nil)))
check('TAXI_FORMAT_DISTANCE',
    taxiReadout.FormatDistance(999.6) == '1000 m'
        and taxiReadout.FormatDistance(1500) == '1.5 km'
        and taxiReadout.FormatDistance(nil) == '0 m',
    ('999.6=%s 1500=%s nil=%s'):format(
        taxiReadout.FormatDistance(999.6), taxiReadout.FormatDistance(1500),
        taxiReadout.FormatDistance(nil)))

lib.emit(results)
