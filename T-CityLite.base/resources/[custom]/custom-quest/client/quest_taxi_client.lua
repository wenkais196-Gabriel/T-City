-- client/quest_taxi_client.lua — 出租车行程 HUD（S4 / #480）
--
-- 为什么走 CEF：GTA 原生 DrawText 没有 CJK 字形，中文会画成方块。
-- 复用 html/vendor.html（同一个 ui_page）里的 `#taxi` 卡片，不新建 App。
-- 服务端只单播给参与者本人；这里只负责把状态显示出来，不做任何权限判断。

local function push(payload)
    SendNUIMessage(payload)
end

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
    })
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

-- 资源重启/停止时不能留一块 HUD 在屏幕上。
AddEventHandler('onResourceStop', function(resourceName)
    if resourceName ~= GetCurrentResourceName() then return end
    push({ action = 'taxi', visible = false })
end)

print('[quest-taxi] ✅ 行程 HUD 已就绪')
