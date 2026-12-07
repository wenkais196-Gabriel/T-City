-- config/quests/quest_bus.lua — 公交线路（bus）多站路线 v3（S5b / #555）
--
-- 形状与 garbage 同构（报到 → N 个站点 → 交回）。S5a 补基础设施，S5b 补玩法：
--   1. 站点贴路网：坐标全部取自 config/quests/address_pools.lua（出处逐条注释），
--      每站带 label（中文站名），HUD / 交互提示显示站名而不是裸坐标；
--   2. 总站车位：DEPOT 附近 4 个带朝向的车位（busSpawns），服务端选空位、客户端生成；
--   3. 押金 / 交班时限 / 回收：deposit = 150、conditions.max_minutes = 30，
--      服务端 server/bus_shift.lua 与 taxi_trip.lua 的班次口径一致；
--   4. 到站判定（S5b）：服务端每 500 ms 采样「车距 ≤ 10 m + 车速 < 2 m/s」，
--      连续 3 s 才推进该站；`validator_id = validate_bus_stop` 只是防客户端抢跑的闸，
--      真正的推进由 server/bus_shift.lua 的到站监视器做；
--   5. 结算（S5b）：固定金额已废弃，改为 6 行账单动态结算（起步 / 站数 / 准点 /
--      里程 / 抽成 / 税），rep 按准点率发。`rewards.dynamic = true` 告诉
--      QuestRewards 不要按下面的静态值再发一次；静态 money 只是
--      tools/dev/quest_econ.py 的估算输入（2.5 人/站、全部准点）。

-- 市中心总站（与 job board / 旧版 bus 模板同一坐标）。报到、交班都从这里取。
local DEPOT = { x = -268.4, y = -957.5, z = 31.2 }

-- 总站车位（S5a 按公交总站院子估的一版，**待真机实测**）：
--   * 车头朝北（h = 0），沿 x 轴一字排开，间距 6 m；
--   * 服务端按顺序挑第一个空的（占用半径 3.5 m），全部占满时本次发车失败；
--   * 客户端只在选中的车位生成，服务端复验实体必须落在该车位 8 m 内。
-- 真机校准：站在要用的车位上执行 /bus_bay_here（需 setr agent_devcmd_enabled 1 后
-- restart custom-quest），把打印的 { x, y, z, h } 原样替换下面四行。
local BUS_DEPOT_SPAWNS = {
    { x = -277.4, y = -957.5, z = 31.2, h = 0.0 },   -- 待真机实测
    { x = -271.4, y = -957.5, z = 31.2, h = 0.0 },   -- 待真机实测
    { x = -265.4, y = -957.5, z = 31.2, h = 0.0 },   -- 待真机实测
    { x = -259.4, y = -957.5, z = 31.2, h = 0.0 },   -- 待真机实测
}

-- 站点池（10 个）。低阶取前 N 个，保证路线是逐级延伸的。
--
-- 坐标出处全部是 config/quests/address_pools.lua 里的条目（不是手写大致位置）：
--   [1] downtown_residential[2]  Pillbox Hill 诊所
--   [2] downtown_residential[3]  Mission Row 写字楼
--   [3] downtown_residential[1]  Alta 公寓
--   [4] downtown_residential[8]  Downtown 咖啡馆
--   [5] downtown_residential[14] Vinewood 大道商铺
--   [6] downtown_residential[9]  Rockford Hills 商铺
--   [7] downtown_residential[10] Little Seoul 超市
--   [8] downtown_residential[11] La Mesa 汽修店
--   [9] industrial_south[2]       Davis 建材市场
--   [10] industrial_south[1]      Cypress Flats 仓库
--
-- 换站时请只从地址池里选点，并同步更新 pool / pool_index 与注释；
-- tests/unit/layer3_business/test_bus_shift.py 会逐站核对地址池条目。
local STOPS = {
    { x = 319.95, y = -121.57, z = 68.35, label = 'Pillbox Hill 诊所',
      pool = 'downtown_residential', pool_index = 2 },
    { x = 330.25, y = -202.46, z = 54.09, label = 'Mission Row 写字楼',
      pool = 'downtown_residential', pool_index = 3 },
    { x = 207.21, y = -85.17, z = 69.17, label = 'Alta 公寓',
      pool = 'downtown_residential', pool_index = 1 },
    { x = -85.15, y = 38.50, z = 71.90, label = 'Downtown 咖啡馆',
      pool = 'downtown_residential', pool_index = 8 },
    { x = -239.00, y = 205.80, z = 83.88, label = 'Vinewood 大道商铺',
      pool = 'downtown_residential', pool_index = 14 },
    { x = -599.09, y = -251.03, z = 36.28, label = 'Rockford Hills 商铺',
      pool = 'downtown_residential', pool_index = 9 },
    { x = -722.48, y = -98.19, z = 38.20, label = 'Little Seoul 超市',
      pool = 'downtown_residential', pool_index = 10 },
    { x = 825.21, y = -96.19, z = 80.60, label = 'La Mesa 汽修店',
      pool = 'downtown_residential', pool_index = 11 },
    { x = 200.0, y = -1600.0, z = 28.0, label = 'Davis 建材市场',
      pool = 'industrial_south', pool_index = 2 },
    { x = 480.0, y = -1800.0, z = 28.0, label = 'Cypress Flats 仓库',
      pool = 'industrial_south', pool_index = 1 },
}

--- 组装一条线路：报到 → N 站（validator）→ 交回
---@param stops number
---@return table steps
local function buildSteps(stops)
    local steps = {
        {
            id = 'step_clock_in',
            title = '签到',
            description = '到公交总站签到并领取线路单',
            type = 'interact',
            data = {
                coords = DEPOT, radius = 8.0, duration = 3000,
                label = '领取线路单...', in_vehicle = false,
            },
        },
    }

    for index = 1, stops do
        local point = STOPS[index]
        steps[#steps + 1] = {
            id = ('step_stop_%02d'):format(index),
            -- HUD / 通知里必须出现站名，而不是裸坐标。
            title = ('站点 %d/%d · %s'):format(index, stops, point.label),
            description = ('驶入 %s 10 米内停稳 3 秒（系统自动验站）'):format(point.label),
            type = 'validator',
            data = {
                -- 顶层 coords 给客户端画交互点；validator_data 里那份给服务端校验器。
                -- coords 同时带 pool / pool_index / label，便于离线核对出处。
                coords = point,
                radius = 10.0,
                label = point.label,
                -- 玩家坐在公交里完成（服务端按车/车速判定，不要求下车）。
                in_vehicle = true,
                validator_id = 'validate_bus_stop',
                validator_data = {
                    index = index,
                    index_total = stops,
                    job = 'bus',
                    require_duty = true,
                    require_vehicle = true,
                    coords = point,
                    radius = 10.0,
                    -- S5b 到站三条件（服务端真值）：距离 / 车速 / 连续停靠时长。
                    dwell_sec = 3.0,
                    max_speed_mps = 2.0,
                },
            },
        }
    end

    steps[#steps + 1] = {
        id = 'step_clock_out',
        title = '交班',
        description = '把车开回总站并交回线路单',
        type = 'interact',
        data = {
            coords = DEPOT, radius = 8.0, duration = 3000,
            label = '交回线路单...', in_vehicle = false,
        },
    }

    return steps
end

return {
    {
        id = 'bus_v1_city',
        title = '城区环线（6 站）',
        description = '市中心到小首尔一圈，新手司机的第一条线。',
        category = 'civilian',
        level = 1,
        required_tags = { role = 'civilian', job = 'bus' },
        conditions = {
            cooldown_hours = 0, min_police = 0, daily_limit = 8,
            require_job = 'bus', max_minutes = 30,
        },
        -- 班次押金（S5a）：报到发车时从现金里收；四结局见 server/bus_shift.lua。
        deposit = 150,
        rewards = {
            -- 静态值是 quest_econ 的估算输入；dynamic=true 时由 bus_shift.lua 按账单发。
            dynamic = true,
            money = { type = 'bank', min = 342, max = 342 },
            rep = { bus = 25 },
        },
        steps = buildSteps(6),
        -- 服务端只读这一份车位表（busShiftBays），客户端从生成请求里拿同一份。
        busSpawns = BUS_DEPOT_SPAWNS,
    },
    {
        id = 'bus_v1_crosstown',
        title = '横贯线（8 站）',
        description = '从市中心横穿到 La Mesa 再折返，站距明显拉长。',
        category = 'civilian',
        level = 2,
        required_tags = { role = 'civilian', job = 'bus' },
        conditions = {
            cooldown_hours = 0, min_police = 0, daily_limit = 8,
            require_job = 'bus', max_minutes = 30,
        },
        deposit = 150,
        rewards = {
            dynamic = true,
            money = { type = 'bank', min = 449, max = 449 },
            rep = { bus = 25 },
        },
        steps = buildSteps(8),
        busSpawns = BUS_DEPOT_SPAWNS,
    },
    {
        id = 'bus_v1_full',
        title = '全城线（10 站）',
        description = '一条线跑遍全城十个换乘点，工时长但一趟顶两趟。',
        category = 'civilian',
        level = 3,
        required_tags = { role = 'civilian', job = 'bus' },
        conditions = {
            cooldown_hours = 0, min_police = 0, daily_limit = 8,
            require_job = 'bus', max_minutes = 30,
        },
        deposit = 150,
        rewards = {
            dynamic = true,
            money = { type = 'bank', min = 555, max = 555 },
            rep = { bus = 25 },
        },
        steps = buildSteps(10),
        busSpawns = BUS_DEPOT_SPAWNS,
    },
}
