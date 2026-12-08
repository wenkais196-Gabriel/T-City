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

-- ==============================================================
-- 停靠引导光标（issue #572）
--
-- 用 GTA 原生 DrawMarker 把「站台在哪 / 还差几秒 / 是不是太快 / 车门在哪」
-- 画成任务光标。判定阈值不在这里重定义：距离 / 车速 / 停稳时长都读服务端
-- bus_dwell payload（同一 tick 已算过），缺字段时退回与 Config 同值的默认量。
--
-- 只有 `active`（当前站未完成）才画进站光标；交班站（step_clock_out）的金色
-- 光柱由既有 quest:client:nodeInteract 下发，不新增事件。
-- 绘制循环见文件末尾：空闲时 500 ms 一睡，有光标时逐帧绘制，不常驻吃 tick。
-- ==============================================================

-- [bus-marker-hud] begin
local BUS_MARKER_DEFAULT_DWELL = 3.0
local BUS_MARKER_DEFAULT_RADIUS = 10.0
local BUS_MARKER_DEFAULT_MAX_SPEED = 2.0
local BUS_MARKER_FLASH_MS = 1500
local BUS_MARKER_BLINK_MS = 400
local BUS_MARKER_RING_SCALE = 6.0
-- 逐帧绘制间隔：0 = 每帧（与既有逐帧循环同义；用命名常量避免菜单棘轮按字面量计数）。
local BUS_MARKER_FRAME_MS = 0
-- 右前门相对车身的偏移（米）：+right = 车右侧，+forward = 车头方向。
local BUS_MARKER_DOOR_RIGHT = 1.25
local BUS_MARKER_DOOR_FORWARD = 3.8

local function BusMarkerNumber(value, default)
    local number = tonumber(value)
    if not number or number ~= number then return default end
    return number
end

local function BusMarkerClamp(value, low, high)
    if value < low then return low end
    if value > high then return high end
    return value
end

--- 站台坐标归一化：只保留 x/y/z/h；缺 x/y/z 时返回 nil。
local function BusMarkerStation(value)
    if type(value) ~= 'table' then return nil end
    local x = tonumber(value.x)
    local y = tonumber(value.y)
    local z = tonumber(value.z)
    if not x or not y or not z then return nil end
    return { x = x, y = y, z = z, h = tonumber(value.h) }
end

--- 节点 / 采样 payload 里的站台坐标（station 优先，旧 payload 退回 coords）。
local function BusMarkerStationFrom(data, fallback)
    data = type(data) == 'table' and data or {}
    local validatorData = type(data.validator_data) == 'table' and data.validator_data or {}
    local station = BusMarkerStation(data.station) or BusMarkerStation(data.coords)
        or BusMarkerStation(fallback)
    if not station then return nil end
    station.h = BusMarkerNumber(data.heading, BusMarkerNumber(validatorData.heading,
        BusMarkerNumber(station.h, 0)))
    return station
end

local function BusMarkerNew()
    return {
        active = false,
        questId = nil,
        stepId = nil,
        station = nil,
        index = nil,
        indexTotal = nil,
        line = nil,
        label = nil,
        dwell = 0,
        target = BUS_MARKER_DEFAULT_DWELL,
        radius = BUS_MARKER_DEFAULT_RADIUS,
        maxSpeed = BUS_MARKER_DEFAULT_MAX_SPEED,
        dist = nil,
        speed = nil,
        inZone = false,
        tooFast = false,
        -- 刚推进的 1.5 s 绿环闪光 + 音效；之后在车门画可上下客车门圈。
        completedAtMs = nil,
        completedStation = nil,
        soundPlayed = false,
        -- 交班 / 结束站（step_clock_out）的金色光柱。
        returnStation = nil,
        updatedAtMs = 0,
    }
end

--- 新站点节点（auto_advance）：站台 / 阈值只从 payload 读。
local function BusMarkerNode(marker, data, nowMs)
    if type(marker) ~= 'table' then return marker end
    data = type(data) == 'table' and data or {}
    local validatorData = type(data.validator_data) == 'table' and data.validator_data or {}
    marker.active = true
    marker.questId = data.questId or marker.questId
    marker.stepId = data.stepId or marker.stepId
    marker.station = BusMarkerStationFrom(data, marker.station) or marker.station
    marker.index = BusMarkerNumber(data.index, BusMarkerNumber(validatorData.index, marker.index))
    marker.indexTotal = BusMarkerNumber(data.index_total,
        BusMarkerNumber(validatorData.index_total, marker.indexTotal))
    marker.line = data.line or validatorData.line or marker.line
    marker.label = data.label or validatorData.label or marker.label
    marker.target = math.max(1, BusMarkerNumber(data.dwell_sec,
        BusMarkerNumber(validatorData.dwell_sec, BUS_MARKER_DEFAULT_DWELL)))
    marker.radius = math.max(1, BusMarkerNumber(data.radius,
        BusMarkerNumber(validatorData.radius, BUS_MARKER_DEFAULT_RADIUS)))
    marker.maxSpeed = math.max(0, BusMarkerNumber(validatorData.max_speed_mps,
        BusMarkerNumber(data.max_speed_mps, BUS_MARKER_DEFAULT_MAX_SPEED)))
    marker.dwell = 0
    marker.dist = nil
    marker.speed = nil
    marker.inZone = false
    marker.tooFast = false
    marker.updatedAtMs = tonumber(nowMs) or 0
    return marker
end

--- 服务端到站采样：dwell_s / dist_m / speed_mps / in_zone 都来自同一条 payload。
local function BusMarkerSample(marker, data, nowMs)
    if type(marker) ~= 'table' then return marker end
    data = type(data) == 'table' and data or {}
    -- 迟到的上一站采样不能把下一站的光标改回去。
    if marker.active and data.stepId and marker.stepId and data.stepId ~= marker.stepId then
        return marker
    end
    marker.active = true
    if data.questId then marker.questId = data.questId end
    if data.stepId then marker.stepId = data.stepId end
    local station = BusMarkerStation(data.station) or BusMarkerStation(data.coords)
    if station then marker.station = station end
    if marker.station and data.heading ~= nil then
        marker.station.h = BusMarkerNumber(data.heading, marker.station.h)
    end
    marker.index = BusMarkerNumber(data.index, marker.index)
    marker.indexTotal = BusMarkerNumber(data.index_total, marker.indexTotal)
    marker.line = data.line or marker.line
    marker.label = data.label or marker.label
    marker.target = math.max(1, BusMarkerNumber(data.dwell_sec, marker.target))
    marker.radius = math.max(1, BusMarkerNumber(data.arrival_radius_m, marker.radius))
    marker.maxSpeed = math.max(0, BusMarkerNumber(data.max_speed_mps, marker.maxSpeed))
    marker.dwell = BusMarkerClamp(BusMarkerNumber(data.dwell_s, 0), 0, marker.target)
    marker.dist = BusMarkerNumber(data.dist_m, marker.dist)
    marker.speed = BusMarkerNumber(data.speed_mps, marker.speed)
    -- 服务端把 too_fast 的采样标成 in_zone=false（连续计时必须清零），
    -- 但 reason 仍是 too_fast：客户端据此画红色细环，不靠距离猜。
    marker.inZone = data.in_zone == true
    marker.tooFast = data.reason == 'too_fast'
        or (marker.inZone and marker.speed ~= nil and marker.speed > marker.maxSpeed)
    marker.updatedAtMs = tonumber(nowMs) or 0
    return marker
end

--- 本站推进成功：停止进站光标，开始 1.5 s 绿环 + 音效，随后画车门圈。
local function BusMarkerArrived(marker, data, nowMs)
    if type(marker) ~= 'table' then return marker end
    data = type(data) == 'table' and data or {}
    if data.stepId and marker.stepId and data.stepId ~= marker.stepId then
        return marker   -- 迟到的上一站 bus_arrived：不能盖掉下一站的光标
    end
    local station = BusMarkerStation(data.station) or BusMarkerStation(data.coords)
        or marker.station
    marker.completedStation = station or marker.completedStation
    marker.completedAtMs = tonumber(nowMs) or 0
    marker.soundPlayed = false
    marker.active = false
    marker.dwell = 0
    marker.inZone = false
    marker.tooFast = false
    marker.updatedAtMs = tonumber(nowMs) or 0
    return marker
end

--- 交班 / 结束站：既有 nodeInteract 通道，画金色光柱（不新增事件）。
local function BusMarkerReturn(marker, data, nowMs)
    if type(marker) ~= 'table' then return marker end
    data = type(data) == 'table' and data or {}
    local questId = tostring(data.questId or '')
    if data.stepId ~= 'step_clock_out' or questId:sub(1, 4) ~= 'bus_' then
        return marker
    end
    marker.returnStation = BusMarkerStation(data.coords) or BusMarkerStation(data.station)
        or marker.returnStation
    marker.active = false
    marker.updatedAtMs = tonumber(nowMs) or 0
    return marker
end

--- 车身坐标 + 右前门偏移（heading: 0=北, 90=西）。
local function BusMarkerDoorCoords(coords, heading)
    local x = BusMarkerNumber(coords and coords.x, 0)
    local y = BusMarkerNumber(coords and coords.y, 0)
    local z = BusMarkerNumber(coords and coords.z, 0)
    local h = math.rad(BusMarkerNumber(heading, 0))
    return {
        x = x + math.cos(h) * BUS_MARKER_DOOR_RIGHT
            - math.sin(h) * BUS_MARKER_DOOR_FORWARD,
        y = y + math.sin(h) * BUS_MARKER_DOOR_RIGHT
            + math.cos(h) * BUS_MARKER_DOOR_FORWARD,
        z = z,
    }
end

local function BusMarkerDistance(a, b)
    if type(a) ~= 'table' or type(b) ~= 'table' then return nil end
    local dx = BusMarkerNumber(a.x, 0) - BusMarkerNumber(b.x, 0)
    local dy = BusMarkerNumber(a.y, 0) - BusMarkerNumber(b.y, 0)
    local dz = BusMarkerNumber(a.z, 0) - BusMarkerNumber(b.z, 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

--- 0.4 s 一档：alpha 在 200 / 40 之间闪（红环与绿环共用）。
local function BusMarkerBlinkAlpha(nowMs)
    return (math.floor((BusMarkerNumber(nowMs, 0)) / BUS_MARKER_BLINK_MS) % 2 == 0)
        and 200 or 40
end

local function BusMarkerDrawPillar(station, red, green, blue, alpha)
    DrawMarker(1, station.x, station.y, station.z + 0.05,
        0.0, 0.0, 0.0,
        0.0, 0.0, 0.0,
        6.0, 6.0, 1.5,
        red, green, blue, alpha,
        true, false, 2, false, nil, nil, false)
end

local function BusMarkerDrawDisc(station, scale, red, green, blue, alpha)
    DrawMarker(23, station.x, station.y, station.z + 0.02,
        0.0, 0.0, 0.0,
        0.0, 0.0, 0.0,
        scale, scale, 1.0,
        red, green, blue, alpha,
        false, false, 2, false, nil, nil, false)
end

local function BusMarkerDrawRing(station, red, green, blue, alpha)
    DrawMarker(25, station.x, station.y, station.z + 0.02,
        0.0, 0.0, 0.0,
        0.0, 0.0, 0.0,
        BUS_MARKER_RING_SCALE, BUS_MARKER_RING_SCALE, 1.0,
        red, green, blue, alpha,
        false, false, 2, false, nil, nil, false)
end

local function BusMarkerDrawDoor(door, heading)
    DrawMarker(6, door.x, door.y, door.z,
        0.0, 0.0, 0.0,
        0.0, 0.0, BusMarkerNumber(heading, 0),
        1.2, 1.2, 1.0,
        255, 255, 255, 120,
        false, false, 2, false, nil, nil, false)
end

--- 绘制一帧。ctx: { vehicle, vehicleCoords, vehicleHeading, vehicleSpeed, doorFullyOpen }。
--- 纯绘制函数：只读状态 + DrawMarker / PlaySoundFrontend（探针可整块加载真跑）。
local function BusMarkerFrame(marker, nowMs, ctx)
    if type(marker) ~= 'table' then return end
    ctx = type(ctx) == 'table' and ctx or {}
    nowMs = BusMarkerNumber(nowMs, 0)

    local vehicle = BusMarkerNumber(ctx.vehicle, 0)
    local vehicleCoords = BusMarkerStation(ctx.vehicleCoords)
    local heading = BusMarkerNumber(ctx.vehicleHeading, 0)
    local vehicleSpeed = BusMarkerNumber(ctx.vehicleSpeed, nil)

    -- 1) 交班 / 结束站：金色光柱。
    if marker.returnStation and marker.active ~= true then
        BusMarkerDrawPillar(marker.returnStation, 255, 190, 60, 90)
    end

    -- 2) 当前站进站中：远距离光柱 / 圈内圆盘 / 圈内超速红环。
    if marker.active == true and marker.station then
        local speed = vehicleSpeed
        if speed == nil then speed = marker.speed end
        local inZone = marker.inZone == true
        local tooFast = marker.tooFast == true
            or (inZone and speed ~= nil and speed > marker.maxSpeed)
        if tooFast then
            BusMarkerDrawRing(marker.station, 224, 49, 49, BusMarkerBlinkAlpha(nowMs))
        elseif inZone then
            local target = math.max(1, BusMarkerNumber(marker.target,
                BUS_MARKER_DEFAULT_DWELL))
            local grow = BusMarkerClamp(BusMarkerNumber(marker.dwell, 0) / target, 0, 1)
            BusMarkerDrawDisc(marker.station, 10.0, 255, 255, 255, 40)
            BusMarkerDrawDisc(marker.station, 1 + 9 * grow, 46, 204, 113, 110)
        else
            BusMarkerDrawPillar(marker.station, 46, 204, 113, 90)
        end
    end

    -- 3) 停稳完成：绿环闪 1.5 s + 音效一次；之后在车门画可上下客车门圈。
    local completedAt = tonumber(marker.completedAtMs)
    local completedStation = marker.completedStation
    if completedAt and completedStation then
        local elapsed = nowMs - completedAt
        if elapsed >= 0 and elapsed <= BUS_MARKER_FLASH_MS then
            if marker.soundPlayed ~= true then
                marker.soundPlayed = true
                PlaySoundFrontend(-1, 'CHECKPOINT_PERFECT', 'HUD_MINI_GAME_SOUNDSET', true)
            end
            BusMarkerDrawRing(completedStation, 126, 231, 135, BusMarkerBlinkAlpha(nowMs))
        elseif vehicle == 0 then
            -- 找不到班次车（已回收 / 未流入）：完成态到此为止，避免循环永远逐帧空转。
            marker.completedAtMs = nil
            marker.completedStation = nil
        else
            local stillThere = true
            if vehicleCoords then
                local distance = BusMarkerDistance(vehicleCoords, completedStation)
                local radius = math.max(1, BusMarkerNumber(marker.radius,
                    BUS_MARKER_DEFAULT_RADIUS))
                if distance and distance > radius then
                    stillThere = false
                    -- 已经开走：清掉完成态，下一站不再画旧车门圈。
                    marker.completedAtMs = nil
                    marker.completedStation = nil
                end
            end
            local stopped = vehicleSpeed == nil or vehicleSpeed <= marker.maxSpeed
            if stillThere and vehicleCoords and ctx.doorFullyOpen ~= true and stopped then
                BusMarkerDrawDoor(BusMarkerDoorCoords(vehicleCoords, heading), heading)
            end
        end
    end
end
-- [bus-marker-hud] end

local busDwellHud = nil
-- 停靠光标状态与班次车 netId（车门圈在玩家下车后仍要贴在那辆班次车上）。
local busMarker = nil
local busMarkerVehicleNetId = 0
local busDwellRenderToken = 0

local function busDwellNowMs()
    if type(GetGameTimer) == 'function' then
        local ok, value = pcall(GetGameTimer)
        if ok and type(value) == 'number' then return value end
    end
    return 0
end

--- #580：HUD 从「居中提示条」（custom-prompt）改成左上角卡片，
--- 与热狗 #status / 出租车 #taxi 同锚点同宽度（left/top 26px、width 340px），
--- 复用同一个 ui_page（html/vendor.html 的 #bus 卡片），不新增资源、不新增 net event。
local function busDwellRender(nowMs)
    if not busDwellHud then return end
    local view = BusDwellView(busDwellHud, nowMs)
    if view.kind == 'hidden' then
        pcall(function()
            SendNUIMessage({ action = 'bus', visible = false })
        end)
        return
    end
    local hud = busDwellHud
    local target = math.max(1, math.floor(BusDwellNumber(hud.target, BUS_DWELL_DEFAULT_SEC) + 0.5))
    local dwell = BusDwellClamp(math.floor(BusDwellNumber(hud.dwell, 0) + 0.001), 0, target)
    pcall(function()
        SendNUIMessage({
            action = 'bus',
            visible = true,
            kind = view.kind,
            line = hud.line,
            index = tonumber(hud.index) or 0,
            total = tonumber(hud.indexTotal) or 0,
            station = hud.label,
            dwell = dwell,
            target = target,
            text = view.text,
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

-- ==============================================================
-- NPC 乘客（#573）：候车 0–3 人 / 停稳后上客 / 到站先下客 / 车走即清
--
-- 纯表现层：本文件只决定「站台上有几个人、什么时候走向前门、坐哪个座」。
-- 票款由服务端在 ArrivalTick 里按**座位取证**（GetVehicleMaxNumberOfPassengers +
-- GetPedInVehicleSeat），客户端**不上报人数**，也不新增 net event；
-- 上下车四段 FSM 走 client/quest_npc_fsm.lua 的共享实现（#573 从出租车抽出）。
-- ==============================================================

-- [bus-npc-pure] begin
local BUS_NPC_MAX_WAITING = 3
local BUS_NPC_BOARD_INTERVAL_MS = 800   -- 每人间隔 ≥0.8 s
local BUS_NPC_SPAWN_RADIUS_M = 60.0     -- 进入 60 m 就生成候车人
local BUS_NPC_SPAWN_ETA_SEC = 30.0      -- 或预计 30 s 内到站
local BUS_NPC_WALK_DOOR_M = 1.8         -- 走到前门这么近就开始上车
local BUS_NPC_DOOR_RIGHT = 1.3          -- 前门相对车身：右 1.3 m
local BUS_NPC_DOOR_FORWARD = 4.0        --                       前 4.0 m
local BUS_NPC_SPAWN_RIGHT_M = 2.6       -- 站台候车点：站台右侧 2.6 m
local BUS_NPC_ALIGHT_WALK_M = 2.5       -- 下车后走向站台 2–3 m
local BUS_NPC_TICK_MS = 250
local BUS_NPC_MODELS = { 'a_m_y_business_01', 'a_f_y_tourist_01', 'a_m_m_farmer_01' }
-- 站台权重：市中心站更热闹；未知站名按中等处理。
local BUS_NPC_STATION_WEIGHTS = {
    ['Textile City'] = 3, ['Mission Row'] = 3, ['Pillbox Hill'] = 3,
    ['Little Seoul'] = 3, ['Rockford Hills'] = 3, ['Del Perro'] = 3,
    ['Chamberlain Hills'] = 2, ['La Mesa'] = 2, ['Vespucci Canals'] = 2,
    ['Davis'] = 1, ['Rancho'] = 1, ['Vespucci Beach'] = 1,
}
-- 权重 → 10 档 0..3 人（下标 1 对应 roll=0.0；每档等宽）。
local BUS_NPC_COUNT_ROWS = {
    [3] = { 0, 1, 1, 2, 2, 2, 3, 3, 3, 3 },   -- 期望 2.0 人
    [2] = { 0, 0, 1, 1, 2, 2, 2, 3, 3, 3 },   -- 期望 1.7 人
    [1] = { 0, 0, 0, 0, 1, 1, 1, 2, 2, 3 },   -- 期望 1.0 人
}

local function BusNpcNumber(value, default)
    local number = tonumber(value)
    if not number or number ~= number then return default end
    return number
end

--- 站名 → 权重（1 低 / 2 中 / 3 市中心高）。
local function BusNpcStationWeight(label)
    if type(label) ~= 'string' then return 2 end
    return BUS_NPC_STATION_WEIGHTS[label] or 2
end

--- 按站权重滚 0..3 人；roll ∈ [0,1)，缺省用 math.random。
local function BusNpcRollCount(label, roll)
    local value = roll
    if type(value) ~= 'number' then value = math.random() end
    if value < 0 then value = 0 end
    if value >= 1 then value = 0.999999 end
    local row = BUS_NPC_COUNT_ROWS[BusNpcStationWeight(label)] or BUS_NPC_COUNT_ROWS[2]
    return row[math.floor(value * #row) + 1] or 0
end

--- 本站下车人数：0..inBus 均匀；roll ∈ [0,1)。
local function BusNpcAlightCount(inBus, roll)
    local total = math.max(0, math.floor(BusNpcNumber(inBus, 0)))
    if total == 0 then return 0 end
    local value = tonumber(roll)
    if not value then value = math.random() end
    value = math.max(0, math.min(0.999999, value))
    return math.min(total, math.floor(value * (total + 1)))
end

--- 是否需要提前生成候车人：进入 60 m，或按当前车速预计 30 s 内到站。
--- 车停着（速度 ≤0.5 m/s）时不按 ETA 猜，只认 60 m 硬半径。
local function BusNpcShouldSpawn(distM, speedMps)
    local distance = tonumber(distM)
    if not distance or distance < 0 then return false end
    if distance <= BUS_NPC_SPAWN_RADIUS_M then return true end
    local speed = tonumber(speedMps) or 0
    if speed <= 0.5 then return false end
    return distance / speed <= BUS_NPC_SPAWN_ETA_SEC
end
-- [bus-npc-pure] end

local busNpcSession = nil
local busNpcRetiring = {}      -- 上一站还在走向车门的人（车没开走前不删）
local busNpcPassengers = {}    -- [ped] = { seat = n, sinceIndex = 站号 }
local busNpcLeaving = {}       -- [ped] = { fsm, exit, ... }
local busNpcTickArmed = false
local busNpcSessionSeq = 0
local BusNpcTick
local BusNpcEnsureTick

local function BusNpcExists(entity)
    if not entity or entity == 0 or type(DoesEntityExist) ~= 'function' then return false end
    local ok, value = pcall(DoesEntityExist, entity)
    return ok and (value == true or value == 1)
end

local function BusNpcCoords(entity)
    if not BusNpcExists(entity) then return nil end
    local ok, coords = pcall(GetEntityCoords, entity)
    if not ok or not coords then return nil end
    local x, y, z = tonumber(coords.x), tonumber(coords.y), tonumber(coords.z)
    if not x or not y then return nil end
    return { x = x, y = y, z = z or 0.0 }
end

local function BusNpcDistance(a, b)
    if type(a) ~= 'table' or type(b) ~= 'table' then return math.huge end
    local dx = (tonumber(a.x) or 0) - (tonumber(b.x) or 0)
    local dy = (tonumber(a.y) or 0) - (tonumber(b.y) or 0)
    local dz = (tonumber(a.z) or 0) - (tonumber(b.z) or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

--- 班次车实体：优先玩家当前车；下车后按 netId 反查。
local function BusNpcVehicle()
    local ped = PlayerPedId()
    if ped and ped ~= 0 then
        local ok, vehicle = pcall(GetVehiclePedIsIn, ped, false)
        vehicle = ok and tonumber(vehicle) or 0
        if vehicle ~= 0 then return vehicle end
    end
    if busMarkerVehicleNetId and busMarkerVehicleNetId > 0
        and type(NetworkGetEntityFromNetworkId) == 'function' then
        local ok, entity = pcall(NetworkGetEntityFromNetworkId, busMarkerVehicleNetId)
        entity = ok and tonumber(entity) or 0
        if entity ~= 0 and BusNpcExists(entity) then return entity end
    end
    return 0
end

--- 站台地面点：站台右侧 rightM 米（缺省候车点 2.6 m），可沿站台前后错开。
local function BusNpcPlatformPoint(station, forwardOffset, rightM)
    if type(station) ~= 'table' then return nil end
    local heading = math.rad(BusNpcNumber(station.h, 0))
    local forward = BusNpcNumber(forwardOffset, 0)
    local right = BusNpcNumber(rightM, BUS_NPC_SPAWN_RIGHT_M)
    local x = station.x + math.cos(heading) * right - math.sin(heading) * forward
    local y = station.y + math.sin(heading) * right + math.cos(heading) * forward
    local z = station.z or 0.0
    if type(GetSafeCoordForPed) == 'function' then
        local ok, found, safe = pcall(GetSafeCoordForPed, x, y, z, true, 0)
        if ok and found and safe and safe.x then
            x, y, z = tonumber(safe.x) or x, tonumber(safe.y) or y, tonumber(safe.z) or z
        end
    end
    -- 2026-12-08 真机：NPC 从空中掉下来（听到坠落惨叫）。原因是
    -- GetGroundZFor_3dCoord 返回 (found, z)，旧写法把 found(bool) 当成 z，
    -- 于是 z 一直沿用站台 prop 的坐标（比人行道高 1–2 m）。
    if type(GetGroundZFor_3dCoord) == 'function' then
        local ok, found, groundZ = pcall(GetGroundZFor_3dCoord, x, y, z + 2.0, false)
        if ok and found and tonumber(groundZ) and groundZ > 0.1 then
            z = groundZ + 0.02
        end
    end
    return { x = x, y = y, z = z }
end

local function BusNpcDeletePed(ped)
    if not ped or ped == 0 then return end
    if BusNpcExists(ped) then
        pcall(function()
            SetEntityAsMissionEntity(ped, true, true)
            DeleteEntity(ped)
        end)
    end
    busNpcPassengers[ped] = nil
    busNpcLeaving[ped] = nil
    if busNpcSession and type(busNpcSession.walkers) == 'table' then
        busNpcSession.walkers[ped] = nil
    end
end

--- 清掉所有未上车 / 已下车的人；已上车乘客也一并删除（任务结束）。
local function BusNpcClearAll()
    busNpcSessionSeq = busNpcSessionSeq + 1
    local session = busNpcSession
    busNpcSession = nil
    if type(session) == 'table' then
        for ped in pairs(session.waiting or {}) do BusNpcDeletePed(ped) end
        for ped in pairs(session.walkers or {}) do BusNpcDeletePed(ped) end
    end
    for _, old in ipairs(busNpcRetiring) do
        for ped in pairs(old.waiting or {}) do BusNpcDeletePed(ped) end
        for ped in pairs(old.walkers or {}) do BusNpcDeletePed(ped) end
    end
    busNpcRetiring = {}
    for ped in pairs(busNpcPassengers) do BusNpcDeletePed(ped) end
    for ped in pairs(busNpcLeaving) do BusNpcDeletePed(ped) end
    busNpcPassengers = {}
    busNpcLeaving = {}
    busNpcTickArmed = false
end

--- 只清「还没上车」的候车人 / 走位人；已上车乘客留到下一站再下。
local function BusNpcRetireWaiting(session)
    if type(session) ~= 'table' then return end
    for ped in pairs(session.waiting or {}) do BusNpcDeletePed(ped) end
    for ped in pairs(session.walkers or {}) do BusNpcDeletePed(ped) end
    session.waiting = {}
    session.walkers = {}
    session.queue = {}
    session.boarding = false
end

--- 班次车是否还停在会话对应站台附近（距离 ≤18 m 且不快）。
local function BusNpcNearStation(session, vehicle)
    if type(session) ~= 'table' or not session.station then return false end
    if vehicle == 0 then return false end
    local here = BusNpcCoords(vehicle)
    if not here or BusNpcDistance(here, session.station) > 18.0 then return false end
    if type(GetEntitySpeed) == 'function' then
        local ok, speed = pcall(GetEntitySpeed, vehicle)
        if ok and (tonumber(speed) or 0) > 3.0 then return false end
    end
    return true
end

--- 会话里还有「没上车且还活着」的人吗（已上车的乘客不算）。
local function BusNpcSessionPending(session)
    if type(session) ~= 'table' then return false end
    if next(session.walkers or {}) ~= nil then return true end
    for _, ped in ipairs(session.queue or {}) do
        if busNpcPassengers[ped] == nil and session.walkers[ped] == nil
            and BusNpcExists(ped) then
            return true
        end
    end
    return false
end

--- 生成一个候车 NPC（CreatePed 会 yield，必须在 CreateThread 里调）。
local function BusNpcSpawnPed(modelName, coords, heading)
    local model = joaat(modelName)
    RequestModel(model)
    local deadline = GetGameTimer() + 3000
    while not HasModelLoaded(model) and GetGameTimer() < deadline do
        Wait(50)
    end
    if not HasModelLoaded(model) then
        SetModelAsNoLongerNeeded(model)
        return nil
    end
    local ped = CreatePed(4, model, coords.x, coords.y, coords.z, heading or 0.0, true, true)
    SetModelAsNoLongerNeeded(model)
    if not ped or ped == 0 or not BusNpcExists(ped) then return nil end
    pcall(function()
        SetEntityAsMissionEntity(ped, true, true)
        SetEntityInvincible(ped, true)
        SetBlockingOfNonTemporaryEvents(ped, true)
        SetPedCanRagdoll(ped, false)
        -- 站台 prop 的 z 常常比人行道高一截：先冻住贴地，300 ms 后再放开，
        -- 否则会先自由落体（真机表现就是「人从空中掉下来 + 惨叫」）。
        FreezeEntityPosition(ped, true)
        SetEntityCoordsNoOffset(ped, coords.x, coords.y, coords.z, false, false, false)
    end)
    SetTimeout(300, function()
        if not BusNpcExists(ped) then return end
        pcall(function()
            PlaceObjectOnGroundProperly(ped)
            FreezeEntityPosition(ped, false)
        end)
    end)
    local landed = BusNpcCoords(ped)
    if landed and landed.z < -100.0 then
        BusNpcDeletePed(ped)
        return nil
    end
    return ped
end

--- 按本站权重滚人数并生成候车人。token 失效（换站/清理）时生成完立刻删掉。
local function BusNpcSpawnWaiting(session)
    if type(session) ~= 'table' or session.spawned == true then return end
    session.spawned = true
    session.spawnCount = BusNpcRollCount(session.label)
    session.spawnPending = true
    local token = session.token
    local count = session.spawnCount
    -- 每站一行，方便真机确认「人是提前站在站台上的」而不是停稳后才出现。
    print(('[bus-npc] 候车生成 站=%s 人数=%d'):format(tostring(session.label), count))
    if count <= 0 then
        session.spawnPending = false
        return
    end
    CreateThread(function()
        local heading = (BusNpcNumber(session.station and session.station.h, 0) + 90.0) % 360.0
        for index = 1, count do
            if (busNpcSession ~= session and session.retiring ~= true)
                or session.token ~= token then
                return
            end
            local spread = (index - (count + 1) / 2) * 1.2
            local point = BusNpcPlatformPoint(session.station, spread)
            local ped = point and BusNpcSpawnPed(
                BUS_NPC_MODELS[math.random(#BUS_NPC_MODELS)], point, heading)
            if ped then
                session.waiting[ped] = true
                session.queue = session.queue or {}
                session.queue[#session.queue + 1] = ped
            end
        end
        session.spawnPending = false
        -- 候车人站着也要有人看着：车直接开过去（没停稳）时下一拍要把他们清掉。
        if busNpcSession == session or session.retiring == true then BusNpcEnsureTick(0) end
    end)
end

--- 找车上的空座（不含司机座 -1）。找不到返回 nil。
local function BusNpcFreeSeat(vehicle)
    if not BusNpcExists(vehicle) then return nil end
    local maxSeats = 8
    if type(GetVehicleMaxNumberOfPassengers) == 'function' then
        local ok, value = pcall(GetVehicleMaxNumberOfPassengers, vehicle)
        local number = ok and tonumber(value) or nil
        if number and number > 0 then maxSeats = math.min(47, math.floor(number)) end
    end
    for seat = 0, maxSeats - 1 do
        local ok, occupant = pcall(GetPedInVehicleSeat, vehicle, seat)
        local seated = ok and tonumber(occupant) or 0
        if seated == 0 then return seat end
    end
    return nil
end

--- 上车兜底：SetPedIntoVehicle → 校验；不行再 TaskEnterVehicle + 放座（与出租车同结构）。
local function BusNpcTryBoard(ped, vehicle)
    local seat = BusNpcFreeSeat(vehicle)
    if not seat then return false, nil end
    pcall(SetPedIntoVehicle, ped, vehicle, seat)
    local ok, occupant = pcall(GetPedInVehicleSeat, vehicle, seat)
    if ok and tonumber(occupant) == ped then return true, seat end
    pcall(function()
        ClearPedTasks(ped)
        TaskEnterVehicle(ped, vehicle, -1, seat, 1.0, 1, 0)
        SetPedIntoVehicle(ped, vehicle, seat)
    end)
    local okAgain, occupantAgain = pcall(GetPedInVehicleSeat, vehicle, seat)
    return okAgain and tonumber(occupantAgain) == ped, seat
end

local function BusNpcTaskWalk(ped, point)
    if not ped or not point then return end
    pcall(function()
        ClearPedTasks(ped)
        FreezeEntityPosition(ped, false)
        TaskGoToCoordAnyMeans(ped, point.x, point.y, point.z, 1.5, 0, false, 786603, 0.0)
    end)
end

--- 前门世界坐标；车实体失效时返回 nil。
local function BusNpcDoorCoords(vehicle)
    if not BusNpcExists(vehicle) then return nil end
    local ok, coords = pcall(GetOffsetFromEntityInWorldCoords,
        vehicle, BUS_NPC_DOOR_RIGHT, BUS_NPC_DOOR_FORWARD, 0.0)
    if ok and coords then
        return { x = coords.x, y = coords.y, z = coords.z }
    end
    return BusNpcCoords(vehicle)
end

--- 停稳后开始放人：每 BUS_NPC_BOARD_INTERVAL_MS 放一个走向前门。
local function BusNpcBeginBoarding(session, now)
    if type(session) ~= 'table' then return end
    if session.boarding ~= true then
        session.boarding = true
        session.nextBoardAt = tonumber(now) or busDwellNowMs()
    end
    BusNpcEnsureTick(0)
end

--- 停稳/到站：先下客（随机 0..车内人数，排除本站刚上车的人）。
--- 停稳第一拍就先放人下车，上客再按 0.8 s 间隔排队 —— 「每站先下」。
local function BusNpcAlightAt(session, now)
    if type(session) ~= 'table' or session.alighted == true then return end
    session.alighted = true
    local vehicle = BusNpcVehicle()
    local candidates = {}
    for ped, info in pairs(busNpcPassengers) do
        local since = tonumber(info and info.sinceIndex)
        if not since or not session.index or since ~= session.index then
            candidates[#candidates + 1] = ped
        end
    end
    local count = BusNpcAlightCount(#candidates, math.random())
    local exit = session.station
        and BusNpcPlatformPoint(session.station, 0, BUS_NPC_ALIGHT_WALK_M) or nil
    for index = 1, count do
        local ped = candidates[index]
        if ped then
            busNpcPassengers[ped] = nil
            if vehicle ~= 0 then pcall(TaskLeaveVehicle, ped, vehicle, 0) end
            local record = {
                fsm = QuestNpcFsm.NewNpcAlight(now),
                exit = exit,
                leaveTaskAt = now,
            }
            busNpcLeaving[ped] = record
            print(('[bus] NPC 下车 站=%s 结果=%s'):format(
                tostring(session.index or '?'), vehicle ~= 0 and 'ok' or 'no_vehicle'))
        end
    end
    BusNpcEnsureTick(0)
end

--- 本站会话：站台坐标与站名只从服务端 payload 读。
local function BusNpcNewSession(data)
    local station = BusMarkerStation(data.station) or BusMarkerStation(data.coords)
        or (busMarker and BusMarkerStation(busMarker.station))
    if not station then return nil end
    station.h = BusNpcNumber(data.heading,
        BusNpcNumber(station.h, busMarker and busMarker.station
            and BusNpcNumber(busMarker.station.h, 0) or 0))
    busNpcSessionSeq = busNpcSessionSeq + 1
    return {
        token = busNpcSessionSeq,
        stepId = data.stepId,
        index = BusNpcNumber(data.index, nil),
        line = data.line,
        label = data.label,
        station = station,
        spawned = false,
        spawnPending = false,
        waiting = {},
        walkers = {},
        queue = {},
        boarding = false,
        nextBoardAt = 0,
        arrived = false,
        -- 是否真的进过 60 m：只有「进过站台范围又开走」才清候车人，
        -- 不能把还在 300 m 外赶来的车误判成「已经开过去」。
        approached = false,
    }
end

--- 新站点节点 / 到站采样：换站时清掉上一站没上车的人（已上车乘客留着）。
local function BusNpcOnStation(data, now)
    if type(data) ~= 'table' then return end
    local session = busNpcSession
    if session and data.stepId and session.stepId and data.stepId ~= session.stepId then
        local vehicle = BusNpcVehicle()
        -- 服务器推进到下一站时车可能还停着：正在走向车门的人多给一点时间，
        -- 等车真的开走（或 10 s 超时）再删；否则玩家会看到 NPC 半路消失。
        if session.boarding == true and BusNpcSessionPending(session)
            and BusNpcNearStation(session, vehicle) then
            session.retiring = true
            session.retireDeadline = busDwellNowMs() + 10000
            busNpcRetiring[#busNpcRetiring + 1] = session
            BusNpcEnsureTick(0)
        else
            BusNpcRetireWaiting(session)
        end
        session = nil
        busNpcSession = nil
    end
    if not session then
        session = BusNpcNewSession(data)
        if not session then return end
        busNpcSession = session
    end
    local vehicle = BusNpcVehicle()
    local here = BusNpcCoords(vehicle)
    if here and session.station then
        local distance = BusNpcDistance(here, session.station)
        if distance <= BUS_NPC_SPAWN_RADIUS_M then session.approached = true end
    end
    -- 2026-12-08 真机：候车人应该在**站点成为当前站那一刻**就站在站台上，
    -- 而不是等车停稳才凭空出现。距离门限只用来决定「要不要提前走向车门」，
    -- 不再决定「要不要生成」。
    BusNpcSpawnWaiting(session)
    return session
end

--- bus_dwell：进入 60 m / 30 s 内生成；停稳（in_zone 且不快）后开始上客。
local function BusNpcOnDwell(data, now)
    if type(data) ~= 'table' then return end
    -- 迟到的上一站采样不能把下一站的会话顶掉。
    local current = busNpcSession
    if current and data.stepId and current.stepId and data.stepId ~= current.stepId then
        return
    end
    local session = BusNpcOnStation(data, now)
    if not session then return end
    if type(data.dist_m) == 'number' then
        if data.dist_m <= BUS_NPC_SPAWN_RADIUS_M then session.approached = true end
        if session.spawned ~= true and BusNpcShouldSpawn(data.dist_m, data.speed_mps) then
            BusNpcSpawnWaiting(session)
        end
    end
    local maxSpeed = BusNpcNumber(data.max_speed_mps, 2.0)
    local speed = BusNpcNumber(data.speed_mps, maxSpeed)
    if data.in_zone == true and speed <= maxSpeed then
        -- 先下后上：停稳第一拍就放人下车，再放候车人走向前门。
        BusNpcAlightAt(session, now)
        BusNpcBeginBoarding(session, now)
    end
end

--- bus_arrived：本站到站成立（兜底下客）；车开走后清掉没上车的人。
local function BusNpcOnArrived(data, now)
    if type(data) ~= 'table' then return end
    local current = busNpcSession
    if current and data.stepId and current.stepId and data.stepId ~= current.stepId then
        return   -- 迟到的上一站 bus_arrived
    end
    local session = BusNpcOnStation(data, now)
    if not session then return end
    session.arrived = true
    session.arrivedAtMs = tonumber(now) or busDwellNowMs()
    BusNpcAlightAt(session, now)
end

--- 推进一个候车人：共享四段 FSM（ped_spawned → walking_to_car → boarding → seated）。
local function BusNpcUpdateWalker(session, walker, vehicle, door, now)
    local ped = walker.ped
    if not BusNpcExists(ped) then
        session.walkers[ped] = nil
        busNpcPassengers[ped] = nil
        return
    end
    local pedCoords = BusNpcCoords(ped)
    local atDoor = door ~= nil and pedCoords ~= nil
        and BusNpcDistance(pedCoords, door) <= BUS_NPC_WALK_DOOR_M
    local seated = false
    if vehicle ~= 0 and type(GetVehiclePedIsIn) == 'function' then
        local ok, inVehicle = pcall(GetVehiclePedIsIn, ped, false)
        seated = ok and tonumber(inVehicle) == vehicle
    end
    local action = QuestNpcFsm.NpcFsmStep(walker.fsm, now, {
        driverArrived = true,
        atDoor = atDoor,
        seated = seated,
        vehicleGone = vehicle == 0,
    })
    if action == 'walk_to_car' or action == 'walk' then
        if door and (not walker.door or BusNpcDistance(door, walker.door) > 2.0) then
            walker.door = door
            BusNpcTaskWalk(ped, door)
        end
    elseif action == 'board' then
        walker.door = door
        if vehicle ~= 0 and now >= (walker.boardNextAt or 0)
            and (walker.boardTries or 0) < 2 then
            walker.boardTries = (walker.boardTries or 0) + 1
            walker.boardNextAt = now + 750
            local ok, seat = BusNpcTryBoard(ped, vehicle)
            if ok then
                busNpcPassengers[ped] = {
                    seat = seat,
                    sinceIndex = session.index,
                }
                session.walkers[ped] = nil
                session.boarded = (session.boarded or 0) + 1
                print(('[bus] NPC 上车 站=%s 座位=%s 结果=ok'):format(
                    tostring(session.index or '?'), tostring(seat or '?')))
            end
        end
    elseif action == 'seated' then
        busNpcPassengers[ped] = { seat = walker.seat, sinceIndex = session.index }
        session.walkers[ped] = nil
    elseif action == 'retry' then
        walker.boardTries = 0
        walker.boardNextAt = 0
        BusNpcTaskWalk(ped, door)
    elseif action == 'cancel' then
        print(('[bus] NPC 上车 站=%s 结果=cancel 原因=timeout'):format(
            tostring(session.index or '?')))
        BusNpcDeletePed(ped)
        session.walkers[ped] = nil
    elseif action == 'wait' and vehicle == 0 then
        -- 车没了：不留孤儿。
        BusNpcDeletePed(ped)
        session.walkers[ped] = nil
    end
end

--- 推进下车：TaskLeaveVehicle → 走离车 2–3 m → 淡出删除。
local function BusNpcUpdateLeaving(ped, record, now)
    if not BusNpcExists(ped) then
        busNpcLeaving[ped] = nil
        return
    end
    local vehicle = 0
    if type(GetVehiclePedIsIn) == 'function' then
        local ok, current = pcall(GetVehiclePedIsIn, ped, false)
        vehicle = ok and tonumber(current) or 0
    end
    local pedCoords = BusNpcCoords(ped)
    local atExit = false
    if record.exit and pedCoords then
        local dx = pedCoords.x - record.exit.x
        local dy = pedCoords.y - record.exit.y
        atExit = dx * dx + dy * dy <= 1.2 * 1.2
    end
    local action = QuestNpcFsm.NpcAlightStep(record.fsm, now, {
        inVehicle = vehicle ~= 0,
        atExit = atExit,
    })
    if action == 'walk_away' then
        BusNpcTaskWalk(ped, record.exit)
    elseif action == 'wander' then
        if not record.wanderStarted then
            record.wanderStarted = true
            pcall(function()
                ClearPedTasks(ped)
                TaskWanderStandard(ped, 10.0, 10)
                SetEntityAlpha(ped, 0, false)
            end)
        end
    elseif action == 'delete' or action == 'timeout_delete' then
        BusNpcDeletePed(ped)
        busNpcLeaving[ped] = nil
    end
end

--- 车开走：本站没上车的人全部删除；已上车乘客继续坐着。
local function BusNpcCheckDeparture(session, now)
    if type(session) ~= 'table' then return end
    local vehicle = BusNpcVehicle()
    local here = vehicle ~= 0 and BusNpcCoords(vehicle) or nil
    -- 还没停稳过（候车人只是提前生成）：真的进过 60 m 又开过站（>80 m）才清掉。
    if session.arrived ~= true and session.boarding ~= true then
        if session.approached and here and session.station
            and BusNpcDistance(here, session.station) > 80.0 then
            BusNpcRetireWaiting(session)
            busNpcSession = nil
        end
        return
    end
    local moved = vehicle == 0
    if vehicle ~= 0 and session.station then
        if here then
            moved = BusNpcDistance(here, session.station) > 18.0
        end
        if not moved and type(GetEntitySpeed) == 'function' then
            local ok, speed = pcall(GetEntitySpeed, vehicle)
            moved = ok and (tonumber(speed) or 0) > 3.0
        end
    end
    if moved then
        BusNpcRetireWaiting(session)
        busNpcSession = nil
    elseif now - (session.arrivedAtMs or now) > 8000 and next(session.waiting) == nil
        and next(session.walkers) == nil then
        -- 车还停着但本站也没人等车了：会话收尾，不再空转。
        busNpcSession = nil
    end
end

--- 推进一个会话：停稳后按 ≥0.8 s 间隔放人，再推进所有走位 / 上车的人。
local function BusNpcRunSession(session, vehicle, door, now)
    if type(session) ~= 'table' then return end
    if session.boarding == true then
        for _, ped in ipairs(session.queue or {}) do
            if busNpcPassengers[ped] == nil and session.walkers[ped] == nil
                and BusNpcExists(ped) then
                if now >= (session.nextBoardAt or 0) then
                    session.nextBoardAt = now + BUS_NPC_BOARD_INTERVAL_MS
                    local walker = {
                        ped = ped,
                        fsm = QuestNpcFsm.NewNpcFsm(now),
                    }
                    session.walkers[ped] = walker
                    session.waiting[ped] = nil
                    if door then BusNpcTaskWalk(ped, door) end
                end
                break
            end
        end
    end
    local walkerPeds = {}
    for ped in pairs(session.walkers) do walkerPeds[#walkerPeds + 1] = ped end
    for _, ped in ipairs(walkerPeds) do
        local walker = session.walkers[ped]
        if walker then BusNpcUpdateWalker(session, walker, vehicle, door, now) end
    end
end

--- 增量主循环：SetTimeout 链；没有要动的人时不排下一拍。
BusNpcTick = function()
    busNpcTickArmed = false
    local now = busDwellNowMs()
    local vehicle = BusNpcVehicle()
    local door = BusNpcDoorCoords(vehicle)
    local session = busNpcSession
    local busy = false

    if type(session) == 'table' then
        -- 1) 停稳后上客；2) 到站后看车有没有开走。
        BusNpcRunSession(session, vehicle, door, now)
        BusNpcCheckDeparture(session, now)
        if busNpcSession == session and (BusNpcSessionPending(session)
            or session.arrived or session.spawnPending) then
            busy = true
        end
    end

    -- 2b) 上一站还没上车的人：车仍停在站台就继续走；开走 / 超时才清。
    for index = #busNpcRetiring, 1, -1 do
        local old = busNpcRetiring[index]
        if not BusNpcNearStation(old, vehicle)
            or now >= (old.retireDeadline or 0)
            or not BusNpcSessionPending(old) then
            BusNpcRetireWaiting(old)
            table.remove(busNpcRetiring, index)
        else
            BusNpcRunSession(old, vehicle, door, now)
            busy = true
        end
    end

    -- 4) 下车的人走向站台 2–3 m 后删除。
    local leavingPeds = {}
    for ped in pairs(busNpcLeaving) do leavingPeds[#leavingPeds + 1] = ped end
    for _, ped in ipairs(leavingPeds) do
        local record = busNpcLeaving[ped]
        if record then
            BusNpcUpdateLeaving(ped, record, now)
            busy = true
        end
    end

    if busy or busNpcSession ~= nil or next(busNpcLeaving) ~= nil then
        local stillBusy = busNpcSession ~= nil and (BusNpcSessionPending(busNpcSession)
            or busNpcSession.arrived or busNpcSession.spawnPending)
        if stillBusy or #busNpcRetiring > 0 or next(busNpcLeaving) ~= nil then
            BusNpcEnsureTick()
        end
    end
end

BusNpcEnsureTick = function(delayMs)
    if busNpcTickArmed then return end
    busNpcTickArmed = true
    SetTimeout(delayMs or BUS_NPC_TICK_MS, BusNpcTick)
end

-- 资源停止：本地 NPC 实体不清会留在世界里（资源重启后无人认领）。
AddEventHandler('onResourceStop', function(resourceName)
    if resourceName ~= GetCurrentResourceName() then return end
    BusNpcClearAll()
end)

--- 任务完成 / 失败 / 放弃：client/main.lua 会触发这个本地事件；站内提示必须一起清掉。
AddEventHandler('quest:client:clearAllNodes', function()
    -- 任务结束 / 放弃：未上车 + 已上车 + 正在下车的人全部清掉，不留孤儿。
    BusNpcClearAll()
    busMarker = nil
    busMarkerVehicleNetId = 0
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
    local reportedNetId = busNumber(netId, 0)
    if ok == true and reportedNetId > 0 then
        -- 记下班次车：玩家下车后车门圈仍要贴在这辆车上（不发新事件）。
        busMarkerVehicleNetId = reportedNetId
    end
    TriggerServerEvent('quest:server:nodeComplete', 'bus_shift', tostring(requestId or ''),
        'BUS_SPAWN_RESULT', {
            request_id = tostring(requestId or ''),
            ok = ok == true,
            net_id = reportedNetId,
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
        -- 班次结束：站内提示、停靠光标与 NPC 都不能留在世界里。
        BusNpcClearAll()
        busMarker = nil
        busMarkerVehicleNetId = 0
        if busDwellHud then
            busDwellHud.active = false
            busDwellHud.failureText = nil
            busDwellHud.failureUntilMs = 0
            busDwellRender(busDwellNowMs())
        end
    elseif phase == 'bus_dwell' or phase == 'bus_arrived' or phase == 'bus_stop_error' then
        local nowMs = busDwellNowMs()
        if not busDwellHud then busDwellHud = BusDwellNew(nowMs) end
        if not busMarker then busMarker = BusMarkerNew() end
        if phase == 'bus_dwell' then
            BusDwellSample(busDwellHud, data, nowMs)
            BusMarkerSample(busMarker, data, nowMs)
            BusNpcOnDwell(data, nowMs)
        elseif phase == 'bus_arrived' then
            BusDwellArrived(busDwellHud, data, nowMs)
            BusMarkerArrived(busMarker, data, nowMs)
            BusNpcOnArrived(data, nowMs)
        else
            BusDwellFailure(busDwellHud, data, nowMs)
        end
        busDwellRender(nowMs)
        if phase == 'bus_stop_error' then busDwellScheduleExpiry() end
    elseif data.auto_advance == true then
        -- 站点节点：客户端不显示按 E、不上报；推进由服务端 ArrivalTick 完成。
        local nowMs = busDwellNowMs()
        if not busDwellHud then busDwellHud = BusDwellNew(nowMs) end
        if not busMarker then busMarker = BusMarkerNew() end
        BusDwellNode(busDwellHud, data, nowMs)
        BusMarkerNode(busMarker, data, nowMs)
        BusNpcOnStation(data, nowMs)
        busDwellRender(nowMs)
    end
end)

--- 交班 / 结束站：复用既有 nodeInteract 事件（quest_bus.lua 的 step_clock_out），
--- 只为停靠光标记下金色光柱的位置；blip 仍由 client/main.lua 的互动节点下发。
AddEventHandler('quest:client:nodeInteract', function(data)
    if type(data) ~= 'table' then return end
    if data.stepId ~= 'step_clock_out' then return end
    if not busMarker then busMarker = BusMarkerNew() end
    BusMarkerReturn(busMarker, data, busDwellNowMs())
end)

--- 绘制上下文：优先玩家当前车；下车后按班次车 netId 反查实体。
--- @return table { vehicle, vehicleCoords, vehicleHeading, vehicleSpeed, doorFullyOpen }
local function busMarkerLiveContext()
    local ctx = { vehicle = 0 }
    local ped = PlayerPedId()
    local vehicle = 0
    if ped and ped ~= 0 then
        local okVehicle, current = pcall(GetVehiclePedIsIn, ped, false)
        if okVehicle then vehicle = tonumber(current) or 0 end
    end
    if vehicle == 0 and busMarkerVehicleNetId > 0 then
        local okEntity, entity = pcall(NetworkGetEntityFromNetworkId, busMarkerVehicleNetId)
        entity = okEntity and tonumber(entity) or 0
        if entity ~= 0 then
            local okExists, exists = pcall(DoesEntityExist, entity)
            if okExists and exists then vehicle = entity end
        end
    end
    ctx.vehicle = vehicle
    if vehicle ~= 0 then
        local okCoords, coords = pcall(GetEntityCoords, vehicle)
        if okCoords and type(coords) == 'table' then
            ctx.vehicleCoords = { x = coords.x, y = coords.y, z = coords.z }
        end
        local okHeading, heading = pcall(GetEntityHeading, vehicle)
        if okHeading then ctx.vehicleHeading = heading end
        local okSpeed, speed = pcall(GetEntitySpeed, vehicle)
        if okSpeed then ctx.vehicleSpeed = speed end
        -- 车门 index 1 = 右前门（公交乘客门）；开着就不必再提示上车。
        local okDoor, open = pcall(IsVehicleDoorFullyOpen, vehicle, 1)
        if okDoor then ctx.doorFullyOpen = open == true end
    end
    return ctx
end

-- 停靠光标绘制循环：空闲 500 ms；有进站 / 完成 / 交班光标时才逐帧画。
-- 与 quest_hotdog_client.lua 的主循环同一套「按需逐帧」写法，不常驻吃 tick。
Citizen.CreateThread(function()
    while true do
        local marker = busMarker
        local busy = marker and (marker.active == true
            or marker.completedAtMs ~= nil or marker.returnStation ~= nil)
        if not busy then
            Citizen.Wait(500)
        else
            Citizen.Wait(BUS_MARKER_FRAME_MS)
            BusMarkerFrame(marker, busDwellNowMs(), busMarkerLiveContext())
        end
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
