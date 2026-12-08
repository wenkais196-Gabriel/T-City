-- taxi_npc_probe.lua — 真加载 custom-quest 的 server/taxi_trip.lua（不复制实现）
--
-- 覆盖 #518 的验收判据：
--   1. 接客校验：7 m 停稳通过 / 9 m 拒绝 / 7 m 但 3 m/s 拒绝；
--   2. 6 行账单：起步 / 里程 / 等待 / 小费 / 抽成 / 税，逐行求和 == 净额；
--   3. 单订单：一单未结束不派下一单；结束后可派下一单；
--   4. 超时：3 分钟未到接客点 → cancelled、不扣钱、taxi rep −5、不出账单；
--   5. 完成：司机入账（净额）+ 市政抽成 + QuestSettle 回执 + 班次事件。
--
-- 骨架（读源码 / 抽块 / 断言 / JSON 输出 / native 桩）统一走 probe_lib.lua：
-- 这里只写本片的断言与五组桩数据，不再复制一份探针骨架。
-- 用法：lua5.4 taxi_npc_probe.lua <custom-quest 资源目录>

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local RES = arg[1] or error('用法: lua5.4 taxi_npc_probe.lua <custom-quest资源目录>')
local commonSource = lib.load_source(RES .. '/server/quest_shift_common.lua')
local source = lib.load_source(RES .. '/server/taxi_trip.lua')
local results = {}

-- ── FiveM 外部符号的桩 ───────────────────────────────────────────────
local state = {
    players = {}, peds = {}, coords = {}, speeds = {}, vehicles = {}, exists = {},
    timers = {}, clientEvents = {}, city = {}, settled = {}, activeQuests = {},
    customEvents = {}, seats = {}, plates = {},
}

local vec3 = lib.vector3
vector3 = vec3
local makePlayer = lib.make_player
local qbCore = lib.qb_core_stub(state)

local customQuest = {
    OnCustomEvent = function(_, src, eventName, data)
        state.customEvents[#state.customEvents + 1] = { src = src, name = eventName, data = data }
        return true
    end,
}

exports = lib.exports_stub({ ['qb-core'] = qbCore, ['custom-quest'] = customQuest })

-- #526：地址池解析器桩。上车点只有 A/B 落在 100–300 m，目的地只有 A/B/C 落在
-- 1.5–6 km；另外各放一个太近/太远点，验证「全超范围取最近 / 最远」的兜底。
local ADDRESS_POOL = {
    { coords = { x = 1052.8, y = -163.3, z = 74.0 }, label = '测试上车点A' },
    { coords = { x = 902.8, y = 86.7, z = 74.0 }, label = '测试上车点B' },
    { coords = { x = 1402.8, y = -163.3, z = 74.0 }, label = '太远上车点' },
    { coords = { x = 852.8, y = -163.3, z = 74.0 }, label = '太近上车点' },
    { coords = { x = 3000.0, y = 2000.0, z = 74.0 }, label = '测试目的地A' },
    { coords = { x = 0.0, y = 3000.0, z = 74.0 }, label = '测试目的地B' },
    { coords = { x = 2000.0, y = -4000.0, z = 74.0 }, label = '测试目的地C' },
    { coords = { x = 12000.0, y = 0.0, z = 74.0 }, label = '超远目的地' },
}
QuestAddressResolver = {
    GetAddresses = function(poolNames)
        assert(type(poolNames) == 'table' and #poolNames > 0, '出租车必须传地址池名')
        return ADDRESS_POOL
    end,
}

local function dist(a, b)
    local dx = (a.x or 0) - (b.x or 0)
    local dy = (a.y or 0) - (b.y or 0)
    local dz = (a.z or 0) - (b.z or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local captured = lib.stub({
    GetPlayers = function() return {} end,
    GetPlayerPed = function(src) return state.peds[src] or 0 end,
    GetPlayerName = function(src) return 'P' .. tostring(src) end,
    GetVehiclePedIsIn = function(ped) return state.vehicles[ped] or 0 end,
    GetEntityCoords = function(entity) return state.coords[entity] or vec3(0, 0, 0) end,
    GetEntitySpeed = function(entity) return state.speeds[entity] or 0 end,
    DoesEntityExist = function(entity) return state.exists[entity] ~= false end,
    -- #531：服务端计费门闩读乘客座；state.seats[vehicle][seat] = ped handle。
    GetVehicleMaxNumberOfPassengers = function(vehicle) return state.maxSeats or 3 end,
    GetPedInVehicleSeat = function(vehicle, seat)
        local seats = state.seats[vehicle]
        return seats and seats[seat] or 0
    end,
    GetVehicleNumberPlateText = function(vehicle) return state.plates[vehicle] or 'TX00000' end,
    TriggerClientEvent = function(name, src, payload)
        state.clientEvents[#state.clientEvents + 1] = { name = name, source = src, payload = payload }
    end,
    SetTimeout = function(ms, fn) state.timers[#state.timers + 1] = { ms = ms, fn = fn } end,
    RegisterNetEvent = function() end,
    AddEventHandler = function() end,
    QuestMoney = function(value) return ('%.2f'):format(tonumber(value) or 0) end,
    QuestDB = {
        GetActiveQuestsSync = function(citizenid) return state.activeQuests[citizenid] or {} end,
    },
    QuestSettle = {
        Issue = function(citizenid, questId, key, receipt)
            state.settled[#state.settled + 1] = {
                citizenid = citizenid, questId = questId, key = key, receipt = receipt,
            }
            receipt.replayed = false
            return receipt
        end,
    },
})

assert(load(commonSource, 'quest_shift_common.lua'))()
local chunk = assert(load(source, 'taxi_trip.lua'))
chunk()

--- 只取本片新增的行程日志（启动 banner 是 [taxi-trip]，不会命中）。
local function taxiLogs()
    local out = {}
    for _, line in ipairs(captured.output) do
        if line:sub(1, 7) == '[taxi] ' then out[#out + 1] = line end
    end
    return out
end

-- ── 1. 配置与纯校验 ─────────────────────────────────────────────────
local cfg = TaxiTrip.Config.npc or {}
lib.check(results, 'NPC_CONFIG_DEFAULTS',
    cfg.baseFare == 20.0 and cfg.baseDistanceM == 500.0 and cfg.perKm == 3.0
        and cfg.tipMin == 70.0 and cfg.tipMax == 110.0 and cfg.waitPerSec == 0.3
        and cfg.pickupRadiusM == 8.0 and cfg.arriveRadiusM == 15.0
        and cfg.pickupTimeoutSec == 180 and cfg.nextOrderDelayMs == 3000
        and type(cfg.addressPools) == 'table' and #cfg.addressPools == 5
        and cfg.pickupSamples == 5 and cfg.destSamples == 3,
    ('base=%s perKm=%s tip=%s-%s wait=%s pickup=%s arrive=%s timeout=%s next=%s'):format(
        tostring(cfg.baseFare), tostring(cfg.perKm), tostring(cfg.tipMin), tostring(cfg.tipMax),
        tostring(cfg.waitPerSec), tostring(cfg.pickupRadiusM), tostring(cfg.arriveRadiusM),
        tostring(cfg.pickupTimeoutSec), tostring(cfg.nextOrderDelayMs)))

lib.check(results, 'NPC_PICKUP_7M_STOPPED_ACCEPTED',
    TaxiTrip.CanStartNpcPickup(7.0, 0.0) == true, '7 m / 0 m/s 应通过')
lib.check(results, 'NPC_PICKUP_9M_STOPPED_REJECTED',
    TaxiTrip.CanStartNpcPickup(9.0, 0.0) == false, '9 m 应拒绝')
lib.check(results, 'NPC_PICKUP_7M_MOVING_3MPS_REJECTED',
    TaxiTrip.CanStartNpcPickup(7.0, 3.0) == false, '3 m/s 未停稳应拒绝')
lib.check(results, 'NPC_ARRIVE_14M_STOPPED_ACCEPTED',
    TaxiTrip.CanFinishNpcFare(14.0, 0.0) == true, '14 m / 0 m/s 应完成')
lib.check(results, 'NPC_ARRIVE_16M_STOPPED_REJECTED',
    TaxiTrip.CanFinishNpcFare(16.0, 0.0) == false, '16 m 应拒绝')

-- ── 2. 6 行账单 ─────────────────────────────────────────────────────
local fare = TaxiTrip.ComputeNpcFare(3600.0, 0.0)
local rowIds, rowSum = {}, 0
for index, row in ipairs(fare.rows or {}) do
    rowIds[index] = row.id
    rowSum = rowSum + row.amount
end
lib.check(results, 'NPC_FARE_SIX_ROWS',
    #(fare.rows or {}) == 6 and table.concat(rowIds, ',') == 'base,distance,wait,tip,commission,tax',
    ('rows=%d ids=%s'):format(#(fare.rows or {}), table.concat(rowIds, ',')))
lib.check(results, 'NPC_FARE_ROWS_SUM_TO_NET',
    math.abs(rowSum - fare.net) < 0.011,
    ('sum=%.2f net=%.2f'):format(rowSum, fare.net))
lib.check(results, 'NPC_FARE_CENTS_CONSERVED',
    fare.driverCents + fare.cityCents == fare.totalCents
        and math.abs(fare.total - (fare.metered + fare.tip)) < 0.011,
    ('driver=%d city=%d total=%d gross=%.2f metered=%.2f tip=%.2f'):format(
        fare.driverCents, fare.cityCents, fare.totalCents, fare.total, fare.metered, fare.tip))

local fareWait = TaxiTrip.ComputeNpcFare(3600.0, 120.0)
lib.check(results, 'NPC_FARE_WAIT_60S_FREE_THEN_03',
    fareWait.wait == 18.0, ('wait=%s'):format(tostring(fareWait.wait)))

-- 供 Python 用 quest_econ 口径算 $/h：3600 m 是「6 分钟一单」的代表行程。
lib.check(results, 'NPC_FARE_3600M', true,
    ('net=%.2f gross=%.2f tip=%.2f commission=%.2f'):format(
        fare.net, fare.total, fare.tip, fare.commission))
local fare4km = TaxiTrip.ComputeNpcFare(4000.0, 0.0)
lib.check(results, 'NPC_FARE_4000M', true,
    ('net=%.2f gross=%.2f tip=%.2f commission=%.2f'):format(
        fare4km.net, fare4km.total, fare4km.tip, fare4km.commission))

-- ── 3. 订单生命周期 ─────────────────────────────────────────────────
math.randomseed(20261205)
local started = os.date('%Y-%m-%d %H:%M:%S')
state.players[2] = makePlayer(2, 'cid-test50064', { name = 'taxi', onduty = true }, 0)
state.peds[2] = 102
state.coords[102] = vec3(902.8, -163.3, 74.0)
state.vehicles[102] = 500
state.coords[500] = vec3(902.8, -163.3, 74.0)
state.speeds[500] = 0.0
state.activeQuests['cid-test50064'] = {
    { quest_id = 'taxi_shift', current_step = 'step_serve_trips', started_at = started },
}

local cashBefore = state.players[2].money.cash
local okStart = TaxiTrip.StartNpcShift('cid-test50064')
local order = TaxiTrip.GetNpcOrderForDriver('cid-test50064')
lib.check(results, 'NPC_SHIFT_STARTS_AND_ASSIGNS',
    okStart == true and order ~= nil and order.state == 'assigned',
    ('start=%s order=%s state=%s'):format(tostring(okStart), tostring(order and order.id),
        tostring(order and order.state)))

if order then
    local pickupDistance = dist(order.pickup, state.coords[500])
    local destDistance = dist(order.destination, order.pickup)
    lib.check(results, 'NPC_PICKUP_100_300M',
        pickupDistance >= 100.0 and pickupDistance <= 300.0,
        ('pickup=%.1fm'):format(pickupDistance))
    lib.check(results, 'NPC_DEST_1500_6000M',
        destDistance >= 1500.0 and destDistance <= 6000.0,
        ('dest=%.1fm'):format(destDistance))
    lib.check(results, 'NPC_PICKUP_ADDRESS_LABEL',
        order.pickupLabel == '测试上车点A' or order.pickupLabel == '测试上车点B',
        ('label=%s'):format(tostring(order.pickupLabel)))
    lib.check(results, 'NPC_DEST_ADDRESS_LABEL',
        type(order.destinationLabel) == 'string'
            and order.destinationLabel:sub(1, #'测试目的地') == '测试目的地',
        ('label=%s'):format(tostring(order.destinationLabel)))

    local assignedHud = nil
    for _, event in ipairs(state.clientEvents) do
        if event.name == 'taxi:client:state' and type(event.payload) == 'table'
            and event.payload.phase == 'assigned' then
            assignedHud = event.payload
        end
    end
    lib.check(results, 'NPC_HUD_PICKUP_LABEL',
        assignedHud ~= nil and tostring(assignedHud.detail):find(order.pickupLabel, 1, true) ~= nil,
        ('detail=%s'):format(tostring(assignedHud and assignedHud.detail)))
    -- #549：接客半径由服务端随 assigned 推送，客户端不另抄一份 8 m。
    lib.check(results, 'NPC_HUD_PICKUP_RADIUS',
        assignedHud ~= nil
            and assignedHud.pickup_radius_m == TaxiTrip.Config.npc.pickupRadiusM
            and assignedHud.pickup_radius_m == 8.0,
        ('radius=%s config=%s'):format(
            tostring(assignedHud and assignedHud.pickup_radius_m),
            tostring(TaxiTrip.Config.npc.pickupRadiusM)))

    local okSecond, codeSecond = TaxiTrip.GenerateNpcOrder('cid-test50064')
    lib.check(results, 'NPC_SINGLE_ACTIVE_ORDER',
        okSecond == false and codeSecond == 'order_active',
        ('second=%s code=%s'):format(tostring(okSecond), tostring(codeSecond)))

    -- 7 m / 停稳 + 车里坐着 NPC 乘客 → on_trip（#531 计费门闩）。
    state.coords[500] = vec3(order.pickup.x + 7.0, order.pickup.y, order.pickup.z)
    state.speeds[500] = 0.0
    state.seats[500] = { [1] = 9001 }
    TaxiTrip.TickNpcOrder(order.id)
    lib.check(results, 'NPC_PICKUP_7M_STOPPED_STARTS_TRIP',
        order.state == 'on_trip', ('state=%s'):format(tostring(order.state)))

    -- 沿直线每段 ≤ 40 m 开到目的地（40 m/s 的隐含速度低于 80 m/s 瞬移阈值）。
    local function driveTo(dest, speed)
        local from = state.coords[500]
        local dx, dy, dz = dest.x - from.x, dest.y - from.y, dest.z - from.z
        local total = math.sqrt(dx * dx + dy * dy + dz * dz)
        local steps = math.max(1, math.ceil(total / 40.0))
        for index = 1, steps do
            local ratio = index / steps
            state.coords[500] = vec3(from.x + dx * ratio, from.y + dy * ratio, from.z + dz * ratio)
            state.speeds[500] = speed
            TaxiTrip.TickNpcOrder(order.id)
            if order.state ~= 'on_trip' then break end
        end
    end
    local timersBeforeComplete = #state.timers
    driveTo(order.destination, 10.0)
    state.coords[500] = vec3(order.destination.x, order.destination.y, order.destination.z)
    state.speeds[500] = 0.0
    TaxiTrip.TickNpcOrder(order.id)

    local nextOrderTimer = false
    for index = timersBeforeComplete + 1, #state.timers do
        if state.timers[index].ms == TaxiTrip.Config.npc.nextOrderDelayMs then nextOrderTimer = true end
    end
    lib.check(results, 'NPC_NEXT_ORDER_TIMER_3S', nextOrderTimer,
        ('timers=%d next=%s'):format(#state.timers, tostring(TaxiTrip.Config.npc.nextOrderDelayMs)))

    local receipt = order.receipt
    lib.check(results, 'NPC_COMPLETE_STATE', order.state == 'completed',
        ('state=%s distance=%.1f'):format(tostring(order.state), order.distanceM or 0))
    lib.check(results, 'NPC_COMPLETE_RECEIPT',
        type(receipt) == 'table' and #(receipt.rows or {}) == 6 and (receipt.net or 0) > 0,
        ('rows=%d net=%s'):format(#((receipt or {}).rows or {}), tostring(receipt and receipt.net)))
    lib.check(results, 'NPC_DRIVER_PAID_NET_CASH',
        state.players[2].money.cash == cashBefore + ((receipt and receipt.net) or 0),
        ('cash=%.2f net=%.2f'):format(state.players[2].money.cash, (receipt and receipt.net) or 0))
    lib.check(results, 'NPC_CITY_GOT_COMMISSION',
        #state.city == 1 and math.abs(state.city[1].amount - ((receipt and receipt.commission) or -1)) < 0.011,
        ('city=%d amount=%s commission=%s'):format(#state.city,
            tostring(state.city[1] and state.city[1].amount), tostring(receipt and receipt.commission)))
    lib.check(results, 'NPC_REP_AWARDED',
        (state.players[2].rep.taxi or 0) > 0,
        ('rep=%s'):format(tostring(state.players[2].rep.taxi)))
    lib.check(results, 'NPC_SETTLE_ISSUED',
        #state.settled == 1 and state.settled[1].citizenid == 'cid-test50064',
        ('settled=%d'):format(#state.settled))
    lib.check(results, 'NPC_ORDER_RELEASED',
        TaxiTrip.GetNpcOrderForDriver('cid-test50064') == nil, '完成后必须释放司机')
    local progress = state.customEvents[#state.customEvents]
    lib.check(results, 'NPC_PROGRESS_EVENT',
        progress ~= nil and progress.name == 'taxi_trip_completed'
            and progress.data and progress.data.kind == 'ride',
        ('event=%s kind=%s'):format(tostring(progress and progress.name),
            tostring(progress and progress.data and progress.data.kind)))

    -- 日志：完整一单 4 个事件（派单 / 接客+计费 / 到达 / 结算）。
    -- #551：结算行超过 160 字符会折成第二行，两行都以 [taxi] 结算 开头。
    local completeLogs = taxiLogs()
    local dispatchLog, pickupLog, arriveLog = nil, nil, nil
    local settleLines, otherLines = {}, {}
    for _, line in ipairs(completeLogs) do
        if line:find('派单', 1, true) then dispatchLog = line
        elseif line:find('接客', 1, true) then pickupLog = line
        elseif line:find('到达', 1, true) then arriveLog = line
        elseif line:find('结算', 1, true) then settleLines[#settleLines + 1] = line
        else otherLines[#otherLines + 1] = line end
    end
    local settleLog = table.concat(settleLines, ' ')
    lib.check(results, 'NPC_LOG_COMPLETE_4_EVENTS',
        dispatchLog ~= nil and pickupLog ~= nil and arriveLog ~= nil
            and #settleLines >= 1 and #otherLines == 0
            and #completeLogs == 3 + #settleLines,
        ('events=%d lines=%d settleLines=%d: %s'):format(
            3 + #settleLines, #completeLogs, #settleLines,
            table.concat(completeLogs, ' | ')))
    lib.check(results, 'NPC_SETTLEMENT_LOG_WITHIN_160',
        #settleLines >= 1 and (function()
            for _, line in ipairs(settleLines) do
                if #line > 160 then return false end
                if line:find('[taxi] 结算', 1, true) ~= 1 then return false end
            end
            return true
        end)(),
        ('lines=%d: %s'):format(#settleLines, table.concat(settleLines, ' | ')))
    lib.check(results, 'NPC_LOG_FIELDS',
        dispatchLog ~= nil and pickupLog ~= nil and arriveLog ~= nil and settleLog ~= nil
            and dispatchLog:find('mode=npc', 1, true) ~= nil
            and dispatchLog:find('cid=**0064', 1, true) ~= nil
            and dispatchLog:find('上车点=', 1, true) ~= nil
            and dispatchLog:find('目的=', 1, true) ~= nil
            and (dispatchLog:find('上车点=测试上车点A', 1, true) ~= nil
                or dispatchLog:find('上车点=测试上车点B', 1, true) ~= nil)
            and dispatchLog:find('目的=测试目的地', 1, true) ~= nil
            and dispatchLog:find('距离=', 1, true) ~= nil
            and pickupLog:find('上车点距=', 1, true) ~= nil
            and pickupLog:find('速度=', 1, true) ~= nil
            and pickupLog:find('计费开始', 1, true) ~= nil
            and arriveLog:find('目的距=', 1, true) ~= nil
            and arriveLog:find('里程=', 1, true) ~= nil
            and arriveLog:find('用时=', 1, true) ~= nil
            and settleLog:find('起步=$', 1, true) ~= nil
            and settleLog:find('里程=$', 1, true) ~= nil
            and settleLog:find('等待=$', 1, true) ~= nil
            and settleLog:find('小费=$', 1, true) ~= nil
            and settleLog:find('抽成=$', 1, true) ~= nil
            and settleLog:find('净=$', 1, true) ~= nil
            and settleLog:find('市政=$', 1, true) ~= nil,
        table.concat(completeLogs, ' | '))
    -- #534 第 4 条：接客后（traffic）的等待才计费；结算行同时要能看出绕路系数。
    lib.check(results, 'NPC_WAIT_SOURCE_TRAFFIC_LOG',
        pickupLog ~= nil and pickupLog:find('等待来源=traffic', 1, true) ~= nil
            and settleLog ~= nil and settleLog:find('等待来源=traffic', 1, true) ~= nil
            and settleLog:find('绕路系数=', 1, true) ~= nil,
        ('pickup=%s settle=%s'):format(tostring(pickupLog), tostring(settleLog)))
    -- #551：账单 6 行 + 扣减行与结算日志字段一一对应（改字段名必须红）。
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
    local function rounded(value)
        return math.floor((tonumber(value) or 0) + 0.5)
    end
    local function byId(id)
        for _, row in ipairs(receipt.rows or {}) do
            if row.id == id then return row end
        end
        return nil
    end
    local function sameLogMoney(field, rowId)
        local logged = logMoney(settleLog, field)
        local row = byId(rowId)
        -- 账单行有正负号（in 正 / out 负），日志字段是金额绝对值。
        local expected = row and rounded(math.abs(row.amount)) or nil
        if logged == nil or expected == nil then return logged == nil and expected == nil end
        return rounded(logged) == expected
    end
    local function sameDeduction(field, rowId)
        local logged = logMoney(settleLog, field)
        local row = byId(rowId)
        local expected = row and rounded(math.abs(row.amount)) or nil
        if expected == nil then return logged == nil end
        return logged ~= nil and rounded(logged) == expected
    end
    local context = receipt.context or {}
    local expectedRatio = 'none'
    if tonumber(context.reference_m) and context.reference_m > 0 then
        expectedRatio = ('%.2f'):format((tonumber(context.distance_m) or 0) / context.reference_m)
    end
    lib.check(results, 'NPC_SETTLEMENT_FIELDS_MAP_TO_RECEIPT',
        sameLogMoney('起步', 'base')
            and sameLogMoney('里程', 'distance')
            and sameLogMoney('等待', 'wait')
            and sameLogMoney('小费', 'tip')
            and sameLogMoney('抽成', 'commission')
            and sameDeduction('超时扣减', 'time_deduction')
            and sameDeduction('绕路扣减', 'detour_deduction')
            and (logField(settleLog, '准时奖励') == 'true') == (context.tip_bonus == 'early')
            and logField(settleLog, '计费里程') == ('%.0f'):format(tonumber(context.billable_m) or -1)
            and rounded(logField(settleLog, '实际里程')) == rounded(context.distance_m)
            and logField(settleLog, '绕路系数') == expectedRatio,
        ('settle=%s | rows=%d billable=%s distance=%s ref=%s'):format(
            settleLog, #(receipt.rows or {}), tostring(context.billable_m),
            tostring(context.distance_m), tostring(context.reference_m)))
    lib.check(results, 'NPC_LOG_NO_FULL_CID',
        not table.concat(completeLogs, ' '):find('cid-test50064', 1, true),
        '日志里出现了完整测试 cid')

    -- 上一单结束 → 可以派下一单。
    local okNext, nextOrder = TaxiTrip.GenerateNpcOrder('cid-test50064')
    lib.check(results, 'NPC_NEXT_ORDER_AFTER_COMPLETE',
        okNext == true and nextOrder ~= nil and nextOrder.id ~= order.id,
        ('next=%s'):format(tostring(nextOrder and nextOrder.id)))

    if nextOrder then
        -- #531 反例①：车停稳但离上车点 12 m（> 8 m）→ 不开始计费，日志有原因。
        state.coords[500] = vec3(nextOrder.pickup.x + 12.0, nextOrder.pickup.y, nextOrder.pickup.z)
        state.speeds[500] = 0.0
        state.seats[500] = { [1] = 9001 }   -- 就算有乘客，距离不够也不能开始
        local logsBeforeFar = #taxiLogs()
        TaxiTrip.TickNpcOrder(nextOrder.id)
        local farLogs = {}
        local afterFar = taxiLogs()
        for index = logsBeforeFar + 1, #afterFar do farLogs[#farLogs + 1] = afterFar[index] end
        lib.check(results, 'NPC_PICKUP_TOO_FAR_NOT_BILLED',
            nextOrder.state == 'assigned', ('state=%s'):format(tostring(nextOrder.state)))
        lib.check(results, 'NPC_PICKUP_TOO_FAR_LOG',
            #farLogs == 1 and farLogs[1]:find('原因=too_far', 1, true) ~= nil
                and farLogs[1]:find('等待来源=too_far', 1, true) ~= nil,
            ('lines=%d: %s'):format(#farLogs, table.concat(farLogs, ' | ')))

        -- #531 反例②：停稳在 8 m 内，但车里没有非玩家乘客 → 仍不计费。
        state.coords[500] = vec3(nextOrder.pickup.x + 7.0, nextOrder.pickup.y, nextOrder.pickup.z)
        state.speeds[500] = 0.0
        state.seats[500] = nil
        local logsBeforeGate = #taxiLogs()
        TaxiTrip.TickNpcOrder(nextOrder.id)
        local gateLogs = {}
        local afterGate = taxiLogs()
        for index = logsBeforeGate + 1, #afterGate do gateLogs[#gateLogs + 1] = afterGate[index] end
        lib.check(results, 'NPC_PICKUP_NO_PASSENGER_NOT_BILLED',
            nextOrder.state == 'assigned', ('state=%s'):format(tostring(nextOrder.state)))
        lib.check(results, 'NPC_PICKUP_NO_PASSENGER_LOG',
            #gateLogs == 1 and gateLogs[1]:find('原因=no_npc_passenger', 1, true) ~= nil
                and gateLogs[1]:find('等待来源=boarding', 1, true) ~= nil,
            ('lines=%d: %s'):format(#gateLogs, table.concat(gateLogs, ' | ')))

        -- 反向：车里坐上 NPC 乘客 → 同一次校验开始计费。
        state.seats[500] = { [1] = 9001 }
        TaxiTrip.TickNpcOrder(nextOrder.id)
        lib.check(results, 'NPC_PICKUP_WITH_PASSENGER_STARTS',
            nextOrder.state == 'on_trip', ('state=%s'):format(tostring(nextOrder.state)))

        -- 收掉这单（司机取消，不收费），再派一单做超时/放弃测试。
        TaxiTrip.Cancel(2, nextOrder.id)
        local okTimeoutOrder, timeoutOrder = TaxiTrip.GenerateNpcOrder('cid-test50064')
        lib.check(results, 'NPC_GATE_ORDER_CANCELLED_NO_PAY',
            nextOrder.state == 'cancelled' and okTimeoutOrder == true and timeoutOrder ~= nil,
            ('state=%s next=%s'):format(tostring(nextOrder.state),
                tostring(okTimeoutOrder and timeoutOrder and timeoutOrder.id)))

        if timeoutOrder then
            -- 超时：3 分钟未到接客点 → cancelled，不扣钱，rep −5，不出账单。
            timeoutOrder.createdAt = os.time() - (TaxiTrip.Config.npc.pickupTimeoutSec + 1)
            state.coords[500] = vec3(0.0, 0.0, 0.0)
            state.speeds[500] = 0.0
            local cashAtTimeout = state.players[2].money.cash
            local repAtTimeout = state.players[2].rep.taxi or 0
            local settledAtTimeout = #state.settled
            local logsBeforeTimeout = #taxiLogs()
            TaxiTrip.TickNpcOrder(timeoutOrder.id)
            local logsAfterTimeout = taxiLogs()
            local newTimeoutLogs = {}
            for index = logsBeforeTimeout + 1, #logsAfterTimeout do
                newTimeoutLogs[#newTimeoutLogs + 1] = logsAfterTimeout[index]
            end
            lib.check(results, 'NPC_LOG_TIMEOUT_ONE_LINE', #newTimeoutLogs == 1,
                ('new=%d: %s'):format(#newTimeoutLogs, table.concat(newTimeoutLogs, ' | ')))
            lib.check(results, 'NPC_LOG_TIMEOUT_REASON',
                #newTimeoutLogs == 1
                    and newTimeoutLogs[1]:find('取消', 1, true) ~= nil
                    and newTimeoutLogs[1]:find('原因=timeout', 1, true) ~= nil,
                newTimeoutLogs[1] or 'missing')
            -- #534 第 4 条：接客前的等待（boarding）不计费，日志要能区分。
            lib.check(results, 'NPC_WAIT_SOURCE_BOARDING_LOG',
                #newTimeoutLogs == 1
                    and newTimeoutLogs[1]:find('等待来源=boarding', 1, true) ~= nil,
                newTimeoutLogs[1] or 'missing')
            lib.check(results, 'NPC_TIMEOUT_CANCELLED',
                timeoutOrder.state == 'cancelled', ('state=%s'):format(tostring(timeoutOrder.state)))
            lib.check(results, 'NPC_TIMEOUT_NO_MONEY',
                state.players[2].money.cash == cashAtTimeout,
                ('cash=%.2f before=%.2f'):format(state.players[2].money.cash, cashAtTimeout))
            lib.check(results, 'NPC_TIMEOUT_REP_MINUS_5',
                (state.players[2].rep.taxi or 0) == repAtTimeout - 5,
                ('rep=%s before=%s'):format(tostring(state.players[2].rep.taxi), tostring(repAtTimeout)))
            lib.check(results, 'NPC_TIMEOUT_NO_RECEIPT',
                #state.settled == settledAtTimeout, ('settled=%d'):format(#state.settled))
            lib.check(results, 'NPC_TIMEOUT_RELEASES_DRIVER',
                TaxiTrip.GetNpcOrderForDriver('cid-test50064') == nil, '超时后必须释放司机')

            local okAfterTimeout, thirdOrder = TaxiTrip.GenerateNpcOrder('cid-test50064')
            lib.check(results, 'NPC_NEXT_ORDER_AFTER_TIMEOUT',
                okAfterTimeout == true and thirdOrder ~= nil,
                ('third=%s'):format(tostring(thirdOrder and thirdOrder.id)))

            if thirdOrder then
                -- 放弃任务（服务端只看到 active quest 消失）：在途 NPC 单必须取消、不付钱。
                -- 否则「放弃任务 → 空车开到目的地」可以拿系统付的钱。
                state.coords[500] = vec3(thirdOrder.pickup.x, thirdOrder.pickup.y, thirdOrder.pickup.z)
                state.speeds[500] = 0.0
                TaxiTrip.TickNpcOrder(thirdOrder.id)
                state.activeQuests['cid-test50064'] = {}
                local cashAtAbandon = state.players[2].money.cash
                state.coords[500] = vec3(thirdOrder.destination.x, thirdOrder.destination.y,
                    thirdOrder.destination.z)
                state.speeds[500] = 0.0
                TaxiTrip.TickNpcOrder(thirdOrder.id)
                lib.check(results, 'NPC_ABANDON_CANCELS_NO_PAY',
                    thirdOrder.state == 'cancelled' and state.players[2].money.cash == cashAtAbandon,
                    ('state=%s cash=%.2f before=%.2f'):format(tostring(thirdOrder.state),
                        state.players[2].money.cash, cashAtAbandon))
            end
        end
    end
end

-- ── 4. Reset 必须清掉 NPC 内存态（资源重启/测试隔离） ───────────────
TaxiTrip.Reset()
lib.check(results, 'NPC_RESET_CLEARS_ORDERS',
    TaxiTrip.GetNpcOrderForDriver('cid-test50064') == nil and #state.settled >= 1,
    'Reset 后不应留下司机订单')

lib.emit(results)
