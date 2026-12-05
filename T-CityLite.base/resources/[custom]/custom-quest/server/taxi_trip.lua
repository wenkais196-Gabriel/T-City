-- server/taxi_trip.lua — 玩家乘客出租车行程（S4 / #480）
--
-- 一句话：乘客是另一个在线玩家；里程由服务端按坐标采样，钱按 6 行账单结算。
--
-- 为什么不用 NPC 乘客（#479）：玩家乘客才是 RP 价值，而且不需要「服务端能否看到
-- 客户端落座 NPC」那条取证。本期不依赖 X 片。
--
-- 状态机（非法迁移一律拒绝）：
--   requested → accepted → arrived → on_trip → completed | cancelled
--   * requested：已向在班 + 空闲的 taxi 司机**单播**派单；60 s 无人接自动取消；
--   * accepted：司机已接单，服务端每 2 s 看一次距离，进入 15 m 即 arrived；
--   * arrived：乘客上车（服务端读 GetVehiclePedIsIn，不信客户端）即 on_trip；
--   * on_trip：每 5 s 采样一次**司机车辆**坐标；乘客下车即 completed。
--   * 乘客中途取消：司机只拿起步价（issue #480 的风险成本口径）。
--
-- 里程判据（全部服务端算）：
--   相邻采样点距离 > 50 m → 视为瞬移，整段不计；
--   车辆速度 < 2 m/s → 堵车/停车，整段不计（同时累计等待时间）。
--
-- 计费常量集中在 TaxiTrip.Config，改值只改这一处。
-- 钱：乘客/司机只走 Player.Functions.*；市政抽成走 qb-core 的 CityTreasuryDeposit
-- （复用既有市政账户入账/审计，不新写 SQL）。

TaxiTrip = TaxiTrip or {}

local SHIFT_QUEST_ID = 'taxi_shift'
local SHIFT_SERVE_STEP = 'step_serve_trips'
local TAXI_JOB = 'taxi'
local SETTLE_QUEST_ID = 'taxi_shift'

TaxiTrip.Config = {
    -- 计费
    baseFare = 12.0,             -- 起步价（含首 500 m）
    baseDistanceM = 500.0,       -- 起步价覆盖的里程
    perKm = 1.8,                 -- 超出 500 m 的部分：$1.8/km
    freeWaitSec = 60,            -- 前 60 s 静止不收等待费
    waitPerSec = 0.3,            -- 超过 60 s 后 $0.3/s
    commissionRate = 0.15,       -- 平台抽成 15%（进市政）

    -- 采样
    sampleIntervalMs = 5000,     -- on_trip 采样间隔
    teleportDistanceM = 50.0,    -- 相邻两点超过 50 m = 瞬移，不计
    minSpeedMps = 2.0,           -- 低于 2 m/s = 堵车/停车，该段不计
    arriveRadiusM = 15.0,        -- 司机离乘客 15 m 内算到达接客点
    offerTimeoutMs = 60000,      -- 60 s 无人接单 → 自动取消
    requestCooldownSec = 5,      -- 同一乘客两次叫车的最小间隔

    -- 班次（模板 conditions.max_minutes 优先；这里是模板缺失时的兜底）
    maxShiftMinutes = 20,        -- 与热狗班次同口径：到点后不再派新单
}

local STATES = {
    requested = { accepted = true, cancelled = true },
    accepted = { arrived = true, cancelled = true },
    arrived = { on_trip = true, cancelled = true },
    on_trip = { completed = true, cancelled = true },
    completed = {},
    cancelled = {},
}

--- 服务端内部态（内存；资源重启即清）
local Trips = {}            -- tripId → trip
local ByPassenger = {}      -- citizenid → tripId
local ByDriver = {}         -- citizenid → tripId
local LastRequestAt = {}    -- citizenid → os.time()
local ShiftStarted = {}     -- citizenid → os.time()（没有 DB started_at 时的兜底）
local ShiftExpiredNotified = {}  -- citizenid → true（到点只 FailQuest 一次）
local TripSeq = 0

--- 金额一律按「分」取整，避免 0.1 + 0.2 这类二进制误差进入账单。
local function money(value)
    local num = tonumber(value)
    if not num or num ~= num then return 0 end
    if num < 0 then num = 0 end
    return math.floor(num * 100 + 0.5) / 100
end

local function copyTable(source)
    local out = {}
    for key, value in pairs(source or {}) do out[key] = value end
    return out
end

local function copyReceipt(receipt)
    local out = copyTable(receipt)
    if type(receipt.rows) == 'table' then
        out.rows = {}
        for index, row in ipairs(receipt.rows) do out.rows[index] = copyTable(row) end
    end
    if type(receipt.context) == 'table' then out.context = copyTable(receipt.context) end
    return out
end

local function moneyText(value)
    local num = tonumber(value) or 0
    if type(QuestMoney) == 'function' then
        local ok, text = pcall(QuestMoney, num)
        if ok and text ~= nil then return tostring(text) end
    end
    return ('%.2f'):format(num)
end

local function getPlayer(source, citizenid)
    if source then
        local ok, Player = pcall(function() return exports['qb-core']:GetPlayer(source) end)
        if ok and Player then return Player end
    end
    if citizenid then
        local ok, Player = pcall(function() return exports['qb-core']:GetPlayerByCitizenId(citizenid) end)
        if ok and Player then return Player end
    end
    return nil
end

--- 调 Player.Functions.*。本 build 的 Functions 是可调用表，所以只判 nil + pcall，
--- 不用 `type(x.Functions.Y) == 'function'`（那会把可调用表判成不存在，见 #444/#455）。
local function callPlayer(Player, method, ...)
    if type(Player) ~= 'table' or Player.Functions == nil then return false, 'no_player' end
    local ok, result = pcall(Player.Functions[method], ...)
    if not ok then return false, tostring(result) end
    return result == true, result
end

--- 市政入账：复用 qb-core 的市政账户服务（city_treasury + 审计 + 幂等 ref）。
--- 不用 qb-banking 直接写余额，否则 city_treasury_audit 会漏掉这一笔。
local function depositCity(amount, ref)
    if not amount or amount <= 0 then return true end
    local ok, dispatched = pcall(function()
        return exports['qb-core']:CityTreasuryDeposit(amount, 'taxi_commission', ref, function(okDeposit, err)
            if not okDeposit then
                print(('[taxi-trip] ⚠️ 市政抽成入账失败 ref=%s amount=%s err=%s'):format(
                    tostring(ref), tostring(amount), tostring(err)))
            end
        end)
    end)
    if not ok or dispatched == false then
        print(('[taxi-trip] ⚠️ 市政抽成未能提交 ref=%s amount=%s'):format(tostring(ref), tostring(amount)))
        return false
    end
    return true
end

-- ==============================================================
-- 纯函数：计费 / 采样 / 状态机（测试直接喂数字）
-- ==============================================================

--- 车费（纯计算）：起步价含首 500 m，超出部分按 km 计；等待只收超过 60 s 的部分。
---@param distanceM number
---@param waitSec number
---@return table { base, distance, wait, total, distanceM, waitSec }
function TaxiTrip.ComputeFare(distanceM, waitSec)
    local cfg = TaxiTrip.Config
    local dist = math.max(0, tonumber(distanceM) or 0)
    local wait = math.max(0, tonumber(waitSec) or 0)
    local billable = math.max(0, dist - cfg.baseDistanceM)
    local base = money(cfg.baseFare)
    local distanceFare = money(billable / 1000 * cfg.perKm)
    local waitFare = money(math.max(0, wait - cfg.freeWaitSec) * cfg.waitPerSec)
    return {
        base = base,
        distance = distanceFare,
        wait = waitFare,
        total = money(base + distanceFare + waitFare),
        distanceM = dist,
        waitSec = wait,
    }
end

--- 分账（纯计算）：司机拿 85%，市政拿余数（整数分位不丢钱）。
--- 用「总分的 85% 向下取整」而不是先算浮点金额，保证 driverCents + cityCents == totalCents。
---@param total number
---@return table
function TaxiTrip.SplitFare(total)
    local cents = math.floor((tonumber(total) or 0) * 100 + 0.5)
    if cents < 0 then cents = 0 end
    local driverCents = math.floor(cents * 85 / 100)
    local cityCents = cents - driverCents
    return {
        totalCents = cents,
        driverCents = driverCents,
        cityCents = cityCents,
        total = cents / 100,
        driver = driverCents / 100,
        city = cityCents / 100,
    }
end

--- 采样一段：先判瞬移（> 50 m 整段丢弃），再判速度（< 2 m/s 不计里程、计入等待）。
--- 返回 'teleport' / 'idle' / 'counted'，方便调用方与测试直接断言。
---@param trip table
---@param sample table { distanceM, speedMps, deltaSec }
---@return string reason
function TaxiTrip.Accumulate(trip, sample)
    if type(trip) ~= 'table' then return 'no_trip' end
    sample = type(sample) == 'table' and sample or {}
    local cfg = TaxiTrip.Config
    local distance = tonumber(sample.distanceM) or 0
    local speed = tonumber(sample.speedMps) or 0
    local delta = tonumber(sample.deltaSec) or (cfg.sampleIntervalMs / 1000)
    if delta < 0 then delta = 0 end

    -- 瞬移判定必须是第一条：先判速度的话，200 m 的跳跃在瞬移瞬间速度也可能 < 2 m/s。
    if distance > cfg.teleportDistanceM then return 'teleport' end
    if speed < cfg.minSpeedMps then
        trip.waitSec = (trip.waitSec or 0) + delta
        return 'idle'
    end
    trip.distanceM = (trip.distanceM or 0) + distance
    return 'counted'
end

--- 状态迁移（纯函数）：非法迁移返回 (false, code)，不改 trip。
---@param trip table
---@param to string
---@return boolean ok
---@return string|nil code
function TaxiTrip.Transition(trip, to)
    if type(trip) ~= 'table' then return false, 'no_trip' end
    local from = trip.state
    local allowed = STATES[from]
    if not allowed or not allowed[to] then
        return false, ('illegal_transition:%s->%s'):format(tostring(from), tostring(to))
    end
    trip.state = to
    return true, nil
end

-- ==============================================================
-- 班次判定
-- ==============================================================

local function parseStartedAt(text)
    if type(text) ~= 'string' then return nil end
    local year, month, day, hour, minute, second =
        text:match('^(%d+)%-(%d+)%-(%d+) (%d+):(%d+):(%d+)$')
    if not year then return nil end
    return os.time({
        year = tonumber(year), month = tonumber(month), day = tonumber(day),
        hour = tonumber(hour), min = tonumber(minute), sec = tonumber(second),
    })
end

--- 班次上限优先读模板（改配置只改一处）；模板缺失时回落到 Config。
local function maxShiftMinutes()
    if type(QuestRegistry) == 'table' and type(QuestRegistry.GetTemplate) == 'function' then
        local template = QuestRegistry.GetTemplate(SHIFT_QUEST_ID)
        local configured = template and template.conditions and tonumber(template.conditions.max_minutes)
        if configured and configured > 0 then return configured end
    end
    return TaxiTrip.Config.maxShiftMinutes
end

local function activeQuestsFor(citizenid)
    -- 先读缓存：手机刷新/接单/推进都会更新它，避免每次派单都打一条同步 SQL。
    if type(QuestCache) == 'table' and type(QuestCache.GetActiveQuests) == 'function' then
        local cached = QuestCache.GetActiveQuests(citizenid)
        if type(cached) == 'table' and #cached > 0 then return cached end
    end
    -- QuestManager.GetActiveQuests 收的是 source；这里只有 citizenid，必须走 DB 的同步读。
    if type(QuestDB) == 'table' and type(QuestDB.GetActiveQuestsSync) == 'function' then
        return QuestDB.GetActiveQuestsSync(citizenid) or {}
    end
    return {}
end

--- 这个玩家现在是不是「在班」taxi 司机：
--- ① 职业是 taxi 且在勤；② taxi_shift 进行中且停在接单步骤；③ 未超过 max_minutes。
---@param source number
---@return boolean
---@return string|nil reason
function TaxiTrip.IsDriverOnShift(source)
    local Player = getPlayer(source)
    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end
    local job = Player.PlayerData.job
    if type(job) ~= 'table' or job.name ~= TAXI_JOB or job.onduty ~= true then
        return false, 'not_taxi'
    end
    local citizenid = Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'no_citizenid' end

    for _, quest in ipairs(activeQuestsFor(citizenid)) do
        if type(quest) == 'table'
            and quest.quest_id == SHIFT_QUEST_ID
            and quest.current_step == SHIFT_SERVE_STEP then
            local started = parseStartedAt(quest.started_at)
            if not started then
                started = ShiftStarted[citizenid]
                if not started then
                    started = os.time()
                    ShiftStarted[citizenid] = started
                end
            end
            if os.time() - started > maxShiftMinutes() * 60 then
                -- 到点必须给玩家一条可恢复的路径：否则卡在 step_serve_trips 既接不到单、
                -- 也推进不了任务（软锁）。只 FailQuest 一次，玩家回出租车行重新接班。
                if not ShiftExpiredNotified[citizenid] then
                    ShiftExpiredNotified[citizenid] = true
                    local source = Player.PlayerData.source
                    if source and type(QuestManager) == 'table'
                        and type(QuestManager.FailQuest) == 'function' then
                        pcall(QuestManager.FailQuest, source, SHIFT_QUEST_ID, 'shift_timeout')
                    end
                end
                return false, 'shift_expired'
            end
            -- 资源重启会清空 QuestCache 的事件索引；在班司机第一次被查到时就重建，
            -- 否则「完成一趟 → 班次进度 +1」这条链在重启后静默断掉。
            if type(QuestCache) == 'table' and type(QuestCache.IndexEvent) == 'function' then
                QuestCache.IndexEvent(citizenid, SHIFT_QUEST_ID, SHIFT_SERVE_STEP, 'taxi_trip_completed')
            end
            ShiftExpiredNotified[citizenid] = nil
            return true, nil
        end
    end
    return false, 'off_shift'
end

-- ==============================================================
-- 通知（服务端 → 客户端一律单播）
-- ==============================================================

local function sendState(source, payload)
    if not source or source <= 0 then return end
    TriggerClientEvent('taxi:client:state', source, payload)
end

local function distanceBetween(sourceA, sourceB)
    local pedA = GetPlayerPed(sourceA)
    local pedB = GetPlayerPed(sourceB)
    if not pedA or pedA == 0 or not pedB or pedB == 0 then return 0 end
    local coordsA = GetEntityCoords(pedA)
    local coordsB = GetEntityCoords(pedB)
    if not coordsA or not coordsB then return 0 end
    return #(vector3(coordsA.x, coordsA.y, coordsA.z) - vector3(coordsB.x, coordsB.y, coordsB.z))
end

local PHASE_TEXT = {
    requested = '正在为你寻找司机…',
    accepted = '司机已接单 · 去接客',
    arrived = '司机已到达 · 请上车',
    on_trip = '行程中',
    completed = '行程结束',
    cancelled = '行程已取消',
}

--- 把当前行程状态推给乘客/司机（单播）。车费每 5 s 随采样更新一次。
local function pushState(trip, role)
    if not trip then return end
    local cancelledEarly = trip.receipt and trip.receipt.context
        and trip.receipt.context.cancelled == true
    local phase = trip.state
    if role == 'passenger' then
        local detail = PHASE_TEXT[trip.state] or trip.state
        if trip.state == 'accepted' then
            local distance = distanceBetween(trip.driverSrc or 0, trip.passengerSrc)
            local eta = math.max(1, math.ceil(distance / 15.0 / 60.0))
            detail = ('司机已接单 · 预计 %d 分钟'):format(eta)
        elseif trip.state == 'on_trip' then
            local fare = TaxiTrip.ComputeFare(trip.distanceM, trip.waitSec)
            detail = ('行程中 · $%s'):format(moneyText(fare.total))
        elseif trip.state == 'completed' then
            if cancelledEarly then
                phase = 'cancelled'
                detail = ('行程已取消 · 起步价 $%s'):format(
                    moneyText((trip.receipt and trip.receipt.gross) or 0))
            else
                local net = trip.receipt and trip.receipt.net or 0
                detail = ('已到达 · 本单车费 $%s'):format(
                    moneyText((trip.receipt and trip.receipt.gross) or net))
            end
        end
        sendState(trip.passengerSrc, {
            visible = true,
            role = 'passenger',
            phase = phase,
            title = '出租车 · 乘客',
            detail = detail,
            trip_id = trip.id,
        })
    else
        local detail = PHASE_TEXT[trip.state] or trip.state
        if trip.state == 'on_trip' then
            local fare = TaxiTrip.ComputeFare(trip.distanceM, trip.waitSec)
            detail = ('行程中 · $%s'):format(moneyText(fare.total))
        elseif trip.state == 'completed' then
            if cancelledEarly then
                phase = 'cancelled'
                detail = ('行程已取消 · 净收入 $%s'):format(
                    moneyText((trip.receipt and trip.receipt.net) or 0))
            else
                local net = trip.receipt and trip.receipt.net or 0
                detail = ('行程结束 · 本班净收入 $%s'):format(moneyText(net))
            end
        end
        sendState(trip.driverSrc, {
            visible = true,
            role = 'driver',
            phase = phase,
            title = '出租车 · 司机',
            detail = detail,
            trip_id = trip.id,
        })
    end
end

local function sendOffer(trip, source)
    if not source or source <= 0 then return end
    local distance = distanceBetween(source, trip.passengerSrc)
    TriggerClientEvent('taxi:client:offer', source, {
        visible = true,
        trip_id = trip.id,
        distance_m = math.floor(distance + 0.5),
        passenger_name = GetPlayerName(trip.passengerSrc) or '乘客',
        detail = ('新单 · 距离 %d m'):format(math.floor(distance + 0.5)),
    })
end

-- ==============================================================
-- 采样 / 生命周期（一次性 SetTimeout 链，不新开 while true）
-- ==============================================================

local function scheduleTick(tripId, delayMs)
    if not SetTimeout then return end
    SetTimeout(delayMs or TaxiTrip.Config.sampleIntervalMs, function()
        TaxiTrip.Tick(tripId)
    end)
end

local function readDriverVehicle(trip)
    local ped = GetPlayerPed(trip.driverSrc)
    if not ped or ped == 0 then return nil end
    local vehicle = GetVehiclePedIsIn(ped, false)
    if not vehicle or vehicle == 0 then return nil end
    local okExists, exists = pcall(DoesEntityExist, vehicle)
    if not okExists or exists == false then return nil end
    local coords = GetEntityCoords(vehicle)
    if not coords then return nil end
    local speed = 0
    local okSpeed, value = pcall(GetEntitySpeed, vehicle)
    if okSpeed and type(value) == 'number' then speed = value end
    return vehicle, coords, speed
end

local function passengerInVehicle(trip)
    local passengerPed = GetPlayerPed(trip.passengerSrc)
    local driverPed = GetPlayerPed(trip.driverSrc)
    if not passengerPed or passengerPed == 0 or not driverPed or driverPed == 0 then return false end
    local passengerVehicle = GetVehiclePedIsIn(passengerPed, false)
    local driverVehicle = GetVehiclePedIsIn(driverPed, false)
    if not passengerVehicle or passengerVehicle == 0 then return false end
    if not driverVehicle or driverVehicle == 0 then return false end
    return passengerVehicle == driverVehicle
end

local function finishTrip(trip)
    if not trip then return end
    ByPassenger[trip.passengerCid] = nil
    if trip.driverCid then ByDriver[trip.driverCid] = nil end
    -- 保留终端状态的行程 10 分钟，供重复 complete 回同一张回执；之后释放内存。
    if SetTimeout then
        SetTimeout(10 * 60 * 1000, function() Trips[trip.id] = nil end)
    end
end

--- 结算一笔行程：乘客扣款 → 司机入账 → 市政抽成 → rep。
--- 幂等由 Trip.receipt 保证；重复 complete 不会再碰钱。
local function settleTrip(trip, reason, baseOnly)
    local fare = TaxiTrip.ComputeFare(baseOnly and 0 or trip.distanceM, baseOnly and 0 or trip.waitSec)
    local split = TaxiTrip.SplitFare(fare.total)
    local receipt = {
        rows = {
            { id = 'base', label = '起步价（含首 500 m）', amount = fare.base, kind = 'in' },
            { id = 'distance', label = '里程费', amount = fare.distance, kind = 'in' },
            { id = 'wait', label = '等待费', amount = fare.wait, kind = 'in' },
            { id = 'commission', label = '平台抽成（15%）', amount = -split.city, kind = 'out' },
            { id = 'tax', label = '税（0% · 未启用）', amount = 0, kind = 'out', muted = true },
        },
        net = split.driver,
        gross = split.total,
        taxRate = 0,
        cashInHand = split.driver,
        context = {
            quest_title = '出租车行程',
            billable = true,
            minutes = math.max(0, math.floor(((trip.endedAt or os.time()) - (trip.startedAt or os.time())) / 60)),
            distance_m = math.floor((trip.distanceM or 0) + 0.5),
            wait_sec = math.floor((trip.waitSec or 0) + 0.5),
            cancelled = baseOnly == true,
            reason = reason or 'completed',
        },
    }

    local passenger = getPlayer(trip.passengerSrc, trip.passengerCid)
    local paid = false
    if passenger then
        paid = callPlayer(passenger, 'RemoveMoney', 'bank', split.total, 'taxi-fare')
        if not paid then
            -- 银行不足时允许现金：车费本身是合法的 RP 交易，不应只有一种支付方式。
            paid = callPlayer(passenger, 'RemoveMoney', 'cash', split.total, 'taxi-fare')
        end
    end

    if not paid then
        -- 乘客付不出来：行程照常结束，但不给司机发钱（否则等于印钞）。
        receipt.net = 0
        receipt.gross = 0
        receipt.cashInHand = 0
        receipt.context.unpaid = true
    else
        local driver = getPlayer(trip.driverSrc, trip.driverCid)
        if driver then
            callPlayer(driver, 'AddMoney', 'bank', split.driver, 'taxi-fare-payout')
            local rep = math.ceil(split.driver / 10)
            if rep > 0 and driver.Functions ~= nil then
                pcall(driver.Functions.AddRep, 'taxi', rep)
            end
        end
        depositCity(split.city, ('taxi_commission:%s'):format(trip.id))

        -- 只有真正完成并付款的行程才推进班次（中途取消/付款失败不算「载客一趟」）。
        -- 必须确认司机当前就停在 step_serve_trips：custom_event 的反向索引在接任务时就建好了，
        -- 不看当前步骤的话，一个刚到场的司机也能被这条事件推过「报到」步骤。
        if baseOnly ~= true and TaxiTrip.IsDriverOnShift(trip.driverSrc) then
            local okEvent, eventErr = pcall(function()
                exports['custom-quest']:OnCustomEvent(trip.driverSrc, 'taxi_trip_completed', {
                    kind = 'ride',   -- 与模板 step_serve_trips.data.match 对齐
                    trip_id = trip.id,
                    distance_m = math.floor((trip.distanceM or 0) + 0.5),
                })
            end)
            if not okEvent then
                print(('[taxi-trip] ⚠️ 班次进度上报失败 trip=%s: %s'):format(
                    tostring(trip.id), tostring(eventErr)))
            end
        end
    end

    if type(QuestSettle) == 'table' and type(QuestSettle.Issue) == 'function' then
        local issued = QuestSettle.Issue(trip.driverCid or trip.passengerCid or 'unknown',
            SETTLE_QUEST_ID, ('%s:trip:%s'):format(SETTLE_QUEST_ID, trip.id), receipt)
        if issued then return issued end
    end
    return receipt
end

local function beginTrip(trip)
    local ok = TaxiTrip.Transition(trip, 'on_trip')
    if not ok then return false, 'illegal_transition' end
    trip.startedAt = os.time()
    trip.lastSampleAt = trip.startedAt
    local _, coords = readDriverVehicle(trip)
    if coords then
        trip.lastX, trip.lastY, trip.lastZ = coords.x, coords.y, coords.z
    end
    pushState(trip, 'passenger')
    pushState(trip, 'driver')
    scheduleTick(trip.id, TaxiTrip.Config.sampleIntervalMs)
    return true
end

--- 每 2 s（接客阶段）/ 每 5 s（行程中）推进一次；终端状态不再排下一次。
---@param tripId string
function TaxiTrip.Tick(tripId)
    local trip = Trips[tripId]
    if not trip then return end

    if trip.state == 'accepted' then
        local distance = distanceBetween(trip.driverSrc, trip.passengerSrc)
        if distance <= TaxiTrip.Config.arriveRadiusM then
            TaxiTrip.Transition(trip, 'arrived')
            trip.arrivedAt = os.time()
            pushState(trip, 'passenger')
            pushState(trip, 'driver')
        end
        if passengerInVehicle(trip) then
            if trip.state == 'accepted' then TaxiTrip.Transition(trip, 'arrived') end
            beginTrip(trip)
            return
        end
        scheduleTick(tripId, 2000)
        return
    end

    if trip.state == 'arrived' then
        if passengerInVehicle(trip) then
            beginTrip(trip)
        else
            scheduleTick(tripId, 2000)
        end
        return
    end

    if trip.state == 'on_trip' then
        if not passengerInVehicle(trip) then
            TaxiTrip.Complete(tripId, 'passenger_left')
            return
        end
        local _, coords, speed = readDriverVehicle(trip)
        if not coords then
            TaxiTrip.Complete(tripId, 'vehicle_gone')
            return
        end
        local now = os.time()
        local delta = math.max(1, now - (trip.lastSampleAt or now - 5))
        local distance = 0
        if trip.lastX then
            local last = vector3(trip.lastX, trip.lastY, trip.lastZ)
            local current = vector3(coords.x, coords.y, coords.z)
            distance = #(current - last)
        end
        TaxiTrip.Accumulate(trip, { distanceM = distance, speedMps = speed, deltaSec = delta })
        trip.lastX, trip.lastY, trip.lastZ = coords.x, coords.y, coords.z
        trip.lastSampleAt = now
        pushState(trip, 'passenger')
        pushState(trip, 'driver')
        scheduleTick(tripId, TaxiTrip.Config.sampleIntervalMs)
    end
end

-- ==============================================================
-- 行程 API
-- ==============================================================

local function nextTripId()
    TripSeq = TripSeq + 1
    return ('taxi:%d:%d'):format(os.time(), TripSeq)
end

local function clearPendingOffer(trip, reason)
    for citizenid, source in pairs(trip.offeredTo or {}) do
        sendState(source, {
            visible = true,
            role = 'driver',
            phase = 'cancelled',
            title = '出租车 · 司机',
            detail = reason == 'offer_timeout' and '这条单已被其他司机接走 / 已取消' or '行程已取消',
            trip_id = trip.id,
        })
        trip.offeredTo[citizenid] = nil
    end
end

local function cancelInternal(trip, reason)
    if not trip then return false, 'not_found' end
    if trip.state == 'on_trip' then
        -- 内部取消/司机取消不发生在「收起步价」的路径上；真到了这里按完成处理（不白坐）。
        return TaxiTrip.Complete(trip.id, reason)
    end
    local ok = TaxiTrip.Transition(trip, 'cancelled')
    if not ok then return false, ('illegal_transition:%s->cancelled'):format(tostring(trip.state)) end
    trip.endedAt = os.time()
    clearPendingOffer(trip, reason)
    pushState(trip, 'passenger')
    if trip.driverSrc then pushState(trip, 'driver') end
    finishTrip(trip)
    return true, { idempotent = false, reason = reason }
end

--- 乘客叫车。返回 (true, tripId) 或 (false, code)。
---@param source number
---@return boolean
---@return string
function TaxiTrip.Request(source)
    local Player = getPlayer(source)
    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end
    local citizenid = Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'no_citizenid' end
    if ByPassenger[citizenid] then return false, 'passenger_busy' end
    if ByDriver[citizenid] then return false, 'driver_busy' end
    if TaxiTrip.IsDriverOnShift(source) then return false, 'is_driver' end

    local now = os.time()
    local last = LastRequestAt[citizenid]
    if last and now - last < TaxiTrip.Config.requestCooldownSec then return false, 'rate_limited' end
    LastRequestAt[citizenid] = now

    local trip = {
        id = nextTripId(),
        state = 'requested',
        passengerCid = citizenid,
        passengerSrc = source,
        createdAt = now,
        offeredTo = {},
        distanceM = 0,
        waitSec = 0,
    }
    Trips[trip.id] = trip
    ByPassenger[citizenid] = trip.id

    -- 派单：只发给「在班 + 空闲」的 taxi 司机，逐个单播；绝不广播。
    for _, playerId in ipairs(GetPlayers()) do
        local driverSrc = tonumber(playerId)
        if driverSrc and driverSrc > 0 then
            local driver = getPlayer(driverSrc)
            local job = driver and driver.PlayerData and driver.PlayerData.job
            if type(job) == 'table' and job.name == TAXI_JOB and job.onduty == true then
                local driverCid = driver.PlayerData.citizenid
                if driverCid ~= citizenid
                    and not ByDriver[driverCid]
                    and TaxiTrip.IsDriverOnShift(driverSrc) then
                    trip.offeredTo[driverCid] = driverSrc
                    sendOffer(trip, driverSrc)
                end
            end
        end
    end

    pushState(trip, 'passenger')

    -- 60 s 无人接：一次性定时器，状态已变时回调什么也不做。
    if SetTimeout then
        SetTimeout(TaxiTrip.Config.offerTimeoutMs, function()
            local current = Trips[trip.id]
            if current and current.state == 'requested' then
                cancelInternal(current, 'offer_timeout')
            end
        end)
    end

    return true, trip.id
end

--- 司机接单。返回 (true, tripId) 或 (false, code)。
---@param source number
---@param tripId string
---@return boolean
---@return string|table
function TaxiTrip.Accept(source, tripId)
    if type(tripId) ~= 'string' or tripId == '' or #tripId > 64 then return false, 'bad_trip_id' end
    local Player = getPlayer(source)
    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end
    local citizenid = Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'no_citizenid' end
    if ByPassenger[citizenid] then return false, 'passenger_busy' end
    if ByDriver[citizenid] then return false, 'driver_busy' end

    local trip = Trips[tripId]
    if not trip then return false, 'trip_gone' end
    if trip.state ~= 'requested' then return false, 'trip_taken' end
    if trip.passengerCid == citizenid then return false, 'is_driver' end
    if not trip.offeredTo[citizenid] then return false, 'not_offered' end

    local onShift, why = TaxiTrip.IsDriverOnShift(source)
    if not onShift then return false, why or 'not_on_shift' end

    local ok = TaxiTrip.Transition(trip, 'accepted')
    if not ok then return false, 'trip_taken' end
    trip.driverCid = citizenid
    trip.driverSrc = source
    trip.acceptedAt = os.time()
    trip.offeredTo = {}
    ByDriver[citizenid] = trip.id

    pushState(trip, 'passenger')
    pushState(trip, 'driver')
    scheduleTick(trip.id, 2000)
    return true, trip.id
end

--- 取消：乘客中途取消按起步价结算；接客前取消不收费。
---@param source number
---@param tripId string
---@return boolean
---@return string|table
function TaxiTrip.Cancel(source, tripId)
    if type(tripId) ~= 'string' or tripId == '' or #tripId > 64 then return false, 'bad_trip_id' end
    local Player = getPlayer(source)
    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end
    local citizenid = Player.PlayerData.citizenid
    local trip = Trips[tripId]
    if not trip then return false, 'trip_gone' end

    local isPassenger = trip.passengerCid == citizenid
    local isDriver = trip.driverCid == citizenid
    if not isPassenger and not isDriver then return false, 'not_participant' end
    if trip.state == 'completed' or trip.state == 'cancelled' then
        local receipt = trip.receipt and copyReceipt(trip.receipt) or { idempotent = true }
        receipt.idempotent = true
        return true, receipt
    end

    if trip.state == 'on_trip' then
        if isPassenger then
            -- 中途取消：司机只拿起步价（距程/等待都不算）。
            return TaxiTrip.Complete(tripId, 'passenger_cancelled', true)
        end
        -- 司机中途取消：不向乘客收费。直接转 cancelled，不走结算。
        local ok = TaxiTrip.Transition(trip, 'cancelled')
        if not ok then return false, 'trip_taken' end
        trip.endedAt = os.time()
        pushState(trip, 'passenger')
        pushState(trip, 'driver')
        finishTrip(trip)
        return true, { idempotent = false, reason = 'driver_cancelled' }
    end

    return cancelInternal(trip, isPassenger and 'passenger_cancelled' or 'driver_cancelled')
end

--- 完成行程（幂等）。重复调用返回同一张回执，并标记 idempotent。
---@param tripId string
---@param reason string|nil
---@param baseOnly boolean|nil 只收起步价（乘客中途取消）
---@return boolean
---@return table|string
function TaxiTrip.Complete(tripId, reason, baseOnly)
    if type(tripId) ~= 'string' or tripId == '' then return false, 'bad_trip_id' end
    local trip = Trips[tripId]
    if not trip then return false, 'trip_gone' end

    if trip.state == 'completed' or trip.state == 'cancelled' then
        if trip.receipt then
            local replay = copyReceipt(trip.receipt)
            replay.idempotent = true
            return true, replay
        end
        return false, 'already_finished'
    end
    if trip.state ~= 'on_trip' then
        return false, ('illegal_transition:%s->completed'):format(tostring(trip.state))
    end

    local ok = TaxiTrip.Transition(trip, 'completed')
    if not ok then return false, 'illegal_transition' end
    trip.endedAt = os.time()

    -- 结算失败不能把已经结束的行程卡回旧状态：状态照常落终端，回执记下错误。
    local settled, receipt = pcall(settleTrip, trip, reason or 'completed', baseOnly == true)
    if not settled then
        print(('[taxi-trip] ❌ 结算失败 trip=%s: %s'):format(tostring(trip.id), tostring(receipt)))
        trip.receipt = { rows = {}, net = 0, gross = 0, error = tostring(receipt) }
    else
        trip.receipt = receipt
    end

    pushState(trip, 'passenger')
    pushState(trip, 'driver')
    if trip.receipt and trip.receipt.context and trip.receipt.context.unpaid then
        sendState(trip.passengerSrc, {
            visible = true,
            role = 'passenger',
            phase = 'completed',
            title = '出租车 · 乘客',
            detail = '车费支付失败 · 请联系司机',
            trip_id = trip.id,
        })
    end
    finishTrip(trip)
    return true, trip.receipt
end

--- 手机/调试用行程快照（不返回 citizenid，不含坐标）。
---@param source number
---@return table
function TaxiTrip.Status(source)
    local Player = getPlayer(source)
    if not Player or type(Player.PlayerData) ~= 'table' then
        return { driver = { on_shift = false }, passenger = {} }
    end
    local citizenid = Player.PlayerData.citizenid

    local result = {
        driver = { on_shift = false },
        passenger = {},
    }

    local onShift = TaxiTrip.IsDriverOnShift(source)
    result.driver.on_shift = onShift == true

    local driverTrip = ByDriver[citizenid] and Trips[ByDriver[citizenid]] or nil
    if driverTrip then
        result.driver.trip_id = driverTrip.id
        result.driver.phase = driverTrip.state
    end
    if onShift and not driverTrip then
        -- 该司机当前收到的最近一条派单（可有多条，UI 先接最近这条）。
        local best = nil
        for _, trip in pairs(Trips) do
            if trip.state == 'requested' and trip.offeredTo and trip.offeredTo[citizenid] then
                local distance = distanceBetween(source, trip.passengerSrc)
                if not best or distance < best.distance then
                    best = {
                        trip_id = trip.id,
                        distance_m = math.floor(distance + 0.5),
                        passenger_name = GetPlayerName(trip.passengerSrc) or '乘客',
                    }
                    best.distance = distance
                end
            end
        end
        if best then
            best.distance = nil
            result.driver.offer = best
        end
    end

    local passengerTrip = ByPassenger[citizenid] and Trips[ByPassenger[citizenid]] or nil
    if passengerTrip then
        result.passenger.trip_id = passengerTrip.id
        result.passenger.phase = passengerTrip.state
    end

    return result
end

--- 读一笔行程（只读；测试/诊断用，不暴露在网络面）。
---@param tripId string
---@return table|nil
function TaxiTrip.Get(tripId)
    if type(tripId) ~= 'string' then return nil end
    return Trips[tripId]
end

--- 测试/运维用：清内存态（不碰钱、不写库）。
function TaxiTrip.Reset()
    Trips = {}
    ByPassenger = {}
    ByDriver = {}
    LastRequestAt = {}
    ShiftStarted = {}
    ShiftExpiredNotified = {}
    TripSeq = 0
end

-- ==============================================================
-- 网络事件（必须带鉴权；登记在 net_events_allowlist.json）
-- ==============================================================

RegisterNetEvent('taxi:server:request', function()
    local src = source
    local ok, result = TaxiTrip.Request(src)
    if not ok then
        sendState(src, {
            visible = false,
            role = 'passenger',
            phase = 'error',
            detail = tostring(result or 'request_failed'),
        })
    end
end)

RegisterNetEvent('taxi:server:accept', function(tripId)
    local src = source
    local ok, result = TaxiTrip.Accept(src, tripId)
    if not ok then
        sendState(src, {
            visible = false,
            role = 'driver',
            phase = 'error',
            detail = tostring(result or 'accept_failed'),
        })
    end
end)

RegisterNetEvent('taxi:server:cancel', function(tripId)
    local src = source
    TaxiTrip.Cancel(src, tripId)
end)

-- 断线：行程不能悬着。乘客掉线 → 取消（不收费）；司机掉线 → 取消并通知乘客。
AddEventHandler('playerDropped', function()
    local src = source
    for _, trip in pairs(Trips) do
        if trip.passengerSrc == src or trip.driverSrc == src then
            if trip.state ~= 'completed' and trip.state ~= 'cancelled' then
                local ok = TaxiTrip.Transition(trip, 'cancelled')
                if ok then
                    trip.endedAt = os.time()
                    local other = trip.passengerSrc == src and trip.driverSrc or trip.passengerSrc
                    sendState(other, {
                        visible = true,
                        role = trip.passengerSrc == src and 'driver' or 'passenger',
                        phase = 'cancelled',
                        title = '出租车',
                        detail = '对方已断线 · 行程取消',
                        trip_id = trip.id,
                    })
                    finishTrip(trip)
                end
            end
        end
    end
end)

-- ==============================================================
-- 导出（手机 App 的服务端入口；net event 是同一套函数）
-- ==============================================================

exports('TaxiRequest', function(source) return TaxiTrip.Request(source) end)
exports('TaxiAccept', function(source, tripId) return TaxiTrip.Accept(source, tripId) end)
exports('TaxiCancel', function(source, tripId) return TaxiTrip.Cancel(source, tripId) end)
exports('TaxiStatus', function(source) return TaxiTrip.Status(source) end)

print('[taxi-trip] ✅ 玩家乘客行程已就绪 (request / accept / cancel / status)')
