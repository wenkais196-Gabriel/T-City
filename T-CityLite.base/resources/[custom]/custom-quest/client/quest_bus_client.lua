-- client/quest_bus_client.lua — 公交班次发车 + 站内自动识别（S5a / #554 / S5b）
--
-- 复用既有 route stop 通道，**0 新 net event**：
--   下行 quest:client:nodeValidator
--     phase = spawn_bus          → 调 custom-vehicles 的 SpawnAtSpots 在服务端选中的车位生成
--     phase = spawn_bus_cleanup  → 按 request_id / 车牌删掉本地创建的那辆
--     phase = bus_dwell          → 停稳进度（dwell_s = 服务端已连续停稳秒数）
--     phase = bus_arrived        → 本站已被服务端推进；立即清掉进度与失败提示
--     phase = bus_stop_error     → 校验失败的人话文案（3 s 自动消失）
--   上行 quest:server:nodeComplete
--     nodeType = BUS_SPAWN_RESULT，由服务端 server/bus_shift.lua 消费。
--
-- 站内自动识别（S5b）：`auto_advance = true` 的站点步骤由服务端 ArrivalTick 推进，
-- 客户端**不显示按 E、也不上报**；本文件只把 dwell_s 画成「停稳 3 秒自动发车（n/3 s）」。
-- 停车采样每 500 ms 下行一次，提示走 custom-prompt（NUI，中文不会变方块）。
--
-- 为什么下行 payload 不带 coords：quest_logistics_client.lua 的 validator 处理器见到
-- 没有 coords 会直接 return；本文件只处理 phase 前缀为 spawn_bus / bus_ 的消息。
-- 生成序列本身在 custom-vehicles（CreateVehicle / SetNetworkIdCanMigrate / 回报 netId），
-- 这里只是把回调转成既有的上行事件，不复制一套生成逻辑。

local function busNumber(value, default)
    local number = tonumber(value)
    if not number or number ~= number then return default or 0 end
    return number
end

-- ==============================================================
-- 停稳进度 HUD（纯状态机）
--
-- 与 native 无关：探针把 [bus-dwell-hud] 块抽出来直接跑，验证
--   * dwell_s 归零 → 文案回到「停稳计时」；
--   * 失败文案 3 s 后自动消失；
--   * 到站推进（bus_arrived）立即清掉失败提示，且迟到消息不会误清下一站。
-- ==============================================================

-- [bus-dwell-hud] begin
local BUS_DWELL_DEFAULT_SEC = 3
local BUS_DWELL_ERROR_MS = 3000

local function BusDwellNumber(value, default)
    local number = tonumber(value)
    if not number or number ~= number then return default end
    return number
end

local function BusDwellClamp(value, low, high)
    if value < low then return low end
    if value > high then return high end
    return value
end

local function BusDwellNew(nowMs)
    return {
        active = false,
        questId = nil,
        stepId = nil,
        -- S5c：线路名 / 站号 / 站名只从服务端下发的 payload 读（data.line 等），
        -- 客户端不按坐标重算「下一站」。
        line = nil,
        index = nil,
        indexTotal = nil,
        label = nil,
        heading = nil,
        dwell = 0,
        target = BUS_DWELL_DEFAULT_SEC,
        inZone = false,
        failureText = nil,
        failureUntilMs = 0,
        updatedAtMs = tonumber(nowMs) or 0,
    }
end

--- 从节点/采样 payload 更新线路与站号（缺字段时保留上一份）。
local function BusDwellStation(hud, data, validatorData)
    validatorData = type(validatorData) == 'table' and validatorData or {}
    local line = data.line or data.lineName or validatorData.line
    if type(line) == 'string' and line ~= '' then hud.line = line end
    local index = tonumber(data.index) or tonumber(validatorData.index)
    if index then hud.index = index end
    local indexTotal = tonumber(data.index_total) or tonumber(validatorData.index_total)
    if indexTotal then hud.indexTotal = indexTotal end
    local label = data.label or validatorData.label
    if type(label) == 'string' and label ~= '' then hud.label = label end
    local heading = tonumber(data.heading) or tonumber(validatorData.heading)
    if not heading and type(data.coords) == 'table' then heading = tonumber(data.coords.h) end
    if heading then hud.heading = heading end
end

--- 新站点节点（auto_advance 步骤）：重置停稳计时与上一次失败。
local function BusDwellNode(hud, data, nowMs)
    if type(hud) ~= 'table' then return hud end
    data = type(data) == 'table' and data or {}
    hud.active = true
    hud.questId = data.questId
    hud.stepId = data.stepId
    local validatorData = type(data.validator_data) == 'table' and data.validator_data or {}
    hud.target = math.max(1, math.floor(BusDwellNumber(
        data.dwell_sec or validatorData.dwell_sec, BUS_DWELL_DEFAULT_SEC) + 0.5))
    BusDwellStation(hud, data, validatorData)
    hud.dwell = 0
    hud.inZone = false
    hud.failureText = nil
    hud.failureUntilMs = 0
    hud.updatedAtMs = tonumber(nowMs) or 0
    return hud
end

--- 服务端到站采样：dwell_s 是已连续停稳秒数（0 = 服务端刚清零计时）。
local function BusDwellSample(hud, data, nowMs)
    if type(hud) ~= 'table' then return hud end
    data = type(data) == 'table' and data or {}
    -- 迟到的上一站采样不能把下一站的提示改回去。
    if hud.active and data.stepId and hud.stepId and data.stepId ~= hud.stepId then
        return hud
    end
    hud.active = true
    if data.questId then hud.questId = data.questId end
    if data.stepId then hud.stepId = data.stepId end
    hud.target = math.max(1, math.floor(BusDwellNumber(
        data.dwell_sec, hud.target or BUS_DWELL_DEFAULT_SEC) + 0.5))
    BusDwellStation(hud, data, nil)
    hud.dwell = BusDwellClamp(BusDwellNumber(data.dwell_s, 0), 0, hud.target)
    hud.inZone = data.in_zone == true
    hud.updatedAtMs = tonumber(nowMs) or 0
    return hud
end

--- 到站推进成功：立即清掉进度与失败提示（只清当前这一站）。
local function BusDwellArrived(hud, data, nowMs)
    if type(hud) ~= 'table' then return hud end
    data = type(data) == 'table' and data or {}
    if data.stepId and hud.stepId and data.stepId ~= hud.stepId then
        return hud   -- 迟到的上一站消息：不能把下一站的提示清掉
    end
    hud.active = false
    hud.stepId = nil
    hud.dwell = 0
    hud.inZone = false
    hud.failureText = nil
    hud.failureUntilMs = 0
    hud.updatedAtMs = tonumber(nowMs) or 0
    return hud
end

--- 校验失败：3 s 后自动清除（成功推进会提前调 BusDwellArrived）。
local function BusDwellFailure(hud, data, nowMs)
    if type(hud) ~= 'table' then return hud end
    data = type(data) == 'table' and data or {}
    hud.failureText = type(data.text) == 'string' and data.text
        or '到站校验未通过，请稍后再试'
    hud.failureUntilMs = (tonumber(nowMs) or 0)
        + math.max(500, BusDwellNumber(data.duration_ms, BUS_DWELL_ERROR_MS))
    return hud
end

--- 清除过期失败（渲染层在到期时再调一次 View 即可）。
local function BusDwellTick(hud, nowMs)
    if type(hud) ~= 'table' then return hud end
    if hud.failureText and (tonumber(nowMs) or 0) >= (tonumber(hud.failureUntilMs) or 0) then
        hud.failureText = nil
        hud.failureUntilMs = 0
    end
    return hud
end

--- 线路/站号前缀：`线=南环 站 3/10 · Textile City`（缺字段时返回空串）。
local function BusDwellPrefix(hud)
    local line = hud.line
    local index = tonumber(hud.index)
    local total = tonumber(hud.indexTotal)
    if type(line) ~= 'string' or line == '' or not index or not total then return '' end
    local label = type(hud.label) == 'string' and hud.label ~= ''
        and (' · ' .. hud.label) or ''
    return ('线=%s 站 %d/%d%s'):format(line, index, total, label)
end

--- 渲染视图：kind = hidden / waiting / dwelling / error。
local function BusDwellView(hud, nowMs)
    if type(hud) ~= 'table' then
        return { kind = 'hidden', text = '' }
    end
    BusDwellTick(hud, nowMs)
    if hud.failureText then
        return { kind = 'error', text = hud.failureText }
    end
    if hud.active ~= true then
        return { kind = 'hidden', text = '' }
    end
    local target = math.max(1, math.floor(
        BusDwellNumber(hud.target, BUS_DWELL_DEFAULT_SEC) + 0.5))
    local dwell = BusDwellClamp(math.floor(BusDwellNumber(hud.dwell, 0) + 0.001), 0, target)
    local prefix = BusDwellPrefix(hud)
    local function text(body)
        return prefix ~= '' and (prefix .. ' · ' .. body) or body
    end
    if hud.inZone then
        return {
            kind = 'dwelling',
            text = text(('停稳 %d 秒自动发车（%d/%d s）'):format(target, dwell, target)),
        }
    end
    return {
        kind = 'waiting',
        text = text(('停稳计时：驶入站台 10 米内自动验站（0/%d s）'):format(target)),
    }
end
-- [bus-dwell-hud] end

local busDwellHud = nil
local busDwellRenderToken = 0

local function busDwellNowMs()
    if type(GetGameTimer) == 'function' then
        local ok, value = pcall(GetGameTimer)
        if ok and type(value) == 'number' then return value end
    end
    return 0
end

local function busDwellRender(nowMs)
    if not busDwellHud then return end
    local view = BusDwellView(busDwellHud, nowMs)
    if view.kind == 'hidden' then
        pcall(function() exports['custom-prompt']:Hide() end)
        return
    end
    pcall(function()
        exports['custom-prompt']:Show({
            key = view.kind == 'error' and '!' or '⏱',
            label = view.text,
        })
    end)
end

--- 失败提示 3 s 到期后重绘一次；否则没有后续采样时那行字会一直挂着。
local function busDwellScheduleExpiry()
    if not busDwellHud or not busDwellHud.failureText then return end
    busDwellRenderToken = busDwellRenderToken + 1
    local token = busDwellRenderToken
    local delay = math.max(0,
        (tonumber(busDwellHud.failureUntilMs) or 0) - busDwellNowMs())
    SetTimeout(delay + 20, function()
        if token ~= busDwellRenderToken then return end
        busDwellRender(busDwellNowMs())
    end)
end

--- 任务完成 / 失败 / 放弃：client/main.lua 会触发这个本地事件；站内提示必须一起清掉。
AddEventHandler('quest:client:clearAllNodes', function()
    if not busDwellHud then return end
    busDwellHud.active = false
    busDwellHud.failureText = nil
    busDwellHud.failureUntilMs = 0
    busDwellRender(busDwellNowMs())
end)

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
        -- 班次结束：站内提示不能留在屏幕上。
        if busDwellHud then
            busDwellHud.active = false
            busDwellHud.failureText = nil
            busDwellHud.failureUntilMs = 0
            busDwellRender(busDwellNowMs())
        end
    elseif phase == 'bus_dwell' or phase == 'bus_arrived' or phase == 'bus_stop_error' then
        local nowMs = busDwellNowMs()
        if not busDwellHud then busDwellHud = BusDwellNew(nowMs) end
        if phase == 'bus_dwell' then
            BusDwellSample(busDwellHud, data, nowMs)
        elseif phase == 'bus_arrived' then
            BusDwellArrived(busDwellHud, data, nowMs)
        else
            BusDwellFailure(busDwellHud, data, nowMs)
        end
        busDwellRender(nowMs)
        if phase == 'bus_stop_error' then busDwellScheduleExpiry() end
    elseif data.auto_advance == true then
        -- 站点节点：客户端不显示按 E、不上报；推进由服务端 ArrivalTick 完成。
        local nowMs = busDwellNowMs()
        if not busDwellHud then busDwellHud = BusDwellNew(nowMs) end
        BusDwellNode(busDwellHud, data, nowMs)
        busDwellRender(nowMs)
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
        -- 2026-12-07 真机：原来同时打「脚下」和「车辆」两行，玩家以为命令跑了两遍。
        -- 只打一行：在车里用车的坐标，不在车里用脚下的。
        local vehicle = GetVehiclePedIsIn(ped, false)
        local entity = (vehicle and vehicle ~= 0) and vehicle or ped
        local coords = GetEntityCoords(entity)
        print('[bus] 车位候选（在车里取车、徒步取脚下；可直接贴回 quest_bus.lua）：')
        print(('    { x = %.4f, y = %.4f, z = %.4f, h = %.4f },')
            :format(coords.x, coords.y, coords.z, GetEntityHeading(entity)))
    end, false)
end
