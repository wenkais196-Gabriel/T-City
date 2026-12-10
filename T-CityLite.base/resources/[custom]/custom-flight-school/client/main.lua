-- client/main.lua — S9b 航校客户端：只画检查点/降落圈/HUD，不做通过判定
--
-- 本文件没有 exports 调用、没有服务端事件注册、没有发照/采样逻辑：
-- 收到 started 后按服务端给的坐标画标记；收到 hud 刷新下一个目标；
-- 收到 finished 清标记。所有判定都在 server/main.lua 与 core-identity。

local active = nil
local routeBlip = nil

local function removeRouteBlip()
    if routeBlip and DoesBlipExist(routeBlip) then
        RemoveBlip(routeBlip)
    end
    routeBlip = nil
end

local function setRoute(point)
    if type(point) ~= 'table' then
        return
    end
    local x, y, z = point.x, point.y, point.z
    if not routeBlip then
        routeBlip = AddBlipForCoord(x, y, z)
        SetBlipSprite(routeBlip, 1)
        SetBlipColour(routeBlip, 5)
        SetBlipScale(routeBlip, 0.8)
        SetBlipAsShortRange(routeBlip, false)
        BeginTextCommandSetBlipName('STRING')
        AddTextComponentSubstringPlayerName('Flight exam')
        EndTextCommandSetBlipName(routeBlip)
    else
        SetBlipCoords(routeBlip, x, y, z)
    end
    SetBlipRoute(routeBlip, true)
end

local function stopExam()
    active = nil
    removeRouteBlip()
end

RegisterNetEvent('flight_school:client:started', function(data)
    if type(data) ~= 'table' or type(data.checkpoints) ~= 'table'
        or type(data.landing) ~= 'table' then
        return
    end
    active = {
        checkpoints = data.checkpoints,
        landing = data.landing,
        checkpoint_radius = tonumber(data.checkpoint_radius) or 50.0,
        checkpoint_vertical_tolerance = tonumber(data.checkpoint_vertical_tolerance) or 25.0,
        landing_radius = tonumber(data.landing_radius) or 100.0,
        landing_vertical_tolerance = tonumber(data.landing_vertical_tolerance) or 25.0,
        hud = type(data.hud) == 'table' and data.hud or {},
        next_index = 0,
        total = #data.checkpoints,
        phase = 'checkpoints',
        remaining_s = nil,
    }
    setRoute(active.checkpoints[1] or active.landing)
end)

RegisterNetEvent('flight_school:client:hud', function(data)
    if not active or type(data) ~= 'table' then
        return
    end
    active.next_index = tonumber(data.next_index) or active.next_index
    active.total = tonumber(data.total) or active.total
    active.phase = data.phase == 'landing' and 'landing' or 'checkpoints'
    active.remaining_s = tonumber(data.remaining_s)
    local target = active.phase == 'landing'
        and active.landing
        or active.checkpoints[active.next_index + 1]
    setRoute(target or active.landing)
end)

RegisterNetEvent('flight_school:client:finished', function()
    stopExam()
end)

AddEventHandler('onResourceStop', function(resourceName)
    if resourceName == GetCurrentResourceName() then
        stopExam()
    end
end)

local function drawMarker(point, radius, height, r, g, b, a)
    DrawMarker(1, point.x, point.y, point.z,
        0.0, 0.0, 0.0,
        0.0, 0.0, 0.0,
        radius, radius, height,
        r, g, b, a,
        false, false, 2, false, nil, nil, false)
end

local function drawText(text, x, y, scale, r, g, b)
    SetTextFont(4)
    SetTextScale(scale, scale)
    SetTextColour(r, g, b, 255)
    SetTextCentre(true)
    SetTextComponentFormat('STRING')
    AddTextComponentString(text)
    EndTextCommandDisplayText(x, y)
end

local function drawExamHud(speed, altitude)
    local hud = active.hud
    local nextIndex = (tonumber(active.next_index) or 0) + 1
    local total = tonumber(active.total) or #active.checkpoints

    drawText(hud.title or 'Pilot Flight Exam', 0.5, 0.80, 0.42, 255, 255, 255)
    if active.phase == 'landing' then
        drawText(hud.landing or 'Land at Sandy Shores', 0.5, 0.84, 0.36, 255, 170, 0)
    else
        drawText(('%s %d/%d'):format(hud.checkpoint or 'Checkpoint', nextIndex, total),
            0.5, 0.84, 0.36, 0, 255, 120)
    end
    drawText(('%d km/h   Alt %.0f m'):format(math.floor(speed), altitude),
        0.5, 0.88, 0.32, 255, 255, 255)
    if type(active.remaining_s) == 'number' then
        local remaining = math.max(0, math.floor(active.remaining_s))
        drawText(('Time %d:%02d'):format(math.floor(remaining / 60), remaining % 60),
            0.5, 0.915, 0.30, 255, 255, 255)
    end
    drawText(hud.cancel or '/flighttest cancel', 0.5, 0.945, 0.28, 200, 200, 200)
end

CreateThread(function()
    while true do
        local wait = 500
        if active then
            wait = 0
            local ped = PlayerPedId()
            local coords = GetEntityCoords(ped)
            local vehicle = GetVehiclePedIsIn(ped, false)
            local speed = 0.0
            if vehicle and vehicle ~= 0 then
                speed = GetEntitySpeed(vehicle) * 3.6
            end

            local nextIndex = (tonumber(active.next_index) or 0) + 1
            for index, point in ipairs(active.checkpoints) do
                if index == nextIndex then
                    drawMarker(point, active.checkpoint_radius,
                        active.checkpoint_vertical_tolerance * 2, 0, 255, 120, 90)
                else
                    drawMarker(point, active.checkpoint_radius,
                        active.checkpoint_vertical_tolerance * 2, 80, 160, 255, 45)
                end
            end
            drawMarker(active.landing, active.landing_radius, 6.0, 255, 170, 0, 70)

            drawExamHud(speed, coords.z)
        end
        Wait(wait)
    end
end)
