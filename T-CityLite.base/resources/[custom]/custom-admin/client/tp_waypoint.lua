-- client/tp_waypoint.lua — 管理员传送：地图上打好标点，一条命令落地
--
-- 为什么不用 qb-core 自带的 /tpm：
--   ① /tpm 走的是 ACE（IsPlayerAceAllowed），本机开发服没有配 principal 时**静默无反应**；
--   ② 它只在屏幕淡出后一路 SetPedCoords，落点偶尔卡在屋顶/树冠上，没有「落地失败」的反馈。
-- 这里的实现保持同一套落地算法（逐 25 m 下降 + GetGroundZFor_3dCoord），但补上：
--   * 找不到地面时明确报错并**留在原地**（不把玩家丢进虚空）；
--   * 支持 `/tpwp x y z` 直接传坐标，`/tpwp` 不传参则用地图标点；
--   * 车上传送时冻结载具避免下车。
local QBCore = exports['qb-core']:GetCoreObject()

local fadeBusy = false

local function notify(message, kind)
    TriggerEvent('QBCore:Notify', message, kind or 'primary', 4500)
end

--- 逐 25 m 下降找地面高度；找不到返回 nil。
---
--- 关键点（第一版踩过的坑）：**必须把 ped 一起挪到目标列再找**。
--- GetGroundZFor_3dCoord 只在「客户端渲染范围内」有效——人还在原地时目标区域根本没加载，
--- 每一格都返回 found=false，于是不管标点在哪都会报「找不到地面」。
local function resolveGroundZ(ped, x, y)
    local Z_START = 950.0
    SetPedCoordsKeepVehicle(ped, x, y, Z_START)
    Wait(250)   -- 给流式加载一个起步的拍子

    local deadline = GetGameTimer() + 20000
    for z = Z_START, 0.0, -50.0 do
        if GetGameTimer() > deadline then break end

        NewLoadSceneStart(x, y, z, x, y, z, 50.0, 0)
        local waitUntil = GetGameTimer() + 500
        while IsNetworkLoadingScene() and GetGameTimer() < waitUntil do Wait(0) end
        NewLoadSceneStop()

        SetPedCoordsKeepVehicle(ped, x, y, z)
        RequestCollisionAtCoord(x, y, z)
        waitUntil = GetGameTimer() + 500
        while not HasCollisionLoadedAroundEntity(ped) and GetGameTimer() < waitUntil do
            RequestCollisionAtCoord(x, y, z)
            Wait(0)
        end

        local found, groundZ = GetGroundZFor_3dCoord(x, y, z, false)
        if found then return groundZ end
        Wait(0)
    end
    return nil
end

---@param x number
---@param y number
---@param label string|nil
local function teleportTo(x, y, label)
    if fadeBusy then return end
    fadeBusy = true

    local ped = PlayerPedId()
    local vehicle = GetVehiclePedIsIn(ped, false)
    local from = GetEntityCoords(ped)

    DoScreenFadeOut(400)
    while not IsScreenFadedOut() do Wait(0) end

    local frozen = vehicle ~= 0 and vehicle or ped
    FreezeEntityPosition(frozen, true)

    local groundZ = resolveGroundZ(ped, x, y)
    if groundZ then
        SetPedCoordsKeepVehicle(ped, x, y, groundZ + 0.4)
        local to = vector3(x, y, groundZ)
        local meters = #(from - to) / 1000.0
        notify(('已传送到 %s（%s，%.1f km）'):format(
            label or '标点', vehicle ~= 0 and '带车' or '步行', meters), 'success')
    else
        -- 找到不地面时必须**放回原处**：此刻 ped 还停在 950 m 高空，解冻就是自由落体。
        SetPedCoordsKeepVehicle(ped, from.x, from.y, from.z + 0.2)
        notify('这个标点找不到地面（海里 / 未加载区域），已留在原地', 'error')
    end

    FreezeEntityPosition(frozen, false)
    DoScreenFadeIn(400)
    fadeBusy = false
end

RegisterNetEvent('custom-admin:client:tpToWaypoint', function(argsX, argsY, argsZ)
    -- 显式坐标优先（服务端已校验是数字）
    if type(argsX) == 'number' and type(argsY) == 'number' then
        teleportTo(argsX, argsY, ('%s, %s'):format(argsX, argsY))
        return
    end

    local blip = GetFirstBlipInfoId(8)
    if not DoesBlipExist(blip) then
        notify('先在地图上打好标点（右键/鼠标中键），再执行 /tpwp', 'error')
        return
    end

    local coords = GetBlipInfoIdCoord(blip)
    if not coords or (coords.x == 0.0 and coords.y == 0.0) then
        notify('标点坐标无效，请重新打点', 'error')
        return
    end
    teleportTo(coords.x, coords.y, '标点')
end)
