-- taxi_cab_bay_probe.lua — 真加载 client/quest_taxi_client.lua 的 `[taxi-cab-bay]` 标记块。
--
-- 判据（出租车固定车位）：
--   1. 按车位表顺序挑第一个空的；GetClosestVehicle != 0 视为占用；
--   2. IsPointClearOfEntity 返回 false/0 时也算占用；
--   3. 全占满 → (nil, 'no_clear_bay')；没有可用车位 → (nil, 'no_cab_spawns')；
--   4. 返回的选中车位带朝向 h，CreateVehicle 直接用。
--
-- 骨架统一走 probe_lib.lua（#515）；这里只放断言，不复制被测实现。
-- 用法：lua5.4 taxi_cab_bay_probe.lua <custom-quest 资源目录>

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local RES = arg[1] or error('用法: lua5.4 taxi_cab_bay_probe.lua <custom-quest资源目录>')
local clientSource = lib.load_source(RES .. '/client/quest_taxi_client.lua')
local fns = lib.load_block(clientSource, 'taxi-cab-bay', { 'pickClearCabBay' })

local results = {}

--- 与 config/quests/taxi_shift.lua 同形的三个车位（探针只造输入，不复制实现）。
local BAYS = {
    { x = 899.0837, y = -180.4414, z = 73.4115, h = 238.7553 },
    { x = 895.6, y = -176.2, z = 73.4, h = 238.0 },
    { x = 903.0, y = -184.6, z = 73.4, h = 238.0 },
}

local occupied = {}       -- [x] = true：GetClosestVehicle 在前 3 m 内有车
local pointBlocked = {}   -- [x] = true：IsPointClearOfEntity 不挡

_G.GetClosestVehicle = function(x, _y, _z, _radius, _p4, _p5)
    return occupied[x] and 777 or 0
end
_G.IsPointClearOfEntity = function(x, _y, _z)
    return pointBlocked[x] ~= true
end

local function reset()
    occupied = {}
    pointBlocked = {}
end

local function check(name, ok, detail) lib.check(results, name, ok, detail) end

--- 断言选中了第 expected 个车位、且朝向透传。
local function selected(index, bay, expected)
    return index == expected and type(bay) == 'table'
        and bay.h == BAYS[expected].h and bay.x == BAYS[expected].x
end

-- 1. 没有车位配置：不能假装生成了，必须给出可读原因。
local noIndex, noReason = fns.pickClearCabBay(nil)
check('CAB_BAY_NO_CONFIG_REASON', noIndex == nil and noReason == 'no_cab_spawns',
    ('index=%s reason=%s'):format(tostring(noIndex), tostring(noReason)))

-- 2. 三个车位都空 → 选第 1 个，朝向原样返回。
reset()
local firstIndex, firstBay = fns.pickClearCabBay(BAYS)
check('CAB_BAY_FIRST_CLEAR', selected(firstIndex, firstBay, 1),
    ('index=%s h=%s'):format(tostring(firstIndex),
        tostring(type(firstBay) == 'table' and firstBay.h or firstBay)))

-- 3. 第 1 个被占 → 选第 2 个（不是随机，也不是沿用被占车位）。
reset()
occupied[BAYS[1].x] = true
local secondIndex, secondBay = fns.pickClearCabBay(BAYS)
check('CAB_BAY_SKIPS_OCCUPIED', selected(secondIndex, secondBay, 2),
    ('index=%s expected=2'):format(tostring(secondIndex)))

-- 4. IsPointClearOfEntity 不挡 → 同样视为占用。
reset()
pointBlocked[BAYS[1].x] = true
local pointIndex = fns.pickClearCabBay(BAYS)
check('CAB_BAY_POINT_CLEAR_RESPECTED', pointIndex == 2,
    ('index=%s expected=2'):format(tostring(pointIndex)))

-- 5. 全占满 → no_clear_bay（调用方据此通知玩家「车位都占满了」）。
reset()
for _, bay in ipairs(BAYS) do occupied[bay.x] = true end
local fullIndex, fullReason = fns.pickClearCabBay(BAYS)
check('CAB_BAY_ALL_OCCUPIED', fullIndex == nil and fullReason == 'no_clear_bay',
    ('index=%s reason=%s'):format(tostring(fullIndex), tostring(fullReason)))

-- 6. 坏条目（缺 z）跳过，不把 NaN 传给 CreateVehicle。
reset()
local malformed = { { x = 1.0, y = 2.0 }, BAYS[1] }
local skipIndex, skipBay = fns.pickClearCabBay(malformed)
check('CAB_BAY_MALFORMED_ENTRY_SKIPPED',
    skipIndex == 1 and type(skipBay) == 'table' and skipBay.x == BAYS[1].x,
    ('index=%s x=%s'):format(tostring(skipIndex),
        tostring(type(skipBay) == 'table' and skipBay.x or skipBay)))

lib.emit(results)
