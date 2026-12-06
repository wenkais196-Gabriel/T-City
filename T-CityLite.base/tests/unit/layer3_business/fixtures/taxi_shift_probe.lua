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
state.failCalls = {}
state.abandonCalls = {}
local newVehicleEntity = lib.taxi_vehicle_factory(state)

--- 班次司机：cash 默认给足押金（#533 $200）；单个用例可以再改 player.money.cash。
local SHIFT_CASH = 1000
local function shiftPlayer(stateArg, source, citizenid, jobName)
    local player, ped = lib.taxi_player(stateArg or state, source, citizenid, jobName, 0)
    player.money.cash = SHIFT_CASH
    return player, ped
end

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

--- #533 的长定时器（班次交班时限，默认 20 分钟）不能跟着短超时一起被 stepTimers
--- 拖到未来 —— 那会把别的用例里还活着的班次一起判超时。> 60 s 的定时器单独排队，
--- 由 drainDeferred 显式触发（模拟「放着不管到时限」）。
local DeferredTimers = {}
local function schedule(ms, fn)
    local timer = { ms = ms, due = (state.clock or 0) + (ms or 0), fn = fn }
    if (ms or 0) > 60 * 1000 then
        DeferredTimers[#DeferredTimers + 1] = timer
    else
        state.timers[#state.timers + 1] = timer
    end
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

--- 显式触发长定时器（班次交班时限）。按 due 排序，推进假时钟。
local function drainDeferred(limit)
    local count = 0
    while #DeferredTimers > 0 and count < (limit or 2000) do
        local bestIndex, best = nil, nil
        for index, timer in ipairs(DeferredTimers) do
            if not best or timer.due < best.due then bestIndex, best = index, timer end
        end
        table.remove(DeferredTimers, bestIndex)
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
    -- #533 超时要走 QuestManager.FailQuest（真实实现会再触发 onQuestFailed）。
    QuestManager = {
        FailQuest = function(source, questId, reason)
            state.failCalls[#state.failCalls + 1] = {
                source = source, questId = questId, reason = reason,
            }
            return true
        end,
        AbandonQuest = function(source, questId)
            state.abandonCalls[#state.abandonCalls + 1] = {
                source = source, questId = questId,
            }
            return true
        end,
    },
    GetCurrentResourceName = function() return 'custom-quest' end,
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
shiftPlayer(state,3, cidA, 'miner')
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
        and #spawnRequests() == requestsBefore
        and state.players[3].money.cash == SHIFT_CASH - 200,   -- #533 押金只收一次
    ('created=%d registered=%d keys=%d requests=%d cash=%s'):format(
        state.created, #state.registerCalls, #state.keys, #spawnRequests(),
        tostring(state.players[3].money.cash)))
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
local _, pedB = shiftPlayer(state,4, cidB, 'miner')
lib.taxi_quest(state, cidB, 'step_serve_trips')
state.vehicles[pedB] = 555
state.exists[555] = true
check('SHIFT_IN_VEHICLE_WITHOUT_SPAWN_IS_ON_SHIFT', TaxiTrip.IsDriverOnShift(4) == true,
    '活跃班次 + 人在车里 → 在班')

local cidC = 'cid-noveh0003'
local _, pedC = shiftPlayer(state,5, cidC, 'miner')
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
shiftPlayer(state,6, cidD, 'miner')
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
local _, pedE = shiftPlayer(state,7, cidE, 'miner')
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
shiftPlayer(state,11, cidJ, 'miner')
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
shiftPlayer(state,12, cidK, 'miner')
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
shiftPlayer(state,13, cidL, 'miner')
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
shiftPlayer(state,8, cidG, 'miner')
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
shiftPlayer(state,9, cidH, 'miner')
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
shiftPlayer(state,10, cidI, 'miner')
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
shiftPlayer(state,14, cidN, 'miner')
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
shiftPlayer(state,15, cidP, 'miner')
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
-- ==============================================================
-- 9. #533 车辆生命周期：押金 / 交班时限 / 双侧回收 / 孤儿清扫
-- ==============================================================

--- 每个 cid 的回收次数（前面的用例也 release 过，不能用全局计数）。
local function recycleCount(citizenid)
    local count = 0
    for _, call in ipairs(state.recycleCalls) do
        if call.citizenid == citizenid and call.questId == 'taxi_shift' then count = count + 1 end
    end
    return count
end

local function cleanupFor(source)
    local list = cleanupRequests()
    for index = #list, 1, -1 do
        if list[index].source == source then return list[index] end
    end
    return nil
end

-- 前面的用例还有活着的班次记录；先清内存 + 作废旧定时器，避免超时串台。
TaxiTrip.Reset()
state.timers = {}
DeferredTimers = {}

-- 9.1 报到发车收押金（$200 现金）→ 正常收班全额退 + 双侧回收
local cidDep = 'cid-deposit2001'
shiftPlayer(state, 20, cidDep, 'miner')
state.players[20].money.cash = 500
lib.taxi_quest(state, cidDep, 'step_serve_trips')
local depLogStart = #captured.output
local depRequested = TaxiTrip.SpawnShiftTaxi(cidDep)
local depRequest = lastSpawnRequest()
local depRecord = TaxiTrip.GetShiftVehicle(cidDep)
local depSpawnOk, depEntity = simulateClientSpawn(20, depRequest)
local depLogs = lib.logs(captured, '[taxi] 押金收取', depLogStart)
check('SHIFT_DEPOSIT_CHARGED_ON_SPAWN',
    depRequested == true and depSpawnOk == true
        and state.players[20].money.cash == 300
        and depRecord ~= nil and depRecord.deposit == 200
        and depRecord.depositState == 'held'
        and #depLogs == 1 and depLogs[1]:find('金额=$200', 1, true) ~= nil,
    ('requested=%s spawn=%s cash=%s deposit=%s state=%s: %s'):format(
        tostring(depRequested), tostring(depSpawnOk), tostring(state.players[20].money.cash),
        tostring(depRecord and depRecord.deposit), tostring(depRecord and depRecord.depositState),
        table.concat(depLogs, ' | ')))

local depCleanBefore = cleanupFor(20)
local depReleaseLogStart = #captured.output
lib.fire(state, 'quest:server:onQuestCompleted', cidDep, 'taxi_shift')
local depReleaseLogs = lib.logs(captured, '[taxi] 回收', depReleaseLogStart)
local depRefundLogs = lib.logs(captured, '[taxi] 押金退回', depReleaseLogStart)
local depCleanup = cleanupFor(20)
check('SHIFT_DEPOSIT_REFUNDED_ON_COMPLETE',
    state.players[20].money.cash == 500
        and TaxiTrip.GetShiftVehicle(cidDep) == nil
        and state.exists[depEntity] == false,
    ('cash=%s record=%s exists=%s'):format(tostring(state.players[20].money.cash),
        tostring(TaxiTrip.GetShiftVehicle(cidDep)), tostring(state.exists[depEntity])))
check('SHIFT_RECYCLE_LOG',
    #depReleaseLogs == 1
        and depReleaseLogs[1]:find('[taxi] 回收 cid=**2001', 1, true) ~= nil
        and depReleaseLogs[1]:find('原因=shift_complete', 1, true) ~= nil
        and depReleaseLogs[1]:find('车牌=' .. depRecord.plate, 1, true) ~= nil
        and depReleaseLogs[1]:find('来源=registry', 1, true) ~= nil,
    ('lines=%d: %s'):format(#depReleaseLogs, table.concat(depReleaseLogs, ' | ')))
check('SHIFT_RECYCLE_CLIENT_CLEANUP',
    depCleanup ~= nil and depCleanBefore == nil
        and depCleanup.payload.plate == depRecord.plate
        and depCleanup.payload.mode == 'shift',
    ('cleanup=%s plate=%s'):format(tostring(depCleanup ~= nil),
        tostring(depCleanup and depCleanup.payload.plate)))
check('SHIFT_RECYCLE_IDEMPOTENT_NO_DOUBLE_REFUND',
    TaxiTrip.ReleaseShiftTaxi(cidDep, 'shift_complete') == false
        and state.players[20].money.cash == 500
        and #depRefundLogs == 1,
    ('cash=%s refundLogs=%d'):format(tostring(state.players[20].money.cash), #depRefundLogs))

-- 9.2 现金不足 → 不发车 + 差额提示（钱不动）
local cidPoor = 'cid-poor0002'
shiftPlayer(state, 21, cidPoor, 'miner')
state.players[21].money.cash = 50
lib.taxi_quest(state, cidPoor, 'step_serve_trips')
local poorRequestsBefore = #spawnRequests()
local poorOk, poorReason, poorShortfall = TaxiTrip.SpawnShiftTaxi(cidPoor)
check('SHIFT_DEPOSIT_MISSING_BLOCKS_SPAWN',
    poorOk == false and poorReason == 'deposit_missing' and poorShortfall == 150
        and state.players[21].money.cash == 50
        and #spawnRequests() == poorRequestsBefore
        and TaxiTrip.GetShiftVehicle(cidPoor) == nil,
    ('ok=%s reason=%s shortfall=%s cash=%s requests=%d'):format(
        tostring(poorOk), tostring(poorReason), tostring(poorShortfall),
        tostring(state.players[21].money.cash), #spawnRequests() - poorRequestsBefore))
check('SHIFT_DEPOSIT_MISSING_NOTIFY_SHORTFALL',
    lib.notify_count(state, 21, '还差 $150') == 1,
    ('notify=%d'):format(lib.notify_count(state, 21, '还差 $150')))

-- 9.3 交班时限到点：押金没收 + 回收 + 任务 failed（QuestManager.FailQuest）
local cidLate = 'cid-late0003'
shiftPlayer(state, 22, cidLate, 'miner')
state.players[22].money.cash = 500
lib.taxi_quest(state, cidLate, 'step_serve_trips')
local lateRequested = TaxiTrip.SpawnShiftTaxi(cidLate)
local lateRequest = lastSpawnRequest()
local lateRecord = TaxiTrip.GetShiftVehicle(cidLate)
local lateSpawnOk, lateEntity = simulateClientSpawn(22, lateRequest)
local failBefore = #state.failCalls
local lateLogStart = #captured.output
local drained = drainDeferred()
local lateRecordAfter = TaxiTrip.GetShiftVehicle(cidLate)
local lateForfeitLogs = lib.logs(captured, '[taxi] 押金没收', lateLogStart)
local lateRecycleLogs = lib.logs(captured, '[taxi] 回收', lateLogStart)
local lateCleanup = cleanupFor(22)
check('SHIFT_TIMEOUT_DEPOSIT_FORFEITED',
    lateRequested == true and lateSpawnOk == true and drained >= 1
        and state.players[22].money.cash == 300
        and lateRecordAfter == nil
        and lateRecord.depositState == 'settled' and lateRecord.depositForfeited == 200
        and #lateForfeitLogs == 1
        and lateForfeitLogs[1]:find('原因=shift_timeout_forfeit', 1, true) ~= nil,
    ('drained=%d cash=%s record=%s state=%s forfeited=%s: %s'):format(
        drained, tostring(state.players[22].money.cash), tostring(lateRecordAfter),
        tostring(lateRecord and lateRecord.depositState),
        tostring(lateRecord and lateRecord.depositForfeited),
        table.concat(lateForfeitLogs, ' | ')))
check('SHIFT_TIMEOUT_FAIL_QUEST',
    #state.failCalls == failBefore + 1
        and state.failCalls[failBefore + 1].questId == 'taxi_shift'
        and state.failCalls[failBefore + 1].reason == 'shift_timeout',
    ('calls=%d reason=%s'):format(#state.failCalls,
        tostring(state.failCalls[#state.failCalls] and state.failCalls[#state.failCalls].reason)))
check('SHIFT_TIMEOUT_RECYCLE_LOG',
    #lateRecycleLogs == 1
        and lateRecycleLogs[1]:find('cid=**0003', 1, true) ~= nil
        and lateRecycleLogs[1]:find('原因=shift_timeout_forfeit', 1, true) ~= nil
        and lateRecycleLogs[1]:find('来源=registry', 1, true) ~= nil
        and state.exists[lateEntity] == false,
    ('lines=%d exists=%s: %s'):format(#lateRecycleLogs, tostring(state.exists[lateEntity]),
        table.concat(lateRecycleLogs, ' | ')))
check('SHIFT_TIMEOUT_CLIENT_CLEANUP',
    lateCleanup ~= nil and lateCleanup.payload.plate == lateRecord.plate,
    ('cleanup=%s plate=%s'):format(tostring(lateCleanup ~= nil),
        tostring(lateCleanup and lateCleanup.payload.plate)))
local lateCash = state.players[22].money.cash
local lateRecycles = recycleCount(cidLate)
TaxiTrip.HandleShiftTimeout(cidLate)
check('SHIFT_TIMEOUT_IDEMPOTENT',
    state.players[22].money.cash == lateCash and recycleCount(cidLate) == lateRecycles,
    ('cash=%s recycles=%d'):format(tostring(state.players[22].money.cash), recycleCount(cidLate)))

-- 9.4 主动放弃：退一半（$100）
local cidQuit = 'cid-quit0004'
shiftPlayer(state, 23, cidQuit, 'miner')
state.players[23].money.cash = 500
lib.taxi_quest(state, cidQuit, 'step_serve_trips')
local quitRequested = TaxiTrip.SpawnShiftTaxi(cidQuit)
local quitSpawnOk = simulateClientSpawn(23, lastSpawnRequest())
local quitLogStart = #captured.output
local quitReleased = TaxiTrip.ReleaseShiftTaxi(cidQuit, 'shift_abandoned')
local quitRefundLogs = lib.logs(captured, '[taxi] 押金退回', quitLogStart)
local quitRecycleLogs = lib.logs(captured, '[taxi] 回收', quitLogStart)
check('SHIFT_ABANDON_REFUND_HALF',
    quitRequested == true and quitSpawnOk == true and quitReleased == true
        and state.players[23].money.cash == 400
        and #quitRefundLogs == 1
        and quitRefundLogs[1]:find('金额=$100', 1, true) ~= nil
        and #quitRecycleLogs == 1
        and quitRecycleLogs[1]:find('原因=shift_abandoned', 1, true) ~= nil,
    ('cash=%s: %s | %s'):format(tostring(state.players[23].money.cash),
        table.concat(quitRefundLogs, ' | '), table.concat(quitRecycleLogs, ' | ')))

-- 9.5 掉线：全额退（不是玩家能控制的违约）+ 任务 abandoned
local cidDrop = 'cid-drop0005'
shiftPlayer(state, 24, cidDrop, 'miner')
state.players[24].money.cash = 800
lib.taxi_quest(state, cidDrop, 'step_serve_trips')
local dropRequested = TaxiTrip.SpawnShiftTaxi(cidDrop)
local dropSpawnOk = simulateClientSpawn(24, lastSpawnRequest())
local abandonBefore = #state.abandonCalls
lib.fire(state, 'QBCore:Server:PlayerDropped', state.players[24])
local dropAbandon = state.abandonCalls[#state.abandonCalls]
check('SHIFT_DROP_REFUND_FULL',
    dropRequested == true and dropSpawnOk == true
        and state.players[24].money.cash == 800
        and TaxiTrip.GetShiftVehicle(cidDrop) == nil
        and #state.abandonCalls == abandonBefore + 1
        and dropAbandon.source == 24 and dropAbandon.questId == 'taxi_shift',
    ('cash=%s abandon=%s/%s'):format(tostring(state.players[24].money.cash),
        tostring(dropAbandon and dropAbandon.source), tostring(dropAbandon and dropAbandon.questId)))

-- 9.5b 客户端还没回报（pending）时收车：注册表里没有这辆车，必须走 fallback
-- 按车牌扫掉客户端已经创建出来的实体，否则会留下孤儿车。
local cidPend = 'cid-pend0008'
shiftPlayer(state, 27, cidPend, 'miner')
state.players[27].money.cash = 500
lib.taxi_quest(state, cidPend, 'step_serve_trips')
local pendRequested = TaxiTrip.SpawnShiftTaxi(cidPend)
local pendRequest = lastSpawnRequest()
local pendEntity = newVehicleEntity(
    pendRequest.payload.spot.x, pendRequest.payload.spot.y, pendRequest.payload.spot.z)
state.plates[pendEntity] = pendRequest.payload.plate
state.exists[pendEntity] = true
local pendLogStart = #captured.output
local pendReleased = TaxiTrip.ReleaseShiftTaxi(cidPend, 'shift_abandoned')
local pendLogs = lib.logs(captured, '[taxi] 回收', pendLogStart)
local pendCleanup = cleanupFor(27)
check('SHIFT_PENDING_RELEASE_FALLBACK',
    pendRequested == true and pendReleased == true
        and state.players[27].money.cash == 400
        and state.exists[pendEntity] == false
        and #pendLogs == 1
        and pendLogs[1]:find('来源=fallback', 1, true) ~= nil
        and pendCleanup ~= nil and pendCleanup.payload.plate == pendRequest.payload.plate,
    ('requested=%s released=%s cash=%s exists=%s cleanup=%s: %s'):format(
        tostring(pendRequested), tostring(pendReleased), tostring(state.players[27].money.cash),
        tostring(state.exists[pendEntity]), tostring(pendCleanup ~= nil),
        table.concat(pendLogs, ' | ')))

-- 9.6 服务端重启：内存里还挂着的押金全部原路退回
local cidStop1 = 'cid-stop0006'
local cidStop2 = 'cid-stop0007'
shiftPlayer(state, 25, cidStop1, 'miner')
shiftPlayer(state, 26, cidStop2, 'miner')
state.players[25].money.cash = 500
state.players[26].money.cash = 500
lib.taxi_quest(state, cidStop1, 'step_serve_trips')
lib.taxi_quest(state, cidStop2, 'step_serve_trips')
TaxiTrip.SpawnShiftTaxi(cidStop1)
simulateClientSpawn(25, lastSpawnRequest())
TaxiTrip.SpawnShiftTaxi(cidStop2)
simulateClientSpawn(26, lastSpawnRequest())
local stopped = TaxiTrip.RefundAllShiftDeposits('resource_stop')
check('SHIFT_RESOURCE_STOP_REFUND_ALL',
    stopped == 2
        and state.players[25].money.cash == 500 and state.players[26].money.cash == 500
        and TaxiTrip.GetShiftVehicle(cidStop1) == nil
        and TaxiTrip.GetShiftVehicle(cidStop2) == nil,
    ('stopped=%d cash1=%s cash2=%s'):format(stopped,
        tostring(state.players[25].money.cash), tostring(state.players[26].money.cash)))

-- 9.7 启动孤儿清扫：只删 TX 前缀，非班次车保留
local sweepLogStart = #captured.output
local orphan = newVehicleEntity(902.8, -160.0, 74.0)
state.plates[orphan] = 'TX90001'
state.exists[orphan] = true
local keep = newVehicleEntity(902.8, -150.0, 74.0)
state.plates[keep] = 'ABC1234'
state.exists[keep] = true
local swept = TaxiTrip.SweepOrphanShiftTaxis()
local sweepLogs = lib.logs(captured, '[taxi] 孤儿清扫', sweepLogStart)
check('SHIFT_ORPHAN_SWEEP_BY_PLATE_PREFIX',
    swept >= 1 and state.exists[orphan] == false and state.exists[keep] == true,
    ('swept=%d orphan=%s keep=%s'):format(swept, tostring(state.exists[orphan]),
        tostring(state.exists[keep])))
check('SHIFT_ORPHAN_SWEEP_LOG',
    #sweepLogs == 1 and sweepLogs[1]:find('车牌前缀=TX', 1, true) ~= nil
        and sweepLogs[1]:find('删除=', 1, true) ~= nil,
    ('lines=%d: %s'):format(#sweepLogs, table.concat(sweepLogs, ' | ')))

-- ==============================================================
-- 10. #534 计费口径（NPC 单；mode=player 不动）
-- ==============================================================

local function rowById(rows, id)
    for _, row in ipairs(rows or {}) do
        if row.id == id then return row end
    end
    return nil
end

local function rowSum(rows)
    local sum = 0
    for _, row in ipairs(rows or {}) do sum = sum + (tonumber(row.amount) or 0) end
    return sum
end

local cfg534 = TaxiTrip.Config.npc
check('NPC_534_CONFIG_DEFAULTS',
    cfg534.refRoadFactor == 1.35 and cfg534.expectedBaseSec == 45.0
        and cfg534.expectedSpeedMps == 12.0 and cfg534.timeTolerance == 1.5
        and cfg534.timeCancelFactor == 2.0 and cfg534.detourFactorMax == 1.6
        and cfg534.earlyTimeRatio == 0.7 and cfg534.earlyDistanceRatio == 1.1
        and cfg534.earlyTipMultiplier == 1.25 and cfg534.earlyTipCap == 150.0
        and cfg534.maxTripTotal == 400.0,
    ('ref=%s base=%s speed=%s tol=%s cancel=%s detour=%s early=%s/%s ×%s ≤%s cap=%s'):format(
        tostring(cfg534.refRoadFactor), tostring(cfg534.expectedBaseSec),
        tostring(cfg534.expectedSpeedMps), tostring(cfg534.timeTolerance),
        tostring(cfg534.timeCancelFactor), tostring(cfg534.detourFactorMax),
        tostring(cfg534.earlyTimeRatio), tostring(cfg534.earlyDistanceRatio),
        tostring(cfg534.earlyTipMultiplier), tostring(cfg534.earlyTipCap),
        tostring(cfg534.maxTripTotal)))

local REF = 2000.0
local EXPECTED = 45.0 + REF / 12.0          -- 211.67 s
local LIMIT = EXPECTED * 1.5                -- 317.5 s

-- 10.1 超时封顶：3000 m 慢开 400 s → 里程费按参考 2000 m 封顶，账单多一行「超时扣减」
local timeCapped = TaxiTrip.ComputeNpcFare(3000.0, 0.0, {
    referenceM = REF, elapsedSec = 400.0, tripId = 'probe-time-cap',
})
check('NPC_TIME_CAP_DEDUCTION',
    timeCapped.timeDeduction > 0
        and math.abs(timeCapped.distance - (REF - 500.0) / 1000.0 * 3.0) < 0.011
        and rowById(timeCapped.rows, 'time_deduction') ~= nil
        and rowById(timeCapped.rows, 'time_deduction').label == '超时扣减'
        and math.abs(rowSum(timeCapped.rows) - timeCapped.net) < 0.011,
    ('elapsed=400 limit=%.1f distance=%.2f ded=%.2f rows=%d sum=%.2f net=%.2f'):format(
        LIMIT, timeCapped.distance, timeCapped.timeDeduction, #timeCapped.rows,
        rowSum(timeCapped.rows), timeCapped.net))

-- 10.2 超过「上限」2 倍（= 期望 ×3）→ 按取消：只收起步价、不给小费、不推进班次
local cancelled = TaxiTrip.ComputeNpcFare(3000.0, 30.0, {
    referenceM = REF, elapsedSec = LIMIT * 2.0 + 1.0, tripId = 'probe-time-cancel',
})
check('NPC_TIME_2X_CANCEL_BASE_ONLY',
    cancelled.cancelled == true and cancelled.timeoutCancelled == true
        and cancelled.distance == 0 and cancelled.wait == 0 and cancelled.tip == 0
        and cancelled.total == 20.0 and math.abs(cancelled.net - 17.0) < 0.011,
    ('cancelled=%s distance=%s wait=%s tip=%s total=%s net=%s'):format(
        tostring(cancelled.cancelled), tostring(cancelled.distance), tostring(cancelled.wait),
        tostring(cancelled.tip), tostring(cancelled.total), tostring(cancelled.net)))

-- 10.3 绕路系数 1.8：超出参考 ×1.6 的 400 m 不计费，账单多一行「绕路扣减」
local detour = TaxiTrip.ComputeNpcFare(3600.0, 0.0, {
    referenceM = REF, elapsedSec = 200.0, tripId = 'probe-detour',
})
check('NPC_DETOUR_1_8_EXCESS_NOT_CHARGED',
    math.abs(detour.detourRatio - 1.8) < 0.001 and detour.detourDeduction > 0
        and math.abs(detour.distance - (REF * 1.6 - 500.0) / 1000.0 * 3.0) < 0.011
        and rowById(detour.rows, 'detour_deduction') ~= nil
        and rowById(detour.rows, 'detour_deduction').label == '绕路扣减'
        and math.abs(rowSum(detour.rows) - detour.net) < 0.011,
    ('ratio=%.2f distance=%.2f ded=%.2f rows=%d sum=%.2f net=%.2f'):format(
        detour.detourRatio or 0, detour.distance, detour.detourDeduction, #detour.rows,
        rowSum(detour.rows), detour.net))

-- 10.4 提前送达：小费 ×1.25，最终封顶 $150（临时抬高小费让封顶真的咬住）
local savedTipMin, savedTipMax, savedTipFullAtM =
    cfg534.tipMin, cfg534.tipMax, cfg534.tipFullAtM
cfg534.tipMin, cfg534.tipMax, cfg534.tipFullAtM = 160.0, 200.0, 1500.0
local early = TaxiTrip.ComputeNpcFare(2000.0, 0.0, {
    referenceM = REF, elapsedSec = 100.0, tripId = 'probe-early',
})
cfg534.tipMin, cfg534.tipMax, cfg534.tipFullAtM =
    savedTipMin, savedTipMax, savedTipFullAtM
local earlyTipRow = rowById(early.rows, 'tip')
check('NPC_EARLY_TIP_CAPPED_150',
    early.tipBonus == true and early.tipBase == 160.0 and early.tip == 150.0
        and earlyTipRow ~= nil and earlyTipRow.label:find('准时奖励', 1, true) ~= nil
        and math.abs(rowSum(early.rows) - early.net) < 0.011,
    ('bonus=%s base=%s tip=%s label=%s sum=%.2f net=%.2f'):format(
        tostring(early.tipBonus), tostring(early.tipBase), tostring(early.tip),
        tostring(earlyTipRow and earlyTipRow.label), rowSum(early.rows), early.net))

-- 10.5 等待来源：接客后（traffic）才计；boarding 只是标记，不产生等待费
-- （NPC 生命周期只在 on_trip 累计 waitSec，接客前的等待根本进不了计费函数。）
local traffic = TaxiTrip.ComputeNpcFare(1000.0, 120.0, { waitSource = 'traffic' })
local boarding = TaxiTrip.ComputeNpcFare(1000.0, 0.0, { waitSource = 'boarding' })
check('NPC_WAIT_SOURCE_TRAFFIC',
    traffic.waitSource == 'traffic' and boarding.waitSource == 'boarding'
        and traffic.wait == 18.0 and boarding.wait == 0.0,
    ('traffic=%s wait=%s boarding=%s wait=%s'):format(
        tostring(traffic.waitSource), tostring(traffic.wait),
        tostring(boarding.waitSource), tostring(boarding.wait)))

-- 10.6 单趟上限 $400：告警 + 封顶，不静默发钱（临时把上限压到 $50 让守卫咬住）
local savedCap = cfg534.maxTripTotal
cfg534.maxTripTotal = 50.0
local capLogStart = #captured.output
local cappedFare = TaxiTrip.ComputeNpcFare(6000.0, 0.0, {
    referenceM = 6000.0, tripId = 'probe-cap',
})
cfg534.maxTripTotal = savedCap
local capLogs = lib.logs(captured, '[taxi] ⚠️ 单趟金额超上限', capLogStart)
check('NPC_TRIP_TOTAL_CAPPED_400',
    cappedFare.total == 50.0 and math.abs(rowSum(cappedFare.rows) - cappedFare.net) < 0.011,
    ('total=%s sum=%.2f net=%.2f'):format(
        tostring(cappedFare.total), rowSum(cappedFare.rows), cappedFare.net))
check('NPC_TRIP_CAP_WARNING_LOG',
    #capLogs == 1 and capLogs[1]:find('上限=$50', 1, true) ~= nil,
    ('lines=%d: %s'):format(#capLogs, table.concat(capLogs, ' | ')))

lib.emit(results)
