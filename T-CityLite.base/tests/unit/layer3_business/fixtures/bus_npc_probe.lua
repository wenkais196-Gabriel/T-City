-- bus_npc_probe.lua — 公交 NPC 上下客（issue #573）客户端纯函数探针。
--
-- 真加载 client/quest_bus_client.lua 的 [bus-npc-pure] 块与共享状态机
-- client/quest_npc_fsm.lua 的 [quest-npc-fsm] 块，不复制实现、不执行客户端文件、
-- 不碰 FiveM native。验证：
--   1. 站台权重：市中心站（3）期望人数高于低权重站（1）；
--   2. 候车人数恒在 0..3，roll 边界（0 / 0.999）不越界；
--   3. 下车人数恒在 0..车内人数；
--   4. 生成时机：60 m 硬半径、30 s ETA，停车时不按 ETA 乱生成；
--   5. 共享四段 FSM 仍能驱动 ped_spawned → walking_to_car → boarding → seated；
--   6. 客户端接线：0 新 net event、复用共享 FSM、上下车/清理调用齐全。
--
-- 用法: lua5.4 bus_npc_probe.lua <custom-quest 资源目录>

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local RES = assert(arg[1], '用法: lua5.4 bus_npc_probe.lua <custom-quest资源目录>')

local results = {}
local function check(name, ok, detail) lib.check(results, name, ok, detail) end

local clientSource = lib.load_source(RES .. '/client/quest_bus_client.lua')
local Npc = lib.load_block(clientSource, 'bus-npc-pure', {
    'BUS_NPC_MAX_WAITING', 'BUS_NPC_BOARD_INTERVAL_MS',
    'BUS_NPC_SPAWN_RADIUS_M', 'BUS_NPC_SPAWN_ETA_SEC',
    'BusNpcStationWeight', 'BusNpcRollCount',
    'BusNpcAlightCount', 'BusNpcShouldSpawn',
})

local fsmSource = lib.load_source(RES .. '/client/quest_npc_fsm.lua')
local Fsm = lib.load_block(fsmSource, 'quest-npc-fsm', {
    'NewNpcFsm', 'NpcFsmStep', 'NewNpcAlight', 'NpcAlightStep',
    'NPC_FSM_WALK_TIMEOUT_MS', 'NPC_FSM_BOARD_TIMEOUT_MS',
})

-- 1) 市中心站更热闹：同一 roll 下，权重 3 的期望人数 ≥ 权重 1。
local cityWeight = Npc.BusNpcStationWeight('Mission Row')
local quietWeight = Npc.BusNpcStationWeight('Rancho')
local unknownWeight = Npc.BusNpcStationWeight('No Such Stop')
check('BUS_NPC_STATION_WEIGHT_CITY_HIGH',
    cityWeight == 3 and quietWeight == 1 and unknownWeight == 2,
    ('city=%d quiet=%d unknown=%d'):format(cityWeight, quietWeight, unknownWeight))
local cityTotal, quietTotal = 0, 0
for step = 0, 9 do
    local roll = step / 10.0
    cityTotal = cityTotal + Npc.BusNpcRollCount('Mission Row', roll)
    quietTotal = quietTotal + Npc.BusNpcRollCount('Rancho', roll)
end
check('BUS_NPC_CITY_EXPECTS_MORE_WAITERS', cityTotal > quietTotal,
    ('citySum=%d quietSum=%d'):format(cityTotal, quietTotal))

-- 2) 候车人数 0..3，roll 边界不越界。
local rollProblems = {}
for _, label in ipairs({ 'Textile City', 'Rancho', 'No Such Stop' }) do
    for step = 0, 100 do
        local count = Npc.BusNpcRollCount(label, step / 100.0)
        if count < 0 or count > Npc.BUS_NPC_MAX_WAITING or count ~= math.floor(count) then
            rollProblems[#rollProblems + 1] = ('%s@%d=%s'):format(label, step, tostring(count))
        end
    end
end
check('BUS_NPC_ROLL_RANGE_0_3',
    #rollProblems == 0 and Npc.BusNpcRollCount('Mission Row', -1) >= 0
        and Npc.BusNpcRollCount('Mission Row', 2) <= Npc.BUS_NPC_MAX_WAITING,
    (#rollProblems > 0 and table.concat(rollProblems, ',') or 'range ok'))

-- 3) 下车人数 0..inBus；0 人时恒 0。
local alightOk = Npc.BusNpcAlightCount(0, 0.9) == 0
    and Npc.BusNpcAlightCount(3, 0) == 0
    and Npc.BusNpcAlightCount(3, 0.999) == 3
for inBus = 1, 6 do
    for step = 0, 20 do
        local count = Npc.BusNpcAlightCount(inBus, step / 20.0)
        if count < 0 or count > inBus or count ~= math.floor(count) then alightOk = false end
    end
end
check('BUS_NPC_ALIGHT_RANGE', alightOk,
    ('empty=%s full=%s'):format(
        tostring(Npc.BusNpcAlightCount(3, 0)),
        tostring(Npc.BusNpcAlightCount(3, 0.999))))

-- 4) 生成时机：60 m 硬半径；停车不按 ETA；30 s ETA 只对行驶中的车生效。
check('BUS_NPC_SPAWN_TRIGGER_60M_OR_30S',
    Npc.BusNpcShouldSpawn(60.0, 0) == true
        and Npc.BusNpcShouldSpawn(60.1, 2.0) == false
        and Npc.BusNpcShouldSpawn(400.0, 15.0) == true
        and Npc.BusNpcShouldSpawn(500.0, 15.0) == false
        and Npc.BusNpcShouldSpawn(-1.0, 15.0) == false,
    ('60/0=%s 60.1/2=%s 400/15=%s 500/15=%s'):format(
        tostring(Npc.BusNpcShouldSpawn(60.0, 0)),
        tostring(Npc.BusNpcShouldSpawn(60.1, 2.0)),
        tostring(Npc.BusNpcShouldSpawn(400.0, 15.0)),
        tostring(Npc.BusNpcShouldSpawn(500.0, 15.0))))

-- 5) 共享四段 FSM 仍能驱动公交候车人。
local now = 1000
local machine = Fsm.NewNpcFsm(now)
local walk = Fsm.NpcFsmStep(machine, now, { driverArrived = true })
local board = Fsm.NpcFsmStep(machine, now + 100, { atDoor = true })
local seated = Fsm.NpcFsmStep(machine, now + 200, { seated = true })
check('BUS_NPC_SHARED_FSM_STAGES',
    walk == 'walk_to_car' and board == 'board' and seated == 'seated'
        and machine.state == 'seated',
    ('walk=%s board=%s seated=%s state=%s'):format(
        walk, board, seated, tostring(machine.state)))

-- 6) 客户端接线：共享 FSM / 前门 / 下车 / 清理 / 0 新 net event。
local boardInterval = tonumber(Npc.BUS_NPC_BOARD_INTERVAL_MS)
local wiringProblems = {}
for _, token in ipairs({
    'QuestNpcFsm.NpcFsmStep(', 'QuestNpcFsm.NpcAlightStep(',
    'CreatePed(', 'TaskLeaveVehicle', 'BusNpcTryBoard(',
    'SetPedIntoVehicle', 'GetPedInVehicleSeat',
}) do
    if not clientSource:find(token, 1, true) then
        wiringProblems[#wiringProblems + 1] = 'missing ' .. token
    end
end
local clearCalls = 0
for _ in clientSource:gmatch('BusNpcClearAll%(%)') do clearCalls = clearCalls + 1 end
if clearCalls < 3 then
    wiringProblems[#wiringProblems + 1] = ('BusNpcClearAll 只调用 %d 次'):format(clearCalls)
end
local netEvents = 0
for _ in clientSource:gmatch('RegisterNetEvent%s*%(') do netEvents = netEvents + 1 end
if netEvents ~= 1 then
    wiringProblems[#wiringProblems + 1] = ('RegisterNetEvent 数量 %d（应为 1）'):format(netEvents)
end
if not boardInterval or boardInterval < 800 then
    wiringProblems[#wiringProblems + 1] = '上车间隔小于 800 ms'
end
check('BUS_NPC_CLIENT_WIRING',
    #wiringProblems == 0, table.concat(wiringProblems, '; '))

lib.emit(results)
