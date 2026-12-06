-- bus_shift_probe.lua — 真加载 server/bus_shift.lua + custom-vehicles 的 SpawnAtSpots
-- 模块 + config/quests/quest_bus.lua / address_pools.lua（S5a / #554）。
--
-- 判据：
--   1. 站点贴路网：每站 label 非空，坐标与 address_pools 的同名条目逐字段一致；
--      低阶路线（6 / 8 站）必须是最长路线（10 站）的前缀；
--   2. 总站：三条路线都有 4 个带朝向的车位，且都在 DEPOT 30 m 内；
--      deposit = 150、conditions.max_minutes = 30；
--   3. 报到 → 走既有 route stop 通道（quest:client:nodeValidator / phase=spawn_bus）
--      请求客户端生成；客户端回报后登记 1 次 + 临时钥匙 + `[bus] 发车 车位=N 车牌=BUS… 钥匙=ok`；
--      重复报到不请求第二辆、不重复收押金；
--   4. 押金 $150：收取 / 正常交班全退 / 主动放弃退半 / 超时没收 / 掉线全退 / 重启全退；
--   5. 30 分钟交班时限（deadlineAt - shiftStartedAt == 1800 s）；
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

local busSource = lib.load_source(RES .. '/server/bus_shift.lua')
local moduleSource = lib.load_source(MODULE_DIR .. '/server/spawn_at_spots.lua')

-- 真配置：站点/车位/押金/时限都从生产配置读，探针里不抄第二份。
local templates = assert(loadfile(CONFIG_RES .. '/config/quests/quest_bus.lua'))()
local templateById = {}
for _, template in ipairs(templates) do templateById[template.id] = template end
for _, questId in ipairs({ 'bus_v1_city', 'bus_v1_crosstown', 'bus_v1_full' }) do
    assert(templateById[questId], '缺少公交路线模板: ' .. questId)
end
local pools = assert(loadfile(CONFIG_RES .. '/config/quests/address_pools.lua'))()

local results = {}

local state = lib.taxi_state()
state.clock = 0
state.owners = {}
state.failCalls = {}
state.abandonCalls = {}
local newVehicleEntity = lib.taxi_vehicle_factory(state)

--- 30 分钟交班时限是长定时器，不能跟短超时一起被 stepTimers 拖到未来。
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

-- custom-vehicles 服务端模块把自己导出到 ['custom-vehicles']，bus_shift 再跨资源调用。
local moduleExports = {}
local resources = {
    ['qb-core'] = lib.qb_core_stub(state),
    ['custom-vehicles'] = moduleExports,
}
exports = lib.exports_registry_stub(resources, 'custom-vehicles')

exports('GiveTempKeys', function(plate, citizenid)
    state.keys[#state.keys + 1] = {
        plate = plate, citizenid = citizenid, keyType = 'temp', via = 'export',
    }
    return true
end)

QuestEntityRegistry = lib.taxi_shift_registry(state)
QuestRegistry = {
    GetTemplate = function(questId) return templateById[questId] end,
}

local captured = lib.stub(lib.taxi_stubs(state, {
    GetGameTimer = function() return state.clock or 0 end,
    SetTimeout = schedule,
    GetAllVehicles = currentVehicles,
    GetVehicleNumberPlateText = function(entity) return state.plates[entity] or '' end,
    NetworkGetEntityOwner = function(entity) return state.owners[entity] or 0 end,
    -- 公交模型哈希：服务端复验会比对 modelHash('bus') 与实体模型。
    GetHashKey = function(name) return name == 'bus' and 1938957379 or 0 end,
    joaat = function(name) return name == 'bus' and 1938957379 or 0 end,
    GetEntityModel = function() return 1938957379 end,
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
assert(load(busSource, 'bus_shift.lua'))()

local function check(name, ok, detail) lib.check(results, name, ok, detail) end

-- ── 通用助手 ───────────────────────────────────────────────────────────
local function busPlayer(source, citizenid, cash)
    local player = lib.taxi_player(state, source, citizenid, 'bus', 0)
    player.money.cash = cash or 500
    state.coords[state.peds[source]] = lib.vector3(-268.4, -957.5, 31.2)
    return player
end

local function spawnRequests()
    local list = {}
    for _, event in ipairs(state.clientEvents) do
        if event.name == 'quest:client:nodeValidator' and type(event.payload) == 'table'
            and event.payload.phase == 'spawn_bus' then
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
        if event.name == 'quest:client:nodeValidator' and type(event.payload) == 'table'
            and event.payload.phase == 'spawn_bus_cleanup' then
            list[#list + 1] = event
        end
    end
    return list
end

local function cleanupFor(source)
    local list = cleanupRequests()
    for index = #list, 1, -1 do
        if list[index].source == source then return list[index] end
    end
    return nil
end

--- 模拟客户端成功生成：在请求里的车位（可偏移）造实体并回报 netId。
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
    local handled, code = BusShift.HandleClientSpawnResult(src, {
        request_id = payload.request_id,
        ok = true,
        net_id = netId,
        reason = nil,
    })
    return handled, entity, netId, code
end

local function recycleCount(citizenid)
    local count = 0
    for _, call in ipairs(state.recycleCalls) do
        if call.citizenid == citizenid and call.questId == 'bus_shift' then
            count = count + 1
        end
    end
    return count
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

-- ==============================================================
-- 1. 站点 / 总站 / 押金 / 时限：静态数据核对
-- ==============================================================

local addressByKey = {}
for poolName, entries in pairs(pools) do
    for index, entry in ipairs(entries) do
        addressByKey[poolName .. ':' .. tostring(index)] = entry
    end
end

local EXPECTED_STOPS = {
    bus_v1_city = 6,
    bus_v1_crosstown = 8,
    bus_v1_full = 10,
}
for questId, expectedCount in pairs(EXPECTED_STOPS) do
    local template = templateById[questId]
    local stops = validatorSteps(template)
    local problems = {}
    if #stops ~= expectedCount then
        problems[#problems + 1] = ('站数=%d 期望=%d'):format(#stops, expectedCount)
    end
    local seen = {}
    for index, step in ipairs(stops) do
        local data = step.data or {}
        local point = data.coords
        local label = data.label
        local address = type(point) == 'table'
            and addressByKey[tostring(point.pool) .. ':' .. tostring(point.pool_index)] or nil
        if type(label) ~= 'string' or label == '' then
            problems[#problems + 1] = ('第 %d 站没有 label'):format(index)
        end
        if type(address) ~= 'table' or type(address.coords) ~= 'table' then
            problems[#problems + 1] = ('第 %d 站地址池出处无效'):format(index)
        else
            if not coordsClose(point, address.coords) then
                problems[#problems + 1] = ('第 %d 站坐标与地址池不一致'):format(index)
            end
            if address.label ~= label then
                problems[#problems + 1] = ('第 %d 站站名与地址池不一致'):format(index)
            end
        end
        if type(point) == 'table' then
            local key = ('%.2f,%.2f'):format(point.x or 0, point.y or 0)
            if seen[key] then
                problems[#problems + 1] = ('第 %d 站坐标重复'):format(index)
            end
            seen[key] = true
        end
        if type(step.title) ~= 'string'
            or type(label) ~= 'string' or not step.title:find(label, 1, true) then
            problems[#problems + 1] = ('第 %d 站 HUD 标题没有站名'):format(index)
        end
    end
    check('BUS_STOPS_FROM_ADDRESS_POOLS_' .. questId, #problems == 0,
        table.concat(problems, '; '))
end

-- 低阶取前 N 个：6 / 8 站路线必须是 10 站线的前缀。
local function prefixMatches(shortQuestId, count)
    local short = validatorSteps(templateById[shortQuestId])
    local full = validatorSteps(templateById.bus_v1_full)
    if #short ~= count then return false end
    for index = 1, count do
        if not coordsClose(short[index].data.coords, full[index].data.coords) then
            return false
        end
    end
    return true
end
check('BUS_ROUTES_EXTEND_BY_PREFIX',
    prefixMatches('bus_v1_city', 6) and prefixMatches('bus_v1_crosstown', 8),
    '6/8 站路线不是 10 站线的前缀')

local depot = templateById.bus_v1_full.steps[1].data.coords
local bayProblems = {}
for _, questId in ipairs({ 'bus_v1_city', 'bus_v1_crosstown', 'bus_v1_full' }) do
    local template = templateById[questId]
    local bays = template.busSpawns
    if type(bays) ~= 'table' or #bays ~= 4 then
        bayProblems[#bayProblems + 1] = questId .. ': 车位不是 4 个'
    else
        for index, bay in ipairs(bays) do
            if type(bay.x) ~= 'number' or type(bay.y) ~= 'number'
                or type(bay.z) ~= 'number' or type(bay.h) ~= 'number' then
                bayProblems[#bayProblems + 1] = ('%s: 第 %d 个车位缺少 x/y/z/h'):format(
                    questId, index)
            elseif math.sqrt((bay.x - depot.x) ^ 2 + (bay.y - depot.y) ^ 2
                + (bay.z - depot.z) ^ 2) > 30.0 then
                bayProblems[#bayProblems + 1] = ('%s: 第 %d 个车位离总站超过 30 m'):format(
                    questId, index)
            end
        end
    end
    if tonumber(template.deposit) ~= 150 then
        bayProblems[#bayProblems + 1] = questId .. ': deposit 不是 150'
    end
    if not (template.conditions and tonumber(template.conditions.max_minutes) == 30) then
        bayProblems[#bayProblems + 1] = questId .. ': max_minutes 不是 30'
    end
end
check('BUS_DEPOT_BAYS_DEPOSIT_AND_LIMIT', #bayProblems == 0,
    table.concat(bayProblems, '; '))

-- ==============================================================
-- 2. 报到 → 发车成功 → 押金 → 30 分钟时限
-- ==============================================================

BusShift.Reset()
state.timers = {}
DeferredTimers = {}

local cidA = 'cid-bus0001'
local playerA = busPlayer(3, cidA, 500)
local logStart = #captured.output
lib.fire(state, 'quest:server:onStepCompleted', cidA, 'bus_v1_city', 'step_clock_in')

local request = lastSpawnRequest()
check('BUS_REPORT_REQUESTS_CLIENT_SPAWN',
    request ~= nil and request.source == 3 and type(request.payload.request_id) == 'string'
        and request.payload.request_id ~= '' and request.payload.model == 'bus'
        and request.payload.plate == 'BUS00001' and type(request.payload.spot) == 'table'
        and type(request.payload.bus_spawns) == 'table' and #request.payload.bus_spawns == 4,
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
state.timers = {}
DeferredTimers = {}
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
state.timers = {}
DeferredTimers = {}
local cidC = 'cid-bus0003'
local playerC = busPlayer(5, cidC, 500)
lib.fire(state, 'quest:server:onStepCompleted', cidC, 'bus_v1_city', 'step_clock_in')
local requestC = lastSpawnRequest()
local spawnOkC, entityC = simulateClientSpawn(5, requestC)
local recordC = BusShift.GetShiftBus(cidC, 'bus_v1_city')
local failBefore = #state.failCalls
local timeoutLogStart = #captured.output
local drained = drainDeferred()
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
state.timers = {}
DeferredTimers = {}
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
state.timers = {}
DeferredTimers = {}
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
state.timers = {}
DeferredTimers = {}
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
state.timers = {}
DeferredTimers = {}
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
state.timers = {}
DeferredTimers = {}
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
state.timers = {}
DeferredTimers = {}
local cidI = 'cid-bus0009'
local playerI = busPlayer(11, cidI, 500)
lib.fire(state, 'quest:server:onStepCompleted', cidI, 'bus_v1_city', 'step_clock_in')
local requestI = lastSpawnRequest()
local offBayLogStart = #captured.output
local offBayHandled, offBayEntity = simulateClientSpawn(11, requestI, 12.0, 0.0, 0.0)
stepTimers(500)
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
state.timers = {}
DeferredTimers = {}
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
stepTimers(600)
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
state.timers = {}
DeferredTimers = {}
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
state.timers = {}
local orphanOnStart = newVehicleEntity(depot.x, depot.y, depot.z)
state.plates[orphanOnStart] = 'BUS90002'
state.exists[orphanOnStart] = true
local startupLogStart = #captured.output
lib.fire(state, 'onResourceStart', 'custom-quest')
local scheduled = #state.timers
stepTimers(10)
local startupLogs = lib.logs(captured, '[bus] 孤儿清扫', startupLogStart)
check('BUS_ORPHAN_SWEEP_ONCE_ON_START',
    scheduled == 1 and #state.timers == 0 and #startupLogs == 1
        and state.exists[orphanOnStart] == false,
    ('scheduled=%d remaining=%d lines=%d exists=%s'):format(scheduled, #state.timers,
        #startupLogs, tostring(state.exists[orphanOnStart])))

lib.emit(results)
