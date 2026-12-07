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
--      `auto_advance = true` 告诉客户端：站点步骤不显示「按 E」、也不上报，
--      只渲染服务端下发的停稳进度（phase=bus_dwell），推进完全由服务端完成；
--   5. 结算（S5b）：固定金额已废弃，改为 6 行账单动态结算（起步 / 站数 / 准点 /
--      里程 / 抽成 / 税），rep 按准点率发。`rewards.dynamic = true` 告诉
--      QuestRewards 不要按下面的静态值再发一次；静态 money 只是
--      tools/dev/quest_econ.py 的估算输入（2.5 人/站、全部准点）。

-- 总站：Dashound Bus Center（游戏里真正的公交总站，Textile City 的 Integrity Way ×
-- Strawberry Avenue，Police Scanner 里叫 Textile City Bus Depot）。
-- 2026-12-07 真机：原来用的 (-268.4,-957.5) 在 Pillbox/Strawberry 之间、不是总站，
-- 玩家在总站门口看不到签到点。真实坐标参考 /setwaypoint 432 -645（GTA World 公交公司总部）。
local DEPOT = { x = 432.0, y = -645.0, z = 28.9 }

-- 总站车位（S5a 按公交总站院子估的一版，**待真机实测**）：
--   * 车头朝北（h = 0），沿 x 轴一字排开，间距 6 m；
--   * 服务端按顺序挑第一个空的（占用半径 3.5 m），全部占满时本次发车失败；
--   * 客户端只在选中的车位生成，服务端复验实体必须落在该车位 8 m 内。
-- 真机校准：站在要用的车位上执行 /bus_bay_here（需 setr agent_devcmd_enabled 1 后
-- restart custom-quest），把打印的 { x, y, z, h } 原样替换下面四行。
local BUS_DEPOT_SPAWNS = {
    -- 2026-12-07 真机实测（玩家开车逐个停到站台上取的）：
    --   #1 { x = 421.6772, y = -642.8998, z = 28.4969, h = 178.2296 }   车内
    --   #2 { x = 424.9891, y = -642.1110, z = 28.4973, h = 178.3300 }   车内（#1 东侧 3.31 m）
    --   #3 { x = 425.3624, y = -641.2906, z = 28.5002, h = 173.4290 }   站立（8 号站台中心，≈ #2）
    -- 站台是「横排并停」：相邻车位沿 x 差 3.31 m、车头都朝南（h ≈ 178°）。
    -- 之前我按「车头朝东、x 轴每 10 m 一个」估的点，会让 12 m 长的 bus 斜插进站台建筑里。
    { x = 421.6772, y = -642.8998, z = 28.4969, h = 178.2296 },   -- #1 实测
    { x = 424.9891, y = -642.1110, z = 28.4973, h = 178.3300 },   -- #2 实测
    { x = 428.3010, y = -641.3222, z = 28.5002, h = 178.3000 },   -- #3 外推（#2 + 3.31 m）
    { x = 431.6129, y = -640.5334, z = 28.5002, h = 178.3000 },   -- #4 外推（#3 + 3.31 m）
}

-- 站点池（10 个）。低阶取前 N 个，保证路线是逐级延伸的。
--
-- 坐标来源：**游戏原版 49 个公交站台**（prop_busstop_*），原始数据取自
-- DurtyFree/gta-v-data-dumps 的 objectslocations/worldBusStops.json，district/heading
-- 由 fivem-minimaps.com/data/bus-stops.json 解析；全量副本见 config/quests/bus_stops.json。
-- 2026-12-07 真机：此前用的是 address_pools 里的「像个地址的点」，第一站 Pillbox Hill
-- 落在建筑/停车场里开不进去 —— 现在一律用站台本体，heading 就是站台朝向（车头顺着它停）。
--
-- 线路按「由近及远」排：6 站线是城内环线（Textile → Mission Row → Pillbox → Little Seoul →
-- Rockford → Burton），8 站线加西区（Vespucci Canals / Del Perro），10 站线再加南城
-- （Strawberry / La Mesa）。最后一站选 La Mesa 而不是 Davis：Davis 在 -1970 的南端，
-- 从那儿回总站还有 1.4 km 空驶，$/h 会被摊薄到 2,700 以下。
-- 6/8/10 站线分别是这条线的前 6/8/10 个站点。
local STOPS = {
    { x = 303.93, y = -765.24, z = 28.32, h = 71.7,  label = 'Textile City 站台',     district = 'Textile City' },
    { x = 257.09, y = -1118.58, z = 28.34, h = 359.7, label = 'Mission Row 站台',     district = 'Mission Row' },
    { x = -250.17, y = -887.08, z = 29.63, h = 160.1, label = 'Pillbox Hill 站台',    district = 'Pillbox Hill' },
    { x = -558.06, y = -849.26, z = 26.60, h = 179.0, label = 'Little Seoul 站台',    district = 'Little Seoul' },
    { x = -680.81, y = -379.70, z = 33.31, h = 336.5, label = 'Rockford Hills 站台',  district = 'Rockford Hills' },
    { x = -525.77, y = -264.72, z = 34.44, h = 202.4, label = 'Burton 站台',          district = 'Burton' },
    { x = -1215.27, y = -1219.59, z = 6.62, h = 99.9, label = 'Vespucci Canals 站台', district = 'Vespucci Canals' },
    { x = -1413.17, y = -566.96, z = 29.38, h = 29.2,  label = 'Del Perro 站台',       district = 'Del Perro' },
    { x = 57.49, y = -1540.31, z = 28.34, h = 230.0,   label = 'Strawberry 站台',      district = 'Strawberry' },
    { x = 767.88, y = -941.63, z = 24.63, h = 95.0,    label = 'La Mesa 站台',        district = 'La Mesa' },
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
                -- S5b：站内自动识别。客户端不显示「按 E」、也不上报；
                -- 停稳进度由服务端 ArrivalTick 走 bus_dwell 下行，推进只由服务端做。
                auto_advance = true,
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
