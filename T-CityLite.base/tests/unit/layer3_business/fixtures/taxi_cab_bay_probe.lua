-- taxi_cab_bay_probe.lua — 真加载 custom-vehicles/server/spawn_at_spots.lua 的
-- `[vehicle-spawn-spot]` 标记块（服务端固定车位选择）。
--
-- 判据（与 #526 跟进的最终实现一致）：
--   1. 按车位表顺序挑第一个空的；
--   2. 占用判据是**服务端可见载具** + 坐标距离（3.5 m），不是客户端 GetClosestVehicle；
--   3. 全占满 → (nil, 'all_spots_busy')；没有可用车位 → (nil, 'no_cab_spawns')；
--   4. 返回的选中车位带朝向 h，调用方直接用于 CreateVehicle。
--
-- 骨架统一走 probe_lib.lua（#515）；这里只放断言，不复制被测实现。
-- 用法：lua5.4 taxi_cab_bay_probe.lua <custom-vehicles 资源目录>

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local MODULE = arg[1] or error('用法: lua5.4 taxi_cab_bay_probe.lua <custom-vehicles资源目录>')
local moduleSource = lib.load_source(MODULE .. '/server/spawn_at_spots.lua')
local fns = lib.load_block(moduleSource, 'vehicle-spawn-spot', { 'pickFreeSpot' })

local results = {}

--- 与 config/quests/taxi_shift.lua 同形的四个实测车位（探针只造输入，不复制实现）。
local BAYS = {
    { x = 916.1802, y = -170.9407, z = 74.0330, h = 99.2126 },
    { x = 899.3802, y = -180.3297, z = 73.4264, h = 238.1102 },
    { x = 908.6638, y = -183.2571, z = 73.7634, h = 56.6929 },
    { x = 911.3802, y = -163.8330, z = 73.9487, h = 195.5905 },
}

local vehicles = {}       -- 服务端可见载具句柄
local coords = {}         -- [handle] = { x, y, z }

_G.GetAllVehicles = function() return vehicles end
_G.GetEntityCoords = function(entity)
    return coords[entity] or lib.vector3(0, 0, 0)
end

local function reset()
    vehicles = {}
    coords = {}
end

--- 在指定坐标放一辆服务端可见载具。
local function park(handle, x, y, z)
    vehicles[#vehicles + 1] = handle
    coords[handle] = lib.vector3(x, y, z)
end

local function check(name, ok, detail) lib.check(results, name, ok, detail) end

--- 断言选中了第 expected 个车位、且朝向透传。
local function selected(index, bay, expected)
    return index == expected and type(bay) == 'table'
        and bay.h == BAYS[expected].h and bay.x == BAYS[expected].x
end

-- 1. 没有车位配置：不能假装生成了，必须给出可读原因。
local noIndex, noReason = fns.pickFreeSpot(nil)
check('CAB_BAY_NO_CONFIG_REASON', noIndex == nil and noReason == 'no_cab_spawns',
    ('index=%s reason=%s'):format(tostring(noIndex), tostring(noReason)))

-- 2. 四个车位都空 → 选第 1 个，朝向原样返回。
reset()
local firstIndex, firstBay = fns.pickFreeSpot(BAYS)
check('CAB_BAY_FIRST_CLEAR', selected(firstIndex, firstBay, 1),
    ('index=%s h=%s'):format(tostring(firstIndex),
        tostring(type(firstBay) == 'table' and firstBay.h or firstBay)))

-- 3. 第 1 个被占 → 选第 2 个（不是随机，也不是沿用被占车位）。
reset()
park(701, BAYS[1].x, BAYS[1].y, BAYS[1].z)
local secondIndex, secondBay = fns.pickFreeSpot(BAYS)
check('CAB_BAY_SKIPS_OCCUPIED', selected(secondIndex, secondBay, 2),
    ('index=%s expected=2'):format(tostring(secondIndex)))

-- 4. 占用判据尊重半径：3.4 m（< 3.5 m）同样算占用。
reset()
park(702, BAYS[1].x + 3.4, BAYS[1].y, BAYS[1].z)
local pointIndex = fns.pickFreeSpot(BAYS)
check('CAB_BAY_POINT_CLEAR_RESPECTED', pointIndex == 2,
    ('index=%s expected=2'):format(tostring(pointIndex)))

-- 5. 全占满 → all_spots_busy（调用方据此通知玩家「车位都占满了」）。
reset()
for index, bay in ipairs(BAYS) do park(710 + index, bay.x, bay.y, bay.z) end
local fullIndex, fullReason = fns.pickFreeSpot(BAYS)
check('CAB_BAY_ALL_OCCUPIED', fullIndex == nil and fullReason == 'all_spots_busy',
    ('index=%s reason=%s'):format(tostring(fullIndex), tostring(fullReason)))

-- 6. 坏条目（缺 z）跳过，不把 NaN 传给 CreateVehicle。
reset()
local malformed = { { x = 1.0, y = 2.0 }, BAYS[1] }
local skipIndex, skipBay = fns.pickFreeSpot(malformed)
check('CAB_BAY_MALFORMED_ENTRY_SKIPPED',
    skipIndex == 1 and type(skipBay) == 'table' and skipBay.x == BAYS[1].x,
    ('index=%s x=%s'):format(tostring(skipIndex),
        tostring(type(skipBay) == 'table' and skipBay.x or skipBay)))

lib.emit(results)
