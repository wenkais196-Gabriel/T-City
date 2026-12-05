-- taxi_shift_probe.lua — 真加载 server/taxi_trip.lua，覆盖 #522 的三个缺口。
--
-- 判据：
--   1. 报到推进 → 1 辆车 + 临时钥匙 + entity-registry 登记 1 次；再推进不生成第二辆；
--   2. IsDriverOnShift 不再看 job.name / onduty（miner 回归）；任务不在 / 没车 → false；
--   3. StartNpcShift 重试耗尽 → `[taxi] 班次未启动 …` + QBCore:Notify；
--   4. 发车实体迟迟不落地 → `[taxi] 发车失败 原因=entity_not_ready`（非阻塞续做）；
--   5. 任务结束 → entity-registry 回收。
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

local captured = lib.stub(lib.taxi_stubs(state, {
    CreateVehicleServerSetter = function(model, _, x, y, z)
        state.createdModels[#state.createdModels + 1] = model
        return newVehicleEntity(x, y, z)
    end,
}))

assert(load(source, 'taxi_trip.lua'))()

local function check(name, ok, detail) lib.check(results, name, ok, detail) end

-- ── 1. 报到发车 + 幂等 ───────────────────────────────────────────────
local cidA = 'cid-miner0001'
lib.taxi_player(state, 3, cidA, 'miner')
lib.taxi_quest(state, cidA, 'step_serve_trips')
local logStart = #captured.output
lib.fire(state, 'quest:server:onStepCompleted:taxi_shift:step_report_in', cidA)
lib.drain_timers(state, 12)

check('SHIFT_REPORT_SPAWNS_ONE_TAXI', state.created == 1,
    ('created=%d'):format(state.created))
check('SHIFT_SPAWN_MODEL_IS_TAXI', state.createdModels[1] == 'taxi',
    ('model=%s'):format(tostring(state.createdModels[1])))

local registered = state.registerCalls[1]
check('SHIFT_SPAWN_ENTITY_REGISTERED_ONCE',
    #state.registerCalls == 1 and registered ~= nil
        and registered.citizenid == cidA and registered.questId == 'taxi_shift'
        and registered.entityType == 'shift_taxi',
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
        and spawnLogs[1]:find('车牌=TX00001', 1, true) ~= nil
        and spawnLogs[1]:find('车行=(200,-1000,29)', 1, true) ~= nil,
    ('lines=%d: %s'):format(#spawnLogs, table.concat(spawnLogs, ' | ')))

local spawnCoords = state.coords[state.lastEntity]
local spawnDistance = #(spawnCoords - lib.vector3(200.0, -1000.0, 29.0))
check('SHIFT_SPAWN_RING_8_TO_20M', spawnDistance >= 8.0 and spawnDistance <= 20.0,
    ('distance=%.1fm'):format(spawnDistance))

lib.fire(state, 'quest:server:onStepCompleted:taxi_shift:step_report_in', cidA)
lib.drain_timers(state, 12)
check('SHIFT_REPORT_IDEMPOTENT_NO_SECOND_TAXI',
    state.created == 1 and #state.registerCalls == 1 and #state.keys == 1,
    ('created=%d registered=%d keys=%d'):format(state.created, #state.registerCalls, #state.keys))
check('SHIFT_REPORT_RETURNS_ALREADY_SPAWNED',
    TaxiTrip.SpawnShiftTaxi(cidA) == true and state.created == 1,
    ('created=%d'):format(state.created))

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

-- ── 4. 任务结束 → 收车（entity-registry 回收） ───────────────────────
local cidG = 'cid-release0007'
lib.taxi_player(state, 8, cidG, 'miner')
lib.taxi_quest(state, cidG, 'step_serve_trips')
local spawnedOk = TaxiTrip.SpawnShiftTaxi(cidG)
local entityG = state.lastEntity
lib.fire(state, 'quest:server:onQuestCompleted', cidG, 'taxi_shift')
check('SHIFT_RELEASE_RECYCLES_REGISTERED_ENTITY',
    spawnedOk == true and #state.recycleCalls == 1
        and state.recycleCalls[1].citizenid == cidG
        and state.recycleCalls[1].questId == 'taxi_shift'
        and state.exists[entityG] == false,
    ('recycle=%d exists=%s'):format(#state.recycleCalls, tostring(state.exists[entityG])))
check('SHIFT_RELEASE_IS_IDEMPOTENT', TaxiTrip.ReleaseShiftTaxi(cidG, 'again') == false,
    '第二次收车应返回 not_spawned')

-- ── 5. 实体迟迟不落地 → 非阻塞续做后报发车失败 ───────────────────────
local cidH = 'cid-broken0008'
lib.taxi_player(state, 9, cidH, 'miner')
lib.taxi_quest(state, cidH, 'step_serve_trips')
state.brokenSpawns = true
state.timers = {}
local hStart = #captured.output
local hOk = TaxiTrip.SpawnShiftTaxi(cidH)
lib.drain_timers(state, 12)
local hLogs = lib.logs(captured, '[taxi] 发车失败', hStart)
check('SHIFT_SPAWN_FAILURE_LOG',
    hOk == true and #hLogs == 1
        and hLogs[1]:find('cid=**0008', 1, true) ~= nil
        and hLogs[1]:find('原因=entity_not_ready', 1, true) ~= nil,
    ('ok=%s lines=%d: %s'):format(tostring(hOk), #hLogs, table.concat(hLogs, ' | ')))
check('SHIFT_SPAWN_FAILURE_NOTIFY',
    lib.notify_count(state, 9, '班次车辆没准备好') == 1,
    ('notify=%d'):format(lib.notify_count(state, 9, '班次车辆没准备好')))
state.brokenSpawns = false

lib.emit(results)
