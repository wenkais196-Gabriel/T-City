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

    -- 服务端校验
    pickupRadiusM = 8.0,         -- 车距上车点 ≤ 8 m 且速度 < 2 m/s 才开始计费
    arriveRadiusM = 15.0,        -- 车距目的地 ≤ 15 m 且速度 < 2 m/s 才完成
    minSpeedMps = 2.0,
    pickupTimeoutSec = 180,      -- 3 分钟未到接客点 → cancelled
    repPenalty = 5,              -- 超时扣 taxi rep 5
    pickupPollMs = 1000,         -- 接客阶段检查间隔
    driverNoVehicleRetryMs = 3000, -- 司机还没上车时不要生成订单（否则白扣 rep）

    -- 目的地池：从 address_pools.lua 里挑的真实地面点，按 1.5–6 km 过滤。
    -- 池内没有合适点时退回「以上车点为圆心随机 1.5–6 km」的几何点。
    destinations = {
        { x = 207.21, y = -85.17, z = 69.17 },
        { x = 319.95, y = -121.57, z = 68.35 },
        { x = 330.25, y = -202.46, z = 54.09 },
        { x = 121.74, y = 40.65, z = 73.52 },
        { x = 401.07, y = 98.84, z = 101.48 },
        { x = -315.44, y = -3.85, z = 48.21 },
        { x = -482.89, y = -17.06, z = 45.11 },
        { x = -85.15, y = 38.50, z = 71.90 },
        { x = -599.09, y = -251.03, z = 36.28 },
        { x = -722.48, y = -98.19, z = 38.20 },
        { x = 825.21, y = -96.19, z = 80.60 },
        { x = 172.52, y = 183.49, z = 105.73 },
        { x = -88.85, y = 214.90, z = 96.41 },
        { x = -239.00, y = 205.80, z = 83.88 },
        { x = -323.08, y = 134.50, z = 67.36 },
        { x = 480.0, y = -1800.0, z = 28.0 },
        { x = 200.0, y = -1600.0, z = 28.0 },
        { x = 50.0, y = -1900.0, z = 24.0 },
        { x = 900.0, y = -2200.0, z = 32.0 },
        { x = 1100.0, y = -2500.0, z = 20.0 },
        { x = 500.0, y = -3000.0, z = 6.0 },
        { x = 153.68, y = -3211.88, z = 5.91 },
        { x = 800.0, y = -3100.0, z = 6.0 },
        { x = 700.0, y = -2900.0, z = 6.0 },
        { x = 1000.0, y = -3000.0, z = 6.0 },
        { x = 600.0, y = -200.0, z = 35.0 },
        { x = 69.09, y = 127.68, z = 79.21 },
        { x = 1700.0, y = 3500.0, z = 35.0 },
        { x = 1950.0, y = 3700.0, z = 32.0 },
        { x = 2100.0, y = 4800.0, z = 41.0 },
        { x = 2500.0, y = 4600.0, z = 36.0 },
        { x = 600.0, y = 2800.0, z = 42.0 },
        { x = 545.0, y = 2660.0, z = 42.0 },
        { x = -200.0, y = 4000.0, z = 33.0 },
        { x = -400.0, y = 6200.0, z = 32.0 },
        { x = -300.0, y = 6100.0, z = 32.0 },
        { x = -100.0, y = 6300.0, z = 32.0 },
        { x = -600.0, y = 5600.0, z = 30.0 },
        { x = -1500.0, y = 3800.0, z = 33.0 },
        { x = -3100.0, y = 2800.0, z = 12.0 },
    },
}

--- 班次出租车（#522）：报到后由服务端生成，任务结束/失败/断线由 entity-registry 回收。
TaxiTrip.Config.shift = {
    model = 'taxi',
    spawnMinM = 8.0,          -- 车行周围采样环内径
    spawnMaxM = 20.0,         -- 外径
    spawnStepM = 3.0,         -- 每圈 8 / 11 / 14 / 17 / 20 m
    spawnAngles = 12,         -- 每圈 12 个方向（30° 一格）
    clearanceM = 4.0,         -- 候选点这个半径内有车就算占用
    platePrefix = 'TX',
    spawnAttempts = 8,        -- 非阻塞续做：实体/netId 最多复核 8 次
    spawnRetryMs = 150,       -- 每次复核间隔（100–200 ms）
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

--- 班次出租车（#522）：citizenid → { netId, plate, spawnedAt }
local ShiftVehicles = {}
local ShiftSpawnSeq = 0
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

local function taxiCoord(value)
    local num = tonumber(value)
    if not num or num ~= num then return '0' end
    return ('%.0f'):format(num)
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

--- 结算行（两条路径共用）：金额全部 tostring()。
local function logSettlement(mode, citizenid, tripId, base, distance, wait, tip, commission, net, city)
    logTaxi('结算', mode, citizenid, tripId,
        ('起步=$%s 里程=$%s 等待=$%s 小费=$%s 抽成=$%s 净=$%s 市政=$%s'):format(
            tostring(base), tostring(distance), tostring(wait), tostring(tip),
            tostring(commission), tostring(net), tostring(city)))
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

--- 取消原因归一到 timeout / dropped / abandoned（日志字段是可 grep 的机器值）。
local function cancelReasonTag(reason)
    if reason == 'offer_timeout' or reason == 'pickup_timeout' then return 'timeout' end
    if reason == 'driver_dropped' or reason == 'player_dropped' then return 'dropped' end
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
-- 班次出租车（#522）：报到发车 / 收车
--
-- 服务端权威：车由服务端生成，钥匙只发临时钥匙，实体登记到 QuestEntityRegistry
-- （recyclePolicy = on_quest_end）：任务完成/失败/断线时统一回收。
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

--- 候选点周围有没有车。优先 GetClosestVehicle；原生不可用时退回 GetAllVehicles 扫描。
---@param x number
---@param y number
---@param z number
---@return boolean blocked
local function shiftVehicleNear(x, y, z)
    local radius = TaxiTrip.Config.shift.clearanceM
    local okClosest, closest = pcall(GetClosestVehicle, x, y, z, radius, 0, 70)
    if okClosest and type(closest) == 'number' and closest ~= 0 then return true end
    local okList, vehicles = pcall(GetAllVehicles)
    if okList and type(vehicles) == 'table' then
        for _, vehicle in ipairs(vehicles) do
            local okExists, exists = pcall(DoesEntityExist, vehicle)
            if okExists and exists then
                local coords = GetEntityCoords(vehicle)
                if coords and #(vector3(x, y, z) - coords) < radius then return true end
            end
        end
    end
    return false
end

--- IsPointClearOfEntity 是补充判据（不同构建的参数顺序可能不同）：只在它明确说
--- “false = 占用”时否决；签名不符/原生缺失都不影响 spawn，最终以车辆距离为准。
---@param x number
---@param y number
---@param z number
---@return boolean blocked
local function shiftPointBlocked(x, y, z)
    if IsPointClearOfEntity == nil then return false end
    local ok, clear = pcall(IsPointClearOfEntity, x, y, z, TaxiTrip.Config.shift.clearanceM)
    return ok and clear == false
end

--- 在车行 8–20 m 环上按 30° 采样，返回第一个空位。
--- 若点判据（IsPointClearOfEntity）把所有候选都判占用（常见于签名不符），
--- 退回第一个「车辆距离判空」的点，避免一个不可信的 native 让发车恒失败。
---@param depot table { x, y, z }
---@return table|nil { x, y, z, heading }
local function shiftSpawnPoint(depot)
    local cfg = TaxiTrip.Config.shift
    local fallback = nil
    for distance = cfg.spawnMinM, cfg.spawnMaxM, cfg.spawnStepM do
        for index = 0, cfg.spawnAngles - 1 do
            local angle = math.rad(index * (360.0 / cfg.spawnAngles))
            local x = depot.x + math.cos(angle) * distance
            local y = depot.y + math.sin(angle) * distance
            if not shiftVehicleNear(x, y, depot.z) then
                -- 车头朝车行：玩家报到后转身就能上车。
                local spot = {
                    x = x, y = y, z = depot.z,
                    heading = math.deg(math.atan(depot.y - y, depot.x - x)),
                }
                if not shiftPointBlocked(x, y, depot.z) then return spot end
                fallback = fallback or spot
            end
        end
    end
    return fallback
end

--- 服务端生成载具；CreateVehicleServerSetter 不可用时退回 CreateVehicle。
--- 这里**不等实体落地**：实体/netId 由 verifyShiftSpawn 用 SetTimeout 链非阻塞续做。
---@param model string
---@param spot table
---@return number|nil vehicle
local function createShiftVehicle(model, spot)
    if CreateVehicleServerSetter ~= nil then
        local ok, created = pcall(CreateVehicleServerSetter,
            model, 'automobile', spot.x, spot.y, spot.z, spot.heading)
        if ok and type(created) == 'number' and created ~= 0 then return created end
    end
    if CreateVehicle ~= nil then
        local ok, created = pcall(CreateVehicle,
            model, spot.x, spot.y, spot.z, spot.heading, true, false)
        if ok and type(created) == 'number' and created ~= 0 then return created end
    end
    return nil
end

--- 钥匙：优先 custom-vehicles 的服务端临时钥匙（下线自动释放）；
--- 导出不可用时退回旧客户端事件（兼容 qb-vehiclekeys 桥）。
---@param source number|nil
---@param citizenid string
---@param plate string
---@return boolean
local function giveShiftKeys(source, citizenid, plate)
    local ok, granted = pcall(function()
        return exports['custom-vehicles']:GiveTempKeys(plate, citizenid)
    end)
    if ok and granted ~= nil and granted ~= false then return true end
    if source and source > 0 then
        return pcall(TriggerClientEvent, 'vehiclekeys:client:SetOwner', source, plate)
    end
    return false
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

--- 非阻塞复核发车结果：实体落地 + netId 就绪后才登记/给钥匙/打日志。
--- 生产上 CreateVehicleServerSetter 返回后实体有几帧延迟，所以用 SetTimeout 链续做，
--- 绝不在事件线程里 Wait。attempt 从 0 起算，最多 cfg.spawnAttempts 次。
---@param citizenid string
---@param vehicle number
---@param plate string
---@param depot table
---@param attempt number
---@return boolean ok
---@return string|nil reason pending / entity_not_ready / cancelled
local function verifyShiftSpawn(citizenid, vehicle, plate, depot, attempt)
    attempt = (attempt or 0) + 1
    local record = ShiftVehicles[citizenid]
    if type(record) ~= 'table' or record.entity ~= vehicle then
        -- 等待期间任务结束/被收车/重开了一次发车：这次续做已过期。
        pcall(DeleteEntity, vehicle)
        return false, 'cancelled'
    end

    local netId = 0
    if DoesEntityExist(vehicle) == true then
        local okNet, value = pcall(NetworkGetNetworkIdFromEntity, vehicle)
        if okNet and type(value) == 'number' and value ~= 0 then netId = value end
    end

    if netId ~= 0 then
        pcall(SetVehicleNumberPlateText, vehicle, plate)
        record.netId = netId
        record.pending = false

        local Player = getPlayer(nil, citizenid)
        local source = Player and Player.PlayerData and Player.PlayerData.source
        local keyOk = giveShiftKeys(source, citizenid, plate)
        if QuestEntityRegistry ~= nil and QuestEntityRegistry.Register ~= nil then
            pcall(QuestEntityRegistry.Register, citizenid, SHIFT_QUEST_ID, 'shift_taxi', netId, {
                model = TaxiTrip.Config.shift.model,
                recyclePolicy = 'on_quest_end',
            })
        end

        print(('[taxi] 发车 cid=%s 车牌=%s 车行=(%.0f,%.0f,%.0f) 钥匙=%s'):format(
            maskCitizenid(citizenid), plate, depot.x, depot.y, depot.z,
            keyOk and 'ok' or 'none'))
        return true
    end

    local cfg = TaxiTrip.Config.shift
    if attempt >= cfg.spawnAttempts or not SetTimeout then
        pcall(DeleteEntity, vehicle)
        ShiftVehicles[citizenid] = nil
        print(('[taxi] 发车失败 cid=%s 原因=entity_not_ready 车行=(%.0f,%.0f,%.0f)'):format(
            maskCitizenid(citizenid), depot.x, depot.y, depot.z))
        local Player = getPlayer(nil, citizenid)
        local source = Player and Player.PlayerData and Player.PlayerData.source
        if source and source > 0 then
            TriggerClientEvent('QBCore:Notify', source, '班次车辆没准备好，请稍后再试', 'error')
        end
        return false, 'entity_not_ready'
    end

    SetTimeout(cfg.spawnRetryMs, function()
        verifyShiftSpawn(citizenid, vehicle, plate, depot, attempt)
    end)
    return true, 'pending'
end

--- 报到发车。幂等：同一玩家已有存活班次车（或正在复核）时直接返回，不生成第二辆。
---@param citizenid string
---@return boolean ok
---@return string|nil reason already_spawned / bad_citizenid / no_depot / no_spawn_point / spawn_failed / entity_not_ready / pending
function TaxiTrip.SpawnShiftTaxi(citizenid)
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end
    local existing = ShiftVehicles[citizenid]
    if type(existing) == 'table' and (existing.pending == true or shiftVehicleAlive(existing)) then
        return true, 'already_spawned'
    end
    ShiftVehicles[citizenid] = nil

    local depot = shiftDepot()
    if not depot then return false, 'no_depot' end
    local spot = shiftSpawnPoint(depot)
    if not spot then return false, 'no_spawn_point' end

    local cfg = TaxiTrip.Config.shift
    local vehicle = createShiftVehicle(cfg.model, spot)
    if not vehicle then return false, 'spawn_failed' end

    ShiftSpawnSeq = ShiftSpawnSeq + 1
    local plate = ('%s%05d'):format(cfg.platePrefix, ShiftSpawnSeq % 100000)
    ShiftVehicles[citizenid] = {
        entity = vehicle,
        plate = plate,
        spawnedAt = os.time(),
        pending = true,
    }
    return verifyShiftSpawn(citizenid, vehicle, plate, depot, 0)
end

--- 收车。实体删除交给 entity-registry（它同时通知客户端清引用）；注册表不可用时兜底直删。
---@param citizenid string
---@param reason string|nil
---@return boolean ok
---@return string|nil reason
function TaxiTrip.ReleaseShiftTaxi(citizenid, reason)
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end
    local record = ShiftVehicles[citizenid]
    if not record then return false, 'not_spawned' end
    ShiftVehicles[citizenid] = nil

    local recycled = false
    if QuestEntityRegistry ~= nil and QuestEntityRegistry.ForceRecycleAll ~= nil then
        recycled = pcall(QuestEntityRegistry.ForceRecycleAll, citizenid, SHIFT_QUEST_ID)
    end
    -- 注册表不可用，或它根本没登记过这辆车（Register 曾失败 / 还在 pending）时兜底直删。
    local entity = record.entity
    if type(entity) ~= 'number' and type(record.netId) == 'number' then
        entity = NetworkGetEntityFromNetworkId(record.netId)
    end
    local alive = type(entity) == 'number' and entity ~= 0 and DoesEntityExist(entity) == true
    if not recycled or alive then
        if alive then pcall(DeleteEntity, entity) end
    end

    print(('[taxi] 收车 cid=%s 车牌=%s 原因=%s'):format(
        maskCitizenid(citizenid), tostring(record.plate), tostring(reason or 'shift_end')))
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

--- 账单行（#522）：玩家单 5 行（无小费行），NPC 单 6 行（有小费）。
--- 金额口径由调用方算好；这里只负责行顺序/标签/正负号。
---@param kind string 'player'|'npc'
---@param fare table { base, distance, wait, tip, commission }
---@return table[]
local function buildFareRows(kind, fare)
    local rows = {
        { id = 'base', label = '起步价（含首 500 m）', amount = fare.base, kind = 'in' },
        { id = 'distance', label = '里程费', amount = fare.distance, kind = 'in' },
        { id = 'wait', label = '等待费', amount = fare.wait, kind = 'in' },
    }
    if kind == 'npc' then
        rows[#rows + 1] = { id = 'tip', label = '小费', amount = fare.tip, kind = 'in' }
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
---@param distanceM number 司机真实行驶距离（服务端采样）
---@param waitSec number 停车等待秒数
---@return table
function TaxiTrip.ComputeNpcFare(distanceM, waitSec)
    local cfg = TaxiTrip.Config.npc
    local metered = computeMetered(cfg, distanceM, waitSec)
    local dist, wait = metered.distanceM, metered.waitSec

    -- 小费按里程比例：起步里程段 $70 → tipFullAtM 的 $110，之后封顶。
    local tipRatio = 0
    local tipSpan = cfg.tipFullAtM - cfg.destMinM
    if tipSpan > 0 then tipRatio = (dist - cfg.destMinM) / tipSpan end
    if tipRatio < 0 then tipRatio = 0 end
    if tipRatio > 1 then tipRatio = 1 end
    local tip = money(cfg.tipMin + (cfg.tipMax - cfg.tipMin) * tipRatio)

    local total = money(metered.metered + tip)

    local meteredCents = math.floor(metered.metered * 100 + 0.5)
    local totalCents = math.floor(total * 100 + 0.5)
    local commissionCents = math.floor(meteredCents * cfg.commissionRate + 0.5)
    if commissionCents < 0 then commissionCents = 0 end
    if commissionCents > totalCents then commissionCents = totalCents end
    local netCents = totalCents - commissionCents
    local commission = commissionCents / 100

    return {
        rows = buildFareRows('npc', {
            base = metered.base,
            distance = metered.distance,
            wait = metered.wait,
            tip = tip,
            commission = commission,
        }),
        base = metered.base,
        distance = metered.distance,
        wait = metered.wait,
        tip = tip,
        commission = commission,
        tax = 0,
        metered = metered.metered,
        total = total,
        net = netCents / 100,
        distanceM = dist,
        waitSec = wait,
        driverCents = netCents,
        cityCents = commissionCents,
        totalCents = totalCents,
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
        },
    }
    if isNpc then
        receipt.context.mode = 'npc'
        receipt.context.tip = fare.tip
        receipt.context.commission = fare.commission
        receipt.commission = fare.commission
    else
        receipt.context.cancelled = opts.baseOnly == true
    end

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
    if isNpc then issue() end
    if opts.eventBeforeLog and opts.onPaid then opts.onPaid(paid) end
    logSettlement(kind, logCid, orderId, fare.base, fare.distance, fare.wait,
        isNpc and fare.tip or 0, fare.commission, receipt.net,
        paid and fare.commission or 0)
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

--- 从 from 点沿 angleDeg 方向走 distanceM 的点（不夹取；测试直接喂数字）。
---@param from table|vector3
---@param angleDeg number
---@param distanceM number
---@return table { x, y, z }
function TaxiTrip.PointAt(from, angleDeg, distanceM)
    local angle = math.rad(tonumber(angleDeg) or 0)
    local distance = math.max(0, tonumber(distanceM) or 0)
    return {
        x = (tonumber(from and from.x) or 0) + math.cos(angle) * distance,
        y = (tonumber(from and from.y) or 0) + math.sin(angle) * distance,
        z = tonumber(from and from.z) or 0,
    }
end

--- 接客点：距司机 100–300 m（越界夹紧，绝不派一个就在脚下的点）。
---@param driverCoords table|vector3
---@param angleDeg number
---@param distanceM number
---@return table
function TaxiTrip.PickNpcPickup(driverCoords, angleDeg, distanceM)
    local cfg = TaxiTrip.Config.npc
    local distance = tonumber(distanceM) or cfg.pickupMinM
    if distance < cfg.pickupMinM then distance = cfg.pickupMinM end
    if distance > cfg.pickupMaxM then distance = cfg.pickupMaxM end
    return TaxiTrip.PointAt(driverCoords, angleDeg, distance)
end

--- 目的地候选：池内距上车点 1.5–6 km 的点。纯函数，测试可喂固定点表。
---@param points table[]
---@param pickup table|vector3
---@param minM number|nil
---@param maxM number|nil
---@return table[]
function TaxiTrip.NpcDestinationsInRange(points, pickup, minM, maxM)
    local cfg = TaxiTrip.Config.npc
    local low = tonumber(minM) or cfg.destMinM
    local high = tonumber(maxM) or cfg.destMaxM
    local out = {}
    for _, point in ipairs(points or {}) do
        local dx = (tonumber(point.x) or 0) - (tonumber(pickup and pickup.x) or 0)
        local dy = (tonumber(point.y) or 0) - (tonumber(pickup and pickup.y) or 0)
        local dz = (tonumber(point.z) or 0) - (tonumber(pickup and pickup.z) or 0)
        local distance = math.sqrt(dx * dx + dy * dy + dz * dz)
        if distance >= low and distance <= high then out[#out + 1] = point end
    end
    return out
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

--- 这个玩家现在是不是「在班」taxi 司机（#522 起不看 job.name / onduty）：
--- ① taxi_shift 进行中且停在接单步骤；② 已发车（班次车还在）或玩家人在车里；
--- ③ 未超过 max_minutes。班次本身就是上班 —— 职业是 miner 也成立。
---@param source number
---@return boolean
---@return string|nil reason no_player / no_citizenid / shift_expired / no_vehicle / off_shift
function TaxiTrip.IsDriverOnShift(source)
    local Player = getPlayer(source)
    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end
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

            -- #522：班次车已发出，或玩家已经坐进车里（资源重启后班次车没了，
            -- 玩家自己开车回来也算在班，避免卡死）。
            if shiftVehicleAlive(ShiftVehicles[citizenid]) then return true, nil end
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

local function npcDistance(a, b)
    if not a or not b then return math.huge end
    local dx = (tonumber(a.x) or 0) - (tonumber(b.x) or 0)
    local dy = (tonumber(a.y) or 0) - (tonumber(b.y) or 0)
    local dz = (tonumber(a.z) or 0) - (tonumber(b.z) or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

--- 采样累加（#522）：玩家单/NPC 单共用 delta/距离/等待的计算与游标更新。
---@param target table trip / order
---@param coords table
---@param speed number|nil
local function accumulateSample(target, coords, speed)
    local now = os.time()
    local delta = math.max(1, now - (target.lastSampleAt or now - 5))
    local distance = 0
    if target.lastX then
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
        accumulateSample(trip, coords, speed)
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
    if reason == 'driver_cancelled' then return '订单已取消' end
    return '班次结束 · 已取消当前订单'
end

--- NPC 状态单播：复用 S4 的 taxi:client:state，不新增 net event。
--- 客户端只凭 mode='npc' 走 NPC 生命周期；玩家单的 payload 不带 mode。
local function pushNpcState(order, phase, detail, extra)
    if not order or not order.driverSrc then return end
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
            logTaxi('取消', 'npc', o.driverCid, o.id, '原因=' .. cancelReasonTag(reason))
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

--- NPC 单特有分支（#522）：系统现金付司机、小费全额归司机；其余交给 settleOrder。
---@param order table
---@param reason string|nil
---@return table receipt
---@return number fareNet 计价净额（即使未付也要显示在完成提示里）
local function finishNpcFare(order, reason)
    local fare = TaxiTrip.ComputeNpcFare(order.distanceM, order.waitSec)
    local receipt = settleOrder('npc', order.driverCid, order.id, fare, {
        target = order,
        reason = reason or 'completed',
        onPaid = function(paid)
            reportShiftPaid('npc', order, paid, nil)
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

    local receipt, fareNet = finishNpcFare(order, reason)
    order.receipt = receipt

    releaseNpcOrder(order)
    pushNpcState(order, 'completed',
        ('已送达 · 本单净收入 $%s'):format(moneyText(fareNet)))
    TaxiTrip.ResumeNpcOrders(order.driverCid)
    return true, receipt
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

    local pickupDistance = cfg.pickupMinM + math.random() * (cfg.pickupMaxM - cfg.pickupMinM)
    local pickup = TaxiTrip.PickNpcPickup(coords, math.random() * 360.0, pickupDistance)

    local candidates = TaxiTrip.NpcDestinationsInRange(cfg.destinations, pickup)
    local destination
    if #candidates > 0 then
        local picked = candidates[math.random(1, #candidates)]
        destination = { x = picked.x, y = picked.y, z = picked.z }
    else
        local destDistance = cfg.destMinM + math.random() * (cfg.destMaxM - cfg.destMinM)
        destination = TaxiTrip.PointAt(pickup, math.random() * 360.0, destDistance)
    end

    NpcSeq = NpcSeq + 1
    local order = {
        id = ('taxi:npc:%d:%d'):format(os.time(), NpcSeq),
        kind = 'npc',
        state = 'assigned',
        driverCid = citizenid,
        driverSrc = src,
        pickup = pickup,
        destination = destination,
        passengerName = NPC_NAMES[math.random(1, #NPC_NAMES)],
        createdAt = os.time(),
        distanceM = 0,
        waitSec = 0,
    }
    NpcOrders[order.id] = order
    NpcByDriver[citizenid] = order.id
    ByDriver[citizenid] = order.id

    logTaxi('派单', 'npc', order.driverCid, order.id,
        ('上车点=(%s,%s) 目的=(%s,%s) 距离=%s'):format(
            taxiCoord(pickup.x), taxiCoord(pickup.y),
            taxiCoord(destination.x), taxiCoord(destination.y),
            taxiDistance(npcDistance(coords, pickup))))

    pushNpcState(order, 'assigned',
        ('新乘客 · 前往接客点（约 %d m）'):format(math.floor(npcDistance(coords, pickup) + 0.5)))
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
        local _, coords, speed = readDriverVehicle({ driverSrc = order.driverSrc })
        local distance = coords and npcDistance(coords, order.pickup) or math.huge
        if coords and TaxiTrip.CanStartNpcPickup(distance, speed or 0) then
            transitionNpc(order, 'on_trip')
            enterStarted(order)
            order.lastX, order.lastY, order.lastZ = coords.x, coords.y, coords.z
            -- NPC 的「接客」与「计费开始」发生在同一次校验：合并成一行，
            -- 保证一单恰好 4 行（派单/接客+计费/到达/结算）。
            logTaxi('接客', 'npc', order.driverCid, order.id,
                ('上车点距=%s 速度=%s 计费开始'):format(
                    taxiDistance(distance), taxiSpeed(speed or 0)))
            pushNpcState(order, 'on_trip',
                ('行程中 · 目的地还有 %d m'):format(
                    math.floor(npcDistance(coords, order.destination) + 0.5)))
            scheduleNpcTick(order.id, TaxiTrip.Config.sampleIntervalMs)
            return true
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

        local _, coords, speed = readDriverVehicle({ driverSrc = order.driverSrc })
        if not coords then
            cancelNpcOrder(order, 'vehicle_gone', 0, true, false)
            return true
        end

        accumulateSample(order, coords, speed)

        local remaining = npcDistance(coords, order.destination)
        if TaxiTrip.CanFinishNpcFare(remaining, speed or 0) then
            completeNpcOrder(order, 'arrived', remaining)
            return true
        end
        pushNpcState(order, 'on_trip',
            ('行程中 · 目的地还有 %d m'):format(math.floor(remaining + 0.5)))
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
---@return boolean
---@return string|table
function TaxiTrip.Cancel(source, tripId)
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
        local okCancel, why = cancelNpcOrder(npcOrder, 'driver_cancelled', 0, true, false)
        if not okCancel then return false, why or 'cancel_failed' end
        return true, { idempotent = false, reason = 'driver_cancelled' }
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

RegisterNetEvent('taxi:server:cancel', function(tripId)
    local src = source
    TaxiTrip.Cancel(src, tripId)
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
        TaxiTrip.SpawnShiftTaxi(citizenid)
        TaxiTrip.StartNpcShift(citizenid)
    end
end)

AddEventHandler('quest:server:onQuestCompleted', function(citizenid, questId)
    if questId == SHIFT_QUEST_ID then
        TaxiTrip.ReleaseShiftTaxi(citizenid, 'shift_complete')
        TaxiTrip.EndNpcShift(citizenid, 'shift_complete')
    end
end)

AddEventHandler('quest:server:onQuestFailed', function(citizenid, questId)
    if questId == SHIFT_QUEST_ID then
        TaxiTrip.ReleaseShiftTaxi(citizenid, 'shift_failed')
        TaxiTrip.EndNpcShift(citizenid, 'shift_failed')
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
AddEventHandler('QBCore:Server:PlayerDropped', function(Player)
    local citizenid = Player and Player.PlayerData and Player.PlayerData.citizenid
    if type(citizenid) == 'string' and citizenid ~= '' then
        TaxiTrip.ReleaseShiftTaxi(citizenid, 'player_dropped')
    end
end)

-- ==============================================================
-- 导出（手机 App 的服务端入口；net event 是同一套函数）
-- ==============================================================

exports('TaxiRequest', function(source) return TaxiTrip.Request(source) end)
exports('TaxiAccept', function(source, tripId) return TaxiTrip.Accept(source, tripId) end)
exports('TaxiCancel', function(source, tripId) return TaxiTrip.Cancel(source, tripId) end)
exports('TaxiStatus', function(source) return TaxiTrip.Status(source) end)

print('[taxi-trip] ✅ 玩家/NPC 乘客行程已就绪 (request / accept / cancel / status)')
