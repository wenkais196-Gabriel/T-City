-- quest_entity_placement.lua — 实体放置节点客户端 (v0.11)
--
-- 职责:
--   1. 接收 quest:client:nodePlacement 事件
--   2. GPS 导航 + blip + 旋转矩形泊位标记（DrawMarker，红/琥珀/绿三态）
--   3. 检测货柜（而非拖头）进入泊位矩形且朝向对齐 → 自动弹进度条
--   4. 脱钩 + 冻结 + 无敌 → 上报服务端
--   5. 服务端回收后清理本地标记

local QBCore = exports['qb-core']:GetCoreObject()

-- ==============================================================
-- 泊位判定（与服务端 QuestEntityPlacement.CheckDockBay 同公式）
-- ==============================================================

local DOCK_ALIGN_TOLERANCE_DEG = 20.0
local DOCK_DRAW_DISTANCE_M = 120.0

--- 朝向差（0–180°）。与服务端 QuestEntityPlacement.HeadingDelta 同公式。
function QuestPlacementHeadingDelta(headingA, headingB)
    local a = tonumber(headingA) or 0.0
    local b = tonumber(headingB) or 0.0
    return math.abs((((a - b) + 180.0) % 360.0) - 180.0)
end

--- 挂车中心相对泊位旋转矩形的位置 + 朝向差。
--- 公式与服务端 server/quest_entity_placement.lua 的 QuestEntityPlacement.CheckDockBay
--- 完全一致（test_dock_bay.py 两端对照）：localX 沿泊位长轴，localY 沿横轴。
--- 没有 heading/length/width 的旧数据退回圆判定（radius + 8 m 挂车半长余量）。
---@param coords table {x, y, z}
---@param heading number 挂车/车头朝向（度）
---@param zone table {x, y, z, radius, heading?, length?, width?}
---@return boolean inside
---@return boolean aligned
---@return number deltaDeg
---@return number shortfallM
function QuestPlacementDockState(coords, heading, zone)
    if type(zone) ~= 'table' then return false, false, 0.0, 0.0 end
    if zone.heading ~= nil and zone.length ~= nil and zone.width ~= nil then
        local dx, dy = coords.x - zone.x, coords.y - zone.y
        -- 与服务端同一约定：GTA 朝向 0°=北、90°=东 → 前向 = (sin h, cos h)
        local hRad = math.rad(zone.heading or 0.0)
        local sinH, cosH = math.sin(hRad), math.cos(hRad)
        local localX = dx * sinH + dy * cosH    -- 沿泊位长轴（车头方向）
        local localY = dx * cosH - dy * sinH    -- 横轴
        local halfLength = zone.length / 2 + 1.0
        local halfWidth = zone.width / 2 + 0.75
        local inside = math.abs(localX) <= halfLength
            and math.abs(localY) <= halfWidth
        local overX = math.max(0.0, math.abs(localX) - halfLength)
        local overY = math.max(0.0, math.abs(localY) - halfWidth)
        local shortfall = math.sqrt(overX * overX + overY * overY)
        local delta = QuestPlacementHeadingDelta(heading, zone.heading)
        -- 双向容差（与服务端 CheckDockBay 同口径）：0° 与 180° 是同一条长轴，
        -- 倒进去 / 一把开进去都算对齐。
        local aligned = delta <= DOCK_ALIGN_TOLERANCE_DEG
            or delta >= (180.0 - DOCK_ALIGN_TOLERANCE_DEG)
        return inside, aligned, delta, shortfall
    end

    -- 旧数据：圆判定 + 挂车半长余量（与服务端兜底口径一致）
    local dx = coords.x - zone.x
    local dy = coords.y - zone.y
    local dz = (coords.z or 0.0) - (zone.z or 0.0)
    local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
    local tolerance = (zone.radius or 10.0) + 8.0
    return dist <= tolerance, true, 0.0, math.max(0.0, dist - tolerance)
end

--- 标记颜色：矩形外红 / 矩形内未摆正琥珀 / 矩形内且对齐绿。
--- 三态必须齐全：只有两态时「快到了」和「已就位」玩家分不出来（反向用例会盯住）。
function QuestPlacementDockColor(zone, coords, heading)
    local inside, aligned = QuestPlacementDockState(coords, heading, zone)
    if not inside then return 'red', 220, 55, 48 end
    if not aligned then return 'amber', 242, 180, 45 end
    return 'green', 76, 220, 105
end

-- ==============================================================
-- 放置节点状态
-- ==============================================================

local PlacementNode = {
    active = false,
    questId = nil,
    stepId = nil,
    zone = nil,          -- { x, y, z, radius, heading?, length?, width?, dockId? }
    action = nil,        -- 'detach_trailer' etc.
    label = 'Placing...',
    duration = 5000,
    inVehicle = true,
    cooldownUntil = 0,
    circleLogged = false, -- 旧数据圆判定日志只打一次
    blip = nil,
}

-- ==============================================================
-- 客户端可视化: blip + GPS 导航 + 每帧旋转矩形标记
-- ==============================================================

local function CreateDropZoneVisuals(zone)
    -- 1. GPS 导航点
    SetNewWaypoint(zone.x, zone.y)

    -- 2. 地图 Blip
    if PlacementNode.blip then
        RemoveBlip(PlacementNode.blip)
    end
    PlacementNode.blip = AddBlipForCoord(zone.x, zone.y, zone.z)
    SetBlipSprite(PlacementNode.blip, 479)        -- 拖车图标
    SetBlipColour(PlacementNode.blip, 2)           -- 绿色
    SetBlipDisplay(PlacementNode.blip, 2)
    SetBlipAsShortRange(PlacementNode.blip, false)
    SetBlipRoute(PlacementNode.blip, true)
    SetBlipRouteColour(PlacementNode.blip, 2)
    BeginTextCommandSetBlipName('STRING')
    AddTextComponentString('卸货泊位')
    EndTextCommandSetBlipName(PlacementNode.blip)

    -- 不再用 CreateCheckpoint 圆柱：矩形 DrawMarker 与 blip 同一位置，两套标记会打架。
end

local function ClearDropZoneVisuals()
    if PlacementNode.blip then
        RemoveBlip(PlacementNode.blip)
        PlacementNode.blip = nil
    end
end

--- 长轴单位向量（与 QuestPlacementDockState 的 localX 轴一致，公式推导见该函数）
local function DockAxis(zone)
    local rad = math.rad(zone.heading or 0.0)
    return math.sin(rad), math.cos(rad)      -- GTA 朝向：0°=北 → (0,1)
end

--- 泊位局部坐标 → 世界坐标（与判定用的逆变换一致：dx = lx*cos - ly*sin, dy = lx*sin + ly*cos）
local function DockLocalToWorld(zone, lx, ly)
    local rad = math.rad(zone.heading or 0.0)
    local sinH, cosH = math.sin(rad), math.cos(rad)
    -- 局部→世界（判定变换的逆）：长轴 (sin, cos)、横轴 (cos, -sin)
    return zone.x + lx * sinH + ly * cosH,
           zone.y + lx * cosH - ly * sinH
end

--- 画泊位。**不能用一个大 DrawMarker 画矩形**：type 1 是圆柱，scaleX/scaleY 是圆的直径，
--- rotZ 对圆柱不起作用 —— 传 (14, 4) 只会得到一个 14 米大的圆盘（真机截图就是一坨绿色），
--- 而 DrawLine 只有 1 px，远看就是一条细线。
--- 所以这里用小圆点阵列拼矩形：浅填充 + 亮边框 + 四角立柱（立柱让朝向一眼可读）。
local function DrawDockMarker(zone, r, g, b)
    -- 贴地但不沉下去：道路节点的 z 就是路面，压到 -0.9 会被地面吃掉（点阵看不见）
    local z = (zone.z or 0.0) + 0.03
    if zone.heading == nil or zone.length == nil or zone.width == nil then
        -- 旧数据：半径圆（type 1 的 scaleX/Y 本来就是直径，这里是对的）
        local radius = zone.radius or 10.0
        DrawMarker(1, zone.x, zone.y, z, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
            radius * 2, radius * 2, 1.0,
            r, g, b, 110, false, false, 0, false, nil, nil, false)
        return
    end

    local halfLength = zone.length / 2
    local halfWidth = zone.width / 2

    -- ① 内部浅填充（3 × 5 个小圆盘）：给出「这是一块地」的体积感
    for i = -2, 2 do
        for j = -1, 1 do
            local lx = halfLength * i / 2.5
            local ly = halfWidth * j / 1.3
            local x, y = DockLocalToWorld(zone, lx, ly)
            DrawMarker(1, x, y, z, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                2.4, 2.4, 0.25, r, g, b, 38, false, false, 0, false, nil, nil, false)
        end
    end

    -- ② 边框：两条长边各 7 点 + 两条短边各 3 点
    for i = -3, 3 do
        local lx = halfLength * i / 3
        for _, ly in ipairs({ -halfWidth, halfWidth }) do
            local x, y = DockLocalToWorld(zone, lx, ly)
            DrawMarker(1, x, y, z, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                1.0, 1.0, 0.35, r, g, b, 165, false, false, 0, false, nil, nil, false)
        end
    end
    for _, lx in ipairs({ -halfLength, halfLength }) do
        for j = -1, 1 do
            local ly = halfWidth * j
            local x, y = DockLocalToWorld(zone, lx, ly)
            DrawMarker(1, x, y, z, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                1.0, 1.0, 0.35, r, g, b, 165, false, false, 0, false, nil, nil, false)
        end
    end

    -- ③ 四角立柱：远处也能看出长轴朝向（矩形最容易被看见的部分）
    for _, lx in ipairs({ -halfLength, halfLength }) do
        for _, ly in ipairs({ -halfWidth, halfWidth }) do
            local x, y = DockLocalToWorld(zone, lx, ly)
            DrawMarker(1, x, y, z, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                0.5, 0.5, 2.4, r, g, b, 190, false, false, 0, false, nil, nil, false)
        end
    end

    local ax, ay = DockAxis(zone)
    local lineZ = (zone.z or 0.0) + 0.05

    -- ④ 长轴中线 + 入口箭头（细线保留，只在近距离补充方向感）
    DrawLine(
        zone.x - ax * (halfLength - 0.5), zone.y - ay * (halfLength - 0.5), lineZ,
        zone.x + ax * (halfLength - 0.5), zone.y + ay * (halfLength - 0.5), lineZ,
        r, g, b, 150)

    local tipX = zone.x - ax * (halfLength + 0.2)
    local tipY = zone.y - ay * (halfLength + 0.2)
    local tailX = zone.x - ax * (halfLength + 4.0)
    local tailY = zone.y - ay * (halfLength + 4.0)
    DrawLine(tailX, tailY, lineZ, tipX, tipY, lineZ, r, g, b, 200)
    local px, py = -ay, ax                       -- 横向
    DrawLine(tipX, tipY, lineZ,
        tipX + ax * 1.5 + px * 0.9, tipY + ay * 1.5 + py * 0.9, lineZ, r, g, b, 200)
    DrawLine(tipX, tipY, lineZ,
        tipX + ax * 1.5 - px * 0.9, tipY + ay * 1.5 - py * 0.9, lineZ, r, g, b, 200)
end

-- ==============================================================
-- 事件: 激活 placement 节点
-- ==============================================================

RegisterNetEvent('quest:client:nodePlacement', function(data)
    if not data or not data.dropzone then
        QBCore.Functions.Notify('⚠️ 回收区数据异常，请联系管理员', 'error')
        return
    end

    ClearDropZoneVisuals()
    PlacementNode.active = false

    local zone = data.dropzone
    PlacementNode.active = true
    PlacementNode.questId = data.questId
    PlacementNode.stepId = data.stepId
    PlacementNode.zone = zone
    PlacementNode.action = data.action or 'detach_trailer'
    PlacementNode.label = data.label or '卸货中...'
    PlacementNode.duration = data.duration or 5000
    PlacementNode.inVehicle = data.inVehicle ~= false
    PlacementNode.cooldownUntil = 0
    PlacementNode.circleLogged = false

    CreateDropZoneVisuals(zone)

    QBCore.Functions.Notify('📦 卸货泊位已标记 (GPS导航)，请把挂车倒进矩形并对准朝向', 'primary')
    print(('[placement-client] 📍 Node activated: quest=%s step=%s zone=(%.1f,%.1f) dock=%s radius=%.1f'):format(
        data.questId, data.stepId, zone.x, zone.y, tostring(zone.dockId or 'circle'), zone.radius))
end)

-- ==============================================================
-- 主巡检线程: 检测货柜进入回收区 → 自动脱钩
--
-- 关键修复 (v0.10):
--   用货柜(TRAILER)坐标判定，而非拖头坐标
--   避免"拖头进圈脱钩后货柜在圈外被拒"的问题
-- ==============================================================

Citizen.CreateThread(function()
    while true do
        Citizen.Wait(500)

        if not PlacementNode.active then
            Citizen.Wait(1000)
            goto placement_end
        end

        local ped = PlayerPedId()
        local veh = GetVehiclePedIsIn(ped, false)

        if PlacementNode.inVehicle and (not veh or veh == 0) then
            goto placement_end
        end

        -- 获取货柜实体（判定对象是货柜，不是拖头）
        local trailer = GetVehicleTrailerVehicle(veh)
        if not trailer or trailer == 0 or not DoesEntityExist(trailer) then
            if not IsVehicleAttachedToTrailer(veh) then
                goto placement_end
            end
        end

        -- ══ 用货柜坐标 + 朝向判定是否进泊位 ══
        local zone = PlacementNode.zone
        if not zone then goto placement_end end

        local checkEntity
        if trailer and trailer ~= 0 and DoesEntityExist(trailer) then
            checkEntity = trailer
        else
            checkEntity = veh  -- fallback
        end

        local checkCoords = GetEntityCoords(checkEntity)
        local checkHeading = GetEntityHeading(checkEntity)

        if zone.heading == nil or zone.length == nil or zone.width == nil then
            -- 旧数据：圆判定（与服务端 radius + 8 口径一致）
            if not PlacementNode.circleLogged then
                PlacementNode.circleLogged = true
                print(('[placement-client] 📍 泊位缺少朝向/尺寸，zone=circle (radius=%.1f)'):format(
                    zone.radius or 0.0))
            end
        end

        local inside, aligned = QuestPlacementDockState(checkCoords, checkHeading, zone)
        if not inside or not aligned then
            goto placement_end
        end

        -- 冷却检查
        local now = GetGameTimer()
        if now < PlacementNode.cooldownUntil then
            goto placement_end
        end

        -- ─── 货柜已进入回收区！自动触发进度条 ───
        PlacementNode.cooldownUntil = now + 10000

        local label = PlacementNode.label
        local duration = PlacementNode.duration

        QBCore.Functions.Notify(('🔄 %s（自动）...'):format(label), 'primary')

        if exports['progressbar'] then
            exports['progressbar']:Progress({
                name = ('quest_placement_%s'):format(PlacementNode.stepId),
                duration = duration,
                label = label,
                useWhileDead = false,
                canCancel = true,
                controlDisables = {
                    disableMovement = false,
                    disableCarMovement = true,
                    disableMouse = false,
                    disableCombat = false,
                },
            }, function(cancelled)
                if cancelled then
                    PlacementNode.cooldownUntil = 0
                    QBCore.Functions.Notify('卸货取消，可重新倒入卸货区', 'error')
                    return
                end

                if not PlacementNode.active then return end

                local ped2 = PlayerPedId()
                local veh2 = GetVehiclePedIsIn(ped2, false)
                if not veh2 or veh2 == 0 then
                    QBCore.Functions.Notify('你已离开载具！卸货失败', 'error')
                    PlacementNode.cooldownUntil = 0
                    return
                end

                local trailer2 = GetVehicleTrailerVehicle(veh2)
                if not trailer2 or trailer2 == 0 or not DoesEntityExist(trailer2) then
                    if not IsVehicleAttachedToTrailer(veh2) then
                        QBCore.Functions.Notify('挂车已丢失！卸货失败', 'error')
                        PlacementNode.cooldownUntil = 0
                        return
                    end
                end
                if not trailer2 or trailer2 == 0 then
                    trailer2 = veh2  -- fallback, 不应该到达这里
                end

                -- ═══ 脱钩 ═══
                DetachVehicleFromTrailer(veh2)

                -- 冻结货柜 + 无敌（防止 NPC 推动导致位置偏移）
                Citizen.Wait(200)
                if DoesEntityExist(trailer2) then
                    FreezeEntityPosition(trailer2, true)
                    SetEntityInvincible(trailer2, true)
                end

                local trailerCoords = GetEntityCoords(trailer2)
                local trailerNetId = NetworkGetNetworkIdFromEntity(trailer2)

                print(('[placement-client] 📤 Placement complete: trailer=%d, pos=(%.1f,%.1f,%.1f)'):format(
                    trailerNetId or 0, trailerCoords.x, trailerCoords.y, trailerCoords.z))

                QBCore.Functions.Notify('✅ 货柜已卸下，正在核验...', 'success')

                TriggerServerEvent('quest:server:placementComplete',
                    PlacementNode.questId,
                    PlacementNode.stepId,
                    {
                        trailerNetId = trailerNetId,
                        trailerPosition = trailerCoords,
                        zone = PlacementNode.zone,
                    }
                )

                -- 不要在这里关节点：服务端还要按挂车实际位置复核，可能拒绝
                -- （真机 2026-12-08：dist=16.1 / radius=15 被拒，而客户端已经把节点关了，
                --  玩家再倒回去也不会重新判定 → 卡在交付步）。
                -- 节点由服务端的 entityRecycled / nodeCancel / clearAllNodes 清。
                -- 冷却已经在上面设了 10 秒，不会原地刷进度条。
            end)
        else
            -- 无 progressbar: 简单延迟
            Citizen.Wait(duration)
            if not PlacementNode.active then goto placement_end end

            local ped2 = PlayerPedId()
            local veh2 = GetVehiclePedIsIn(ped2, false)
            if not veh2 or veh2 == 0 then
                PlacementNode.cooldownUntil = 0
                goto placement_end
            end

            local trailer2 = GetVehicleTrailerVehicle(veh2)
            if not trailer2 or trailer2 == 0 or not DoesEntityExist(trailer2) then
                PlacementNode.cooldownUntil = 0
                goto placement_end
            end

            DetachVehicleFromTrailer(veh2)
            Citizen.Wait(200)
            if DoesEntityExist(trailer2) then
                FreezeEntityPosition(trailer2, true)
                SetEntityInvincible(trailer2, true)
            end

            local trailerCoords = GetEntityCoords(trailer2)
            local trailerNetId = NetworkGetNetworkIdFromEntity(trailer2)

            TriggerServerEvent('quest:server:placementComplete',
                PlacementNode.questId,
                PlacementNode.stepId,
                {
                    trailerNetId = trailerNetId,
                    trailerPosition = trailerCoords,
                    zone = PlacementNode.zone,
                }
            )

            -- 同上：节点留给服务端清（服务端可能按挂车位置拒绝、要求重新倒入）。
        end

        ::placement_end::
    end
end)

-- ==============================================================
-- 标记绘制线程: 旋转矩形 + 三色状态（红=矩形外 / 琥珀=在矩形内没摆正 / 绿=对齐）
-- 距离 > 120 m 不画（远处交给 blip），每帧只画一个泊位，开销可忽略。
-- ==============================================================

Citizen.CreateThread(function()
    while true do
        Citizen.Wait(0)

        if not PlacementNode.active or type(PlacementNode.zone) ~= 'table' then
            Citizen.Wait(300)
            goto dock_draw_end
        end

        local zone = PlacementNode.zone
        local pedCoords = GetEntityCoords(PlayerPedId())
        local dx, dy = pedCoords.x - zone.x, pedCoords.y - zone.y
        if math.sqrt(dx * dx + dy * dy) > DOCK_DRAW_DISTANCE_M then
            Citizen.Wait(200)
            goto dock_draw_end
        end

        -- 状态取自「挂车 > 玩家所在载具 > 行人」，与判定线程保持同一个优先级
        local ped = PlayerPedId()
        local veh = GetVehiclePedIsIn(ped, false)
        local entity = ped
        if veh and veh ~= 0 then
            entity = veh
            local trailer = GetVehicleTrailerVehicle(veh)
            if trailer and trailer ~= 0 and DoesEntityExist(trailer) then
                entity = trailer
            end
        end

        local _, colorR, colorG, colorB = QuestPlacementDockColor(
            zone, GetEntityCoords(entity), GetEntityHeading(entity))
        DrawDockMarker(zone, colorR, colorG, colorB)

        ::dock_draw_end::
    end
end)

-- ==============================================================
-- 事件: 服务端回收后清理本地
-- ==============================================================

RegisterNetEvent('quest:client:entityRecycled', function(data)
    if not data then return end
    if PlacementNode.questId == data.questId then
        ClearDropZoneVisuals()
        PlacementNode.active = false
    end
end)

-- ==============================================================
-- 事件: 节点取消
-- ==============================================================

RegisterNetEvent('quest:client:nodeCancel', function(data)
    if PlacementNode.active and PlacementNode.questId == data.questId and PlacementNode.stepId == data.stepId then
        PlacementNode.active = false
        ClearDropZoneVisuals()
    end
end)

RegisterNetEvent('quest:client:clearAllNodes', function(data)
    if PlacementNode.active and PlacementNode.questId == data.questId then
        PlacementNode.active = false
        ClearDropZoneVisuals()
    end
end)

print('[quest-entity-placement-client] ✅ v0.11: placement 节点 (GPS+旋转矩形泊位+三色判定) 已就绪')

-- ==============================================================
-- 🔬 /testplacement — 可视化预览命令
--    在玩家前方 15m 生成 truck marker + container 矩形
--    回车即见效果，不用走完整任务
-- ==============================================================

local testPlacementActive = false
local testTruckCoords = nil
local testContainerZone = nil

RegisterCommand('testplacement', function()
    local ped = PlayerPedId()
    local pCoords = GetEntityCoords(ped)
    local heading = GetEntityHeading(ped)
    local rad = math.rad(heading)

    -- 车头泊位: 玩家前方 15m
    testTruckCoords = {
        x = pCoords.x + math.cos(rad) * 15.0,
        y = pCoords.y + math.sin(rad) * 15.0,
        z = pCoords.z - 1.0,
        heading = heading,
    }

    -- 集装箱放置区: 车头后方 10m (即玩家前方 5m)
    local containerCenterX = pCoords.x + math.cos(rad) * 5.0
    local containerCenterY = pCoords.y + math.sin(rad) * 5.0
    local containerCenterZ = pCoords.z - 1.0

    testContainerZone = {
        cx = containerCenterX,
        cy = containerCenterY,
        cz = containerCenterZ,
        heading = heading,
        width = 3.0,     -- 集装箱宽 2.5m + 余量
        length = 12.0,   -- 40ft 集装箱
    }

    if testPlacementActive then
        testPlacementActive = false
        QBCore.Functions.Notify('🔬 测试标记已关闭', 'primary')
    else
        testPlacementActive = true
        -- 设 GPS 导航点到车头泊位
        SetNewWaypoint(testTruckCoords.x, testTruckCoords.y)
        QBCore.Functions.Notify('🔬 测试标记已开启 — 前方绿色卡车图标=拖头泊位, 金色框=货柜区', 'success')
    end
end, false)

-- 每帧绘制
Citizen.CreateThread(function()
    while true do
        Citizen.Wait(0)
        if not testPlacementActive then
            Citizen.Wait(500)
            goto test_draw_end
        end

        local ped = PlayerPedId()
        local pCoords = GetEntityCoords(ped)
        local dist = #(pCoords - vector3(testTruckCoords.x, testTruckCoords.y, testTruckCoords.z))
        if dist > 120 then goto test_draw_end end

        -- ─── 1. 车头泊位: DrawMarker type 39 (TruckSymbol) ───
        DrawMarker(39,
            testTruckCoords.x, testTruckCoords.y, testTruckCoords.z + 0.5,
            0, 0, 0,                              -- dirX, dirY, dirZ
            0, 0, testTruckCoords.heading,        -- rotX, rotY, rotZ
            2.0, 2.0, 2.0,                        -- scale
            0, 255, 100, 200,                      -- RGBA 绿色
            false, false, 0, false, nil, nil, false)

        -- ─── 2. 集装箱放置区: DrawPoly 半透明矩形 ───
        local hdg = math.rad(testContainerZone.heading)
        local hw = testContainerZone.width / 2
        local hl = testContainerZone.length / 2
        local cx, cy, cz = testContainerZone.cx, testContainerZone.cy, testContainerZone.cz

        -- 四个角（世界坐标，带旋转）
        local function rotPoint(ox, oy)
            local rx = ox * math.cos(hdg) - oy * math.sin(hdg)
            local ry = ox * math.sin(hdg) + oy * math.cos(hdg)
            return cx + rx, cy + ry
        end

        local x1, y1 = rotPoint(-hl, -hw)  -- 左前
        local x2, y2 = rotPoint( hl, -hw)  -- 右前
        local x3, y3 = rotPoint( hl,  hw)  -- 右后
        local x4, y4 = rotPoint(-hl,  hw)  -- 左后

        -- DrawPoly: 金色半透明填充矩形
        DrawPoly(x1, y1, cz + 0.02, x2, y2, cz + 0.02, x3, y3, cz + 0.02, x4, y4, cz + 0.02,
            255, 215, 0, 80)  -- 金色 80/255 透明度

        -- DrawLine: 白色边框（更清晰）
        local borderAlpha = 180
        DrawLine(x1, y1, cz + 0.04, x2, y2, cz + 0.04, 255, 255, 255, borderAlpha)
        DrawLine(x2, y2, cz + 0.04, x3, y3, cz + 0.04, 255, 255, 255, borderAlpha)
        DrawLine(x3, y3, cz + 0.04, x4, y4, cz + 0.04, 255, 255, 255, borderAlpha)
        DrawLine(x4, y4, cz + 0.04, x1, y1, cz + 0.04, 255, 255, 255, borderAlpha)

        -- ─── 3. 标签文字浮在空中 ───
        -- 车头泊位标签
        local labelOn = true
        SetDrawOrigin(testTruckCoords.x, testTruckCoords.y, testTruckCoords.z + 3.0, 0)
        BeginTextCommandDisplayText('STRING')
        AddTextComponentSubstringPlayerName('🚛 拖头泊位')
        SetTextScale(0.4, 0.4)
        SetTextColour(0, 255, 100, 255)
        SetTextCentre(true)
        EndTextCommandDisplayText(0, 0, 0)
        ClearDrawOrigin()

        -- 集装箱区标签
        SetDrawOrigin(testContainerZone.cx, testContainerZone.cy, testContainerZone.cz + 2.0, 0)
        BeginTextCommandDisplayText('STRING')
        AddTextComponentSubstringPlayerName('📦 货柜放置区')
        SetTextScale(0.4, 0.4)
        SetTextColour(255, 215, 0, 255)
        SetTextCentre(true)
        EndTextCommandDisplayText(0, 0, 0)
        ClearDrawOrigin()

        ::test_draw_end::
    end
end)

print('[quest-entity-placement-client] 🔬 /testplacement 预览命令已就绪')
