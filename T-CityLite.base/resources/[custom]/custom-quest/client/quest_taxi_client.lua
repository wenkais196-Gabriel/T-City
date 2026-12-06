-- client/quest_taxi_client.lua — 出租车行程 HUD + NPC 乘客（S4 / #480 / #518）
--
-- 为什么走 CEF：GTA 原生 DrawText 没有 CJK 字形，中文会画成方块。
-- 复用 html/vendor.html（同一个 ui_page）里的 `#taxi` 卡片，不新建 App。
-- 服务端只单播给参与者本人；这里只负责把状态显示出来，不做任何权限判断。
--
-- NPC 乘客（#518）是**纯表现层**：
--   * 服务端只验「司机车辆在接客点 ≤ 8 m 且速度 < 2 m/s」和真实行驶距离；
--   * 客户端按服务端推送的 assigned / on_trip / completed / cancelled 推进
--     生成 → 走向车门 → 上后座 → 到达下车 → 走向来路 25–40 m → 删除；
--   * 不新增 net event，全部复用 taxi:client:state；订单取消/班次结束一次清掉所有 NPC
--     （对齐热狗摊 #507 的 clear_all）。
--
-- 班次车生成（#526 跟进）复用同一条 taxi:client:state 下行：服务端请求、客户端在
-- 模板的**固定车位**里挑第一个空的生成并回报 netId，不新增下行 net event。
-- 不再随机找路口节点 —— 那样车会出现在「车行附近的随机位置」。
--
-- 主循环：SetTimeout 链增量推进，空闲时完全不排下一拍；不新开无限循环、也不空转等待。

local function push(payload)
    SendNUIMessage(payload)
end

local function NumberOr(value, default)
    local number = tonumber(value)
    if not number or number ~= number then return default or 0 end
    return number
end

--- FiveM 的 BOOL native 有时返回 1/0 而不是 true/false。
local function NativeBool(value)
    return value == true or value == 1
end

local function ToVec3(value)
    if type(value) == 'vector3' or type(value) == 'table' then
        local x, y, z = tonumber(value.x), tonumber(value.y), tonumber(value.z)
        if x and y then return { x = x, y = y, z = z or 0.0 } end
    end
    return nil
end

local function Distance(a, b)
    if not a or not b then return math.huge end
    local dx = (tonumber(a.x) or 0) - (tonumber(b.x) or 0)
    local dy = (tonumber(a.y) or 0) - (tonumber(b.y) or 0)
    local dz = (tonumber(a.z) or 0) - (tonumber(b.z) or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- ==============================================================
-- NPC 常量
-- ==============================================================

local NPC_MODELS = { 'a_m_y_business_01', 'a_f_y_tourist_01', 'a_m_m_farmer_01' }
-- 4 门出租车后排左座。任务书示例写的是 `-1, 0`，但 seat 0 是前排乘客位；
-- 真机验收要求「上车后坐在后座」，所以这里用 seat 1（timeout 仍是 -1）。
local NPC_SEAT_REAR_LEFT = 1
local NPC_INTERACT_M = 20.0        -- 司机车辆进入这个范围，乘客开始走向车门
local NPC_DOOR_M = 1.8             -- 走到车门这么近就上車
local NPC_DEPART_MIN_M = 25.0      -- 离场点距原点至少这么远
local NPC_DEPART_MAX_M = 40.0
local NPC_DEPART_ARRIVE_M = 2.4    -- 走到离场点这么近就算到达
local NPC_DEPART_TIMEOUT_MS = 15000
local NPC_TICK_MS = 250            -- 有 NPC 在动时的推进间隔
local NPC_SPAWN_FACE_MS = 3000     -- 司机没开车时，乘客每隔 3 s 转向司机
local NPC_BOARD_ATTEMPTS = 2       -- 上车兜底最多试 2 次（直接放座 → TaskEnterVehicle + 放座）
local NPC_BOARD_RETRY_MS = 750     -- 两次上车尝试的间隔
local NPC_ALIGHT_ARRIVE_M = 1.2    -- 离车 2–3 m 的落点这么近就算走完

-- ==============================================================
-- NPC 上下车状态机（#531）
-- 纯函数块：不碰 native / 全局，探针直接抽出来跑（taxi_shift_probe.lua）。
-- ==============================================================

-- [quest-taxi-npc-fsm] begin
local NPC_FSM_WALK_TIMEOUT_MS = 20000   -- 走到车边 20 s
local NPC_FSM_BOARD_TIMEOUT_MS = 5000   -- 上车 5 s
local NPC_ALIGHT_TIMEOUT_MS = 5000      -- 下车（含走离车 2–3 m）5 s
local NPC_ALIGHT_WANDER_MS = 1000       -- 到点后 1 s 内删除，满足「2 s 内消失」

--- 新会话：ped_spawned（已生成，等司机把车开进 20 m）。
local function NewNpcFsm(now)
    return {
        state = 'ped_spawned',
        retryUsed = false,
        walkDeadline = nil,
        boardDeadline = nil,
        updatedAt = tonumber(now) or 0,
    }
end

--- 超时：任一段超时都退回 walking_to_car 重试一次；重试后再超时 → cancelled。
---@return string action retry / cancel / none
local function NpcFsmTimeout(fsm, now)
    if type(fsm) ~= 'table' then return 'none' end
    if fsm.state ~= 'walking_to_car' and fsm.state ~= 'boarding' then return 'none' end
    if fsm.retryUsed == true then
        fsm.state = 'cancelled'
        fsm.walkDeadline = nil
        fsm.boardDeadline = nil
        return 'cancel'
    end
    fsm.retryUsed = true
    fsm.state = 'walking_to_car'
    fsm.walkDeadline = (tonumber(now) or 0) + NPC_FSM_WALK_TIMEOUT_MS
    fsm.boardDeadline = nil
    return 'retry'
end

--- 推进状态机（纯函数）。
--- flags: driverArrived / atDoor / seated / vehicleGone
---@return string action wait / walk_to_car / walk / board / seated / retry / cancel / none
local function NpcFsmStep(fsm, now, flags)
    if type(fsm) ~= 'table' then return 'none' end
    flags = type(flags) == 'table' and flags or {}
    now = tonumber(now) or 0
    fsm.updatedAt = now
    if fsm.state == 'ped_spawned' then
        if flags.driverArrived == true then
            fsm.state = 'walking_to_car'
            fsm.walkDeadline = now + NPC_FSM_WALK_TIMEOUT_MS
            return 'walk_to_car'
        end
        return 'wait'
    end
    if fsm.state == 'walking_to_car' then
        if flags.vehicleGone == true then
            fsm.state = 'ped_spawned'
            fsm.walkDeadline = nil
            return 'wait'
        end
        if flags.atDoor == true then
            fsm.state = 'boarding'
            fsm.boardDeadline = now + NPC_FSM_BOARD_TIMEOUT_MS
            return 'board'
        end
        if now >= (fsm.walkDeadline or math.huge) then
            return NpcFsmTimeout(fsm, now)
        end
        return 'walk'
    end
    if fsm.state == 'boarding' then
        if flags.seated == true then
            fsm.state = 'seated'
            fsm.boardDeadline = nil
            return 'seated'
        end
        if flags.vehicleGone == true then
            fsm.state = 'ped_spawned'
            fsm.boardDeadline = nil
            return 'wait'
        end
        if now >= (fsm.boardDeadline or math.huge) then
            return NpcFsmTimeout(fsm, now)
        end
        return 'board'
    end
    return 'none'
end

--- 新下车流程：leaving（TaskLeaveVehicle）→ walking（走离车 2–3 m）→ wandering（淡出）→ done。
local function NewNpcAlight(now)
    return {
        state = 'leaving',
        deadline = (tonumber(now) or 0) + NPC_ALIGHT_TIMEOUT_MS,
        wanderUntil = nil,
    }
end

--- 推进下车（纯函数）。flags: inVehicle / atExit。
---@return string action wait_leave / walk_away / walk / wander / delete / timeout_delete / none
local function NpcAlightStep(alight, now, flags)
    if type(alight) ~= 'table' then return 'none' end
    flags = type(flags) == 'table' and flags or {}
    now = tonumber(now) or 0
    if alight.state == 'done' then return 'delete' end
    if alight.state == 'leaving' then
        if flags.inVehicle ~= true then
            alight.state = 'walking'
            return 'walk_away'
        end
        if now >= (alight.deadline or math.huge) then
            alight.state = 'done'
            return 'timeout_delete'
        end
        return 'wait_leave'
    end
    if alight.state == 'walking' then
        if flags.atExit == true then
            alight.state = 'wandering'
            alight.wanderUntil = now + NPC_ALIGHT_WANDER_MS
            return 'wander'
        end
        if now >= (alight.deadline or math.huge) then
            alight.state = 'done'
            return 'timeout_delete'
        end
        return 'walk'
    end
    if alight.state == 'wandering' then
        if now >= (alight.wanderUntil or math.huge) then
            alight.state = 'done'
            return 'delete'
        end
        return 'wander'
    end
    return 'none'
end
-- [quest-taxi-npc-fsm] end

-- ==============================================================
-- HUD 数字格式（#532）：与热狗 FormatRentRemaining 同一套「Lua 算好、NUI 只显示」，
-- 服务端只送原始数字（distance_m / elapsed_sec / fare），格式只此一份。
-- ==============================================================

-- [quest-taxi-readout] begin
local function FormatFare(value)
    local amount = tonumber(value)
    if not amount or amount ~= amount then return '$0.00' end
    if amount < 0 then amount = 0 end
    return ('$%.2f'):format(amount)
end

local function FormatTripTime(seconds)
    local total = tonumber(seconds)
    if not total or total ~= total then return '--:--' end
    total = math.max(0, math.floor(total))
    local hours = math.floor(total / 3600)
    local minutes = math.floor((total % 3600) / 60)
    local secs = total % 60
    if hours > 0 then return ('%d:%02d:%02d'):format(hours, minutes, secs) end
    return ('%02d:%02d'):format(minutes, secs)
end

local function FormatDistance(meters)
    local distance = tonumber(meters)
    if not distance or distance ~= distance then return '0 m' end
    if distance < 0 then distance = 0 end
    if distance >= 1000 then return ('%.1f km'):format(distance / 1000) end
    return ('%d m'):format(math.floor(distance + 0.5))
end
-- [quest-taxi-readout] end

-- ==============================================================
-- 本地状态（不要提升成全局！）
-- ==============================================================

local Npc = nil               -- 当前订单的 NPC 会话
local NpcDeparting = {}       -- [ped] = { exit, deadline, state, leaveAt }
local NpcTickArmed = false
local NpcBlip = nil
local EnsureNpcTick           -- forward：SpawnNpcSession 在定义之前就要排第一拍

-- ==============================================================
-- 清理
-- ==============================================================

local function DeleteNpcPed(ped)
    if not ped then return end
    if NativeBool(DoesEntityExist(ped)) then
        pcall(function()
            SetEntityAsMissionEntity(ped, true, true)
            DeleteEntity(ped)
        end)
    end
    NpcDeparting[ped] = nil
end

local function RemoveNpcBlip()
    if NpcBlip and NativeBool(DoesBlipExist(NpcBlip)) then
        pcall(RemoveBlip, NpcBlip)
    end
    NpcBlip = nil
end

--- 一次清掉所有 NPC（订单取消 / 班次结束 / 资源停止），对齐热狗摊的 clear_all。
local function ClearAllNpcPeds()
    if Npc then
        DeleteNpcPed(Npc.passenger)
        DeleteNpcPed(Npc.companion)
    end
    Npc = nil
    local peds = {}
    for ped in pairs(NpcDeparting) do peds[#peds + 1] = ped end
    for _, ped in ipairs(peds) do DeleteNpcPed(ped) end
    NpcDeparting = {}
    RemoveNpcBlip()
end

-- ==============================================================
-- 离场：到达 / 取消 / 完成后的短动作结束 → 走向来路 25–40 m → 删除
-- ==============================================================

local function TaskDepartureWalk(ped, exit)
    if not exit then return end
    pcall(function()
        ClearPedTasks(ped)
        FreezeEntityPosition(ped, false)
        TaskGoToCoordAnyMeans(ped, exit.x, exit.y, exit.z, 1.0, 0, false, 786603, 0.0)
    end)
end

--- 登记一位 NPC 的离场。leaveDelayMs > 0 时先等下车任务落地，再走。
local function RegisterNpcDeparture(ped, origin, angleDeg, leaveDelayMs)
    if not ped or NpcDeparting[ped] then return end
    local base = origin
    if not base then
        if not NativeBool(DoesEntityExist(ped)) then return end
        base = GetEntityCoords(ped)
    end
    local angle = math.rad(tonumber(angleDeg) or math.random(0, 359))
    local distance = math.random(math.floor(NPC_DEPART_MIN_M), math.floor(NPC_DEPART_MAX_M))
    local exit = {
        x = (base.x or 0) + math.cos(angle) * distance,
        y = (base.y or 0) + math.sin(angle) * distance,
        z = base.z or 0,
    }
    local now = GetGameTimer()
    local record = {
        exit = exit,
        deadline = now + NPC_DEPART_TIMEOUT_MS,
        state = 'walking',
    }
    if leaveDelayMs and leaveDelayMs > 0 then
        record.state = 'pending_leave'
        record.leaveAt = now + leaveDelayMs
    else
        TaskDepartureWalk(ped, exit)
    end
    NpcDeparting[ped] = record
end

local function UpdateNpcDepartures(now)
    for ped, record in pairs(NpcDeparting) do
        if not NativeBool(DoesEntityExist(ped)) then
            NpcDeparting[ped] = nil
        elseif record.state == 'pending_leave' then
            if now >= (record.leaveAt or 0) then
                TaskDepartureWalk(ped, record.exit)
                record.state = 'walking'
                record.deadline = now + NPC_DEPART_TIMEOUT_MS
            end
        else
            local coords = GetEntityCoords(ped)
            local dx, dy = (coords.x or 0) - record.exit.x, (coords.y or 0) - record.exit.y
            if dx * dx + dy * dy <= NPC_DEPART_ARRIVE_M * NPC_DEPART_ARRIVE_M
                or now >= (record.deadline or 0) then
                DeleteNpcPed(ped)
            end
        end
    end
end

-- ==============================================================
-- 生成 / 上车
-- ==============================================================

--- 人行道生成点（#531）：address_pools 给的是沿街地址，先在附近找合法人行道点；
--- 找到的点仍落在车道上时再试四个方向，避免 NPC 站在马路中间。
local function ResolveNpcSpawnPoint(pickup)
    if not pickup then return nil end
    local point = { x = pickup.x, y = pickup.y, z = pickup.z }
    if type(GetSafeCoordForPed) == 'function' then
        local ok, found, safe = pcall(GetSafeCoordForPed, point.x, point.y, point.z, true, 0)
        if ok and found and (type(safe) == 'table' or type(safe) == 'vector3') and safe.x then
            point = { x = safe.x, y = safe.y, z = safe.z }
        end
    end

    local function onRoad(coords)
        if type(IsPointOnRoad) ~= 'function' then return false end
        local ok, value = pcall(IsPointOnRoad, coords.x, coords.y, coords.z, false)
        return ok and (value == true or value == 1)
    end
    if not onRoad(point) then return point end

    local offsets = { { 3.0, 0.0 }, { -3.0, 0.0 }, { 0.0, 3.0 }, { 0.0, -3.0 } }
    for _, offset in ipairs(offsets) do
        local x, y = point.x + offset[1], point.y + offset[2]
        local ok, found, safe = pcall(GetSafeCoordForPed, x, y, point.z, true, 0)
        if ok and found and (type(safe) == 'table' or type(safe) == 'vector3') and safe.x then
            local candidate = { x = safe.x, y = safe.y, z = safe.z }
            if not onRoad(candidate) then return candidate end
        end
    end
    return point
end

--- 生成后的落地校验：贴地（PlaceObjectOnGroundProperly / 地面 Z），
--- 明显掉进虚空（z < -100）才删掉重来 —— 不误伤坡地/高架下的合法人行道。
local function GroundNpcPed(ped, coords)
    if not ped or ped == 0 or not coords then return end
    pcall(function()
        local ok, groundZ = GetGroundZFor_3dCoord(coords.x, coords.y, coords.z + 2.0, false)
        if ok and groundZ and groundZ > 0.1 then
            SetEntityCoords(ped, coords.x, coords.y, groundZ + 0.1, false, false, false, true)
        else
            PlaceObjectOnGroundProperly(ped)
        end
    end)
end

local function SpawnNpcPed(modelName, coords, heading)
    local model = joaat(modelName)
    RequestModel(model)
    local deadline = GetGameTimer() + 3000
    while not NativeBool(HasModelLoaded(model)) and GetGameTimer() < deadline do
        Wait(50)
    end
    if not NativeBool(HasModelLoaded(model)) then
        SetModelAsNoLongerNeeded(model)
        return nil
    end

    local ped = CreatePed(4, model, coords.x, coords.y, coords.z, heading or 0.0, true, true)
    SetModelAsNoLongerNeeded(model)
    if not ped or ped == 0 or not NativeBool(DoesEntityExist(ped)) then return nil end

    GroundNpcPed(ped, coords)
    local landed = GetEntityCoords(ped)
    if landed and (landed.z or 0) < -100.0 then
        DeleteNpcPed(ped)
        return nil
    end

    pcall(function()
        SetEntityAsMissionEntity(ped, true, true)
        SetEntityInvincible(ped, true)
        SetBlockingOfNonTemporaryEvents(ped, true)
        SetPedCanRagdoll(ped, false)
    end)
    return ped
end

--- 车门旁的站位（左后门 1.2 m 外）；车辆模型不同也够近，TaskEnterVehicle 会自己找座。
local function DoorCoords(vehicle)
    if not vehicle or vehicle == 0 or not NativeBool(DoesEntityExist(vehicle)) then return nil end
    local ok, coords = pcall(GetOffsetFromEntityInWorldCoords, vehicle, -0.6, -1.1, 0.0)
    if ok and coords then return coords end
    return GetEntityCoords(vehicle)
end

local function SetNpcBlip(coords, label)
    RemoveNpcBlip()
    if not coords then return end
    local ok, blip = pcall(AddBlipForCoord, coords.x, coords.y, coords.z)
    if not ok or not blip then return end
    NpcBlip = blip
    pcall(function()
        SetBlipSprite(blip, 198)
        SetBlipColour(blip, 5)
        SetBlipScale(blip, 1.0)
        SetBlipAsShortRange(blip, false)
        BeginTextCommandSetBlipName('STRING')
        AddTextComponentSubstringPlayerName(label or 'NPC fare')
        EndTextCommandSetBlipName(blip)
        SetBlipRoute(blip, true)
        SetBlipRouteColour(blip, 5)
    end)
end

local function SpawnNpcSession(data)
    local pickup = ToVec3(data.pickup)
    if not pickup then return end

    local spawn = ResolveNpcSpawnPoint(pickup) or pickup
    local now = GetGameTimer()

    local session = {
        tripId = data.trip_id,
        phase = 'assigned',
        pickup = pickup,
        destination = nil,
        passenger = nil,
        companion = nil,
        fsm = NewNpcFsm(now),
        spawnedAt = now,
        vehicle = nil,
        spawning = true,   -- CreatePed 在另一个线程里 yield；期间别让 tick 把空会话清掉
    }
    Npc = session
    SetNpcBlip(pickup, 'NPC fare')

    local heading = 0.0
    local okHeading, value = pcall(GetEntityHeading, PlayerPedId())
    if okHeading and type(value) == 'number' then heading = value end
    local companionCoords = { x = spawn.x + 1.5, y = spawn.y, z = spawn.z }

    -- CreatePed 前要 RequestModel → 会 yield，不能在网络事件回调里直接做。
    CreateThread(function()
        local passenger = SpawnNpcPed(NPC_MODELS[math.random(#NPC_MODELS)], spawn, heading)
        local companion = SpawnNpcPed(NPC_MODELS[math.random(#NPC_MODELS)], companionCoords, heading)
        if not Npc or Npc.tripId ~= session.tripId then
            DeleteNpcPed(passenger)
            DeleteNpcPed(companion)
            return
        end
        Npc.passenger = passenger
        Npc.companion = companion
        Npc.spawning = false
        EnsureNpcTick()
    end)
end

--- 新订单来了但上一单的 NPC 还在：先让他们下车/走开，再挂新会话。
local function RetireNpcSession()
    local old = Npc
    Npc = nil
    if not old then return end
    local function retire(ped)
        if not ped or not NativeBool(DoesEntityExist(ped)) then return end
        local vehicle = GetVehiclePedIsIn(ped, false)
        if vehicle and vehicle ~= 0 then
            pcall(function() TaskLeaveVehicle(ped, vehicle, 0) end)
            RegisterNpcDeparture(ped, nil, nil, 2000)
        else
            RegisterNpcDeparture(ped, GetEntityCoords(ped), nil, 0)
        end
    end
    retire(old.passenger)
    retire(old.companion)
end

--- NPC 是否已经坐在约定的后座（GetPedInVehicleSeat 是唯一判据）。
local function NpcSeated(ped, vehicle)
    if not ped or ped == 0 or not vehicle or vehicle == 0 then return false end
    local ok, seatPed = pcall(GetPedInVehicleSeat, vehicle, NPC_SEAT_REAR_LEFT)
    return ok and seatPed == ped
end

--- 上车兜底（#531）：先 SetPedIntoVehicle；座位不对再 TaskEnterVehicle + SetPedIntoVehicle。
local function BoardNpc(ped, vehicle)
    if not ped or ped == 0 or not vehicle or vehicle == 0 then return false end
    pcall(SetPedIntoVehicle, ped, vehicle, NPC_SEAT_REAR_LEFT)
    if NpcSeated(ped, vehicle) then return true end
    pcall(function()
        ClearPedTasks(ped)
        TaskEnterVehicle(ped, vehicle, -1, NPC_SEAT_REAR_LEFT, 1.0, 1, 0)
        SetPedIntoVehicle(ped, vehicle, NPC_SEAT_REAR_LEFT)
    end)
    return NpcSeated(ped, vehicle)
end

local function TaskWalkToDoor(ped, door)
    if not ped or not door then return end
    pcall(function()
        ClearPedTasks(ped)
        FreezeEntityPosition(ped, false)
        TaskGoToCoordAnyMeans(ped, door.x, door.y, door.z, 1.0, 0, false, 786603, 0.0)
    end)
end

--- 下车落点：车左侧 2.5 m（后门同侧）；车没了就从乘客脚下朝当前朝向走 2.5 m。
local function AlightExitCoords(vehicle, ped)
    if vehicle and vehicle ~= 0 and NativeBool(DoesEntityExist(vehicle)) then
        local ok, coords = pcall(GetOffsetFromEntityInWorldCoords, vehicle, -2.5, -1.0, 0.0)
        if ok and coords then return { x = coords.x, y = coords.y, z = coords.z } end
    end
    local coords = GetEntityCoords(ped)
    local heading = 0.0
    local okHeading, value = pcall(GetEntityHeading, ped)
    if okHeading and type(value) == 'number' then heading = value end
    return {
        x = (coords.x or 0) + math.cos(math.rad(heading)) * 2.5,
        y = (coords.y or 0) + math.sin(math.rad(heading)) * 2.5,
        z = coords.z or 0,
    }
end

--- 推进当前 NPC 会话：ped_spawned → walking_to_car → boarding → seated → 到达下车。
local function UpdateActiveNpc(now)
    local session = Npc
    if not session then return end

    local ped = session.passenger
    local pedExists = ped ~= nil and NativeBool(DoesEntityExist(ped))
    local playerPed = PlayerPedId()
    local playerVehicle = GetVehiclePedIsIn(playerPed, false)
    if playerVehicle == 0 then playerVehicle = nil end

    -- 司机下车后仍以会话里登记的车为交互对象（车门/座位还在这辆车上）。
    local vehicle = playerVehicle
    if not vehicle and session.vehicle and NativeBool(DoesEntityExist(session.vehicle)) then
        vehicle = session.vehicle
    end

    if session.phase == 'assigned' then
        if not pedExists then
            session.passenger = nil
        else
            local driverArrived = false
            local door = nil
            if playerVehicle then
                driverArrived = Distance(GetEntityCoords(playerVehicle), session.pickup) <= NPC_INTERACT_M
                if driverArrived then door = DoorCoords(playerVehicle) end
            end
            if not door and vehicle then door = DoorCoords(vehicle) end
            local pedCoords = GetEntityCoords(ped)
            local atDoor = door ~= nil and Distance(pedCoords, door) <= NPC_DOOR_M
            local seatedVehicle = GetVehiclePedIsIn(ped, false)
            if seatedVehicle == 0 then seatedVehicle = nil end
            local seated = seatedVehicle ~= nil and NpcSeated(ped, seatedVehicle)
            local action = NpcFsmStep(session.fsm, now, {
                driverArrived = driverArrived,
                atDoor = atDoor,
                seated = seated,
                vehicleGone = vehicle == nil,
            })

            if action == 'walk_to_car' then
                session.vehicle = playerVehicle
                session.door = door
                session.boardTries = 0
                session.boardNextAt = 0
                TaskWalkToDoor(ped, door)
                print(('[taxi] NPC 上车 阶段=walking_to_car 距离=%d'):format(
                    math.floor((door and Distance(pedCoords, door) or 0) + 0.5)))
            elseif action == 'walk' then
                -- 车辆挪了 >2 m：重下走位任务（不消耗重试次数）。
                if door and (not session.door or Distance(door, session.door) > 2.0) then
                    session.door = door
                    TaskWalkToDoor(ped, door)
                end
                if not driverArrived and now - (session.faceAt or 0) >= NPC_SPAWN_FACE_MS then
                    -- 司机还没到：乘客面向司机站好，不追着玩家跑。
                    pcall(function() TaskTurnPedToFaceEntity(ped, playerPed, 1500) end)
                    session.faceAt = now
                end
            elseif action == 'board' then
                if door then session.door = door end
                if vehicle then
                    if session.companion and NativeBool(DoesEntityExist(session.companion)) then
                        RegisterNpcDeparture(session.companion, session.pickup, nil, 0)
                        session.companion = nil
                    end
                    local tries = session.boardTries or 0
                    if tries < NPC_BOARD_ATTEMPTS and now >= (session.boardNextAt or 0) then
                        session.boardTries = tries + 1
                        session.boardNextAt = now + NPC_BOARD_RETRY_MS
                        local seatedNow = BoardNpc(ped, vehicle)
                        print(('[taxi] NPC 上车 阶段=boarding 座位=%d 距离=%d 尝试=%d 结果=%s'):format(
                            NPC_SEAT_REAR_LEFT,
                            math.floor(Distance(GetEntityCoords(ped), GetEntityCoords(vehicle)) + 0.5),
                            session.boardTries, seatedNow and 'seated' or 'retry'))
                    end
                end
            elseif action == 'seated' then
                if not session.boardedLogged then
                    session.boardedLogged = true
                    local distance = vehicle
                        and Distance(GetEntityCoords(ped), GetEntityCoords(vehicle)) or 0
                    print(('[taxi] NPC 上车 阶段=boarding 座位=%d 距离=%d 结果=ok'):format(
                        NPC_SEAT_REAR_LEFT, math.floor(distance + 0.5)))
                end
            elseif action == 'retry' then
                print('[taxi] NPC 上车 阶段=retry 结果=retry 原因=timeout')
                session.boardTries = 0
                session.boardNextAt = 0
                if door then
                    session.door = door
                    TaskWalkToDoor(ped, door)
                end
            elseif action == 'cancel' then
                if not session.cancelSent then
                    session.cancelSent = true
                    print('[taxi] NPC 上车 阶段=cancel 结果=cancel 原因=timeout')
                    -- 复用既有上行事件（不新增 net event）；服务端按「司机取消」不收钱、不扣 rep。
                    TriggerServerEvent('taxi:server:cancel', session.tripId, 'npc_board_failed')
                    ClearAllNpcPeds()
                end
            elseif action == 'wait' then
                session.door = nil
                session.boardTries = 0
                session.boardNextAt = 0
                if now - (session.faceAt or 0) >= NPC_SPAWN_FACE_MS then
                    pcall(function() TaskTurnPedToFaceEntity(ped, playerPed, 1500) end)
                    session.faceAt = now
                end
            end
        end
    elseif session.phase == 'on_trip' then
        if pedExists and session.fsm and session.fsm.state == 'seated'
            and not NativeBool(IsPedInAnyVehicle(ped, false)) then
            -- 撞车/开门被挤出车外：不再追车，避免 NPC 追着车跑。
            session.ejected = true
        end
    elseif session.phase == 'completed' then
        -- 乘客没上成车（门被堵/车开走）也要让同行的人离开，别留一个永远等在路边的 NPC。
        if session.companion and NativeBool(DoesEntityExist(session.companion)) then
            RegisterNpcDeparture(session.companion, session.pickup, nil, 0)
            session.companion = nil
        end
        if pedExists then
            local pedVehicle = GetVehiclePedIsIn(ped, false)
            if pedVehicle == 0 then pedVehicle = nil end
            if not session.alight then
                session.alight = NewNpcAlight(now)
                session.alightExit = AlightExitCoords(pedVehicle, ped)
                if pedVehicle then
                    pcall(function() TaskLeaveVehicle(ped, pedVehicle, 0) end)
                end
            end
            -- 用水平距离判定落点：坡道/路沿的 z 差不应把「已经走到车边」误判成没走到。
            local pedNow = GetEntityCoords(ped)
            local atExit = false
            if session.alightExit then
                local dx = (pedNow.x or 0) - (session.alightExit.x or 0)
                local dy = (pedNow.y or 0) - (session.alightExit.y or 0)
                atExit = dx * dx + dy * dy <= NPC_ALIGHT_ARRIVE_M * NPC_ALIGHT_ARRIVE_M
            end
            local action = NpcAlightStep(session.alight, now, {
                inVehicle = pedVehicle ~= nil,
                atExit = atExit,
            })
            if action == 'walk_away' then
                TaskDepartureWalk(ped, session.alightExit)
            elseif action == 'wander' then
                if not session.wanderStarted then
                    session.wanderStarted = true
                    pcall(function()
                        ClearPedTasks(ped)
                        TaskWanderStandard(ped, 10.0, 10)
                        SetEntityAlpha(ped, 0, false)
                    end)
                    print('[taxi] NPC 下车 结果=ok')
                end
            elseif action == 'delete' then
                DeleteNpcPed(ped)
                session.passenger = nil
            elseif action == 'timeout_delete' then
                -- 门被堵/车撞坏下不来：5 s 后直接删，不留悬浮 NPC。
                print('[taxi] NPC 下车 结果=timeout')
                DeleteNpcPed(ped)
                session.passenger = nil
            end
        else
            session.passenger = nil
        end
    end

    if not session.spawning and not session.passenger and not session.companion then
        Npc = nil
    end
end

-- ==============================================================
-- 增量主循环：SetTimeout 链，空闲时不排下一次
-- ==============================================================

local function NpcTick()
    NpcTickArmed = false
    local now = GetGameTimer()
    UpdateNpcDepartures(now)
    UpdateActiveNpc(now)
    if Npc or next(NpcDeparting) ~= nil then
        EnsureNpcTick()
    end
end

EnsureNpcTick = function(delayMs)
    if NpcTickArmed then return end
    NpcTickArmed = true
    SetTimeout(delayMs or NPC_TICK_MS, NpcTick)
end

-- ==============================================================
-- 下行状态 → NPC 生命周期
-- ==============================================================

local function OnNpcState(data)
    local phase = tostring(data.phase or '')

    if data.clear_npc == true or data.visible == false
        or phase == 'cancelled' or phase == 'shift_end' then
        ClearAllNpcPeds()
        return
    end

    if phase == 'assigned' then
        if type(data.trip_id) ~= 'string' or type(data.pickup) ~= 'table' then return end
        if Npc and Npc.tripId == data.trip_id then
            Npc.phase = 'assigned'
            return
        end
        RetireNpcSession()
        SpawnNpcSession(data)
        return
    end

    if phase == 'on_trip' then
        if not Npc or Npc.tripId ~= data.trip_id then return end
        Npc.phase = 'on_trip'
        Npc.destination = ToVec3(data.destination)
        if Npc.destination then SetNpcBlip(Npc.destination, 'Drop-off') end
        return
    end

    if phase == 'completed' then
        if not Npc or Npc.tripId ~= data.trip_id then return end
        Npc.phase = 'completed'
        RemoveNpcBlip()
        EnsureNpcTick(0)
    end
end

-- ==============================================================
-- 班次出租车生成（#526 跟进）：生成逻辑已经收进 custom-vehicles 的可复用模块
-- （server/client/spawn_at_spots.lua）：服务端选固定车位 + 15 s 非阻塞复验，
-- 客户端 CreateVehicle 后 SetNetworkIdCanMigrate 并回报。这里只做跨资源调用与失败兜底。
--
-- 为什么不再在 quest 客户端里写一套：真机 2026-12-06 证明「客户端拿到 netId ≠ 服务端
-- 可见」，修这个问题要同时改选位、等待、清理、发钥匙；再复制到别的任务车就会再踩一遍。
-- 不新增 net event：仍然复用 taxi:client:state（下行）与 taxi:server:shiftSpawnResult（上行）。
-- ==============================================================

local function ReportShiftSpawn(requestId, ok, netId, reason)
    if type(requestId) ~= 'string' or requestId == '' then return end
    TriggerServerEvent('taxi:server:shiftSpawnResult', requestId, ok == true, netId or 0,
        ok and nil or tostring(reason or 'client_failed'))
end

--- 交给 custom-vehicles 的可复用模块生成（服务端已选好车位，客户端只负责创建/登记/回报）。
--- 模块导出不可用时仍然要让服务端看见失败，否则玩家只会看到「接了任务没反应」。
local function SpawnShiftTaxi(data)
    if type(data) ~= 'table' then return end
    local requestId = tostring(data.request_id or '')
    if requestId == '' then return end
    local ok = pcall(function()
        exports['custom-vehicles']:SpawnAtSpots(data, 'taxi:server:shiftSpawnResult')
    end)
    if not ok then
        ReportShiftSpawn(requestId, false, 0, 'spawn_module_unavailable')
    end
end

-- ==============================================================
-- HUD + 下行事件（仍是原来的两条，不新增 net event）
-- ==============================================================

RegisterNetEvent('taxi:client:state', function(data)
    if type(data) ~= 'table' then return end
    -- #532：服务端只送原始数字，格式化只走 FormatFare / FormatTripTime / FormatDistance
    -- （与热狗 FormatRentRemaining 同一套「Lua 算好、NUI 只显示」）。
    local distanceM = NumberOr(data.distance_m, 0)
    local elapsedSec = NumberOr(data.elapsed_sec, 0)
    local fare = NumberOr(data.fare, 0)
    push({
        action = 'taxi',
        visible = data.visible == true,
        role = tostring(data.role or 'passenger'),
        phase = tostring(data.phase or ''),
        title = tostring(data.title or '出租车'),
        detail = tostring(data.detail or ''),
        trip_id = type(data.trip_id) == 'string' and data.trip_id or nil,
        mode = type(data.mode) == 'string' and data.mode or nil,
        has_meter = data.visible == true,
        distance_m = distanceM,
        elapsed_sec = elapsedSec,
        fare = fare,
        distance_text = FormatDistance(distanceM),
        trip_time_text = FormatTripTime(elapsedSec),
        fare_text = FormatFare(fare),
        plate = type(data.plate) == 'string' and data.plate ~= '' and data.plate or nil,
        destination_label = type(data.destination_label) == 'string'
            and data.destination_label ~= '' and data.destination_label or nil,
    })
    if data.mode == 'shift' and data.phase == 'spawn_taxi' then
        SpawnShiftTaxi(data)
        return
    end
    -- 服务端 15 s 内没看到这辆车（或复验失败）时，让本客户端删掉自己创建的那辆。
    if data.mode == 'shift' and data.phase == 'spawn_taxi_cleanup' then
        pcall(function()
            exports['custom-vehicles']:DespawnSpawned(data.plate, data.request_id)
        end)
        return
    end
    if data.mode == 'npc' then
        OnNpcState(data)
    end
end)

RegisterNetEvent('taxi:client:offer', function(data)
    if type(data) ~= 'table' then return end
    push({
        action = 'taxi',
        visible = data.visible == true,
        role = 'driver',
        phase = 'offer',
        title = '出租车 · 新单',
        detail = tostring(data.detail or '新单'),
        trip_id = type(data.trip_id) == 'string' and data.trip_id or nil,
        has_meter = false,
    })
end)

-- ==============================================================
-- 任务结束 / 资源停止：NPC 必须一次清干净（clear_all）
-- ==============================================================

local function ClearNpcForQuest(data)
    local questId = nil
    if type(data) == 'table' then questId = data.quest_id or data.questId end
    if questId == 'taxi_shift' then ClearAllNpcPeds() end
end

if Config and Config.Quest and Config.Quest.Events then
    AddEventHandler(Config.Quest.Events.QUEST_COMPLETED, ClearNpcForQuest)
    AddEventHandler(Config.Quest.Events.QUEST_FAILED, ClearNpcForQuest)
    AddEventHandler(Config.Quest.Events.QUEST_ABANDONED, ClearNpcForQuest)
end

-- 资源重启/停止时不能留一块 HUD 或一群 NPC 在屏幕上。
AddEventHandler('onResourceStop', function(resourceName)
    if resourceName ~= GetCurrentResourceName() then return end
    ClearAllNpcPeds()
    push({ action = 'taxi', visible = false })
end)

print('[quest-taxi] ✅ 行程 HUD + NPC 乘客已就绪')
