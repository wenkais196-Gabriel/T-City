-- config/quests/quest_garbage.lua — 环卫（garbage）多站路线 v1（R1 · P2 / S2 #477）
--
-- 形状：
--   报到（interact，depot）→ N 个收运点（validator: validate_route_stop）→ 交回（interact，depot）
-- 收运点用 `validator` 而不是 `interact`：走的是 R1·P1 的服务端校验器
-- （顺序 / 职业 / 在岗 / 距离 / 载具 / 载具容量 carry_cap），客户端只上报"我到了"。
--
-- 数值（docs/plan/jobs-content/02-design.md §2.3，#477 改为按件产出 + 废料变现）：
--   每站由服务端按 50% metalscrap / 50% glass 权重 roll 出 1~2 件废料（不用 plastic），
--   三档合计约 4-8 / 6-12 / 8-16 件，按 custom-market basePrice × 0.95 折算约 $57 / $85.5 / $114；
--   现金底薪由原 $370/$705/$1,140 下调至 $200/$240/$520（同步对齐 quest_econ 实算路线时长），
--   合计 $257.0 / $325.5 / $634.0，折算 1,523 / 1,613 / 1,689 $/h，落在低技能带（1,400–2,000 偏下）。
--   载具容量上限 carry_cap 三档分别为 10 / 16 / 20 件，防止无限刷站装包。
--
-- ⚠️ 坐标是真机待复核项：本文件用的是洛圣都常驻垃圾点的大致位置，
--    P2 验收要求「先在 dev 服跑一条真实任务」，跑之前不要对外声称可用。

local DEPOT = { x = -322.0, y = -1546.0, z = 30.0 }   -- 环卫局院内（与旧壳任务同一片）

-- 收运点池（10 个）。每档从前到后取前 N 个，保证低阶是高阶的子集，玩家学得会路线。
local STOPS = {
    { x = 200.5,   y = -1700.0, z = 29.5 },   -- Mirror Park
    { x = -1450.0, y = -520.0,  z = 34.5 },   -- Del Perro
    { x = 425.0,   y = -1400.0, z = 29.3 },   -- Davis
    { x = 810.0,   y = -1500.0, z = 27.0 },   -- La Mesa
    { x = 130.0,   y = -1050.0, z = 29.3 },   -- Pillbox 北
    { x = -700.0,  y = -900.0,  z = 22.0 },   -- Vespucci
    { x = 1180.0,  y = -310.0,  z = 69.0 },   -- Mirror Park 东
    { x = -1900.0, y = 200.0,   z = 88.0 },   -- Richman
    { x = 70.0,    y = 120.0,   z = 79.0 },   -- Vinewood
    { x = 500.0,   y = 100.0,   z = 96.0 },   -- Rockford Hills
}

--- 组装一条路线的 steps：报到 → N 个收运点（validator）→ 交回
---@param stops number 收运点数量
---@param carryCap number 本趟载具废料容量上限（件）
---@return table steps
local function buildSteps(stops, carryCap)
    local steps = {
        {
            id = 'step_report_in',
            title = '报到',
            description = '到环卫局领车与收运单',
            type = 'interact',
            data = {
                coords = DEPOT, radius = 8.0, duration = 3000,
                label = '领取收运单...', in_vehicle = false,
            },
        },
    }

    for index = 1, stops do
        local point = STOPS[index]
        steps[#steps + 1] = {
            id = ('step_stop_%02d'):format(index),
            title = ('收运点 %d/%d'):format(index, stops),
            description = '把该点的垃圾袋装车',
            type = 'validator',
            data = {
                -- coords / radius 在这里是给客户端画交互点用的（顶层字段）
                coords = point,
                radius = 12.0,
                validator_id = 'validate_route_stop',
                -- 校验器只收到 validator_data + 白名单 meta（coords 不在白名单里），
                -- 所以服务端要用的坐标与容量/产出参数必须放进 validator_data。
                validator_data = {
                    index = index,
                    index_total = stops,
                    job = 'garbage',
                    require_duty = true,
                    coords = point,
                    radius = 12.0,
                    carry_cap = carryCap,
                    -- 每站服务端随机 1~2 件；50% metalscrap / 50% glass（不产出 plastic）
                    stop_loot = {
                        min_count = 1,
                        max_count = 2,
                        weights = {
                            { name = 'metalscrap', weight = 50 },
                            { name = 'glass', weight = 50 },
                        },
                    },
                },
            },
        }
    end

    steps[#steps + 1] = {
        id = 'step_report_out',
        title = '交回',
        description = '把车开回环卫局并交回收运单',
        type = 'interact',
        data = {
            coords = DEPOT, radius = 8.0, duration = 3000,
            label = '交回收运单...', in_vehicle = false,
        },
    }

    return steps
end

return {
    {
        id = 'garbage_v1_city',
        title = '城区收运（4 站）',
        description = '沿最近的四个收运点走一圈，适合刚上岗的环卫工。',
        category = 'civilian',
        level = 1,
        required_tags = { role = 'civilian', job = 'garbage' },
        conditions = { cooldown_hours = 0, min_police = 0, daily_limit = 8, require_job = 'garbage' },
        rewards = {
            money = { type = 'bank', min = 200, max = 200 },   -- 底薪下调；差额由废料卖出补回
            -- 每站随车发放（不写 count 字段，避免完工时 QuestRewards 二次发奖；min/max 供 quest_econ 折算）
            items = {
                { name = 'metalscrap', min = 2, max = 4 },
                { name = 'glass', min = 2, max = 4 },
            },
            rep = { garbage = 8 },                              -- 5 + 10/3
        },
        steps = buildSteps(4, 10),
    },
    {
        id = 'garbage_v1_district',
        title = '片区收运（6 站）',
        description = '六个收运点，跨两个片区，垃圾袋比城区多一倍。',
        category = 'civilian',
        level = 2,
        required_tags = { role = 'civilian', job = 'garbage' },
        conditions = { cooldown_hours = 0, min_police = 0, daily_limit = 8, require_job = 'garbage' },
        rewards = {
            money = { type = 'bank', min = 240, max = 240 },   -- 底薪下调；差额由废料卖出补回
            items = {
                { name = 'metalscrap', min = 3, max = 6 },
                { name = 'glass', min = 3, max = 6 },
            },
            rep = { garbage = 12 },                             -- 5 + 21/3
        },
        steps = buildSteps(6, 16),
    },
    {
        id = 'garbage_v1_full',
        title = '全城收运（8 站）',
        description = '八个收运点跑遍全城，一趟抵别人两趟。',
        category = 'civilian',
        level = 3,
        required_tags = { role = 'civilian', job = 'garbage' },
        conditions = { cooldown_hours = 0, min_police = 0, daily_limit = 8, require_job = 'garbage' },
        rewards = {
            money = { type = 'bank', min = 520, max = 520 },   -- 底薪下调；差额由废料卖出补回
            items = {
                { name = 'metalscrap', min = 4, max = 8 },
                { name = 'glass', min = 4, max = 8 },
            },
            rep = { garbage = 17 },                             -- 5 + 36/3
        },
        steps = buildSteps(8, 20),
    },
}
