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
--   相邻采样点的**隐含速度** = 距离 / 采样间隔 > 80 m/s（288 km/h）→ 视为瞬移，整段不计；
--   车辆速度 < 2 m/s → 堵车/停车，整段不计（同时累计等待时间）。
--   里程只认同一辆车（换车后的两段坐标不拼成一条轨迹）。
--
-- 计费常量集中在 TaxiTrip.Config，改值只改这一处。
-- 钱：乘客/司机只走 Player.Functions.*；市政抽成走 qb-core 的 CityTreasuryDeposit
-- （复用既有市政账户入账/审计，不新写 SQL）。

TaxiTrip = TaxiTrip or {}

local SHIFT_QUEST_ID = 'taxi_shift'
local SHIFT_SERVE_STEP = 'step_serve_trips'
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
    -- 瞬移判据用**隐含速度**（distance / delta），不能用固定米数：
    -- 5 s 采样下市区 15–30 m/s 的正常行驶就是 75–150 m，固定 50 m 会把正常里程全丢掉。
    -- 80 m/s = 288 km/h，给高速留足余量；超过它才视为瞬移。
    maxPlausibleMps = 80.0,
    minSpeedMps = 2.0,           -- 低于 2 m/s = 堵车/停车，该段不计
    arriveRadiusM = 15.0,        -- 司机离乘客 15 m 内算到达接客点
    offerTimeoutMs = 60000,      -- 60 s 无人接单 → 自动取消
    requestCooldownSec = 5,      -- 同一乘客两次叫车的最小间隔

    -- 班次（模板 conditions.max_minutes 优先；这里是模板缺失时的兜底）
    maxShiftMinutes = 20,        -- 与热狗班次同口径：到点后不再派新单
}

--- NPC 乘客订单（#518）：系统付钱，所以数值与玩家单分开，必须进受闸经济带。
---
--- 经济口径（tests/unit/layer3_business/test_taxi_npc.py）：用 quest_econ 的
--- 直线距离 × 1.4 绕路 / 15 m/s + 25 s 固定开销来估时，3600 m 行程 ≈ 6 分钟；
--- 起步 $20 + 里程 $3/km + 小费（1.5 km 的 $70 线性升到 4 km 的 $110，之后封顶）
--- 让单趟净额约 $128 → 1,200–1,600 $/h。
--- 抽成只算车费（起步+里程+等待），小费 100% 归司机：平台不抽小费，账单也解释得清。
TaxiTrip.Config.npc = {
    enabled = true,
    baseFare = 20.0,             -- 起步价（含首 500 m）
    baseDistanceM = 500.0,
    perKm = 3.0,                 -- 超出 500 m 的部分：$3.0/km
    tipMin = 70.0,               -- 小费下限（起步里程段）
    tipMax = 110.0,              -- 小费上限（≥ tipFullAtM）
    tipFullAtM = 4000.0,         -- 小费从 tipMin 线性升到 tipMax 的里程
    freeWaitSec = 60,            -- 前 60 s 静止不收等待费
    waitPerSec = 0.3,
    commissionRate = 0.15,       -- 平台抽成 15%（只抽车费，不含小费）

    -- 订单生成
    pickupMinM = 100.0,          -- 上车点距司机 100–300 m
    pickupMaxM = 300.0,
    destMinM = 1500.0,           -- 目的地距上车点 1.5–6 km
    destMaxM = 6000.0,
    nextOrderDelayMs = 3000,     -- 一单结束后 3 s 派下一单

    -- #534 计费口径（只作用于 NPC 单；mode=player 不动）：
    --   参考里程 ref = 上车点→目的地直线 × refRoadFactor（约等于正常路网里程）；
    --   期望时长 E = expectedBaseSec + ref / expectedSpeedMps（市区 43 km/h）；
    --   实际用时 > E × timeTolerance        → 里程费按 ref 封顶（账单「超时扣减」）；
    --   实际用时 > E × timeTolerance × timeCancelFactor → 按取消（只收起步价、无小费）；
    --   实际里程 > ref × detourFactorMax    → 超出部分不计费（账单「绕路扣减」）；
    --   实际用时 < E × earlyTimeRatio 且实际里程 ≤ ref × earlyDistanceRatio
    --                                      → 小费 × earlyTipMultiplier，封顶 earlyTipCap；
    --   单趟总额 > maxTripTotal            → 打告警并封顶（不静默发钱）。
    refRoadFactor = 1.35,
    expectedBaseSec = 45.0,
    expectedSpeedMps = 12.0,
    timeTolerance = 1.5,
    timeCancelFactor = 2.0,
    detourFactorMax = 1.6,
    earlyTimeRatio = 0.7,
    earlyDistanceRatio = 1.1,
    earlyTipMultiplier = 1.25,
    earlyTipCap = 150.0,
    maxTripTotal = 400.0,

    -- 服务端校验
    pickupRadiusM = 8.0,         -- 车距上车点 ≤ 8 m 且速度 < 2 m/s 才开始计费
    arriveRadiusM = 15.0,        -- 车距目的地 ≤ 15 m 且速度 < 2 m/s 才完成
    minSpeedMps = 2.0,
    -- #531：只验距离/速度会出现「NPC 没上车也照算」。现在车里必须至少有一位
    -- 非玩家乘客（GetPedInVehicleSeat 扫描乘客座；玩家自己不算）才开始计费。
    requireNpcPassenger = true,
    passengerSeatScan = 8,       -- 座位扫描上限（GetVehicleMaxNumberOfPassengers 不可用时的兜底）
    pickupTimeoutSec = 180,      -- 3 分钟未到接客点 → cancelled
    repPenalty = 5,              -- 超时扣 taxi rep 5
    pickupPollMs = 1000,         -- 接客阶段检查间隔
    driverNoVehicleRetryMs = 3000, -- 司机还没上车时不要生成订单（否则白扣 rep）

    -- 地址池（config/quests/address_pools.lua）：上车点/目的地都从贴路网的地址里选，
    -- 不再用随机角度采样。只取地面池，航空/停机坪不进出租车候选。
    addressPools = {
        'downtown_residential',
        'industrial_south',
        'sandy_shores_rural',
        'paleto_bay_north',
        'port_logistics',
    },
    pickupSamples = 5,           -- 距司机 100–300 m 的地址里取最近 5 个随机
    destSamples = 3,             -- 距上车点 1.5–6 km 的地址里取最近 3 个随机
}

--- 班次出租车（#522 / #526）：报到后由**客户端**在固定车位生成，
--- 服务端只做选位 / 实体复验 / 发钥匙 / 登记；生成流程复用 custom-vehicles 的
--- `exports['custom-vehicles']:SpawnAtSpots`（未来所有玩家车辆生成都走它）。
--- 任务结束/失败/断线由 entity-registry 回收。
TaxiTrip.Config.shift = {
    model = 'taxi',
    platePrefix = 'TX',
    -- #533 押金兜底：模板顶层 deposit 优先（改配置只改一处）。
    -- 报到发车时从**现金**里收；现金不足不发车，提示差额。
    deposit = 200,
    -- 服务端等客户端回报的窗口。真机上车从 CreateVehicle 到服务端可见要好几秒，
    -- 原来的 2.4 s 是 entity_missing 假失败的直接原因；模块内部还会把下限夹到 15 s。
    spawnTimeoutMs = 20000,
    -- 客户端回报后，服务端等实体可见的窗口（每 500 ms 一轮，打日志）。
    verifyTimeoutMs = 15000,
    entityPollMs = 500,
    -- #526 跟进：实体必须落在选中的车位 8 m 内。旧的「离车行 ≤150 m」太松，
    -- 随机路口生成的坐标也能过 —— 真机表现就是车「随机出现在附近」。
    cabBayRadiusM = 8.0,
    -- 车位占用检测半径（服务端可见载具）。4 个实测车位彼此间距 > 3.5 m。
    spotRadiusM = 3.5,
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

--- NPC 乘客（#518）：与玩家单共用 ByDriver（司机同时只能有一单），但订单本体单独存，
--- 避免 Accept / Cancel / Complete 的玩家乘客语义被 NPC 订单污染。
local NpcOrders = {}         -- orderId → npc order
local NpcByDriver = {}       -- citizenid → orderId
local NpcShiftActive = {}    -- citizenid → true（报告上班后启动 NPC 模式）
local NpcSeq = 0

--- 班次出租车（#522）：citizenid → { netId, plate, spawnedAt, deposit, depositState }
local ShiftVehicles = {}
local ShiftSpawnSeq = 0
local sendState   -- forward：收车（ReleaseShiftTaxi）要给客户端发 spawn_taxi_cleanup
local NPC_NAMES = { 'Maya', 'Jonas', 'Rosa', 'Ethan', 'Priya', 'Marco', 'Nina', 'Cole' }

--- NPC 状态机（独立于玩家单）：assigned → on_trip → completed | cancelled。
local NPC_STATES = {
    assigned = { on_trip = true, cancelled = true },
    on_trip = { completed = true, cancelled = true },
    completed = {},
    cancelled = {},
}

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

-- ==============================================================
-- 行程日志（#518 补）：可 grep、不落 PII、每个节点一行
--
-- citizenid 只留后 4 位；金额一律 tostring()（%d 遇到小数会抛
-- number has no integer representation）；坐标/距离用 %.0f，速度用 %.1f。
-- 一次行程的每个节点只打一行，绝不放在循环里。
-- ==============================================================

local function maskCitizenid(citizenid)
    local text = tostring(citizenid or '')
    if #text <= 4 then return '**' .. text end
    return '**' .. text:sub(-4)
end

local function taxiDistance(value)
    local num = tonumber(value)
    if not num or num ~= num then return '0' end
    return ('%.0f'):format(num)
end

local function taxiSpeed(value)
    local num = tonumber(value)
    if not num or num ~= num then return '0.0' end
    return ('%.1f'):format(num)
end

--- [taxi] <事件> mode=<player|npc> cid=**xxxx trip=<id> <fields>
local function logTaxi(event, mode, citizenid, tripId, fields)
    local parts = {
        '[taxi]', tostring(event),
        'mode=' .. tostring(mode),
        'cid=' .. maskCitizenid(citizenid),
        'trip=' .. tostring(tripId),
    }
    if type(fields) == 'string' and fields ~= '' then parts[#parts + 1] = fields end
    print(table.concat(parts, ' '))
end

--- 结算行（两条路径共用）：金额全部 tostring()；extras 追加口径字段（#534）。
local function logSettlement(mode, citizenid, tripId, base, distance, wait, tip, commission, net,
    city, extras)
    local fields = ('起步=$%s 里程=$%s 等待=$%s 小费=$%s 抽成=$%s 净=$%s 市政=$%s'):format(
        tostring(base), tostring(distance), tostring(wait), tostring(tip),
        tostring(commission), tostring(net), tostring(city))
    if type(extras) == 'string' and extras ~= '' then
        fields = fields .. ' ' .. extras
    end
    logTaxi('结算', mode, citizenid, tripId, fields)
end

--- 班次进度上报（#522）：玩家单/NPC 单共用一次 OnCustomEvent 调用与失败日志。
---@param source number
---@param kind string 'player'|'npc'
---@param tripId string
---@param distanceM number|nil
---@return boolean ok
local function reportShiftTrip(source, kind, tripId, distanceM)
    local okEvent, eventErr = pcall(function()
        local payload = {
            kind = 'ride',
            trip_id = tripId,
            distance_m = math.floor((tonumber(distanceM) or 0) + 0.5),
        }
        if kind == 'npc' then payload.mode = 'npc' end
        exports['custom-quest']:OnCustomEvent(source, 'taxi_trip_completed', payload)
    end)
    if okEvent then return true end
    if kind == 'npc' then
        print(('[taxi-trip] ⚠️ NPC 班次进度上报失败 order=%s: %s'):format(
            tostring(tripId), tostring(eventErr)))
    else
        print(('[taxi-trip] ⚠️ 班次进度上报失败 trip=%s: %s'):format(
            tostring(tripId), tostring(eventErr)))
    end
    return false
end

--- 付款成功后的班次进度上报条件（玩家单/NPC 单共用）。
---@param kind string 'player'|'npc'
---@param target table trip / order
---@param paid boolean
---@param baseOnly boolean|nil 玩家单中途取消只收起步价时不推进班次
local function reportShiftPaid(kind, target, paid, baseOnly)
    if not paid or baseOnly == true then return end
    if not TaxiTrip.IsDriverOnShift(target.driverSrc) then return end
    reportShiftTrip(target.driverSrc, kind, target.id, target.distanceM)
end

--- 取消原因归一到 timeout / dropped / board_failed / abandoned（日志字段是可 grep 的机器值）。
local function cancelReasonTag(reason)
    if reason == 'offer_timeout' or reason == 'pickup_timeout' then return 'timeout' end
    if reason == 'driver_dropped' or reason == 'player_dropped' then return 'dropped' end
    if reason == 'npc_board_failed' then return 'board_failed' end
    return 'abandoned'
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

-- ==============================================================
-- 班次出租车（#522 / #526）：报到发车 / 收车
--
-- 为什么车由客户端生成：本 build 上 CreateVehicleServerSetter 返回的实体始终不落地
-- （真机 8 次复核全是 entity_not_ready）。改成服务端单播 `taxi:client:state`
-- （复用既有下行通道，不新增下行 net event）请求客户端在车行附近的路边生成；
-- 客户端回报 netId 后，服务端才做车牌 / 临时钥匙 / QuestEntityRegistry 登记。
-- 服务端仍是权威：netId 必须能反查到实体、车型匹配、离车行与司机都在阈值内。
-- 不走 QuestRental 的押金/租金逻辑 —— 班次车不是租车。
-- ==============================================================

--- 车行坐标只从模板读（config/quests/taxi_shift.lua 的 TAXI_DEPOT 写在步骤 data 里），
--- 不在服务端另抄一份坐标。
---@return table|nil { x, y, z }
local function shiftDepot()
    if type(QuestRegistry) ~= 'table' or type(QuestRegistry.GetTemplate) ~= 'function' then
        return nil
    end
    local template = QuestRegistry.GetTemplate(SHIFT_QUEST_ID)
    if type(template) ~= 'table' or type(template.steps) ~= 'table' then return nil end
    for _, step in ipairs(template.steps) do
        if type(step) == 'table' and step.id == 'step_report_in'
            and type(step.data) == 'table' and type(step.data.coords) == 'table' then
            local coords = step.data.coords
            local x, y, z = tonumber(coords.x), tonumber(coords.y), tonumber(coords.z)
            if x and y then return { x = x, y = y, z = z or 0.0 } end
        end
    end
    return nil
end

--- 固定车位表只从模板读（config/quests/taxi_shift.lua 的 cabSpawns）。
---@return table[] { { x, y, z, h }, ... }
local function shiftCabSpawns()
    if type(QuestRegistry) ~= 'table' or type(QuestRegistry.GetTemplate) ~= 'function' then
        return {}
    end
    local template = QuestRegistry.GetTemplate(SHIFT_QUEST_ID)
    local raw = type(template) == 'table' and template.cabSpawns or nil
    local bays = {}
    for _, bay in ipairs(type(raw) == 'table' and raw or {}) do
        if type(bay) == 'table' then
            local x, y, z = tonumber(bay.x), tonumber(bay.y), tonumber(bay.z)
            if x and y and z then
                bays[#bays + 1] = { x = x, y = y, z = z, h = tonumber(bay.h) or 0.0 }
            end
        end
    end
    return bays
end

--- 两点距离（不依赖 vector3；探针没有 vector3 也能跑）。
---@param a table|nil { x, y, z }
---@param b table|nil { x, y, z }
---@return number
local function shiftPointDistance(a, b)
    -- GetEntityCoords 在 FiveM 返回 vector3（type 为 'vector3'，不是 table）。
    local kindA, kindB = type(a), type(b)
    if (kindA ~= 'table' and kindA ~= 'vector3')
        or (kindB ~= 'table' and kindB ~= 'vector3') then
        return math.huge
    end
    local dx = (tonumber(a.x) or 0) - (tonumber(b.x) or 0)
    local dy = (tonumber(a.y) or 0) - (tonumber(b.y) or 0)
    local dz = (tonumber(a.z) or 0) - (tonumber(b.z) or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

--- 最近车位：返回序号（从 1 开始）与距离；没有车位时序号为 nil。
---@param cabSpawns table[]
---@param coords table|vector3
---@return number|nil index
---@return number distance
local function nearestCabBay(cabSpawns, coords)
    local bestIndex, bestDistance = nil, math.huge
    for index, bay in ipairs(cabSpawns or {}) do
        local distance = shiftPointDistance(coords, bay)
        if distance < bestDistance then
            bestIndex, bestDistance = index, distance
        end
    end
    return bestIndex, bestDistance
end

--- 失败时的现场快照（只读）：车位 60 m 内服务端可见载具数 + 最近距离。
--- 注意 GetEntityCoords 返回 vector3，必须整体接住；临时诊断命令曾经把它拆成 x,y,z
--- 四个返回值，结果在第一辆车上就 arithmetic on nil —— 那个「60 m 内 0 辆」的结论是
--- 命令自己崩了，不是服务端真的看不见车。
---@param bays table[]
---@return number count
---@return number nearest
local function shiftNearbyVehicleSnapshot(bays)
    local vehicles = GetAllVehicles and GetAllVehicles() or {}
    local count, nearest = 0, math.huge
    for _, vehicle in pairs(vehicles) do
        local okCoords, coords = pcall(GetEntityCoords, vehicle)
        if okCoords and coords then
            local _, distance = nearestCabBay(bays or {}, coords)
            if distance <= 60.0 then count = count + 1 end
            if distance < nearest then nearest = distance end
        end
    end
    return count, nearest
end

-- ==============================================================
-- 班次押金（#533）
--
-- 钱只走 Player.Functions.RemoveMoney / AddMoney（'cash'），不直接改库。
-- 押金状态挂在 ShiftVehicles[citizenid]：
--   record.deposit      收取金额
--   record.depositState 'held' | 'settled'（settled 后任何路径都不能再动钱）
-- 四种结局在 ReleaseShiftTaxi 里按 reason 结算；重复收班/放弃幂等（记录先清，
-- depositState 也已不是 held）。
-- ==============================================================

--- 押金金额：模板顶层 deposit 优先，缺失时用 Config.shift.deposit。
---@return number
local function shiftDeposit()
    if type(QuestRegistry) == 'table' and type(QuestRegistry.GetTemplate) == 'function' then
        local template = QuestRegistry.GetTemplate(SHIFT_QUEST_ID)
        local configured = tonumber(template and template.deposit)
        if configured and configured > 0 then return math.floor(configured) end
    end
    return math.max(0, math.floor(tonumber(TaxiTrip.Config.shift.deposit) or 0))
end

--- 收押金（现金）。不足时不扣钱，给玩家可读的差额提示。
---@param citizenid string
---@param amount number
---@return boolean ok
---@return number shortfall
---@return string|nil reason
local function takeShiftDeposit(citizenid, amount)
    local value = math.max(0, math.floor(tonumber(amount) or 0))
    if value <= 0 then return true, 0, nil end
    local Player = getPlayer(nil, citizenid)
    if not Player or type(Player.PlayerData) ~= 'table' then
        return false, value, 'no_player'
    end
    local cash = tonumber(Player.PlayerData.money and Player.PlayerData.money.cash) or 0
    local shortfall = math.max(0, value - cash)
    if shortfall > 0 then
        print(('[taxi] 押金不足 cid=%s 需要=$%s 现金=$%s 差额=$%s'):format(
            maskCitizenid(citizenid), tostring(value), tostring(cash), tostring(shortfall)))
        local source = Player.PlayerData.source
        if source and source > 0 then
            TriggerClientEvent('QBCore:Notify', source,
                ('现金不足：出租车押金 $%s，还差 $%s'):format(
                    tostring(value), tostring(shortfall)), 'error')
        end
        return false, shortfall, 'deposit_missing'
    end
    local ok = callPlayer(Player, 'RemoveMoney', 'cash', value, 'taxi-deposit')
    if ok ~= true then
        -- 余额检查与扣款之间被并发花掉：按当前现金重新算差额，不静默失败。
        local cashNow = tonumber(Player.PlayerData.money and Player.PlayerData.money.cash) or 0
        local missing = math.max(1, value - cashNow)
        print(('[taxi] 押金不足 cid=%s 需要=$%s 现金=$%s 差额=$%s（扣款被拒）'):format(
            maskCitizenid(citizenid), tostring(value), tostring(cashNow), tostring(missing)))
        local source = Player.PlayerData.source
        if source and source > 0 then
            TriggerClientEvent('QBCore:Notify', source,
                ('现金不足：出租车押金 $%s，还差 $%s'):format(
                    tostring(value), tostring(missing)), 'error')
        end
        return false, missing, 'deposit_missing'
    end
    print(('[taxi] 押金收取 cid=%s 金额=$%s 现金余额=$%s'):format(
        maskCitizenid(citizenid), tostring(value),
        tostring(tonumber(Player.PlayerData.money and Player.PlayerData.money.cash) or 0)))
    return true, 0, nil
end

--- 退押金（现金）。玩家已离线时由 qb-core 的 Player 对象兜底（掉线事件里仍可调用）。
---@param citizenid string
---@param amount number
---@param reason string
---@return boolean ok
local function giveShiftDeposit(citizenid, amount, reason)
    local value = math.max(0, math.floor(tonumber(amount) or 0))
    if value <= 0 then return true end
    local Player = getPlayer(nil, citizenid)
    local ok = Player ~= nil and callPlayer(Player, 'AddMoney', 'cash', value, reason) == true
    if ok then
        print(('[taxi] 押金退回 cid=%s 金额=$%s 原因=%s'):format(
            maskCitizenid(citizenid), tostring(value), tostring(reason)))
        local source = Player and Player.PlayerData and Player.PlayerData.source
        if source and source > 0 then
            TriggerClientEvent('QBCore:Notify', source,
                ('出租车押金已退：$%s'):format(tostring(value)), 'success')
        end
    else
        print(('[taxi] 押金退回失败 cid=%s 金额=$%s 原因=%s（玩家不在线或入账被拒）'):format(
            maskCitizenid(citizenid), tostring(value), tostring(reason)))
    end
    return ok
end

--- 按结局结算押金。幂等：depositState 不是 held 时直接返回，绝不重复扣/退。
---@param citizenid string
---@param record table
---@param reason string shift_complete / shift_abandoned / shift_timeout_forfeit / …
local function settleShiftDeposit(citizenid, record, reason)
    if type(record) ~= 'table' or record.depositState ~= 'held' then return end
    local amount = math.max(0, math.floor(tonumber(record.deposit) or 0))
    record.depositState = 'settled'
    local refund = amount
    if reason == 'shift_timeout_forfeit' then
        -- 超时是违约：押金全额没收。
        refund = 0
    elseif reason == 'shift_abandoned' then
        -- 主动放弃不是违约：退一半。
        refund = math.floor(amount / 2)
    end
    if refund > 0 then
        record.depositRefunded = refund
        giveShiftDeposit(citizenid, refund,
            reason == 'shift_abandoned' and 'taxi-deposit-abandon' or 'taxi-deposit-refund')
    else
        record.depositForfeited = amount
        print(('[taxi] 押金没收 cid=%s 金额=$%s 原因=%s'):format(
            maskCitizenid(citizenid), tostring(amount), tostring(reason)))
        local Player = getPlayer(nil, citizenid)
        local source = Player and Player.PlayerData and Player.PlayerData.source
        if source and source > 0 then
            TriggerClientEvent('QBCore:Notify', source,
                ('出租车班次超时：押金 $%s 已没收'):format(tostring(amount)), 'error')
        end
    end
end

--- 发车失败一律留痕（#526）：客户端回报失败、等待超时、实体复验不过都走这里。
--- 失败必须让玩家看见，否则又回到「接了任务没反应」。
--- 日志末尾带车位附近的载具快照，下一次真机失败可以直接判断「服务端有没有这辆车」。
--- #533：发车失败要把已经收下的押金原路退回（玩家没拿到车，不能扣钱）。
---@param citizenid string
---@param reason string
local function failShiftSpawn(citizenid, reason)
    local record = ShiftVehicles[citizenid]
    if type(record) == 'table' then
        settleShiftDeposit(citizenid, record, 'spawn_failed')
    end
    ShiftVehicles[citizenid] = nil
    local depot = shiftDepot() or { x = 0.0, y = 0.0, z = 0.0 }
    local nearby, nearest = shiftNearbyVehicleSnapshot(shiftCabSpawns())
    print(('[taxi] 发车失败 cid=%s 原因=%s 车行=(%.0f,%.0f,%.0f) 车位60m内=%d 最近=%s'):format(
        maskCitizenid(citizenid), tostring(reason), depot.x, depot.y, depot.z,
        nearby, nearest == math.huge and '--' or ('%.1f'):format(nearest)))
    local Player = getPlayer(nil, citizenid)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    if source and source > 0 then
        -- 失败原因要能让玩家采取行动：车位全占满和「车没准备好」不是一回事。
        local text = '班次车辆没准备好，请稍后再试'
        if reason == 'all_spots_busy' then
            text = '出租车行的车位都占满了，请稍后再试'
        elseif reason == 'no_cab_spawns' then
            text = '出租车行没有可用车位，请联系管理员'
        elseif reason == 'off_bay' then
            text = '班次车辆没停在车位上，请稍后再试'
        end
        TriggerClientEvent('QBCore:Notify', source, text, 'error')
    end
end

--- 同一玩家的班次车还在不在（pending 用实体 handle；已发车用 netId 反查）。
---@param record table|nil
---@return boolean
local function shiftVehicleAlive(record)
    if type(record) ~= 'table' then return false end
    local entity = record.entity
    if type(entity) ~= 'number' then
        if type(record.netId) ~= 'number' then return false end
        entity = NetworkGetEntityFromNetworkId(record.netId)
    end
    return type(entity) == 'number' and entity ~= 0 and DoesEntityExist(entity) == true
end

--- 客户端生成结果回报（由 net event handler 转进 custom-vehicles 的模块）。
--- 鉴权：只按调用方 `source` 解析 citizenid；requestId 必须命中该玩家自己 pending 的请求；
--- 实体存在 / 载具类型 / taxi 模型 / 所选车位 8 m 的复验全部在模块里完成。
---@param src number
---@param requestId string
---@param spawnOk boolean
---@param netId number|nil
---@param reason string|nil
---@return boolean handled
---@return string|nil code
function TaxiTrip.HandleShiftSpawnResult(src, requestId, spawnOk, netId, reason)
    local source = tonumber(src)
    local Player = source and getPlayer(source) or nil
    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end
    local citizenid = Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'no_citizenid' end

    local ok, handled, code = pcall(function()
        return exports['custom-vehicles']:HandleSpawnResult(
            source, citizenid, requestId, spawnOk == true, netId, reason)
    end)
    if not ok then
        print(('[taxi] 发车失败 cid=%s 原因=spawn_module_unavailable err=%s'):format(
            maskCitizenid(citizenid), tostring(handled)))
        failShiftSpawn(citizenid, 'spawn_module_unavailable')
        return false, 'spawn_module_unavailable'
    end
    return handled == true, code
end

--- 报到发车：调用 custom-vehicles 的可复用生成模块，在固定车位里挑第一个空的。
--- 幂等：已有存活班次车或正在等客户端回报时直接返回，不请求第二辆。
--- 成功/失败都由模块的 cb 收口；模块内部等实体最多 15 s（非阻塞 SetTimeout 链）。
---@param citizenid string
---@return boolean ok
---@return string|nil reason already_spawned / bad_citizenid / no_player / no_depot / no_cab_spawns / pending
function TaxiTrip.SpawnShiftTaxi(citizenid)
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end
    -- 新班次要用新的到点判定；上一次超时的「只失败一次」标记不能拖到这一班。
    ShiftExpiredNotified[citizenid] = nil

    local existing = ShiftVehicles[citizenid]
    -- 僵尸/重建发车时押金已经收过：沿用，不能重复扣。
    local carriedDeposit = 0
    if type(existing) == 'table' and existing.depositState == 'held' then
        carriedDeposit = math.max(0, math.floor(tonumber(existing.deposit) or 0))
    end
    if type(existing) == 'table' and (existing.pending == true or shiftVehicleAlive(existing)) then
        -- 2026-12-06 真机：这条早退是静默的，玩家看到的是「车没出来、也没日志」。
        -- pending 超过模块窗口（25 s）视为僵尸记录：清掉重发，而不是让玩家干等。
        local age = os.time() - (tonumber(existing.spawnedAt) or 0)
        local stale = existing.pending == true and age > 25
        if not stale then
            print(('[taxi] 发车跳过 cid=%s 原因=already_spawned pending=%s 年龄=%ds 车牌=%s'):format(
                maskCitizenid(citizenid), tostring(existing.pending == true), age,
                tostring(existing.plate)))
            return true, 'already_spawned'
        end
        print(('[taxi] 发车清理僵尸记录 cid=%s 车牌=%s 年龄=%ds'):format(
            maskCitizenid(citizenid), tostring(existing.plate), age))
        if type(existing.plate) == 'string' and existing.plate ~= '' then
            pcall(function() exports['custom-vehicles']:DeleteVehicleByPlate(existing.plate) end)
        end
    end

    local Player = getPlayer(nil, citizenid)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    if not source or source <= 0 then
        failShiftSpawn(citizenid, 'no_player')
        return false, 'no_player'
    end
    local depot = shiftDepot()
    if not depot then
        failShiftSpawn(citizenid, 'no_depot')
        return false, 'no_depot'
    end
    local cabSpawns = shiftCabSpawns()
    if #cabSpawns == 0 then
        failShiftSpawn(citizenid, 'no_cab_spawns')
        return false, 'no_cab_spawns'
    end

    -- #533 押金：报到发车时收现金。已有班次（carriedDeposit > 0）不重复收。
    if carriedDeposit <= 0 then
        local deposit = shiftDeposit()
        local paid, shortfall = takeShiftDeposit(citizenid, deposit)
        if not paid then
            return false, 'deposit_missing', shortfall
        end
        carriedDeposit = deposit
    end

    local cfg = TaxiTrip.Config.shift
    ShiftSpawnSeq = ShiftSpawnSeq + 1
    local plate = ('%s%05d'):format(cfg.platePrefix, ShiftSpawnSeq % 100000)

    local record = {
        plate = plate,
        spawnedAt = os.time(),
        pending = true,
        depot = depot,
        cabSpawns = cabSpawns,
        deposit = carriedDeposit,
        depositState = carriedDeposit > 0 and 'held' or 'none',
    }
    ShiftVehicles[citizenid] = record
    -- 交班时限（#533）：到点仍未收班 → 押金没收 + 回收 + 任务 failed。
    TaxiTrip.ScheduleShiftDeadline(citizenid, record)

    local function onSpawnResult(spawnOk, plateOrReason, netId, info)
        local record = ShiftVehicles[citizenid]
        -- 只认当前这次发车：旧请求被 superseded / 玩家已经收车时不要再改状态。
        -- 如果车已经生成出来但记录没了，按车牌删掉，避免孤儿。
        if type(record) ~= 'table' or record.plate ~= plate then
            if spawnOk == true then
                pcall(function() exports['custom-vehicles']:DeleteVehicleByPlate(plate) end)
            end
            return
        end
        if spawnOk ~= true then
            failShiftSpawn(citizenid, tostring(plateOrReason or 'spawn_failed'))
            return
        end

        -- 模块已经在回调前发好临时钥匙；这里只登记实体会话（任务结束统一回收）。
        record.pending = false
        record.netId = tonumber(netId) or 0
        record.entity = info and info.entity or nil
        record.bay = info and info.spotIndex or nil
        record.requestId = info and info.requestId or nil
        if QuestEntityRegistry ~= nil and QuestEntityRegistry.Register ~= nil then
            record.registered = pcall(QuestEntityRegistry.Register, citizenid, SHIFT_QUEST_ID,
                'shift_taxi', record.netId, {
                    model = cfg.model,
                    recyclePolicy = 'on_quest_end',
                }) == true
        end

        local depotNow = record.depot or depot
        print(('[taxi] 发车 cid=%s 车位=%d 车牌=%s 车行=(%.0f,%.0f,%.0f) 钥匙=%s'):format(
            maskCitizenid(citizenid), record.bay or 0, record.plate,
            depotNow.x, depotNow.y, depotNow.z,
            info and info.keyOk and 'ok' or 'none'))
    end

    local called, sent, sendReason = pcall(function()
        return exports['custom-vehicles']:SpawnAtSpots(cfg.model, cabSpawns, {
            source = source,
            citizenid = citizenid,
            plate = plate,
            requestEvent = 'taxi:client:state',   -- 复用既有下行事件，不新增 net event
            phase = 'spawn_taxi',
            requestExtra = {
                visible = false,
                role = 'driver',
                mode = 'shift',
                title = '出租车 · 班次',
                detail = '正在准备班次车辆…',
                depot = { x = depot.x, y = depot.y, z = depot.z },
                cab_spawns = cabSpawns,
            },
            radius = cfg.spotRadiusM,
            verifyRadius = cfg.cabBayRadiusM,
            timeoutMs = cfg.spawnTimeoutMs,
            verifyTimeoutMs = cfg.verifyTimeoutMs,
            pollMs = cfg.entityPollMs,
        }, onSpawnResult)
    end)
    if not called then
        print(('[taxi] 发车失败 cid=%s 原因=spawn_module_unavailable err=%s'):format(
            maskCitizenid(citizenid), tostring(sent)))
        failShiftSpawn(citizenid, 'spawn_module_unavailable')
        return false, 'spawn_module_unavailable'
    end
    if sent == false then return false, sendReason end
    return true, 'pending'
end

--- 收车（#533）。三件事一次做完：押金按结局结算 → 服务端删实体 → 客户端清本地引用。
--- 实体删除优先交给 entity-registry；注册表不可用 / 这辆车没登记成功（pending、Register 失败）
--- 时兜底按 entity/netId 直删，再按车牌扫一遍（客户端可能已经创建、服务端还没看到）。
--- 两侧都要清：只删服务端，玩家客户端上本地创建的那辆会变成「幽灵车」。
---@param citizenid string
---@param reason string|nil shift_complete / shift_abandoned / shift_timeout_forfeit / player_dropped
---@return boolean ok
---@return string|nil reason
function TaxiTrip.ReleaseShiftTaxi(citizenid, reason)
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end
    local record = ShiftVehicles[citizenid]
    if not record then return false, 'not_spawned' end
    ShiftVehicles[citizenid] = nil
    local releaseReason = tostring(reason or 'shift_end')

    -- 押金先结算：退/没收都只发生一次（记录已从表里摘掉）。
    settleShiftDeposit(citizenid, record, releaseReason)

    local sourceKind = 'fallback'
    local recycled = false
    if record.registered == true and QuestEntityRegistry ~= nil
        and QuestEntityRegistry.ForceRecycleAll ~= nil then
        recycled = pcall(QuestEntityRegistry.ForceRecycleAll, citizenid, SHIFT_QUEST_ID)
        if recycled then sourceKind = 'registry' end
    end

    -- 注册表不可用，或它根本没登记过这辆车（Register 曾失败 / 还在 pending）时兜底直删。
    local entity = record.entity
    if type(entity) ~= 'number' and type(record.netId) == 'number' then
        entity = NetworkGetEntityFromNetworkId(record.netId)
    end
    local alive = type(entity) == 'number' and entity ~= 0 and DoesEntityExist(entity) == true
    if not recycled or alive then
        if alive then pcall(DeleteEntity, entity) end
        -- 按车牌再扫一遍：pending 记录没有 netId/entity，车可能已经在世界里。
        if type(record.plate) == 'string' and record.plate ~= '' then
            pcall(function() exports['custom-vehicles']:DeleteVehicleByPlate(record.plate) end)
        end
    end

    -- 客户端清本地引用：复用既有下行事件 taxi:client:state（不新增 net event）。
    -- 客户端收到 spawn_taxi_cleanup 会调 custom-vehicles:DespawnSpawned(plate, request_id)。
    local Player = getPlayer(nil, citizenid)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    sendState(source, {
        visible = false,
        role = 'driver',
        mode = 'shift',
        phase = 'spawn_taxi_cleanup',
        title = '出租车 · 班次',
        detail = '班次车辆已回收',
        plate = record.plate,
        request_id = record.requestId,
    })

    print(('[taxi] 回收 cid=%s 原因=%s 车牌=%s netId=%s 来源=%s'):format(
        maskCitizenid(citizenid), releaseReason, tostring(record.plate),
        tostring(record.netId or 0), sourceKind))
    return true, nil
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

--- 起步价 + 里程 + 等待（纯计算，玩家单/NPC 单共用同一套计价口径）。
---@param cfg table TaxiTrip.Config 或 TaxiTrip.Config.npc
---@param distanceM number
---@param waitSec number
---@return table { base, distance, wait, metered, distanceM, waitSec }
local function computeMetered(cfg, distanceM, waitSec)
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
        metered = money(base + distanceFare + waitFare),
        distanceM = dist,
        waitSec = wait,
    }
end

--- 车费（纯计算）：起步价含首 500 m，超出部分按 km 计；等待只收超过 60 s 的部分。
---@param distanceM number
---@param waitSec number
---@return table { base, distance, wait, total, distanceM, waitSec }
function TaxiTrip.ComputeFare(distanceM, waitSec)
    local metered = computeMetered(TaxiTrip.Config, distanceM, waitSec)
    return {
        base = metered.base,
        distance = metered.distance,
        wait = metered.wait,
        total = metered.metered,
        distanceM = metered.distanceM,
        waitSec = metered.waitSec,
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

--- 账单行（#522 / #534）：玩家单 5 行（无小费行），NPC 单 6 行（有小费）。
--- #534 的扣减行只在真的扣了钱时出现（正常单仍是 6 行）：
---   * 绕路扣减 / 超时扣减：`distance` 行显示原始里程费，扣减行把它压到计费里程；
---   * 准时奖励：不新增行，直接在小费行标注 ×1.25（账单行数保持稳定）。
--- 金额口径由调用方算好；这里只负责行顺序/标签/正负号。
---@param kind string 'player'|'npc'
---@param fare table { base, distance, distanceGross, wait, tip, commission, ... }
---@return table[]
local function buildFareRows(kind, fare)
    local distanceGross = fare.distanceGross
    if distanceGross == nil then distanceGross = fare.distance end
    local rows = {
        { id = 'base', label = '起步价（含首 500 m）', amount = fare.base, kind = 'in' },
        { id = 'distance', label = '里程费', amount = distanceGross, kind = 'in' },
        { id = 'wait', label = '等待费', amount = fare.wait, kind = 'in' },
    }
    if kind == 'npc' then
        if (tonumber(fare.detourDeduction) or 0) > 0 then
            rows[#rows + 1] = {
                id = 'detour_deduction', label = '绕路扣减',
                amount = -money(fare.detourDeduction), kind = 'out',
            }
        end
        if (tonumber(fare.timeDeduction) or 0) > 0 then
            rows[#rows + 1] = {
                id = 'time_deduction', label = '超时扣减',
                amount = -money(fare.timeDeduction), kind = 'out',
            }
        end
        rows[#rows + 1] = {
            id = 'tip',
            label = fare.tipBonus and '小费（准时奖励 ×1.25）' or '小费',
            amount = fare.tip, kind = 'in',
        }
        rows[#rows + 1] = {
            id = 'commission', label = '平台抽成（15% · 车费）',
            amount = -fare.commission, kind = 'out',
        }
    else
        rows[#rows + 1] = {
            id = 'commission', label = '平台抽成（15%）',
            amount = -fare.commission, kind = 'out',
        }
    end
    rows[#rows + 1] = { id = 'tax', label = '税（0% · 未启用）', amount = 0, kind = 'out', muted = true }
    return rows
end

--- NPC 订单计费（纯函数）：起步 + 里程 + 等待 + 小费 − 抽成 − 税。
--- 抽成只算车费（不含小费）；按「分」结算，保证 司机净额 + 市政抽成 == 账单总额。
---
--- #534 的可选口径（opts 不传就完全保持旧行为，玩家单不受影响）：
---   opts.referenceM  参考里程（上车点→目的地直线 × refRoadFactor）
---   opts.elapsedSec  本单实际用时（计费开始 → 到达）
---   opts.tripId      超上限告警用
---   opts.waitSource  'boarding'|'traffic'（只进回执，不参与金额）
---@param distanceM number 司机真实行驶距离（服务端采样）
---@param waitSec number 停车等待秒数
---@param opts table|nil
---@return table
function TaxiTrip.ComputeNpcFare(distanceM, waitSec, opts)
    opts = type(opts) == 'table' and opts or {}
    local cfg = TaxiTrip.Config.npc
    local dist = math.max(0, tonumber(distanceM) or 0)
    local wait = math.max(0, tonumber(waitSec) or 0)
    local referenceM = tonumber(opts.referenceM)
    if referenceM and referenceM <= 0 then referenceM = nil end
    local elapsedSec = tonumber(opts.elapsedSec)

    -- 期望时长 = 45 + 参考里程 / 12；容差 ×1.5；超过「上限」×2 按取消处理。
    local expectedSec, timeLimitSec, cancelLimitSec
    if referenceM then
        expectedSec = cfg.expectedBaseSec + referenceM / cfg.expectedSpeedMps
        timeLimitSec = expectedSec * cfg.timeTolerance
        cancelLimitSec = timeLimitSec * cfg.timeCancelFactor
    end
    local timeoutCancelled = elapsedSec ~= nil and cancelLimitSec ~= nil
        and elapsedSec > cancelLimitSec
    local baseOnly = timeoutCancelled or opts.baseOnly == true

    -- 计费里程：绕路超出参考 ×1.6 的部分不计费；超时再按参考里程封顶。
    local billable = dist
    local afterDetour = dist
    if not baseOnly and referenceM then
        local detourCap = referenceM * cfg.detourFactorMax
        if dist > detourCap then afterDetour = detourCap end
        billable = afterDetour
        if elapsedSec and timeLimitSec and elapsedSec > timeLimitSec and billable > referenceM then
            billable = referenceM
        end
    end
    if baseOnly then
        afterDetour, billable = 0, 0
    end

    local function distanceFee(metres)
        return money(math.max(0, metres - cfg.baseDistanceM) / 1000 * cfg.perKm)
    end
    local rawDistance = distanceFee(dist)
    local detourDeduction = money(rawDistance - distanceFee(afterDetour))
    local timeDeduction = money(distanceFee(afterDetour) - distanceFee(billable))
    if detourDeduction < 0 then detourDeduction = 0 end
    if timeDeduction < 0 then timeDeduction = 0 end
    local distance = distanceFee(billable)
    if baseOnly then
        rawDistance, detourDeduction, timeDeduction, distance = 0, 0, 0, 0
    end

    local base = money(cfg.baseFare)
    local waitFare = baseOnly and 0
        or money(math.max(0, wait - cfg.freeWaitSec) * cfg.waitPerSec)

    -- 小费按计费里程（被扣掉的绕路/超时里程不再放大费）。
    -- 提前送达：早于期望 ×0.7 且实际里程 ≤ 参考 ×1.1 → ×1.25，最终小费封顶 $150。
    local tip = 0
    local tipBase = 0
    local tipBonus = false
    if not baseOnly then
        local tipRatio = 0
        local tipSpan = cfg.tipFullAtM - cfg.destMinM
        if tipSpan > 0 then tipRatio = (billable - cfg.destMinM) / tipSpan end
        if tipRatio < 0 then tipRatio = 0 end
        if tipRatio > 1 then tipRatio = 1 end
        tipBase = money(cfg.tipMin + (cfg.tipMax - cfg.tipMin) * tipRatio)
        local early = referenceM and elapsedSec and expectedSec
            and elapsedSec < expectedSec * cfg.earlyTimeRatio
            and dist <= referenceM * cfg.earlyDistanceRatio
        if early then
            tipBonus = true
            tip = math.min(money(tipBase * cfg.earlyTipMultiplier), money(cfg.earlyTipCap))
        else
            tip = tipBase
        end
    end

    local metered = money(base + distance + waitFare)
    local total = money(metered + tip)

    -- 单趟上限保护（#534 第 5 条）：超出打告警并封顶，不静默发钱。
    local cap = tonumber(cfg.maxTripTotal) or 0
    if cap > 0 and total > cap then
        local before = total
        print(('[taxi] ⚠️ 单趟金额超上限 trip=%s 原总额=$%s 上限=$%s'):format(
            tostring(opts.tripId or '--'), tostring(before), tostring(cap)))
        -- 先减小费，再减里程费，最后减等待费；起步价不动。
        local overflow = money(before - cap)
        local tipCut = math.min(tip, overflow)
        tip = money(tip - tipCut)
        overflow = money(overflow - tipCut)
        local distanceCut = math.min(distance, overflow)
        distance = money(distance - distanceCut)
        overflow = money(overflow - distanceCut)
        local waitCut = math.min(waitFare, overflow)
        waitFare = money(waitFare - waitCut)
        metered = money(base + distance + waitFare)
        total = money(metered + tip)
    end

    -- 账单里「里程费」显示原始值，扣减行把差额扣掉；这样 rows 求和 == 净额。
    local distanceGross = money(distance + detourDeduction + timeDeduction)

    local meteredCents = math.floor(metered * 100 + 0.5)
    local totalCents = math.floor(total * 100 + 0.5)
    local commissionCents = math.floor(meteredCents * cfg.commissionRate + 0.5)
    if commissionCents < 0 then commissionCents = 0 end
    if commissionCents > totalCents then commissionCents = totalCents end
    local netCents = totalCents - commissionCents
    local commission = commissionCents / 100

    return {
        rows = buildFareRows('npc', {
            base = base,
            distance = distance,
            distanceGross = distanceGross,
            wait = waitFare,
            tip = tip,
            commission = commission,
            detourDeduction = detourDeduction,
            timeDeduction = timeDeduction,
            tipBonus = tipBonus,
        }),
        base = base,
        distance = distance,
        distanceGross = distanceGross,
        wait = waitFare,
        tip = tip,
        tipBase = tipBase,
        tipBonus = tipBonus,
        commission = commission,
        tax = 0,
        metered = metered,
        total = total,
        net = netCents / 100,
        distanceM = dist,
        billableM = billable,
        waitSec = wait,
        driverCents = netCents,
        cityCents = commissionCents,
        totalCents = totalCents,
        referenceM = referenceM,
        expectedSec = expectedSec,
        timeLimitSec = timeLimitSec,
        elapsedSec = elapsedSec,
        detourRatio = referenceM and (dist / referenceM) or nil,
        detourDeduction = detourDeduction,
        timeDeduction = timeDeduction,
        timeoutCancelled = timeoutCancelled,
        cancelled = timeoutCancelled or opts.baseOnly == true,
        waitSource = opts.waitSource,
    }
end

--- 统一结算（#522）：扣款/入账/市政抽成/回执/`[taxi] 结算` 日志/QuestSettle 只有这一份实现。
--- 玩家单：乘客先付、司机后收 bank；NPC 单：系统直接付司机 cash。
--- opts 只放两条路径真正不同的输入；账户/文案/幂等键按 kind 与 target 派生。
---@param kind string 'player'|'npc'
---@param ownerCid string
---@param orderId string
---@param fare table { base, distance, wait, tip, commission, total, net }
---@param opts table {
---   target table|nil, payer table|nil, payee table|nil,
---   logCid string|nil, issueCid string|nil, settleKey string|nil,
---   cityRef string|nil, questTitle string|nil, payoutAccount string|nil, payoutReason string|nil,
---   minutes number|nil, distanceM number|nil, waitSec number|nil,
---   reason string|nil, baseOnly boolean|nil,
---   eventBeforeLog boolean|nil, onPaid fun(paid:boolean)|nil,
--- }
---@return table receipt
local function settleOrder(kind, ownerCid, orderId, fare, opts)
    opts = opts or {}
    local isNpc = kind == 'npc'
    local target = opts.target
    local payee = opts.payee
    if payee == nil and target then payee = getPlayer(target.driverSrc, target.driverCid) end
    local logCid = opts.logCid or (target and (target.driverCid or target.passengerCid)) or ownerCid
    local settleKey = opts.settleKey or (isNpc
        and ('%s:npc:%s'):format(SETTLE_QUEST_ID, orderId)
        or ('%s:trip:%s'):format(SETTLE_QUEST_ID, orderId))
    local cityRef = opts.cityRef or (isNpc
        and ('taxi_npc_commission:%s'):format(orderId)
        or ('taxi_commission:%s'):format(orderId))
    local payoutAccount = opts.payoutAccount or (isNpc and 'cash' or 'bank')
    local payoutReason = opts.payoutReason or (isNpc and 'taxi-npc-fare' or 'taxi-fare-payout')
    local minutes, distanceM, waitSec = opts.minutes, opts.distanceM, opts.waitSec
    if target then
        if minutes == nil then
            minutes = math.max(0, math.floor(
                ((target.endedAt or os.time()) - (target.startedAt or target.endedAt or os.time())) / 60))
        end
        if distanceM == nil then distanceM = math.floor((target.distanceM or 0) + 0.5) end
        if waitSec == nil then waitSec = math.floor((target.waitSec or 0) + 0.5) end
    end

    local receipt = {
        rows = buildFareRows(kind, fare),
        net = fare.net,
        gross = fare.total,
        taxRate = 0,
        cashInHand = fare.net,
        context = {
            quest_title = opts.questTitle or (isNpc and '出租车 NPC 行程' or '出租车行程'),
            billable = true,
            minutes = minutes or 0,
            distance_m = distanceM or 0,
            wait_sec = waitSec or 0,
            reason = opts.reason or 'completed',
            -- #534 第 4 条：接客前（boarding）不计等待，接客后（traffic）才计。
            wait_source = opts.waitSource or 'traffic',
        },
    }
    if isNpc then
        receipt.context.mode = 'npc'
        receipt.context.tip = fare.tip
        receipt.context.tip_base = fare.tipBase
        receipt.context.tip_bonus = fare.tipBonus and 'early' or nil
        receipt.context.commission = fare.commission
        receipt.context.reference_m = fare.referenceM
        receipt.context.expected_sec = fare.expectedSec
        receipt.context.time_limit_sec = fare.timeLimitSec
        receipt.context.detour_ratio = fare.detourRatio
        receipt.context.detour_deduction = fare.detourDeduction
        receipt.context.time_deduction = fare.timeDeduction
        receipt.context.timeout_cancelled = fare.timeoutCancelled
        receipt.commission = fare.commission
    end
    receipt.context.cancelled = opts.baseOnly == true

    local paid = false
    if isNpc then
        paid = payee ~= nil
            and callPlayer(payee, 'AddMoney', payoutAccount, fare.net, payoutReason) == true
    elseif opts.payer then
        paid = callPlayer(opts.payer, 'RemoveMoney', 'bank', fare.total, 'taxi-fare')
        if not paid then
            -- 银行不足时允许现金：车费本身是合法的 RP 交易，不应只有一种支付方式。
            paid = callPlayer(opts.payer, 'RemoveMoney', 'cash', fare.total, 'taxi-fare')
        end
    end

    if paid then
        if not isNpc and payee then
            callPlayer(payee, 'AddMoney', payoutAccount, fare.net, payoutReason)
        end
        local rep = math.ceil(fare.net / 10)
        if rep > 0 and payee and payee.Functions ~= nil then
            pcall(payee.Functions.AddRep, 'taxi', rep)
        end
        depositCity(fare.commission, cityRef)
    else
        -- 付不出来：行程照常结束，但不给司机发钱（否则等于印钞）。
        receipt.net = 0
        receipt.gross = 0
        receipt.cashInHand = 0
        receipt.context.unpaid = true
    end

    local function issue()
        if type(QuestSettle) == 'table' and type(QuestSettle.Issue) == 'function' then
            local issued = QuestSettle.Issue(opts.issueCid or ownerCid, SETTLE_QUEST_ID,
                settleKey, receipt)
            if issued then receipt = issued end
        end
    end

    -- 日志只在每个节点打一行；顺序与重构前一致（玩家：事件→日志→回执；NPC：回执→日志→事件）。
    -- #534 的口径字段（等待来源 / 绕路系数 / 准时奖励 / 超时取消）追加在同一行，不多打日志。
    local logExtras = { '等待来源=' .. tostring(opts.waitSource or 'traffic') }
    if isNpc then
        local ref = tonumber(fare.referenceM)
        if ref and ref > 0 and tonumber(fare.distanceM) then
            logExtras[#logExtras + 1] = ('绕路系数=%.2f'):format(tonumber(fare.distanceM) / ref)
        end
        if fare.tipBonus then logExtras[#logExtras + 1] = '准时奖励=true' end
        if fare.timeoutCancelled then logExtras[#logExtras + 1] = '超时取消=true' end
    end
    if isNpc then issue() end
    if opts.eventBeforeLog and opts.onPaid then opts.onPaid(paid) end
    logSettlement(kind, logCid, orderId, fare.base, fare.distance, fare.wait,
        isNpc and fare.tip or 0, fare.commission, receipt.net,
        paid and fare.commission or 0, table.concat(logExtras, ' '))
    if not isNpc then issue() end
    if not opts.eventBeforeLog and opts.onPaid then opts.onPaid(paid) end
    return receipt
end

--- 接客校验（纯函数）：车距上车点 ≤ 8 m 且速度 < 2 m/s。
---@param distanceM number
---@param speedMps number
---@return boolean
function TaxiTrip.CanStartNpcPickup(distanceM, speedMps)
    local cfg = TaxiTrip.Config.npc
    local distance = tonumber(distanceM)
    local speed = tonumber(speedMps)
    if not distance or not speed then return false end
    return distance <= cfg.pickupRadiusM and speed < cfg.minSpeedMps
end

--- 到达校验（纯函数）：车距目的地 ≤ 15 m 且速度 < 2 m/s。
---@param distanceM number
---@param speedMps number
---@return boolean
function TaxiTrip.CanFinishNpcFare(distanceM, speedMps)
    local cfg = TaxiTrip.Config.npc
    local distance = tonumber(distanceM)
    local speed = tonumber(speedMps)
    if not distance or not speed then return false end
    return distance <= cfg.arriveRadiusM and speed < cfg.minSpeedMps
end

--- 车里有多少个非玩家乘客（#531 计费门闩，纯函数）。
--- seatCount 是乘客座数量（不含驾驶座 -1），seatPed(seat) 返回该座位的 ped handle，
--- isPlayer(ped) 判断该 ped 是否在线玩家。扫描范围只到 seatCount-1。
---@param seatCount number
---@param seatPed fun(seat:number):number
---@param isPlayer fun(ped:number):boolean
---@return number
function TaxiTrip.CountNpcPassengers(seatCount, seatPed, isPlayer)
    local seats = math.floor(tonumber(seatCount) or 0)
    if seats <= 0 then return 0 end
    local count = 0
    for seat = 0, seats - 1 do
        local ok, ped = pcall(seatPed, seat)
        local handle = ok and tonumber(ped) or 0
        if handle and handle ~= 0 then
            local okPlayer, player = pcall(isPlayer, handle)
            if not (okPlayer and player == true) then count = count + 1 end
        end
    end
    return count
end

--- 地址条目归一化：address_pools.lua 的形状是 { coords = {x,y,z}, label, district }。
---@param address table|nil
---@return table|nil { coords = {x,y,z}, label = string, district = string|nil }
local function normalizeAddress(address)
    if type(address) ~= 'table' or type(address.coords) ~= 'table' then return nil end
    local x = tonumber(address.coords.x)
    local y = tonumber(address.coords.y)
    if not x or not y then return nil end
    return {
        coords = { x = x, y = y, z = tonumber(address.coords.z) or 0.0 },
        label = tostring(address.label or '未命名地址'),
        district = address.district,
    }
end

--- 地址按到 origin 的距离升序排列（纯函数；测试直接喂地址表）。
---@param addresses table[]
---@param origin table|vector3
---@return table[] { { coords, label, district, distance }, ... }
function TaxiTrip.RankAddresses(addresses, origin)
    local ranked = {}
    for _, address in ipairs(addresses or {}) do
        local item = normalizeAddress(address)
        if item then
            item.distance = shiftPointDistance(item.coords, origin)
            ranked[#ranked + 1] = item
        end
    end
    table.sort(ranked, function(a, b) return a.distance < b.distance end)
    return ranked
end

--- 上车点：距司机 100–300 m 的地址取最近 N 个随机；全超范围取最近的一个。
--- 不再使用随机角度采样 —— 那种点会落在水里/海滩上（#526 真机）。
---@param addresses table[]
---@param origin table|vector3
---@param minM number|nil
---@param maxM number|nil
---@param samples number|nil
---@return table|nil { coords, label, district, distance }
---@return string|nil reason
function TaxiTrip.SelectPickupAddress(addresses, origin, minM, maxM, samples)
    local cfg = TaxiTrip.Config.npc
    local low = tonumber(minM) or cfg.pickupMinM
    local high = tonumber(maxM) or cfg.pickupMaxM
    local limit = math.max(1, tonumber(samples) or cfg.pickupSamples or 5)
    local ranked = TaxiTrip.RankAddresses(addresses, origin)
    if #ranked == 0 then return nil, 'no_addresses' end
    local inRange = {}
    for _, item in ipairs(ranked) do
        if item.distance >= low and item.distance <= high then
            inRange[#inRange + 1] = item
            if #inRange >= limit then break end
        end
    end
    if #inRange > 0 then return inRange[math.random(1, #inRange)] end
    return ranked[1]
end

--- 目的地：距上车点 1.5–6 km 的地址取最近 N 个随机；全超范围取最远的一个。
---@param addresses table[]
---@param origin table|vector3
---@param minM number|nil
---@param maxM number|nil
---@param samples number|nil
---@return table|nil { coords, label, district, distance }
---@return string|nil reason
function TaxiTrip.SelectDestinationAddress(addresses, origin, minM, maxM, samples)
    local cfg = TaxiTrip.Config.npc
    local low = tonumber(minM) or cfg.destMinM
    local high = tonumber(maxM) or cfg.destMaxM
    local limit = math.max(1, tonumber(samples) or cfg.destSamples or 3)
    local ranked = TaxiTrip.RankAddresses(addresses, origin)
    if #ranked == 0 then return nil, 'no_addresses' end
    local inRange = {}
    for _, item in ipairs(ranked) do
        if item.distance >= low and item.distance <= high then
            inRange[#inRange + 1] = item
            if #inRange >= limit then break end
        end
    end
    if #inRange > 0 then return inRange[math.random(1, #inRange)] end
    return ranked[#ranked]
end

--- 采样一段：先按**隐含速度**判瞬移，再判速度（< 2 m/s 不计里程、计入等待）。
--- 隐含速度 = distance / delta。不能用固定米数：5 s 采样下市区 15–30 m/s 的正常
--- 行驶就是 75–150 m，固定 50 m 阈值会把正常里程整段丢掉（#526 真机 191 s 只累 6 m）。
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
    local implied = (delta > 0) and (distance / delta) or distance
    if implied > cfg.maxPlausibleMps then return 'teleport' end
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

--- 统一阶段迁移（#522）：合法校验 + 状态赋值 + 进入回调（endedAt/startedAt）+ 日志。
--- 玩家单与 NPC 单共用同一形状，差异全部放进 ctx。
--- 推送仍留在调用方：完成态的 detail 要读结算后的 receipt，必须晚于 settleOrder。
---@param order table
---@param to string
---@param ctx table {
---   transition fun(order,to):boolean,string|nil,
---   enter fun(order,to)|nil,
---   log fun(order,to)|nil,
--- }
---@return boolean ok
---@return string|nil code
local function applyOrderPhase(order, to, ctx)
    local ok, code = ctx.transition(order, to)
    if not ok then return false, code or 'illegal_transition' end
    if ctx.enter then ctx.enter(order, to) end
    if ctx.log then ctx.log(order, to) end
    return true, nil
end

--- 进入完成态：写 endedAt，返回用时秒数（玩家单/NPC 单共用）。
---@param order table
---@return number elapsedSec
local function enterCompleted(order)
    order.endedAt = os.time()
    return math.max(1, (order.endedAt or os.time()) - (order.startedAt or order.endedAt or os.time()))
end

--- 进入计费态：写 startedAt/lastSampleAt（玩家单/NPC 单共用）。
---@param order table
local function enterStarted(order)
    order.startedAt = os.time()
    order.lastSampleAt = order.startedAt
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

--- 班次起点：优先 quest.started_at（与 IsDriverOnShift 的到点判据同源）；缺失时用内存兜底。
---@param citizenid string
---@return number
local function shiftStartedAt(citizenid)
    for _, quest in ipairs(activeQuestsFor(citizenid)) do
        if type(quest) == 'table' and quest.quest_id == SHIFT_QUEST_ID then
            local started = parseStartedAt(quest.started_at)
            if started then return started end
            break
        end
    end
    local fallback = ShiftStarted[citizenid]
    if not fallback then
        fallback = os.time()
        ShiftStarted[citizenid] = fallback
    end
    return fallback
end

--- 交班时限（#533）：排一次性 SetTimeout。回调先核对「还是不是这一班」
---（记录身份），玩家提前收班 / 放弃 / 换班后旧定时器不会误杀新班次。
---@param citizenid string
---@param record table
function TaxiTrip.ScheduleShiftDeadline(citizenid, record)
    local minutes = maxShiftMinutes()
    if minutes <= 0 or type(record) ~= 'table' or type(SetTimeout) ~= 'function' then return end
    local started = shiftStartedAt(citizenid)
    record.shiftStartedAt = started
    local delayMs = math.max(0, (started + minutes * 60) - os.time()) * 1000
    SetTimeout(delayMs, function()
        if ShiftVehicles[citizenid] ~= record then return end
        TaxiTrip.HandleShiftTimeout(citizenid)
    end)
end

--- 交班时限到点（#533）：押金没收 + 双侧回收 + 任务 failed。幂等。
--- 必须先 ReleaseShiftTaxi 再 FailQuest：反过来 onQuestFailed 会先按 shift_failed
--- 把押金退回去，超时没收就不成立。
---@param citizenid string
---@return boolean handled true = 确实结束了一个在途班次
function TaxiTrip.HandleShiftTimeout(citizenid)
    if type(citizenid) ~= 'string' or citizenid == '' then return false end
    local record = ShiftVehicles[citizenid]
    local handled = type(record) == 'table'
    local firstNotice = not ShiftExpiredNotified[citizenid]
    if handled then
        if firstNotice then
            print(('[taxi] 班次超时 cid=%s 车牌=%s'):format(
                maskCitizenid(citizenid), tostring(record.plate)))
        end
        ShiftExpiredNotified[citizenid] = true
        TaxiTrip.ReleaseShiftTaxi(citizenid, 'shift_timeout_forfeit')
        TaxiTrip.EndNpcShift(citizenid, 'shift_timeout_forfeit')
    end
    local Player = getPlayer(nil, citizenid)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    -- 只失败一次：定时器、IsDriverOnShift、资源重启兜底可能都走到这里。
    if firstNotice and source and source > 0 and type(QuestManager) == 'table'
        and type(QuestManager.FailQuest) == 'function' then
        ShiftExpiredNotified[citizenid] = true
        pcall(QuestManager.FailQuest, source, SHIFT_QUEST_ID, 'shift_timeout')
    end
    return handled
end

--- 这个玩家现在是不是「在班」taxi 司机（#522 起不看 job.name / onduty）：
--- ① taxi_shift 进行中且停在接单步骤；② 已发车（班次车还在）或玩家人在车里；
--- ③ 未超过 max_minutes。班次本身就是上班 —— 职业是 miner 也成立。
--- 到点判据对 step_serve_trips / step_return_depot 都生效（#533：到点必须收班）。
---@param source number
---@return boolean
---@return string|nil reason no_player / no_citizenid / shift_expired / no_vehicle / off_shift
function TaxiTrip.IsDriverOnShift(source)
    local Player = getPlayer(source)
    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end
    local citizenid = Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'no_citizenid' end

    for _, quest in ipairs(activeQuestsFor(citizenid)) do
        if type(quest) == 'table' and quest.quest_id == SHIFT_QUEST_ID then
            local started = parseStartedAt(quest.started_at)
            if not started then
                started = ShiftStarted[citizenid]
                if not started then
                    started = os.time()
                    ShiftStarted[citizenid] = started
                end
            end
            if os.time() - started > maxShiftMinutes() * 60 then
                -- 到点必须给玩家一条可恢复的路径：否则卡在 step_serve_trips /
                -- step_return_depot 既接不到单、也推进不了任务（软锁）。只处理一次。
                TaxiTrip.HandleShiftTimeout(citizenid)
                return false, 'shift_expired'
            end
            ShiftExpiredNotified[citizenid] = nil
            if quest.current_step ~= SHIFT_SERVE_STEP then
                return false, 'off_shift'
            end
            -- 资源重启会清空 QuestCache 的事件索引；在班司机第一次被查到时就重建，
            -- 否则「完成一趟 → 班次进度 +1」这条链在重启后静默断掉。
            if type(QuestCache) == 'table' and type(QuestCache.IndexEvent) == 'function' then
                QuestCache.IndexEvent(citizenid, SHIFT_QUEST_ID, SHIFT_SERVE_STEP, 'taxi_trip_completed')
            end

            -- #522/#526：班次车已发出、正在等客户端生成，或玩家已经坐进车里
            --（资源重启后班次车没了，玩家自己开车回来也算在班，避免卡死）。
            local shiftRecord = ShiftVehicles[citizenid]
            if shiftVehicleAlive(shiftRecord)
                or (type(shiftRecord) == 'table' and shiftRecord.pending == true) then
                return true, nil
            end
            local ped = GetPlayerPed(source)
            if ped and ped ~= 0 then
                local vehicle = GetVehiclePedIsIn(ped, false)
                if vehicle and vehicle ~= 0 then return true, nil end
            end
            return false, 'no_vehicle'
        end
    end
    return false, 'off_shift'
end

--- 真人乘客派单时，司机是否「忙到不能接」：
---   * 玩家行程（Trips）→ 忙；
---   * NPC 订单只有 on_trip 算忙；assigned 阶段可以被真人乘客抢单（NPC 让单）。
--- 这样 NPC 模式默认开着也不会让玩家叫车按钮变成摆设。
local function driverBusyForPlayerRide(citizenid)
    local orderId = ByDriver[citizenid]
    if not orderId then return false end
    local npcOrder = NpcOrders[orderId]
    if npcOrder then return npcOrder.state == 'on_trip' end
    return true
end

-- ==============================================================
-- 通知（服务端 → 客户端一律单播）
-- ==============================================================

sendState = function(source, payload)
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

--- 车牌（#532：HUD 的出租车身份信息）。拿不到就返回 nil，不编一个空字符串。
local function vehiclePlate(vehicle)
    if not vehicle or vehicle == 0 then return nil end
    local ok, plate = pcall(GetVehicleNumberPlateText, vehicle)
    if not ok or type(plate) ~= 'string' then return nil end
    local trimmed = plate:match('^%s*(.-)%s*$')
    if not trimmed or trimmed == '' then return nil end
    return trimmed
end

--- 玩家单的仪表读数（#532）：服务端算好原始数字，客户端只负责格式化显示。
--- 计费从 on_trip 才开始；接客阶段的当前车费一律 0，不显示一个还没产生的起步价。
local function rideMeter(trip)
    local distance = tonumber(trip.distanceM) or 0
    local waitSec = tonumber(trip.waitSec) or 0
    local fare = 0
    if trip.state == 'on_trip' or trip.state == 'completed' then
        fare = TaxiTrip.ComputeFare(distance, waitSec).total
    end
    local startedAt = tonumber(trip.startedAt)
    local elapsed = startedAt and math.max(0, os.time() - startedAt) or 0
    return {
        distance_m = math.floor(distance + 0.5),
        elapsed_sec = elapsed,
        fare = fare,
        plate = trip.plate,
    }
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
    local meter = rideMeter(trip)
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
            distance_m = meter.distance_m,
            elapsed_sec = meter.elapsed_sec,
            fare = meter.fare,
            plate = meter.plate,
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
            distance_m = meter.distance_m,
            elapsed_sec = meter.elapsed_sec,
            fare = meter.fare,
            plate = meter.plate,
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

--- 这个 ped 是不是在线玩家（服务端没有可靠的 IsPedAPlayer，直接比玩家 ped）。
local function isPlayerPed(ped)
    if not ped or ped == 0 then return false end
    local okPlayers, players = pcall(GetPlayers)
    if not okPlayers or type(players) ~= 'table' then return false end
    for _, playerId in ipairs(players) do
        local source = tonumber(playerId)
        if source and source > 0 then
            local okPed, playerPed = pcall(GetPlayerPed, source)
            if okPed and playerPed == ped then return true end
        end
    end
    return false
end

--- 司机车里现在有几个非玩家乘客（#531）：服务端可见的座位实体 + 玩家 ped 比对。
--- 座位数优先读 GetVehicleMaxNumberOfPassengers，读不到就按配置上限扫描。
local function npcPassengersIn(vehicle)
    if not vehicle or vehicle == 0 then return 0 end
    local cfg = TaxiTrip.Config.npc
    local seatCount = 0
    local okSeats, maxSeats = pcall(GetVehicleMaxNumberOfPassengers, vehicle)
    if okSeats and type(maxSeats) == 'number' and maxSeats > 0 then seatCount = maxSeats end
    if seatCount <= 0 then seatCount = tonumber(cfg.passengerSeatScan) or 8 end
    return TaxiTrip.CountNpcPassengers(seatCount, function(seat)
        local ok, ped = pcall(GetPedInVehicleSeat, vehicle, seat)
        if ok and type(ped) == 'number' then return ped end
        return 0
    end, isPlayerPed)
end

local function npcDistance(a, b)
    if not a or not b then return math.huge end
    local dx = (tonumber(a.x) or 0) - (tonumber(b.x) or 0)
    local dy = (tonumber(a.y) or 0) - (tonumber(b.y) or 0)
    local dz = (tonumber(a.z) or 0) - (tonumber(b.z) or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

--- 采样累加（#522 / #526）：玩家单/NPC 单共用 delta/距离/等待的计算与游标更新。
--- 计费全程只认**同一辆车**：换车后两段坐标不属于同一条轨迹，距离直接不算，
--- 只把游标挪到新车上，避免「上别人的车」把两辆车的位移拼成一段里程。
---@param target table trip / order
---@param vehicle number|nil 当前司机车辆（GetEntitySpeed 的来源）
---@param coords table
---@param speed number|nil
local function accumulateSample(target, vehicle, coords, speed)
    local now = os.time()
    local delta = math.max(1, now - (target.lastSampleAt or now - 5))
    if vehicle and vehicle ~= 0 and not target.vehicle then target.vehicle = vehicle end
    local sameVehicle = not target.vehicle or target.vehicle == vehicle
    local distance = 0
    if target.lastX and sameVehicle then
        distance = npcDistance(coords, { x = target.lastX, y = target.lastY, z = target.lastZ })
    end
    TaxiTrip.Accumulate(target, { distanceM = distance, speedMps = speed or 0, deltaSec = delta })
    target.lastX, target.lastY, target.lastZ = coords.x, coords.y, coords.z
    target.lastSampleAt = now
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
    if trip.driverCid then
        ByDriver[trip.driverCid] = nil
        -- 玩家行程结束后回到 NPC 模式（如果这位司机的班次还在）。
        if TaxiTrip.ResumeNpcOrders then
            TaxiTrip.ResumeNpcOrders(trip.driverCid)
        end
    end
    -- 保留终端状态的行程 10 分钟，供重复 complete 回同一张回执；之后释放内存。
    if SetTimeout then
        SetTimeout(10 * 60 * 1000, function() Trips[trip.id] = nil end)
    end
end

--- 玩家单特有分支（#522）：乘客扣款 + 司机 bank 入账 + 班次进度事件；其余交给 settleOrder。
---@param trip table
---@param reason string
---@param baseOnly boolean
---@return table receipt
local function finishPlayerTrip(trip, reason, baseOnly)
    local fare = TaxiTrip.ComputeFare(baseOnly and 0 or trip.distanceM, baseOnly and 0 or trip.waitSec)
    local split = TaxiTrip.SplitFare(fare.total)
    return settleOrder('player', trip.driverCid or trip.passengerCid or 'unknown', trip.id, {
        base = fare.base,
        distance = fare.distance,
        wait = fare.wait,
        tip = 0,
        commission = split.city,
        total = split.total,
        net = split.driver,
    }, {
        target = trip,
        payer = getPlayer(trip.passengerSrc, trip.passengerCid),
        -- 玩家单分钟数沿用旧口径（startedAt 缺失时不回落到 endedAt）。
        minutes = math.max(0, math.floor(
            ((trip.endedAt or os.time()) - (trip.startedAt or os.time())) / 60)),
        reason = reason,
        baseOnly = baseOnly,
        eventBeforeLog = true,
        onPaid = function(paid)
            -- 只有真正完成并付款的行程才推进班次（中途取消/付款失败不算「载客一趟」）。
            -- 必须确认司机当前就停在 step_serve_trips：custom_event 的反向索引在接任务时就建好了，
            -- 不看当前步骤的话，一个刚到场的司机也能被这条事件推过「报到」步骤。
            reportShiftPaid('player', trip, paid, baseOnly)
        end,
    })
end

local function beginTrip(trip)
    local ok = applyOrderPhase(trip, 'on_trip', {
        transition = TaxiTrip.Transition,
        enter = enterStarted,
        log = function(o) logTaxi('计费开始', 'player', o.driverCid, o.id, nil) end,
    })
    if not ok then return false, 'illegal_transition' end
    local vehicle, coords = readDriverVehicle(trip)
    if vehicle and vehicle ~= 0 then
        trip.vehicle = vehicle
        trip.plate = vehiclePlate(vehicle)
    end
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
        local vehicle, coords, speed = readDriverVehicle(trip)
        if not coords then
            TaxiTrip.Complete(tripId, 'vehicle_gone')
            return
        end
        accumulateSample(trip, vehicle, coords, speed)
        pushState(trip, 'passenger')
        pushState(trip, 'driver')
        scheduleTick(tripId, TaxiTrip.Config.sampleIntervalMs)
    end
end

-- ==============================================================
-- NPC 乘客（#518）：服务端状态机 + 结算（一次性 SetTimeout 链，不新开 while true）
-- ==============================================================

local function transitionNpc(order, to)
    if type(order) ~= 'table' then return false end
    local allowed = NPC_STATES[order.state]
    if not allowed or not allowed[to] then return false end
    order.state = to
    return true
end

local function npcCancelText(reason)
    if reason == 'pickup_timeout' then return '乘客等不及走了 · 3 分钟未到接客点' end
    if reason == 'player_priority' then return '有真人叫车 · NPC 订单已让出' end
    if reason == 'vehicle_gone' then return '车辆不在 · 订单已取消' end
    if reason == 'driver_dropped' then return '司机已断线 · 订单已取消' end
    if reason == 'npc_board_failed' then return '乘客没能上车 · 本单已取消（不计费）' end
    if reason == 'driver_cancelled' then return '订单已取消' end
    return '班次结束 · 已取消当前订单'
end

--- NPC 单的仪表读数（#532）：原始数字由服务端算，客户端只做格式化。
local function npcMeter(order, phase)
    local distance = tonumber(order.distanceM) or 0
    local waitSec = tonumber(order.waitSec) or 0
    local fare = 0
    if phase == 'on_trip' or phase == 'completed' then
        fare = TaxiTrip.ComputeNpcFare(distance, waitSec).total
    end
    local startedAt = tonumber(order.startedAt)
    local endedAt = tonumber(order.endedAt) or os.time()
    local elapsed = startedAt and math.max(0, endedAt - startedAt) or 0
    -- 目的地仍然只在计费开始后下发（接客阶段给司机看目的地会诱发挑单）。
    local showDestination = phase == 'on_trip' or phase == 'completed'
    return {
        distance_m = math.floor(distance + 0.5),
        elapsed_sec = elapsed,
        fare = fare,
        plate = order.plate,
        destination_label = showDestination and order.destinationLabel or nil,
    }
end

--- NPC 状态单播：复用 S4 的 taxi:client:state，不新增 net event。
--- 客户端只凭 mode='npc' 走 NPC 生命周期；玩家单的 payload 不带 mode。
local function pushNpcState(order, phase, detail, extra)
    if not order or not order.driverSrc then return end
    local meter = npcMeter(order, phase)
    local payload = {
        visible = true,
        role = 'driver',
        mode = 'npc',
        phase = phase,
        title = '出租车 · NPC 乘客',
        detail = detail or '',
        trip_id = order.id,
        pickup = order.pickup,
        passenger_name = order.passengerName,
        clear_npc = false,
        distance_m = meter.distance_m,
        elapsed_sec = meter.elapsed_sec,
        fare = meter.fare,
        plate = meter.plate,
        destination_label = meter.destination_label,
    }
    -- 接客阶段不把目的地发给客户端：避免司机看到里程后反复取消刷近单。
    if phase == 'on_trip' and order.destination then payload.destination = order.destination end
    if type(extra) == 'table' then
        for key, value in pairs(extra) do payload[key] = value end
    end
    sendState(order.driverSrc, payload)
end

local function releaseNpcOrder(order)
    if not order then return end
    if NpcByDriver[order.driverCid] == order.id then NpcByDriver[order.driverCid] = nil end
    if ByDriver[order.driverCid] == order.id then ByDriver[order.driverCid] = nil end
    -- 终端状态保留 10 分钟供诊断；内存里不无限增长。
    if SetTimeout then
        SetTimeout(10 * 60 * 1000, function() NpcOrders[order.id] = nil end)
    end
end

local function scheduleNpcTick(orderId, delayMs)
    if not SetTimeout then return end
    SetTimeout(delayMs or TaxiTrip.Config.npc.pickupPollMs, function()
        TaxiTrip.TickNpcOrder(orderId)
    end)
end

--- 取消 NPC 订单：不产生车费；只有 pickup_timeout 会扣 rep。
--- resume=false 用于「真人乘客抢单」和班次结束：不要让下一单马上回来。
--- silent=true 用于班次结束/断线：调用方统一发一条 shift_end 清理。
local function cancelNpcOrder(order, reason, penalty, resume, silent)
    if not order then return false, 'no_order' end
    if order.state == 'completed' or order.state == 'cancelled' then
        return false, 'already_finished'
    end
    local ok, code = applyOrderPhase(order, 'cancelled', {
        transition = transitionNpc,
        enter = function(o)
            o.endedAt = os.time()
            o.cancelReason = reason
        end,
        log = function(o)
            -- #534 第 4 条：没接到人之前的等待（boarding）不计费；接到人之后（traffic）才计。
            local waitSource = o.startedAt and 'traffic' or 'boarding'
            logTaxi('取消', 'npc', o.driverCid, o.id,
                '原因=' .. cancelReasonTag(reason) .. ' 等待来源=' .. waitSource)
        end,
    })
    if not ok then return false, code or 'illegal_transition' end
    releaseNpcOrder(order)

    local amount = math.abs(tonumber(penalty) or 0)
    if amount > 0 then
        local driver = getPlayer(order.driverSrc, order.driverCid)
        if driver and driver.Functions ~= nil then
            local ok = pcall(driver.Functions.AddRep, 'taxi', -amount)
            if not ok then
                print(('[taxi-trip] ⚠️ NPC 超时扣 rep 失败 order=%s'):format(tostring(order.id)))
            end
        end
    end

    if not silent then
        pushNpcState(order, 'cancelled', npcCancelText(reason), { clear_npc = true })
    end
    if resume ~= false then TaxiTrip.ResumeNpcOrders(order.driverCid) end
    return true
end

--- NPC 单特有分支（#522 / #534）：系统现金付司机、小费全额归司机；其余交给 settleOrder。
--- #534：把参考里程 / 实际用时传进纯计费函数；超 2 倍时长上限按取消（只收起步价、
--- 不给小费、不推进班次进度），所以 baseOnly 也要传给 reportShiftPaid。
---@param order table
---@param reason string|nil
---@param elapsedSec number|nil 计费开始 → 到达的秒数（enterCompleted 的返回值）
---@return table receipt
---@return number fareNet 计价净额（即使未付也要显示在完成提示里）
local function finishNpcFare(order, reason, elapsedSec)
    local fare = TaxiTrip.ComputeNpcFare(order.distanceM, order.waitSec, {
        referenceM = order.referenceM,
        elapsedSec = elapsedSec,
        tripId = order.id,
        waitSource = 'traffic',
    })
    local baseOnly = fare.cancelled == true
    local receipt = settleOrder('npc', order.driverCid, order.id, fare, {
        target = order,
        reason = fare.timeoutCancelled and 'trip_timeout' or (reason or 'completed'),
        baseOnly = baseOnly,
        waitSource = 'traffic',
        onPaid = function(paid)
            reportShiftPaid('npc', order, paid, baseOnly)
        end,
    })
    return receipt, fare.net
end

--- 完成 NPC 单：状态/日志/推送留在本函数，结算走 finishNpcFare。
local function completeNpcOrder(order, reason, remaining)
    if not order then return false, 'no_order' end
    if order.state == 'completed' or order.state == 'cancelled' then
        return true, order.receipt
    end

    local elapsed = 0
    local ok = applyOrderPhase(order, 'completed', {
        transition = transitionNpc,
        enter = function(o) elapsed = enterCompleted(o) end,
        log = function(o)
            logTaxi('到达', 'npc', o.driverCid, o.id,
                ('目的距=%s 里程=%s 用时=%s'):format(
                    taxiDistance(remaining or 0), taxiDistance(o.distanceM or 0), tostring(elapsed)))
        end,
    })
    if not ok then return false, 'illegal_transition' end

    local receipt, fareNet = finishNpcFare(order, reason, elapsed)
    order.receipt = receipt

    releaseNpcOrder(order)
    pushNpcState(order, 'completed',
        ('已送达 %s · 本单净收入 $%s'):format(
            order.destinationLabel or '目的地', moneyText(fareNet)))
    TaxiTrip.ResumeNpcOrders(order.driverCid)
    return true, receipt
end

--- 出租车用的地面地址池。加载失败时返回空表（本单不派、留痕），
--- 绝不退回「随机角度 + 随机距离」的几何点 —— 那种点会落在水里。
---@return table[]
local function taxiAddresses()
    local ok, addresses = pcall(function()
        return QuestAddressResolver.GetAddresses(TaxiTrip.Config.npc.addressPools)
    end)
    if ok and type(addresses) == 'table' then return addresses end
    print('[taxi] ⚠️ 地址池不可用，本单不派')
    return {}
end

--- 派一单 NPC 订单。返回 (true, order) / (false, code)。
--- 司机不在车里时不生成订单（否则接客点按脚算，3 分钟后还扣 rep）。
---@param citizenid string
---@return boolean
---@return table|string
function TaxiTrip.GenerateNpcOrder(citizenid)
    local cfg = TaxiTrip.Config.npc
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end
    if not NpcShiftActive[citizenid] then return false, 'shift_inactive' end
    if NpcByDriver[citizenid] then return false, 'order_active' end
    if ByDriver[citizenid] then return false, 'driver_busy' end

    local Player = getPlayer(nil, citizenid)
    local src = Player and Player.PlayerData and Player.PlayerData.source
    if not src then
        NpcShiftActive[citizenid] = nil
        return false, 'no_player'
    end
    if not TaxiTrip.IsDriverOnShift(src) then
        TaxiTrip.EndNpcShift(citizenid, 'shift_end')
        return false, 'off_shift'
    end

    local ped = GetPlayerPed(src)
    local vehicle = ped and ped ~= 0 and GetVehiclePedIsIn(ped, false) or 0
    if not vehicle or vehicle == 0 then
        if SetTimeout then
            SetTimeout(cfg.driverNoVehicleRetryMs, function()
                if NpcShiftActive[citizenid] and not NpcByDriver[citizenid] then
                    TaxiTrip.GenerateNpcOrder(citizenid)
                end
            end)
        end
        return false, 'no_vehicle'
    end

    local coords = GetEntityCoords(ped)
    if not coords then return false, 'no_coords' end

    local addresses = taxiAddresses()
    local pickupAddress = TaxiTrip.SelectPickupAddress(addresses, coords)
    if not pickupAddress then
        print(('[taxi] 派单失败 cid=%s 原因=no_pickup_address'):format(maskCitizenid(citizenid)))
        return false, 'no_pickup_address'
    end
    local destinationAddress = TaxiTrip.SelectDestinationAddress(addresses, pickupAddress.coords)
    if not destinationAddress then
        print(('[taxi] 派单失败 cid=%s 原因=no_destination_address'):format(maskCitizenid(citizenid)))
        return false, 'no_destination_address'
    end
    local pickup = {
        x = pickupAddress.coords.x,
        y = pickupAddress.coords.y,
        z = pickupAddress.coords.z,
    }
    local destination = {
        x = destinationAddress.coords.x,
        y = destinationAddress.coords.y,
        z = destinationAddress.coords.z,
    }

    NpcSeq = NpcSeq + 1
    local shiftRecord = ShiftVehicles[citizenid]
    local order = {
        id = ('taxi:npc:%d:%d'):format(os.time(), NpcSeq),
        kind = 'npc',
        state = 'assigned',
        driverCid = citizenid,
        driverSrc = src,
        pickup = pickup,
        pickupLabel = pickupAddress.label,
        destination = destination,
        destinationLabel = destinationAddress.label,
        passengerName = NPC_NAMES[math.random(1, #NPC_NAMES)],
        plate = type(shiftRecord) == 'table' and shiftRecord.plate or nil,
        createdAt = os.time(),
        distanceM = 0,
        waitSec = 0,
        -- #534 参考里程：上车点→目的地直线 × 1.35。绕路/超时/提前奖励都用它做基准。
        referenceM = npcDistance(pickup, destination) * cfg.refRoadFactor,
    }
    NpcOrders[order.id] = order
    NpcByDriver[citizenid] = order.id
    ByDriver[citizenid] = order.id

    logTaxi('派单', 'npc', order.driverCid, order.id,
        ('上车点=%s 目的=%s 距离=%s'):format(
            order.pickupLabel, order.destinationLabel,
            taxiDistance(npcDistance(coords, pickup))))

    pushNpcState(order, 'assigned',
        ('新乘客 · 前往 %s（约 %d m）'):format(
            order.pickupLabel, math.floor(npcDistance(coords, pickup) + 0.5)))
    scheduleNpcTick(order.id, cfg.pickupPollMs)
    return true, order
end

--- 一单结束后 3 s 派下一单；司机在班且没有玩家行程/NPC 订单时才排。
---@param citizenid string
---@param delayMs number|nil
---@return boolean
function TaxiTrip.ResumeNpcOrders(citizenid, delayMs)
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end
    if not NpcShiftActive[citizenid] then return false, 'shift_inactive' end
    if NpcByDriver[citizenid] or ByDriver[citizenid] then return false, 'busy' end
    local delay = tonumber(delayMs) or TaxiTrip.Config.npc.nextOrderDelayMs
    if SetTimeout then
        SetTimeout(delay, function()
            if NpcShiftActive[citizenid] and not NpcByDriver[citizenid] and not ByDriver[citizenid] then
                TaxiTrip.GenerateNpcOrder(citizenid)
            end
        end)
    end
    return true
end

--- 报告上班后启动 NPC 模式。报告步骤推进时缓存在同一帧还没刷新，所以重试几次。
--- 重试耗尽必须留痕（#522）：真机上「接了没反应」就败在这里却没有任何日志。
---@param citizenid string
---@return boolean
function TaxiTrip.StartNpcShift(citizenid)
    local cfg = TaxiTrip.Config.npc
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end
    if not cfg.enabled then return false, 'npc_disabled' end
    if NpcShiftActive[citizenid] then return true, 'already_active' end

    local attempts = 0
    local lastReason = 'not_on_shift'

    local function failShiftStart()
        print(('[taxi] 班次未启动 cid=%s 原因=%s'):format(
            maskCitizenid(citizenid), lastReason))
        local Player = getPlayer(nil, citizenid)
        local src = Player and Player.PlayerData and Player.PlayerData.source
        if src and src > 0 then
            local text = lastReason == 'no_vehicle'
                and '班次没启动：出租车没准备好，请回出租车行重新报到'
                or '班次没启动：请先到车行报到'
            TriggerClientEvent('QBCore:Notify', src, text, 'error')
        end
    end

    local function tryStart()
        attempts = attempts + 1
        local Player = getPlayer(nil, citizenid)
        local src = Player and Player.PlayerData and Player.PlayerData.source
        if not src then
            lastReason = 'no_player'
        else
            local onShift, reason = TaxiTrip.IsDriverOnShift(src)
            if onShift then
                NpcShiftActive[citizenid] = true
                local ok, why = TaxiTrip.GenerateNpcOrder(citizenid)
                if not ok and why == 'no_player' then NpcShiftActive[citizenid] = nil end
                return
            end
            if reason == 'no_player' then
                lastReason = 'no_player'
            elseif reason == 'no_vehicle' then
                lastReason = 'no_vehicle'
            else
                lastReason = 'not_on_shift'
            end
        end
        if attempts < 5 and SetTimeout then
            SetTimeout(1000, tryStart)
            return
        end
        failShiftStart()
    end

    tryStart()
    return true, nil
end

--- 班次结束/失败/放弃：清掉当前订单与客户端残留 NPC。
---@param citizenid string
---@param reason string|nil
function TaxiTrip.EndNpcShift(citizenid, reason)
    if type(citizenid) ~= 'string' or citizenid == '' then return end
    NpcShiftActive[citizenid] = nil
    local orderId = NpcByDriver[citizenid]
    local order = orderId and NpcOrders[orderId] or nil
    if order and order.state ~= 'completed' and order.state ~= 'cancelled' then
        cancelNpcOrder(order, reason or 'shift_end', 0, false, true)
    end
    local Player = getPlayer(nil, citizenid)
    local src = Player and Player.PlayerData and Player.PlayerData.source
    sendState(src, {
        visible = false,
        role = 'driver',
        mode = 'npc',
        phase = 'shift_end',
        title = '出租车 · NPC 乘客',
        detail = '班次结束 · NPC 订单已清空',
        clear_npc = true,
    })
end

--- 推进一张 NPC 订单：接客每 1 s / 行程每 5 s；终端状态不再排下一次。
---@param orderId string
---@return boolean
function TaxiTrip.TickNpcOrder(orderId)
    local order = NpcOrders[orderId]
    if not order then return false, 'order_gone' end
    if order.state == 'completed' or order.state == 'cancelled' then
        return false, 'already_finished'
    end

    if order.state == 'assigned' then
        if not TaxiTrip.IsDriverOnShift(order.driverSrc) then
            cancelNpcOrder(order, 'shift_end', 0, false, false)
            return true
        end
        local vehicle, coords, speed = readDriverVehicle({ driverSrc = order.driverSrc })
        local distance = coords and npcDistance(coords, order.pickup) or math.huge
        local inPickupZone = coords ~= nil and TaxiTrip.CanStartNpcPickup(distance, speed or 0)
        -- #531：车停稳还不够，服务端必须看到车里已经有 NPC 乘客才开始计费。
        local passengers = vehicle and npcPassengersIn(vehicle) or 0
        local hasPassenger = passengers > 0 or TaxiTrip.Config.npc.requireNpcPassenger ~= true
        if inPickupZone and hasPassenger then
            transitionNpc(order, 'on_trip')
            enterStarted(order)
            -- #534 第 4 条：接客前（assigned）只校验到达，不累计等待；从这里开始
            -- 的停车/堵车才计入 traffic 等待费。
            order.waitSource = 'traffic'
            order.vehicle = vehicle
            order.plate = vehiclePlate(vehicle)
            order.lastX, order.lastY, order.lastZ = coords.x, coords.y, coords.z
            -- NPC 的「接客」与「计费开始」发生在同一次校验：合并成一行，
            -- 保证一单恰好 4 行（派单/接客+计费/到达/结算）。
            logTaxi('接客', 'npc', order.driverCid, order.id,
                ('上车点距=%s 速度=%s 乘客=%d 计费开始 等待来源=traffic'):format(
                    taxiDistance(distance), taxiSpeed(speed or 0), passengers))
            pushNpcState(order, 'on_trip',
                ('行程中 · 前往 %s（还有 %d m）'):format(
                    order.destinationLabel or '目的地',
                    math.floor(npcDistance(coords, order.destination) + 0.5)))
            scheduleNpcTick(order.id, TaxiTrip.Config.sampleIntervalMs)
            return true
        end
        -- 失败原因要能在日志里看见（每个订单只打一次，别每秒刷屏）：
        -- 停稳了但离上车点还远（>8 m）→ too_far；停稳在 8 m 内但车里没 NPC → no_npc_passenger。
        if inPickupZone and not hasPassenger and not order.waitNoPassengerLogged then
            order.waitNoPassengerLogged = true
            logTaxi('接客等待', 'npc', order.driverCid, order.id,
                ('上车点距=%s 速度=%s 乘客=0 原因=no_npc_passenger 计费未开始'):format(
                    taxiDistance(distance), taxiSpeed(speed or 0)))
        elseif coords and not inPickupZone and (speed or 0) < TaxiTrip.Config.npc.minSpeedMps
            and distance <= 30.0 and not order.waitTooFarLogged then
            order.waitTooFarLogged = true
            logTaxi('接客等待', 'npc', order.driverCid, order.id,
                ('上车点距=%s 速度=%s 原因=too_far 计费未开始'):format(
                    taxiDistance(distance), taxiSpeed(speed or 0)))
        end
        if os.time() - (order.createdAt or os.time()) >= TaxiTrip.Config.npc.pickupTimeoutSec then
            cancelNpcOrder(order, 'pickup_timeout', TaxiTrip.Config.npc.repPenalty, true, false)
            return true
        end
        scheduleNpcTick(order.id, TaxiTrip.Config.npc.pickupPollMs)
        return true
    end

    if order.state == 'on_trip' then
        -- 班次到点（shift_expired）允许在途行程跑完；任务被放弃/职业被换掉则立即取消，
        -- 否则「放弃任务 → 空车开到目的地」也能拿系统付的钱。
        local onShift, why = TaxiTrip.IsDriverOnShift(order.driverSrc)
        if not onShift then
            if why == 'shift_expired' then
                order.shiftExpired = true
            elseif not order.shiftExpired then
                cancelNpcOrder(order, 'off_shift', 0, true, false)
                return true
            end
        end

        local vehicle, coords, speed = readDriverVehicle({ driverSrc = order.driverSrc })
        if not coords then
            cancelNpcOrder(order, 'vehicle_gone', 0, true, false)
            return true
        end

        accumulateSample(order, vehicle, coords, speed)

        local remaining = npcDistance(coords, order.destination)
        if TaxiTrip.CanFinishNpcFare(remaining, speed or 0) then
            completeNpcOrder(order, 'arrived', remaining)
            return true
        end
        pushNpcState(order, 'on_trip',
            ('行程中 · 前往 %s（还有 %d m）'):format(
                order.destinationLabel or '目的地', math.floor(remaining + 0.5)))
        scheduleNpcTick(order.id, TaxiTrip.Config.sampleIntervalMs)
        return true
    end
    return false, 'unknown_state'
end

--- 只读诊断（测试/运维用，不暴露在网络面）。
---@param orderId string
---@return table|nil
function TaxiTrip.GetNpcOrder(orderId)
    if type(orderId) ~= 'string' then return nil end
    return NpcOrders[orderId]
end

---@param citizenid string
---@return table|nil
function TaxiTrip.GetNpcOrderForDriver(citizenid)
    if type(citizenid) ~= 'string' then return nil end
    local orderId = NpcByDriver[citizenid]
    return orderId and NpcOrders[orderId] or nil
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
    local ok, code = applyOrderPhase(trip, 'cancelled', {
        transition = TaxiTrip.Transition,
        enter = function(o) o.endedAt = os.time() end,
        log = function(o)
            logTaxi('取消', 'player', o.driverCid or o.passengerCid, o.id,
                '原因=' .. cancelReasonTag(reason))
        end,
    })
    if not ok then return false, code end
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

    -- 派单：只发给「在班 + 空闲」的司机，逐个单播；绝不广播。
    -- #522：在班判据统一走 IsDriverOnShift（活跃班次 + 已发车/在车里），不再按职业预筛。
    for _, playerId in ipairs(GetPlayers()) do
        local driverSrc = tonumber(playerId)
        if driverSrc and driverSrc > 0 then
            local driver = getPlayer(driverSrc)
            local driverCid = driver and driver.PlayerData and driver.PlayerData.citizenid
            if type(driverCid) == 'string' and driverCid ~= citizenid
                and not driverBusyForPlayerRide(driverCid)
                and TaxiTrip.IsDriverOnShift(driverSrc) then
                trip.offeredTo[driverCid] = driverSrc
                sendOffer(trip, driverSrc)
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

    -- NPC 订单只有 on_trip 算忙；assigned 阶段真人乘客可以抢单，NPC 让出。
    local npcOrder = NpcByDriver[citizenid] and NpcOrders[NpcByDriver[citizenid]] or nil
    if npcOrder and npcOrder.state == 'on_trip' then return false, 'driver_busy' end
    if ByDriver[citizenid] and not npcOrder then return false, 'driver_busy' end

    local trip = Trips[tripId]
    if not trip then return false, 'trip_gone' end
    if trip.state ~= 'requested' then return false, 'trip_taken' end
    if trip.passengerCid == citizenid then return false, 'is_driver' end
    if not trip.offeredTo[citizenid] then return false, 'not_offered' end

    local onShift, why = TaxiTrip.IsDriverOnShift(source)
    if not onShift then return false, why or 'not_on_shift' end

    local ok = TaxiTrip.Transition(trip, 'accepted')
    if not ok then return false, 'trip_taken' end
    if npcOrder then
        -- 真人优先：订单状态已经确定，再把 NPC 单让出去，避免抢单失败丢单。
        cancelNpcOrder(npcOrder, 'player_priority', 0, false, false)
    end
    trip.driverCid = citizenid
    trip.driverSrc = source
    trip.acceptedAt = os.time()
    trip.offeredTo = {}
    ByDriver[citizenid] = trip.id

    logTaxi('派单', 'player', citizenid, trip.id,
        '乘客=' .. maskCitizenid(trip.passengerCid))

    pushState(trip, 'passenger')
    pushState(trip, 'driver')
    scheduleTick(trip.id, 2000)
    return true, trip.id
end

--- 取消：乘客中途取消按起步价结算；接客前取消不收费。
---@param source number
---@param tripId string
---@param reason string|nil 客户端给的取消原因（目前只认 npc_board_failed）
---@return boolean
---@return string|table
function TaxiTrip.Cancel(source, tripId, reason)
    if type(tripId) ~= 'string' or tripId == '' or #tripId > 64 then return false, 'bad_trip_id' end
    local Player = getPlayer(source)
    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end
    local citizenid = Player.PlayerData.citizenid

    -- 手机「取消行程」也会把 NPC 订单 id 传进来：只有接单司机本人能取消。
    local npcOrder = NpcOrders[tripId]
    if npcOrder then
        if npcOrder.driverCid ~= citizenid then return false, 'not_participant' end
        if npcOrder.state == 'completed' or npcOrder.state == 'cancelled' then
            return true, { idempotent = true }
        end
        -- #531：客户端 NPC 上下车失败时用既有取消事件带原因；只白名单这一种，
        -- 其余一律按「司机取消」处理（不收钱、不扣 rep）。
        local npcReason = reason == 'npc_board_failed' and 'npc_board_failed' or 'driver_cancelled'
        local okCancel, why = cancelNpcOrder(npcOrder, npcReason, 0, true, false)
        if not okCancel then return false, why or 'cancel_failed' end
        return true, { idempotent = false, reason = npcReason }
    end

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
        local ok = applyOrderPhase(trip, 'cancelled', {
            transition = TaxiTrip.Transition,
            enter = function(o) o.endedAt = os.time() end,
            log = function(o)
                logTaxi('取消', 'player', o.driverCid or o.passengerCid, o.id,
                    '原因=' .. cancelReasonTag('driver_cancelled'))
            end,
        })
        if not ok then return false, 'trip_taken' end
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

    local elapsed = 0
    local ok = applyOrderPhase(trip, 'completed', {
        transition = TaxiTrip.Transition,
        enter = function(o) elapsed = enterCompleted(o) end,
        log = function(o)
            if baseOnly == true or reason == 'passenger_left' or reason == 'vehicle_gone' then
                logTaxi('取消', 'player', o.driverCid or o.passengerCid, o.id,
                    '原因=' .. cancelReasonTag(reason or 'passenger_cancelled'))
            else
                logTaxi('到达', 'player', o.driverCid or o.passengerCid, o.id,
                    ('里程=%s 用时=%s'):format(taxiDistance(o.distanceM or 0), tostring(elapsed)))
            end
        end,
    })
    if not ok then return false, 'illegal_transition' end

    -- 结算失败不能把已经结束的行程卡回旧状态：状态照常落终端，回执记下错误。
    local settled, receipt = pcall(finishPlayerTrip, trip, reason or 'completed', baseOnly == true)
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

    -- 资源重启后不会再有 step_report_in 事件：司机打开手机任务页时补启动 NPC 模式。
    if onShift and not NpcShiftActive[citizenid] then
        TaxiTrip.StartNpcShift(citizenid)
    end

    -- NPC 单不写 result.driver.trip_id：手机 UI 靠这个字段判断「载客中」，
    -- 写了会把真人叫车的接单按钮藏掉。NPC 信息单独放 npc 子表，仅作诊断。
    local npcOrder = NpcByDriver[citizenid] and NpcOrders[NpcByDriver[citizenid]] or nil
    if npcOrder then
        result.driver.npc = { trip_id = npcOrder.id, phase = npcOrder.state }
    end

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
    return Trips[tripId] or NpcOrders[tripId]
end

--- 读班次车记录（只读；测试/诊断用，不暴露在网络面）。
--- #533 押金状态就挂在返回的 record.deposit / record.depositState 上。
---@param citizenid string
---@return table|nil
function TaxiTrip.GetShiftVehicle(citizenid)
    if type(citizenid) ~= 'string' then return nil end
    return ShiftVehicles[citizenid]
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
    NpcOrders = {}
    NpcByDriver = {}
    NpcShiftActive = {}
    NpcSeq = 0
    ShiftVehicles = {}
    ShiftSpawnSeq = 0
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

RegisterNetEvent('taxi:server:cancel', function(tripId, reason)
    local src = source
    TaxiTrip.Cancel(src, tripId, reason)
end)

-- #526：客户端生成班次车后回报 netId（或失败原因）。
-- 鉴权：只按 `source` 解析 caller；只接受该 caller 自己 pending 的 requestId；
-- 实体存在 / 载具类型 / taxi 模型 / 所选车位 8 m 的复验与 15 s 等待都在 custom-vehicles
-- 的 SpawnAtSpots 模块里（netId 解析、车牌扫描、DoesEntityExist 三者取并集）。
RegisterNetEvent('taxi:server:shiftSpawnResult', function(requestId, spawnOk, netId, reason)
    local src = source
    TaxiTrip.HandleShiftSpawnResult(src, requestId, spawnOk, netId, reason)
end)

-- 断线：行程不能悬着。乘客掉线 → 取消（不收费）；司机掉线 → 取消并通知乘客。
AddEventHandler('playerDropped', function()
    local src = source

    -- NPC 单没有乘客玩家；司机掉线只需取消订单并清掉在班标记（不扣 rep）。
    for _, order in pairs(NpcOrders) do
        if order.driverSrc == src and order.state ~= 'completed' and order.state ~= 'cancelled' then
            cancelNpcOrder(order, 'driver_dropped', 0, false, true)
        end
    end
    for citizenid in pairs(NpcShiftActive) do
        local Player = getPlayer(nil, citizenid)
        local playerSrc = Player and Player.PlayerData and Player.PlayerData.source
        if not playerSrc or playerSrc == src then NpcShiftActive[citizenid] = nil end
    end

    for _, trip in pairs(Trips) do
        if trip.passengerSrc == src or trip.driverSrc == src then
            if trip.state ~= 'completed' and trip.state ~= 'cancelled' then
                local ok = TaxiTrip.Transition(trip, 'cancelled')
                if ok then
                    trip.endedAt = os.time()
                    logTaxi('取消', 'player', trip.driverCid or trip.passengerCid, trip.id,
                        '原因=' .. cancelReasonTag('player_dropped'))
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
-- 班次事件 → NPC 模式（复用 quest_manager 已有的服务端事件，不新增 net event）
-- ==============================================================

AddEventHandler('quest:server:onStepCompleted:taxi_shift:step_report_in', function(citizenid)
    if type(citizenid) == 'string' and citizenid ~= '' then
        -- 先发车再启动 NPC 模式：StartNpcShift 的「已发车」判据靠这一步。
        local ok, reason = TaxiTrip.SpawnShiftTaxi(citizenid)
        if ok then
            TaxiTrip.StartNpcShift(citizenid)
        elseif reason == 'deposit_missing' then
            -- 押金不足就不发车：玩家已经收到带差额的提示；任务步骤已推进到
            -- step_serve_trips，不结束掉就会卡在不能推进的步骤里（软锁）。
            local Player = getPlayer(nil, citizenid)
            local source = Player and Player.PlayerData and Player.PlayerData.source
            if source and type(QuestManager) == 'table'
                and type(QuestManager.FailQuest) == 'function' then
                pcall(QuestManager.FailQuest, source, SHIFT_QUEST_ID, 'deposit_missing')
            end
        end
    end
end)

AddEventHandler('quest:server:onQuestCompleted', function(citizenid, questId)
    if questId == SHIFT_QUEST_ID then
        TaxiTrip.ReleaseShiftTaxi(citizenid, 'shift_complete')
        TaxiTrip.EndNpcShift(citizenid, 'shift_complete')
    end
end)

AddEventHandler('quest:server:onQuestFailed', function(citizenid, questId, reason)
    if questId == SHIFT_QUEST_ID then
        -- 超时失败必须走没收路径；其他失败（死亡等）不是违约，押金全额退。
        local releaseReason = reason == 'shift_timeout' and 'shift_timeout_forfeit' or 'shift_failed'
        TaxiTrip.ReleaseShiftTaxi(citizenid, releaseReason)
        TaxiTrip.EndNpcShift(citizenid, releaseReason)
    end
end)

-- AbandonQuest 不走 onQuestFailed（quest_manager 只删行 + 清缓存），班次车在这里收。
-- 本 handler 先于 main.lua 的 abandon handler 注册；ReleaseShiftTaxi 对无车玩家是 no-op。
AddEventHandler('quest:server:abandon', function(questId)
    if questId ~= SHIFT_QUEST_ID then return end
    local Player = getPlayer(source)
    local citizenid = Player and Player.PlayerData and Player.PlayerData.citizenid
    if type(citizenid) == 'string' and citizenid ~= '' then
        TaxiTrip.ReleaseShiftTaxi(citizenid, 'shift_abandoned')
        TaxiTrip.EndNpcShift(citizenid, 'shift_abandoned')
    end
end)

-- qb-core 的 playerDropped 会先清 QBCore.Players[src]，等本资源收到 playerDropped
-- 时已经拿不到 citizenid；用 qb-core 在删除前广播的 Player 对象做断线回收。
-- #533 四种结局：掉线 → 押金全额退 + 回收 + 任务 abandoned（不是玩家能控制的违约）。
AddEventHandler('QBCore:Server:PlayerDropped', function(Player)
    local citizenid = Player and Player.PlayerData and Player.PlayerData.citizenid
    if type(citizenid) == 'string' and citizenid ~= '' then
        TaxiTrip.ReleaseShiftTaxi(citizenid, 'player_dropped')
        local source = tonumber(Player.PlayerData.source)
        if source and source > 0 and type(QuestManager) == 'table'
            and type(QuestManager.AbandonQuest) == 'function' then
            -- 只对真的在跑的班次生效；没有该任务时 AbandonQuest 自己返回 not_active。
            pcall(QuestManager.AbandonQuest, source, SHIFT_QUEST_ID)
        end
    end
end)

-- ==============================================================
-- 重启兜底（#533）：内存态会丢，押金要退，孤儿车要清
-- ==============================================================

--- 资源停止/重启：把内存里还挂着的押金全额退回（掉线/重启不是玩家能控制的违约）。
--- 只退 depositState == 'held' 的记录；已在收班/放弃/超时路径结算过的不会再退。
---@param reason string|nil
---@return number refunded 处理的班次记录数
function TaxiTrip.RefundAllShiftDeposits(reason)
    local tag = tostring(reason or 'resource_stop')
    local count = 0
    for citizenid, record in pairs(ShiftVehicles) do
        if type(record) == 'table' then
            settleShiftDeposit(citizenid, record, tag)
            count = count + 1
        end
    end
    ShiftVehicles = {}
    return count
end

--- 启动孤儿清扫（#533）：上一轮服务端重启后内存表已空，车却还在世界里。
--- 按车牌前缀（默认 TX）删一次；不轮询、不循环。
---@return number deleted
function TaxiTrip.SweepOrphanShiftTaxis()
    local prefix = tostring(TaxiTrip.Config.shift.platePrefix or 'TX'):upper()
    local vehicles = type(GetAllVehicles) == 'function' and GetAllVehicles() or {}
    local deleted = 0
    for _, vehicle in pairs(vehicles) do
        local okText, text = pcall(GetVehicleNumberPlateText, vehicle)
        local plate = (okText and type(text) == 'string') and text:match('^%s*(.-)%s*$') or ''
        if plate ~= '' and plate:upper():sub(1, #prefix) == prefix then
            pcall(DeleteEntity, vehicle)
            deleted = deleted + 1
        end
    end
    if deleted > 0 then
        print(('[taxi] 孤儿清扫 车牌前缀=%s 删除=%d'):format(prefix, deleted))
    end
    return deleted
end

AddEventHandler('onResourceStart', function(resourceName)
    if type(GetCurrentResourceName) == 'function' and resourceName ~= GetCurrentResourceName() then
        return
    end
    -- 等世界里的网络实体同步完再扫；一次性 SetTimeout，不轮询。
    if type(SetTimeout) == 'function' then
        SetTimeout(3000, function() TaxiTrip.SweepOrphanShiftTaxis() end)
    else
        TaxiTrip.SweepOrphanShiftTaxis()
    end
end)

AddEventHandler('onResourceStop', function(resourceName)
    if type(GetCurrentResourceName) == 'function' and resourceName ~= GetCurrentResourceName() then
        return
    end
    TaxiTrip.RefundAllShiftDeposits('resource_stop')
end)

-- ==============================================================
-- 导出（手机 App 的服务端入口；net event 是同一套函数）
-- ==============================================================

exports('TaxiRequest', function(source) return TaxiTrip.Request(source) end)
exports('TaxiAccept', function(source, tripId) return TaxiTrip.Accept(source, tripId) end)
exports('TaxiCancel', function(source, tripId) return TaxiTrip.Cancel(source, tripId) end)
exports('TaxiStatus', function(source) return TaxiTrip.Status(source) end)

print('[taxi-trip] ✅ 玩家/NPC 乘客行程已就绪 (request / accept / cancel / status)')
