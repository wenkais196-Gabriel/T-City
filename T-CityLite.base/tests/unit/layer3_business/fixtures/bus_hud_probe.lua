-- bus_hud_probe.lua — 公交停靠引导光标（issue #572）客户端探针。
--
-- 真加载 client/quest_bus_client.lua 的 [bus-marker-hud] 块（不复制实现），
-- 用手写 DrawMarker / PlaySoundFrontend 桩捕获原生调用，验证五个状态：
--   1. 远距离 → 只有 type 1 绿色光柱；
--   2. 圈内 dwell=1.5 s → type 23 外圈 + 内盘，内盘 scale = 1 + 9 × 0.5；
--   3. 停稳满 3 s → type 25 绿环 + CHECKPOINT_PERFECT 音效只响一次；
--   4. 圈内 3 m/s → type 25 红色细环（0.4 s 闪）；
--   5. 停稳且车门未开 → type 6 竖圈在右前门偏移处，不在车中心；
--      车门已开则不画。另验证交班站的金色光柱。
--
-- 用法: lua5.4 bus_hud_probe.lua <custom-quest 资源目录>

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local RES = assert(arg[1], '用法: lua5.4 bus_hud_probe.lua <custom-quest资源目录>')

local results = {}
local function check(name, ok, detail) lib.check(results, name, ok, detail) end

local function near(actual, expected, tolerance)
    local value = tonumber(actual)
    if not value then return false end
    return math.abs(value - expected) <= (tolerance or 0.001)
end

-- ---------------------------------------------------------------------------
-- 原生桩：所有 DrawMarker 参数原样入表，索引与 Lua 可变参数一致。
-- ---------------------------------------------------------------------------
local drawCalls = {}
local soundCalls = {}

local captured = lib.stub({
    DrawMarker = function(...)
        drawCalls[#drawCalls + 1] = { ... }
    end,
    PlaySoundFrontend = function(...)
        soundCalls[#soundCalls + 1] = { ... }
    end,
})

local function resetCalls()
    drawCalls = {}
    soundCalls = {}
end

local source = lib.load_source(RES .. '/client/quest_bus_client.lua')
local M = lib.load_block(source, 'bus-marker-hud', {
    'BusMarkerNew', 'BusMarkerNode', 'BusMarkerSample', 'BusMarkerArrived',
    'BusMarkerReturn', 'BusMarkerDoorCoords', 'BusMarkerFrame',
})

local STATION = { x = 100.0, y = 200.0, z = 30.0, h = 90.0 }

local function newMarker()
    local marker = M.BusMarkerNew()
    M.BusMarkerNode(marker, {
        questId = 'bus_v1_city', stepId = 'step_stop_01',
        coords = STATION, radius = 10.0, dwell_sec = 3.0,
        validator_data = {
            index = 1, index_total = 10, dwell_sec = 3.0,
            radius = 10.0, max_speed_mps = 2.0, heading = STATION.h,
        },
    }, 0)
    return marker
end

-- ---------------------------------------------------------------------------
-- 1. 远距离：只有 type 1 光柱（绿色、6×6×1.5、z+0.05、bob、非面向相机、rotationOrder=2）
-- ---------------------------------------------------------------------------
local marker = newMarker()
M.BusMarkerSample(marker, {
    stepId = 'step_stop_01', dwell_s = 0, dwell_sec = 3.0,
    in_zone = false, dist_m = 25.0, speed_mps = 8.0,
    station = STATION,
}, 100)
resetCalls()
M.BusMarkerFrame(marker, 100, {})
local pillar = drawCalls[1]
check('HUD_APPROACH_ONLY_PILLAR',
    #drawCalls == 1 and pillar ~= nil and pillar[1] == 1
        and near(pillar[2], STATION.x) and near(pillar[3], STATION.y)
        and near(pillar[4], STATION.z + 0.05)
        and near(pillar[11], 6.0) and near(pillar[12], 6.0) and near(pillar[13], 1.5)
        and near(pillar[14], 46) and near(pillar[15], 204) and near(pillar[16], 113)
        and near(pillar[17], 90)
        and pillar[18] == true and pillar[19] == false and near(pillar[20], 2),
    ('calls=%d type=%s scale=%sx%sx%s rgba=%s,%s,%s,%s z=%.3f'):format(
        #drawCalls, pillar and tostring(pillar[1]) or 'nil',
        pillar and tostring(pillar[11]) or '?', pillar and tostring(pillar[12]) or '?',
        pillar and tostring(pillar[13]) or '?',
        pillar and tostring(pillar[14]) or '?', pillar and tostring(pillar[15]) or '?',
        pillar and tostring(pillar[16]) or '?', pillar and tostring(pillar[17]) or '?',
        pillar and tonumber(pillar[4]) or -1))

-- ---------------------------------------------------------------------------
-- 2. 圈内 dwell=1.5 s：外圈 23 (10×10, 白 40) + 内盘 23 (1+9×0.5=5.5, 绿 110)
-- ---------------------------------------------------------------------------
marker = newMarker()
M.BusMarkerSample(marker, {
    stepId = 'step_stop_01', dwell_s = 1.5, dwell_sec = 3.0,
    in_zone = true, dist_m = 5.0, speed_mps = 0.5,
    station = STATION,
}, 1000)
resetCalls()
M.BusMarkerFrame(marker, 1000, {})
local outer, inner = drawCalls[1], drawCalls[2]
check('HUD_DWELL_OUTER_AND_GROWING_INNER',
    #drawCalls == 2
        and outer ~= nil and outer[1] == 23
        and near(outer[11], 10.0) and near(outer[12], 10.0) and near(outer[13], 1.0)
        and near(outer[14], 255) and near(outer[15], 255) and near(outer[16], 255)
        and near(outer[17], 40)
        and inner ~= nil and inner[1] == 23
        and near(inner[11], 1 + 9 * 0.5) and near(inner[12], 1 + 9 * 0.5)
        and near(inner[13], 1.0)
        and near(inner[14], 46) and near(inner[15], 204) and near(inner[16], 113)
        and near(inner[17], 110)
        and near(inner[4], STATION.z + 0.02),
    ('calls=%d outer=%s scale=%s inner=%s scale=%s,%s alpha=%s'):format(
        #drawCalls,
        outer and tostring(outer[1]) or 'nil', outer and tostring(outer[11]) or '?',
        inner and tostring(inner[1]) or 'nil',
        inner and tostring(inner[11]) or '?', inner and tostring(inner[12]) or '?',
        inner and tostring(inner[17]) or '?'))

-- ---------------------------------------------------------------------------
-- 3. 停稳满 3 s：type 25 亮绿 + 音效恰好一次（再画一帧也不重复响）
-- ---------------------------------------------------------------------------
marker = newMarker()
M.BusMarkerSample(marker, {
    stepId = 'step_stop_01', dwell_s = 3.0, dwell_sec = 3.0,
    in_zone = true, dist_m = 2.0, speed_mps = 0.0,
    station = STATION,
}, 2500)
resetCalls()
M.BusMarkerArrived(marker, {
    stepId = 'step_stop_01', station = STATION, dwell_s = 3.0,
}, 3000)
M.BusMarkerFrame(marker, 3000, {})
local completeRing = drawCalls[1]
local soundCount = #soundCalls
M.BusMarkerFrame(marker, 3100, {})
check('HUD_DWELL_COMPLETE_FLASH_AND_SOUND_ONCE',
    #drawCalls >= 1 and completeRing ~= nil and completeRing[1] == 25
        and near(completeRing[14], 126) and near(completeRing[15], 231)
        and near(completeRing[16], 135)
        and soundCount == 1 and #soundCalls == 1
        and soundCalls[1][1] == -1
        and soundCalls[1][2] == 'CHECKPOINT_PERFECT'
        and soundCalls[1][3] == 'HUD_MINI_GAME_SOUNDSET'
        and soundCalls[1][4] == true,
    ('calls=%d ring=%s rgba=%s,%s,%s sounds=%d'):format(
        #drawCalls, completeRing and tostring(completeRing[1]) or 'nil',
        completeRing and tostring(completeRing[14]) or '?',
        completeRing and tostring(completeRing[15]) or '?',
        completeRing and tostring(completeRing[16]) or '?', #soundCalls))

-- ---------------------------------------------------------------------------
-- 4. 圈内车速 3 m/s：type 25 红色细环，alpha 每 0.4 s 在 200 / 40 之间闪
-- ---------------------------------------------------------------------------
marker = newMarker()
M.BusMarkerSample(marker, {
    stepId = 'step_stop_01', dwell_s = 0.4, dwell_sec = 3.0,
    in_zone = true, dist_m = 6.0, speed_mps = 3.0,
    station = STATION,
}, 500)
resetCalls()
M.BusMarkerFrame(marker, 0, {})
local fastRing = drawCalls[1]
M.BusMarkerFrame(marker, 400, {})
local fastRingNext = drawCalls[2]
check('HUD_TOO_FAST_RED_RING',
    #drawCalls == 2
        and fastRing ~= nil and fastRing[1] == 25
        and near(fastRing[14], 224) and near(fastRing[15], 49) and near(fastRing[16], 49)
        and near(fastRing[17], 200)
        and fastRingNext ~= nil and fastRingNext[1] == 25
        and near(fastRingNext[17], 40),
    ('calls=%d type=%s rgba=%s,%s,%s alpha=%s/%s'):format(
        #drawCalls, fastRing and tostring(fastRing[1]) or 'nil',
        fastRing and tostring(fastRing[14]) or '?',
        fastRing and tostring(fastRing[15]) or '?',
        fastRing and tostring(fastRing[16]) or '?',
        fastRing and tostring(fastRing[17]) or '?',
        fastRingNext and tostring(fastRingNext[17]) or '?'))

-- ---------------------------------------------------------------------------
-- 5. 停稳后车门圈：type 6 在右前门偏移处（heading=0 → 右=+x、前=+y），不是车中心
-- ---------------------------------------------------------------------------
marker = newMarker()
M.BusMarkerSample(marker, {
    stepId = 'step_stop_01', dwell_s = 3.0, dwell_sec = 3.0,
    in_zone = true, dist_m = 1.0, speed_mps = 0.0,
    station = STATION,
}, 1000)
M.BusMarkerArrived(marker, { stepId = 'step_stop_01', station = STATION }, 1000)
local ctx = {
    vehicle = 77,
    vehicleCoords = { x = STATION.x, y = STATION.y, z = STATION.z },
    vehicleHeading = 0.0,
    vehicleSpeed = 0.0,
    doorFullyOpen = false,
}
resetCalls()
M.BusMarkerFrame(marker, 3000, ctx)   -- 1.5 s 闪光已结束 → 进入车门提示
local door = drawCalls[1]
local doorDist
if door then
    doorDist = math.sqrt((tonumber(door[2]) - STATION.x) ^ 2
        + (tonumber(door[3]) - STATION.y) ^ 2)
end
check('HUD_DOOR_RING_AT_DOOR_OFFSET',
    #drawCalls == 1 and door ~= nil and door[1] == 6
        and tonumber(door[2]) ~= nil and tonumber(door[3]) ~= nil
        -- heading=0 时右前门必须落在车身右前象限：x 更大、y 更大，离车心 1–6 m。
        and (tonumber(door[2]) > STATION.x + 0.2)
        and (tonumber(door[3]) > STATION.y + 0.2)
        and doorDist ~= nil and doorDist >= 1.0 and doorDist <= 6.0
        and near(door[4], STATION.z)
        and near(door[11], 1.2) and near(door[12], 1.2) and near(door[13], 1.0)
        and near(door[14], 255) and near(door[15], 255) and near(door[16], 255)
        and near(door[17], 120),
    ('calls=%d type=%s door=(%s,%s) dist=%s'):format(
        #drawCalls, door and tostring(door[1]) or 'nil',
        door and tostring(door[2]) or '?', door and tostring(door[3]) or '?',
        doorDist and ('%.2f'):format(doorDist) or 'nil'))

resetCalls()
ctx.doorFullyOpen = true
M.BusMarkerFrame(marker, 3000, ctx)
check('HUD_DOOR_RING_HIDDEN_WHEN_OPEN', #drawCalls == 0,
    ('calls=%d'):format(#drawCalls))

-- ---------------------------------------------------------------------------
-- 6. 交班 / 结束站：金色 type 1 光柱（nodeInteract 的 step_clock_out）
-- ---------------------------------------------------------------------------
marker = M.BusMarkerNew()
M.BusMarkerReturn(marker, {
    questId = 'bus_v1_city', stepId = 'step_clock_out',
    coords = { x = 465.98, y = -632.11, z = 28.5, h = 290.8 },
}, 1000)
resetCalls()
M.BusMarkerFrame(marker, 1000, {})
local gold = drawCalls[1]
check('HUD_RETURN_STATION_GOLD_PILLAR',
    #drawCalls == 1 and gold ~= nil and gold[1] == 1
        and near(gold[2], 465.98) and near(gold[3], -632.11)
        and near(gold[4], 28.5 + 0.05)
        and near(gold[14], 255) and near(gold[15], 190) and near(gold[16], 60)
        and near(gold[17], 90)
        and gold[18] == true and gold[19] == false and near(gold[20], 2),
    ('calls=%d type=%s rgba=%s,%s,%s'):format(
        #drawCalls, gold and tostring(gold[1]) or 'nil',
        gold and tostring(gold[14]) or '?', gold and tostring(gold[15]) or '?',
        gold and tostring(gold[16]) or '?'))

-- ---------------------------------------------------------------------------
-- 7. 没有当前站 / 完成态 / 交班站时不画（避免常驻残留）
-- ---------------------------------------------------------------------------
marker = M.BusMarkerNew()
resetCalls()
M.BusMarkerFrame(marker, 1000, {})
check('HUD_IDLE_DRAWS_NOTHING', #drawCalls == 0, ('calls=%d'):format(#drawCalls))

captured.restore()
lib.emit(results)
