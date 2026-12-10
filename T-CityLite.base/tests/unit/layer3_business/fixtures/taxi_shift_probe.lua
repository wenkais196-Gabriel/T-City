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
local commonSource = lib.load_source(RES .. '/server/quest_shift_common.lua')
local taxiSource = lib.load_source(RES .. '/server/taxi_trip.lua')
local moduleSource = lib.load_source(MODULE_DIR .. '/server/spawn_at_spots.lua')
-- #531/#532：客户端纯函数块（状态机 + HUD 数字格式），不执行客户端文件、不碰 native。
-- #573：状态机已抽到 client/quest_npc_fsm.lua，出租车 / 公交共用同一份实现。
local clientSource = lib.load_source(RES .. '/client/quest_taxi_client.lua')
local fsmSource = lib.load_source(RES .. '/client/quest_npc_fsm.lua')
local npcFsm = lib.load_block(fsmSource, 'quest-npc-fsm', {
    'NewNpcFsm', 'NpcFsmStep', 'NewNpcAlight', 'NpcAlightStep',
    'NPC_FSM_WALK_TIMEOUT_MS', 'NPC_FSM_BOARD_TIMEOUT_MS',
    'NPC_ALIGHT_TIMEOUT_MS', 'NPC_ALIGHT_WANDER_MS',
})
local taxiReadout = lib.load_block(clientSource, 'quest-taxi-readout', {
    'FormatFare', 'FormatTripTime', 'FormatDistance',
})
-- #549：接客半径门闩（客户端纯函数块，和服务端计费半径共用 8 m）。
local pickupGate = lib.load_block(clientSource, 'quest-taxi-pickup', {
    'NPC_PICKUP_RADIUS_FALLBACK_M', 'TaxiPickupGate',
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

local state = lib.shift_state()
local newVehicleEntity = lib.taxi_vehicle_factory(state)
local rig = lib.shift_timer_rig(state)

--- 班次司机：cash 默认给足押金（#533 $200）；单个用例可以再改 player.money.cash。
local SHIFT_CASH = 1000
local function shiftPlayer(stateArg, source, citizenid, jobName)
    return lib.shift_player(stateArg or state, source, citizenid, jobName, SHIFT_CASH)
end

local captured = lib.shift_environment(state, {
    common_source = commonSource,
    module_source = moduleSource,
    server_source = taxiSource,
    server_name = 'taxi_trip.lua',
    template = function(questId)
        if questId ~= 'taxi_shift' then return nil end
        return shiftTemplate
    end,
    model = 'taxi',
    model_hash = 1938957379,
    schedule = rig.schedule,
    extra_globals = {
        -- 旧接口保留：模块关键路径走 export，但真机上 KeyManager 也参与客户端缓存。
        KeyManager = {
            GiveTempKeys = function(plate, citizenid)
                state.keys[#state.keys + 1] = {
                    plate = plate, citizenid = citizenid, keyType = 'temp',
                }
                return true
            end,
        },
    },
})

local function check(name, ok, detail) lib.check(results, name, ok, detail) end

-- ==============================================================
-- #550 常量钉住：改任一常量 → 本探针必须红。
-- 时间戳一律从这些**期望值**推导，不能只从模块读回常量再自乘 —— 那样
-- 「20000 → 1」会跟着缩放，探针仍然全绿（#550 的原始漏洞）。
-- ==============================================================
local constants = TaxiTrip.TestConstants
check('NPC_FSM_CONSTANTS_PINNED',
    npcFsm.NPC_FSM_WALK_TIMEOUT_MS == 20000
        and npcFsm.NPC_FSM_BOARD_TIMEOUT_MS == 5000
        and npcFsm.NPC_ALIGHT_TIMEOUT_MS == 5000
        and npcFsm.NPC_ALIGHT_WANDER_MS == 1000,
    ('walk=%s board=%s alight=%s wander=%s'):format(
        tostring(npcFsm.NPC_FSM_WALK_TIMEOUT_MS), tostring(npcFsm.NPC_FSM_BOARD_TIMEOUT_MS),
        tostring(npcFsm.NPC_ALIGHT_TIMEOUT_MS), tostring(npcFsm.NPC_ALIGHT_WANDER_MS)))
check('TAXI_CONFIG_CONSTANTS_PINNED',
    constants.maxPlausibleMps == 80.0
        and constants.detourFactorMax == 1.6
        and constants.earlyBonusFactor == 1.25
        and constants.fareCapPerTrip == 400.0
        and constants.deposit == 200
        and constants.shiftMaxMinutes == 20
        and shiftTemplate.conditions ~= nil
        and shiftTemplate.conditions.max_minutes == 20,
    ('maxMps=%s detour=%s earlyBonus=%s fareCap=%s deposit=%s shiftMin=%s'):format(
        tostring(constants.maxPlausibleMps), tostring(constants.detourFactorMax),
        tostring(constants.earlyBonusFactor), tostring(constants.fareCapPerTrip),
        tostring(constants.deposit), tostring(constants.shiftMaxMinutes)))
check('NPC_PICKUP_RADIUS_PINNED',
    constants.pickupRadiusM == 8.0
        and pickupGate.NPC_PICKUP_RADIUS_FALLBACK_M == 8.0
        and pickupGate.TaxiPickupGate(8.0, constants.pickupRadiusM) == 'arrived'
        and pickupGate.TaxiPickupGate(8.01, constants.pickupRadiusM) == 'too_far'
        and pickupGate.TaxiPickupGate(20.0, constants.pickupRadiusM) == 'too_far',
    ('server=%s client=%s'):format(
        tostring(constants.pickupRadiusM), tostring(pickupGate.NPC_PICKUP_RADIUS_FALLBACK_M)))

local SPAWN_EVENT = 'taxi:client:state'
local ENTITY_QUEST_ID = 'taxi_shift'

local function spawnRequests()
    return lib.shift_requests(state, SPAWN_EVENT, 'spawn_taxi')
end

local function lastSpawnRequest()
    return lib.last_shift_request(state, SPAWN_EVENT, 'spawn_taxi')
end

local function cleanupRequests()
    return lib.shift_requests(state, SPAWN_EVENT, 'spawn_taxi_cleanup')
end

local function cleanupFor(source)
    return lib.cleanup_for(state, SPAWN_EVENT, 'spawn_taxi_cleanup', source)
end

local function recycleCount(citizenid)
    return lib.shift_recycle_count(state, citizenid, ENTITY_QUEST_ID)
end

--- 模拟客户端成功生成：在请求里的车位（可偏移）造实体并回报 netId。
--- netIdOverride ~= nil 时故意不建立服务端映射（复现「客户端拿到 netId、服务端解析不到」）。
local function simulateClientSpawn(src, request, dx, dy, dz, plateOverride, netIdOverride)
    return lib.shift_client_spawn(state, newVehicleEntity, src, request,
        function(srcArg, requestId, netId)
            return TaxiTrip.HandleShiftSpawnResult(srcArg, requestId, true, netId, nil)
        end, dx, dy, dz, plateOverride, netIdOverride)
end

-- 模板缺失时的兜底也必须钉住：把 Config.shift.deposit 改成 0 不能悄悄变成免押金发车。
check('SHIFT_CONFIG_DEPOSIT_IS_200', TaxiTrip.Config.shift.deposit == 200,
    ('config.deposit=%s'):format(tostring(TaxiTrip.Config.shift.deposit)))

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

-- ── 1.5 #548：重复报到不得重置 netId；重建记录必须合并写 ─────────────
-- 反向用例（issue 原文）：连续两次 SpawnShiftTaxi，第二次在第一次成功后 →
-- 记录里的 netId 不得变成 0；回收日志必须是 netId=<真实值>，不能是 netId=0。
do
local cidRepeat = 'cid-repeat0016'
shiftPlayer(state, 28, cidRepeat, 'miner')
lib.taxi_quest(state, cidRepeat, 'step_serve_trips')
local repeatRequested = TaxiTrip.SpawnShiftTaxi(cidRepeat)
local repeatRequest = lastSpawnRequest()
local repeatHandled, repeatEntity, repeatNetId = simulateClientSpawn(28, repeatRequest)
local repeatRecord = TaxiTrip.GetShiftVehicle(cidRepeat)
local repeatCreatedBefore = state.created
local repeatCashBefore = state.players[28].money.cash
local repeatSkipStart = #captured.output
local repeatAgain, repeatAgainReason = TaxiTrip.SpawnShiftTaxi(cidRepeat)
local repeatSkipLogs = lib.logs(captured, '[taxi] 发车跳过', repeatSkipStart)
repeatRecord = TaxiTrip.GetShiftVehicle(cidRepeat)
check('SHIFT_REPEAT_REPORT_PRESERVES_NETID',
    repeatRequested == true and repeatHandled == true and repeatNetId ~= nil
        and repeatRecord ~= nil and repeatRecord.netId == repeatNetId
        and repeatAgain == true and repeatAgainReason == 'already_spawned'
        and state.created == repeatCreatedBefore
        and state.players[28].money.cash == repeatCashBefore
        and #repeatSkipLogs == 1
        and repeatSkipLogs[1]:find('原因=already_spawned', 1, true) ~= nil
        and repeatSkipLogs[1]:find('netId=' .. tostring(repeatNetId), 1, true) ~= nil,
    ('netId=%s again=%s reason=%s created=%d cash=%s: %s'):format(
        tostring(repeatRecord and repeatRecord.netId), tostring(repeatAgain),
        tostring(repeatAgainReason), state.created, tostring(state.players[28].money.cash),
        table.concat(repeatSkipLogs, ' | ')))

-- 服务端暂时看不到旧车（存活判定为 false）→ 重建记录时仍要保留 netId；
-- 新请求成功后由 onSpawnResult 覆盖成新的真实 netId，回收日志不得出现 0。
state.exists[repeatEntity] = false
local respawnRequested = TaxiTrip.SpawnShiftTaxi(cidRepeat)
local respawnRequest = lastSpawnRequest()
local respawnRecord = TaxiTrip.GetShiftVehicle(cidRepeat)
check('SHIFT_RESPAWN_MERGES_NETID',
    respawnRequested == true and respawnRequest ~= nil
        and respawnRequest.payload.plate ~= repeatRequest.payload.plate
        and respawnRecord ~= nil and respawnRecord.netId == repeatNetId
        and state.players[28].money.cash == repeatCashBefore,
    ('requested=%s oldNetId=%s newRecordNetId=%s cash=%s'):format(
        tostring(respawnRequested), tostring(repeatNetId),
        tostring(respawnRecord and respawnRecord.netId), tostring(state.players[28].money.cash)))
local respawnHandled, _, respawnNetId = simulateClientSpawn(28, respawnRequest)
local repeatReleaseStart = #captured.output
local repeatReleased = TaxiTrip.ReleaseShiftTaxi(cidRepeat, 'shift_complete')
local repeatRecycleLogs = lib.logs(captured, '[taxi] 回收', repeatReleaseStart)
check('SHIFT_REPEAT_REPORT_RECYCLE_NETID',
    respawnHandled == true and repeatReleased == true
        and respawnNetId ~= nil
        and #repeatRecycleLogs == 1
        and repeatRecycleLogs[1]:find('netId=' .. tostring(respawnNetId), 1, true) ~= nil
        and repeatRecycleLogs[1]:find('netId=0', 1, true) == nil,
    ('handled=%s released=%s netId=%s: %s'):format(
        tostring(respawnHandled), tostring(repeatReleased), tostring(respawnNetId),
        table.concat(repeatRecycleLogs, ' | ')))
end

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
rig.reset()

local cidD = 'cid-notshift0004'
shiftPlayer(state,6, cidD, 'miner')
lib.taxi_quest(state, cidD, nil)
local dStart = #captured.output
TaxiTrip.StartNpcShift(cidD)
rig.step(200)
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
rig.step(200)
local eLogs = lib.logs(captured, '[taxi] 班次未启动', eStart)
check('SHIFT_START_FAILURE_NO_VEHICLE_LOG',
    #eLogs == 1 and eLogs[1]:find('cid=**0005', 1, true) ~= nil
        and eLogs[1]:find('原因=no_vehicle', 1, true) ~= nil,
    ('lines=%d: %s'):format(#eLogs, table.concat(eLogs, ' | ')))

local fStart = #captured.output
TaxiTrip.StartNpcShift('cid-offline0006')
rig.step(200)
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
rig.step(300)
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
local gRecycleCall = state.recycleCalls[#state.recycleCalls]
check('SHIFT_RELEASE_RECYCLES_REGISTERED_ENTITY',
    spawnedOk == true and gSpawnOk == true and recycleCount(cidG) == 1
        and gRecycleCall ~= nil and gRecycleCall.citizenid == cidG
        and gRecycleCall.questId == 'taxi_shift'
        and state.exists[entityG] == false,
    ('recycle=%d exists=%s'):format(recycleCount(cidG), tostring(state.exists[entityG])))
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
rig.step(500)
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
rig.step(400)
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

-- ── 9. NPC 上下车状态机（#531 / #549）：真跑客户端纯函数块 ─────────────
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

    -- #549 回归：司机在 20 m 外停 30 s（> 8 m 接客半径）→ 原地等待、不计时；
    -- 随后开到 5 m → 才开始 walking_to_car（20 s 从这一刻算）并成功上车。
    local farFsm = npcFsm.NewNpcFsm(t0)
    local farWait = npcFsm.NpcFsmStep(farFsm, t0, { driverArrived = false })
    local farWait30 = npcFsm.NpcFsmStep(farFsm, t0 + 30000, { driverArrived = false })
    local farApproach = npcFsm.NpcFsmStep(farFsm, t0 + 30001, { driverArrived = true })
    local farDeadline = farFsm.walkDeadline
    local farBoard = npcFsm.NpcFsmStep(farFsm, t0 + 30100, { atDoor = true })
    local farSeated = npcFsm.NpcFsmStep(farFsm, t0 + 30200, { seated = true })
    check('NPC_FSM_TOO_FAR_WAITS_THEN_BOARDS',
        farWait == 'wait' and farWait30 == 'wait'
            and farFsm.retryUsed == false
            and farApproach == 'walk_to_car'
            and farDeadline == t0 + 30001 + npcFsm.NPC_FSM_WALK_TIMEOUT_MS
            and farBoard == 'board' and farSeated == 'seated'
            and farFsm.state == 'seated',
        ('wait=%s wait30s=%s approach=%s deadline=%s board=%s seated=%s state=%s'):format(
            tostring(farWait), tostring(farWait30), tostring(farApproach),
            tostring(farDeadline), tostring(farBoard), tostring(farSeated),
            tostring(farFsm.state)))

    -- #550 边界：走位超时整点不触发，+1 ms 才 retry（20000 被改成 1 时这里会红）。
    local walkBoundary = npcFsm.NewNpcFsm(t0)
    npcFsm.NpcFsmStep(walkBoundary, t0, { driverArrived = true })
    local atWalkDeadline = npcFsm.NpcFsmStep(
        walkBoundary, t0 + npcFsm.NPC_FSM_WALK_TIMEOUT_MS, {})
    local overWalkDeadline = npcFsm.NpcFsmStep(
        walkBoundary, t0 + npcFsm.NPC_FSM_WALK_TIMEOUT_MS + 1, {})
    check('NPC_FSM_WALK_TIMEOUT_BOUNDARY',
        atWalkDeadline == 'walk' and overWalkDeadline == 'retry'
            and walkBoundary.retryUsed == true,
        ('at=%s over=%s action=%s'):format(
            tostring(atWalkDeadline), tostring(overWalkDeadline), tostring(overWalkDeadline)))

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

    -- #550 边界：上车超时整点仍是 board，+1 ms 才 retry。
    local boardBoundary = npcFsm.NewNpcFsm(t0)
    npcFsm.NpcFsmStep(boardBoundary, t0, { driverArrived = true })
    npcFsm.NpcFsmStep(boardBoundary, t0 + 1, { atDoor = true })
    local boardDeadline = t0 + 1 + npcFsm.NPC_FSM_BOARD_TIMEOUT_MS
    local atBoardDeadline = npcFsm.NpcFsmStep(boardBoundary, boardDeadline, {})
    local overBoardDeadline = npcFsm.NpcFsmStep(boardBoundary, boardDeadline + 1, {})
    check('NPC_FSM_BOARD_TIMEOUT_BOUNDARY',
        atBoardDeadline == 'board' and overBoardDeadline == 'retry'
            and boardBoundary.retryUsed == true,
        ('at=%s over=%s'):format(tostring(atBoardDeadline), tostring(overBoardDeadline)))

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

    -- #550 边界：下车超时整点仍是 wait_leave，+1 ms 才 timeout_delete。
    local alightBoundary = npcFsm.NewNpcAlight(t0)
    local atAlightDeadline = npcFsm.NpcAlightStep(
        alightBoundary, t0 + npcFsm.NPC_ALIGHT_TIMEOUT_MS, { inVehicle = true })
    local overAlightDeadline = npcFsm.NpcAlightStep(
        alightBoundary, t0 + npcFsm.NPC_ALIGHT_TIMEOUT_MS + 1, { inVehicle = true })
    check('NPC_ALIGHT_TIMEOUT_BOUNDARY',
        atAlightDeadline == 'wait_leave' and overAlightDeadline == 'timeout_delete'
            and alightBoundary.state == 'done',
        ('at=%s over=%s'):format(tostring(atAlightDeadline), tostring(overAlightDeadline)))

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

-- 前面的用例还有活着的班次记录；先清内存 + 作废旧定时器，避免超时串台。
TaxiTrip.Reset()
rig.reset()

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
-- #550 shiftMaxMinutes：交班定时器必须按模板 20 分钟排（改值 → 这里红）。
do
    local deadlineTimerMs = nil
    for _, timer in ipairs(rig.deferred) do
        if math.abs((timer.ms or 0) - 20 * 60 * 1000) <= 2000 then
            deadlineTimerMs = timer.ms
            break
        end
    end
    check('SHIFT_MAX_MINUTES_BEHAVIOR',
        lateSpawnOk == true and deadlineTimerMs ~= nil
            and shiftTemplate.conditions ~= nil
            and shiftTemplate.conditions.max_minutes == 20,
        ('timer=%s template=%s'):format(tostring(deadlineTimerMs),
            tostring(shiftTemplate.conditions and shiftTemplate.conditions.max_minutes)))
end
local failBefore = #state.failCalls
local lateLogStart = #captured.output
local drained = rig.drain()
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

-- ==============================================================
-- 11. #550 常量行为边界 + #551 结算字段/账单映射
-- ==============================================================
local function checkConstantsAndSettlementLogs()

-- 11.1 maxPlausibleMps：80 m/s 整点计入，+1 m/s 判瞬移。
-- 行为用例写**期望值 80**（不读模块常量再自乘），否则 80→100 会跟着缩放仍全绿。
do
    local atLimit = { waitSec = 0 }
    local overLimit = { waitSec = 0 }
    local atAction = TaxiTrip.Accumulate(atLimit, {
        distanceM = 80.0 * 5.0,
        speedMps = 30.0, deltaSec = 5.0,
    })
    local overAction = TaxiTrip.Accumulate(overLimit, {
        distanceM = 80.0 * 5.0 + 1.0,
        speedMps = 30.0, deltaSec = 5.0,
    })
    check('NPC_MAX_PLAUSIBLE_MPS_BOUNDARY',
        atAction == 'counted' and overAction == 'teleport'
            and atLimit.distanceM == 400.0
            and (overLimit.distanceM or 0) == 0,
        ('at=%s over=%s distance=%s'):format(
            tostring(atAction), tostring(overAction), tostring(atLimit.distanceM)))
end

-- 11.2 detourFactorMax：参考 ×1.6 整点不扣，+100 m 才产生「绕路扣减」。
-- 同样写期望值 1.6：改成 2.0 后 3200 m 不再扣减，用例必红。
do
    local ref = 2000.0
    local capM = ref * 1.6
    local atCap = TaxiTrip.ComputeNpcFare(capM, 0.0, {
        referenceM = ref, elapsedSec = 100.0, tripId = 'probe-detour-at-cap',
    })
    local overCap = TaxiTrip.ComputeNpcFare(capM + 100.0, 0.0, {
        referenceM = ref, elapsedSec = 100.0, tripId = 'probe-detour-over-cap',
    })
    local atMetrics = TaxiTrip.SettlementMetrics(atCap)
    local overMetrics = TaxiTrip.SettlementMetrics(overCap)
    check('NPC_DETOUR_FACTOR_BOUNDARY',
        atCap.detourDeduction == 0 and overCap.detourDeduction > 0
            and atMetrics:find('绕路扣减=none', 1, true) ~= nil
            and overMetrics:find('绕路扣减=$', 1, true) ~= nil,
        ('atDed=%s overDed=%s at=%s over=%s'):format(
            tostring(atCap.detourDeduction), tostring(overCap.detourDeduction),
            atMetrics, overMetrics))
end

-- 11.2b earlyTipMultiplier（issue #550 旧名 earlyBonusFactor）：提前送达 ×1.25
-- 必须能在不触顶的样本上观察到；改成 1.0 时 tip 会回落到 78 → 红。
local earlyMultiplierFare = TaxiTrip.ComputeNpcFare(2000.0, 0.0, {
    referenceM = 2000.0, elapsedSec = 100.0, tripId = 'probe-early-multiplier',
})
check('NPC_EARLY_BONUS_MULTIPLIER',
    earlyMultiplierFare.tipBonus == true
        and earlyMultiplierFare.tipBase == 78.0
        and earlyMultiplierFare.tip == 97.5
        and TaxiTrip.SettlementMetrics(earlyMultiplierFare)
            :find('准时奖励=true', 1, true) ~= nil,
    ('bonus=%s tipBase=%s tip=%s'):format(
        tostring(earlyMultiplierFare.tipBonus), tostring(earlyMultiplierFare.tipBase),
        tostring(earlyMultiplierFare.tip)))

-- 11.2c maxTripTotal（issue #550 旧名 fareCapPerTrip）：默认上限 $400 必须真的咬住。
-- 样本总额 428.5；改成 500 时 total 会回到 428.5 → 红。
local fareCapFare = TaxiTrip.ComputeNpcFare(100000.0, 0.0, {
    referenceM = 100000.0, elapsedSec = 100.0, tripId = 'probe-fare-cap-400',
})
check('NPC_FARE_CAP_400_BEHAVIOR',
    fareCapFare.total == 400.0,
    ('total=%s cap=%s'):format(
        tostring(fareCapFare.total), tostring(constants.fareCapPerTrip)))

-- 11.3 结算字段：未触发扣减也必须显式打 none；金额一律 %.0f。
-- 断言走真实的 SettlementFields + SettlementMetrics（不是探针另抄一份格式）。
local function logField(text, name)
    -- 字段边界必须钉死：`里程=` 不能误命中 `计费里程=`。
    local source = tostring(text)
    return source:match('^' .. name .. '=([^%s]+)')
        or source:match('%s' .. name .. '=([^%s]+)')
end
local function logMoney(text, name)
    local raw = logField(text, name)
    if raw == nil or raw == 'none' then return nil end
    return tonumber((raw:gsub('%$', '')))
end
local function roundedMoney(value)
    return math.floor((tonumber(value) or 0) + 0.5)
end

local normalFare = TaxiTrip.ComputeNpcFare(1000.0, 0.0, {
    referenceM = 1000.0, elapsedSec = 100.0, tripId = 'probe-log-normal',
})
local normalMetrics = TaxiTrip.SettlementMetrics(normalFare)
local detourMetrics = TaxiTrip.SettlementMetrics(detour)
local timeCapMetrics = TaxiTrip.SettlementMetrics(timeCapped)
local earlyMetrics = TaxiTrip.SettlementMetrics(early)

local function settlementLine(fare, metrics)
    return TaxiTrip.SettlementFields(fare.base, fare.distance, fare.wait, fare.tip,
        fare.commission, fare.net, (fare.cityCents or 0) / 100, metrics)
end
local normalLine = settlementLine(normalFare, normalMetrics)
local detourLine = settlementLine(detour, detourMetrics)
local timeCapLine = settlementLine(timeCapped, timeCapMetrics)
local earlyLine = settlementLine(early, earlyMetrics)

check('NPC_SETTLEMENT_LOG_NORMAL_NONE',
    logField(normalLine, '计费里程') == '1000'
        and logField(normalLine, '实际里程') == '1000'
        and logField(normalLine, '绕路系数') == '1.00'
        and logField(normalLine, '超时扣减') == 'none'
        and logField(normalLine, '绕路扣减') == 'none'
        and normalLine:find('扣减=none', 1, true) ~= nil
        and logField(normalLine, '准时奖励') == 'false',
    normalLine)

--- 一条结算行与它自己的账单行是否逐项对得上。
local function mapsToRows(text, fare)
    local function byId(id)
        for _, row in ipairs(fare.rows or {}) do
            if row.id == id then return row end
        end
        return nil
    end
    local function sameMoney(field, rowId)
        local logged = logMoney(text, field)
        local row = byId(rowId)
        -- 账单行有正负号（in 正 / out 负），日志字段是金额绝对值。
        local expected = row and roundedMoney(math.abs(row.amount)) or nil
        if logged == nil or expected == nil then return logged == nil and expected == nil end
        return roundedMoney(logged) == expected
    end
    local function sameDeduction(field, rowId)
        local logged = logMoney(text, field)
        local row = byId(rowId)
        local expected = row and roundedMoney(math.abs(row.amount)) or nil
        if expected == nil then return logged == nil end
        return logged ~= nil and roundedMoney(logged) == expected
    end
    local tipRow = byId('tip')
    local distanceRow = byId('distance')
    local ratio = 'none'
    if tonumber(fare.referenceM) and fare.referenceM > 0 then
        ratio = ('%.2f'):format(fare.distanceM / fare.referenceM)
    end
    -- 账单「里程费」是扣减前的毛额；日志「里程」是扣减后的净额，
    -- 所以：日志里程 + 超时扣减 + 绕路扣减 == 账单里程行（这才是 #551 要求的对应关系）。
    local distanceGross = roundedMoney((logMoney(text, '里程') or 0)
        + (logMoney(text, '超时扣减') or 0)
        + (logMoney(text, '绕路扣减') or 0))
    local checks = {
        base = sameMoney('起步', 'base'),
        wait = sameMoney('等待', 'wait'),
        tip = sameMoney('小费', 'tip'),
        commission = sameMoney('抽成', 'commission'),
        distance = distanceRow ~= nil and distanceGross == roundedMoney(distanceRow.amount),
        time = sameDeduction('超时扣减', 'time_deduction'),
        detour = sameDeduction('绕路扣减', 'detour_deduction'),
        bonus = (logField(text, '准时奖励') == 'true')
            == (tipRow ~= nil and tipRow.label:find('准时奖励', 1, true) ~= nil),
        billable = logField(text, '计费里程') == ('%.0f'):format(fare.billableM or fare.distanceM),
        actual = roundedMoney(logField(text, '实际里程')) == roundedMoney(fare.distanceM),
        ratio = logField(text, '绕路系数') == ratio,
    }
    local all, failed = true, {}
    for key, value in pairs(checks) do
        if not value then
            all = false
            failed[#failed + 1] = key
        end
    end
    table.sort(failed)
    return all, table.concat(failed, ',')
end

local normalMapOk, normalMapFail = mapsToRows(normalLine, normalFare)
local detourMapOk, detourMapFail = mapsToRows(detourLine, detour)
local timeCapMapOk, timeCapMapFail = mapsToRows(timeCapLine, timeCapped)
local earlyMapOk, earlyMapFail = mapsToRows(earlyLine, early)
check('NPC_SETTLEMENT_LOG_MAPS_TO_BILL_ROWS',
    normalMapOk and detourMapOk and timeCapMapOk and earlyMapOk,
    ('ok=%s/%s/%s/%s fail=[%s][%s][%s][%s] | normal=%s | detour=%s | time=%s | early=%s'):format(
        tostring(normalMapOk), tostring(detourMapOk), tostring(timeCapMapOk),
        tostring(earlyMapOk), normalMapFail, detourMapFail, timeCapMapFail, earlyMapFail,
        normalLine, detourLine, timeCapLine, earlyLine))
check('NPC_SETTLEMENT_LOG_WRAPS_160',
    (function()
        local prefix = '[taxi] 结算 mode=npc cid=**0064 trip=probe-wrap-0000000000000000'
        local continuation = '[taxi] 结算'
        local fields = normalLine .. ' 等待来源=traffic'
        local lines = TaxiTrip.WrapLogLine(prefix, fields, 160, continuation)
        if #lines ~= 2 then return false end
        local joined = table.concat(lines, ' ')
        if lines[1]:sub(1, #prefix) ~= prefix then return false end
        for index, line in ipairs(lines) do
            if #line > 160 then return false end
            if index > 1 and line:sub(1, #continuation) ~= continuation then return false end
        end
        return joined:find('计费里程=1000', 1, true) ~= nil
            and joined:find('等待来源=traffic', 1, true) ~= nil
    end)(),
    '超过 160 字符必须折成两行：首行完整前缀、续行保持 [taxi] 结算')
end

checkConstantsAndSettlementLogs()

lib.emit(results)
