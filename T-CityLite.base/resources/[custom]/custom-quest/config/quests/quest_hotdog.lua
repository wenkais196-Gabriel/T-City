-- config/quests/quest_hotdog.lua — 热狗摊正式班次（租车 → 摆摊 → 做热狗 / 卖 → 还车结算）
--
-- 收益口径（#476 / docs/plan/jobs-content/13-hotdog-remaining-plan.md 片 E）：
--   收入全部来自摊位成交（vendor.prices 由服务端查表），任务本身的 rewards.money 只是
--   象征性的 1 块，避免任务完成/放弃时多出一笔与经营无关的钱。
--   数值不变量由 tests/architecture/test_hotdog_test_numbers.py 真加载 Lua 表校验；
--   $/h 设计口径（24 单/班、40/40/20 分布）也在同一个测试里单独断言，因为
--   quest_econ 按步长估时会看不见 vendor 收入，把它塞进 GATED_TIERS 只会得到假信号。
--
-- 做热狗：摊位按 G → KeyMinigame(10) → 客户端只报 { nonce, quit, faults }；
-- 品质由服务端按 faults 映射（server/quest_minigame.lua），库存由服务端 AddStock 增加。
-- 起始库存刻意是 0/0/0：正式版不允许「摆好摊就白送库存」，开卖前必须先做出成品。
--
-- 坐标来自 docs/plan/jobs-content/12-hotdog-coordinates.md（S0 踏勘）：
--   摆位 A 是真机验证过的旧热狗壳点位，其余是卫星图 + 路网判据确认的铺装。

local RENT_POINT   = { x = 215.0,  y = -772.0, z = 30.5 }   -- 租赁点 / 归还区
local STAND_A      = { x = 215.8,  y = -810.3, z = 30.7 }   -- 摆位 A（真机已验证；摆摊是自由选点，这里只作参考）

return {
    {
        id = 'hotdog_shift',
        title = '热狗摊 · 一班',
        description = '租一辆热狗车，推到 Legion Square 广场摆摊；按 G 做热狗，按 E 收摊，最后把车还回租赁点结算。',
        category = 'civilian',
        level = 1,
        required_tags = { role = 'civilian' },
        conditions = {
            cooldown_hours = 0,
            min_police = 0,
            daily_limit = 20,
        },
        rewards = {
            -- 象征性完成奖励：本班收入来自摊位成交，不靠任务结算发钱。
            money = { type = 'bank', min = 1, max = 1 },
        },
        steps = {
            {
                id = 'step_rent_cart',
                title = '租借热狗车',
                description = '在租赁点交付押金，领走推车。',
                type = 'rental',
                data = {
                    coords = RENT_POINT,
                    radius = 3.0,
                    duration = 1500,
                    label = '租借热狗车',
                    validator_id = 'validate_rental_open',
                    -- 押金 250、每分钟 8 块、前 30 秒免租、最多计 20 分钟 → 满 20 分钟租金 160，退 90。
                    -- 不变量：deposit >= max_minutes × rate_per_min（满时长也扣不穿押金）。
                    validator_data = {
                        deposit = 250,
                        rate_per_min = 8,
                        grace_sec = 30,
                        max_minutes = 20,
                    },
                },
            },
            {
                id = 'step_place_stand',
                title = '摆摊',
                description = '把推车推到 Legion Square 东侧广场，选个不挡路的位置放下。',
                type = 'booth',
                data = {
                    model = 'prop_hotdogstand_01',
                    rental_point = RENT_POINT,
                    max_distance = 200.0,     -- 离租赁点
                    road_clearance = 6.0,     -- 离路面节点（离线点，见 hotdog_roads.lua）
                    min_separation = 15.0,    -- 离别人的摊位
                    label = '放下推车',
                    validator_id = 'validate_booth_place',
                    -- 开卖参数：摊位一摆好就开张，价格与节奏都由服务端掌握。
                    vendor = {
                        -- 三档单价（偶数：成品回收按 0.5 折价时不会出现小数）。
                        prices = { common = 40, rare = 52, exotic = 68 },
                        first_customer_ms = { 3000, 6000 },
                        interval_ms = { 6000, 15000 },
                        inbound_budget_ms = 45000,   -- 顾客从 25–40 m 走来（40 m 步行约 29 s）
                        patience_ms = 30000,
                        max_global_npcs = 8,
                        reject_cooldown_ms = 60000,
                        max_rejects = 3,
                        max_offers_per_session = 32,
                        -- 正式版起始库存 0：成品只能由「按 G 做热狗」经服务端 AddStock 产生。
                        starting_stock = { common = 0, rare = 0, exotic = 0 },
                    },
                },
            },
            {
                id = 'step_sell',
                title = '开卖',
                description = '在摊位按 G 做热狗（G 键小游戏），顾客来了会弹报价，Y 成交 / N 拒绝；按 E 收摊。',
                type = 'vendor',
                -- 不要给这一步写 coords / radius / duration：
                -- vendor 由服务端在收摊动作里推进（quest_vendor_bridge.lua 的 close 分支）；
                -- 通用 nodeInteract 一旦拿到坐标就会再报一次 nodeComplete，
                -- 与服务端各推进一次 → 真机 `Step order violation`。
                -- 交互提示由热狗客户端自己画（vendorState 状态条 + E 键映射），不靠模板坐标。
            },
            {
                id = 'step_return_cart',
                title = '还车结算',
                description = '把推车放回租赁点，押金按已用时长结算。',
                type = 'reach',
                data = { coords = RENT_POINT, radius = 4.0 },
            },
        },
    },
}
