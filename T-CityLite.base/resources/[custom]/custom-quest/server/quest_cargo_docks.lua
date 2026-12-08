-- server/quest_cargo_docks.lua — 欧卡卸货泊位：采集与只读访问
--
-- 为什么需要采集：方案 B 的判定是「挂车中心进 14×4 m 矩形 + 朝向差 ≤ 20°」，
-- 而开源坐标池（ls_trucking 等）只给圆点和半径，**没有朝向**。
-- 朝向必须实地量：站在/倒到货台前按一次 `/dockhere`，记录坐标 + 当时的车头朝向。
--
-- 用法（管理员）：
--   /dockhere                  在当前脚下标定最近的候选泊位，或新建一个
--   /dockhere 港口 A 区堆场     同上传入名字（会覆盖候选的 label）
--   /docklist                  打印已标定/未标定统计
--
-- 产物：config/quests/cargo_docks.draft.json（草稿，人工审过后并进 cargo_docks.json）
-- 绝不直接改 cargo_docks.json —— 那是入库文件，草稿才是随手写的。

local QBCore = exports['qb-core']:GetCoreObject()

local DOCK_FILE = 'config/quests/cargo_docks.json'
local DOCK_DRAFT = 'config/quests/cargo_docks.draft.json'
local MATCH_RADIUS_M = 150.0   -- 站在候选点 150 m 内就认为在标定它

local CargoDocks = {
    list = {},
    loaded = false,
}

local function decode(raw)
    if type(raw) ~= 'string' or raw == '' then return nil end
    local ok, data = pcall(json.decode, raw)
    if not ok or type(data) ~= 'table' then return nil end
    return data
end

local function encode(data)
    local ok, text = pcall(json.encode, data)
    return ok and text or nil
end

local function loadDocks()
    local data = decode(LoadResourceFile(GetCurrentResourceName(), DOCK_FILE))
    CargoDocks.list = (data and type(data.docks) == 'table') and data.docks or {}

    -- 把草稿并回来（草稿优先）：否则每次 restart 之后内存里只剩种子，
    -- 再按一次 /dockhere 就会用种子覆盖草稿，之前量的朝向全丢（真会踩）。
    local draft = decode(LoadResourceFile(GetCurrentResourceName(), DOCK_DRAFT))
    if draft and type(draft.docks) == 'table' then
        local indexById = {}
        for i, dock in ipairs(CargoDocks.list) do indexById[tostring(dock.id)] = i end
        for _, dock in ipairs(draft.docks) do
            local id = tostring(dock.id)
            local position = indexById[id]
            if position then
                CargoDocks.list[position] = dock
            else
                CargoDocks.list[#CargoDocks.list + 1] = dock
                indexById[id] = #CargoDocks.list
            end
        end
    end

    CargoDocks.loaded = true
    local measured = 0
    for _, dock in ipairs(CargoDocks.list) do
        if dock.measured == true then measured = measured + 1 end
    end
    print(('[cargo-docks] 📐 泊位 %d 个（已标定 %d / 未标定 %d）')
        :format(#CargoDocks.list, measured, #CargoDocks.list - measured))
end

--- 只读：全部泊位
function CargoDocks.All()
    if not CargoDocks.loaded then loadDocks() end
    return CargoDocks.list
end

--- 最近泊位（水平距离）
---@return table|nil dock, number distance
function CargoDocks.Nearest(x, y)
    local best, bestDist = nil, math.huge
    for _, dock in ipairs(CargoDocks.All()) do
        local dx, dy = (dock.x or 0) - x, (dock.y or 0) - y
        local dist = math.sqrt(dx * dx + dy * dy)
        if dist < bestDist then best, bestDist = dock, dist end
    end
    return best, bestDist
end

--- 只读：按 id 取单个泊位
function CargoDocks.Get(id)
    if not CargoDocks.loaded then loadDocks() end
    for _, dock in ipairs(CargoDocks.list) do
        if tostring(dock.id) == tostring(id) then return dock end
    end
    return nil
end

local function saveDraft()
    local text = encode({
        version = 1,
        note = '由 /dockhere 生成；人工审过后并进 cargo_docks.json',
        savedAt = os.time(),
        docks = CargoDocks.list,
    })
    if not text then
        print('[cargo-docks] ❌ 草稿编码失败')
        return false
    end
    local ok, err = pcall(function()
        SaveResourceFile(GetCurrentResourceName(), DOCK_DRAFT, text, -1)
    end)
    if not ok then
        print(('[cargo-docks] ❌ 草稿写入失败: %s'):format(tostring(err)))
        return false
    end
    return true
end

local function canUse(source)
    return QBCore.Functions.HasPermission(source, 'admin')
        or QBCore.Functions.HasPermission(source, 'god')
end

--- 当前朝向：车上传送看车头，步行看人
local function currentPose(source)
    local ped = GetPlayerPed(source)
    if not ped or ped == 0 then return nil end
    local veh = GetVehiclePedIsIn(ped, false)
    local entity = (veh and veh ~= 0) and veh or ped
    local coords = GetEntityCoords(entity)
    return {
        x = coords.x, y = coords.y, z = coords.z,
        heading = GetEntityHeading(entity),
        inVehicle = veh ~= nil and veh ~= 0,
    }
end

RegisterCommand('dockhere', function(source, args)
    if source == 0 then
        print('[cargo-docks] /dockhere 需要在游戏内执行')
        return
    end
    if not canUse(source) then
        TriggerClientEvent('QBCore:Notify', source, '没有权限（需要 admin/god）', 'error', 5000)
        return
    end

    local pose = currentPose(source)
    if not pose then
        TriggerClientEvent('QBCore:Notify', source, '拿不到你的位置', 'error')
        return
    end

    if not CargoDocks.loaded then loadDocks() end

    local label = #args > 0 and table.concat(args, ' ') or nil
    -- `/dockhere new 名字`：强制新建。邻近同一片场地常有两个泊位（比如运车场有两条道），
    -- 150 m 内默认会更新同一个，想并列记录就得显式说 new。
    local forceNew = false
    if #args > 0 and tostring(args[1]):lower() == 'new' then
        forceNew = true
        label = #args > 1 and table.concat(args, ' ', 2) or nil
    end

    local dock, dist = CargoDocks.Nearest(pose.x, pose.y)
    local action

    if dock and dist <= MATCH_RADIUS_M and not forceNew then
        dock.x = math.floor(pose.x * 100 + 0.5) / 100
        dock.y = math.floor(pose.y * 100 + 0.5) / 100
        dock.z = math.floor(pose.z * 100 + 0.5) / 100
        dock.heading = math.floor(pose.heading * 10 + 0.5) / 10
        dock.measured = true
        if label then dock.label = label end
        action = ('更新 %s（距候选 %.0f m）'):format(tostring(dock.id), dist)
    else
        -- 自增 id 不能靠 sub(1,15) 判前缀：'dock_measured_' 是 14 个字符，
        -- sub(1,15) 会多带一位数字 → 判断恒假 → 每次都生成 dock_measured_01（真机撞过，
        -- 两个不同地点共用了一个 id）。用 find 匹配前缀。
        local index = 1
        for _, existing in ipairs(CargoDocks.list) do
            if string.find(tostring(existing.id), '^dock_measured_') then
                index = index + 1
            end
        end
        dock = {
            id = ('dock_measured_%02d'):format(index),
            label = label or ('临时泊位 %02d'):format(index),
            area = 'custom',
            cargo = nil,
            x = math.floor(pose.x * 100 + 0.5) / 100,
            y = math.floor(pose.y * 100 + 0.5) / 100,
            z = math.floor(pose.z * 100 + 0.5) / 100,
            heading = math.floor(pose.heading * 10 + 0.5) / 10,
            length = 14.0,
            width = 4.0,
            measured = true,
        }
        CargoDocks.list[#CargoDocks.list + 1] = dock
        action = ('新建 %s'):format(tostring(dock.id))
    end

    local saved = saveDraft()
    print(('[cargo-docks] 📌 %s | %s | (%.2f, %.2f, %.2f) heading=%.1f inVehicle=%s')
        :format(action, tostring(dock.label), dock.x, dock.y, dock.z, dock.heading,
                tostring(pose.inVehicle)))

    TriggerClientEvent('QBCore:Notify', source,
        ('📌 %s · %s · 朝向 %.0f°%s'):format(
            action, tostring(dock.label), dock.heading,
            saved and '' or '（草稿写入失败，看控制台）'),
        saved and 'success' or 'error', 6000)
end, false)

RegisterCommand('docklist', function(source)
    if source ~= 0 and not canUse(source) then
        TriggerClientEvent('QBCore:Notify', source, '没有权限（需要 admin/god）', 'error', 5000)
        return
    end
    if not CargoDocks.loaded then loadDocks() end
    local lines = {}
    for _, dock in ipairs(CargoDocks.list) do
        lines[#lines + 1] = ('%-16s %-24s %s heading=%s'):format(
            tostring(dock.id), tostring(dock.label),
            dock.measured and '✅' or '⬜',
            dock.heading and ('%.1f'):format(dock.heading) or 'null')
    end
    local text = table.concat(lines, '\n')
    if source == 0 then
        print(text)
    else
        TriggerClientEvent('chat:addMessage', source, {
            color = { 0, 255, 255 }, multiline = true,
            args = { '📐 卸货泊位', text },
        })
    end
end, false)

CreateThread(function()
    Wait(1500)
    loadDocks()
end)

exports('GetCargoDocks', function() return CargoDocks.All() end)
exports('GetCargoDock', function(id) return CargoDocks.Get(id) end)
