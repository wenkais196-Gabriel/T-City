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

    local spawn = pickup
    if type(GetSafeCoordForPed) == 'function' then
        local ok, found, safe = pcall(GetSafeCoordForPed, pickup.x, pickup.y, pickup.z, false, 0)
        if ok and found and (type(safe) == 'table' or type(safe) == 'vector3') and safe.x then
            spawn = safe
        end
    end

    local session = {
        tripId = data.trip_id,
        phase = 'assigned',
        pickup = pickup,
        destination = nil,
        passenger = nil,
        companion = nil,
        passengerState = 'waiting',
        spawnedAt = GetGameTimer(),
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

--- 推进当前 NPC 会话：等待 → 走向车门 → 上后座 → 行程中 → 到达下车。
local function UpdateActiveNpc(now)
    local session = Npc
    if not session then return end

    local ped = session.passenger
    local pedExists = ped ~= nil and NativeBool(DoesEntityExist(ped))
    local playerPed = PlayerPedId()
    local vehicle = GetVehiclePedIsIn(playerPed, false)
    if vehicle == 0 then vehicle = nil end

    if session.phase == 'assigned' then
        if not pedExists then
            session.passenger = nil
        elseif session.passengerState == 'waiting' then
            if vehicle and Distance(GetEntityCoords(vehicle), session.pickup) <= NPC_INTERACT_M then
                local door = DoorCoords(vehicle)
                if door then
                    session.vehicle = vehicle
                    session.door = door
                    pcall(function()
                        ClearPedTasks(ped)
                        TaskGoToCoordAnyMeans(ped, door.x, door.y, door.z, 1.0, 0, false, 786603, 0.0)
                    end)
                    session.passengerState = 'to_car'
                end
            elseif now - (session.spawnedAt or now) >= NPC_SPAWN_FACE_MS then
                -- 司机还没到：乘客面向司机站好，不追着玩家跑。
                pcall(function() TaskTurnPedToFaceEntity(ped, playerPed, 1500) end)
                session.spawnedAt = now
            end
        elseif session.passengerState == 'to_car' then
            if not vehicle then
                session.passengerState = 'waiting'
                session.vehicle = nil
            else
                local door = DoorCoords(vehicle)
                if door and Distance(GetEntityCoords(ped), door) <= NPC_DOOR_M then
                    session.vehicle = vehicle
                    pcall(function()
                        TaskEnterVehicle(ped, vehicle, -1, NPC_SEAT_REAR_LEFT, 1.0, 1, 0)
                    end)
                    session.passengerState = 'boarding'
                    session.boardUntil = now + 10000
                    if session.companion and NativeBool(DoesEntityExist(session.companion)) then
                        RegisterNpcDeparture(session.companion, session.pickup, nil, 0)
                        session.companion = nil
                    end
                end
            end
        elseif session.passengerState == 'boarding' then
            if NativeBool(IsPedInAnyVehicle(ped, false)) then
                session.passengerState = 'in_car'
            elseif session.boardUntil and now >= session.boardUntil and vehicle then
                pcall(function()
                    TaskEnterVehicle(ped, vehicle, -1, NPC_SEAT_REAR_LEFT, 1.0, 1, 0)
                end)
                session.boardUntil = now + 10000
            end
        end
    elseif session.phase == 'on_trip' then
        if pedExists and session.passengerState == 'in_car'
            and not NativeBool(IsPedInAnyVehicle(ped, false)) then
            -- 撞车/开门被挤出车外：不再追车，避免 NPC 追着车跑。
            session.passengerState = 'out'
        end
    elseif session.phase == 'completed' then
        -- 乘客没上成车（门被堵/车开走）也要让同行的人离开，别留一个永远等在路边的 NPC。
        if session.companion and NativeBool(DoesEntityExist(session.companion)) then
            RegisterNpcDeparture(session.companion, session.pickup, nil, 0)
            session.companion = nil
        end
        if pedExists then
            local inVehicle = GetVehiclePedIsIn(ped, false)
            if inVehicle and inVehicle ~= 0 then
                if not session.leaveTasked then
                    pcall(function() TaskLeaveVehicle(ped, inVehicle, 0) end)
                    session.leaveTasked = true
                    session.leaveAt = now + 1500
                elseif now >= (session.leaveAt or 0) then
                    RegisterNpcDeparture(ped, nil, nil, 0)
                    session.passenger = nil
                end
            else
                RegisterNpcDeparture(ped, GetEntityCoords(ped), nil, 0)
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
        Npc.leaveTasked = false
        RemoveNpcBlip()
        EnsureNpcTick(0)
    end
end

-- ==============================================================
-- 班次出租车生成（#526 跟进）：服务端单播 taxi:client:state 请求，客户端在请求携带的
-- **固定车位表**里按顺序挑第一个空的生成；netId 就绪后回报 taxi:server:shiftSpawnResult。
-- 模型加载 / netId 等待都用 SetTimeout 链，不新开 Wait 忙等。
-- ==============================================================

local SHIFT_MODEL_TIMEOUT_MS = 5000
local SHIFT_NETID_TIMEOUT_MS = 4000
local SHIFT_POLL_MS = 50
local ShiftSpawnPending = nil   -- 正在处理的 request_id（同一个请求只处理一次）

local function ReportShiftSpawn(requestId, ok, netId, reason)
    if type(requestId) ~= 'string' or requestId == '' then return end
    TriggerServerEvent('taxi:server:shiftSpawnResult', requestId, ok == true, netId or 0,
        ok and nil or tostring(reason or 'client_failed'))
end

--- 等模型加载（SetTimeout 链；RequestModel 是异步的，不能在这里 Wait）。
local function WaitForShiftModel(model, deadline, cb)
    if NativeBool(HasModelLoaded(model)) then cb(true) return end
    if GetGameTimer() >= deadline then cb(false) return end
    SetTimeout(SHIFT_POLL_MS, function() WaitForShiftModel(model, deadline, cb) end)
end

--- 等实体拿到 netId（CreateVehicle 后网络注册有几帧延迟）。
local function WaitForShiftNetId(vehicle, deadline, cb)
    local ok, netId = pcall(NetworkGetNetworkIdFromEntity, vehicle)
    if ok and type(netId) == 'number' and netId ~= 0 then cb(netId) return end
    if not NativeBool(DoesEntityExist(vehicle)) or GetGameTimer() >= deadline then cb(0) return end
    SetTimeout(SHIFT_POLL_MS, function() WaitForShiftNetId(vehicle, deadline, cb) end)
end

-- [taxi-cab-bay] begin
-- 固定车位选择：按配置顺序返回第一个空车位。
-- 空位判据：3 m 内没有载具（GetClosestVehicle），且原生可用时 IsPointClearOfEntity 不挡。
-- 原生不存在 / 参数不兼容时按「不挡」处理 —— 主判据是 GetClosestVehicle，不能因此不发车。
local CAB_BAY_BLOCK_RADIUS_M = 3.0
local CAB_BAY_VEHICLE_TYPE = 71   -- 载具类别过滤：只把汽车/摩托算占用

local function IsCabBayClear(x, y, z)
    local okVehicle, vehicle = pcall(GetClosestVehicle,
        x, y, z, CAB_BAY_BLOCK_RADIUS_M, 0, CAB_BAY_VEHICLE_TYPE)
    if not okVehicle or type(vehicle) ~= 'number' or vehicle ~= 0 then return false end
    local okClear, clear = pcall(IsPointClearOfEntity, x, y, z)
    if okClear and (clear == false or clear == 0) then return false end
    return true
end

--- 按顺序挑第一个空车位。返回 (序号, 车位) 或 (nil, 原因)。
--- 原因只有 no_cab_spawns（服务端没给车位表）与 no_clear_bay（全占满）两种。
---@param cabSpawns table|nil { { x, y, z, h }, ... }
---@return number|nil index
---@return table|string bayOrReason
local function pickClearCabBay(cabSpawns)
    local bays = {}
    for _, bay in ipairs(type(cabSpawns) == 'table' and cabSpawns or {}) do
        if type(bay) == 'table' then
            local x, y, z = tonumber(bay.x), tonumber(bay.y), tonumber(bay.z)
            if x and y and z then
                bays[#bays + 1] = { x = x, y = y, z = z, h = tonumber(bay.h) or 0.0 }
            end
        end
    end
    if #bays == 0 then return nil, 'no_cab_spawns' end
    for index, bay in ipairs(bays) do
        if IsCabBayClear(bay.x, bay.y, bay.z) then return index, bay end
    end
    return nil, 'no_clear_bay'
end
-- [taxi-cab-bay] end

local function SpawnShiftTaxi(data)
    if type(data) ~= 'table' then return end
    local requestId = tostring(data.request_id or '')
    local plate = tostring(data.plate or '')
    local modelName = tostring(data.model or 'taxi')
    if requestId == '' then return end
    if ShiftSpawnPending == requestId then return end
    ShiftSpawnPending = requestId

    local model = joaat(modelName)
    RequestModel(model)
    WaitForShiftModel(model, GetGameTimer() + SHIFT_MODEL_TIMEOUT_MS, function(loaded)
        if not loaded then
            SetModelAsNoLongerNeeded(model)
            ReportShiftSpawn(requestId, false, 0, 'model_load_failed')
            return
        end

        local bayIndex, bayOrReason = pickClearCabBay(data.cab_spawns)
        if not bayIndex then
            SetModelAsNoLongerNeeded(model)
            ReportShiftSpawn(requestId, false, 0, bayOrReason)
            return
        end
        local bay = bayOrReason

        local vehicle = CreateVehicle(model, bay.x, bay.y, bay.z, bay.h, true, false)
        SetModelAsNoLongerNeeded(model)
        if not vehicle or vehicle == 0 then
            ReportShiftSpawn(requestId, false, 0, 'create_failed')
            return
        end

        -- 真机 2026-12-06：服务端拿 netId 常常解析不到实体。显式登记成网络实体，
        -- 并把控制权留在本客户端，服务端随后才能 NetworkGetEntityFromNetworkId 命中。
        pcall(NetworkRegisterEntityAsNetworked, vehicle)
        pcall(SetEntityAsMissionEntity, vehicle, true, true)
        pcall(NetworkRequestControlOfEntity, vehicle)
        pcall(SetVehicleOnGroundProperly, vehicle)
        pcall(SetEntityAsMissionEntity, vehicle, true, true)
        pcall(SetVehicleNumberPlateText, vehicle, plate)
        pcall(SetVehicleHasBeenOwnedByPlayer, vehicle, true)
        pcall(SetVehicleNeedsToBeHotwired, vehicle, false)

        print(('[quest-taxi] 🚕 班次车已生成 车牌=%s 车位=%d 车辆=(%.1f,%.1f,%.1f) 朝向=%.1f'):format(
            plate, bayIndex, bay.x, bay.y, bay.z, bay.h))

        WaitForShiftNetId(vehicle, GetGameTimer() + SHIFT_NETID_TIMEOUT_MS, function(netId)
            if not netId or netId == 0 then
                pcall(DeleteEntity, vehicle)
                ReportShiftSpawn(requestId, false, 0, 'netid_not_ready')
                return
            end
            ReportShiftSpawn(requestId, true, netId, nil)
        end)
    end)
end

-- ==============================================================
-- HUD + 下行事件（仍是原来的两条，不新增 net event）
-- ==============================================================

RegisterNetEvent('taxi:client:state', function(data)
    if type(data) ~= 'table' then return end
    push({
        action = 'taxi',
        visible = data.visible == true,
        role = tostring(data.role or 'passenger'),
        phase = tostring(data.phase or ''),
        title = tostring(data.title or '出租车'),
        detail = tostring(data.detail or ''),
        trip_id = type(data.trip_id) == 'string' and data.trip_id or nil,
        mode = type(data.mode) == 'string' and data.mode or nil,
    })
    if data.mode == 'shift' and data.phase == 'spawn_taxi' then
        SpawnShiftTaxi(data)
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
