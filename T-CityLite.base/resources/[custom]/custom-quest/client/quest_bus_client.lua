-- client/quest_bus_client.lua — 公交班次发车（S5a / #554）
--
-- 复用既有 route stop 通道，**0 新 net event**：
--   下行 quest:client:nodeValidator
--     phase = spawn_bus          → 调 custom-vehicles 的 SpawnAtSpots 在服务端选中的车位生成
--     phase = spawn_bus_cleanup  → 按 request_id / 车牌删掉本地创建的那辆
--   上行 quest:server:nodeComplete
--     nodeType = BUS_SPAWN_RESULT，由服务端 server/bus_shift.lua 消费。
--
-- 为什么下行 payload 不带 coords：quest_logistics_client.lua 的 validator 处理器见到
-- 没有 coords 会直接 return；本文件只处理 phase 前缀为 spawn_bus 的两条消息。
-- 生成序列本身在 custom-vehicles（CreateVehicle / SetNetworkIdCanMigrate / 回报 netId），
-- 这里只是把回调转成既有的上行事件，不复制一套生成逻辑。

local function busNumber(value, default)
    local number = tonumber(value)
    if not number or number ~= number then return default or 0 end
    return number
end

--- 把生成结果转成既有 route stop 上行事件（不新增 net event）。
---@param requestId string
---@param ok boolean
---@param netId number|nil
---@param reason string|nil
local function busReportSpawn(requestId, ok, netId, reason)
    TriggerServerEvent('quest:server:nodeComplete', 'bus_shift', tostring(requestId or ''),
        'BUS_SPAWN_RESULT', {
            request_id = tostring(requestId or ''),
            ok = ok == true,
            net_id = busNumber(netId, 0),
            reason = type(reason) == 'string' and reason:sub(1, 64) or nil,
        })
end

RegisterNetEvent('quest:client:nodeValidator', function(data)
    if type(data) ~= 'table' then return end
    local phase = data.phase
    if phase == 'spawn_bus' then
        local request = {
            request_id = data.request_id,
            model = data.model,
            plate = data.plate,
            spot = data.spot,
            timeout_ms = data.timeout_ms,
        }
        local ok, sent, sendReason = pcall(function()
            return exports['custom-vehicles']:SpawnAtSpots(request, busReportSpawn)
        end)
        if not ok or sent == false then
            busReportSpawn(data.request_id, false, 0,
                ok and sendReason or 'spawn_module_unavailable')
        end
    elseif phase == 'spawn_bus_cleanup' then
        pcall(function()
            exports['custom-vehicles']:DespawnSpawned(data.plate, data.request_id)
        end)
    end
end)

-- ---------------------------------------------------------------------------
-- 真机校准：/bus_bay_here
--
-- 站在要用的车位上执行，打印可以直接贴回 config/quests/quest_bus.lua 的
-- BUS_DEPOT_SPAWNS 行。
--
-- 2026-12-07 真机：这条命令原本挂在 agent_devcmd_enabled 后面，默认关 —— 玩家在 F8 里
-- 敲 /bus_bay_here 什么都不会发生（连"未知命令"都不提示），看起来像命令不存在。
-- 它只读坐标、没有任何副作用，所以**不再吃 devcmd 开关**，永远可用。
-- ---------------------------------------------------------------------------
do
    RegisterCommand('bus_bay_here', function()
        local ped = PlayerPedId()
        if not ped or ped == 0 then return end
        local pedCoords = GetEntityCoords(ped)
        -- 第二行是可直接贴回 quest_bus.lua 的 BUS_DEPOT_SPAWNS 条目。
        print(('[bus] 玩家车位候选（可直接贴回 quest_bus.lua）：\n'
            .. '    { x = %.4f, y = %.4f, z = %.4f, h = %.4f },'):format(
            pedCoords.x, pedCoords.y, pedCoords.z, GetEntityHeading(ped)))
        local vehicle = GetVehiclePedIsIn(ped, false)
        if vehicle and vehicle ~= 0 then
            local coords = GetEntityCoords(vehicle)
            print(('[bus] 车辆车位候选（可直接贴回 quest_bus.lua）：\n'
                .. '    { x = %.4f, y = %.4f, z = %.4f, h = %.4f },'):format(
                coords.x, coords.y, coords.z, GetEntityHeading(vehicle)))
        end
    end, false)
end
