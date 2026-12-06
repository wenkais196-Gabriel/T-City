-- taxi_shift_probe.lua — 真加载 server/taxi_trip.lua，覆盖 #522/#526 的班次发车。
--
-- 判据：
--   1. 报到推进 → 服务端单播 taxi:client:state 生成请求；客户端回报 netId 后
--      登记 1 次 + 临时钥匙 + `[taxi] 发车`；重复报到不请求第二辆；
--   2. 客户端回报失败 / 10 s 无回报 → `[taxi] 发车失败 原因=…` + 玩家通知；
--   3. IsDriverOnShift 不再看 job.name / onduty（miner 回归）；任务不在 / 没车 → false；
--   4. 任务结束 → entity-registry 回收。
--
-- 骨架（state / native 桩 / 事件 / 定时器 / 输出）统一走 probe_lib.lua（#515）。
-- 用法：lua5.4 taxi_shift_probe.lua <custom-quest 资源目录>

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local RES = arg[1] or error('用法: lua5.4 taxi_shift_probe.lua <custom-quest资源目录>')
local source = lib.load_source(RES .. '/server/taxi_trip.lua')
local results = {}

local state = lib.taxi_state()
local newVehicleEntity = lib.taxi_vehicle_factory(state)

exports = lib.taxi_exports(state, {
    ['custom-vehicles'] = lib.taxi_keys_stub(state),
})
QuestEntityRegistry = lib.taxi_shift_registry(state)
QuestRegistry = {
    GetTemplate = function(questId)
        if questId ~= 'taxi_shift' then return nil end
        return lib.taxi_shift_template()
    end,
}

local captured = lib.stub(lib.taxi_stubs(state))

assert(load(source, 'taxi_trip.lua'))()

local function check(name, ok, detail) lib.check(results, name, ok, detail) end

--- 最近一次服务端 → 客户端的班次生成请求（复用 taxi:client:state）。
local function lastSpawnRequest()
    for index = #state.clientEvents, 1, -1 do
        local event = state.clientEvents[index]
        if event.name == 'taxi:client:state' and type(event.payload) == 'table'
            and event.payload.phase == 'spawn_taxi' then
            return event
        end
    end
    return nil
end

local function countSpawnRequests()
    local count = 0
    for _, event in ipairs(state.clientEvents) do
        if event.name == 'taxi:client:state' and type(event.payload) == 'table'
            and event.payload.phase == 'spawn_taxi' then
            count = count + 1
        end
    end
    return count
end

--- 模拟客户端成功生成：在请求里的第 bayIndex 个车位（可偏移）造实体 → 回报 netId。
local function simulateClientSpawn(citizenid, request, bayIndex, dx, dy, dz)
    assert(type(request) == 'table', '缺少 spawn 请求')
    local payload = request.payload
    local bays = type(payload.cab_spawns) == 'table' and payload.cab_spawns or {}
    local bay = bays[bayIndex or 1]
    assert(type(bay) == 'table', 'spawn 请求没带车位表')
    local entity = newVehicleEntity(bay.x + (dx or 0), bay.y + (dy or 0), bay.z + (dz or 0))
    local netId = lib.taxi_netid(state, entity)
    local ok = TaxiTrip.CompleteShiftSpawn(citizenid, payload.request_id, true, netId, nil)
    return ok, entity, netId
end

-- ── 1. 报到 → 客户端生成请求 → 回报成功 ─────────────────────────────
local cidA = 'cid-miner0001'
lib.taxi_player(state, 3, cidA, 'miner')
lib.taxi_quest(state, cidA, 'step_serve_trips')
local logStart = #captured.output
lib.fire(state, 'quest:server:onStepCompleted:taxi_shift:step_report_in', cidA)

local request = lastSpawnRequest()
check('SHIFT_REPORT_REQUESTS_CLIENT_SPAWN',
    request ~= nil and request.source == 3 and type(request.payload.request_id) == 'string'
        and request.payload.request_id ~= '' and request.payload.model == 'taxi'
        and request.payload.plate == 'TX00001',
    ('requests=%d source=%s plate=%s'):format(countSpawnRequests(),
        tostring(request and request.source), tostring(request and request.payload.plate)))
check('SHIFT_SPAWN_REQUEST_USES_DEPOT',
    request ~= nil and type(request.payload.depot) == 'table'
        and math.abs(request.payload.depot.x - 902.8) < 0.01
        and math.abs(request.payload.depot.y + 163.3) < 0.01
        and math.abs(request.payload.depot.z - 74.0) < 0.01,
    ('depot=%s'):format(request and request.payload.depot
        and ('%.1f,%.1f,%.1f'):format(request.payload.depot.x, request.payload.depot.y,
            request.payload.depot.z) or 'nil'))

-- #526 跟进：生成请求必须带固定车位表（客户端不再随机找路口节点）。
check('SHIFT_SPAWN_REQUEST_HAS_CAB_BAYS',
    request ~= nil and type(request.payload.cab_spawns) == 'table'
        and #request.payload.cab_spawns == 3
        and type(request.payload.cab_spawns[1].h) == 'number',
    ('bays=%s'):format(tostring(request and request.payload.cab_spawns
        and #request.payload.cab_spawns)))

local spawnOk, spawnedEntity, spawnedNetId = simulateClientSpawn(cidA, request)
check('SHIFT_CLIENT_SPAWN_COMPLETES', spawnOk == true and spawnedNetId ~= nil,
    ('ok=%s entity=%s netId=%s'):format(tostring(spawnOk), tostring(spawnedEntity),
        tostring(spawnedNetId)))

local registered = state.registerCalls[1]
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

-- 重复报到：不再请求第二辆；同一个 request 重复回报也不重复登记。
local requestsBefore = countSpawnRequests()
lib.fire(state, 'quest:server:onStepCompleted:taxi_shift:step_report_in', cidA)
check('SHIFT_REPORT_IDEMPOTENT_NO_SECOND_TAXI',
    state.created == 1 and #state.registerCalls == 1 and #state.keys == 1
        and countSpawnRequests() == requestsBefore,
    ('created=%d registered=%d keys=%d requests=%d'):format(
        state.created, #state.registerCalls, #state.keys, countSpawnRequests()))
check('SHIFT_REPORT_RETURNS_ALREADY_SPAWNED',
    TaxiTrip.SpawnShiftTaxi(cidA) == true and state.created == 1,
    ('created=%d'):format(state.created))
check('SHIFT_DUPLICATE_CLIENT_REPORT_IGNORED',
    TaxiTrip.CompleteShiftSpawn(cidA, request.payload.request_id, true, spawnedNetId, nil) == false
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
lib.drain_timers(state, 12)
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
lib.drain_timers(state, 12)
local eLogs = lib.logs(captured, '[taxi] 班次未启动', eStart)
check('SHIFT_START_FAILURE_NO_VEHICLE_LOG',
    #eLogs == 1 and eLogs[1]:find('cid=**0005', 1, true) ~= nil
        and eLogs[1]:find('原因=no_vehicle', 1, true) ~= nil,
    ('lines=%d: %s'):format(#eLogs, table.concat(eLogs, ' | ')))

local fStart = #captured.output
TaxiTrip.StartNpcShift('cid-offline0006')
lib.drain_timers(state, 12)
local fLogs = lib.logs(captured, '[taxi] 班次未启动', fStart)
check('SHIFT_START_FAILURE_NO_PLAYER_LOG',
    #fLogs == 1 and fLogs[1]:find('cid=**0006', 1, true) ~= nil
        and fLogs[1]:find('原因=no_player', 1, true) ~= nil,
    ('lines=%d: %s'):format(#fLogs, table.concat(fLogs, ' | ')))

-- ── 3.5 服务端复验：实体必须落在某个车位的 8 m 内（#526 跟进） ────────────
-- 距车位 5 m 通过、12 m 拒绝；随机路口生成的坐标过不了这一条。
local cidJ = 'cid-baynear0010'
lib.taxi_player(state, 11, cidJ, 'miner')
lib.taxi_quest(state, cidJ, 'step_serve_trips')
local jStart = #captured.output
local jRequested = TaxiTrip.SpawnShiftTaxi(cidJ)
local jRequest = lastSpawnRequest()
local jOk = simulateClientSpawn(cidJ, jRequest, 2, 3.0, 4.0, 0.0)   -- 5 m
local jLogs = lib.logs(captured, '[taxi] 发车', jStart)
check('SHIFT_SPAWN_NEAR_BAY_ACCEPTED',
    jRequested == true and jOk == true and #jLogs == 1
        and jLogs[1]:find('车位=2', 1, true) ~= nil,
    ('requested=%s ok=%s lines=%d: %s'):format(tostring(jRequested), tostring(jOk),
        #jLogs, table.concat(jLogs, ' | ')))

local cidK = 'cid-bayfar0011'
lib.taxi_player(state, 12, cidK, 'miner')
lib.taxi_quest(state, cidK, 'step_serve_trips')
local kStart = #captured.output
local kRequested = TaxiTrip.SpawnShiftTaxi(cidK)
local kRequest = lastSpawnRequest()
local kBay = kRequest.payload.cab_spawns[1]
local kEntity = newVehicleEntity(kBay.x + 12.0, kBay.y, kBay.z)
local kNetId = lib.taxi_netid(state, kEntity)
local kOk, kCode = TaxiTrip.CompleteShiftSpawn(
    cidK, kRequest.payload.request_id, true, kNetId, nil)
local kLogs = lib.logs(captured, '[taxi] 发车失败', kStart)
check('SHIFT_SPAWN_FAR_BAY_REJECTED',
    kRequested == true and kOk == false and kCode == 'off_bay'
        and #kLogs == 1 and kLogs[1]:find('原因=off_bay', 1, true) ~= nil,
    ('requested=%s ok=%s code=%s lines=%d: %s'):format(
        tostring(kRequested), tostring(kOk), tostring(kCode),
        #kLogs, table.concat(kLogs, ' | ')))

-- ── 4. 任务结束 → 收车（entity-registry 回收） ───────────────────────
local cidG = 'cid-release0007'
lib.taxi_player(state, 8, cidG, 'miner')
lib.taxi_quest(state, cidG, 'step_serve_trips')
local spawnedOk = TaxiTrip.SpawnShiftTaxi(cidG)
local gRequest = lastSpawnRequest()
local gSpawnOk, entityG = simulateClientSpawn(cidG, gRequest)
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
local hOk, hCode = TaxiTrip.CompleteShiftSpawn(
    cidH, hRequest.payload.request_id, false, 0, 'model_load_failed')
lib.drain_timers(state, 12)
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

-- ── 6. 10 s 无回报 → 超时失败 ───────────────────────────────────────
local cidI = 'cid-timeout0009'
lib.taxi_player(state, 10, cidI, 'miner')
lib.taxi_quest(state, cidI, 'step_serve_trips')
state.timers = {}
local iStart = #captured.output
local iRequested = TaxiTrip.SpawnShiftTaxi(cidI)
lib.drain_timers(state, 12)
local iLogs = lib.logs(captured, '[taxi] 发车失败', iStart)
check('SHIFT_CLIENT_TIMEOUT_LOG',
    iRequested == true and #iLogs == 1
        and iLogs[1]:find('cid=**0009', 1, true) ~= nil
        and iLogs[1]:find('原因=client_timeout', 1, true) ~= nil,
    ('lines=%d: %s'):format(#iLogs, table.concat(iLogs, ' | ')))
check('SHIFT_CLIENT_TIMEOUT_NOTIFY',
    lib.notify_count(state, 10, '班次车辆没准备好') == 1,
    ('notify=%d'):format(lib.notify_count(state, 10, '班次车辆没准备好')))

lib.emit(results)
