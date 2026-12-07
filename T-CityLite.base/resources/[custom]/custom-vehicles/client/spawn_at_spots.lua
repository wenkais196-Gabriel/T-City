-- spawn_at_spots.lua — 在服务端选定的生成点创建载具、登记网络实体、回报结果（客户端）
--
-- 与 server/spawn_at_spots.lua 配套；**不注册 net event**：调用方在自己的下行 handler 里
-- 调 exports['custom-vehicles']:SpawnAtSpots(request, resultEvent)，客户端用调用方已有的
-- 上行事件回报 (requestId, ok, netId, reason)。
--
-- 为什么必须 SetNetworkIdCanMigrate(netId, true)（真机 2026-12-06 的教训）：
--   CreateVehicle(..., isNetwork=true) 只保证「这是网络实体」，不保证创建者离开 scope 后
--   网络对象能迁移给服务端/其他客户端。不调用这个 native 时，服务端 NetworkGetEntityFromNetworkId
--   会一直返回 0（entity_missing），而车其实已经出现在世界里 —— 出租车班次就是这样假失败的。
--   所以序列按 qb-core/client/functions.lua:464 QBCore.Functions.SpawnVehicle 来：
--   joaat(model) → CreateVehicle(..., true, false) → NetworkGetNetworkIdFromEntity →
--   SetVehicleHasBeenOwnedByPlayer → **SetNetworkIdCanMigrate** → SetVehicleNeedsToBeHotwired(false) → 油量。
--
-- request: { request_id, model, plate, spot = { x, y, z, h }, timeout_ms }
-- 失败原因：model_load_failed / create_failed / netid_not_ready / client_spawn_error。

local SPAWN_GROUND_LIFT_M = 0.5   -- 车位 z 是地面；抬 0.5 m 再落正，避免生成在地面里被弹飞
local SPAWN_POLL_MS = 50

--- [request_id] = { vehicle, plate, netId }：清理时按 requestId 找回本地实体。
local SpawnedVehicles = {}

local function NativeBool(value)
    return value == true or value == 1
end

--- 车牌归一化：与服务端 normalizePlate 同口径（去前后空格 + 大写）。
---@param text string|nil
---@return string|nil
local function NormalizePlate(text)
    if type(text) ~= 'string' then return nil end
    local trimmed = text:match('^%s*(.-)%s*$')
    if not trimmed or trimmed == '' then return nil end
    return trimmed:upper()
end

--- 回报调用方已有的上行事件。事件名由调用方传入，模块自己不注册 net event。
--- 也接受函数回调：调用方需要在现有上行事件上包一层自己的 payload 时（bus 的
--- BUS_SPAWN_RESULT），不必为此新增一个 net event。
---@param resultEvent string|function|nil
---@param requestId string
---@param ok boolean
---@param netId number
---@param reason string|nil
local function Report(resultEvent, requestId, ok, netId, reason)
    if type(resultEvent) == 'function' then
        resultEvent(requestId, ok, netId, reason)
        return true
    end
    if type(resultEvent) ~= 'string' or resultEvent == '' then return false end
    TriggerServerEvent(resultEvent, requestId, ok, netId, reason)
    return true
end

--- 等模型加载（SetTimeout 链；RequestModel 是异步的，不能在这里 Wait）。
---@param model number
---@param deadline number
---@param cb fun(loaded:boolean)
local function WaitForModel(model, deadline, cb)
    if NativeBool(HasModelLoaded(model)) then cb(true) return end
    if GetGameTimer() >= deadline then cb(false) return end
    SetTimeout(SPAWN_POLL_MS, function() WaitForModel(model, deadline, cb) end)
end

--- 等非零 netId（CreateVehicle 后网络注册有几帧延迟）。
---@param vehicle number
---@param deadline number
---@param cb fun(netId:number)
local function WaitForNetId(vehicle, deadline, cb)
    local ok, netId = pcall(NetworkGetNetworkIdFromEntity, vehicle)
    if ok and type(netId) == 'number' and netId ~= 0 then cb(netId) return end
    if not NativeBool(DoesEntityExist(vehicle)) or GetGameTimer() >= deadline then cb(0) return end
    SetTimeout(SPAWN_POLL_MS, function() WaitForNetId(vehicle, deadline, cb) end)
end

--- 在 request.spot 创建载具；拿到 netId 后允许迁移、写牌、回报。
---@param request table
---@param resultEvent string|nil
local function CreateAtSpot(request, resultEvent)
    local requestId = tostring(request.request_id or '')
    if requestId == '' then return end
    local spot = request.spot
    if type(spot) ~= 'table' then
        Report(resultEvent, requestId, false, 0, 'create_failed')
        return
    end
    local x, y, z = tonumber(spot.x), tonumber(spot.y), tonumber(spot.z)
    if not x or not y or not z then
        Report(resultEvent, requestId, false, 0, 'create_failed')
        return
    end
    local heading = tonumber(spot.h) or 0.0
    local plate = tostring(request.plate or '')
    local model = type(request.model) == 'number' and request.model
        or joaat(tostring(request.model or ''))
    local deadline = GetGameTimer() + (tonumber(request.timeout_ms) or 15000)

    RequestModel(model)
    WaitForModel(model, deadline, function(loaded)
        if not loaded then
            SetModelAsNoLongerNeeded(model)
            Report(resultEvent, requestId, false, 0, 'model_load_failed')
            return
        end

        -- 对齐 qb-core SpawnVehicle：isNetwork=true、netMissionEntity=false。
        -- 抬 0.5 m 再 SetVehicleOnGroundProperly，避免车位 z 恰好压在地面里。
        local vehicle = CreateVehicle(model, x, y, z + SPAWN_GROUND_LIFT_M, heading, true, false)
        SetModelAsNoLongerNeeded(model)
        if not vehicle or vehicle == 0 or not NativeBool(DoesEntityExist(vehicle)) then
            Report(resultEvent, requestId, false, 0, 'create_failed')
            return
        end

        -- 先写一次车牌，让牌尽早开始复制；拿不到 netId 时服务端还能靠车牌兜底。
        pcall(SetVehicleNumberPlateText, vehicle, plate)
        pcall(SetEntityAsMissionEntity, vehicle, true, true)
        pcall(SetVehicleOnGroundProperly, vehicle)
        pcall(SetVehicleHasBeenOwnedByPlayer, vehicle, true)
        pcall(SetVehicleNeedsToBeHotwired, vehicle, false)
        pcall(SetVehRadioStation, vehicle, 'OFF')
        pcall(SetVehicleFuelLevel, vehicle, 100.0)
        print(('[vehicles] 客户端已生成 车牌=%s 车位=(%.1f,%.1f,%.1f) 朝向=%.1f'):format(
            plate, x, y, z, heading))

        WaitForNetId(vehicle, deadline, function(netId)
            if netId == 0 then
                pcall(DeleteEntity, vehicle)
                Report(resultEvent, requestId, false, 0, 'netid_not_ready')
                return
            end
            -- 关键：允许网络对象在创建者离开 scope 后迁移给服务端/其他客户端。
            -- 删掉这一行，服务端会对已经存在的车一直 NetworkGetEntityFromNetworkId -> 0。
            pcall(SetNetworkIdCanMigrate, netId, true)
            -- 登记成功后再写一次车牌：创建同帧写入的牌不一定随网络对象一起复制。
            pcall(SetVehicleNumberPlateText, vehicle, plate)
            SpawnedVehicles[requestId] = { vehicle = vehicle, plate = plate, netId = netId }
            Report(resultEvent, requestId, true, netId, nil)
        end)
    end)
end

--- 清理本地创建的载具（服务端超时/失败时通过调用方的下行事件转进来）。
--- 先按 requestId 找本地句柄，再按车牌扫一遍（句柄可能已经因为离开 scope 失效）。
---@param plate string|nil
---@param requestId string|nil
---@return number removed
local function DespawnSpawned(plate, requestId)
    local wanted = NormalizePlate(plate)
    local removed = 0
    local id = requestId and tostring(requestId) or nil
    if id and SpawnedVehicles[id] then
        local record = SpawnedVehicles[id]
        SpawnedVehicles[id] = nil
        if NativeBool(DoesEntityExist(record.vehicle)) then
            pcall(DeleteEntity, record.vehicle)
            removed = removed + 1
        end
    end
    if wanted then
        -- 2026-12-07 真机：客户端 `GetAllVehicles()` 返回的是**数量**（number），
        -- 直接 pairs() 会抛 "bad argument #1 to 'for iterator' (table expected, got number)"，
        -- 于是 cleanup 失败、本地那辆车留着。客户端拿实体表要用 GetGamePool('CVehicle')。
        local vehicles = {}
        if type(GetGamePool) == 'function' then
            local okPool, pool = pcall(GetGamePool, 'CVehicle')
            if okPool and type(pool) == 'table' then vehicles = pool end
        end
        if #vehicles == 0 and type(GetAllVehicles) == 'function' then
            local okAll, all = pcall(GetAllVehicles)
            if okAll and type(all) == 'table' then vehicles = all end
        end
        for _, vehicle in pairs(vehicles) do
            local okText, text = pcall(GetVehicleNumberPlateText, vehicle)
            if okText and NormalizePlate(text) == wanted and NativeBool(DoesEntityExist(vehicle)) then
                pcall(DeleteEntity, vehicle)
                removed = removed + 1
            end
        end
        for key, record in pairs(SpawnedVehicles) do
            if record.plate == wanted then SpawnedVehicles[key] = nil end
        end
    end
    return removed
end

exports('SpawnAtSpots', function(request, resultEvent)
    if type(request) ~= 'table' then return false, 'bad_request' end
    local ok, err = pcall(CreateAtSpot, request, resultEvent)
    if not ok then
        print(('[vehicles] 客户端生成异常: %s'):format(tostring(err)))
        Report(resultEvent, tostring(request.request_id or ''), false, 0, 'client_spawn_error')
        return false, 'client_spawn_error'
    end
    return true, nil
end)

exports('DespawnSpawned', DespawnSpawned)
