-- server/bus_shift.lua — 公交班次（S5a 发车 / S5b 到站 + 结算）
--
-- 一句话：报到后从总站车位发一辆公交，收押金、计时、按四结局回收；
-- S5b（#555）再加「服务端到站判定 + 准点率 + 乘客数 + 账单 + 按准点率发 rep」。
-- #573：乘客数不再 roll —— 到站时用座位取证（GetVehicleMaxNumberOfPassengers +
-- GetPedInVehicleSeat 数非玩家 ped）；相邻两站差值 = 本站 boarded / alighted，
-- 结算新增「票款」行（上车总人数 × 单客票价），账单 6 行 → 7 行。
--
-- 到站判定（服务端权威，不新增 net event）：
--   每 500 ms 用 SetTimeout 步进采样一次当前驾驶的班次车：
--     距离 ≤ 10 m、车速 < 2 m/s、连续满足 ≥ 3 s（掉出任一条件清零重计）。
--   「玩家在不在班次车里」是多信号判定（#564）：座位反查 / GetVehiclePedIsIn 车牌 /
--   GetPlayersLastVehicle / 网络归属 + 贴车距离，任一成立即算 —— 服务端原生集合与
--   句柄稳定性都不能当唯一事实源；车速同样有 GetEntityVelocity 与位移两档降级。
--   满足后由服务端自己调 QuestManager.AdvanceStep 推进该站，并把
--   arrivedAt / dwellSec / onTime / passengers 写进任务进度（progress_data）。
--   客户端既有的 validator 节点只保留视觉指引；站点的 `auto_advance = true`
--   让客户端既不显示按 E、也不上报。`validate_bus_stop` 只作为防抢跑闸保留：
--   没有服务端到站记录时，任何客户端上报都会被拒（dwell_not_met）。
--   采样心跳每 500 ms 通过**既有** nodeValidator 通道下发 phase=bus_dwell 的
--   dwell_s 供客户端渲染进度；推进成功再下发 phase=bus_arrived 立即清提示。
--
-- 与 server/taxi_trip.lua 的班次段**同口径**（押金 / 交班时限 / 四结局 / 双侧回收 /
-- 启动孤儿清扫），其中真正同构的押金 / 四结局 / 回收日志 / 孤儿清扫走
-- server/quest_shift_common.lua；本文件只服务 bus 的两条环线（南环 10 站 / 西线 21 站），
-- 不复制出租车行程与 NPC 逻辑。线路名 / 站号 / 朝向都从模板的 step_stop_NN 读，
-- 服务端不另写一份站表。
--
-- 通道（0 新 net event，且不新增 allowlist 条目）：
--   下行 quest:client:nodeValidator（既有 route stop 通道）
--     phase = spawn_bus          → 客户端在服务端选中的车位生成并回报 netId
--     phase = spawn_bus_cleanup  → 客户端清掉本地创建的那辆
--     phase = bus_dwell          → 停稳进度（dwell_s = 已连续停稳秒数）
--     phase = bus_arrived        → 本站已推进，客户端立即清进度/失败提示
--     phase = bus_stop_error     → 到站失败的人话文案（3 s 自动消失）
--   上行 quest:server:nodeComplete（既有 route stop 通道）
--     nodeType = BUS_SPAWN_RESULT，clientData = { request_id, ok, net_id, reason }
--
-- 服务端仍是权威：选位 / 占用检测 / 实体复验 / 临时钥匙都在 custom-vehicles 的
-- SpawnAtSpots 模块里；本文件只负责班次状态、押金、时限与回收。
--
-- 四结局（与 taxi_shift.lua 文件头一致）：
--   | 结局                              | 押金 | 车         | 任务      |
--   | 正常交班（step_clock_out 完成）    | 全退 | 服务端回收 | completed |
--   | 主动放弃（abandon）                | 退半 | 服务端回收 | abandoned |
--   | 超时（max_minutes 到点仍未交班）   | 没收 | 服务端回收 | failed    |
--   | 掉线 / 资源重启                    | 全退 | 回收/清扫  | abandoned |
--
-- 钱只走 Player.Functions.RemoveMoney / AddMoney（现金），不直接改库、不新开表。

BusShift = BusShift or {}

local BUS_QUEST_IDS = {
    bus_v1_city = true,   -- S5c 南环 10 站（保留旧 questId，存档/手机里还在用）
    bus_v2_west = true,   -- S5c 西线 21 站
}

-- 两条路线共用一套班次实体登记（回收按 citizenid + 'bus_shift' 一次清空）。
local ENTITY_QUEST_ID = 'bus_shift'
local ENTITY_TYPE = 'shift_bus'
local REPORT_STEP = 'step_clock_in'

BusShift.Config = {
    model = 'bus',
    platePrefix = 'BUS',
    -- 模板顶层 deposit 优先；这里是模板缺失时的兜底。
    deposit = 150,
    -- 模板 conditions.max_minutes 优先；这里是模板缺失时的兜底。
    maxShiftMinutes = 30,
    -- 客户端回报窗口。与 taxi 同口径：模块内部还会把下限夹到 15 s。
    spawnTimeoutMs = 20000,
    verifyTimeoutMs = 15000,
    entityPollMs = 500,
    -- 实体必须落在选中的车位多少米内（服务端复验）。
    bayRadiusM = 8.0,
    -- 车位占用检测半径（服务端可见载具）。4 个车位间距 6 m。
    spotRadiusM = 3.5,
    -- pending 超过这个年龄视为客户端没回报的僵尸记录，清掉重发。
    stalePendingSec = 25,

    -- ── S5b 到站判定 ─────────────────────────────────────────────
    -- 采样步进间隔：3 s 停靠至少要看 6 个点，500 ms 足够且不会太吵。
    arrivalPollMs = 500,
    arrivalRadiusM = 10.0,
    maxSpeedMps = 2.0,
    dwellSec = 3.0,
    -- 2026-12-07 真机取证（#564）：到站采样限频日志。默认开，真机确认后
    -- `setr bus_arrival_log 0` 只保留失败判据行（失败行不受开关影响）。
    arrivalDiagMs = 2000,
    -- 「玩家在班次车里」的兜底半径：12 m 的 bus 司机座离车心 ≤ 6 m。
    playerInVehicleRadiusM = 6.0,
    -- 位移求速度只接受这个间隔内的相邻两拍（采样链重启/长空档不算）。
    arrivalSpeedStaleMs = 3000,
    -- 单次采样里程上限：超过就是传送/换车，不计入「实际里程」。
    odometerMaxStepM = 100.0,
    -- 准点目标 = 上一站到达 + 直线站距 × roadFactor / scheduleSpeedMps。
    -- roadFactor 与 tools/dev/quest_econ.py 的 1.4 同口径：站距按道路距离估，
    -- 否则 15 m/s 的时窗在城区路线上永远达不成（直线 15 m/s ≈ 道路 21 m/s）。
    roadFactor = 1.4,
    scheduleSpeedMps = 15.0,
    lateTolerance = 0.25,   -- 超过目标 +25% → late
    earlyRatio = 0.40,      -- 早于目标 -40% → early（算准时，但没有额外奖励机制）

    -- ── S5b 账单（unit 全部写在这里，方便对账）────────────────────
    -- #573 加票款后重新落带（工具反推，不是拍脑袋）：
    --   静态口径 = 2.5 人/站上车、全部准点；平均乘坐站数按「沿途不下车」=(站数−1)/2
    --   （客位·站只统计站间段，末站到总站不算「乘坐站数」）；
    --   南环 9 站：40 + 45×9×1.025 + 135 + 248 + 5 − 71 = 净 $772 → 3,088 $/h；
    --   西线 20 站：40 + 45×20×1.025 + 300 + 1100 + 9 − 207 = 净 $2,165 → 4,479 $/h。
    -- 0 新表 / 押金不变；perStop 从 $75 降到 $45，把新增票款压回 3,000–4,500 中技能带。
    fare = {
        base = 40,             -- 起步
        perStop = 45,          -- 站数票价 = perStop × 站数 × 票价系数
        onTimeBonus = 15,      -- 准点奖金 = 准点站数 × onTimeBonus
        ticketBase = 3,        -- 票款 = 上车总人数 × (ticketBase + ticketPerStop × 平均乘坐站数)
        ticketPerStop = 2,
        perKm = 1.0,           -- 里程 = 实际里程(km) × perKm
        commissionRate = 0.10, -- 抽成 = (起步 + 站数 + 票款 + 里程) × 10%
        taxRate = 0,           -- 税（保留 0 行，保持 7 行结构）
    },
    -- 座位取证的兜底上限：GetVehicleMaxNumberOfPassengers 不可用时按 47 座扫。
    passengerSeatFallback = 47,
    -- rep：准点率 ≥ 80% 全额，否则减半（向下取整）。
    repFull = 25,
    repFullAt = 0.80,
}

--- citizenid:questId → 班次记录
local Shifts = {}
--- citizenid → 班次记录（同一玩家同时只允许一条公交班次）
local ByCitizen = {}
local ShiftSeq = 0
local TimeoutNotified = {}

-- ==============================================================
-- 小工具（押金 / 回收等公共段在 quest_shift_common.lua；这里只留 bus 自己的）
-- ==============================================================

--- 公共段参数：日志前缀 [bus]、钱的原因串 bus-*、玩家文案里的别名。
local SHIFT_CTX = {
    job = 'bus',
    label = '公交班次',
    timeoutLabel = '公交班次',
}

local function busShiftLog(event, citizenid, fields)
    QuestShiftCommon.Log('bus', event, citizenid, fields)
end

local function busShiftNotify(source, text, kind)
    QuestShiftCommon.Notify(source, text, kind)
end

local function busShiftKey(citizenid, questId)
    return tostring(citizenid) .. ':' .. tostring(questId)
end

local busShiftGetPlayer = QuestShiftCommon.GetPlayer

-- ==============================================================
-- 模板读取（坐标 / 车位 / 押金 / 时限都只有模板这一份事实源）
-- ==============================================================

local function busShiftTemplate(questId)
    if type(QuestRegistry) ~= 'table' or type(QuestRegistry.GetTemplate) ~= 'function' then
        return nil
    end
    local template = QuestRegistry.GetTemplate(questId)
    return type(template) == 'table' and template or nil
end

--- 总站坐标只从模板读（step_clock_in.data.coords），不在服务端另抄一份。
local function busShiftDepot(questId)
    return QuestShiftCommon.StepCoords(busShiftTemplate(questId), REPORT_STEP)
end

--- 固定车位表只从模板读（config/quests/quest_bus.lua 的 busSpawns）。
local function busShiftBays(questId)
    local template = busShiftTemplate(questId)
    return QuestShiftCommon.ReadSpawnPoints(template and template.busSpawns)
end

local function busShiftDepositAmount(questId)
    local template = busShiftTemplate(questId)
    local configured = tonumber(template and template.deposit)
    if configured and configured > 0 then return math.floor(configured) end
    return math.max(0, math.floor(tonumber(BusShift.Config.deposit) or 0))
end

local function busShiftMaxMinutes(questId)
    local template = busShiftTemplate(questId)
    local configured = template and template.conditions
        and tonumber(template.conditions.max_minutes)
    if configured and configured > 0 then return configured end
    return BusShift.Config.maxShiftMinutes
end

-- ==============================================================
-- S5b 纯计算：到站 / 准点 / 乘客 / 账单 / rep
-- ==============================================================

local function busShiftNumber(value, default)
    local number = tonumber(value)
    if not number or number ~= number then return default end
    return number
end

--- 金额统一按「分」之外的整数元四舍五入，保证账单 6 行相加 == 净额（日志可复算）。
local function busShiftMoney(value)
    return math.floor((tonumber(value) or 0) + 0.5)
end

--- 单调毫秒时钟：GetGameTimer 在服务端可用；离线探针会把它桩成可控时钟。
local function busShiftNowMs()
    if type(GetGameTimer) == 'function' then
        local ok, value = pcall(GetGameTimer)
        if ok and type(value) == 'number' then return value end
    end
    return os.time() * 1000
end

--- 两点的 3D 直线距离（用分量算：服务端 GetEntityCoords 返回 vector3，
--- type 是 'vector3' 而不是 'table'，所以这里只校验 x/y 可读，不校验 type）。
local function busShiftDistance(a, b)
    if a == nil or b == nil then return math.huge end
    local ax, ay, bx, by = tonumber(a.x), tonumber(a.y), tonumber(b.x), tonumber(b.y)
    if not ax or not ay or not bx or not by then return math.huge end
    local dz = (tonumber(a.z) or 0) - (tonumber(b.z) or 0)
    local dx = ax - bx
    local dy = ay - by
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

--- 模板里的站点步骤：step_stop_NN → { index, stepId, coords, label, heading, side, line }。
--- 只认 step id，不依赖 steps 的顺序；S5c 的南环 10 站 / 西线 21 站都是这个形状。
--- h 保留在 stop.heading 与 stop.coords.h 两处（客户端/日志只透传，不重算）。
local function busShiftStopSteps(questId)
    local stops = {}
    local template = busShiftTemplate(questId)
    for _, step in ipairs(template and template.steps or {}) do
        local index = tonumber(tostring(step.id or ''):match('^step_stop_(%d+)$'))
        local data = type(step.data) == 'table' and step.data or {}
        local coords = type(data.coords) == 'table' and data.coords or nil
        if index and coords then
            stops[index] = {
                index = index,
                stepId = step.id,
                coords = coords,
                label = data.label or step.title,
                heading = tonumber(data.heading) or tonumber(coords.h),
                side = data.side or coords.side,
                line = data.line or template.lineName,
                indexTotal = tonumber(data.index_total),
                data = data,
            }
        end
    end
    local total = 0
    for _ in pairs(stops) do total = total + 1 end
    for _, stop in pairs(stops) do
        stop.indexTotal = stop.indexTotal or total
    end
    return stops
end

local function busShiftStopCount(stops)
    local count = 0
    for _ in pairs(stops or {}) do count = count + 1 end
    return count
end

--- 线路名：优先 step.data.line（配置里两条线各自写死），兜底模板 lineName / questId。
---@param questId string
---@param stops table|nil
---@return string
local function busShiftLineName(questId, stops)
    if type(stops) == 'table' then
        for _, stop in pairs(stops) do
            if type(stop.line) == 'string' and stop.line ~= '' then return stop.line end
        end
    end
    local template = busShiftTemplate(questId)
    if template and type(template.lineName) == 'string' and template.lineName ~= '' then
        return template.lineName
    end
    return tostring(questId)
end

--- 该 stepId 是否是本路线的某一站；是则返回站号。
local function busShiftStopIndex(questId, stepId)
    if type(stepId) ~= 'string' then return nil end
    local index = tonumber(stepId:match('^step_stop_(%d+)$'))
    if not index then return nil end
    local stops = busShiftStopSteps(questId)
    return stops[index] and index or nil
end

--- 准点判定（纯函数）：
---   actual > target × (1 + lateTolerance)  → late（不算准点）
---   actual < target × (1 - earlyRatio)     → early（算准点）
---   其余                                    → on_time
---@param actualMs number|nil
---@param targetMs number|nil
---@return string class 'on_time'|'late'|'early'
---@return boolean onTime
function BusShift.ClassifyTiming(actualMs, targetMs)
    local actual = tonumber(actualMs)
    local target = tonumber(targetMs)
    if not actual or not target or target <= 0 then return 'on_time', true end
    local cfg = BusShift.Config
    if actual > target * (1 + cfg.lateTolerance) then return 'late', false end
    if actual < target * (1 - cfg.earlyRatio) then return 'early', true end
    return 'on_time', true
end

--- 票价系数：0.9 + 总载客 / (站数 × 4) × 0.2，夹在 [0.9, 1.1]。
---@param passengers number 整条线的总载客数
---@param stops number 总站数
---@return number
function BusShift.FareCoefficient(passengers, stops)
    local totalStops = math.max(0, math.floor(busShiftNumber(stops, 0)))
    local totalPassengers = math.max(0, busShiftNumber(passengers, 0))
    if totalStops <= 0 then return 0.9 end
    local coefficient = 0.9 + (totalPassengers / (totalStops * 4)) * 0.2
    if coefficient < 0.9 then return 0.9 end
    if coefficient > 1.1 then return 1.1 end
    return coefficient
end

--- 当前车内**非玩家 ped** 数（服务端座位取证）。
--- 不信任任何客户端上报：遍历 GetVehicleMaxNumberOfPassengers 给的座位，
--- 用 GetPedInVehicleSeat 读实际乘客，并排除所有玩家 ped（司机 + 搭车的真人）。
---@param vehicle number
---@param source number|nil 司机 source（用于拿司机 ped；只做排除，不做身份判定）
---@return number
function BusShift.CountPassengers(vehicle, source)
    local entity = tonumber(vehicle) or 0
    if entity == 0 then return 0 end
    local cfg = BusShift.Config
    local maxSeats = math.max(0, math.floor(
        busShiftNumber(cfg.passengerSeatFallback, 47)))
    if type(GetVehicleMaxNumberOfPassengers) == 'function' then
        local ok, value = pcall(GetVehicleMaxNumberOfPassengers, entity)
        local number = ok and tonumber(value) or nil
        if number and number > 0 then maxSeats = math.floor(number) end
    end
    -- 服务端座位索引 0..max-1（-1 是司机座）；上限 64 防止异常模型把采样拖死。
    if maxSeats > 64 then maxSeats = 64 end

    local players = {}
    local driverPed = 0
    if type(GetPlayerPed) == 'function' then
        local ok, ped = pcall(GetPlayerPed, tonumber(source) or -1)
        driverPed = ok and tonumber(ped) or 0
    end
    if type(GetPlayers) == 'function' then
        local ok, list = pcall(GetPlayers)
        if ok and type(list) == 'table' then
            for _, playerId in ipairs(list) do
                local pedOk, ped = pcall(GetPlayerPed, tonumber(playerId) or -1)
                ped = pedOk and tonumber(ped) or 0
                if ped ~= 0 then players[ped] = true end
            end
        end
    end

    local count = 0
    for seat = 0, maxSeats - 1 do
        local ok, occupant = pcall(GetPedInVehicleSeat, entity, seat)
        local ped = ok and tonumber(occupant) or 0
        if ped ~= 0 and ped ~= driverPed and players[ped] ~= true then
            count = count + 1
        end
    end
    return count
end

--- 7 行账单（纯计算）：起步 / 站数票价 / 准点奖金 / 票款 / 里程 / 抽成 / 税。
--- 票款 = 上车总人数 × (ticketBase + ticketPerStop × 平均乘坐站数)；
--- 平均乘坐站数 = 客位·站（站间段的车内人数之和）÷ 上车总人数；
--- 末站采样代表「末站 → 总站」的回场段，不算乘客坐过的站数。
--- 静态估算（探针 / quest_econ）不传 passengerStops 时按「2.5 人/站、沿途不下车」
--- 回退到 (站数−1)/2 —— 只影响计划值，真机结算永远用实测。
--- 每行先取整再求和，净额 = 7 行之和；日志与回执用同一份 rows。
---@param parts table { stops, onTimeStops, passengers, passengerStops, distanceM }
---@return table receipt { rows, net, commission, coefficient, ticketFare, ... }
function BusShift.ComputeFare(parts)
    parts = type(parts) == 'table' and parts or {}
    local cfg = BusShift.Config.fare
    local stops = math.max(1, math.floor(busShiftNumber(parts.stops, 1)))
    local onTimeStops = math.max(0, math.min(stops,
        math.floor(busShiftNumber(parts.onTimeStops, 0))))
    local passengers = math.max(0, math.floor(busShiftNumber(parts.passengers, 0)))
    local distanceM = math.max(0, busShiftNumber(parts.distanceM, 0))
    local coefficient = BusShift.FareCoefficient(passengers, stops)

    local passengerStops = math.max(0, busShiftNumber(parts.passengerStops, 0))
    if passengers > 0 and passengerStops <= 0 then
        passengerStops = passengers * math.max(0, stops - 1) / 2
    end
    local averageRideStops = passengers > 0 and (passengerStops / passengers) or 0
    local ticketFare = busShiftMoney(passengers
        * (busShiftNumber(cfg.ticketBase, 3)
            + busShiftNumber(cfg.ticketPerStop, 2) * averageRideStops))

    local base = busShiftMoney(cfg.base)
    local stopFare = busShiftMoney(cfg.perStop * stops * coefficient)
    local onTimeBonus = busShiftMoney(cfg.onTimeBonus * onTimeStops)
    local distanceFare = busShiftMoney(cfg.perKm * distanceM / 1000)
    -- 票款走进服务收入，和站数/里程一起算抽成；准点奖金仍不抽成。
    local commission = busShiftMoney(
        (base + stopFare + ticketFare + distanceFare) * cfg.commissionRate)
    local tax = busShiftMoney(
        (base + stopFare + onTimeBonus + ticketFare + distanceFare)
            * (cfg.taxRate or 0))
    local net = base + stopFare + onTimeBonus + ticketFare + distanceFare
        - commission - tax

    local rows = {
        { id = 'base', label = '起步', amount = base, kind = 'in' },
        { id = 'stops', label = '站数票价', amount = stopFare, kind = 'in' },
        { id = 'punctuality', label = '准点奖金', amount = onTimeBonus, kind = 'in' },
        { id = 'ticket', label = '票款', amount = ticketFare, kind = 'in' },
        { id = 'distance', label = '里程', amount = distanceFare, kind = 'in' },
        { id = 'commission', label = '抽成', amount = -commission, kind = 'out' },
        { id = 'tax', label = '税', amount = -tax, kind = 'out', muted = tax == 0 },
    }

    return {
        rows = rows,
        net = net,
        gross = base + stopFare + onTimeBonus + ticketFare + distanceFare,
        commission = commission,
        tax = tax,
        coefficient = coefficient,
        ticketFare = ticketFare,
        averageRideStops = averageRideStops,
        passengerStops = passengerStops,
        stops = stops,
        onTimeStops = onTimeStops,
        passengers = passengers,
        distanceM = distanceM,
        taxRate = cfg.taxRate or 0,
        cashInHand = net,
    }
end

--- rep：准点率 ≥ 80% 全额，否则减半（向下取整）。
---@param onTimeStops number
---@param totalStops number
---@param fullRep number|nil
---@return number
function BusShift.ComputeRep(onTimeStops, totalStops, fullRep)
    local total = math.max(0, math.floor(busShiftNumber(totalStops, 0)))
    local onTime = math.max(0, math.min(total, math.floor(busShiftNumber(onTimeStops, 0))))
    local full = math.max(0, math.floor(busShiftNumber(fullRep, BusShift.Config.repFull)))
    if total <= 0 then return full end
    if onTime / total >= BusShift.Config.repFullAt then return full end
    return math.floor(full / 2)
end

-- ==============================================================
-- 班次实体（押金收/退/四结局结算在 quest_shift_common.lua）
-- ==============================================================

local busShiftVehicleAlive = QuestShiftCommon.VehicleAlive

local function busShiftSendCleanup(source, record)
    if not source or source <= 0 or type(record) ~= 'table' then return end
    -- 复用既有 route stop 下行通道；payload 故意不带 coords，
    -- 让 quest_logistics_client 的 validator 处理器直接 return。
    TriggerClientEvent('quest:client:nodeValidator', source, {
        phase = 'spawn_bus_cleanup',
        request_id = record.requestId,
        plate = record.plate,
    })
end

--- 发车失败：退押金 + 清记录 + 玩家可见 + 让任务失败（否则玩家停在无法推进的步骤里）。
local function busShiftFailSpawn(citizenid, record, reason)
    if type(record) ~= 'table' or Shifts[record.key] ~= record then return end
    local key = record.key
    Shifts[key] = nil
    if ByCitizen[citizenid] == record then ByCitizen[citizenid] = nil end
    QuestShiftCommon.SettleDeposit(SHIFT_CTX, citizenid, record, 'spawn_failed')

    local text
    if reason == 'all_spots_busy' then
        text = '公交总站的车位都占满了，请稍后再试'
    elseif reason == 'no_bus_spawns' then
        text = '公交总站没有可用车位，请联系管理员'
    elseif reason == 'off_bay' then
        text = '班次车辆没停到车位上，请稍后再试'
    else
        text = ('班次车辆没准备好（原因：%s），请稍后再试'):format(tostring(reason))
    end
    busShiftLog('发车失败', citizenid, ('原因=%s'):format(tostring(reason)))
    busShiftNotify(record.source, text, 'error')

    -- 报到步骤已经完成，没有车就永远推进不下去；直接失败掉，玩家可以重新接单。
    if record.source and type(QuestManager) == 'table'
        and type(QuestManager.FailQuest) == 'function' then
        pcall(QuestManager.FailQuest, record.source, record.questId, 'bus_spawn_failed')
    end
end

--- 收车：押金按结局结算 → 服务端删实体 → 客户端清本地引用（双侧回收）。
---@param citizenid string
---@param questId string
---@param reason string|nil shift_complete / shift_abandoned / shift_timeout_forfeit / player_dropped
---@return boolean ok
---@return string|nil reason
function BusShift.ReleaseShiftBus(citizenid, questId, reason)
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end
    if type(questId) ~= 'string' or questId == '' then return false, 'bad_quest' end
    local key = busShiftKey(citizenid, questId)
    local record = Shifts[key]
    if not record then return false, 'not_spawned' end
    Shifts[key] = nil
    if ByCitizen[citizenid] == record then ByCitizen[citizenid] = nil end
    -- 让还在队列里的到站采样链失效（token 变化后回调直接返回）。
    record.watch = nil
    record.watchToken = (tonumber(record.watchToken) or 0) + 1
    local releaseReason = tostring(reason or 'shift_end')

    -- 押金先结算：退/没收都只发生一次（记录已从表里摘掉）。
    QuestShiftCommon.SettleDeposit(SHIFT_CTX, citizenid, record, releaseReason)

    local sourceKind = QuestShiftCommon.RecycleEntity(citizenid, ENTITY_QUEST_ID, record)

    local Player = busShiftGetPlayer(nil, citizenid)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    busShiftSendCleanup(source, record)

    QuestShiftCommon.LogRecycle(SHIFT_CTX, citizenid, releaseReason, record, sourceKind)
    return true, nil
end

-- ==============================================================
-- 发车
-- ==============================================================

--- 交班时限：一次性 SetTimeout；回调先核对「还是不是这一班」，旧定时器不会误杀新班次。
---@param citizenid string
---@param record table
function BusShift.ScheduleShiftDeadline(citizenid, record)
    if type(record) ~= 'table' then return end
    local minutes = busShiftMaxMinutes(record.questId)
    if minutes <= 0 or type(SetTimeout) ~= 'function' then return end
    record.shiftStartedAt = record.shiftStartedAt or os.time()
    local seconds = math.floor(minutes * 60)
    record.deadlineAt = record.shiftStartedAt + seconds
    local delayMs = math.max(0, record.deadlineAt - os.time()) * 1000
    SetTimeout(delayMs, function()
        if Shifts[record.key] ~= record then return end
        BusShift.HandleShiftTimeout(citizenid, record.questId)
    end)
end

--- 按车牌在车位半径内找班次车。
--- 2026-12-07 真机：`SpawnAtSpots` 的 cb 以 Lua 函数作参数传给 export 时会丢
--- （模块收到 nil，日志里能看到 `发车成功` 但业务侧回调一次都不执行），
--- 车位/钥匙都由模块自己办好了，业务侧只剩「认领这辆车」——所以自己按车牌扫。
---@param record table
---@return number entity, number|nil spotIndex
local function busShiftNormalizePlate(text)
    if type(text) ~= 'string' then return nil end
    local trimmed = text:match('^%s*(.-)%s*$')
    if not trimmed or trimmed == '' then return nil end
    return trimmed:upper()
end

local function busShiftFindShiftBus(record)
    local plate = busShiftNormalizePlate(record and record.plate)
    if not plate then return 0, nil end
    local bays = type(record.bays) == 'table' and record.bays or {}
    local radius = (BusShift.Config.bayRadiusM or 8.0) + 2.0
    local okScan, vehicles = pcall(GetAllVehicles)
    if not okScan or type(vehicles) ~= 'table' then return 0, nil end
    for _, vehicle in pairs(vehicles) do
        local okPlate, text = pcall(GetVehicleNumberPlateText, vehicle)
        if okPlate and busShiftNormalizePlate(text) == plate then
            local okCoords, coords = pcall(GetEntityCoords, vehicle)
            if okCoords and coords then
                for index, bay in ipairs(bays or {}) do
                    local dx, dy = coords.x - bay.x, coords.y - bay.y
                    if (dx * dx + dy * dy) ^ 0.5 <= radius then
                        return vehicle, index
                    end
                end
                return vehicle, nil
            end
        end
    end
    return 0, nil
end

--- 报到发车：调用 custom-vehicles 的可复用生成模块，在固定车位里挑第一个空的。
---@param citizenid string
---@param questId string
---@return boolean ok
---@return string|nil reason already_spawned / deposit_missing / no_player / no_depot / no_bus_spawns
---@return number|nil shortfall
function BusShift.SpawnShiftBus(citizenid, questId)
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end
    if not BUS_QUEST_IDS[questId] then return false, 'bad_quest' end
    local key = busShiftKey(citizenid, questId)
    TimeoutNotified[key] = nil

    local existing = ByCitizen[citizenid]
    -- 僵尸/重建发车时押金已经收过：沿用到新记录，不能再扣一次、也不能吞掉。
    local carriedDeposit = QuestShiftCommon.CarriedDeposit(existing)
    if type(existing) == 'table' then
        local age = os.time() - (tonumber(existing.spawnedAt) or 0)
        local stale = existing.pending == true and age > BusShift.Config.stalePendingSec
        if not stale and (existing.pending == true or busShiftVehicleAlive(existing)) then
            busShiftLog('发车跳过', citizenid, ('原因=already_spawned 任务=%s 车牌=%s'):format(
                tostring(existing.questId), tostring(existing.plate)))
            return true, 'already_spawned'
        end
        busShiftLog('发车清理僵尸记录', citizenid, ('任务=%s 车牌=%s 年龄=%s'):format(
            tostring(existing.questId), tostring(existing.plate), tostring(age)))
        if type(existing.plate) == 'string' and existing.plate ~= '' then
            pcall(function() exports['custom-vehicles']:DeleteVehicleByPlate(existing.plate) end)
        end
        Shifts[existing.key] = nil
        ByCitizen[citizenid] = nil
    end

    --- 僵尸记录已经被摘掉；如果后面在发车前置检查就失败，押金必须原路退回。
    local function refundCarriedDeposit()
        if carriedDeposit > 0 and type(existing) == 'table' then
            QuestShiftCommon.SettleDeposit(SHIFT_CTX, citizenid, existing, 'spawn_failed')
        end
    end

    local Player = busShiftGetPlayer(nil, citizenid)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    if not source or source <= 0 then
        refundCarriedDeposit()
        return false, 'no_player'
    end
    local depot = busShiftDepot(questId)
    if not depot then
        refundCarriedDeposit()
        return false, 'no_depot'
    end
    local bays = busShiftBays(questId)
    if #bays == 0 then
        refundCarriedDeposit()
        return false, 'no_bus_spawns'
    end

    local deposit = busShiftDepositAmount(questId)
    if carriedDeposit > 0 then
        deposit = carriedDeposit
    else
        local paid, shortfall = QuestShiftCommon.ChargeDeposit(SHIFT_CTX, citizenid, deposit)
        if not paid then return false, 'deposit_missing', shortfall end
    end

    ShiftSeq = ShiftSeq + 1
    local plate = ('%s%05d'):format(
        tostring(BusShift.Config.platePrefix or 'BUS'), ShiftSeq % 100000)
    -- 站表与线路名在发车时读一次：同一班次内固定，不随客户端消息变化。
    local stopSteps = busShiftStopSteps(questId)
    local record = {
        key = key,
        citizenid = citizenid,
        questId = questId,
        source = source,
        plate = plate,
        spawnedAt = os.time(),
        pending = true,
        depot = depot,
        bays = bays,
        deposit = deposit,
        depositState = deposit > 0 and 'held' or 'none',
        stopSteps = stopSteps,
        lineName = busShiftLineName(questId, stopSteps),
        -- #573：发车时车内没有 NPC；之后每个到站采样与上一拍比较。
        passengerCount = 0,
    }
    Shifts[key] = record
    ByCitizen[citizenid] = record
    BusShift.ScheduleShiftDeadline(citizenid, record)

    local function onSpawnResult(spawnOk, plateOrReason, netId, info)
        local current = Shifts[key]
        print(('[bus-diag] 发车回调 ok=%s plate=%s netId=%s 记录在=%s'):format(
            tostring(spawnOk), tostring(plateOrReason), tostring(netId),
            tostring(current == record)))
        if current ~= record then
            -- 旧请求被 superseded / 玩家已经收车：车若已生成，按牌删掉，不留孤儿。
            if spawnOk == true then
                pcall(function() exports['custom-vehicles']:DeleteVehicleByPlate(plate) end)
            end
            return
        end
        if spawnOk ~= true then
            busShiftFailSpawn(citizenid, record, tostring(plateOrReason or 'spawn_failed'))
            return
        end
        if record.spawned == true then return end
        record.spawned = true

        record.pending = false
        record.netId = tonumber(netId) or 0
        record.entity = info and info.entity or nil
        record.bay = info and info.spotIndex or nil
        record.requestId = info and info.requestId or nil
        record.source = source
        -- S5b：从发车成功这一刻开始计时（第一站的准点目标以它为基准），
        -- 并挂上第一站的到站监视。
        record.departureAtMs = record.departureAtMs or busShiftNowMs()
        record.odometerM = tonumber(record.odometerM) or 0
        record.odoVehicle = nil
        record.odoCoords = nil
        BusShift.ArmArrivalWatch(record, 1)
        record.registered = false
        if type(QuestEntityRegistry) == 'table'
            and type(QuestEntityRegistry.Register) == 'function' then
            record.registered = pcall(QuestEntityRegistry.Register, citizenid,
                ENTITY_QUEST_ID, ENTITY_TYPE, record.netId, {
                    model = BusShift.Config.model,
                    recyclePolicy = 'on_quest_end',
                }) == true
        end

        busShiftLog('发车', citizenid, ('车位=%s 车牌=%s 钥匙=%s'):format(
            tostring(record.bay or 0), tostring(record.plate),
            (info and info.keyOk) and 'ok' or 'none'))
    end

    local cfg = BusShift.Config
    local called, sent, sendReason = pcall(function()
        return exports['custom-vehicles']:SpawnAtSpots(cfg.model, bays, {
            source = source,
            citizenid = citizenid,
            plate = plate,
            -- 复用既有 route stop 下行通道（客户端 quest_bus_client.lua 消费）。
            requestEvent = 'quest:client:nodeValidator',
            ignorePlatePrefix = BusShift.Config.platePrefix or 'BUS',
            phase = 'spawn_bus',
            requestExtra = {
                role = 'driver',
                mode = 'bus_shift',
                title = '公交 · 班次',
                detail = '正在准备班次车辆…',
                depot = { x = depot.x, y = depot.y, z = depot.z },
                bus_spawns = bays,
            },
            radius = cfg.spotRadiusM,
            verifyRadius = cfg.bayRadiusM,
            timeoutMs = cfg.spawnTimeoutMs,
            verifyTimeoutMs = cfg.verifyTimeoutMs,
            pollMs = cfg.entityPollMs,
            -- 公交的上行回报（nodeComplete/BUS_SPAWN_RESULT）真机不落地，不能等它：
            -- 请求一发出就让 custom-vehicles 自己按车牌找车，1–2 拍就能发钥匙。
            eagerVerify = true,
        }, onSpawnResult)
    end)
    -- 真机复验：export 的函数参数会丢，模块 `发车成功` 后业务侧收不到回调。
    -- 车和钥匙模块都办好了，这里自己按车牌认领，认到就往正常流程走。
    local resolveAttempt = 0
    local function busShiftResolveLoop()
        if Shifts[key] ~= record or record.spawned == true then return end
        resolveAttempt = resolveAttempt + 1
        local entity, spotIndex = busShiftFindShiftBus(record)
        if entity ~= 0 then
            local okNet, netId = pcall(NetworkGetNetworkIdFromEntity, entity)
            onSpawnResult(true, record.plate, okNet and netId or 0,
                { entity = entity, spotIndex = spotIndex, keyOk = true, via = 'plate_claim' })
            return
        end
        if resolveAttempt < 40 then
            SetTimeout(500, busShiftResolveLoop)
        else
            onSpawnResult(false, 'plate_claim_timeout', 0, {})
        end
    end
    -- 回调若同步生效（同源/探针），spawned 已经是 true，不必再起认领轮询。
    local claimDelay = tonumber(BusShift.Config.claimDelayMs) or 700
    if record.spawned ~= true then SetTimeout(claimDelay, busShiftResolveLoop) end

    if not called then
        busShiftFailSpawn(citizenid, record, 'spawn_module_unavailable')
        return false, 'spawn_module_unavailable'
    end
    if sent == false then
        busShiftFailSpawn(citizenid, record, tostring(sendReason or 'spawn_failed'))
        return false, sendReason
    end
    return true, 'pending'
end

--- 客户端生成结果回报（由 main.lua 的 quest:server:nodeComplete 分支转进来）。
--- 鉴权：只按调用方 source 解析 citizenid；requestId 必须命中该玩家自己 pending 的请求；
--- 实体存在 / 载具类型 / bus 模型 / 所选车位 8 m 的复验全部在 custom-vehicles 模块里。
---@param source number
---@param data table { request_id, ok, net_id, reason }
---@return boolean handled
---@return string|nil code
function BusShift.HandleClientSpawnResult(source, data)
    local src = tonumber(source)
    data = type(data) == 'table' and data or {}
    local requestId = data.request_id
    if type(requestId) ~= 'string' or requestId == '' then return false, 'bad_request' end
    local Player = busShiftGetPlayer(src)
    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end
    local citizenid = Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'no_citizenid' end

    local ok, handled, code = pcall(function()
        return exports['custom-vehicles']:HandleSpawnResult(
            src, citizenid, requestId, data.ok == true, tonumber(data.net_id) or 0, data.reason)
    end)
    if not ok then
        busShiftLog('发车回报异常', citizenid, ('err=%s'):format(tostring(handled)))
        return false, 'spawn_module_unavailable'
    end
    -- 2026-12-07 真机：回报被模块拒（no_pending / stale_request / duplicate_report）时
    -- 以前完全静默，玩家侧只看到 20 s 后 client_timeout，日志里分不清「没收到」和「收到了但没对上」。
    if handled ~= true then
        busShiftLog('发车回报被拒', citizenid, ('code=%s request=%s netId=%s'):format(
            tostring(code), tostring(requestId), tostring(data.net_id)))
    end
    return handled == true, code
end

-- ==============================================================
-- S5b 到站监视器（服务端权威；SetTimeout 步进，不新增 Wait/while）
-- ==============================================================

--- 车牌归一化：与 custom-vehicles 的生成模块同口径（去前后空格 + 大写）。
---@param text string|nil
---@return string|nil
local function busShiftPlateKey(text)
    if type(text) ~= 'string' then return nil end
    local trimmed = text:match('^%s*(.-)%s*$')
    if not trimmed or trimmed == '' then return nil end
    return trimmed:upper()
end

--- DoesEntityExist 在部分构建返回 1/0 而不是 boolean；两种都认。
--- 2026-12-07（#564）：strict `== true` 会把「车还在」判成解析不到。
---@param entity number|nil
---@return boolean
local function busShiftEntityUsable(entity)
    entity = tonumber(entity)
    if not entity or entity == 0 or type(DoesEntityExist) ~= 'function' then return false end
    local ok, exists = pcall(DoesEntityExist, entity)
    if not ok then return false end
    return exists == true or exists == 1
end

--- 车牌 → 实体（record.entity / record.netId 都失效时的最后兜底）。
---@param plate string|nil
---@return number entity 0 = 找不到
local function busShiftVehicleByPlate(plate)
    local wanted = busShiftPlateKey(plate)
    if not wanted or type(GetAllVehicles) ~= 'function' then return 0 end
    local okList, vehicles = pcall(GetAllVehicles)
    if not okList or type(vehicles) ~= 'table' then return 0 end
    for _, vehicle in pairs(vehicles) do
        local okPlate, text = pcall(GetVehicleNumberPlateText, vehicle)
        if okPlate and busShiftPlateKey(text) == wanted and busShiftEntityUsable(vehicle) then
            return tonumber(vehicle) or 0
        end
    end
    return 0
end

--- 两个句柄是不是同一辆班次车：句柄相等，或车牌（去空格、大写）相同。
--- 服务端句柄会因重新解析/流式加载变化，车牌才是稳定身份。
---@param a number
---@param b number
---@return boolean
local function busShiftSameVehicleByPlate(a, b)
    if a == b then return true end
    if a <= 0 or b <= 0 then return false end
    local okA, plateA = pcall(GetVehicleNumberPlateText, a)
    local okB, plateB = pcall(GetVehicleNumberPlateText, b)
    if not okA or not okB then return false end
    local keyA = busShiftPlateKey(plateA)
    local keyB = busShiftPlateKey(plateB)
    return keyA ~= nil and keyA == keyB
end

--- 读实体坐标（pcall；实体未流入时 GetEntityCoords 可能抛错/返回 nil）。
---@param entity number|nil
---@return table|nil { x, y, z }
local function busShiftReadCoords(entity)
    entity = tonumber(entity)
    if not entity or entity == 0 or type(GetEntityCoords) ~= 'function' then return nil end
    local ok, coords = pcall(GetEntityCoords, entity)
    if not ok or coords == nil then return nil end
    local x, y = tonumber(coords.x), tonumber(coords.y)
    if not x or not y then return nil end
    return { x = x, y = y, z = tonumber(coords.z) or 0.0 }
end

--- 班次车实体：优先 record.entity，失效时按 netId 反查，再失效时按车牌扫一遍，
--- 命中后回写 record.entity（下一拍就不用再扫）。
---@param record table
---@return number entity 0 = 解析不到
local function busShiftShiftVehicle(record)
    if type(record) ~= 'table' then return 0 end
    local entity = tonumber(record.entity) or 0
    if entity ~= 0 and busShiftEntityUsable(entity) then return entity end
    local netId = tonumber(record.netId) or 0
    if netId ~= 0 and type(NetworkGetEntityFromNetworkId) == 'function' then
        local ok, mapped = pcall(NetworkGetEntityFromNetworkId, netId)
        local resolved = ok and tonumber(mapped) or 0
        if resolved and resolved ~= 0 and busShiftEntityUsable(resolved) then
            record.entity = resolved
            return resolved
        end
    end
    -- 全量扫车牌不便宜：连续解析不到时最多每 2 s 试一次。
    local nowMs = busShiftNowMs()
    local lastLookup = tonumber(record.plateLookupAtMs)
    if not lastLookup or nowMs < lastLookup or nowMs - lastLookup >= 2000 then
        record.plateLookupAtMs = nowMs
        local byPlate = busShiftVehicleByPlate(record.plate)
        if byPlate ~= 0 then
            record.entity = byPlate
            return byPlate
        end
    end
    return 0
end

--- 玩家现在是不是坐在班次车里（多信号，任何一条成立即算）：
---   ① 班次车座位反查（GetPedInVehicleSeat）—— 最直接，不依赖 GetVehiclePedIsIn；
---   ② GetVehiclePedIsIn 拿到的车按句柄/车牌与班次车比对；
---   ③ GetPlayersLastVehicle（部分构建只有它能拿到）；
---   ④ 班次车网络归属是这名玩家且 ped 就在车旁（前三条都不可用时的兜底）。
--- 2026-12-07 真机（#564）：不能只认 ② —— 它返回 0 时整条到站链每拍都会清空连续计时。
---@param source number
---@param ped number
---@param shiftVehicle number
---@return boolean same
---@return number vehicle 观测到的玩家车（0 = 不确定）
---@return string via
local function busShiftPlayerInShiftVehicle(source, ped, shiftVehicle)
    local cfg = BusShift.Config
    if shiftVehicle > 0 and type(GetPedInVehicleSeat) == 'function' then
        for seat = -1, 3 do
            local ok, occupant = pcall(GetPedInVehicleSeat, shiftVehicle, seat)
            local occupantId = ok and tonumber(occupant) or 0
            if occupantId and occupantId ~= 0 and occupantId == ped then
                return true, shiftVehicle, 'seat'
            end
        end
    end

    local observed, observedKnown = 0, false
    if type(GetVehiclePedIsIn) == 'function' then
        local ok, vehicle = pcall(GetVehiclePedIsIn, ped, false)
        local candidate = ok and tonumber(vehicle) or 0
        if candidate and candidate > 0 and busShiftEntityUsable(candidate) then
            observed, observedKnown = candidate, true
            if busShiftSameVehicleByPlate(candidate, shiftVehicle) then
                return true, candidate, 'ped_in'
            end
        end
    end

    if type(GetPlayersLastVehicle) == 'function' then
        local ok, vehicle = pcall(GetPlayersLastVehicle, source)
        local candidate = ok and tonumber(vehicle) or 0
        if candidate and candidate > 0 and busShiftEntityUsable(candidate) then
            if not observedKnown then
                observed, observedKnown = candidate, true
                -- 只在「GetVehiclePedIsIn 什么都没给」时才采信 last vehicle：
                -- 否则玩家已经换到别的车，陈旧值会把班次车误判成当前车。
                if busShiftSameVehicleByPlate(candidate, shiftVehicle) then
                    return true, candidate, 'last_vehicle'
                end
            end
        end
    end

    if shiftVehicle > 0 and not observedKnown then
        local ownerMatch = false
        if type(NetworkGetEntityOwner) == 'function' then
            local ok, owner = pcall(NetworkGetEntityOwner, shiftVehicle)
            ownerMatch = ok and tonumber(owner) == source
        end
        local pedCoords = busShiftReadCoords(ped)
        local vehicleCoords = busShiftReadCoords(shiftVehicle)
        if pedCoords and vehicleCoords then
            local near = busShiftDistance(pedCoords, vehicleCoords) <= cfg.playerInVehicleRadiusM
            if near and ownerMatch then return true, shiftVehicle, 'owner_near' end
            if near then return true, shiftVehicle, 'near' end
        end
    end

    return false, observed, observedKnown and 'other_vehicle' or 'unknown'
end

--- 车速（m/s）：GetEntitySpeed → GetEntityVelocity 模长 → 同车相邻两拍位移/时间。
--- 三种来源都取不到才返回 nil（这一拍不判停稳，等下一拍）。
---@param record table
---@param vehicle number
---@param coords table
---@param nowMs number
---@return number|nil speed
---@return string via
local function busShiftReadSpeed(record, vehicle, coords, nowMs)
    if type(GetEntitySpeed) == 'function' then
        local ok, value = pcall(GetEntitySpeed, vehicle)
        local speed = ok and tonumber(value) or nil
        if speed and speed == speed and speed >= 0 then return speed, 'native' end
    end
    if type(GetEntityVelocity) == 'function' then
        local ok, velocity = pcall(GetEntityVelocity, vehicle)
        if ok and velocity then
            local vx, vy = tonumber(velocity.x), tonumber(velocity.y)
            local vz = tonumber(velocity.z) or 0.0
            if vx and vy then
                return math.sqrt(vx * vx + vy * vy + vz * vz), 'velocity'
            end
        end
    end
    local lastAt = tonumber(record and record.speedAtMs)
    if record and record.speedVehicle == vehicle and type(record.speedCoords) == 'table'
        and lastAt and nowMs > lastAt
        and (nowMs - lastAt) <= BusShift.Config.arrivalSpeedStaleMs then
        local moved = busShiftDistance(coords, record.speedCoords)
        if moved <= BusShift.Config.odometerMaxStepM then
            return moved / ((nowMs - lastAt) / 1000), 'delta'
        end
    end
    return nil, 'none'
end

--- 采样诊断开关：默认开（#564 真机取证）；确认修复后 `setr bus_arrival_log 0`
--- 只保留失败判据行（失败行不受开关影响）。
---@return boolean
local function busShiftDiagVerbose()
    if type(GetConvar) ~= 'function' then return true end
    local ok, raw = pcall(GetConvar, 'bus_arrival_log', '1')
    if not ok or raw == nil then return true end
    raw = tostring(raw)
    return not (raw == '0' or raw == 'false' or raw == 'off')
end

--- 限频采样日志：同一班次每 arrivalDiagMs 最多一行。
--- 失败判据行（车不符 / 坐标不可用 / 速度不可用 / 未进站 / 车速过快 / 监视失效）
--- 始终打；停靠计时 / 仅里程 只在 `bus_arrival_log` 开时打。
---@param record table
---@param watch table|nil
---@param stage string
---@param fields table { vehicle, shiftVehicle, distance, speed, nowMs, token, failed }
local function busShiftArrivalDiag(record, watch, stage, fields)
    if type(record) ~= 'table' then return end
    fields = type(fields) == 'table' and fields or {}
    local nowMs = tonumber(fields.nowMs) or busShiftNowMs()
    if not fields.failed and not busShiftDiagVerbose() then return end
    local lastMs = tonumber(record.diagAtMs)
    if lastMs and nowMs >= lastMs and nowMs - lastMs < BusShift.Config.arrivalDiagMs then
        return
    end
    record.diagAtMs = nowMs
    record.diagStage = stage
    local elapsedSec = 0
    if watch and tonumber(watch.enteredAtMs) then
        elapsedSec = math.max(0, (nowMs - watch.enteredAtMs) / 1000)
    end
    local distance = tonumber(fields.distance)
    local speed = tonumber(fields.speed)
    busShiftLog('到站采样', record.citizenid, (
        '站=%s 车=%s 班次车=%s 距离=%s 速度=%s 连续=%.1fs token=%s 判据=%s'):format(
        watch and tonumber(watch.index) and tostring(watch.index) or '?',
        tostring(tonumber(fields.vehicle) or 0),
        tostring(tonumber(fields.shiftVehicle) or 0),
        distance and ('%.1f'):format(distance) or '?',
        speed and ('%.1f'):format(speed) or '?',
        elapsedSec,
        tostring(fields.token or record.watchToken or 0),
        tostring(stage)))
end

--- 排下一次采样。token 变化（推进成功 / 收车 / 下一站）后旧链自然停。
--- SetTimeout 回调里的异常不能让采样链静默断掉：记录后按同一 token 续拍。
local function busShiftScheduleWatch(record, token)
    if type(SetTimeout) ~= 'function' then return end
    SetTimeout(BusShift.Config.arrivalPollMs, function()
        local ok, err = pcall(BusShift.ArrivalTick, record, token)
        if ok then return end
        busShiftLog('到站采样异常',
            type(record) == 'table' and record.citizenid or '?',
            ('err=%s'):format(tostring(err)))
        if type(record) == 'table' and Shifts[record.key] == record
            and tonumber(record.watchToken) == tonumber(token) then
            busShiftScheduleWatch(record, token)
        end
    end)
end

--- 站台坐标：停靠光标要画在站台地面上（h = 该站行驶朝向）。
---@param watch table
---@return table|nil
local function busShiftWatchStation(watch)
    local coords = type(watch) == 'table' and watch.coords or nil
    if type(coords) ~= 'table' or coords.x == nil or coords.y == nil or coords.z == nil then
        return nil
    end
    return {
        x = tonumber(coords.x),
        y = tonumber(coords.y),
        z = tonumber(coords.z),
        h = tonumber(watch.heading) or tonumber(coords.h),
    }
end

--- 到站进度下行（复用既有 quest:client:nodeValidator，0 新 net event）。
--- 客户端只负责画文案 / 停靠光标，不据此推进；dwell_s 是服务端连续停稳秒数。
--- dist_m / speed_mps 是本拍已经算过的采样值（同一 payload，不新开事件）。
---@param source number|nil
---@param record table
---@param watch table
---@param dwellSec number
---@param inZone boolean
---@param reason string|nil
---@param distM number|nil
---@param speedMps number|nil
local function busShiftSendDwell(source, record, watch, dwellSec, inZone, reason, distM, speedMps)
    local src = tonumber(source)
    if not src or src <= 0 or type(record) ~= 'table' or type(watch) ~= 'table' then
        return
    end
    TriggerClientEvent('quest:client:nodeValidator', src, {
        phase = 'bus_dwell',
        questId = record.questId,
        stepId = watch.stepId,
        index = watch.index,
        index_total = watch.indexTotal,
        line = watch.line or record.lineName,
        label = watch.label,
        heading = watch.heading,
        station = busShiftWatchStation(watch),
        dwell_s = math.max(0, tonumber(dwellSec) or 0),
        dwell_sec = BusShift.Config.dwellSec,
        in_zone = inZone == true,
        dist_m = tonumber(distM),
        speed_mps = tonumber(speedMps),
        arrival_radius_m = BusShift.Config.arrivalRadiusM,
        max_speed_mps = BusShift.Config.maxSpeedMps,
        reason = reason,
    })
end

--- 本站推进成功：客户端立即清掉停稳进度与上一次的失败提示。
---@param source number|nil
---@param record table
---@param watch table
---@param dwellSec number
local function busShiftSendArrived(source, record, watch, dwellSec)
    local src = tonumber(source)
    if not src or src <= 0 or type(record) ~= 'table' or type(watch) ~= 'table' then
        return
    end
    TriggerClientEvent('quest:client:nodeValidator', src, {
        phase = 'bus_arrived',
        questId = record.questId,
        stepId = watch.stepId,
        index = watch.index,
        index_total = watch.indexTotal,
        line = watch.line or record.lineName,
        label = watch.label,
        heading = watch.heading,
        station = busShiftWatchStation(watch),
        dwell_s = tonumber(dwellSec) or BusShift.Config.dwellSec,
        arrival_radius_m = BusShift.Config.arrivalRadiusM,
        max_speed_mps = BusShift.Config.maxSpeedMps,
    })
end

--- 到达成立：写进任务进度 + 日志 + 账单数据，然后由服务端推进该站。
--- 客户端不会收到新的 net event —— 推进走 quest_manager 既有的 step advanced 广播。
---@param record table
---@param watch table
---@param nowMs number
---@param source number|nil
---@param vehicle number|nil 本拍到站采样用的班次车实体（座位取证）
---@return boolean
local function busShiftCompleteArrival(record, watch, nowMs, source, vehicle)
    local cfg = BusShift.Config
    local stops = record.stopSteps or busShiftStopSteps(record.questId)
    record.stopSteps = stops
    local stop = stops[watch.index]
    if not stop then return false end

    local enteredAtMs = tonumber(watch.enteredAtMs) or nowMs
    local dwellSec = math.max(cfg.dwellSec, (nowMs - enteredAtMs) / 1000)
    local prevMs = tonumber(record.lastArrivalMs) or tonumber(record.departureAtMs)
        or enteredAtMs
    local prevCoords = record.lastStopCoords or record.depot
    local distanceM = busShiftDistance(prevCoords, stop.coords)
    local targetMs = prevMs
        + (distanceM * cfg.roadFactor / cfg.scheduleSpeedMps) * 1000
    local timingClass, onTime = BusShift.ClassifyTiming(enteredAtMs, targetMs)
    -- #573：人数只认服务端座位取证。相邻两站的差值 = 本站 boarded / alighted。
    local passengers = BusShift.CountPassengers(vehicle, source or record.source)
    local previous = math.max(0, busShiftNumber(record.passengerCount, 0))
    local boarded = math.max(0, passengers - previous)
    local alighted = math.max(0, previous - passengers)
    record.passengerCount = passengers
    local arrivedAt = os.time() - math.floor(dwellSec + 0.5)

    local arrival = {
        index = watch.index,
        stepId = watch.stepId,
        arrivedAt = arrivedAt,
        dwellSec = dwellSec,
        onTime = onTime,
        timingClass = timingClass,
        passengers = passengers,
        boarded = boarded,
        alighted = alighted,
    }
    record.arrivals = record.arrivals or {}
    record.arrivals[watch.index] = arrival
    record.lastArrivalMs = enteredAtMs
    record.lastStopCoords = stop.coords
    record.arrivedIndex = watch.index
    record.watch = nil
    record.watchToken = (tonumber(record.watchToken) or 0) + 1

    busShiftLog('到站', record.citizenid, (
        '线=%s 站=%d/%d 乘客=+%d/-%d 车内=%d 站名=%s 停靠=%.1fs 准点=%s'):format(
        tostring(stop.line or record.lineName or record.questId),
        watch.index, busShiftStopCount(stops), boarded, alighted, passengers,
        tostring(stop.label or watch.stepId), dwellSec, tostring(onTime)))

    local progress = {
        arrivedAt = arrivedAt,
        dwellSec = dwellSec,
        onTime = onTime,
        timingClass = timingClass,
        passengers = passengers,
        boarded = boarded,
        alighted = alighted,
    }
    local advancedOk = false
    if type(QuestManager) == 'table' and type(QuestManager.AdvanceStep) == 'function' then
        local ok, advanced, reason = pcall(QuestManager.AdvanceStep,
            record.citizenid, record.questId, watch.stepId, progress)
        if not ok or advanced ~= true then
            -- 推进失败时保留 arrivedIndex：validator 闸仍会放行（防御性兜底）。
            busShiftLog('到站推进失败', record.citizenid, ('站=%d 原因=%s'):format(
                watch.index, tostring(ok and reason or advanced)))
        else
            advancedOk = true
        end
    end
    -- 成功推进 → 客户端立即清掉停稳进度和上一次的失败提示（3 s 计时不用等）。
    if advancedOk then busShiftSendArrived(source, record, watch, dwellSec) end
    return true
end

--- 单次采样。所有 native 都包 pcall：服务端取不到坐标/速度时只跳过这一拍，
--- 绝不因为实体尚未流入而中断整条监视链。
--- 每个提前 return 都走 busShiftArrivalDiag（限频 2 s），真机一眼能看出卡在哪条判据。
---@param record table
---@param token number
function BusShift.ArrivalTick(record, token)
    if type(record) ~= 'table' then return end
    local nowMs = busShiftNowMs()
    if Shifts[record.key] ~= record then
        busShiftArrivalDiag(record, record.watch, '班次已结束',
            { nowMs = nowMs, token = token, failed = true })
        return
    end
    local watch = type(record.watch) == 'table' and record.watch or nil
    if tonumber(record.watchToken) ~= tonumber(token) or not watch then
        busShiftArrivalDiag(record, watch, '监视已失效',
            { nowMs = nowMs, token = token, failed = true })
        return
    end
    local cfg = BusShift.Config

    local function reschedule()
        if Shifts[record.key] == record and tonumber(record.watchToken) == tonumber(token) then
            busShiftScheduleWatch(record, token)
        end
    end

    local function diag(stage, fields, failed)
        fields = type(fields) == 'table' and fields or {}
        fields.nowMs = nowMs
        fields.token = token
        fields.failed = failed == true
        busShiftArrivalDiag(record, watch, stage, fields)
    end

    local function rescheduleWith(stage, fields, failed)
        diag(stage, fields, failed)
        reschedule()
    end

    local Player = busShiftGetPlayer(nil, record.citizenid)
    local source = Player and Player.PlayerData and tonumber(Player.PlayerData.source)
    -- qb-core 查询失败时退回发车时记下的 source；换了新 source 的玩家仍以查询结果为准。
    if not source or source <= 0 then source = tonumber(record.source) end
    if not source or source <= 0 then
        rescheduleWith('玩家不可用', {}, true)
        return
    end
    local okPed, ped = pcall(GetPlayerPed, source)
    ped = okPed and tonumber(ped) or 0
    if not ped or ped == 0 then
        rescheduleWith('玩家不可用', {}, true)
        return
    end

    --- 连续计时被清零时，把客户端进度也归零（只在之前确实在计时时发一次）。
    --- dist / speed 能取到就随同一条 payload 发下去，停靠光标据此判断红环/光柱。
    local function resetDwell(reason, inZone, distM, speedMps)
        if not watch.enteredAtMs then return end
        watch.enteredAtMs = nil
        busShiftSendDwell(source, record, watch, 0, inZone, reason, distM, speedMps)
    end

    -- 先解析班次车：所有「玩家在不在车里」的判据都要拿它做比对。
    local shiftVehicle = busShiftShiftVehicle(record)
    local sameVehicle, vehicle = busShiftPlayerInShiftVehicle(source, ped, shiftVehicle)
    if not sameVehicle then
        -- 下车 / 换车 / 班次车实体暂时不可见：清空连续计时，下一拍再看。
        local pedCoords = busShiftReadCoords(ped)
        local distance = (pedCoords and type(watch.coords) == 'table')
            and busShiftDistance(pedCoords, watch.coords) or nil
        resetDwell('vehicle_lost', false, distance, nil)
        record.odoVehicle = nil
        record.odoCoords = nil
        rescheduleWith('车不符', {
            vehicle = vehicle,
            shiftVehicle = shiftVehicle,
            distance = distance,
        }, true)
        return
    end

    local observed = vehicle > 0 and vehicle or shiftVehicle
    local here = busShiftReadCoords(observed)
    if not here then
        resetDwell('coords_unavailable', false)
        rescheduleWith('坐标不可用', {
            vehicle = observed,
            shiftVehicle = shiftVehicle,
        }, true)
        return
    end

    local speed = busShiftReadSpeed(record, observed, here, nowMs)
    -- 位移求速度的游标：就算这一拍取不到速度也要更新，下一拍才能算出 delta。
    record.speedVehicle = observed
    record.speedCoords = here
    record.speedAtMs = nowMs
    if not speed then
        -- 三种来源都取不到车速就不判「停稳」：宁可晚一站，也不把移动中的车算成到站。
        local distanceNoSpeed = busShiftDistance(here, watch.coords)
        resetDwell('speed_unavailable', false, distanceNoSpeed, nil)
        rescheduleWith('速度不可用', {
            vehicle = observed,
            shiftVehicle = shiftVehicle,
            distance = distanceNoSpeed,
        }, true)
        return
    end

    -- 实际里程：只累计同一辆班次车的相邻采样；超过上限视为传送，不计。
    if record.odoVehicle == observed and type(record.odoCoords) == 'table' then
        local stepM = busShiftDistance(here, record.odoCoords)
        if stepM <= cfg.odometerMaxStepM then
            record.odometerM = (tonumber(record.odometerM) or 0) + stepM
        end
    end
    record.odoCoords = here
    record.odoVehicle = observed

    -- 最后一站后到交班前（回收总站）仍要累计实际里程，但不再判到站。
    if watch.odometerOnly == true then
        rescheduleWith('仅里程', {
            vehicle = observed,
            shiftVehicle = shiftVehicle,
        }, false)
        return
    end

    local distance = busShiftDistance(here, watch.coords)
    local inZone = distance <= cfg.arrivalRadiusM
    local slow = speed < cfg.maxSpeedMps
    local sample = {
        vehicle = observed,
        shiftVehicle = shiftVehicle,
        distance = distance,
        speed = speed,
    }
    if inZone and slow then
        if not watch.enteredAtMs then watch.enteredAtMs = nowMs end
        local elapsedSec = math.max(0, (nowMs - watch.enteredAtMs) / 1000)
        if elapsedSec >= cfg.dwellSec then
            busShiftCompleteArrival(record, watch, nowMs, source, observed)
            return
        end
        -- 500 ms 心跳带一次已连续停稳秒数；客户端只画文案 / 停靠光标，不据此推进。
        busShiftSendDwell(source, record, watch, elapsedSec, true, 'dwelling',
            distance, speed)
        -- 正常情况下会先打出连续计时，再到 [bus] 到站；失败时这行停在这里/反复清零。
        rescheduleWith('停靠计时', sample, false)
        return
    end
    -- 掉出条件（离开 10 m 或速度回到 2 m/s 以上）→ 清零重计，客户端回到「停稳计时」。
    -- too_fast 的 in_zone 故意为 false（计时必须清零），但 dist/speed 一起下发，
    -- 客户端据此仍能在圈内画红色细环。
    resetDwell(inZone and 'too_fast' or 'left_zone', false, distance, speed)
    rescheduleWith(inZone and '车速过快' or '未进站', sample, true)
end

--- 给某一站挂上到站监视。重复调用（事件重复/冷启动）只保留最新 token。
---@param record table
---@param index number
---@return boolean
function BusShift.ArmArrivalWatch(record, index)
    if type(record) ~= 'table' then return false end
    local stops = record.stopSteps or busShiftStopSteps(record.questId)
    record.stopSteps = stops
    local stop = stops[tonumber(index) or 0]
    if not stop then
        print(('[bus-diag] 到站监视未挂 站=%s 模板站数=%d quest=%s'):format(
            tostring(index), #stops, tostring(record.questId)))
        record.watch = nil
        record.watchToken = (tonumber(record.watchToken) or 0) + 1
        return false
    end
    record.watchToken = (tonumber(record.watchToken) or 0) + 1
    record.watch = {
        index = stop.index,
        indexTotal = stop.indexTotal,
        stepId = stop.stepId,
        coords = stop.coords,
        label = stop.label,
        heading = stop.heading,
        line = stop.line or record.lineName,
        enteredAtMs = nil,
    }
    -- 新站重新计时/重新限频：上一站的诊断与位移游标不能带过来。
    record.diagAtMs = nil
    record.diagStage = nil
    record.speedVehicle = nil
    record.speedCoords = nil
    record.speedAtMs = nil
    busShiftScheduleWatch(record, record.watchToken)
    print(('[bus-diag] 到站监视已挂 站=%s 坐标=%s token=%s'):format(
        tostring(index), tostring(stop.coords and ('%.1f,%.1f,%.1f'):format(
            stop.coords.x, stop.coords.y, stop.coords.z) or 'nil'),
        tostring(record.watchToken)))
    return true
end

--- 最后一站完成后仍要统计回总站的实际里程：只采样里程，不再判到站。
---@param record table
---@return boolean
function BusShift.ArmOdometerOnly(record)
    if type(record) ~= 'table' then return false end
    if type(record.arrivals) ~= 'table' then return false end
    record.watchToken = (tonumber(record.watchToken) or 0) + 1
    record.watch = { odometerOnly = true }
    record.diagAtMs = nil
    record.diagStage = nil
    record.speedVehicle = nil
    record.speedCoords = nil
    record.speedAtMs = nil
    busShiftScheduleWatch(record, record.watchToken)
    return true
end

-- ==============================================================
-- 交班时限（与 taxi_trip.lua 的 ScheduleShiftDeadline / HandleShiftTimeout 同口径）
-- ==============================================================

--- 到点仍未交班：押金没收 + 双侧回收 + 任务 failed。幂等。
--- 必须先 ReleaseShiftBus 再 FailQuest：反过来 onQuestFailed 会先按 shift_failed
--- 把押金退回去，超时没收就不成立。
---@param citizenid string
---@param questId string
---@return boolean handled true = 确实结束了一个在途班次
function BusShift.HandleShiftTimeout(citizenid, questId)
    if type(citizenid) ~= 'string' or citizenid == '' then return false end
    if type(questId) ~= 'string' or questId == '' then return false end
    local key = busShiftKey(citizenid, questId)
    local record = Shifts[key]
    local handled = type(record) == 'table'
    local firstNotice = not TimeoutNotified[key]
    if handled then
        if firstNotice then
            busShiftLog('班次超时', citizenid, ('任务=%s 车牌=%s'):format(
                tostring(questId), tostring(record.plate)))
        end
        TimeoutNotified[key] = true
        BusShift.ReleaseShiftBus(citizenid, questId, 'shift_timeout_forfeit')
    end
    local Player = busShiftGetPlayer(nil, citizenid)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    if firstNotice and source and source > 0 and type(QuestManager) == 'table'
        and type(QuestManager.FailQuest) == 'function' then
        TimeoutNotified[key] = true
        pcall(QuestManager.FailQuest, source, questId, 'shift_timeout')
    end
    return handled
end

-- ==============================================================
-- S5b 结算（7 行账单 + 按准点率发 rep）
-- ==============================================================

--- 正常交班的唯一结算入口：钱走 Player.Functions.AddMoney('bank')，rep 走 AddRep。
--- 幂等：record.settled 只结算一次；记录在 ReleaseShiftBus 里摘除。
---@param citizenid string
---@param questId string
---@return table|nil receipt
function BusShift.SettleShiftFare(citizenid, questId)
    if type(citizenid) ~= 'string' or citizenid == '' then return nil end
    if type(questId) ~= 'string' or questId == '' then return nil end
    local record = Shifts[busShiftKey(citizenid, questId)]
    if type(record) ~= 'table' or record.settled == true then return nil end
    if record.questId ~= questId then return nil end
    record.settled = true

    local stops = record.stopSteps or busShiftStopSteps(questId)
    record.stopSteps = stops
    local totalStops = busShiftStopCount(stops)
    local arrivals = record.arrivals or {}
    local onTimeStops = 0
    local passengers = 0          -- 上车总人数（各站 boarded 之和）
    local passengerStops = 0      -- 客位·站（每次到站的车内人数之和）
    for index = 1, totalStops do
        local arrival = arrivals[index]
        if type(arrival) == 'table' then
            if arrival.onTime == true then onTimeStops = onTimeStops + 1 end
            passengers = passengers + math.max(0,
                busShiftNumber(arrival.boarded, busShiftNumber(arrival.passengers, 0)))
            -- 末站之后的采样是回总站段，不算「乘坐站数」。
            if index < totalStops then
                passengerStops = passengerStops
                    + math.max(0, busShiftNumber(arrival.passengers, 0))
            end
        end
    end

    -- 最后一站之后才上车的人不会出现在任何一次到站采样里：交班前再取一次证，
    -- 只把「净增」补进上车总人数（负数说明有人提前下车，不影响票款）。
    local finalVehicle = busShiftShiftVehicle(record)
    local finalCount = BusShift.CountPassengers(finalVehicle, record.source)
    local lateBoarded = math.max(0, finalCount - (tonumber(record.passengerCount) or 0))
    passengers = passengers + lateBoarded
    record.passengerCount = finalCount

    local distanceM = tonumber(record.odometerM) or 0
    local fare = BusShift.ComputeFare({
        stops = totalStops,
        onTimeStops = onTimeStops,
        passengers = passengers,
        passengerStops = passengerStops,
        distanceM = distanceM,
    })

    local template = busShiftTemplate(questId)
    local fullRep = BusShift.Config.repFull
    if template and type(template.rewards) == 'table'
        and type(template.rewards.rep) == 'table' then
        fullRep = tonumber(template.rewards.rep.bus) or fullRep
    end
    local rep = BusShift.ComputeRep(onTimeStops, totalStops, fullRep)

    local Player = busShiftGetPlayer(nil, citizenid)
    if Player then
        if fare.net > 0 then
            local paid = QuestShiftCommon.CallPlayer(
                Player, 'AddMoney', 'bank', fare.net, 'bus-fare')
            if paid ~= true then
                busShiftLog('结算入账失败', citizenid, ('金额=$%.0f'):format(fare.net))
            end
        end
        if rep > 0 and Player.Functions ~= nil then
            pcall(Player.Functions.AddRep, 'bus', rep)
        end
    end

    local minutes = 0
    if tonumber(record.departureAtMs) and tonumber(record.lastArrivalMs) then
        minutes = math.max(0, (record.lastArrivalMs - record.departureAtMs) / 60000)
    end
    local receipt = {
        rows = fare.rows,
        net = fare.net,
        gross = fare.gross,
        taxRate = fare.taxRate,
        cashInHand = fare.net,
        context = {
            quest_title = template and template.title or '公交班次',
            billable = true,
            minutes = minutes,
            distance_m = distanceM,
            stops = totalStops,
            on_time_stops = onTimeStops,
            passengers = passengers,
            passenger_stops = passengerStops,
            average_ride_stops = fare.averageRideStops,
            ticket_fare = fare.ticketFare,
            punctuality = totalStops > 0 and (onTimeStops / totalStops) or 0,
            rep = rep,
            fare_coefficient = fare.coefficient,
        },
    }
    if type(QuestSettle) == 'table' and type(QuestSettle.Issue) == 'function' then
        local settleKey = ('%s:%s'):format(questId, tostring(record.plate or record.spawnedAt))
        local issued = QuestSettle.Issue(citizenid, questId, settleKey, receipt)
        if issued then receipt = issued end
    end

    -- 日志字段必须与 7 行一一对应（真机验收要能凭这一行复算净额）；
    -- 顺序：起步 / 站数 / 准点 / 票款 / 里程 / 抽成 / 税。
    busShiftLog('结算', citizenid, ('线=%s 总站数=%d 起步=$%.0f 站数=$%.0f 准点=$%.0f '
        .. '票款=$%.0f 里程=$%.0f 抽成=$%.0f 税=$%.0f 净=$%.0f '
        .. '准点率=%d/%d 乘客=%d 均乘=%.1f站 里程=%.1fkm'):format(
        tostring(record.lineName or (template and template.lineName) or questId), totalStops,
        fare.rows[1].amount, fare.rows[2].amount, fare.rows[3].amount,
        fare.rows[4].amount, fare.rows[5].amount,
        -fare.rows[6].amount, -fare.rows[7].amount,
        fare.net, onTimeStops, totalStops, passengers,
        fare.averageRideStops, distanceM / 1000))

    QuestShiftCommon.Notify(
        Player and Player.PlayerData and Player.PlayerData.source,
        ('公交班次结算：净收入 $%.0f（准点 %d/%d，rep +%d）'):format(
            fare.net, onTimeStops, totalStops, rep), 'success')
    return receipt
end

-- ==============================================================
-- 到站失败文案（返回码只进日志，玩家只看人话）
-- ==============================================================

--- ValidateStop 的内部返回码 → 玩家可读文案。
--- 返回码本身保留给日志/测试（dwell_not_met / no_shift / wrong_stop …），
--- 不允许直接推到玩家屏幕上。
---@param code string|nil
---@return string
function BusShift.StopFailureText(code)
    local text = tostring(code or '')
    if text == 'dwell_not_met' then return '还没停稳 3 秒（或车速过快）' end
    if text == 'wrong_stop' then return '这不是当前要停靠的站点' end
    if text == 'no_shift' then return '班次还没出发或已经结束' end
    if text == 'wrong_quest' then return '当前任务不是公交班次' end
    if text == 'wrong_job' or text == 'off_duty' then return '请先以公交司机身份上班' end
    if text == 'no_vehicle' then return '请坐在班次公交里到站' end
    if text:find('too_far', 1, true) == 1 then return '离站台太远，请再靠近一点' end
    if text:find('too_fast', 1, true) == 1 then return '车速太快，请停稳后再试' end
    if text == 'invalid_step' or text == 'invalid_index' or text == 'no_coords' then
        return '站点配置异常，请联系管理员'
    end
    if text == 'no_player' or text == 'no_ped' or text == 'no_player_coords' then
        return '玩家状态异常，请稍后再试'
    end
    return '到站校验未通过，请靠近站台停稳后重试'
end

--- 把失败文案推到玩家 HUD（复用 nodeValidator；客户端 3 s 后自动清除）。
--- 注册为 validate_bus_stop 的失败处理器：返回 true 表示玩家侧已收到提示，
--- server/main.lua 不再把内部返回码当通知发出去。
---@param source number
---@param code string|nil
---@return boolean
function BusShift.NotifyStopFailure(source, code)
    local src = tonumber(source)
    if not src or src <= 0 then return false end
    TriggerClientEvent('quest:client:nodeValidator', src, {
        phase = 'bus_stop_error',
        text = BusShift.StopFailureText(code),
        code = tostring(code or ''),
        duration_ms = 3000,
    })
    return true
end

--- 防抢跑闸：只有服务端到站监视器已经判定本站在成时，客户端上报才可能通过。
--- 到站监视器会先把 arrivedIndex 写进 record 再推进；正常情况下这一步已经过去了。
---@param source number
---@param stepData table
---@param questData table|nil
---@return boolean passed
---@return string code
function BusShift.ValidateStop(source, stepData, questData)
    if type(stepData) ~= 'table' then return false, 'invalid_step' end
    local Player = busShiftGetPlayer(tonumber(source))
    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end
    local citizenid = Player.PlayerData.citizenid
    local questId = type(questData) == 'table' and questData.questId or ''
    if not BUS_QUEST_IDS[questId] then return false, 'wrong_quest' end

    local record = ByCitizen[citizenid]
    if type(record) ~= 'table' or record.questId ~= questId then return false, 'no_shift' end
    local index = tonumber(stepData.index)
    if not index or index < 1 or index ~= math.floor(index) then
        return false, 'invalid_index'
    end
    if tonumber(record.arrivedIndex) ~= index then
        -- 客户端没有权力自己宣布到站：停稳 3 s 的连续观测只在服务端做。
        return false, 'dwell_not_met'
    end

    if stepData.job then
        local job = Player.PlayerData.job
        if type(job) ~= 'table' or job.name ~= stepData.job then return false, 'wrong_job' end
        if stepData.require_duty and not job.onduty then return false, 'off_duty' end
    end

    local coords = stepData.coords
    if type(coords) ~= 'table' or coords.x == nil or coords.y == nil then
        return false, 'no_coords'
    end
    local okPed, ped = pcall(GetPlayerPed, tonumber(source))
    if not okPed or not ped or ped == 0 then return false, 'no_ped' end
    local okVehicle, vehicle = pcall(GetVehiclePedIsIn, ped, false)
    vehicle = okVehicle and tonumber(vehicle) or 0
    if stepData.require_vehicle and vehicle == 0 then return false, 'no_vehicle' end

    local okCoords, entityCoords = pcall(GetEntityCoords, vehicle ~= 0 and vehicle or ped)
    if not okCoords or entityCoords == nil or entityCoords.x == nil then
        return false, 'no_player_coords'
    end
    local distance = busShiftDistance(entityCoords, coords)
    local radius = tonumber(stepData.radius) or BusShift.Config.arrivalRadiusM
    if distance > radius then
        return false, ('too_far: %.1f > %.1f'):format(distance, radius)
    end

    if vehicle ~= 0 and stepData.max_speed_mps then
        local okSpeed, speedValue = pcall(GetEntitySpeed, vehicle)
        local speed = okSpeed and tonumber(speedValue) or nil
        local maxSpeed = tonumber(stepData.max_speed_mps) or BusShift.Config.maxSpeedMps
        if speed and speed >= maxSpeed then
            return false, ('too_fast: %.1f >= %.1f'):format(speed, maxSpeed)
        end
    end
    return true, 'ok'
end

-- 防抢跑闸必须真的注册；离线探针没有 QuestValidators 时跳过（生产由资源加载顺序保证）。
if type(QuestValidators) == 'table' and type(QuestValidators.Register) == 'function' then
    QuestValidators.Register('validate_bus_stop', BusShift.ValidateStop)
    -- 失败时由业务自己发人话文案（3 s 自动消失），main.lua 不再推内部返回码。
    if type(QuestValidators.RegisterFailureHandler) == 'function' then
        QuestValidators.RegisterFailureHandler('validate_bus_stop',
            function(source, code)
                return BusShift.NotifyStopFailure(source, code)
            end)
    end
end

-- ==============================================================
-- 重启兜底 / 启动孤儿清扫（与 taxi_trip.lua 同口径）
-- ==============================================================

--- 资源停止/重启：把内存里还挂着的押金全额退回。
---@return number refunded 处理的班次记录数
function BusShift.RefundAllShiftDeposits(reason)
    local count = QuestShiftCommon.RefundAllDeposits(SHIFT_CTX, Shifts, reason)
    Shifts = {}
    ByCitizen = {}
    TimeoutNotified = {}
    return count
end

--- 启动孤儿清扫：上一轮重启后内存表已空，车却还在世界里。
--- 按车牌前缀（BUS）删一次；不轮询、不循环。
---@return number deleted
function BusShift.SweepOrphanBuses()
    return QuestShiftCommon.SweepOrphans('bus', BusShift.Config.platePrefix or 'BUS')
end

-- 测试/诊断用：清内存态（不碰钱、不写库）。
function BusShift.Reset()
    Shifts = {}
    ByCitizen = {}
    ShiftSeq = 0
    TimeoutNotified = {}
end

--- 读班次记录（只读；测试/诊断用，不暴露在网络面）。
---@param citizenid string
---@param questId string|nil
---@return table|nil
function BusShift.GetShiftBus(citizenid, questId)
    if type(citizenid) ~= 'string' then return nil end
    if type(questId) == 'string' and questId ~= '' then
        return Shifts[busShiftKey(citizenid, questId)]
    end
    return ByCitizen[citizenid]
end

-- ==============================================================
-- 接线（复用 quest_manager 已有的服务端事件，不新增 net event）
-- ==============================================================

-- 报到步骤完成 → 发车；某一站完成 → 给下一站挂到站监视。
-- 事件名是通用的 onStepCompleted（quest_manager 每步都发，第 4 参是下一步 id）。
AddEventHandler('quest:server:onStepCompleted', function(citizenid, questId, stepId, nextStepId)
    if not BUS_QUEST_IDS[questId] then return end

    if stepId == REPORT_STEP then
        local ok, reason = BusShift.SpawnShiftBus(citizenid, questId)
        if ok then return end
        local Player = busShiftGetPlayer(nil, citizenid)
        local source = Player and Player.PlayerData and Player.PlayerData.source
        if not source or source <= 0 then return end
        if reason == 'deposit_missing' then
            -- 押金不足不发车：玩家已收到带差额的提示；任务步骤已经推进到第一站，
            -- 不结束掉就会卡在不能推进的步骤里（软锁）。
            if type(QuestManager) == 'table'
                and type(QuestManager.FailQuest) == 'function' then
                pcall(QuestManager.FailQuest, source, questId, 'deposit_missing')
            end
        elseif reason == 'no_depot' or reason == 'no_bus_spawns' then
            -- 配置错误：没有记录可走 failShiftSpawn，这里补上玩家可见提示并结束任务。
            busShiftLog('发车失败', citizenid, ('原因=%s'):format(tostring(reason)))
            busShiftNotify(source, reason == 'no_bus_spawns'
                and '公交总站没有可用车位，请联系管理员'
                or '公交总站坐标缺失，请联系管理员', 'error')
            if type(QuestManager) == 'table'
                and type(QuestManager.FailQuest) == 'function' then
                pcall(QuestManager.FailQuest, source, questId, 'bus_spawn_failed')
            end
        end
        return
    end

    -- S5b：只有「刚完成的是某一站、下一步还是某一站」才重新挂监视。
    -- 最后一站完成后 nextStepId = step_clock_out，到站监视自然结束。
    local record = ByCitizen[citizenid]
    if type(record) ~= 'table' or record.questId ~= questId then return end
    if nextStepId == 'step_clock_out' then
        -- 最后一站已过：继续采样回总站的实际里程，直到交班收车。
        BusShift.ArmOdometerOnly(record)
        return
    end
    local nextIndex = busShiftStopIndex(questId, nextStepId)
    if nextIndex then BusShift.ArmArrivalWatch(record, nextIndex) end
end)

AddEventHandler('quest:server:onQuestCompleted', function(citizenid, questId)
    if not BUS_QUEST_IDS[questId] then return end
    -- 结算必须读得到 record.arrivals / odometer，所以先结账再收车（收车会摘记录）。
    BusShift.SettleShiftFare(citizenid, questId)
    BusShift.ReleaseShiftBus(citizenid, questId, 'shift_complete')
end)

AddEventHandler('quest:server:onQuestFailed', function(citizenid, questId, reason)
    if not BUS_QUEST_IDS[questId] then return end
    -- 超时失败必须走没收路径；其他失败（死亡等）不是违约，押金全额退。
    local releaseReason = reason == 'shift_timeout' and 'shift_timeout_forfeit' or 'shift_failed'
    BusShift.ReleaseShiftBus(citizenid, questId, releaseReason)
end)

-- AbandonQuest 不走 onQuestFailed；quest_manager 在写库成功后广播这条**服务端内部**
-- 事件（不是 net event）。手机 App 的放弃走 exports['custom-quest']:AbandonQuest，
-- 不经过 quest:server:abandon 的 net handler，所以必须挂在这里才不会漏。
AddEventHandler('quest:server:onQuestAbandoned', function(citizenid, questId)
    if not BUS_QUEST_IDS[questId] then return end
    BusShift.ReleaseShiftBus(citizenid, questId, 'shift_abandoned')
end)

-- qb-core 在删除玩家前广播 Player 对象；掉线不是玩家能控制的违约 → 押金全退。
AddEventHandler('QBCore:Server:PlayerDropped', function(Player)
    local citizenid = Player and Player.PlayerData and Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return end
    local record = ByCitizen[citizenid]
    if type(record) ~= 'table' then return end
    local questId = record.questId
    BusShift.ReleaseShiftBus(citizenid, questId, 'player_dropped')
    local source = tonumber(Player.PlayerData.source)
    if source and source > 0 and type(QuestManager) == 'table'
        and type(QuestManager.AbandonQuest) == 'function' then
        pcall(QuestManager.AbandonQuest, source, questId)
    end
end)

AddEventHandler('onResourceStart', function(resourceName)
    if type(GetCurrentResourceName) == 'function'
        and resourceName ~= GetCurrentResourceName() then
        return
    end
    -- 等世界里的网络实体同步完再扫；一次性 SetTimeout，不轮询。
    if type(SetTimeout) == 'function' then
        SetTimeout(3000, function() BusShift.SweepOrphanBuses() end)
    else
        BusShift.SweepOrphanBuses()
    end
end)

AddEventHandler('onResourceStop', function(resourceName)
    if type(GetCurrentResourceName) == 'function'
        and resourceName ~= GetCurrentResourceName() then
        return
    end
    BusShift.RefundAllShiftDeposits('resource_stop')
end)

print('[bus-shift] ✅ 公交班次基础设施已就绪（押金 / 模板交班时限 / 四结局回收）')
