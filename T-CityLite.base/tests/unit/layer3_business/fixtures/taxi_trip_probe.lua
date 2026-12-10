-- taxi_trip_probe.lua — 真加载 server/taxi_trip.lua（#480：玩家乘客 + 里程计价）。
-- 断言：里程采样（隐含速度判瞬移）/ 地址池选择 / 计费 / 状态机 / 幂等 / 分账 /
-- 玩家日志 / 60 s 无人接取消。
-- 骨架（state / native 桩 / 输出）走 probe_lib.lua；用法：
--   lua5.4 taxi_trip_probe.lua <custom-quest 资源目录>

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')
local RES = arg[1] or error('用法: lua5.4 taxi_trip_probe.lua <custom-quest资源目录>')

local state = lib.taxi_state()
exports = lib.taxi_exports(state)
local vec3 = lib.vector3
local captured = lib.stub(lib.taxi_stubs(state))
local results = {}
local function check(name, ok, detail) lib.check(results, name, ok, detail) end

assert(loadfile(RES .. '/server/quest_shift_common.lua'))()
assert(loadfile(RES .. '/server/taxi_trip.lua'))()

-- ── 1. 里程采样（隐含速度 ≤ 80 m/s 才累加；speed 0 只累计等待） ──────
local mileage = { distanceM = 0, waitSec = 0 }
local r1 = TaxiTrip.Accumulate(mileage, { distanceM = 75, speedMps = 15, deltaSec = 5 })
check('MILEAGE_75M_5S_COUNTED',
    r1 == 'counted' and mileage.distanceM == 75,
    ('reason=%s distance=%s'):format(r1, mileage.distanceM))
local teleport = TaxiTrip.Accumulate(mileage, { distanceM = 500, speedMps = 100, deltaSec = 5 })
check('MILEAGE_500M_5S_TELEPORT', teleport == 'teleport' and mileage.distanceM == 75,
    ('reason=%s distance=%s'):format(teleport, mileage.distanceM))
local idleTrip = { distanceM = 0, waitSec = 0 }
local idle = TaxiTrip.Accumulate(idleTrip, { distanceM = 0, speedMps = 0, deltaSec = 5 })
check('MILEAGE_ZERO_SPEED_SEGMENT_IGNORED', idle == 'idle' and idleTrip.distanceM == 0,
    ('reason=%s distance=%s'):format(idle, idleTrip.distanceM))
check('MILEAGE_IDLE_TIME_ACCUMULATED', idleTrip.waitSec == 5, ('wait=%s'):format(idleTrip.waitSec))
local idleAgain = TaxiTrip.Accumulate(idleTrip, { distanceM = 0, speedMps = 0, deltaSec = 5 })
check('MILEAGE_IDLE_SECOND_SEGMENT',
    idleAgain == 'idle' and idleTrip.waitSec == 10 and idleTrip.distanceM == 0,
    ('wait=%s'):format(idleTrip.waitSec))

-- ── 1b. 地址池选择（100–300 m 上车点 / 1.5–6 km 目的地 / 兜底 / label） ─
local ADDRESSES = {
    { coords = { x = 150.0, y = 0.0, z = 30.0 }, label = '近点A' },
    { coords = { x = 250.0, y = 0.0, z = 30.0 }, label = '近点B' },
    { coords = { x = 500.0, y = 0.0, z = 30.0 }, label = '远点' },
    { coords = { x = 50.0, y = 0.0, z = 30.0 }, label = '太近点' },
    { coords = { x = 3000.0, y = 2000.0, z = 30.0 }, label = '目的地A' },
    { coords = { x = 0.0, y = 3000.0, z = 30.0 }, label = '目的地B' },
    { coords = { x = 2000.0, y = -4000.0, z = 30.0 }, label = '目的地C' },
    { coords = { x = 12000.0, y = 0.0, z = 30.0 }, label = '超远点' },
}
local pickup = TaxiTrip.SelectPickupAddress(ADDRESSES, { x = 0.0, y = 0.0, z = 30.0 })
check('ADDRESS_PICKUP_IN_RANGE',
    pickup ~= nil and (pickup.label == '近点A' or pickup.label == '近点B')
        and pickup.distance >= 100.0 and pickup.distance <= 300.0,
    ('label=%s distance=%s'):format(tostring(pickup and pickup.label),
        tostring(pickup and pickup.distance)))
local fallback = TaxiTrip.SelectPickupAddress({
    { coords = { x = 80.0, y = 0.0, z = 30.0 }, label = '次近' },
    { coords = { x = 50.0, y = 0.0, z = 30.0 }, label = '最近' },
}, { x = 0.0, y = 0.0, z = 30.0 })
check('ADDRESS_PICKUP_NEAREST_FALLBACK',
    fallback ~= nil and fallback.label == '最近' and math.abs(fallback.distance - 50.0) < 0.01,
    ('label=%s distance=%s'):format(tostring(fallback and fallback.label),
        tostring(fallback and fallback.distance)))
local destination = TaxiTrip.SelectDestinationAddress(ADDRESSES, pickup.coords)
check('ADDRESS_DEST_IN_RANGE_LABEL',
    destination ~= nil and destination.label:sub(1, #'目的地') == '目的地'
        and destination.distance >= 1500.0 and destination.distance <= 6000.0,
    ('label=%s distance=%s'):format(tostring(destination and destination.label),
        tostring(destination and destination.distance)))
local farDest = TaxiTrip.SelectDestinationAddress({
    { coords = { x = 1000.0, y = 0.0, z = 30.0 }, label = '一公里' },
    { coords = { x = 12000.0, y = 0.0, z = 30.0 }, label = '最远' },
}, { x = 0.0, y = 0.0, z = 30.0 })
check('ADDRESS_DEST_FARTHEST_FALLBACK',
    farDest ~= nil and farDest.label == '最远',
    ('label=%s distance=%s'):format(tostring(farDest and farDest.label),
        tostring(farDest and farDest.distance)))

-- ── 2. 计费 ─────────────────────────────────────────────────────────
local under500, exactly500 = TaxiTrip.ComputeFare(0, 0), TaxiTrip.ComputeFare(500, 0)
check('FARE_BASE_ONLY_UNDER_500M', under500.total == 12 and exactly500.total == 12,
    ('0m=%s 500m=%s'):format(under500.total, exactly500.total))
local fiveKm = TaxiTrip.ComputeFare(5000, 0)
check('FARE_5KM_IS_20_1',
    math.abs(fiveKm.distance - 8.1) < 0.001 and math.abs(fiveKm.total - 20.1) < 0.001,
    ('distance=%s total=%s'):format(fiveKm.distance, fiveKm.total))
local wait90 = TaxiTrip.ComputeFare(0, 90)
check('FARE_WAIT_90S_ADDS_9', wait90.wait == 9 and wait90.total == 21,
    ('wait=%s total=%s'):format(wait90.wait, wait90.total))

-- ── 3. 状态机 ───────────────────────────────────────────────────────
local accepted = { state = 'accepted' }
local okAccepted, codeAccepted = TaxiTrip.Transition(accepted, 'completed')
check('SM_ACCEPTED_TO_COMPLETED_REJECTED',
    okAccepted == false and accepted.state == 'accepted', tostring(codeAccepted))
local cancelled = { state = 'cancelled' }
local okCancelled, codeCancelled = TaxiTrip.Transition(cancelled, 'completed')
check('SM_CANCELLED_TO_COMPLETED_REJECTED',
    okCancelled == false and cancelled.state == 'cancelled', tostring(codeCancelled))
local legal = { state = 'requested' }
local pathOk = TaxiTrip.Transition(legal, 'accepted') and TaxiTrip.Transition(legal, 'arrived')
    and TaxiTrip.Transition(legal, 'on_trip') and TaxiTrip.Transition(legal, 'completed')
check('SM_LEGAL_PATH_OK', pathOk == true and legal.state == 'completed', tostring(legal.state))

-- ── 4/5. 行程 + 幂等 + 分账 ─────────────────────────────────────────
local _, pedP = lib.taxi_player(state, 1, 'cid-p', 'unemployed', 1000)
local _, pedD = lib.taxi_player(state, 2, 'cid-d', 'taxi')
state.coords[pedP], state.coords[pedD] = vec3(0, 0, 30), vec3(300, 0, 30)
-- #522：在班 = 活跃班次 + 已发车/在车里。司机必须先坐进班次车。
state.vehicles[pedD] = 500
state.coords[500], state.speeds[500] = vec3(300, 0, 30), 10
lib.taxi_quest(state, 'cid-d', 'step_serve_trips')

local okRequest, tripId = TaxiTrip.Request(1)
check('REQUEST_CREATED', okRequest == true and type(tripId) == 'string', tostring(tripId))
local offered = 0
for _, event in ipairs(state.clientEvents) do
    if event.name == 'taxi:client:offer' and event.source == 2 then offered = offered + 1 end
end
check('OFFER_UNICAST_TO_DRIVER', offered == 1, ('offers=%d'):format(offered))

local okEarly, earlyCode = TaxiTrip.Accept(2, tripId)
check('ACCEPT_OK', okEarly == true, tostring(earlyCode))
local okSkip, skipCode = TaxiTrip.Complete(tripId)
check('SM_COMPLETE_FROM_ACCEPTED_REJECTED',
    okSkip == false and TaxiTrip.Get(tripId).state == 'accepted', tostring(skipCode))

state.coords[pedD] = vec3(0, 0, 30)
TaxiTrip.Tick(tripId)
check('ARRIVED_AFTER_PROXIMITY', TaxiTrip.Get(tripId).state == 'arrived',
    tostring(TaxiTrip.Get(tripId).state))
state.vehicles[pedP], state.vehicles[pedD] = 500, 500
state.coords[500], state.speeds[500] = vec3(0, 0, 30), 0
TaxiTrip.Tick(tripId)
check('ON_TRIP_AFTER_BOARDING', TaxiTrip.Get(tripId).state == 'on_trip',
    tostring(TaxiTrip.Get(tripId).state))

-- 每段 40 m（40/1 = 40 m/s，隐含速度判据会计入），0→300 共 300 m。
for x = 40, 280, 40 do
    state.coords[500], state.speeds[500] = vec3(x, 0, 30), 10
    TaxiTrip.Tick(tripId)
end
state.coords[500] = vec3(300, 0, 30)
TaxiTrip.Tick(tripId)
check('TRIP_DISTANCE_SAMPLED', TaxiTrip.Get(tripId).distanceM == 300,
    ('distance=%s'):format(TaxiTrip.Get(tripId).distanceM))

local passengerBefore, driverBefore = state.players[1].money.bank, state.players[2].money.bank
local okComplete, receipt = TaxiTrip.Complete(tripId)
check('COMPLETE_OK', okComplete == true and type(receipt) == 'table', tostring(receipt))
check('FARE_300M_IS_BASE', math.abs(receipt.gross - 12) < 0.001, ('gross=%s'):format(receipt.gross))
check('RECEIPT_HAS_SIX_LINES', #receipt.rows == 5 and math.abs(receipt.net - 10.2) < 0.001,
    ('rows=%d net=%s'):format(#receipt.rows, receipt.net))
local rowIds = {}
for _, row in ipairs(receipt.rows) do rowIds[#rowIds + 1] = row.id end
check('RECEIPT_ROW_SHAPE', table.concat(rowIds, ',') == 'base,distance,wait,commission,tax',
    table.concat(rowIds, ','))
check('PASSENGER_CHARGED_GROSS', state.players[1].money.bank == passengerBefore - 12,
    ('bank=%s'):format(state.players[1].money.bank))
check('DRIVER_PAID_85_PERCENT', math.abs(state.players[2].money.bank - (driverBefore + 10.2)) < 0.001,
    ('bank=%s'):format(state.players[2].money.bank))
check('CITY_GOT_15_PERCENT', #state.city == 1 and math.abs(state.city[1].amount - 1.8) < 0.001,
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
check('IDEMPOTENT_PASSENGER_REMOVE_ONCE', #state.players[1].ledger == passengerLedger,
    ('ledger=%d'):format(#state.players[1].ledger))
check('IDEMPOTENT_DRIVER_ADD_ONCE', #state.players[2].ledger == driverLedger,
    ('ledger=%d'):format(#state.players[2].ledger))
check('IDEMPOTENT_CITY_DEPOSIT_ONCE', #state.city == cityCount, ('city=%d'):format(#state.city))

local split = TaxiTrip.SplitFare(20.1)
check('SPLIT_SUM_PRESERVED',
    split.driverCents + split.cityCents == split.totalCents and split.totalCents == 2010,
    ('driver=%d city=%d total=%d'):format(split.driverCents, split.cityCents, split.totalCents))
check('SPLIT_DRIVER_85_PERCENT', split.driverCents == 1708 and split.cityCents == 302,
    ('driver=%d city=%d'):format(split.driverCents, split.cityCents))
local split12 = TaxiTrip.SplitFare(12)
check('SPLIT_INTEGER_CENTS',
    split12.driverCents == 1020 and split12.cityCents == 180
        and split12.driverCents + split12.cityCents == 1200,
    ('driver=%d city=%d'):format(split12.driverCents, split12.cityCents))

-- ── 玩家路径日志（#518）：派单 / 计费开始 / 到达 / 结算共 4 个事件 ──────
-- #551：结算行超过 160 字符会折成第二行（同前缀），按事件计数而不是按物理行。
local playerLogs = {}
for _, line in ipairs(lib.logs(captured, '[taxi] ')) do
    if line:find('mode=player', 1, true) then playerLogs[#playerLogs + 1] = line end
end
local logByEvent = {}
local settleLines = {}
for _, line in ipairs(playerLogs) do
    if line:find('派单', 1, true) then logByEvent.dispatch = line
    elseif line:find('计费开始', 1, true) then logByEvent.billing = line
    elseif line:find('到达', 1, true) then logByEvent.arrive = line
    elseif line:find('结算', 1, true) then settleLines[#settleLines + 1] = line
    end
end
local settleLog = table.concat(settleLines, ' ')
check('PLAYER_LOG_FOUR_EVENTS', #settleLines >= 1 and #playerLogs == 3 + #settleLines,
    ('lines=%d settleLines=%d: %s'):format(#playerLogs, #settleLines,
        table.concat(playerLogs, ' | ')))
check('PLAYER_LOG_FIELDS',
    logByEvent.dispatch ~= nil and logByEvent.billing ~= nil
        and logByEvent.arrive ~= nil and #settleLines >= 1
        and logByEvent.dispatch:find('cid=**', 1, true) ~= nil
        and settleLog:find('起步=$', 1, true) ~= nil
        and settleLog:find('净=$', 1, true) ~= nil
        and settleLog:find('市政=$', 1, true) ~= nil,
    table.concat(playerLogs, ' | '))

-- ── 60 s 无人接 → 自动取消 ──────────────────────────────────────────
TaxiTrip.Reset()
lib.taxi_player(state, 1, 'cid-p', 'unemployed', 1000)
state.coords[state.peds[1]] = vec3(10, 10, 30)
local okTimeout, timeoutTripId = TaxiTrip.Request(1)
for _, timer in ipairs(state.timers) do
    if timer.ms == 60000 then timer.fn() end
end
check('OFFER_TIMEOUT_CANCELS',
    okTimeout == true and TaxiTrip.Get(timeoutTripId).state == 'cancelled',
    tostring(TaxiTrip.Get(timeoutTripId) and TaxiTrip.Get(timeoutTripId).state))

-- ── 汇总（历史 KEY|VALUE + SUMMARY 契约，test_taxi_trip.py 按此解析） ──
lib.emit_legacy(results, {
    { 'CONFIG_BASE_FARE', TaxiTrip.Config.baseFare },
    { 'CONFIG_PER_KM', TaxiTrip.Config.perKm },
    { 'CONFIG_WAIT_PER_SEC', TaxiTrip.Config.waitPerSec },
    { 'CONFIG_COMMISSION_RATE', TaxiTrip.Config.commissionRate },
    { 'CONFIG_SAMPLE_INTERVAL_MS', TaxiTrip.Config.sampleIntervalMs },
    { 'CONFIG_MAX_PLAUSIBLE_MPS', TaxiTrip.Config.maxPlausibleMps },
})
