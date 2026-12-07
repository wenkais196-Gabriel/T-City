-- config/quests/quest_bus.lua — 公交双环线（S5c）
--
-- 形状与 garbage 同构（报到 → N 个站点 → 交回）。S5a/S5b 打通了发车、到站自动推进与
-- 结算；#573 起乘客由服务端按座位取证，账单 7 行（新增票款）；
-- S5c 把「一条硬编码 STOPS」升级成两条闭环线路，并补上返程对向站：
--   1. 南环 `bus_v1_city`（10 站）：Textile City 总站 → Mission Row → Chamberlain Hills
--      → Davis → Rancho ×2 → La Mesa → Mission Row 对向 → Textile City → 回总站；
--   2. 西线 `bus_v2_west`（21 站）：总站 → Pillbox Hill → Little Seoul → Rockford Hills
--      → Del Perro → Vespucci Canals/Beach → 原路返回 → Textile City → 回总站。
--
-- 站表口径（由 Hermes 用 49 个原版 prop_busstop_* + 社区实测环线算出，直接落地）：
--   * 数组第 1 项 = 总站（Textile City Bus Depot，465.98/-632.11/28.5）；
--   * `h` = 该站的行驶朝向（进站/出站方位），不是 prop 的原始旋转；
--   * `side = '本向' | '对向'`：`对向` 是同一路口二次经过的站沿法线偏移 13 m、
--     朝向 +180° 得到的返程站；
--   * 路线是闭环，最后一站离总站约 195 m（< 300 m 设计上限）。
--
-- 站台判定沿用 S5b 现网：到站 10 m、停靠 3 s、车速 < 2 m/s；这些阈值只在
-- server/bus_shift.lua 的 BusShift.Config 里维护一份，配置不另抄。
--
-- 押金 / 交班时限 / 回收：deposit = 150；南环 max_minutes = 30、西线 35
-- （2026-12-07 真机：南环整趟 ≈15 min；西线 21 站按同速外推 ≈29 min，30 min 只剩
--  1 min 交班余量，故放宽到 35 min）。四结局与双侧回收全部走 server/quest_shift_common.lua。
--
-- 实测标定（#570）：两条线都带模板顶层 `travelMin`（每趟实测总分钟数）。quest_econ
-- 只对填了它的模板改用实测口径；没有真机数据的模板不许填，继续走距离估算。

-- 总站车位（S5a 按公交总站院子实测的横排并停车位）：
--   * 车头朝南（h ≈ 178°），相邻车位沿 x 差 3.31 m；
--   * 服务端按顺序挑第一个空的（占用半径 3.5 m），全部占满时本次发车失败；
--   * 客户端只在选中的车位生成，服务端复验实体必须落在该车位 8 m 内。
-- 真机校准：站在要用的车位上执行 /bus_bay_here（只读坐标，永远可用），
-- 把打印的 { x, y, z, h } 原样替换下面四行。
local BUS_DEPOT_SPAWNS = {
    -- 2026-12-07 真机重新选址（玩家在游戏里挪车后逐个用 /bus_bay_here 取的点，
    -- 三个都是「车已停正、能直接开出去」的位置；旧的 8 号站台横排 4 位已废弃）：
    --   #1 { x = 456.8764, y = -648.1661, z = 28.1905, h = 196.7101 }
    --   #2 { x = 455.8057, y = -655.2520, z = 27.8498, h = 203.9938 }   #1 西南 7.2 m
    --   #3 { x = 471.2990, y = -582.8259, z = 28.4954, h = 176.1412 }   总站北侧 49 m
    -- 朝向 176–204°（车头朝南偏西），与签到点 465.98,-632.11 相距 19–50 m，都在总站 60 m 内。
    { x = 456.8764, y = -648.1661, z = 28.1905, h = 196.7101 },   -- #1 实测
    { x = 455.8057, y = -655.2520, z = 27.8498, h = 203.9938 },   -- #2 实测
    { x = 471.2990, y = -582.8259, z = 28.4954, h = 176.1412 },   -- #3 实测
}

-- 南环（10 站 + 总站）。第 1 项是总站；括号里的「段进站 N°」是上一站驶入本站时
-- 与站台朝向的夹角（0° = 正对站台），来自站表生成时的朝向一致性校验。
local SOUTH_STATIONS = {
    { x = 465.98, y = -632.11, z = 28.5, h = 290.8, label = 'Textile City', side = '本向' },        -- 1  总站 · 段进站 68°
    { x = 309.64, y = -765.13, z = 29.31, h = 198.5, label = 'Textile City', side = '本向' },       -- 2  段进站 31°
    { x = 269.74, y = -1220.24, z = 29.51, h = 204.2, label = 'Mission Row', side = '本向' },       -- 3  段进站 19°
    { x = -106.16, y = -1689.55, z = 29.32, h = 208.6, label = 'Chamberlain Hills', side = '本向' }, -- 4  段进站 10°
    { x = -142.1, y = -1975.86, z = 22.82, h = 132.7, label = 'Davis', side = '本向' },              -- 5  段进站 54°
    { x = 200.29, y = -1972.3, z = 19.33, h = 63.4, label = 'Rancho', side = '本向' },               -- 6  段进站 26°
    { x = 442.45, y = -1683.33, z = 28.75, h = 25.6, label = 'Rancho', side = '本向' },              -- 7  段进站 14°
    { x = 468.06, y = -1413.67, z = 28.74, h = 339.5, label = 'La Mesa', side = '本向' },            -- 8  段进站 26°
    { x = 358.17, y = -1061.67, z = 28.82, h = 27.2, label = 'Mission Row', side = '本向' },         -- 10 段进站 2°
    { x = 471.82, y = -826.59, z = 25.81, h = 14.1, label = 'Textile City', side = '本向' },         -- 11 段进站 12°
}

-- 西线（21 站 + 总站）。第 1 项是总站；去程走到 Vespucci，回程沿原路返回。
local WEST_STATIONS = {
    { x = 465.98, y = -632.11, z = 28.5, h = 290.8, label = 'Textile City', side = '本向' },         -- 1  总站 · 段进站 68°
    { x = 309.64, y = -765.13, z = 29.31, h = 246.1, label = 'Textile City', side = '本向' },        -- 2  段进站 16°
    { x = 114.78, y = -787.79, z = 31.42, h = 263.5, label = 'Pillbox Hill', side = '本向' },         -- 3  段进站 0°
    { x = -170.96, y = -820.02, z = 30.7, h = 264.8, label = 'Pillbox Hill', side = '本向' },         -- 4  段进站 1°
    { x = -273.25, y = -823.37, z = 31.37, h = 291.8, label = 'Pillbox Hill', side = '本向' },        -- 5  段进站 24°
    { x = -598.03, y = -649.42, z = 31.5, h = 298.8, label = 'Little Seoul', side = '本向' },         -- 6  段进站 1°
    { x = -933.62, y = -461.04, z = 36.73, h = 293.9, label = 'Rockford Hills', side = '本向' },      -- 7  段进站 5°
    { x = -1158.26, y = -401.45, z = 35.37, h = 256.9, label = 'Rockford Hills', side = '本向' },     -- 8  段进站 28°
    { x = -1408.38, y = -571.79, z = 29.91, h = 183.7, label = 'Del Perro', side = '本向' },          -- 9  段进站 52°
    { x = -1210.48, y = -1218.54, z = 7.23, h = 165.0, label = 'Vespucci Canals', side = '本向' },    -- 10 段进站 2°
    { x = -1167.78, y = -1468.44, z = 3.92, h = 155.9, label = 'Vespucci Beach', side = '本向' },     -- 11 段进站 14°
    { x = -1143.69, y = -1367.62, z = 4.63, h = 348.7, label = 'Vespucci Beach', side = '本向' },     -- 12 段进站 25°
    { x = -1255.36, y = -1030.5, z = 8.4, h = 335.7, label = 'Vespucci Canals', side = '本向' },      -- 13 段进站 6°
    { x = -1477.36, y = -629.93, z = 30.19, h = 18.0, label = 'Del Perro', side = '本向' },           -- 14 段进站 47°
    { x = -1046.96, y = -387.6, z = 37.16, h = 92.6, label = 'Rockford Hills', side = '本向' },       -- 15 段进站 32°
    { x = -692.09, y = -666.17, z = 30.45, h = 117.2, label = 'Little Seoul', side = '本向' },        -- 16 段进站 11°
    { x = -506.18, y = -665.73, z = 32.66, h = 96.4, label = 'Little Seoul', side = '本向' },         -- 17 段进站 7°
    { x = -241.58, y = -716.72, z = 33.03, h = 129.8, label = 'Pillbox Hill', side = '本向' },        -- 18 段进站 29°
    { x = -248.92, y = -880.45, z = 30.23, h = 106.0, label = 'Pillbox Hill', side = '本向' },        -- 19 段进站 77°
    { x = 214.55, y = -847.17, z = 29.86, h = 78.3, label = 'Pillbox Hill', side = '本向' },          -- 20 段进站 8°
    -- 回程的 Textile 站：原来按「中垂线方位」镜像，把朝向算反了（进站方位 53.7° vs 站朝向 265.4°，差 148°）。
    -- 改成按 prop 的西向朝向 246.1° 反向镜像到东北行车道路缘，朝向 66.1°（进站 46.9°/回站 51.3°，差 ≤19°）。
    { x = 314.91, y = -753.24, z = 29.31, h = 66.1, label = 'Textile City', side = '对向' },          -- 21 段进站 47°
}

-- 两条线共用一个站表结构：第 1 项总站，后面 N 项是到站步骤。
local LINES = {
    south = {
        name = '南环',
        questId = 'bus_v1_city',
        stations = SOUTH_STATIONS,
    },
    west = {
        name = '西线',
        questId = 'bus_v2_west',
        stations = WEST_STATIONS,
    },
}

--- 组装一条线路：报到 → N 站（validator）→ 交回
---@param line table { name, questId, stations }
---@return table steps
local function buildSteps(line)
    local stations = line.stations
    local depot = stations[1]
    local total = #stations - 1

    local steps = {
        {
            id = 'step_clock_in',
            title = '签到',
            description = ('到公交总站签到并领取%s线路单'):format(line.name),
            type = 'interact',
            data = {
                coords = depot, radius = 8.0, duration = 3000,
                label = '领取线路单...', in_vehicle = false,
                line = line.name,
            },
        },
    }

    for index = 1, total do
        local point = stations[index + 1]
        steps[#steps + 1] = {
            id = ('step_stop_%02d'):format(index),
            -- HUD / 通知里必须出现线路与站号，而不是裸坐标。
            title = ('%s 站 %d/%d · %s'):format(line.name, index, total, point.label),
            description = ('驶入 %s 10 米内停稳 3 秒（系统自动验站）'):format(point.label),
            type = 'validator',
            data = {
                -- 顶层 coords 给客户端画交互点 / GPS；服务端到站判定也读这一份。
                -- h = 该站行驶朝向，客户端只透传、不重算。
                coords = point,
                radius = 10.0,
                label = point.label,
                heading = point.h,
                side = point.side,
                line = line.name,
                index = index,
                index_total = total,
                -- 玩家坐在公交里完成（服务端按车/车速判定，不要求下车）。
                in_vehicle = true,
                -- S5b：站内自动识别。客户端不显示「按 E」、也不上报；
                -- 停稳进度由服务端 ArrivalTick 走 bus_dwell 下行，推进只由服务端做。
                auto_advance = true,
                validator_id = 'validate_bus_stop',
                validator_data = {
                    index = index,
                    index_total = total,
                    job = 'bus',
                    require_duty = true,
                    require_vehicle = true,
                    coords = point,
                    radius = 10.0,
                    heading = point.h,
                    side = point.side,
                    line = line.name,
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
            coords = depot, radius = 8.0, duration = 3000,
            label = '交回线路单...', in_vehicle = false,
            line = line.name,
        },
    }

    return steps
end

return {
    {
        id = 'bus_v1_city',
        title = '南环线（10 站）',
        description = '市中心南侧一圈：Mission Row → Davis → Rancho → La Mesa，返程补停对向站。',
        category = 'civilian',
        level = 1,
        required_tags = { role = 'civilian', job = 'bus' },
        -- 2026-12-07 真机：南环整趟 ≈15 min（4.4 km / 10 站，含进站减速、停稳与起步）。
        -- 这是 quest_econ 的实测口径来源；改站点数/路线后必须重新真机标定。
        travelMin = 15,
        conditions = {
            cooldown_hours = 0, min_police = 0, daily_limit = 8,
            require_job = 'bus', max_minutes = 30,
        },
        -- 班次押金（S5a）：报到发车时从现金里收；四结局见 server/bus_shift.lua。
        deposit = 150,
        rewards = {
            -- 静态值是 quest_econ 的估算输入（2.5 人/站上车、全部准点、7 行账单净额）；
            -- dynamic=true 时由 bus_shift.lua 按实测账单发，QuestRewards 不会再发一次。
            -- #573 重落带：起步 $40 + 站数 $45×N×系数 + 准点 $15/站
            -- + 票款（$3 起步 + $2/站 × 平均乘坐 4 站）+ 里程 $1/km，抽成 10%；
            -- 净额 $772 → 3,088 $/h（15 min 实测口径）。
            dynamic = true,
            money = { type = 'bank', min = 772, max = 772 },
            rep = { bus = 25 },
        },
        steps = buildSteps(LINES.south),
        -- 服务端只读这一份车位表（busShiftBays），客户端从生成请求里拿同一份。
        busSpawns = BUS_DEPOT_SPAWNS,
        -- 站表原件：探针按它校验闭环 / 朝向 / 对向站；运行时 steps 才是事实源。
        stations = LINES.south.stations,
        lineName = LINES.south.name,
    },
    {
        id = 'bus_v2_west',
        title = '西线（21 站）',
        description = '贯穿西城与 Vespucci 的长环线，去程 11 站、返程沿原路回总站。',
        category = 'civilian',
        level = 2,
        required_tags = { role = 'civilian', job = 'bus' },
        -- 2026-12-07 按南环同一有效速度外推 ≈29 min（9.0 km / 21 站）；首跑真机后按实测修正。
        travelMin = 29,
        conditions = {
            cooldown_hours = 0, min_police = 0, daily_limit = 8,
            require_job = 'bus', max_minutes = 35,
        },
        deposit = 150,
        rewards = {
            -- #573 重落带（实测 29 min 口径）：净额 $2,165 → 4,479 $/h。
            -- 公式与南环同价（票款按平均乘坐 9.5 站估），差异来自站数/里程；
            -- 限额放到 35 min 是为 29 min 行程留交班余量。
            dynamic = true,
            money = { type = 'bank', min = 2165, max = 2165 },
            rep = { bus = 25 },
        },
        steps = buildSteps(LINES.west),
        busSpawns = BUS_DEPOT_SPAWNS,
        stations = LINES.west.stations,
        lineName = LINES.west.name,
    },
}
