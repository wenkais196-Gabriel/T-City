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
--
-- 车辆生命周期（#533）：报到发车时收押金 `deposit`（现金），四种结局的处置口径：
--
--   | 结局                              | 押金       | 车         | 任务      |
--   |-----------------------------------|------------|------------|-----------|
--   | 正常收班（step_return_depot 完成） | 全额退     | 服务端回收 | completed |
--   | 主动放弃（abandon）                | 退一半     | 服务端回收 | abandoned |
--   | 超时（max_minutes 到点仍未收班）   | 没收       | 服务端回收 | failed    |
--   | 掉线 / 服务端重启                  | 全额退     | 回收/清扫  | abandoned |
--
-- 为什么放弃扣一半、超时全扣：放弃是主动行为但不是违约（玩家自己结束班次），
-- 超时是占着班次车不还（违约）。掉线/重启不是玩家能控制的，所以全额退。
-- 回收必须双侧：服务端删实体，客户端按车牌清掉本地创建的那辆（taxi:client:state
-- 的 spawn_taxi_cleanup 分支）。服务端重启后按车牌前缀 TX 一次性清扫孤儿车。

-- Downtown Cab Co.（0897 Mirror Park Blvd, East Vinewood）。旧坐标 (200,-1000) 是
-- taxi_fare 的桩点，不是出租车公司；报到 / 发车 / 收班三个步骤都从这里取坐标。
local TAXI_DEPOT = { x = 902.8, y = -163.3, z = 74.0 }

-- 固定车位（2026-12-06 玩家开车在院内逐个实测，四个点生成的车都是正的）。
-- 服务端按顺序挑第一个空的，全部占满时本次发车失败；客户端只负责在选中的车位生成，
-- 不再在车行附近随机找路口节点（那样车会出现在「附近的某个随机位置」）。
-- 服务端按实体坐标复验必须落在选中的车位 8 m 内。
--
-- 坐标必须实测：按排布估算出来的点会让车生成在楼梯/墙边，直接四脚朝天。
-- 要加车位，请先在游戏里把车停正，记录 (x, y, z, 朝向) 后替换下表。
local TAXI_CAB_SPAWNS = {
    { x = 916.1802, y = -170.9407, z = 74.0330, h = 99.2126 },
    { x = 899.3802, y = -180.3297, z = 73.4264, h = 238.1102 },
    { x = 908.6638, y = -183.2571, z = 73.7634, h = 56.6929 },
    { x = 911.3802, y = -163.8330, z = 73.9487, h = 195.5905 },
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
        -- 班次押金（#533）：报到发车时从现金里收；四种结局见文件头注释。
        -- 与热狗摊 $250 同量级；改这里即可，服务端不再另抄一份。
        deposit = 200,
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
