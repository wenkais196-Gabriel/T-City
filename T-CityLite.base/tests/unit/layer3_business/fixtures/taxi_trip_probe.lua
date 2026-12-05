-- taxi_trip_probe.lua — 真加载 custom-quest 的 server/taxi_trip.lua（不复制实现）
--
-- 覆盖 #480 的五组判据：
--   1. 里程采样：正常 3 段累加 / 瞬移 200 m 丢弃 / speed 0 段不计；
--   2. 计费：500 m 内只收起步价 / 5 km = $20.1 / 等待 90 s 加 $9；
--   3. 状态机：accepted→completed、cancelled→completed 被拒，合法路径可走；
--   4. 幂等：complete 两次只扣一次、只发一次、市政只入账一次；
--   5. 分账：司机 85% + 市政 15% = 车费（按分取整不丢钱）。
--
-- 另外验证 60 s 无人接单 → 自动取消。
-- 用法：lua5.4 taxi_trip_probe.lua <custom-quest 资源目录>

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local RES = arg[1] or error('用法: lua5.4 taxi_trip_probe.lua <custom-quest资源目录>')

-- 捕获 [taxi] 行程日志（不含 [taxi-trip] 启动 banner），供玩家路径的日志契约断言。
local taxiLogs = {}
local realPrint = print
print = function(...)
    local parts = {}
    for index = 1, select('#', ...) do parts[index] = tostring(select(index, ...)) end
    local text = table.concat(parts, '\t')
    if text:sub(1, 7) == '[taxi] ' then taxiLogs[#taxiLogs + 1] = text end
    realPrint(...)
end

local OUT = {}
local function emit(key, value) OUT[#OUT + 1] = tostring(key) .. '|' .. tostring(value) end

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = { name = name, ok = ok, detail = detail or '' }
end

-- ── FiveM 外部符号的桩 ───────────────────────────────────────────────
local state = {
    players = {}, peds = {}, coords = {}, speeds = {}, vehicles = {},
    exists = {}, timers = {}, clientEvents = {}, city = {}, settled = {},
    activeQuests = {},
}

local vec3 = lib.vector3
vector3 = vec3
local makePlayer = lib.make_player
local qbCore = lib.qb_core_stub(state)
exports = lib.exports_stub({ ['qb-core'] = qbCore })

GetPlayers = function()
    local list = {}
    for source in pairs(state.players) do list[#list + 1] = tostring(source) end
    table.sort(list)
    return list
end
GetPlayerPed = function(source) return state.peds[source] or 0 end
GetPlayerName = function(source) return 'P' .. tostring(source) end
GetVehiclePedIsIn = function(ped) return state.vehicles[ped] or 0 end
GetEntityCoords = function(entity) return state.coords[entity] or vec3(0, 0, 0) end
GetEntitySpeed = function(entity) return state.speeds[entity] or 0 end
DoesEntityExist = function(entity) return state.exists[entity] ~= false end
TriggerClientEvent = function(name, source, payload)
    state.clientEvents[#state.clientEvents + 1] = { name = name, source = source, payload = payload }
end
SetTimeout = function(ms, fn) state.timers[#state.timers + 1] = { ms = ms, fn = fn } end
RegisterNetEvent = function() end
AddEventHandler = function() end
QuestMoney = function(value) return ('%.2f'):format(tonumber(value) or 0) end
QuestDB = {
    GetActiveQuestsSync = function(citizenid) return state.activeQuests[citizenid] or {} end,
}
QuestSettle = {
    Issue = function(citizenid, questId, key, receipt)
        state.settled[#state.settled + 1] = { citizenid = citizenid, questId = questId, key = key }
        receipt.replayed = false
        return receipt
    end,
}

assert(loadfile(RES .. '/server/taxi_trip.lua'))()

-- ── 1. 里程采样 ─────────────────────────────────────────────────────
-- 采样间隔 5 s；正常段都 ≤ 50 m（超过就是瞬移，见下一条）。
local mileage = { distanceM = 0, waitSec = 0 }
local r1 = TaxiTrip.Accumulate(mileage, { distanceM = 30, speedMps = 10, deltaSec = 5 })
local r2 = TaxiTrip.Accumulate(mileage, { distanceM = 40, speedMps = 10, deltaSec = 5 })
local r3 = TaxiTrip.Accumulate(mileage, { distanceM = 20, speedMps = 10, deltaSec = 5 })
check('MILEAGE_NORMAL_3_SEGMENTS',
    r1 == 'counted' and r2 == 'counted' and r3 == 'counted' and mileage.distanceM == 90,
    ('distance=%s'):format(mileage.distanceM))

local teleport = TaxiTrip.Accumulate(mileage, { distanceM = 200, speedMps = 10, deltaSec = 5 })
check('MILEAGE_TELEPORT_IGNORED',
    teleport == 'teleport' and mileage.distanceM == 90,
    ('reason=%s distance=%s'):format(teleport, mileage.distanceM))

local idleTrip = { distanceM = 0, waitSec = 0 }
local idle = TaxiTrip.Accumulate(idleTrip, { distanceM = 40, speedMps = 0, deltaSec = 5 })
check('MILEAGE_ZERO_SPEED_SEGMENT_IGNORED',
    idle == 'idle' and idleTrip.distanceM == 0,
    ('reason=%s distance=%s'):format(idle, idleTrip.distanceM))
check('MILEAGE_IDLE_TIME_ACCUMULATED', idleTrip.waitSec == 5, ('wait=%s'):format(idleTrip.waitSec))

local idleAgain = TaxiTrip.Accumulate(idleTrip, { distanceM = 0, speedMps = 0, deltaSec = 5 })
check('MILEAGE_IDLE_SECOND_SEGMENT', idleAgain == 'idle' and idleTrip.waitSec == 10 and idleTrip.distanceM == 0,
    ('wait=%s'):format(idleTrip.waitSec))

-- ── 2. 计费 ─────────────────────────────────────────────────────────
local under500 = TaxiTrip.ComputeFare(0, 0)
local exactly500 = TaxiTrip.ComputeFare(500, 0)
check('FARE_BASE_ONLY_UNDER_500M',
    under500.total == 12 and exactly500.total == 12,
    ('0m=%s 500m=%s'):format(under500.total, exactly500.total))

local fiveKm = TaxiTrip.ComputeFare(5000, 0)
check('FARE_5KM_IS_20_1',
    math.abs(fiveKm.distance - 8.1) < 0.001 and math.abs(fiveKm.total - 20.1) < 0.001,
    ('distance=%s total=%s'):format(fiveKm.distance, fiveKm.total))

local wait90 = TaxiTrip.ComputeFare(0, 90)
check('FARE_WAIT_90S_ADDS_9',
    wait90.wait == 9 and wait90.total == 21,
    ('wait=%s total=%s'):format(wait90.wait, wait90.total))

-- ── 3. 状态机 ───────────────────────────────────────────────────────
local accepted = { state = 'accepted' }
local okAccepted, codeAccepted = TaxiTrip.Transition(accepted, 'completed')
check('SM_ACCEPTED_TO_COMPLETED_REJECTED',
    okAccepted == false and accepted.state == 'accepted',
    tostring(codeAccepted))

local cancelled = { state = 'cancelled' }
local okCancelled, codeCancelled = TaxiTrip.Transition(cancelled, 'completed')
check('SM_CANCELLED_TO_COMPLETED_REJECTED',
    okCancelled == false and cancelled.state == 'cancelled',
    tostring(codeCancelled))

local legal = { state = 'requested' }
local pathOk = TaxiTrip.Transition(legal, 'accepted')
    and TaxiTrip.Transition(legal, 'arrived')
    and TaxiTrip.Transition(legal, 'on_trip')
    and TaxiTrip.Transition(legal, 'completed')
check('SM_LEGAL_PATH_OK', pathOk == true and legal.state == 'completed', tostring(legal.state))

-- ── 4/5. 行程 + 幂等 + 分账 ─────────────────────────────────────────
local T0 = os.date('%Y-%m-%d %H:%M:%S')
state.players[1] = makePlayer(1, 'cid-p', { name = 'unemployed', onduty = true }, 1000)
state.players[2] = makePlayer(2, 'cid-d', { name = 'taxi', onduty = true }, 0)
state.peds[1], state.peds[2] = 101, 102
state.coords[101], state.coords[102] = vec3(0, 0, 30), vec3(300, 0, 30)
-- #522：在班判据 = 活跃班次 + 已发车/在车里。司机必须先坐进班次车，
-- 否则「只挂着一个 taxi 职业」不再算在班（这条旧探针原来靠职业过滤）。
state.vehicles[101], state.vehicles[102] = 0, 500
state.coords[500], state.speeds[500] = vec3(300, 0, 30), 10
state.activeQuests['cid-d'] = {
    { quest_id = 'taxi_shift', current_step = 'step_serve_trips', started_at = T0 },
}

local okRequest, tripId = TaxiTrip.Request(1)
check('REQUEST_CREATED', okRequest == true and type(tripId) == 'string', tostring(tripId))
local offered = 0
for _, event in ipairs(state.clientEvents) do
    if event.name == 'taxi:client:offer' and event.source == 2 then offered = offered + 1 end
end
check('OFFER_UNICAST_TO_DRIVER', offered == 1, ('offers=%d'):format(offered))

-- accepted → completed（跳过 arrived/on_trip）必须被拒，且行程还在 accepted。
local okEarly, earlyCode = TaxiTrip.Accept(2, tripId)
check('ACCEPT_OK', okEarly == true, tostring(earlyCode))
local okSkip, skipCode = TaxiTrip.Complete(tripId)
check('SM_COMPLETE_FROM_ACCEPTED_REJECTED',
    okSkip == false and TaxiTrip.Get(tripId).state == 'accepted',
    tostring(skipCode))

-- 司机开到乘客身边 → arrived；乘客上车 → on_trip。
state.coords[102] = vec3(0, 0, 30)
TaxiTrip.Tick(tripId)
check('ARRIVED_AFTER_PROXIMITY', TaxiTrip.Get(tripId).state == 'arrived',
    tostring(TaxiTrip.Get(tripId).state))

state.vehicles[101], state.vehicles[102] = 500, 500
state.coords[500], state.speeds[500] = vec3(0, 0, 30), 0
TaxiTrip.Tick(tripId)
check('ON_TRIP_AFTER_BOARDING', TaxiTrip.Get(tripId).state == 'on_trip',
    tostring(TaxiTrip.Get(tripId).state))

-- 正常行驶：每段 40 m（≤ 50 m 的瞬移阈值），0→300 共 300 m。
local function driveTo(x)
    state.coords[500] = vec3(x, 0, 30)
    state.speeds[500] = 10
    TaxiTrip.Tick(tripId)
end
for x = 40, 280, 40 do driveTo(x) end
driveTo(300)
check('TRIP_DISTANCE_SAMPLED', TaxiTrip.Get(tripId).distanceM == 300,
    ('distance=%s'):format(TaxiTrip.Get(tripId).distanceM))

local passengerBefore, driverBefore = state.players[1].money.bank, state.players[2].money.bank
local okComplete, receipt = TaxiTrip.Complete(tripId)
check('COMPLETE_OK', okComplete == true and type(receipt) == 'table', tostring(receipt))
check('FARE_300M_IS_BASE', math.abs(receipt.gross - 12) < 0.001, ('gross=%s'):format(receipt.gross))
check('RECEIPT_HAS_SIX_LINES',
    #receipt.rows == 5 and math.abs(receipt.net - 10.2) < 0.001,
    ('rows=%d net=%s'):format(#receipt.rows, receipt.net))
local rowIds = {}
for _, row in ipairs(receipt.rows) do rowIds[#rowIds + 1] = row.id end
check('RECEIPT_ROW_SHAPE',
    table.concat(rowIds, ',') == 'base,distance,wait,commission,tax',
    table.concat(rowIds, ','))

check('PASSENGER_CHARGED_GROSS',
    state.players[1].money.bank == passengerBefore - 12,
    ('bank=%s'):format(state.players[1].money.bank))
check('DRIVER_PAID_85_PERCENT',
    math.abs(state.players[2].money.bank - (driverBefore + 10.2)) < 0.001,
    ('bank=%s'):format(state.players[2].money.bank))
check('CITY_GOT_15_PERCENT',
    #state.city == 1 and math.abs(state.city[1].amount - 1.8) < 0.001,
    #state.city == 1 and tostring(state.city[1].amount) or 'missing')
check('DRIVER_REP_AWARDED', state.players[2].rep.taxi == 2,
    ('rep=%s'):format(tostring(state.players[2].rep.taxi)))

-- 幂等：第二次 complete 只回同一张回执，不再动钱/市政。
local passengerLedger, driverLedger = #state.players[1].ledger, #state.players[2].ledger
local cityCount = #state.city
local okReplay, replay = TaxiTrip.Complete(tripId)
check('SECOND_COMPLETE_IDEMPOTENT',
    okReplay == true and replay.idempotent == true and replay.net == receipt.net,
    ('idempotent=%s net=%s'):format(tostring(replay and replay.idempotent), tostring(replay and replay.net)))
check('IDEMPOTENT_PASSENGER_REMOVE_ONCE',
    #state.players[1].ledger == passengerLedger,
    ('ledger=%d'):format(#state.players[1].ledger))
check('IDEMPOTENT_DRIVER_ADD_ONCE',
    #state.players[2].ledger == driverLedger,
    ('ledger=%d'):format(#state.players[2].ledger))
check('IDEMPOTENT_CITY_DEPOSIT_ONCE', #state.city == cityCount, ('city=%d'):format(#state.city))

local split = TaxiTrip.SplitFare(20.1)
check('SPLIT_SUM_PRESERVED',
    split.driverCents + split.cityCents == split.totalCents and split.totalCents == 2010,
    ('driver=%d city=%d total=%d'):format(split.driverCents, split.cityCents, split.totalCents))
check('SPLIT_DRIVER_85_PERCENT',
    split.driverCents == 1708 and split.cityCents == 302,
    ('driver=%d city=%d'):format(split.driverCents, split.cityCents))
local split12 = TaxiTrip.SplitFare(12)
check('SPLIT_INTEGER_CENTS',
    split12.driverCents == 1020 and split12.cityCents == 180
        and split12.driverCents + split12.cityCents == 1200,
    ('driver=%d city=%d'):format(split12.driverCents, split12.cityCents))

-- ── 玩家路径日志（#518）：派单 / 计费开始 / 到达 / 结算各 1 行 ──────
local playerLogs = {}
for _, line in ipairs(taxiLogs) do
    if line:find('mode=player', 1, true) then playerLogs[#playerLogs + 1] = line end
end
local logByEvent = {}
for _, line in ipairs(playerLogs) do
    if line:find('派单', 1, true) then logByEvent.dispatch = line end
    if line:find('计费开始', 1, true) then logByEvent.billing = line end
    if line:find('到达', 1, true) then logByEvent.arrive = line end
    if line:find('结算', 1, true) then logByEvent.settle = line end
end
check('PLAYER_LOG_FOUR_LINES', #playerLogs == 4,
    ('lines=%d: %s'):format(#playerLogs, table.concat(playerLogs, ' | ')))
check('PLAYER_LOG_FIELDS',
    logByEvent.dispatch ~= nil and logByEvent.billing ~= nil
        and logByEvent.arrive ~= nil and logByEvent.settle ~= nil
        and logByEvent.dispatch:find('cid=**', 1, true) ~= nil
        and logByEvent.settle:find('起步=$', 1, true) ~= nil
        and logByEvent.settle:find('净=$', 1, true) ~= nil
        and logByEvent.settle:find('市政=$', 1, true) ~= nil,
    table.concat(playerLogs, ' | '))

-- ── 60 s 无人接 → 自动取消 ──────────────────────────────────────────
TaxiTrip.Reset()
state.players[1] = makePlayer(1, 'cid-p', { name = 'unemployed', onduty = true }, 1000)
state.peds[1] = 101
state.coords[101] = vec3(10, 10, 30)
local okTimeout, timeoutTripId = TaxiTrip.Request(1)
for _, timer in ipairs(state.timers) do
    if timer.ms == 60000 then timer.fn() end
end
check('OFFER_TIMEOUT_CANCELS',
    okTimeout == true and TaxiTrip.Get(timeoutTripId).state == 'cancelled',
    tostring(TaxiTrip.Get(timeoutTripId) and TaxiTrip.Get(timeoutTripId).state))

-- ── 汇总 ────────────────────────────────────────────────────────────
emit('CONFIG_BASE_FARE', TaxiTrip.Config.baseFare)
emit('CONFIG_PER_KM', TaxiTrip.Config.perKm)
emit('CONFIG_WAIT_PER_SEC', TaxiTrip.Config.waitPerSec)
emit('CONFIG_COMMISSION_RATE', TaxiTrip.Config.commissionRate)
emit('CONFIG_SAMPLE_INTERVAL_MS', TaxiTrip.Config.sampleIntervalMs)
emit('CONFIG_TELEPORT_DISTANCE_M', TaxiTrip.Config.teleportDistanceM)

local failures = 0
for _, result in ipairs(results) do
    if not result.ok then failures = failures + 1 end
    print(('%-38s %s  %s'):format(result.name, result.ok and 'OK' or 'FAIL', result.detail))
end
print(('SUMMARY %d/%d'):format(#results - failures, #results))
io.write(table.concat(OUT, '\n'), '\n')
os.exit(failures == 0 and 0 or 1)
