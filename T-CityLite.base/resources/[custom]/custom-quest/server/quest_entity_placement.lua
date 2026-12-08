-- quest_entity_placement.lua — 实体放置节点服务端 (v0.11)
--
-- 职责:
--   1. 回收区坐标生成 (方案 B：实测泊位矩形 + 朝向；无泊位时才退回旧的数学偏移 + 圆)
--   2. placement 节点完成事件处理 (quest:server:placementComplete)
--   3. 验证实体在泊位矩形内的位置与朝向
--   4. 调度延迟回收
--
-- 注意: 实体冻结/无敌由客户端在 DetachVehicleFromTrailer 后执行

local QBCore = exports['qb-core']:GetCoreObject()

QuestEntityPlacement = {}

-- 缓存的回收区坐标: citizenid_questId → { x, y, z, radius, heading?, length?, width?, dockId? }
local _dropZoneCache = {}

-- 旧圆判定的兜底余量：半挂车长 12–13 m，判定对象是「挂车中心点」，
-- 拖头倒进圈里时中心天然还要再出去一段。泊位没有 heading/尺寸（旧数据）时用它。
local TRAILER_HALF_LENGTH_M = 8.0

-- 朝向容差（度）。客户端 quest_entity_placement.lua / HUD 用同一个 20°，改这里要同步改两边。
local DOCK_ALIGN_TOLERANCE_DEG = 20.0

--- 泊位必须贴任务目的地：超出这个半径的泊位不可能是本次卸货点（否则交付校验
--- 要求玩家在 destCoords 附近，而卸货区在几公里外，两者互相矛盾）。
local DOCK_MAX_DIST_FROM_DEST_M = 300.0

-- 货种 → 泊位 cargo 分类（具名常量；值必须与 config/quests/cargo_docks.json 的 cargo 一致）。
-- 为什么要有这层映射：manifest 里的 cargo 是业务货名（steel_coil / aviation_fuel / fresh_produce…），
-- 泊位只按 8 类硬件条件划分（container / general / hazmat / fuel / reefer / vehicle / timber / oversized），
-- 两套词表不能直接相等比较，否则永远匹配不上、每次都退化成「最近泊位」。
local CARGO_TO_DOCK = {
    -- 集装箱：模板叫 container_goods，S6b 的 manifest 也可能直接写 container / container_ship。
    container = 'container',
    container_goods = 'container',
    container_ship = 'container',
    -- 普货/钢材/快递/扣押货：没有专用场地，停配送中心 / 仓库（general）。
    -- steel_coil 是钢卷，普通平板/厢式挂车即可，不需要超大件场地。
    general = 'general',
    steel_coil = 'general',
    parcels = 'general',
    seized_goods = 'general',
    general_cargo = 'general',
    -- 危化品：必须进化工厂槽罐区（hazmat），不能和普货混停。
    hazmat = 'hazmat',
    hazmat_chemicals = 'hazmat',
    chemical = 'hazmat',
    -- 燃料：油库卸油台（fuel）。
    fuel = 'fuel',
    aviation_fuel = 'fuel',
    diesel = 'fuel',
    petrol = 'fuel',
    gasoline = 'fuel',
    -- 冷链：生鲜 / 冷冻 / 医药温控都进 reefer 泊位。
    reefer = 'reefer',
    fresh_produce = 'reefer',
    frozen_goods = 'reefer',
    cold_chain = 'reefer',
    perishable = 'reefer',
    -- 车辆：汽车运输卸车场（vehicle）。
    vehicle = 'vehicle',
    vehicles = 'vehicle',
    car_carrier = 'vehicle',
    -- 原木：原木堆场（timber）。
    timber = 'timber',
    logs = 'timber',
    log = 'timber',
    -- 超大件：桥梁梁段 / 箱梁 / 超限设备，走超大件货场（oversized）。
    oversized = 'oversized',
    bridge_girder = 'oversized',
    bridge_beam = 'oversized',
    heavy_haul = 'oversized',
    -- 工地建材：Mile High 工地货场（construction）。
    construction = 'construction',
    construction_materials = 'construction',
}

-- ==============================================================
-- 泊位选择
-- ==============================================================

--- 读取实测泊位（quest_cargo_docks.lua 的只读 export；失败时返回空表，走圆判定）。
local function DockList()
    local ok, docks = pcall(function()
        return exports['custom-quest']:GetCargoDocks()
    end)
    if ok and type(docks) == 'table' then return docks end
    return {}
end

--- 水平距离最近的泊位（只比较 x/y，和 HUD 的「水平距离」口径一致）。
local function NearestDock(docks, x, y)
    local best, bestDist = nil, math.huge
    for _, dock in ipairs(docks) do
        local dx = (tonumber(dock.x) or 0.0) - x
        local dy = (tonumber(dock.y) or 0.0) - y
        local dist = math.sqrt(dx * dx + dy * dy)
        if dist < bestDist then
            best, bestDist = dock, dist
        end
    end
    return best, bestDist
end

--- 按「目的地 300 m 内 → 货种优先 → 最近 → 无」选泊位（纯函数，docks 可注入便于测试）。
---
--- 为什么必须先按**距离**筛：卸货区必须贴任务目的地，否则交付校验（玩家要在 destCoords 附近）
--- 和卸货区（泊位在哪就在哪）会互相矛盾 —— 玩家在 Grapeseed 交货却被告知去港口卸柜。
--- 所以货种只决定「同样近的几个泊位里选哪个」，不能把泊位拉到几公里外。
---@param cargo string|nil 业务货名（manifest.cargo）
---@param x number 任务目的地 x
---@param y number 任务目的地 y
---@param docks table[]|nil 泊位列表；nil 时读 export
---@return table|nil dock
---@return number|nil distance
---@return string reason 'cargo' | 'nearest' | 'none'
function QuestEntityPlacement.SelectDock(cargo, x, y, docks)
    docks = docks or DockList()
    if type(docks) ~= 'table' or #docks == 0 then return nil, nil, 'none' end

    -- 1. 只保留目的地附近的泊位（超出这个半径就不可能是本次卸货点）
    local near = {}
    for _, dock in ipairs(docks) do
        local dx, dy = (tonumber(dock.x) or 0.0) - x, (tonumber(dock.y) or 0.0) - y
        local dist = math.sqrt(dx * dx + dy * dy)
        if dist <= DOCK_MAX_DIST_FROM_DEST_M then
            near[#near + 1] = { dock = dock, dist = dist }
        end
    end
    if #near == 0 then return nil, nil, 'none' end

    -- 2. 附近有同货种泊位就优先它（化工厂/油库/冷库这类别和普货混停）
    local cargoKey = type(cargo) == 'string' and cargo:lower() or nil
    local bucket = cargoKey and CARGO_TO_DOCK[cargoKey] or nil
    if bucket then
        local matches = {}
        for _, entry in ipairs(near) do
            if tostring(entry.dock.cargo or ''):lower() == bucket then
                matches[#matches + 1] = entry
            end
        end
        if #matches > 0 then
            table.sort(matches, function(a, b) return a.dist < b.dist end)
            return matches[1].dock, matches[1].dist, 'cargo'
        end
    end

    -- 3. 附近没有对应货种的泊位：退一步用最近的（记 nearest，调用方会打日志）
    table.sort(near, function(a, b) return a.dist < b.dist end)
    return near[1].dock, near[1].dist, 'nearest'
end

-- ==============================================================
-- 矩形 + 朝向判定（纯函数，客户端/HUD 各有一份同公式实现）
-- ==============================================================

--- 朝向差（0–180°）。与客户端 QuestPlacementHeadingDelta 同公式。
function QuestEntityPlacement.HeadingDelta(headingA, headingB)
    local a = tonumber(headingA) or 0.0
    local b = tonumber(headingB) or 0.0
    return math.abs((((a - b) + 180.0) % 360.0) - 180.0)
end

--- 挂车中心相对泊位旋转矩形的位置 + 朝向差。
--- 公式与 client/quest_entity_placement.lua 的 QuestPlacementDockState 完全一致
--- （tests/unit/layer3_business/test_dock_bay.py 两端对照；只改一边会出现「客户端亮绿灯 /
--- 服务端拒绝」同时发生的鬼打墙）。localX 沿泊位长轴，localY 沿横轴。
---@param coords table {x, y}
---@param heading number 挂车朝向（度）
---@param dock table {x, y, heading, length, width}
---@return boolean inside 中心在矩形内（含 1.0 m 纵向 / 0.75 m 横向余量）
---@return boolean aligned 朝向差 ≤ 20°（**双向**：正向入位/倒车入位都算，见下）
---@return number deltaDeg 朝向差（0–180）
---@return number shortfallM 到矩形边界还差多少米（已在矩形内 = 0）
function QuestEntityPlacement.CheckDockBay(coords, heading, dock)
    local dx, dy = coords.x - dock.x, coords.y - dock.y
    -- GTA 朝向约定：0°=北(+y)、90°=东(+x)，所以**前向**是 (sin h, cos h)，不是 (cos h, sin h)。
    -- 用错约定会让每辆车都恰好差 90°（真机：HUD 一直显示「对齐 90°」，判定永远不过）。
    local h = math.rad(tonumber(dock.heading) or 0.0)
    local sinH, cosH = math.sin(h), math.cos(h)
    local localX = dx * sinH + dy * cosH    -- 沿泊位长轴（车头方向）
    local localY = dx * cosH - dy * sinH    -- 横轴
    local halfLength = (tonumber(dock.length) or 14.0) / 2 + 1.0
    local halfWidth = (tonumber(dock.width) or 4.0) / 2 + 0.75
    local inside = math.abs(localX) <= halfLength
        and math.abs(localY) <= halfWidth
    local overX = math.max(0.0, math.abs(localX) - halfLength)
    local overY = math.max(0.0, math.abs(localY) - halfWidth)
    local shortfall = math.sqrt(overX * overX + overY * overY)
    local delta = QuestEntityPlacement.HeadingDelta(heading, dock.heading)
    -- 双向容差：泊位长轴的 0° 和 180° 是同一条线。玩家可能倒进去（车头朝外）
    -- 也可能一把开进去（车头朝里），两种都该算对齐 —— 只认单向会让一半人「怎么停都不对」。
    local aligned = delta <= DOCK_ALIGN_TOLERANCE_DEG
        or delta >= (180.0 - DOCK_ALIGN_TOLERANCE_DEG)
    return inside, aligned, delta, shortfall
end

-- ==============================================================
-- 公开 API
-- ==============================================================

--- 生成卸货区：优先用实测泊位（矩形 + 朝向），没有可用泊位才退回旧行为。
---
--- 选择顺序（命中即用）：
---   1. manifest.cargo 经 CARGO_TO_DOCK 映射到泊位分类，取该分类里离目的地最近的泊位；
---   2. 货种匹配不到（含 cargo 为空）：取 3 km 内离目的地最近的泊位（降级，记日志）；
---   3. 都不行：旧的数学偏移 + 圆判定（日志 fallback=circle）。
---@param originCoords table {x, y, z} 任务目的地
---@param searchMin number  搜索最小半径 (米)，旧圆判定用
---@param searchMax number  搜索最大半径 (米)，旧圆判定用
---@param zoneRadius number 圆判定兜底半径（泊位 zone 也保留该字段）
---@param cargo string|nil manifest.cargo（业务货名）
---@return table|nil { x, y, z, heading, radius, dockId?, length?, width? }
function QuestEntityPlacement.GenerateDropZone(originCoords, searchMin, searchMax, zoneRadius, cargo)
    if not originCoords or not originCoords.x then
        print('[quest-placement] ⚠️ GenerateDropZone: invalid origin coords')
        return nil
    end

    searchMin = searchMin or 15
    searchMax = searchMax or 40
    zoneRadius = zoneRadius or 10.0

    -- 1/2. 实测泊位优先
    local dock, dockDist, reason = QuestEntityPlacement.SelectDock(
        cargo, originCoords.x, originCoords.y)
    if dock then
        local zone = {
            x = dock.x, y = dock.y, z = dock.z,
            heading = dock.heading,
            length = dock.length,
            width = dock.width,
            radius = zoneRadius,
            dockId = dock.id,
        }
        if reason == 'nearest' then
            print(('[quest-placement] 📍 货种 %s 无匹配泊位，降级 nearest：%s (%.0f m)')
                :format(tostring(cargo or 'nil'), tostring(dock.id), dockDist or -1))
        else
            print(('[quest-placement] 📍 泊位 %s（%s，距目的地 %.0f m）')
                :format(tostring(dock.id), tostring(dock.cargo), dockDist or -1))
        end
        return zone
    end

    -- 3. 旧行为：多角度、多距离搜索纯数学偏移（圆判定）
    for _, angle in ipairs({0, 45, 90, 135, 180, 225, 270, 315}) do
        for dist = searchMin, searchMax, 5 do
            local rad = math.rad(angle)
            local bx = originCoords.x + math.cos(rad) * dist
            local by = originCoords.y + math.sin(rad) * dist
            local bz = originCoords.z

            local heading = math.deg(math.atan2(originCoords.y - by, originCoords.x - bx))
            local zone = {
                x = bx, y = by, z = bz,
                heading = heading,
                radius = zoneRadius,
            }
            print(('[quest-placement] 📍 DropZone generated: (%.1f, %.1f, %.1f) dist=%.0fm angle=%d° fallback=circle'):format(
                bx, by, bz, dist, angle))
            return zone
        end
    end

    -- Fallback: 原点偏移 20m
    local fallback = {
        x = originCoords.x + 20,
        y = originCoords.y + 10,
        z = originCoords.z,
        heading = 0,
        radius = zoneRadius,
    }
    print('[quest-placement] ⚠️ DropZone fallback used fallback=circle')
    return fallback
end

--- 缓存回收区坐标 (供后续验证使用)
---@param citizenid string
---@param questId string
---@param zone table {x, y, z, radius}
function QuestEntityPlacement.CacheDropZone(citizenid, questId, zone)
    local key = ('%s_%s'):format(citizenid, questId)
    _dropZoneCache[key] = zone
end

--- 获取缓存的回收区
---@param citizenid string
---@param questId string
---@return table|nil
function QuestEntityPlacement.GetDropZone(citizenid, questId)
    local key = ('%s_%s'):format(citizenid, questId)
    return _dropZoneCache[key]
end

--- 清理缓存
---@param citizenid string
---@param questId string
function QuestEntityPlacement.ClearDropZone(citizenid, questId)
    local key = ('%s_%s'):format(citizenid, questId)
    _dropZoneCache[key] = nil
end

-- ==============================================================
-- 事件: placement 节点完成 (客户端上报)
-- ==============================================================

RegisterNetEvent('quest:server:placementComplete', function(questId, stepId, placementData)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end

    -- 客户端说"我放好了"不算数：先过任务安全层（活跃任务 + 步骤顺序 + 尝试次数 + 限频）
    local ok, err = QuestSecurity.ValidateClientEvent(src, questId, stepId, true)
    if not ok then
        TriggerClientEvent('QBCore:Notify', src, err or '任务校验失败', 'error')
        return
    end

    local citizenid = Player.PlayerData.citizenid

    print(('[quest-placement] 📥 placementComplete: src=%d, quest=%s, step=%s'):format(
        src, questId, stepId))

    placementData = placementData or {}

    -- 1. 获取回收区
    local zone = QuestEntityPlacement.GetDropZone(citizenid, questId)
    if not zone then
        TriggerClientEvent('QBCore:Notify', src, '回收区数据丢失，请联系管理员', 'error')
        print(('[quest-placement] ❌ No drop zone cached for %s | %s'):format(citizenid, questId))
        return
    end

    -- 2. 获取货柜实体 (从 Registry)
    local trailerNetId = QuestEntityRegistry.GetNetId(citizenid, questId, 'trailer')
    if not trailerNetId then
        TriggerClientEvent('QBCore:Notify', src, '找不到货柜实体，请重试', 'error')
        print(('[quest-placement] ❌ No trailer entity registered for %s | %s'):format(citizenid, questId))
        return
    end

    -- 3. 权威验证货柜位置
    local trailer = NetworkGetEntityFromNetworkId(trailerNetId)
    if not trailer or trailer == 0 or not DoesEntityExist(trailer) then
        TriggerClientEvent('QBCore:Notify', src, '货柜实体已丢失！任务无法完成', 'error')
        print(('[quest-placement] ❌ Trailer entity does not exist: netId=%d'):format(trailerNetId))
        return
    end

    local trailerCoords = GetEntityCoords(trailer)
    local trailerHeading = GetEntityHeading(trailer)

    local inside, aligned, delta, shortfall
    if zone.heading ~= nil and zone.length ~= nil and zone.width ~= nil then
        -- 方案 B：挂车中心进旋转矩形 + 朝向差 ≤ 20°（客户端已先判一次，这里是权威复核）
        inside, aligned, delta, shortfall = QuestEntityPlacement.CheckDockBay(
            trailerCoords, trailerHeading, zone)
        print(('[quest-placement] 🔍 OBB check: trailer=(%.1f,%.1f,%.1f) heading=%.1f dock=%s inside=%s aligned=%s delta=%.1f° shortfall=%.1f m'):format(
            trailerCoords.x, trailerCoords.y, trailerCoords.z, trailerHeading,
            tostring(zone.dockId or '?'), tostring(inside), tostring(aligned), delta, shortfall))
    else
        -- 旧数据（泊位没有 heading / length / width）：圆判定 + 挂车半长余量。
        -- 这个余量不能省：真机 2026-12-08 dist=16.1 / radius=15.0 被拒，玩家在区内怎么倒都过不了。
        local zoneCenter = vector3(zone.x, zone.y, zone.z)
        local dist = #(trailerCoords - zoneCenter)
        local tolerance = zone.radius + TRAILER_HALF_LENGTH_M
        inside = dist <= tolerance
        aligned = true          -- 没有朝向就无从校验，保持旧行为（只判距离）
        delta = 0.0
        shortfall = math.max(0.0, dist - tolerance)
        if not zone._circleLogged then
            zone._circleLogged = true
            print(('[quest-placement] 📍 泊位缺少朝向/尺寸，zone=circle (radius=%.1f)'):format(zone.radius))
        end
    end

    if inside and not aligned then
        -- 只提示、不解冻、不回收：让玩家原地把车摆正后重新触发（客户端重新判定会再发一次）。
        TriggerClientEvent('QBCore:Notify', src,
            ('车没摆正：还差 %.0f 度（需要 %.0f° 以内）'):format(delta, DOCK_ALIGN_TOLERANCE_DEG),
            'error')
        return
    end

    if not inside then
        local msg = ('货柜还没进卸货位：还差 %.1f 米。请重新挂接后倒进泊位。'):format(shortfall)
        TriggerClientEvent('QBCore:Notify', src, msg, 'error')
        -- 解冻货柜，允许玩家重新挂接
        FreezeEntityPosition(trailer, false)
        -- 解无敌由客户端通过 ClearEntityInvincible 或重新 Attach 时自动处理
        return
    end

    -- 4. 验证通过 — 推进步骤
    print('[quest-placement] ✅ Placement verified! Advancing step.')
    TriggerClientEvent('QBCore:Notify', src, '✅ 卸柜完成！货柜已签收。', 'success')

    -- 5. 调度延迟回收 (玩家走后消失)
    QuestEntityRegistry.ScheduleRecycle(citizenid, questId, 'trailer')

    -- 6. 清理缓存 + 推进步骤
    QuestEntityPlacement.ClearDropZone(citizenid, questId)

    -- 走统一的 nodeComplete 管道推进步骤
    local success, message = QuestManager.AdvanceStep(citizenid, questId, stepId, {
        placement_verified = true,
        trailer_position = trailerCoords,
        zone = zone,
    })

    if not success then
        TriggerClientEvent('QBCore:Notify', src, message or '步骤推进失败', 'error')
    end
end)

-- ==============================================================
-- 事件: 任务完成/失败时清理缓存
-- ==============================================================

AddEventHandler('quest:server:onQuestCompleted', function(citizenid, questId)
    QuestEntityPlacement.ClearDropZone(citizenid, questId)
end)

AddEventHandler('quest:server:onQuestFailed', function(citizenid, questId, reason)
    QuestEntityPlacement.ClearDropZone(citizenid, questId)
end)

print('[quest-entity-placement] ✅ v0.11: placement 节点服务端 (泊位矩形判定 + 圆判定兜底 + 调度回收) 已就绪')
