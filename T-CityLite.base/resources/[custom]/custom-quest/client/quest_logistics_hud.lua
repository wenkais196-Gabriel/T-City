-- client/quest_logistics_hud.lua — 欧卡货运左上角常驻卡片（本次）
--
-- 与热狗 #status / 出租车 #taxi / 公交 #bus 同锚点同宽度（left/top 26px、width 340px），
-- 复用同一个 ui_page（html/vendor.html 的 #cargo 卡片）：0 新 net event、0 新表。
--
-- 数据来源（不新造统计）：
--   * 剩余：exports['custom-quest']:GetLogisticsCountdown()
--     —— quest_logistics_client.lua 里 EntityTracker.countdownRemaining 的只读副本；
--   * 距离：玩家到当前步骤目标点（装货点 / 目的地）的三维距离；
--   * 货损：exports['custom-quest']:GetCargoDamage()（quest_cargo_damage.lua 的事实源）；
--   * 标题 / 车牌 / 货单：quest:client:accepted（title + steps）、
--     quest:client:cargoDamageStart（绑定车牌）、
--     quest:client:transportHudActivate（manifest）。
--
-- 200 ms 一拍；payload 拼成签名后与上次相同就不发（照 quest_bus_client.lua 的
-- 「没变化就不发」口径）。只有当前这一单是 euro_* 货运任务时才 visible = true；
-- 完成 / 失败 / 放弃 / 回收都会收到 quest:client:clearAllNodes，立刻收起。

local CARGO_HUD_TICK_MS = 200
local CARGO_HUD_SIGNATURE_SEP = '\31'

local cargoHud = {
    active = false,
    questId = nil,
    title = nil,
    steps = {},
    stepId = nil,
    stepTitle = nil,
    targetCoords = nil,
    targetLabel = nil,
    manifest = nil,
    plate = nil,
    lastDamagePct = 0,
    lastSignature = nil,
}

local function CargoHudNumber(value)
    local number = tonumber(value)
    if not number or number ~= number then return nil end
    return number
end

local function CargoHudCoords(value)
    if type(value) ~= 'table' then return nil end
    local x = CargoHudNumber(value.x)
    local y = CargoHudNumber(value.y)
    local z = CargoHudNumber(value.z)
    if not x or not y or not z then return nil end
    return { x = x, y = y, z = z }
end

local function CargoHudIsEuroQuest(questId)
    return type(questId) == 'string' and questId:sub(1, 5) == 'euro_'
end

local function CargoHudFindStep(steps, stepId)
    if type(steps) ~= 'table' or stepId == nil then return nil end
    for _, step in ipairs(steps) do
        if type(step) == 'table' and step.id == stepId then return step end
    end
    return nil
end

--- 当前步骤的目标点：装货点 / 目的地 / 挂车生成点（缺字段时保留上一个点）。
local function CargoHudApplyTarget(data, stepTitle)
    data = type(data) == 'table' and data or {}
    local coords = CargoHudCoords(data.coords)
        or CargoHudCoords(data.destCoords)
        or CargoHudCoords(data.targetCoords)
        or CargoHudCoords(data.spawn_coords)
    if coords then cargoHud.targetCoords = coords end
    -- 目的地地址池解析出的真实地名优先于步骤标题 / 操作提示。
    local label = data._resolved_label or stepTitle or data.label
    if type(label) == 'string' and label ~= '' then cargoHud.targetLabel = label end
end

--- 状态胶囊：按 step id 判定，不做文案匹配。
--- step_unload_* = 卸货；step_return_* = 货物已交付后的收尾；其余 = 装货 / 运输。
local function CargoHudStateForStep(stepId)
    local id = tostring(stepId or ''):lower()
    if id:find('return', 1, true) then return '已交付', 'ok' end
    if id:find('unload', 1, true) then return '卸货', 'warn' end
    if id:find('deliver', 1, true) then return '运输', 'ok' end
    return '装货', 'warn'
end

local function CargoHudProgress()
    local steps = cargoHud.steps
    local total = type(steps) == 'table' and #steps or 0
    if total <= 0 then return 0 end
    if total == 1 then return 1 end
    for index, step in ipairs(steps) do
        if type(step) == 'table' and step.id == cargoHud.stepId then
            return (index - 1) / (total - 1)
        end
    end
    return 0
end

local function CargoHudCountdownSec()
    local ok, info = pcall(function()
        return exports['custom-quest']:GetLogisticsCountdown()
    end)
    if not ok or type(info) ~= 'table' then return nil end
    local remaining = CargoHudNumber(info.remainingSec)
    if not remaining then return nil end
    return math.floor(remaining)
end

--- 货损只读 GetCargoDamage；监控尚未启动 / 已停止时保留最后已知值。
local function CargoHudDamagePct()
    local ok, info = pcall(function()
        return exports['custom-quest']:GetCargoDamage()
    end)
    if ok and type(info) == 'table' then
        local pct = CargoHudNumber(info.damagePct)
        if pct then
            cargoHud.lastDamagePct = math.max(0, math.min(100, math.floor(pct)))
        end
    end
    return cargoHud.lastDamagePct or 0
end

local function CargoHudDistanceM()
    local target = cargoHud.targetCoords
    if not target then return nil end
    local ok, coords = pcall(GetEntityCoords, PlayerPedId())
    if not ok or not coords then return nil end
    local dx = (tonumber(coords.x) or 0) - target.x
    local dy = (tonumber(coords.y) or 0) - target.y
    local dz = (tonumber(coords.z) or 0) - target.z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function CargoHudView()
    local leftSec = CargoHudCountdownSec()
    -- 归零优先：任务马上失败，胶囊先显示「超时」。
    if leftSec ~= nil and leftSec <= 0 then
        return { state = '超时', kind = 'bad', leftSec = leftSec }
    end
    local state, kind = CargoHudStateForStep(cargoHud.stepId)
    return { state = state, kind = kind, leftSec = leftSec }
end

local function CargoHudHint(view, damagePct)
    if view.state == '超时' then return '运输超时，任务即将结算' end
    if view.state == '已交付' then return '货物已交付，完成收尾步骤' end
    if view.state == '卸货' then return '停稳后按 E 卸货' end
    if view.state == '运输' then
        local manifest = cargoHud.manifest
        local hard = type(manifest) == 'table' and CargoHudNumber(manifest.hard_limit_min)
        if hard and hard > 0 then
            return ('运送中 · 硬上限 %d 分钟'):format(math.floor(hard))
        end
        return '保持运输状态，违规会倒计时'
    end
    if damagePct >= 40 then return '货损偏高，注意平稳驾驶' end
    return '驶入装货点，按 E 装货'
end

local function CargoHudBuild()
    local view = CargoHudView()
    local damagePct = CargoHudDamagePct()
    local distance = CargoHudDistanceM()
    return {
        action = 'cargo',
        visible = true,
        title = cargoHud.title or '货运任务',
        state = view.state,
        stateKind = view.kind,
        plate = cargoHud.plate or '',
        leftSec = view.leftSec,
        distM = distance and math.floor(distance + 0.5) or nil,
        damagePct = damagePct,
        targetLabel = cargoHud.targetLabel or cargoHud.stepTitle or '—',
        progress = CargoHudProgress(),
        hint = CargoHudHint(view, damagePct),
    }
end

local function CargoHudSignature(payload)
    if type(payload) ~= 'table' then return 'nil' end
    if payload.visible ~= true then return 'hidden' end
    return table.concat({
        'cargo',
        tostring(payload.title or ''),
        tostring(payload.state or ''),
        tostring(payload.stateKind or ''),
        tostring(payload.plate or ''),
        tostring(payload.leftSec or ''),
        tostring(payload.distM or ''),
        tostring(payload.damagePct or ''),
        tostring(payload.targetLabel or ''),
        tostring(payload.progress or ''),
        tostring(payload.hint or ''),
    }, CARGO_HUD_SIGNATURE_SEP)
end

local function CargoHudFlush(force)
    local payload
    if cargoHud.active and cargoHud.questId then
        payload = CargoHudBuild()
    else
        payload = { action = 'cargo', visible = false }
    end
    local signature = CargoHudSignature(payload)
    if not force and signature == cargoHud.lastSignature then return end
    cargoHud.lastSignature = signature
    pcall(SendNUIMessage, payload)
end

local function CargoHudReset()
    cargoHud.active = false
    cargoHud.questId = nil
    cargoHud.title = nil
    cargoHud.steps = {}
    cargoHud.stepId = nil
    cargoHud.stepTitle = nil
    cargoHud.targetCoords = nil
    cargoHud.targetLabel = nil
    cargoHud.manifest = nil
    cargoHud.plate = nil
    cargoHud.lastDamagePct = 0
    CargoHudFlush(true)
end

local function CargoHudOnQuest(data)
    if type(data) ~= 'table' then return end
    local questId = data.quest_id
    if not CargoHudIsEuroQuest(questId) then
        -- 同一时间只有一单活跃任务；接到别的任务就把货运卡片收掉。
        if cargoHud.active then CargoHudReset() end
        return
    end
    cargoHud.active = true
    cargoHud.questId = questId
    cargoHud.title = data.title
    cargoHud.steps = type(data.steps) == 'table' and data.steps or {}
    cargoHud.stepId = data.current_step
    cargoHud.stepTitle = nil
    cargoHud.targetCoords = nil
    cargoHud.targetLabel = nil
    cargoHud.manifest = nil
    cargoHud.plate = nil
    cargoHud.lastDamagePct = 0
    local step = CargoHudFindStep(cargoHud.steps, cargoHud.stepId)
    if step then
        cargoHud.stepTitle = step.title
        CargoHudApplyTarget(step.data, step.title)
    end
    CargoHudFlush(true)
end

RegisterNetEvent('quest:client:accepted', CargoHudOnQuest)
RegisterNetEvent('quest:client:restoreState', CargoHudOnQuest)

RegisterNetEvent('quest:client:stepAdvanced', function(data)
    if type(data) ~= 'table' then return end
    if not cargoHud.active or data.quest_id ~= cargoHud.questId then return end
    cargoHud.stepId = data.to_step
    cargoHud.stepTitle = data.next_step_title
    cargoHud.targetCoords = nil
    cargoHud.targetLabel = data.next_step_title
    CargoHudApplyTarget(data.next_step_data, data.next_step_title)
    CargoHudFlush(true)
end)

--- 节点事件只补目标点 / 解析后的地址名；stepId 对不上（迟到消息）就不理。
local function CargoHudOnNode(data)
    if type(data) ~= 'table' then return end
    if not cargoHud.active or data.questId ~= cargoHud.questId then return end
    if data.stepId ~= nil and cargoHud.stepId ~= nil
        and tostring(data.stepId) ~= tostring(cargoHud.stepId) then
        return
    end
    if data.stepId ~= nil and cargoHud.stepId == nil then
        cargoHud.stepId = tostring(data.stepId)
    end
    CargoHudApplyTarget(data, cargoHud.stepTitle)
    CargoHudFlush(true)
end

for _, eventName in ipairs({
    'quest:client:nodeGoto',
    'quest:client:nodeInteract',
    'quest:client:nodeValidator',
    'quest:client:nodeDeliver',
    'quest:client:nodePlacement',
}) do
    RegisterNetEvent(eventName, CargoHudOnNode)
end

RegisterNetEvent('quest:client:transportHudActivate', function(data)
    if type(data) ~= 'table' then return end
    if not cargoHud.active or data.questId ~= cargoHud.questId then return end
    if type(data.manifest) == 'table' then cargoHud.manifest = data.manifest end
    CargoHudFlush(true)
end)

RegisterNetEvent('quest:client:cargoDamageStart', function(data)
    if type(data) ~= 'table' then return end
    if not cargoHud.active or data.questId ~= cargoHud.questId then return end
    if type(data.plate) == 'string' and data.plate ~= '' then
        cargoHud.plate = data.plate
    end
    cargoHud.lastDamagePct = 0
    CargoHudFlush(true)
end)

--- 完成 / 失败 / 放弃 / 回收：main.lua 会触发这个本地事件，卡片立刻收起。
AddEventHandler('quest:client:clearAllNodes', function()
    if cargoHud.active then CargoHudReset() end
end)

Citizen.CreateThread(function()
    while true do
        Citizen.Wait(CARGO_HUD_TICK_MS)
        if cargoHud.active then
            local ok, err = pcall(CargoHudFlush, false)
            if not ok then
                print(('[quest-logistics-hud] 刷新失败: %s'):format(tostring(err)))
                Citizen.Wait(5000)
            end
        end
    end
end)
