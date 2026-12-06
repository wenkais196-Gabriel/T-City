-- config/quests/taxi_shift.lua — 出租车正式班次（S4 / #480）
--
-- 与旧壳 taxi_fare 的区别：
--   * 乘客是**另一个在线玩家**（手机 Quests 卡片「叫车」），不是固定坐标的 3 秒进度条；
--   * 里程由服务端在 on_trip 期间每 5 s 采样司机车辆坐标累加（server/taxi_trip.lua）；
--   * 车费按 起步价 + 里程 + 等待 结算，司机 85% / 市政 15%，6 行账单走 QuestSettle。
--
-- 班次口径（参照热狗）：
--   接任务 → 到出租车行报到（step_report_in）→ 接单载客（step_serve_trips，完成 3 趟）
--   → 回出租车行收班（step_return_depot）。max_minutes = 20：到点后 taxi_trip 不再向该司机
--   派新单（仍在途的行程可以跑完）。收入来自每趟行程结算；任务奖励只有象征性的 $1，
--   避免完成/放弃时多出一笔与载客无关的钱。
--
-- 司机资格：班次制打工（2026-12-05 定）——任何 civilian 都能接，与热狗摊一致。
-- 报到后的在班判定（#522）只看活跃班次 + 已发车（或人在车里），不再要求 on-duty。
-- 前者给手机列表显示「职业：taxi」，后者在 TriggerQuest 里直接查 PlayerData.job。
-- 报到后的在班判定（#522）只看活跃班次 + 已发车（或人在车里），不再要求 on-duty。

-- Downtown Cab Co.（0897 Mirror Park Blvd, East Vinewood）。旧坐标 (200,-1000) 是
-- taxi_fare 的桩点，不是出租车公司；报到 / 发车 / 收班三个步骤都从这里取坐标。
local TAXI_DEPOT = { x = 902.8, y = -163.3, z = 74.0 }

-- 固定车位（沿用上游 qb-taxijob 的车位点，另补两个；真机可微调）。
-- 客户端按顺序挑第一个空的生成，全部占满时本次发车失败 —— 不再在车行附近随机找路口节点，
-- 那样车会出现在「附近的某个随机位置」。服务端按实体坐标复验必须落在某个车位 8 m 内。
local TAXI_CAB_SPAWNS = {
    { x = 899.0837, y = -180.4414, z = 73.4115, h = 238.7553 },
    { x = 895.6, y = -176.2, z = 73.4, h = 238.0 },
    { x = 903.0, y = -184.6, z = 73.4, h = 238.0 },
}

return {
    {
        id = 'taxi_shift',
        title = '出租车 · 一班',
        description = '到出租车行报到后，打开手机「任务」接乘客叫车；把乘客送到目的地，按里程结算车费。完成 3 趟后回出租车行收班。',
        category = 'civilian',
        level = 1,
        -- 班次制打工：与热狗摊一致，任何 civilian 都能接（职业锁只在"正式职业"上用）。
        -- 想改成只允许 taxi 职业，把这一行换回 { job = 'taxi' } 并在 conditions 里加 require_job。
        required_tags = { role = 'civilian' },
        conditions = {
            cooldown_hours = 0,
            min_police = 0,
            daily_limit = 12,
            max_minutes = 20,
        },
        rewards = {
            -- 象征性完成奖励：本班收入来自每趟行程结算，不靠任务完成发钱。
            money = { type = 'bank', min = 1, max = 1 },
        },
        steps = {
            {
                id = 'step_report_in',
                title = '到出租车行报到',
                description = '在出租车行签到上班，之后手机「任务」里会出现「接单」。',
                type = 'interact',
                data = {
                    coords = TAXI_DEPOT,
                    radius = 6.0,
                    duration = 1500,
                    label = '签到上班',
                },
            },
            {
                id = 'step_serve_trips',
                title = '接单载客',
                description = '等待乘客叫车；接单后把乘客安全送到目的地，每趟按里程结算。',
                type = 'custom_event',
                data = {
                    event_name = 'taxi_trip_completed',
                    -- 必须带 match：main.lua 的 OnCustomEvent 索引路径只有在 match 存在时才走
                    -- required_count 累加；没有 match 会被当成「无条件的 custom_event」直接推进。
                    match = { kind = 'ride' },
                    required_count = 3,
                    progress_key = 'trips',
                },
            },
            {
                id = 'step_return_depot',
                title = '回出租车行收班',
                description = '完成本班后回到出租车行收班。',
                type = 'reach',
                data = { coords = TAXI_DEPOT, radius = 8.0 },
            },
        },
        -- 服务端只读这一份车位表（shiftCabSpawns），客户端从生成请求里拿同一份。
        cabSpawns = TAXI_CAB_SPAWNS,
    },
}
