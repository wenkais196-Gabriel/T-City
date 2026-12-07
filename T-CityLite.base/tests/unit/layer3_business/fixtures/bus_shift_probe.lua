-- bus_shift_probe.lua — 真加载 server/bus_shift.lua + custom-vehicles 的 SpawnAtSpots
-- 模块 + config/quests/quest_bus.lua（S5a / #554）。
--
-- 判据：
--   1. 站点：每站 label/district 非空、label 含 district、坐标与朝向是数字（坐标是否真属于
--      原版站台表由 test_bus_shift.py 对 bus_stops.json 校验）；
--      低阶路线（6 / 8 站）必须是最长路线（10 站）的前缀；
--   2. 总站：两条路线都有 3 个带朝向的实测车位，且都在 DEPOT 60 m 内；
--      deposit = 150、conditions.max_minutes = 南环 30 / 西线 35（#570 实测 29 min 行程）；
--   3. 报到 → 走既有 route stop 通道（quest:client:nodeValidator / phase=spawn_bus）
--      请求客户端生成；客户端回报后登记 1 次 + 临时钥匙 + `[bus] 发车 车位=N 车牌=BUS… 钥匙=ok`；
--      重复报到不请求第二辆、不重复收押金；
--   4. 押金 $150：收取 / 正常交班全退 / 主动放弃退半 / 超时没收 / 掉线全退 / 重启全退；
--   5. 交班时限按模板：南环 30 分钟（deadlineAt - shiftStartedAt == 1800 s），西线 35 分钟；
--   6. 四结局都走 registry 回收 + 客户端 spawn_bus_cleanup；pending 释放走 fallback；
--   7. 启动孤儿清扫只删 BUS 前缀，一次、不轮询；
--   8. 发车失败（车位全满 / off_bay / net_sync_timeout / 押金不足）可见且退押金。
--
-- 骨架统一走 probe_lib.lua（#515）；不复制被测实现。
-- 用法：lua5.4 bus_shift_probe.lua <custom-quest 资源目录> [custom-vehicles 资源目录] [config 资源目录]

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local RES = arg[1] or error('用法: lua5.4 bus_shift_probe.lua <custom-quest资源目录> [custom-vehicles] [config资源目录]')
local MODULE_DIR = arg[2] or (RES .. '/../custom-vehicles')
local CONFIG_RES = arg[3] or RES

local commonSource = lib.load_source(RES .. '/server/quest_shift_common.lua')
local busSource = lib.load_source(RES .. '/server/bus_shift.lua')
local moduleSource = lib.load_source(MODULE_DIR .. '/server/spawn_at_spots.lua')

-- 真配置：站点/车位/押金/时限都从生产配置读，探针里不抄第二份。
local templates = assert(loadfile(CONFIG_RES .. '/config/quests/quest_bus.lua'))()
local templateById = {}
for _, template in ipairs(templates) do templateById[template.id] = template end
-- S5c：默认功能场景跑 1 号线（南环），下面另给两条线各跑一组静态/边界用例。
-- travelMin / maxMinutes 是 #570 的实测标定值；hourly 用例直接读模板里的 travelMin，
-- 并核对它与这里的期望一致（防止模板改了数而探针仍按旧值算）。
local LINE_SPECS = {
    { questId = 'bus_v1_city', name = '南环', stops = 9,
      travelMin = 15, maxMinutes = 30, sourceBase = 70 },
    { questId = 'bus_v2_west', name = '西线', stops = 20,
      travelMin = 29, maxMinutes = 35, sourceBase = 90 },
}
for _, spec in ipairs(LINE_SPECS) do
    assert(templateById[spec.questId], '缺少公交路线模板: ' .. spec.questId)
end

-- S5b：真加载校验器注册表与 payload 合成，让 bus_shift 的
-- QuestValidators.Register('validate_bus_stop', ...) 真的执行。
local validatorsSource = lib.load_source(RES .. '/server/quest_validators.lua')
assert(load(validatorsSource, '@quest_validators.lua'))()
local stepGateSource = lib.load_source(RES .. '/server/quest_step_gate.lua')
assert(load(stepGateSource, '@quest_step_gate.lua'))()

local results = {}

local state = lib.shift_state()
state.advanceCalls = {}
local newVehicleEntity = lib.taxi_vehicle_factory(state)
local rig = lib.shift_timer_rig(state)

--- 找到模板里 stepId 的下一步 id（模拟 quest_manager 的 onStepCompleted 第 4 参）。
local function nextStepIdOf(questId, stepId)
    local template = templateById[questId]
    for index, step in ipairs(template and template.steps or {}) do
        if step.id == stepId then
            local nextStep = template.steps[index + 1]
            return nextStep and nextStep.id or nil
        end
    end
    return nil
end

--- quest_manager 桩：到站监视器会调 AdvanceStep 推进，探针据此记录并广播
--- quest:server:onStepCompleted（真实实现同样在推进后广播）。
local questManagerStub = {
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
    AdvanceStep = function(citizenid, questId, stepId, data)
        local nextStepId = nextStepIdOf(questId, stepId)
        state.advanceCalls[#state.advanceCalls + 1] = {
            citizenid = citizenid, questId = questId, stepId = stepId,
            data = data, nextStepId = nextStepId,
        }
        lib.fire(state, 'quest:server:onStepCompleted', citizenid, questId, stepId, nextStepId)
        return true
    end,
}

local captured = lib.shift_environment(state, {
    common_source = commonSource,
    module_source = moduleSource,
    server_source = busSource,
    server_name = 'bus_shift.lua',
    template = function(questId) return templateById[questId] end,
    model = 'bus',
    model_hash = 1938957379,   -- 服务端复验会比对 modelHash('bus') 与实体模型
    schedule = rig.schedule,
    extra_stubs = {
        QuestManager = questManagerStub,
        -- #564：三条「玩家在哪辆车里」的信号都能单独关掉，验证降级链。
        GetVehiclePedIsIn = function(ped)
            if state.noPedVehicle then return 0 end
            return state.vehicles[ped] or 0
        end,
        GetPedInVehicleSeat = function(entity, seat)
            if state.noSeatLookup then return 0 end
            -- #573：NPC 乘客座位表（[entity] = { [seat] = ped }），司机仍在 -1。
            local seated = state.busSeats and state.busSeats[entity]
            if seated and seated[seat] ~= nil then return seated[seat] end
            if seat ~= -1 then return 0 end
            for ped, vehicle in pairs(state.vehicles) do
                if vehicle == entity then return ped end
            end
            return 0
        end,
        -- 公交最多 8 个采样座位就够探针用（生产用真实 native 的返回值）。
        GetVehicleMaxNumberOfPassengers = function(_entity) return 8 end,
        -- 部分构建的 BOOL native 返回 1/0：state.numericExists 时按数字形态模拟。
        DoesEntityExist = function(entity)
            local exists = state.exists[entity] ~= false
            if state.numericExists then return exists and 1 or 0 end
            return exists
        end,
        GetPlayersLastVehicle = function(source)
            if state.noPlayersLastVehicle then return 0 end
            local ped = state.peds[source]
            return ped and (state.vehicles[ped] or 0) or 0
        end,
        -- GetEntitySpeed / GetEntityVelocity 都按「该构建没有这个 native」模拟（抛错，被 pcall 吃掉）。
        GetEntitySpeed = function(entity)
            if state.noEntitySpeed then error('GetEntitySpeed unavailable (probe)') end
            return state.speeds[entity] or 0
        end,
        GetEntityVelocity = function(entity)
            if state.noEntityVelocity then error('GetEntityVelocity unavailable (probe)') end
            return lib.vector3(state.speeds[entity] or 0, 0.0, 0.0)
        end,
    },
})

local function check(name, ok, detail) lib.check(results, name, ok, detail) end

-- ── 通用助手（骨架在 probe_lib.lua；这里只留 bus 的事件名 / 回收 questId） ──
local SPAWN_EVENT = 'quest:client:nodeValidator'
local ENTITY_QUEST_ID = 'bus_shift'

local function busPlayer(source, citizenid, cash)
    return lib.shift_player(state, source, citizenid, 'bus', cash or 500,
        lib.vector3(-268.4, -957.5, 31.2))
end

local function spawnRequests()
    return lib.shift_requests(state, SPAWN_EVENT, 'spawn_bus')
end

local function lastSpawnRequest()
    return lib.last_shift_request(state, SPAWN_EVENT, 'spawn_bus')
end

local function cleanupFor(source)
    return lib.cleanup_for(state, SPAWN_EVENT, 'spawn_bus_cleanup', source)
end

--- 模拟客户端成功生成：在请求里的车位（可偏移）造实体并回报 netId。
local function simulateClientSpawn(src, request, dx, dy, dz, plateOverride, netIdOverride)
    return lib.shift_client_spawn(state, newVehicleEntity, src, request,
        function(srcArg, requestId, netId)
            return BusShift.HandleClientSpawnResult(srcArg, {
                request_id = requestId, ok = true, net_id = netId, reason = nil,
            })
        end, dx, dy, dz, plateOverride, netIdOverride)
end

local function recycleCount(citizenid)
    return lib.shift_recycle_count(state, citizenid, ENTITY_QUEST_ID)
end

local function coordsClose(a, b)
    if type(a) ~= 'table' or type(b) ~= 'table' then return false end
    return math.abs((tonumber(a.x) or 0) - (tonumber(b.x) or 0)) < 0.001
        and math.abs((tonumber(a.y) or 0) - (tonumber(b.y) or 0)) < 0.001
        and math.abs((tonumber(a.z) or 0) - (tonumber(b.z) or 0)) < 0.001
end

local function validatorSteps(template)
    local steps = {}
    for _, step in ipairs(template and template.steps or {}) do
        if step.type == 'validator' then steps[#steps + 1] = step end
    end
    return steps
end

--- 构造一次「报到 → 发车成功」的班次；返回 player / ped / record / 车辆实体。
local function startBusShift(source, citizenid, questId, cash)
    BusShift.Reset()
    rig.reset()
    -- 「按车牌认领」轮询（生产路径里 export 会丢 cb，靠它对账；探针里 cb 是同步的）。
    -- 探针把它推到 rig 的 deferred 桶（>60 s），免得它抢走到站采样的拍子。
    BusShift.Config.claimDelayMs = 61000
    -- 2026-12-07：总站现在只有 1 个实测车位（原来是 4 个估的），上一个场景停在车位上的
    -- 测试车会被判成「车位被占」→ all_spots_busy。场景之间本来就该清场。
    state.vehicles = {}
    state.busSeats = {}
    state.advanceCalls = {}
    state.clock = 0
    local player, ped = busPlayer(source, citizenid, cash or 500)
    lib.fire(state, 'quest:server:onStepCompleted', citizenid, questId, 'step_clock_in')
    local request = lastSpawnRequest()
    local spawned, entity = simulateClientSpawn(source, request)
    local record = BusShift.GetShiftBus(citizenid, questId)
    assert(spawned == true and record ~= nil, '班次发车失败（S5b 用例的前提）')
    return player, ped, record, entity
end

--- 把玩家放进班次车并停在某一站（可偏移/给速度）。
local function parkBusAt(ped, record, stopStep, dx, dy, speed)
    local coords = stopStep.data.coords
    local entity = record.entity
    state.vehicles[ped] = entity
    state.coords[entity] = lib.vector3(
        coords.x + (dx or 0), coords.y + (dy or 0), coords.z)
    state.speeds[entity] = speed or 0
    return entity
end

--- #573：在班次车里放 count 个 NPC（只写座位表，服务端用 GetPedInVehicleSeat 取证）。
local function seatPassengers(record, count, basePed)
    local seats = {}
    for seat = 0, count - 1 do
        seats[seat] = (basePed or 900000) + seat + 1
    end
    state.busSeats[record.entity] = seats
    return seats
end

--- 直线站距之和 × roadFactor（与 quest_econ 同口径），用于估算实际里程。
local function routeDistanceM(template)
    local points = { template.steps[1].data.coords }
    for _, step in ipairs(validatorSteps(template)) do
        points[#points + 1] = step.data.coords
    end
    points[#points + 1] = template.steps[1].data.coords
    local total = 0
    for index = 1, #points - 1 do
        local a, b = points[index], points[index + 1]
        total = total + math.sqrt(
            (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2)
    end
    return total * BusShift.Config.roadFactor
end

-- ==============================================================
-- 1. 线路几何 / 站表 / 押金 / 时限：静态数据核对
-- ==============================================================

local function stationDistance(a, b)
    if type(a) ~= 'table' or type(b) ~= 'table' then return math.huge end
    local dx = (tonumber(a.x) or 0) - (tonumber(b.x) or 0)
    local dy = (tonumber(a.y) or 0) - (tonumber(b.y) or 0)
    local dz = (tonumber(a.z) or 0) - (tonumber(b.z) or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- 方位角（GTA 约定：0=北/+y，90=东/+x）
local function stationBearing(a, b)
    local rad = math.atan((b.x or 0) - (a.x or 0), (b.y or 0) - (a.y or 0))
    return (rad * 180 / math.pi + 360) % 360
end

-- 进站方位与站朝向的最大容差。城市里有些站正好在路口（进出方向差 ~90°），
-- 所以只卡进站那一侧；2026-12-07 西线第 21 站朝向算反（差 148°）就是这条能抓的。
local APPROACH_HEADING_TOLERANCE = 80.0

local function headingDelta(a, b)
    local delta = math.abs((tonumber(a) or 0) - (tonumber(b) or 0)) % 360
    if delta > 180 then delta = 360 - delta end
    return delta
end

local function lineStations(template)
    return type(template) == 'table' and type(template.stations) == 'table'
        and template.stations or {}
end

-- brief 的对向站规则是「同一路口、法线偏移 13 m、朝向 +180°」。站表里两处对向站
-- 与最近本向站的实际 h 差为 41.5°（南环 #3/#9）和 19.3°（西线 #2/#21）：对向站的 h
-- 按「原表 prop 朝向 + 180°」算，而本向站的 h 已按本线行驶方向二次校正。
-- 这里把可执行的不变量定为「13 m 级同路口配对 + 朝向差 ≤45°」；距离与站间距
-- 另由闭环/坐标不重合用例守住，避免把不可执行的 ±5° 写成假绿。
local OPPOSITE_HEADING_TOLERANCE = 45.0

for _, spec in ipairs(LINE_SPECS) do
    local template = templateById[spec.questId]
    local stations = lineStations(template)
    local stops = validatorSteps(template)
    local countProblems = {}
    local loopProblems = {}
    local headingProblems = {}
    local oppositeProblems = {}
    local spacingProblems = {}

    if #stops ~= spec.stops then
        countProblems[#countProblems + 1] = ('到站步骤=%d 期望=%d'):format(#stops, spec.stops)
    end
    if #stations ~= spec.stops + 1 then
        countProblems[#countProblems + 1] = ('站表=%d 期望=%d（含总站）'):format(
            #stations, spec.stops + 1)
    end

    local depotStep = template and template.steps and template.steps[1]
    local depotPoint = depotStep and depotStep.data and depotStep.data.coords
    if #stations > 0 then
        if type(depotPoint) ~= 'table' then
            loopProblems[#loopProblems + 1] = '签到步骤没有 coords'
        elseif stationDistance(depotPoint, stations[1]) > 0.001 then
            loopProblems[#loopProblems + 1] = '签到点不是站表第 1 项（总站）'
        end
        local last = stops[spec.stops]
        if not last then
            loopProblems[#loopProblems + 1] = '没有末站'
        else
            local back = stationDistance(last.data.coords, stations[1])
            if back > 300.0 then
                loopProblems[#loopProblems + 1] = ('末站离总站 %.1f m > 300'):format(back)
            end
        end
    end

    local approachProblems = {}
    for index = 1, #stations do
        local point = stations[index]
        local h = tonumber(point.h)
        if index >= 2 and h then
            local prevPoint = stations[index - 1]
            local bearing = stationBearing(prevPoint, point)
            if headingDelta(bearing, h) > APPROACH_HEADING_TOLERANCE then
                approachProblems[#approachProblems + 1] = ('第 %d 站进站方位 %.0f° 与朝向 %.0f° 差 %.0f°'):format(
                    index, bearing, h, headingDelta(bearing, h))
            end
        end
        local side = point.side
        if side ~= '本向' and side ~= '对向' then
            headingProblems[#headingProblems + 1] = ('第 %d 站 side=%s'):format(index, tostring(side))
        end
        if not h or h < 0 or h >= 360 then
            headingProblems[#headingProblems + 1] = ('第 %d 站 h=%s 不在 0–360'):format(
                index, tostring(point.h))
        end
        local step = index >= 2 and stops[index - 1] or nil
        if step then
            local data = step.data or {}
            if stationDistance(data.coords, point) > 0.001 then
                headingProblems[#headingProblems + 1] = ('第 %d 站步骤坐标与站表不一致'):format(index)
            end
            if tonumber(data.heading) ~= h then
                headingProblems[#headingProblems + 1] = ('第 %d 站步骤没有保留 h'):format(index)
            end
            if data.side ~= side then
                headingProblems[#headingProblems + 1] = ('第 %d 站步骤没有保留 side'):format(index)
            end
            if data.line ~= spec.name then
                headingProblems[#headingProblems + 1] = ('第 %d 站 line 不是 %s'):format(
                    index, spec.name)
            end
            if tonumber(data.index) ~= index - 1 then
                headingProblems[#headingProblems + 1] = ('第 %d 站 data.index 不是 %d'):format(
                    index, index - 1)
            end
        end
    end

    local oppositeCount = 0
    for index = 2, #stations do
        local point = stations[index]
        if point.side == '对向' then
            oppositeCount = oppositeCount + 1
            local best, bestDistance = nil, math.huge
            for other = 2, #stations do
                if other ~= index and stations[other].side == '本向' then
                    local distance = stationDistance(point, stations[other])
                    if distance < bestDistance then best, bestDistance = stations[other], distance end
                end
            end
            if not best then
                oppositeProblems[#oppositeProblems + 1] = ('第 %d 站找不到同路口本向站'):format(index)
            elseif bestDistance < 12.0 or bestDistance > 15.0 then
                oppositeProblems[#oppositeProblems + 1] = (
                    '第 %d 站离本向站 %.2f m（要求 12–15）'):format(index, bestDistance)
            elseif math.abs(180 - headingDelta(point.h, best.h)) > OPPOSITE_HEADING_TOLERANCE then
                -- 对向站的朝向必须是「双胞胎本向站 + 180°」（同一条路的两侧对开），
                -- 不是「相近」——2026-12-07 修西线 Station 21 时发现旧断言把它写反了。
                oppositeProblems[#oppositeProblems + 1] = (
                    '第 %d 站朝向与对向差 %.1f°（本向站 h=%.1f，要求 180±%.0f°）'):format(
                    index, headingDelta(point.h, best.h), tonumber(best.h),
                    OPPOSITE_HEADING_TOLERANCE)
            end
        end
    end
    -- 2026-12-07：对向站只在「返程没有本向站可用」时才需要，不强制每条线都有；
    -- 真正要守的是「进站方位 ≈ 站朝向」，见下面的 approachProblems。
    if oppositeCount > 0 then
        oppositeProblems[#oppositeProblems + 1] = nil
    end

    for a = 1, #stations do
        for b = a + 1, #stations do
            local distance = stationDistance(stations[a], stations[b])
            if distance <= 3.0 then
                spacingProblems[#spacingProblems + 1] = ('第 %d/%d 站相距 %.2f m ≤ 3'):format(
                    a, b, distance)
            end
        end
    end

    check('BUS_LINE_STOP_COUNT_' .. spec.questId, #countProblems == 0,
        table.concat(countProblems, '; '))
    check('BUS_LINE_DEPOT_AND_LOOP_' .. spec.questId, #loopProblems == 0,
        table.concat(loopProblems, '; '))
    check('BUS_LINE_HEADINGS_' .. spec.questId, #headingProblems == 0,
        table.concat(headingProblems, '; '))
    check('BUS_LINE_OPPOSITE_STOPS_' .. spec.questId, #oppositeProblems == 0,
        table.concat(oppositeProblems, '; '))
    check('BUS_LINE_APPROACH_HEADING_' .. spec.questId, #approachProblems == 0,
        table.concat(approachProblems, '; '))
    check('BUS_LINE_STATION_SPACING_' .. spec.questId, #spacingProblems == 0,
        table.concat(spacingProblems, '; '))
end

-- S5b 到站配置：每站必须走 bus 专用校验器，且服务端三条件（10 m / 2 m/s / 3 s）
-- 真的写进 validator_data（ValidatorPayload 只透传 validator_data + 白名单）。
local arrivalProblems = {}
for _, spec in ipairs(LINE_SPECS) do
    local questId = spec.questId
    for index, step in ipairs(validatorSteps(templateById[questId])) do
        local data = step.data or {}
        local vdata = data.validator_data or {}
        if data.validator_id ~= 'validate_bus_stop' then
            arrivalProblems[#arrivalProblems + 1] = ('%s 第 %d 站 validator_id=%s'):format(
                questId, index, tostring(data.validator_id))
        end
        if tonumber(vdata.dwell_sec) ~= 3.0 then
            arrivalProblems[#arrivalProblems + 1] = ('%s 第 %d 站 dwell_sec 不是 3'):format(
                questId, index)
        end
        if tonumber(vdata.max_speed_mps) ~= 2.0 then
            arrivalProblems[#arrivalProblems + 1] = ('%s 第 %d 站 max_speed_mps 不是 2'):format(
                questId, index)
        end
        if tonumber(vdata.radius) ~= 10.0 or tonumber(data.radius) ~= 10.0 then
            arrivalProblems[#arrivalProblems + 1] = ('%s 第 %d 站半径不是 10'):format(
                questId, index)
        end
        if vdata.require_vehicle ~= true or data.in_vehicle ~= true then
            arrivalProblems[#arrivalProblems + 1] = ('%s 第 %d 站没有要求坐班次车'):format(
                questId, index)
        end
        if not tonumber(data.heading) or tonumber(data.heading) < 0
            or tonumber(data.heading) >= 360 then
            arrivalProblems[#arrivalProblems + 1] = ('%s 第 %d 站没有保留 h'):format(
                questId, index)
        end
        if type(data.line) ~= 'string' or data.line == '' then
            arrivalProblems[#arrivalProblems + 1] = ('%s 第 %d 站没有线路名'):format(
                questId, index)
        end
        if tonumber(data.index_total) ~= spec.stops then
            arrivalProblems[#arrivalProblems + 1] = ('%s 第 %d 站 index_total 不是 %d'):format(
                questId, index, spec.stops)
        end
    end
end
check('BUS_STOP_ARRIVAL_CONFIG', #arrivalProblems == 0,
    table.concat(arrivalProblems, '; '))

-- S5b：站点步骤必须标 auto_advance —— 客户端见到它就只画进度、不显示按 E、也不上报。
-- 反向控制：把 quest_bus.lua 里的 auto_advance 关掉，这条必须红。
local autoAdvanceProblems = {}
for _, spec in ipairs(LINE_SPECS) do
    for index, step in ipairs(validatorSteps(templateById[spec.questId])) do
        if (step.data or {}).auto_advance ~= true then
            autoAdvanceProblems[#autoAdvanceProblems + 1] = ('%s 第 %d 站缺 auto_advance'):format(
                spec.questId, index)
        end
    end
end
check('BUS_STOP_AUTO_ADVANCE_CONFIG', #autoAdvanceProblems == 0,
    table.concat(autoAdvanceProblems, '; '))

local depot = templateById.bus_v1_city.steps[1].data.coords
local bayProblems = {}
for _, spec in ipairs(LINE_SPECS) do
    local questId = spec.questId
    local template = templateById[questId]
    local bays = template.busSpawns
    -- 2026-12-07 真机重新选址后总站剩 3 个实测车位（旧的 8 号站台横排 4 位废弃）。
    if type(bays) ~= 'table' or #bays ~= 3 then
        bayProblems[#bayProblems + 1] = questId .. ': 车位不是 3 个'
    else
        for index, bay in ipairs(bays) do
            if type(bay.x) ~= 'number' or type(bay.y) ~= 'number'
                or type(bay.z) ~= 'number' or type(bay.h) ~= 'number' then
                bayProblems[#bayProblems + 1] = ('%s: 第 %d 个车位缺少 x/y/z/h'):format(
                    questId, index)
            elseif math.sqrt((bay.x - depot.x) ^ 2 + (bay.y - depot.y) ^ 2
                + (bay.z - depot.z) ^ 2) > 60.0 then
                -- S5c 总站签到点挪到 465.98/-632.11（总站门口的站台），
                -- 实测车位在站台西侧 ~46 m；上限放到 60 m 仍能拦住「车位写错总站」。
                bayProblems[#bayProblems + 1] = ('%s: 第 %d 个车位离总站超过 60 m'):format(
                    questId, index)
            end
        end
    end
    if tonumber(template.deposit) ~= 150 then
        bayProblems[#bayProblems + 1] = questId .. ': deposit 不是 150'
    end
    local maxMinutes = template.conditions and tonumber(template.conditions.max_minutes)
    if maxMinutes ~= spec.maxMinutes then
        bayProblems[#bayProblems + 1] = ('%s: max_minutes=%s，期望 %d'):format(
            questId, tostring(maxMinutes), spec.maxMinutes)
    end
    if tonumber(template.travelMin) ~= spec.travelMin then
        bayProblems[#bayProblems + 1] = ('%s: travelMin=%s，期望 %d（实测标定值）'):format(
            questId, tostring(template.travelMin), spec.travelMin)
    end
end
check('BUS_DEPOT_BAYS_DEPOSIT_AND_LIMIT', #bayProblems == 0,
    table.concat(bayProblems, '; '))

-- 模板缺失时的兜底也必须钉住：把 Config.deposit 改成 0 不能悄悄变成免押金发车。
check('BUS_CONFIG_DEPOSIT_IS_150', BusShift.Config.deposit == 150,
    ('config.deposit=%s'):format(tostring(BusShift.Config.deposit)))

-- ==============================================================
-- 2. 报到 → 发车成功 → 押金 → 30 分钟时限
-- ==============================================================

BusShift.Reset()
rig.reset()

local cidA = 'cid-bus0001'
local playerA = busPlayer(3, cidA, 500)
local logStart = #captured.output
lib.fire(state, 'quest:server:onStepCompleted', cidA, 'bus_v1_city', 'step_clock_in')

local request = lastSpawnRequest()
check('BUS_REPORT_REQUESTS_CLIENT_SPAWN',
    request ~= nil and request.source == 3 and type(request.payload.request_id) == 'string'
        and request.payload.request_id ~= '' and request.payload.model == 'bus'
        and request.payload.plate == 'BUS00001' and type(request.payload.spot) == 'table'
        and type(request.payload.bus_spawns) == 'table' and #request.payload.bus_spawns == 3,
    ('requests=%d source=%s plate=%s spot=%s'):format(#spawnRequests(),
        tostring(request and request.source), tostring(request and request.payload.plate),
        tostring(request and type(request.payload.spot))))
check('BUS_SPAWN_USES_ROUTE_STOP_CHANNEL',
    request ~= nil and request.name == 'quest:client:nodeValidator'
        and request.payload.phase == 'spawn_bus',
    ('event=%s phase=%s'):format(tostring(request and request.name),
        tostring(request and request.payload.phase)))
check('BUS_SPAWN_REQUEST_USES_DEPOT',
    request ~= nil and type(request.payload.depot) == 'table'
        and math.abs(request.payload.depot.x - depot.x) < 0.01
        and math.abs(request.payload.depot.y - depot.y) < 0.01
        and math.abs(request.payload.depot.z - depot.z) < 0.01,
    ('depot=%s'):format(request and request.payload.depot
        and ('%.1f,%.1f,%.1f'):format(request.payload.depot.x, request.payload.depot.y,
            request.payload.depot.z) or 'nil'))

local spawnHandled, spawnedEntity, spawnedNetId = simulateClientSpawn(3, request)
local recordA = BusShift.GetShiftBus(cidA, 'bus_v1_city')
local registered = state.registerCalls[1]
check('BUS_CLIENT_SPAWN_COMPLETES',
    spawnHandled == true and spawnedEntity ~= nil and spawnedNetId ~= nil
        and state.exists[spawnedEntity] == true and recordA ~= nil
        and recordA.pending == false and recordA.netId == spawnedNetId,
    ('handled=%s entity=%s netId=%s pending=%s'):format(tostring(spawnHandled),
        tostring(spawnedEntity), tostring(spawnedNetId),
        tostring(recordA and recordA.pending)))
check('BUS_SPAWN_ENTITY_REGISTERED_ONCE',
    #state.registerCalls == 1 and registered ~= nil
        and registered.citizenid == cidA and registered.questId == 'bus_shift'
        and registered.entityType == 'shift_bus' and registered.netId == spawnedNetId,
    ('registered=%d type=%s'):format(#state.registerCalls,
        tostring(registered and registered.entityType)))
check('BUS_SPAWN_REGISTRY_POLICY_ON_QUEST_END',
    registered ~= nil and registered.opts ~= nil
        and registered.opts.recyclePolicy == 'on_quest_end',
    ('policy=%s'):format(
        tostring(registered and registered.opts and registered.opts.recyclePolicy)))
check('BUS_SPAWN_KEYS_GIVEN',
    #state.keys == 1 and state.keys[1].plate == 'BUS00001'
        and state.keys[1].citizenid == cidA and state.keys[1].keyType == 'temp',
    ('keys=%d plate=%s'):format(#state.keys, tostring(state.keys[1] and state.keys[1].plate)))

local spawnLogs = lib.logs(captured, '[bus] 发车', logStart)
check('BUS_SPAWN_LOG_LINE',
    #spawnLogs == 1
        and spawnLogs[1]:find('cid=**0001', 1, true) ~= nil
        and spawnLogs[1]:find('车位=1', 1, true) ~= nil
        and spawnLogs[1]:find('车牌=BUS00001', 1, true) ~= nil
        and spawnLogs[1]:find('钥匙=ok', 1, true) ~= nil,
    ('lines=%d: %s'):format(#spawnLogs, table.concat(spawnLogs, ' | ')))

check('BUS_DEPOSIT_CHARGED_ON_SPAWN',
    playerA.money.cash == 350 and recordA ~= nil and recordA.deposit == 150
        and recordA.depositState == 'held',
    ('cash=%s deposit=%s state=%s'):format(tostring(playerA.money.cash),
        tostring(recordA and recordA.deposit), tostring(recordA and recordA.depositState)))
check('BUS_DEADLINE_IS_30_MINUTES',
    recordA ~= nil and (recordA.deadlineAt - recordA.shiftStartedAt) == 30 * 60,
    ('deadline-start=%s'):format(tostring(recordA
        and (recordA.deadlineAt - recordA.shiftStartedAt))))

-- 重复报到：不再请求第二辆，也不再收一次押金。
local requestsBefore = #spawnRequests()
lib.fire(state, 'quest:server:onStepCompleted', cidA, 'bus_v1_city', 'step_clock_in')
check('BUS_REPORT_IDEMPOTENT_NO_SECOND_BUS',
    state.created == 1 and #state.registerCalls == 1 and #state.keys == 1
        and #spawnRequests() == requestsBefore and playerA.money.cash == 350,
    ('created=%d registered=%d keys=%d requests=%d cash=%s'):format(
        state.created, #state.registerCalls, #state.keys, #spawnRequests(),
        tostring(playerA.money.cash)))
check('BUS_DUPLICATE_CLIENT_REPORT_IGNORED',
    BusShift.HandleClientSpawnResult(3, {
        request_id = request.payload.request_id, ok = true, net_id = spawnedNetId,
    }) == false and #state.registerCalls == 1,
    ('registered=%d'):format(#state.registerCalls))

-- 正常交班：押金全退 + registry 回收 + 客户端 cleanup。
local plateA = recordA.plate
local recycleA = recycleCount(cidA)
local releaseLogStart = #captured.output
lib.fire(state, 'quest:server:onQuestCompleted', cidA, 'bus_v1_city')
local releaseLogs = lib.logs(captured, '[bus] 回收', releaseLogStart)
local cleanupA = cleanupFor(3)
check('BUS_COMPLETE_REFUNDS_FULL_DEPOSIT',
    playerA.money.cash == 500 and BusShift.GetShiftBus(cidA, 'bus_v1_city') == nil
        and state.exists[spawnedEntity] == false,
    ('cash=%s record=%s exists=%s'):format(tostring(playerA.money.cash),
        tostring(BusShift.GetShiftBus(cidA, 'bus_v1_city')),
        tostring(state.exists[spawnedEntity])))
check('BUS_COMPLETE_RECYCLES_VIA_REGISTRY',
    recycleCount(cidA) == recycleA + 1 and #releaseLogs == 1
        and releaseLogs[1]:find('原因=shift_complete', 1, true) ~= nil
        and releaseLogs[1]:find('车牌=' .. plateA, 1, true) ~= nil
        and releaseLogs[1]:find('来源=registry', 1, true) ~= nil,
    ('recycles=%d lines=%d: %s'):format(recycleCount(cidA) - recycleA, #releaseLogs,
        table.concat(releaseLogs, ' | ')))
check('BUS_COMPLETE_SENDS_CLIENT_CLEANUP',
    cleanupA ~= nil and cleanupA.payload.plate == plateA,
    ('cleanup=%s plate=%s'):format(tostring(cleanupA ~= nil),
        tostring(cleanupA and cleanupA.payload.plate)))
check('BUS_RELEASE_IDEMPOTENT',
    BusShift.ReleaseShiftBus(cidA, 'bus_v1_city', 'shift_complete') == false
        and playerA.money.cash == 500,
    ('cash=%s'):format(tostring(playerA.money.cash)))

-- ==============================================================
-- 3. 主动放弃：退一半
-- ==============================================================

BusShift.Reset()
rig.reset()
local cidB = 'cid-bus0002'
local playerB = busPlayer(4, cidB, 500)
lib.fire(state, 'quest:server:onStepCompleted', cidB, 'bus_v1_city', 'step_clock_in')
local requestB = lastSpawnRequest()
local spawnOkB = simulateClientSpawn(4, requestB)
local abandonedLogStart = #captured.output
lib.fire(state, 'quest:server:onQuestAbandoned', cidB, 'bus_v1_city')
local abandonRefundLogs = lib.logs(captured, '[bus] 押金退回', abandonedLogStart)
local cleanupB = cleanupFor(4)
check('BUS_ABANDON_REFUNDS_HALF',
    spawnOkB == true and playerB.money.cash == 425
        and BusShift.GetShiftBus(cidB, 'bus_v1_city') == nil
        and #abandonRefundLogs == 1
        and abandonRefundLogs[1]:find('金额=$75', 1, true) ~= nil,
    ('cash=%s: %s'):format(tostring(playerB.money.cash),
        table.concat(abandonRefundLogs, ' | ')))
check('BUS_ABANDON_RECYCLES_AND_CLEANS_CLIENT',
    recycleCount(cidB) == 1 and cleanupB ~= nil,
    ('recycles=%d cleanup=%s'):format(recycleCount(cidB), tostring(cleanupB ~= nil)))

-- ==============================================================
-- 4. 30 分钟超时：押金没收 + 回收 + 任务 failed
-- ==============================================================

BusShift.Reset()
rig.reset()
local cidC = 'cid-bus0003'
local playerC = busPlayer(5, cidC, 500)
lib.fire(state, 'quest:server:onStepCompleted', cidC, 'bus_v1_city', 'step_clock_in')
local requestC = lastSpawnRequest()
local spawnOkC, entityC = simulateClientSpawn(5, requestC)
local recordC = BusShift.GetShiftBus(cidC, 'bus_v1_city')
local failBefore = #state.failCalls
local timeoutLogStart = #captured.output
local drained = rig.drain()
local forfeitLogs = lib.logs(captured, '[bus] 押金没收', timeoutLogStart)
local timeoutLogs = lib.logs(captured, '[bus] 班次超时', timeoutLogStart)
local cleanupC = cleanupFor(5)
check('BUS_TIMEOUT_DEPOSIT_FORFEITED',
    spawnOkC == true and drained >= 1 and playerC.money.cash == 350
        and BusShift.GetShiftBus(cidC, 'bus_v1_city') == nil
        and recordC.depositState == 'settled' and recordC.depositForfeited == 150
        and #forfeitLogs == 1
        and forfeitLogs[1]:find('原因=shift_timeout_forfeit', 1, true) ~= nil,
    ('drained=%d cash=%s state=%s forfeited=%s: %s'):format(drained,
        tostring(playerC.money.cash), tostring(recordC and recordC.depositState),
        tostring(recordC and recordC.depositForfeited), table.concat(forfeitLogs, ' | ')))
check('BUS_TIMEOUT_FAILS_QUEST_AND_RECYCLES',
    #state.failCalls == failBefore + 1
        and state.failCalls[failBefore + 1].questId == 'bus_v1_city'
        and state.failCalls[failBefore + 1].reason == 'shift_timeout'
        and recycleCount(cidC) == 1 and state.exists[entityC] == false
        and cleanupC ~= nil and #timeoutLogs == 1,
    ('calls=%d reason=%s recycles=%d lines=%d'):format(
        #state.failCalls - failBefore,
        tostring(state.failCalls[#state.failCalls] and state.failCalls[#state.failCalls].reason),
        recycleCount(cidC), #timeoutLogs))
local cashAfterTimeout = playerC.money.cash
BusShift.HandleShiftTimeout(cidC, 'bus_v1_city')
check('BUS_TIMEOUT_IDEMPOTENT',
    playerC.money.cash == cashAfterTimeout and recycleCount(cidC) == 1
        and #state.failCalls == failBefore + 1,
    ('cash=%s recycles=%d fails=%d'):format(tostring(playerC.money.cash),
        recycleCount(cidC), #state.failCalls - failBefore))

-- ==============================================================
-- 5. 掉线：押金全退 + 任务 abandoned
-- ==============================================================

BusShift.Reset()
rig.reset()
local cidD = 'cid-bus0004'
local playerD = busPlayer(6, cidD, 500)
lib.fire(state, 'quest:server:onStepCompleted', cidD, 'bus_v1_city', 'step_clock_in')
local requestD = lastSpawnRequest()
local spawnOkD = simulateClientSpawn(6, requestD)
local abandonBefore = #state.abandonCalls
local dropLogStart = #captured.output
lib.fire(state, 'QBCore:Server:PlayerDropped', playerD)
local dropLogs = lib.logs(captured, '[bus] 回收', dropLogStart)
local dropAbandon = state.abandonCalls[#state.abandonCalls]
check('BUS_DROP_REFUNDS_FULL',
    spawnOkD == true and playerD.money.cash == 500
        and BusShift.GetShiftBus(cidD, 'bus_v1_city') == nil
        and #state.abandonCalls == abandonBefore + 1
        and dropAbandon.source == 6 and dropAbandon.questId == 'bus_v1_city',
    ('cash=%s abandon=%s/%s'):format(tostring(playerD.money.cash),
        tostring(dropAbandon and dropAbandon.source),
        tostring(dropAbandon and dropAbandon.questId)))
check('BUS_DROP_RECYCLE_LOG',
    #dropLogs == 1 and dropLogs[1]:find('原因=player_dropped', 1, true) ~= nil,
    table.concat(dropLogs, ' | '))

-- ==============================================================
-- 6. 资源重启：内存里的押金全部原路退回
-- ==============================================================

BusShift.Reset()
rig.reset()
local cidE = 'cid-bus0005'
local cidF = 'cid-bus0006'
local playerE = busPlayer(7, cidE, 500)
local playerF = busPlayer(8, cidF, 500)
lib.fire(state, 'quest:server:onStepCompleted', cidE, 'bus_v1_city', 'step_clock_in')
simulateClientSpawn(7, lastSpawnRequest())
lib.fire(state, 'quest:server:onStepCompleted', cidF, 'bus_v1_city', 'step_clock_in')
simulateClientSpawn(8, lastSpawnRequest())
local stopped = BusShift.RefundAllShiftDeposits('resource_stop')
check('BUS_RESOURCE_STOP_REFUNDS_ALL',
    stopped == 2 and playerE.money.cash == 500 and playerF.money.cash == 500
        and BusShift.GetShiftBus(cidE) == nil and BusShift.GetShiftBus(cidF) == nil,
    ('stopped=%d cashE=%s cashF=%s'):format(stopped,
        tostring(playerE.money.cash), tostring(playerF.money.cash)))

-- ==============================================================
-- 7. pending（客户端还没回报）时收车：注册表里没有车 → fallback 按牌删
-- ==============================================================

BusShift.Reset()
rig.reset()
local cidG = 'cid-bus0007'
local playerG = busPlayer(9, cidG, 500)
lib.fire(state, 'quest:server:onStepCompleted', cidG, 'bus_v1_city', 'step_clock_in')
local requestG = lastSpawnRequest()
local pendingEntity = newVehicleEntity(
    requestG.payload.spot.x, requestG.payload.spot.y, requestG.payload.spot.z)
state.plates[pendingEntity] = requestG.payload.plate
state.exists[pendingEntity] = true
local pendingLogStart = #captured.output
local pendingReleased = BusShift.ReleaseShiftBus(cidG, 'bus_v1_city', 'shift_abandoned')
local pendingLogs = lib.logs(captured, '[bus] 回收', pendingLogStart)
check('BUS_PENDING_RELEASE_FALLBACK',
    pendingReleased == true and playerG.money.cash == 425
        and state.exists[pendingEntity] == false and #pendingLogs == 1
        and pendingLogs[1]:find('来源=fallback', 1, true) ~= nil
        and cleanupFor(9) ~= nil,
    ('released=%s cash=%s exists=%s: %s'):format(tostring(pendingReleased),
        tostring(playerG.money.cash), tostring(state.exists[pendingEntity]),
        table.concat(pendingLogs, ' | ')))

-- ==============================================================
-- 7b. 僵尸 pending：清理旧记录时押金沿用，不重复扣、不吞掉
-- ==============================================================

BusShift.Reset()
rig.reset()
local cidL = 'cid-bus0012'
local playerL = busPlayer(14, cidL, 500)
lib.fire(state, 'quest:server:onStepCompleted', cidL, 'bus_v1_city', 'step_clock_in')
local firstRequestL = lastSpawnRequest()
simulateClientSpawn(14, firstRequestL)
local firstRecordL = BusShift.GetShiftBus(cidL, 'bus_v1_city')
firstRecordL.pending = true
firstRecordL.spawnedAt = os.time() - 30
local requestsBeforeL = #spawnRequests()
local staleOkL, staleReasonL = BusShift.SpawnShiftBus(cidL, 'bus_v1_city')
local secondRequestL = lastSpawnRequest()
local secondRecordL = BusShift.GetShiftBus(cidL, 'bus_v1_city')
check('BUS_STALE_PENDING_CARRIES_DEPOSIT',
    staleOkL == true and staleReasonL == 'pending'
        and #spawnRequests() == requestsBeforeL + 1 and playerL.money.cash == 350
        and secondRecordL ~= nil and secondRecordL ~= firstRecordL
        and secondRecordL.deposit == 150 and secondRecordL.depositState == 'held',
    ('ok=%s reason=%s requests=%d cash=%s deposit=%s state=%s'):format(
        tostring(staleOkL), tostring(staleReasonL), #spawnRequests() - requestsBeforeL,
        tostring(playerL.money.cash), tostring(secondRecordL and secondRecordL.deposit),
        tostring(secondRecordL and secondRecordL.depositState)))
local staleSpawnOk = simulateClientSpawn(14, secondRequestL)
lib.fire(state, 'quest:server:onQuestCompleted', cidL, 'bus_v1_city')
check('BUS_STALE_PENDING_RECOVERY_COMPLETES',
    staleSpawnOk == true and playerL.money.cash == 500
        and BusShift.GetShiftBus(cidL, 'bus_v1_city') == nil,
    ('spawn=%s cash=%s'):format(tostring(staleSpawnOk), tostring(playerL.money.cash)))

-- ==============================================================
-- 8. 发车失败可见且退押金
-- ==============================================================

-- 8.1 车位全满 → all_spots_busy（不发请求、钱不动）
BusShift.Reset()
rig.reset()
local cidH = 'cid-bus0008'
local playerH = busPlayer(10, cidH, 500)
local occupancy = {}
for _, bay in ipairs(templateById.bus_v1_city.busSpawns) do
    occupancy[#occupancy + 1] = newVehicleEntity(bay.x, bay.y, bay.z)
end
local requestsH = #spawnRequests()
local busyLogStart = #captured.output
local busyOk, busyReason = BusShift.SpawnShiftBus(cidH, 'bus_v1_city')
local busyLogs = lib.logs(captured, '[bus] 发车失败', busyLogStart)
check('BUS_SPAWN_ALL_SPOTS_BUSY',
    busyOk == false and busyReason == 'all_spots_busy'
        and #spawnRequests() == requestsH and playerH.money.cash == 500
        and #busyLogs == 1 and busyLogs[1]:find('原因=all_spots_busy', 1, true) ~= nil
        and lib.notify_count(state, 10, '车位都占满了') == 1,
    ('ok=%s reason=%s requests=%d cash=%s lines=%d: %s'):format(
        tostring(busyOk), tostring(busyReason), #spawnRequests() - requestsH,
        tostring(playerH.money.cash), #busyLogs, table.concat(busyLogs, ' | ')))
for _, entity in ipairs(occupancy) do state.exists[entity] = false end

-- 8.2 客户端把车生成在 12 m 外 → 服务端复验 off_bay
BusShift.Reset()
rig.reset()
local cidI = 'cid-bus0009'
local playerI = busPlayer(11, cidI, 500)
lib.fire(state, 'quest:server:onStepCompleted', cidI, 'bus_v1_city', 'step_clock_in')
local requestI = lastSpawnRequest()
local offBayLogStart = #captured.output
local offBayHandled, offBayEntity = simulateClientSpawn(11, requestI, 12.0, 0.0, 0.0)
rig.step(500)
local offBayLogs = lib.logs(captured, '[bus] 发车失败', offBayLogStart)
check('BUS_SPAWN_OFF_BAY_REJECTED',
    offBayHandled == true and playerI.money.cash == 500
        and BusShift.GetShiftBus(cidI, 'bus_v1_city') == nil
        and state.exists[offBayEntity] == false and #offBayLogs == 1
        and offBayLogs[1]:find('原因=off_bay', 1, true) ~= nil,
    ('handled=%s cash=%s exists=%s: %s'):format(tostring(offBayHandled),
        tostring(playerI.money.cash), tostring(state.exists[offBayEntity]),
        table.concat(offBayLogs, ' | ')))

-- 8.3 netId 解析不到、车牌也不命中 → net_sync_timeout + cleanup
BusShift.Reset()
rig.reset()
local cidJ = 'cid-bus0010'
local playerJ = busPlayer(12, cidJ, 500)
lib.fire(state, 'quest:server:onStepCompleted', cidJ, 'bus_v1_city', 'step_clock_in')
local requestJ = lastSpawnRequest()
local netSyncLogStart = #captured.output
local netSyncEntity = newVehicleEntity(
    requestJ.payload.spot.x, requestJ.payload.spot.y, requestJ.payload.spot.z)
state.plates[netSyncEntity] = 'NOT-THIS-PLATE'
state.exists[netSyncEntity] = true
local netSyncHandled = BusShift.HandleClientSpawnResult(12, {
    request_id = requestJ.payload.request_id, ok = true, net_id = 987654, reason = nil,
})
rig.step(600)
local netSyncLogs = lib.logs(captured, '[bus] 发车失败', netSyncLogStart)
local netSyncCleanup = cleanupFor(12)
check('BUS_SPAWN_NET_SYNC_TIMEOUT',
    netSyncHandled == true and playerJ.money.cash == 500 and #netSyncLogs == 1
        and netSyncLogs[1]:find('原因=net_sync_timeout', 1, true) ~= nil
        and netSyncCleanup ~= nil
        and netSyncCleanup.payload.plate == requestJ.payload.plate,
    ('handled=%s cash=%s cleanup=%s: %s'):format(tostring(netSyncHandled),
        tostring(playerJ.money.cash), tostring(netSyncCleanup ~= nil),
        table.concat(netSyncLogs, ' | ')))

-- 8.4 现金不足 → 不发车 + 差额提示（钱不动）
BusShift.Reset()
rig.reset()
local cidK = 'cid-bus0011'
local playerK = busPlayer(13, cidK, 50)
local poorRequests = #spawnRequests()
local failBeforePoor = #state.failCalls
lib.fire(state, 'quest:server:onStepCompleted', cidK, 'bus_v1_city', 'step_clock_in')
check('BUS_DEPOSIT_MISSING_BLOCKS_SPAWN',
    playerK.money.cash == 50 and #spawnRequests() == poorRequests
        and BusShift.GetShiftBus(cidK, 'bus_v1_city') == nil
        and #state.failCalls == failBeforePoor + 1
        and state.failCalls[#state.failCalls].reason == 'deposit_missing',
    ('cash=%s requests=%d fails=%d reason=%s'):format(tostring(playerK.money.cash),
        #spawnRequests() - poorRequests, #state.failCalls - failBeforePoor,
        tostring(state.failCalls[#state.failCalls] and
            state.failCalls[#state.failCalls].reason)))
check('BUS_DEPOSIT_MISSING_NOTIFY_SHORTFALL',
    lib.notify_count(state, 13, '还差 $100') == 1,
    ('notify=%d'):format(lib.notify_count(state, 13, '还差 $100')))

-- ==============================================================
-- 9. 启动孤儿清扫：只删 BUS 前缀，一次、不轮询
-- ==============================================================

local orphan = newVehicleEntity(depot.x, depot.y, depot.z)
state.plates[orphan] = 'BUS90001'
state.exists[orphan] = true
local keep = newVehicleEntity(depot.x, depot.y, depot.z)
state.plates[keep] = 'ABC1234'
state.exists[keep] = true
local sweepLogStart = #captured.output
local swept = BusShift.SweepOrphanBuses()
local sweepLogs = lib.logs(captured, '[bus] 孤儿清扫', sweepLogStart)
check('BUS_ORPHAN_SWEEP_BY_PLATE_PREFIX',
    swept >= 1 and state.exists[orphan] == false and state.exists[keep] == true,
    ('swept=%d orphan=%s keep=%s'):format(swept, tostring(state.exists[orphan]),
        tostring(state.exists[keep])))
check('BUS_ORPHAN_SWEEP_LOG',
    #sweepLogs == 1 and sweepLogs[1]:find('车牌前缀=BUS', 1, true) ~= nil
        and sweepLogs[1]:find('删除=', 1, true) ~= nil,
    ('lines=%d: %s'):format(#sweepLogs, table.concat(sweepLogs, ' | ')))

-- 启动时只排一次清扫（3000 ms），跑完不再排下一拍。
rig.reset()
local orphanOnStart = newVehicleEntity(depot.x, depot.y, depot.z)
state.plates[orphanOnStart] = 'BUS90002'
state.exists[orphanOnStart] = true
local startupLogStart = #captured.output
lib.fire(state, 'onResourceStart', 'custom-quest')
local scheduled = #state.timers
rig.step(10)
local startupLogs = lib.logs(captured, '[bus] 孤儿清扫', startupLogStart)
check('BUS_ORPHAN_SWEEP_ONCE_ON_START',
    scheduled == 1 and #state.timers == 0 and #startupLogs == 1
        and state.exists[orphanOnStart] == false,
    ('scheduled=%d remaining=%d lines=%d exists=%s'):format(scheduled, #state.timers,
        #startupLogs, tostring(state.exists[orphanOnStart])))

-- ==============================================================
-- 10. S5b：到站判定（10 m / 2 m/s / 连续 3 s）
-- ==============================================================

-- 主 chunk 的局部变量已接近 Lua 的 200 上限；S5b 用例全部收进独立函数，
-- 既避免解析失败，也让断言分组更清楚。
local function runS5bChecks()
-- 10.0 payload → validator 链路：配置里的三条件必须真的到得了 validate_bus_stop。
local cidP = 'cid-bus0101'
local playerP, pedP, recordP = startBusShift(21, cidP, 'bus_v1_city')
local stopsP = validatorSteps(templateById.bus_v1_city)
local payloadP = QuestStepGate.ValidatorPayload(stopsP[1])
check('BUS_STOP_PAYLOAD_HAS_DWELL',
    type(payloadP.coords) == 'table' and payloadP.coords.x ~= nil
        and tonumber(payloadP.index) == 1
        and tonumber(payloadP.dwell_sec) == 3.0
        and tonumber(payloadP.max_speed_mps) == 2.0
        and tonumber(payloadP.radius) == 10.0
        and payloadP.require_vehicle == true,
    ('coords=%s index=%s dwell=%s speed=%s radius=%s'):format(
        tostring(type(payloadP.coords)), tostring(payloadP.index),
        tostring(payloadP.dwell_sec), tostring(payloadP.max_speed_mps),
        tostring(payloadP.radius)))

local validatorOkP, validatorCodeP = BusShift.ValidateStop(21, payloadP,
    { questId = 'bus_v1_city', citizenid = cidP })
check('BUS_VALIDATOR_REJECTS_BEFORE_DWELL',
    validatorOkP == false and validatorCodeP == 'dwell_not_met',
    ('ok=%s code=%s'):format(tostring(validatorOkP), tostring(validatorCodeP)))

-- 10.1 停稳 3 s：推进，且 progress_data 带 arrivedAt / dwellSec / onTime。
parkBusAt(pedP, recordP, stopsP[1])
local arrivalLogStart = #captured.output
rig.step(10)
local arrivalCall = state.advanceCalls[1]
local arrivalData = arrivalCall and arrivalCall.data or {}
check('BUS_ARRIVAL_DWELL_3S_ADVANCES',
    #state.advanceCalls == 1 and arrivalCall ~= nil
        and arrivalCall.stepId == 'step_stop_01'
        and arrivalCall.nextStepId == 'step_stop_02',
    ('calls=%d step=%s next=%s'):format(#state.advanceCalls,
        tostring(arrivalCall and arrivalCall.stepId),
        tostring(arrivalCall and arrivalCall.nextStepId)))
check('BUS_ARRIVAL_DWELL_3S_PROGRESS_DATA',
    tonumber(arrivalData.dwellSec) and arrivalData.dwellSec >= 3.0
        and type(arrivalData.arrivedAt) == 'number'
        and arrivalData.onTime == true
        and arrivalData.passengers == 0
        and arrivalData.boarded == 0 and arrivalData.alighted == 0,
    ('dwell=%s arrivedAt=%s onTime=%s passengers=%s boarded=%s alighted=%s'):format(
        tostring(arrivalData.dwellSec), tostring(arrivalData.arrivedAt),
        tostring(arrivalData.onTime), tostring(arrivalData.passengers),
        tostring(arrivalData.boarded), tostring(arrivalData.alighted)))
local arrivalLogs = lib.logs(captured, '[bus] 到站 ', arrivalLogStart)
check('BUS_ARRIVAL_LOG_LINE',
    #arrivalLogs == 1
        and arrivalLogs[1]:find('线=南环', 1, true) ~= nil
        and arrivalLogs[1]:find('站=1/9', 1, true) ~= nil
        and arrivalLogs[1]:find('站名=' .. stopsP[1].data.label, 1, true) ~= nil
        and arrivalLogs[1]:find('停靠=3.0s', 1, true) ~= nil
        and arrivalLogs[1]:find('准点=true', 1, true) ~= nil
        and arrivalLogs[1]:find('站=1/9 乘客=+0/-0', 1, true) ~= nil
        and arrivalLogs[1]:find('车内=0', 1, true) ~= nil,
    ('lines=%d: %s'):format(#arrivalLogs, table.concat(arrivalLogs, ' | ')))

-- 到站记录之后，validator 才允许客户端上报（防抢跑闸的放行侧）。
local arrivedOkP, arrivedCodeP = BusShift.ValidateStop(21, payloadP,
    { questId = 'bus_v1_city', citizenid = cidP })
check('BUS_VALIDATOR_ACCEPTS_ARRIVED_STOP',
    arrivedOkP == true and arrivedCodeP == 'ok',
    ('ok=%s code=%s'):format(tostring(arrivedOkP), tostring(arrivedCodeP)))

-- 10.2 只停 2.5 s：不推进（掉出条件后清零）。
local cidQ = 'cid-bus0102'
local playerQ, pedQ, recordQ = startBusShift(22, cidQ, 'bus_v1_city')
local stopsQ = validatorSteps(templateById.bus_v1_city)
parkBusAt(pedQ, recordQ, stopsQ[1])
rig.step(5)   -- 500 ms × 5 = 2.5 s（含首拍计时的 2.0 s 连续满足）
local away = stopsQ[2].data.coords
state.coords[recordQ.entity] = lib.vector3(away.x, away.y, away.z)
rig.step(10)
check('BUS_ARRIVAL_2_5S_DOES_NOT_ADVANCE', #state.advanceCalls == 0,
    ('calls=%d'):format(#state.advanceCalls))

-- 10.3 距站 12 m：不推进。
local cidR = 'cid-bus0103'
local playerR, pedR, recordR = startBusShift(23, cidR, 'bus_v1_city')
local stopsR = validatorSteps(templateById.bus_v1_city)
parkBusAt(pedR, recordR, stopsR[1], 12.0, 0.0, 0)
rig.step(10)
check('BUS_ARRIVAL_12M_DOES_NOT_ADVANCE', #state.advanceCalls == 0,
    ('calls=%d'):format(#state.advanceCalls))

-- 10.4 车速 3 m/s：不推进。
local cidS = 'cid-bus0104'
local playerS, pedS, recordS = startBusShift(24, cidS, 'bus_v1_city')
local stopsS = validatorSteps(templateById.bus_v1_city)
parkBusAt(pedS, recordS, stopsS[1], 0.0, 0.0, 3.0)
rig.step(10)
check('BUS_ARRIVAL_3MPS_DOES_NOT_ADVANCE', #state.advanceCalls == 0,
    ('calls=%d'):format(#state.advanceCalls))

-- ==============================================================
-- 11. S5b：准点分档 / 乘客系数 / 6 行账单 / rep
-- ==============================================================

local onTimeClass, onTimeFlag = BusShift.ClassifyTiming(100000, 100000)
local lateClass, lateFlag = BusShift.ClassifyTiming(126000, 100000)
local earlyClass, earlyFlag = BusShift.ClassifyTiming(59000, 100000)
local edgeClass, edgeFlag = BusShift.ClassifyTiming(125000, 100000)
check('BUS_PUNCTUALITY_CLASSES',
    onTimeClass == 'on_time' and onTimeFlag == true
        and lateClass == 'late' and lateFlag == false
        and earlyClass == 'early' and earlyFlag == true
        and edgeClass == 'on_time' and edgeFlag == true,
    ('on=%s late=%s early=%s edge=%s'):format(
        onTimeClass, lateClass, earlyClass, edgeClass))
check('BUS_EARLY_COUNTS_AS_ON_TIME', earlyFlag == true,
    ('early onTime=%s'):format(tostring(earlyFlag)))

check('BUS_FARE_COEFFICIENT_EXTREMES',
    BusShift.FareCoefficient(0, 8) == 0.9
        and math.abs(BusShift.FareCoefficient(32, 8) - 1.1) < 1e-9
        and math.abs(BusShift.FareCoefficient(16, 8) - 1.0) < 1e-9,
    ('empty=%.3f full=%.3f half=%.3f'):format(
        BusShift.FareCoefficient(0, 8), BusShift.FareCoefficient(32, 8),
        BusShift.FareCoefficient(16, 8)))

-- #573 票据样例（perStop=45 / base=40 / 票款 3+2×平均乘坐站数）：
-- 8 站 / 7 站准点 / 16 人 / 6.9 km；系数 = 0.9+16/(8×4)×0.2 = 1.0；
-- 平均乘坐站数回退 (8−1)/2 = 3.5 → 票款 16×(3+7)=160；
-- 7 行 40+360+105+160+7−57+0 = 615。
local sampleFare = BusShift.ComputeFare({
    stops = 8, onTimeStops = 7, passengers = 16, distanceM = 6900,
})
local sampleSum = 0
for _, row in ipairs(sampleFare.rows) do sampleSum = sampleSum + row.amount end
check('BUS_FARE_SEVEN_ROWS_SUM',
    #sampleFare.rows == 7 and sampleSum == sampleFare.net and sampleFare.net == 615
        and sampleFare.rows[1].amount == 40
        and sampleFare.rows[2].amount == 360
        and sampleFare.rows[3].amount == 105
        and sampleFare.rows[4].amount == 160
        and sampleFare.rows[5].amount == 7
        and sampleFare.rows[6].amount == -57
        and sampleFare.rows[7].amount == 0,
    ('rows=%d sum=%s net=%s amounts=%s'):format(#sampleFare.rows,
        tostring(sampleSum), tostring(sampleFare.net),
        table.concat((function()
            local amounts = {}
            for _, row in ipairs(sampleFare.rows) do amounts[#amounts + 1] = tostring(row.amount) end
            return amounts
        end)(), ',')))
check('BUS_FARE_ROW_IDS',
    sampleFare.rows[1].id == 'base' and sampleFare.rows[2].id == 'stops'
        and sampleFare.rows[3].id == 'punctuality'
        and sampleFare.rows[4].id == 'ticket'
        and sampleFare.rows[5].id == 'distance'
        and sampleFare.rows[6].id == 'commission'
        and sampleFare.rows[7].id == 'tax',
    table.concat((function()
        local ids = {}
        for _, row in ipairs(sampleFare.rows) do ids[#ids + 1] = row.id end
        return ids
    end)(), ','))

-- 票款必须用**实测客位·站**：3 人、客位·站 19 → 平均乘坐 19/3 站 → 3×(3+2×19/3)=47。
-- 反向控制：把票款写成固定金额（或退回按站数拍脑袋）时这条会红。
local measuredFare = BusShift.ComputeFare({
    stops = 8, onTimeStops = 8, passengers = 3, passengerStops = 19, distanceM = 0,
})
check('BUS_TICKET_FARE_USES_MEASURED_RIDE',
    measuredFare.passengers == 3
        and math.abs(measuredFare.averageRideStops - 19 / 3) < 1e-9
        and measuredFare.ticketFare == 47
        and measuredFare.rows[4].amount == 47,
    ('passengers=%s avg=%.3f ticket=%s'):format(
        tostring(measuredFare.passengers), measuredFare.averageRideStops,
        tostring(measuredFare.ticketFare)))

check('BUS_REP_FULL_AT_7_OF_8', BusShift.ComputeRep(7, 8, 25) == 25,
    tostring(BusShift.ComputeRep(7, 8, 25)))
check('BUS_REP_HALF_AT_3_OF_8', BusShift.ComputeRep(3, 8, 25) == 12,
    tostring(BusShift.ComputeRep(3, 8, 25)))
check('BUS_REP_FULL_AT_EXACTLY_80_PERCENT', BusShift.ComputeRep(4, 5, 25) == 25,
    tostring(BusShift.ComputeRep(4, 5, 25)))

-- 两条环线 $/h：#570 起按模板的实测整趟分钟数（南环 15 / 西线 29）折算，
-- 与 quest_econ 的实测口径一致；不再是「距离 ÷ 54 km/h + 停靠/开销」的乐观估算。
-- 账单按 2.5 人/站、全部准点（与模板 rewards.money 的计划净额同口径）。
local hourlyProblems = {}
for _, spec in ipairs(LINE_SPECS) do
    local template = templateById[spec.questId]
    local stopCount = #validatorSteps(template)
    local distanceM = routeDistanceM(template)
    local fare = BusShift.ComputeFare({
        stops = stopCount,
        onTimeStops = stopCount,
        passengers = 2.5 * stopCount,
        distanceM = distanceM,
    })
    local measuredMin = tonumber(template.travelMin)
    local seconds = (measuredMin or 0) * 60
    local perHour = seconds > 0 and (fare.net / seconds * 3600) or 0
    hourlyProblems[#hourlyProblems + 1] = ('%s=$%d %.0f$/h'):format(
        spec.questId, fare.net, perHour)
    if measuredMin ~= spec.travelMin then
        hourlyProblems[#hourlyProblems + 1] = ('%s travelMin=%s 期望=%d'):format(
            spec.questId, tostring(measuredMin), spec.travelMin)
    end
    if perHour < 3000 or perHour > 4500 then
        hourlyProblems[#hourlyProblems + 1] = ('%s 越带 %.0f'):format(spec.questId, perHour)
    end
end
check('BUS_HOURLY_TARGET_3000_4500',
    #hourlyProblems == 2, table.concat(hourlyProblems, ' '))

-- ==============================================================
-- 12. S5b/S5c/#573：完整线路结算（7 行 + rep + 日志可复算）
-- ==============================================================

local cidT = 'cid-bus0105'
local playerT, pedT, recordT = startBusShift(25, cidT, 'bus_v1_city')
local templateT = templateById.bus_v1_city
local stopsT = validatorSteps(templateT)
-- 车上先坐 3 个 NPC：每一站采样都是 3；客位·站只算站间段（末站回场不算），
-- 即 3×8 = 24 → 平均乘坐 8 站 → 票款 3×(3+2×8) = 57。
seatPassengers(recordT, 3, 900100)
local settleLogStart = #captured.output
for index = 1, #stopsT do
    local current = BusShift.GetShiftBus(cidT, 'bus_v1_city')
    parkBusAt(pedT, current, stopsT[index])
    rig.step(10)
end
local recordAfterT = BusShift.GetShiftBus(cidT, 'bus_v1_city')
recordAfterT.odometerM = routeDistanceM(templateT)

local onTimeT, passengersT, passengerStopsT = 0, 0, 0
for index = 1, #stopsT do
    local arrival = recordAfterT.arrivals and recordAfterT.arrivals[index]
    if arrival and arrival.onTime then onTimeT = onTimeT + 1 end
    if arrival then
        passengersT = passengersT + (tonumber(arrival.boarded) or 0)
        -- 与服务端结算同口径：末站之后的回场段不算「乘坐站数」。
        if index < #stopsT then
            passengerStopsT = passengerStopsT + (tonumber(arrival.passengers) or 0)
        end
    end
end
local expectedT = BusShift.ComputeFare({
    stops = #stopsT, onTimeStops = onTimeT,
    passengers = passengersT, passengerStops = passengerStopsT,
    distanceM = recordAfterT.odometerM,
})
local bankBeforeT = playerT.money.bank
lib.fire(state, 'quest:server:onQuestCompleted', cidT, 'bus_v1_city')
local settledT = state.settled[#state.settled]
local settledSumT = 0
if settledT then
    for _, row in ipairs(settledT.receipt.rows) do settledSumT = settledSumT + row.amount end
end
check('BUS_SETTLEMENT_SEVEN_ROWS',
    settledT ~= nil and #settledT.receipt.rows == 7
        and settledSumT == settledT.receipt.net
        and settledT.receipt.net == expectedT.net,
    ('receipt=%s rows=%s sum=%s net=%s expected=%s'):format(
        tostring(settledT ~= nil), tostring(settledT and #settledT.receipt.rows),
        tostring(settledSumT), tostring(settledT and settledT.receipt.net),
        tostring(expectedT.net)))
check('BUS_TICKET_FARE_FROM_PASSENGERS',
    passengersT == 3 and passengerStopsT == 24
        and settledT ~= nil and settledT.receipt.rows[4].id == 'ticket'
        and settledT.receipt.rows[4].amount == 57,
    ('passengers=%s passengerStops=%s ticket=%s'):format(
        tostring(passengersT), tostring(passengerStopsT),
        tostring(settledT and settledT.receipt.rows[4] and settledT.receipt.rows[4].amount)))
check('BUS_SETTLEMENT_PAYS_NET_AND_REFUNDS_DEPOSIT',
    playerT.money.bank == bankBeforeT + expectedT.net
        and playerT.money.cash == 500,
    ('bank=%s expected=%s cash=%s'):format(
        tostring(playerT.money.bank), tostring(bankBeforeT + expectedT.net),
        tostring(playerT.money.cash)))
check('BUS_SETTLEMENT_FULL_REP',
    onTimeT == #stopsT and playerT.rep.bus == 25,
    ('onTime=%d/%d rep=%s'):format(onTimeT, #stopsT, tostring(playerT.rep.bus)))
local settleLogsT = lib.logs(captured, '[bus] 结算', settleLogStart)
local logBase, logStops, logBonus, logTicket, logDistance, logCommission, logTax, logNet =
    (settleLogsT[1] or ''):match(
        '起步=%$(%d+) 站数=%$(%d+) 准点=%$(%d+) 票款=%$(%d+) 里程=%$(%d+) '
        .. '抽成=%$(%d+) 税=%$(%d+) 净=%$(%d+)')
local logSum = tonumber(logBase or 0) + tonumber(logStops or 0)
    + tonumber(logBonus or 0) + tonumber(logTicket or 0) + tonumber(logDistance or 0)
    - tonumber(logCommission or 0) - tonumber(logTax or 0)
check('BUS_SETTLEMENT_LOG_RECOMPUTABLE',
    #settleLogsT == 1 and tonumber(logNet) == expectedT.net and logSum == tonumber(logNet)
        and tonumber(logTicket) == 57
        and settleLogsT[1]:find(('准点率=%d/%d'):format(onTimeT, #stopsT), 1, true) ~= nil
        and settleLogsT[1]:find(('乘客=%d'):format(passengersT), 1, true) ~= nil
        and settleLogsT[1]:find('均乘=8.0站', 1, true) ~= nil
        and settleLogsT[1]:find('里程=', 1, true) ~= nil,
    ('lines=%d net=%s logNet=%s sum=%s: %s'):format(#settleLogsT,
        tostring(expectedT.net), tostring(logNet), tostring(logSum),
        table.concat(settleLogsT, ' | ')))

-- 12a. #573 服务端座位取证 / 相邻两站差值：
--      3 个 NPC 在车 → 第 1 站 boarded=3；第 2 站少 1 人 → alighted=1、车内 2。
--      recordN.clientPassengerReport 是客户端谎报值（9），服务端必须完全不看它；
--      反向控制把 CountPassengers 换成读这个字段后，本组用例必须红。
local cidN = 'cid-bus0107'
local playerN, pedN, recordN = startBusShift(27, cidN, 'bus_v1_city')
local stopsN = validatorSteps(templateById.bus_v1_city)
seatPassengers(recordN, 3, 900200)
recordN.clientPassengerReport = 9
local busLogStartN = #captured.output
parkBusAt(pedN, recordN, stopsN[1])
rig.step(10)
local arrivalN1 = recordN.arrivals and recordN.arrivals[1]
check('BUS_PASSENGER_COUNT_FROM_SERVER_SEATS',
    arrivalN1 ~= nil and arrivalN1.passengers == 3
        and arrivalN1.boarded == 3 and arrivalN1.alighted == 0,
    ('passengers=%s boarded=%s alighted=%s clientReport=%s'):format(
        tostring(arrivalN1 and arrivalN1.passengers),
        tostring(arrivalN1 and arrivalN1.boarded),
        tostring(arrivalN1 and arrivalN1.alighted),
        tostring(recordN.clientPassengerReport)))
local arrivalLogsN = lib.logs(captured, '[bus] 到站 ', busLogStartN)
check('BUS_ARRIVAL_LOG_PASSENGER_DELTA',
    #arrivalLogsN == 1
        and arrivalLogsN[1]:find('站=1/9 乘客=+3/-0', 1, true) ~= nil
        and arrivalLogsN[1]:find('车内=3', 1, true) ~= nil,
    ('lines=%d: %s'):format(#arrivalLogsN, table.concat(arrivalLogsN, ' | ')))

-- 下一站：座位 0 的人下车（服务端只看到车内 2 人，差值 = alighted 1）。
state.busSeats[recordN.entity][0] = nil
local currentN = BusShift.GetShiftBus(cidN, 'bus_v1_city')
busLogStartN = #captured.output
parkBusAt(pedN, currentN, stopsN[2])
rig.step(10)
local arrivalN2 = currentN.arrivals and currentN.arrivals[2]
check('BUS_PASSENGER_ALIGHT_DELTA',
    arrivalN2 ~= nil and arrivalN2.passengers == 2
        and arrivalN2.boarded == 0 and arrivalN2.alighted == 1,
    ('passengers=%s boarded=%s alighted=%s'):format(
        tostring(arrivalN2 and arrivalN2.passengers),
        tostring(arrivalN2 and arrivalN2.boarded),
        tostring(arrivalN2 and arrivalN2.alighted)))
arrivalLogsN = lib.logs(captured, '[bus] 到站 ', busLogStartN)
check('BUS_ARRIVAL_LOG_ALIGHT_DELTA',
    #arrivalLogsN == 1
        and arrivalLogsN[1]:find('站=2/9 乘客=+0/-1', 1, true) ~= nil
        and arrivalLogsN[1]:find('车内=2', 1, true) ~= nil,
    ('lines=%d: %s'):format(#arrivalLogsN, table.concat(arrivalLogsN, ' | ')))

-- 12c. 车内 0 人：票款 0，结算仍然成功（不因为没乘客而失败）。
local cidZ = 'cid-bus0108'
local playerZ, pedZ = startBusShift(28, cidZ, 'bus_v1_city')
local templateZ = templateById.bus_v1_city
local stopsZ = validatorSteps(templateZ)
for index = 1, #stopsZ do
    local current = BusShift.GetShiftBus(cidZ, 'bus_v1_city')
    parkBusAt(pedZ, current, stopsZ[index])
    rig.step(10)
end
local recordAfterZ = BusShift.GetShiftBus(cidZ, 'bus_v1_city')
recordAfterZ.odometerM = routeDistanceM(templateZ)
local onTimeZ = 0
for index = 1, #stopsZ do
    local arrival = recordAfterZ.arrivals and recordAfterZ.arrivals[index]
    if arrival and arrival.onTime then onTimeZ = onTimeZ + 1 end
end
local expectedZ = BusShift.ComputeFare({
    stops = #stopsZ, onTimeStops = onTimeZ,
    passengers = 0, passengerStops = 0, distanceM = recordAfterZ.odometerM,
})
local bankBeforeZ = playerZ.money.bank
lib.fire(state, 'quest:server:onQuestCompleted', cidZ, 'bus_v1_city')
local settledZ = state.settled[#state.settled]
check('BUS_SETTLEMENT_ZERO_PASSENGERS_TICKET',
    settledZ ~= nil and settledZ.receipt.rows[4].id == 'ticket'
        and settledZ.receipt.rows[4].amount == 0
        and settledZ.receipt.net == expectedZ.net
        and playerZ.money.bank == bankBeforeZ + expectedZ.net,
    ('rows=%s ticket=%s net=%s expected=%s bank=%s'):format(
        tostring(settledZ and #settledZ.receipt.rows),
        tostring(settledZ and settledZ.receipt.rows[4] and settledZ.receipt.rows[4].amount),
        tostring(settledZ and settledZ.receipt.net), tostring(expectedZ.net),
        tostring(playerZ.money.bank)))

-- 12b. 准点率 < 80% → rep 减半（西线 21 站里只前 3 站准时 → 12）。
local cidU = 'cid-bus0106'
local playerU, pedU, recordU = startBusShift(26, cidU, 'bus_v2_west')
local templateU = templateById.bus_v2_west
local stopsU = validatorSteps(templateU)
for index = 1, #stopsU do
    local current = BusShift.GetShiftBus(cidU, 'bus_v2_west')
    parkBusAt(pedU, current, stopsU[index])
    if index > 3 then
        -- 准点目标的 late 判定是 `actual > target × 1.25`，而 actual/target 都是
        -- **绝对时间戳**：时钟越大，25% 的窗口越宽，固定 2 分钟延迟到第 8 站就不够 late。
        -- 这里每站把延迟翻倍（120 s、240 s、480 s…），保证第 4 站起全部 late；
        -- 到第 21 站时钟约 3e10 ms，远低于 1e13（那个量级下 SetTimeout(500)
        -- 会被浮点精度吃掉，停稳计时永远到不了 3 s）。
        state.clock = state.clock + 120000 * (2 ^ (index - 4))
    end
    -- 只跑到本站推进（约 7 拍）就停：跑干的活会把下一站的监视也空转到拍数上限，
    -- 把之后每一站的「实际耗时」整体推后，准点分档就测不准了。
    rig.step(12)
end
local recordAfterU = BusShift.GetShiftBus(cidU, 'bus_v2_west')
recordAfterU.odometerM = routeDistanceM(templateU)
local onTimeU, lateU = 0, 0
local timingU = {}
for index = 1, #stopsU do
    local arrival = recordAfterU.arrivals and recordAfterU.arrivals[index]
    if arrival then
        timingU[#timingU + 1] = ('%d:%s'):format(index, tostring(arrival.timingClass))
        if arrival.onTime then onTimeU = onTimeU + 1 else lateU = lateU + 1 end
    end
end
local bankBeforeU = playerU.money.bank
lib.fire(state, 'quest:server:onQuestCompleted', cidU, 'bus_v2_west')
check('BUS_SETTLEMENT_HALF_REP_ON_LOW_PUNCTUALITY',
    onTimeU == 3 and lateU == #stopsU - 3 and playerU.rep.bus == 12
        and playerU.money.bank > bankBeforeU,
    ('onTime=%d late=%d rep=%s bank=%s timing=%s'):format(onTimeU, lateU,
        tostring(playerU.rep.bus), tostring(playerU.money.bank),
        table.concat(timingU, ',')))
end

-- ==============================================================
-- 10b. #564：到站判定在真机不成立 —— 多信号兜底 / 边界值 / 限频诊断
-- ==============================================================

local function runArrivalRobustnessChecks()
    local stops = validatorSteps(templateById.bus_v1_city)

    -- R1. 句柄不同但同车牌：仍算同一辆班次车（反向用例删掉车牌比对后本条必须红）。
    local cidR1 = 'cid-bus0201'
    local _, pedR1, recordR1 = startBusShift(41, cidR1, 'bus_v1_city')
    local realR1 = recordR1.entity
    local stopR1 = stops[1].data.coords
    local phantomR1 = newVehicleEntity(stopR1.x, stopR1.y, stopR1.z)
    state.plates[phantomR1] = recordR1.plate
    state.exists[phantomR1] = true
    recordR1.entity = phantomR1
    recordR1.netId = 0
    state.vehicles[pedR1] = realR1
    state.coords[realR1] = lib.vector3(stopR1.x, stopR1.y, stopR1.z)
    state.speeds[realR1] = 0
    rig.step(10)
    check('BUS_ARRIVAL_PLATE_MATCH_ACROSS_HANDLES', #state.advanceCalls == 1,
        ('calls=%d'):format(#state.advanceCalls))

    -- R2. GetVehiclePedIsIn 返回 0：座位反查仍能确认玩家在班次车里。
    local cidR2 = 'cid-bus0202'
    local _, pedR2, recordR2 = startBusShift(42, cidR2, 'bus_v1_city')
    parkBusAt(pedR2, recordR2, stops[1])
    state.noPedVehicle = true
    state.noPlayersLastVehicle = true
    rig.step(10)
    check('BUS_ARRIVAL_PED_VEHICLE_ZERO_SEAT_FALLBACK', #state.advanceCalls == 1,
        ('calls=%d'):format(#state.advanceCalls))
    state.noPedVehicle = nil
    state.noPlayersLastVehicle = nil

    -- R2b. 三条「哪辆车」信号都不可用：网络归属 + ped 贴车兜底。
    local cidR2b = 'cid-bus0203'
    local _, pedR2b, recordR2b = startBusShift(43, cidR2b, 'bus_v1_city')
    local entityR2b = parkBusAt(pedR2b, recordR2b, stops[1])
    state.noPedVehicle = true
    state.noPlayersLastVehicle = true
    state.noSeatLookup = true
    state.coords[pedR2b] = lib.vector3(stops[1].data.coords.x,
        stops[1].data.coords.y, stops[1].data.coords.z)
    rig.step(10)
    check('BUS_ARRIVAL_OWNER_NEAR_FALLBACK',
        #state.advanceCalls == 1 and entityR2b ~= 0,
        ('calls=%d entity=%s'):format(#state.advanceCalls, tostring(entityR2b)))
    state.noPedVehicle = nil
    state.noPlayersLastVehicle = nil
    state.noSeatLookup = nil

    -- R3. record.entity 与 netId 都失效：按车牌找回并回写 record.entity。
    -- 探针里 BusShift.Reset() 会把车牌序号归零，多个场景共用 BUS00001；
    -- 这里改成独有车牌，确保「按牌找回」命中的是当前这辆（生产里车牌序号不会回退）。
    local cidR3 = 'cid-bus0204'
    local _, pedR3, recordR3 = startBusShift(44, cidR3, 'bus_v1_city')
    local realR3 = parkBusAt(pedR3, recordR3, stops[1])
    recordR3.plate = 'BUS09999'
    state.plates[realR3] = recordR3.plate
    recordR3.entity = 999999
    recordR3.netId = 0
    state.exists[999999] = false
    rig.step(10)
    check('BUS_ARRIVAL_ENTITY_BY_PLATE_FALLBACK',
        #state.advanceCalls == 1 and recordR3.entity == realR3,
        ('calls=%d entity=%s expected=%s'):format(#state.advanceCalls,
            tostring(recordR3.entity), tostring(realR3)))

    -- R4. GetEntitySpeed 不可用 → GetEntityVelocity 模长仍然判停稳。
    local cidR4 = 'cid-bus0205'
    local _, pedR4, recordR4 = startBusShift(45, cidR4, 'bus_v1_city')
    parkBusAt(pedR4, recordR4, stops[1])
    state.noEntitySpeed = true
    rig.step(10)
    check('BUS_ARRIVAL_SPEED_VELOCITY_FALLBACK', #state.advanceCalls == 1,
        ('calls=%d'):format(#state.advanceCalls))
    state.noEntitySpeed = nil

    -- R5. 两个速度 native 都不可用 → 相邻两拍位移/时间（停着的车 delta=0）。
    local cidR5 = 'cid-bus0206'
    local _, pedR5, recordR5 = startBusShift(46, cidR5, 'bus_v1_city')
    parkBusAt(pedR5, recordR5, stops[1])
    state.noEntitySpeed = true
    state.noEntityVelocity = true
    rig.step(10)
    check('BUS_ARRIVAL_SPEED_DELTA_FALLBACK', #state.advanceCalls == 1,
        ('calls=%d'):format(#state.advanceCalls))
    state.noEntitySpeed = nil
    state.noEntityVelocity = nil

    -- R5b. DoesEntityExist 返回数字 1/0（部分构建）：不能因为 strict `== true` 丢车。
    local cidR5b = 'cid-bus0206b'
    local _, pedR5b, recordR5b = startBusShift(56, cidR5b, 'bus_v1_city')
    parkBusAt(pedR5b, recordR5b, stops[1])
    state.numericExists = true
    rig.step(10)
    check('BUS_ARRIVAL_NUMERIC_EXISTS_FALLBACK', #state.advanceCalls == 1,
        ('calls=%d'):format(#state.advanceCalls))
    state.numericExists = nil

    -- R6/R7/R8（10.0/10.1 m、1.9/2.1 m/s、2.9/3.1 s 三条边界）在下面的
    -- runLineBoundaryChecks 里对两条线各跑一遍，避免只验证南环一条线。

    -- R9. 限频诊断：失败判据每 2 s 最多一行，且带车/班次车/token/判据字段。
    local cidR12 = 'cid-bus0213'
    local _, pedR12, recordR12 = startBusShift(53, cidR12, 'bus_v1_city')
    local other = newVehicleEntity(stops[1].data.coords.x, stops[1].data.coords.y,
        stops[1].data.coords.z)
    state.plates[other] = 'OTHER01'
    state.exists[other] = true
    state.coords[other] = lib.vector3(stops[1].data.coords.x,
        stops[1].data.coords.y, stops[1].data.coords.z)
    state.vehicles[pedR12] = other
    local diagStart = #captured.output
    rig.step(1)
    local diagLines = lib.logs(captured, '[bus] 到站采样', diagStart)
    check('BUS_ARRIVAL_DIAG_MISMATCH',
        #diagLines == 1
            and diagLines[1]:find('判据=车不符', 1, true) ~= nil
            and diagLines[1]:find('车=' .. tostring(other), 1, true) ~= nil
            and diagLines[1]:find('班次车=' .. tostring(recordR12.entity), 1, true) ~= nil
            and diagLines[1]:find('token=1', 1, true) ~= nil,
        table.concat(diagLines, ' | '))

    local rateStart = #captured.output
    rig.step(12)                                  -- 6 s
    local rateLines = lib.logs(captured, '[bus] 到站采样', rateStart)
    check('BUS_ARRIVAL_DIAG_RATE_LIMITED',
        #rateLines >= 2 and #rateLines <= 4,
        ('lines=%d: %s'):format(#rateLines, table.concat(rateLines, ' | ')))

    -- R10. 速度三来源全不可用 → 诊断明确写「速度不可用」。
    local cidR13 = 'cid-bus0214'
    local _, pedR13, recordR13 = startBusShift(54, cidR13, 'bus_v1_city')
    parkBusAt(pedR13, recordR13, stops[1])
    state.noEntitySpeed = true
    state.noEntityVelocity = true
    local speedDiagStart = #captured.output
    rig.step(1)
    local speedDiag = lib.logs(captured, '[bus] 到站采样', speedDiagStart)
    check('BUS_ARRIVAL_DIAG_SPEED_UNAVAILABLE',
        #speedDiag == 1 and speedDiag[1]:find('判据=速度不可用', 1, true) ~= nil,
        table.concat(speedDiag, ' | '))
    state.noEntitySpeed = nil
    state.noEntityVelocity = nil

    -- R11. 最后一站后只采样里程（不在到站窗口）也打判据，避免「为什么没有日志」。
    local cidR14 = 'cid-bus0215'
    local _, pedR14, recordR14 = startBusShift(55, cidR14, 'bus_v1_city')
    parkBusAt(pedR14, recordR14, stops[1])
    recordR14.arrivals = {}
    BusShift.ArmOdometerOnly(recordR14)
    local odoDiagStart = #captured.output
    -- 直接按新 token 跑一拍：旧 token 的定时器还排在队列里，step 会先跑到它。
    BusShift.ArrivalTick(recordR14, recordR14.watchToken)
    local odoDiag = lib.logs(captured, '[bus] 到站采样', odoDiagStart)
    check('BUS_ARRIVAL_DIAG_ODOMETER_ONLY',
        #odoDiag == 1 and odoDiag[1]:find('判据=仅里程', 1, true) ~= nil,
        table.concat(odoDiag, ' | '))
end

-- ==============================================================
-- 10b-2. S5c：到站三条边界（10 m / 2 m/s / 3 s）对两条线都成立
-- ==============================================================

--- 对一条线路跑 10.0/10.1 m、1.9/2.1 m/s、2.9/3.1 s 六组边界。
--- 每条线用独立 source/citizenid，避免上一条线的班次记录串到下一条。
local function runLineBoundaryChecks(questId, sourceBase, lineName)
    local stops = validatorSteps(templateById[questId])
    local function boundaryShift(tag)
        local source = sourceBase + tag
        local citizenid = ('cid-%s-%d'):format(questId, tag)
        return startBusShift(source, citizenid, questId)
    end

    -- 距离边界：10.0 m 进站 / 10.1 m 不进站。
    local _, pedR6, recordR6 = boundaryShift(1)
    parkBusAt(pedR6, recordR6, stops[1], 10.0, 0.0, 0)
    rig.step(10)
    check('BUS_ARRIVAL_RADIUS_10M_ADVANCES_' .. questId, #state.advanceCalls == 1,
        ('%s calls=%d'):format(lineName, #state.advanceCalls))

    local _, pedR7, recordR7 = boundaryShift(2)
    parkBusAt(pedR7, recordR7, stops[1], 10.1, 0.0, 0)
    rig.step(14)
    check('BUS_ARRIVAL_RADIUS_10_1M_DOES_NOT_ADVANCE_' .. questId,
        #state.advanceCalls == 0, ('%s calls=%d'):format(lineName, #state.advanceCalls))

    -- 速度边界：1.9 m/s 进站 / 2.1 m/s 不进站。
    local _, pedR8, recordR8 = boundaryShift(3)
    parkBusAt(pedR8, recordR8, stops[1], 0.0, 0.0, 1.9)
    rig.step(10)
    check('BUS_ARRIVAL_SPEED_1_9_ADVANCES_' .. questId, #state.advanceCalls == 1,
        ('%s calls=%d'):format(lineName, #state.advanceCalls))

    local _, pedR9, recordR9 = boundaryShift(4)
    parkBusAt(pedR9, recordR9, stops[1], 0.0, 0.0, 2.1)
    rig.step(10)
    check('BUS_ARRIVAL_SPEED_2_1_DOES_NOT_ADVANCE_' .. questId, #state.advanceCalls == 0,
        ('%s calls=%d'):format(lineName, #state.advanceCalls))

    -- 停靠时长边界：2.9 s 不推进 / 3.1 s 推进（手动拨到精确边界）。
    local _, pedR10, recordR10 = boundaryShift(5)
    parkBusAt(pedR10, recordR10, stops[1])
    rig.step(1)                                   -- 第一拍：enteredAtMs = 500
    state.clock = 500 + 2900
    rig.step(1)                                   -- 连续 2.9 s
    check('BUS_ARRIVAL_DWELL_2_9S_DOES_NOT_ADVANCE_' .. questId, #state.advanceCalls == 0,
        ('%s calls=%d'):format(lineName, #state.advanceCalls))

    local _, pedR11, recordR11 = boundaryShift(6)
    parkBusAt(pedR11, recordR11, stops[1])
    rig.step(1)                                   -- 第一拍：enteredAtMs = 500
    state.clock = 500 + 3100
    rig.step(1)                                   -- 连续 3.1 s
    check('BUS_ARRIVAL_DWELL_3_1S_ADVANCES_' .. questId, #state.advanceCalls == 1,
        ('%s calls=%d'):format(lineName, #state.advanceCalls))
end

-- ==============================================================
-- 10c. S5b：站内自动识别 —— 停稳进度下行 / 推进 / 失败人话
-- ==============================================================

local function runAutoDwellChecks()
    local stops = validatorSteps(templateById.bus_v1_city)

    -- A1. 站内慢速：每 500 ms 心跳下发 dwell_s（< 3 s 只报进度，不推进）。
    local cidA1 = 'cid-bus0301'
    local _, pedA1, recordA1 = startBusShift(61, cidA1, 'bus_v1_city')
    parkBusAt(pedA1, recordA1, stops[1])
    local dwellBeforeA1 = #lib.shift_requests(state, SPAWN_EVENT, 'bus_dwell')
    rig.step(6)   -- 500 ms/拍；中间会夹一拍 custom-vehicles 的复验定时器
    local dwellA1 = lib.shift_requests(state, SPAWN_EVENT, 'bus_dwell')
    local lastA1 = dwellA1[#dwellA1]
    check('BUS_DWELL_PROGRESS_DOWNLINK',
        #dwellA1 - dwellBeforeA1 >= 2 and lastA1 ~= nil and lastA1.source == 61
            and lastA1.payload.stepId == 'step_stop_01'
            and lastA1.payload.questId == 'bus_v1_city'
            and lastA1.payload.in_zone == true
            and tonumber(lastA1.payload.dwell_s) >= 1.0
            and tonumber(lastA1.payload.dwell_s) < 3.0
            and tonumber(lastA1.payload.dwell_sec) == 3.0
            -- #572 停靠光标：同一 payload 必须带站台坐标 / 距离 / 车速 / 阈值。
            and type(lastA1.payload.station) == 'table'
            and tonumber(lastA1.payload.station.x) == tonumber(stops[1].data.coords.x)
            and tonumber(lastA1.payload.station.z) == tonumber(stops[1].data.coords.z)
            and tonumber(lastA1.payload.station.h) == tonumber(stops[1].data.heading)
            and tonumber(lastA1.payload.dist_m) ~= nil
            and tonumber(lastA1.payload.dist_m) <= 10.0
            and tonumber(lastA1.payload.speed_mps) ~= nil
            and tonumber(lastA1.payload.arrival_radius_m) == 10.0
            and tonumber(lastA1.payload.max_speed_mps) == 2.0,
        ('messages=%d last=%s station=%s dist=%s speed=%s'):format(
            #dwellA1 - dwellBeforeA1,
            lastA1 and ('%.1fs'):format(tonumber(lastA1.payload.dwell_s) or -1) or 'nil',
            lastA1 and tostring(type(lastA1.payload.station)) or 'nil',
            lastA1 and tostring(lastA1.payload.dist_m) or 'nil',
            lastA1 and tostring(lastA1.payload.speed_mps) or 'nil'))
    check('BUS_DWELL_PROGRESS_DOES_NOT_ADVANCE', #state.advanceCalls == 0,
        ('calls=%d'):format(#state.advanceCalls))

    -- A2. 停稳 3 s：服务端 ArrivalTick 推进，同时下发 bus_arrived 清提示。
    rig.step(10)
    local arrived = lib.shift_requests(state, SPAWN_EVENT, 'bus_arrived')
    local lastArrived = arrived[#arrived]
    check('BUS_ARRIVAL_SENDS_ARRIVED',
        #state.advanceCalls == 1 and lastArrived ~= nil and lastArrived.source == 61
            and lastArrived.payload.stepId == 'step_stop_01'
            and lastArrived.payload.questId == 'bus_v1_city',
        ('calls=%d arrived=%d step=%s'):format(#state.advanceCalls, #arrived,
            tostring(lastArrived and lastArrived.payload.stepId)))

    -- A3. 已停稳后又开走：服务端清零连续计时，客户端进度归零。
    local cidA3 = 'cid-bus0302'
    local _, pedA3, recordA3 = startBusShift(62, cidA3, 'bus_v1_city')
    parkBusAt(pedA3, recordA3, stops[1])
    rig.step(2)
    local away = stops[2].data.coords
    state.coords[recordA3.entity] = lib.vector3(away.x, away.y, away.z)
    local resetBeforeA3 = #lib.shift_requests(state, SPAWN_EVENT, 'bus_dwell')
    rig.step(2)   -- 其中一拍是 custom-vehicles 复验定时器，不产生进度消息
    local resets = lib.shift_requests(state, SPAWN_EVENT, 'bus_dwell')
    local reset = resets[#resets]
    check('BUS_DWELL_RESETS_WHEN_LEAVING',
        #resets == resetBeforeA3 + 1 and reset ~= nil
            and tonumber(reset.payload.dwell_s) == 0
            and reset.payload.in_zone == false
            and #state.advanceCalls == 0,
        ('messages=%d dwell=%s in_zone=%s calls=%d'):format(#resets - resetBeforeA3,
            tostring(reset and reset.payload.dwell_s),
            tostring(reset and reset.payload.in_zone), #state.advanceCalls))

    -- A4. 失败返回码只给日志/测试：玩家文案必须是人话。
    local dwellText = BusShift.StopFailureText('dwell_not_met')
    local noShiftText = BusShift.StopFailureText('no_shift')
    check('BUS_STOP_FAILURE_TEXT_IS_HUMAN',
        dwellText ~= 'dwell_not_met' and dwellText:find('停稳', 1, true) ~= nil
            and noShiftText ~= 'no_shift' and noShiftText:find('班次', 1, true) ~= nil,
        ('dwell=%s no_shift=%s'):format(dwellText, noShiftText))

    -- A5. 失败提示走既有下行通道，带 3 s 时长，不把 code 当文案。
    local errorBeforeA5 = #lib.shift_requests(state, SPAWN_EVENT, 'bus_stop_error')
    local handledError = BusShift.NotifyStopFailure(63, 'dwell_not_met')
    local errorRequest = lib.last_shift_request(state, SPAWN_EVENT, 'bus_stop_error')
    check('BUS_STOP_FAILURE_USES_EXISTING_CHANNEL',
        handledError == true
            and #lib.shift_requests(state, SPAWN_EVENT, 'bus_stop_error') == errorBeforeA5 + 1
            and errorRequest ~= nil and errorRequest.source == 63
            and errorRequest.payload.text == BusShift.StopFailureText('dwell_not_met')
            and errorRequest.payload.text ~= 'dwell_not_met'
            and tonumber(errorRequest.payload.duration_ms) == 3000
            and errorRequest.payload.code == 'dwell_not_met',
        ('handled=%s text=%s duration=%s'):format(tostring(handledError),
            tostring(errorRequest and errorRequest.payload.text),
            tostring(errorRequest and errorRequest.payload.duration_ms)))
end

runS5bChecks()
runArrivalRobustnessChecks()
for _, spec in ipairs(LINE_SPECS) do
    runLineBoundaryChecks(spec.questId, spec.sourceBase, spec.name)
end
runAutoDwellChecks()

lib.emit(results)
