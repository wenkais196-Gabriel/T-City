-- config/quests/quest_logistics.lua
-- 载具货运与运输任务配置文件 (v0.10)
--
-- ══════════════════════════════════════════════════════════════
-- v0.10: 挂车任务通用模式 (6 个任务已统一)
--
--   步骤模板（5步，无归还步骤）:
--     step_bind_*     [validator]    → 绑定拖头, 记录租赁状态(影响奖励扣减)
--     step_hook_*     [custom_event] → 生成挂车, 物理挂接, 注册到 QuestEntityRegistry
--     step_load_*     [interact]     → 装货动画
--     step_deliver_*  [validator]    → 运抵目的地 (require_trailer + 随机地址池)
--     step_unload_*   [placement]    → 卸货区自动脱钩 → 服务端位置验证 → 延迟回收 → 任务结束
--
--   placement 节点依赖:
--     客户端: client/quest_entity_placement.lua  — 可视化 + 自动检测 + 脱钩
--     服务端: server/quest_entity_placement.lua  — 回收区生成 + 位置验证 + 调度回收
--     注册表: server/quest_entity_registry.lua   — 实体生命周期 (on_leave 延迟回收)
--
--   与 v0.7a 的关键区别:
--     - 卸货步骤从 interact(detach_trailer) 改为 placement(action='detach_trailer')
--     - 去掉所有 step_return_* 归还步骤 (租赁载具由玩家自行归还)
--     - 货柜由 QuestEntityRegistry 管理生命周期 (on_leave: 玩家离开 50m 后自动回收)
--     - 回收区用纯数学偏移生成 (不依赖客户端 native)，半径统一 15m
--     - 奖励扣减: binding.isRental → QuestRewards.GrantRewards 自动扣除 rentalFeePct
-- ══════════════════════════════════════════════════════════════
--
-- 设计原则:
--   - 三级载具体系 (Grade C皮卡 / B箱货 / A半挂)，不同运费加成
--   - "三合一电子戳" 校验 (玩家CID + 车牌 + 货物)
--   - 不下车交互 (in_vehicle) + 物理挂车 (require_trailer)
--   - 非阻塞冷却 (cooldown=0，只防刷不阻碍)
--   - 租赁载具仅记录、不影响 quest 生命周期，抽成在结算时自动扣除

-- ── 欧卡公司总站（港口货运公司）────────────────────────────────
-- 对标「出租车从出租车公司出发 / 公交从总站出发」：接单 + 验车 + 取车都在总站，
-- 装货仍在各自货主的货场（货主地址见 step_load_* 的 coords）。
-- 坐标经 GTA 车辆节点图核对：最近道路节点 (883.25,-3154.75,4.91)，距离 17.4 m。
-- 车库见 qb-garages 的 porttruckdepot（同在总站院子内，可存放大车车头）。
local TRUCK_DEPOT = { x = 900.0, y = -3150.0, z = 5.0 }

return {
    -- ==========================================================
    -- 任务 1：C级/B级 — 工业钢材配送
    -- ==========================================================
    {
        id = 'euro_trucking_steel',
        title = '工业钢材配送',
        description = '使用重载货车配送工业用高规格钢板。私家卡车全额收益，租车扣20%。',
        category = 'logistics',
        level = 1,
        required_tags = { role = 'unemployed' },  -- 平民通用标签（后续扩展多职业匹配）
        conditions = {
            cooldown_hours = 0,          -- 非阻塞，可连续接不同任务
            min_license = 'heavy',
        },
        vehicle_requirement = {
            allowed_classes = { 10, 11 },
            fallback_model = 'benson',
            rental_fee_percent = 20,
            rental_deposit = 500,
        },
        rewards = {
            -- S6f 重平衡：低技能带中位 2,100 $/h × 20.1 min ≈ $704（原 $100–120 是按兜底
            -- 目的地估的 3.2 min，实际地址池单程 ≈9.7 km）。
            money = { type = 'bank', min = 670, max = 738 },
            rep = { trucker = 50 },
        },
        -- S6f 标定：sandy_shores_rural 7 个候选地址期望单程 9.72 km ÷ 30 km/h
        -- + 交互 14 s + 开销 25 s ≈ 20.1 min。
        travelMin = 20.1,
        -- S6a 货单（服务端事实源）：接单绑定时生成，交付步按件数/品质/时限验收。
        logistics_manifest = {
            cargo = 'steel_coil',
            units = 12,
            weight_kg = 24000,
            -- S6c 载重上限表（每货种一份；键 = 车型 class）：
            -- 绑定步按实际车型 class 查表，超出部分按「每 1,000 kg / 公里 $3」结算罚款。
            max_weight_kg = 32000,
            class_limits = { [10] = 32000, [11] = 8000 },
            hazard = 0,
            quality = 100,
            -- S6f：交付段 9.72 km ÷ 30 km/h + 装卸交互 ≈ 19.6 min → par 20；hard = par × 5/3。
            par_min = 20,
            hard_limit_min = 34,
            consignee = 'market',
        },
        steps = {
            {
                id = 'step_check_in',
                title = '绑定货运卡车',
                description = '在港口货运总站签到并验证拖头（或在此处租车，取车点在总站车库）',
                type = 'validator',
                data = {
                    coords = { x = TRUCK_DEPOT.x, y = TRUCK_DEPOT.y, z = TRUCK_DEPOT.z },
                    radius = 20.0,
                    duration = 3000,
                    label = '验证货运载具',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10, 11 },
                        fallback_model = 'benson',
                        rental_fee_percent = 20,
                        rental_deposit = 500,
                    },
                },
            },
            {
                id = 'step_load_cargo',
                title = '装载钢板',
                description = '将卡车倒回 A3 货位。坐在车内点击装货，挂载物理钢材Prop。',
                type = 'interact',
                data = {
                    coords = { x = 900.0, y = -3150.0, z = 6.0 },
                    radius = 15.0,
                    duration = 5000,
                    label = '起重机装货中...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                    attach_prop = {
                        model = 'prop_steel_crushed',
                        bone = 'boot',
                        offset = { x = 0.0, y = -1.5, z = 0.2 },
                    },
                },
            },
            {
                id = 'step_deliver',
                title = '运抵卸货区',
                description = '驾驶绑定的载具将货物运送到目的地',
                type = 'validator',
                data = {
                    address_pool = { pool = 'sandy_shores_rural', min_distance = 800, max_distance = 12000 },
                    radius = 8.0,
                    duration = 2000,
                    label = '电子戳校验中...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = 1100.0, y = -1500.0, z = 33.7 },
                        use_bound_vehicle = true,
                    },
                },
            },
            {
                id = 'step_unload_cargo',
                title = '车内卸货',
                description = '保持停稳状态，在车内按住 E 键完成电子戳戳印与卸货',
                type = 'interact',
                data = {
                    coords = { x = 1100.0, y = -1500.0, z = 33.7 },
                    radius = 10.0,
                    duration = 4000,
                    label = '起重机卸货中...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                    remove_prop = true,
                },
            },
        },
    },

    -- ==========================================================
    -- 任务 2：A级重特大货运 — 工业桥梁箱梁挂车 (Grade A Semi-Truck)
    -- ==========================================================
    {
        id = 'euro_trucking_heavy_trailer',
        title = '重型桥梁箱梁挂载运输',
        description = '驾驶半挂车头（如 Phantom），挂接专用重型平底拖车，运送特大桥梁箱梁。',
        category = 'logistics',
        level = 3,
        required_tags = { role = 'unemployed' },  -- 平民通用标签
        conditions = {
            cooldown_hours = 0,
            min_license = 'heavy',
        },
        vehicle_requirement = {
            allowed_classes = { 10 },
            fallback_model = 'phantom',
            rental_fee_percent = 25,
            rental_deposit = 1200,
        },
        rewards = {
            -- S6f 重平衡：中技能带中位 3,750 $/h × 22.7 min ≈ $1,419。
            money = { type = 'bank', min = 1350, max = 1488 },
            rep = { trucker = 120 },
        },
        -- S6f 标定：paleto_bay_north 7 个候选地址期望单程 11.03 km ÷ 30 km/h
        -- + 交互 10 s + 开销 25 s ≈ 22.7 min。
        travelMin = 22.7,
        logistics_manifest = {
            cargo = 'bridge_girder',
            units = 1,
            weight_kg = 40000,
            max_weight_kg = 44000,
            class_limits = { [10] = 44000 },
            hazard = 0,
            quality = 100,
            -- S6f：交付段 11.03 km ÷ 30 km/h + 交互 ≈ 22.1 min → par 23；hard = par × 5/3。
            par_min = 23,
            hard_limit_min = 39,
            consignee = 'market',
        },
        -- v0.10: trailer 回收由 placement 节点 + QuestEntityRegistry (on_leave 延迟回收) 管理
        entity_tracking = {
            trailer = {
                bind_step = 'step_hook_trailer',
                release_step = 'step_unhook_trailer',
                detach_countdown_sec = 150,
            },
            truck = {
                bind_step = 'step_check_in',
                require_in_steps = { 'step_deliver_trailer' },
                exit_countdown_sec = 150,
            },
        },
        steps = {
            {
                id = 'step_check_in',
                title = '绑定重型拖头',
                description = '在港口货运总站签到并验证拖头（或在此处租车，取车点在总站车库）',
                type = 'validator',
                data = {
                    coords = { x = TRUCK_DEPOT.x, y = TRUCK_DEPOT.y, z = TRUCK_DEPOT.z },
                    radius = 20.0,
                    duration = 3000,
                    label = '验证重型拖头',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10 },
                        fallback_model = 'phantom',
                        rental_fee_percent = 25,
                        rental_deposit = 1200,
                    },
                },
            },
            {
                id = 'step_hook_trailer',
                title = '挂接重型拖车斗',
                description = '拖车斗已放置在货场空地。请开车前往并倒车挂接。',
                type = 'custom_event',
                data = {
                    event_name = 'trailer_hooked',
                    trailer_model = 'trailerlogs',
                    spawn_coords = { x = 920.0, y = -3165.0, z = 6.0, heading = 180.0 },
                    backup_coords = {
                        { x = 935.0, y = -3165.0, z = 6.0, heading = 180.0 },
                        { x = 920.0, y = -3180.0, z = 6.0, heading = 180.0 },
                        { x = 905.0, y = -3165.0, z = 6.0, heading = 180.0 },
                    },
                },
            },
            {
                id = 'step_deliver_trailer',
                title = '重载运输到目的地',
                description = '拖带重型挂车平稳运往目的地，注意转弯盲区！',
                type = 'validator',
                data = {
                    address_pool = { pool = 'paleto_bay_north', min_distance = 2000, max_distance = 15000 },
                    radius = 12.0,
                    duration = 2000,
                    label = '脱钩交付校验中...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = -1000.0, y = -2600.0, z = 18.2 },
                        use_bound_vehicle = true,
                        require_trailer = true,
                    },
                },
            },
            {
                id = 'step_unhook_trailer',
                title = '脱钩交货',
                description = '将挂车驶入绿色卸货区，系统自动脱钩回收。挂车将在你离开后消失。',
                type = 'placement',  -- v0.10: 卸货区自动脱钩 + 服务端验证 + on_leave 延迟回收
                data = {
                    dropzone = {
                        relative_to_step = 'step_deliver_trailer',
                        search_radius = { min = 15, max = 40 },
                        zone_radius = 15.0,
                    },
                    action = 'detach_trailer',
                    freeze_on_place = true,
                    invincible_on_place = true,
                    duration = 5000,
                    label = '脱钩交货中...',
                    in_vehicle = true,
                },
            },
        },
    },

    -- ==========================================================
    -- 任务 3：飞机版 — 走私飞行员
    -- ==========================================================
    {
        id = 'aviation_smuggling_flight',
        title = '走私飞行员',
        description = '驾驶货运飞机低空穿梭雷达网，运送科研设备。私家飞机获得 100% 收益。',
        category = 'logistics',
        level = 2,
        conditions = {
            cooldown_hours = 0,
            min_license = 'pilot',
        },
        rewards = {
            money = { type = 'bank', min = 3500, max = 6000 },
            rep = { aviation = 80 },
        },
        -- 实体追踪：低空飞行 + 送达阶段禁止离开载具，150 秒违规倒计时
        entity_tracking = {
            truck = {
                bind_step = 'step_validate_plane',
                require_in_steps = { 'step_low_flight', 'step_deliver_plane' },
                exit_countdown_sec = 150,
            },
        },
        steps = {
            {
                id = 'step_validate_plane',
                title = '确认货运飞机',
                description = '坐进货运飞机后，按 E 键验证载具。自有飞机享受 100% 收益。',
                type = 'validator',
                data = {
                    coords = { x = 1500.0, y = 3800.0, z = 35.0 },
                    radius = 30.0,
                    duration = 3000,
                    label = '验证货运飞机',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 15, 16 },
                        fallback_model = 'duster',
                        rental_fee_percent = 25,
                        rental_deposit = 1000,
                    },
                },
            },
            {
                id = 'step_load_equipment',
                title = '装载敏感设备',
                description = '前往飞机货仓门旁边，按 E 键装载科研设备',
                type = 'interact',
                data = {
                    coords = { x = 1500.0, y = 3800.0, z = 35.0 },
                    radius = 15.0,
                    duration = 8000,
                    label = '装载科研设备箱',
                    in_vehicle = true,
                },
            },
            {
                id = 'step_low_flight',
                title = '低空飞行越境',
                description = '保持飞行高度低于海平面 150 米，并在低空平稳飞满 45 秒以躲避雷达！',
                type = 'custom_event',
                data = {
                    event_name = 'aviation_height_monitor',
                    max_height = 60.0,
                    check_duration_sec = 45,
                },
            },
            {
                id = 'step_deliver_plane',
                title = '降落 Grapeseed 跑道',
                description = '驾驶绑定的货运飞机平稳降落在 Grapeseed 跑道并滑行至机坪。',
                type = 'validator',
                data = {
                    coords = { x = 2100.0, y = 4800.0, z = 41.0 },
                    radius = 20.0,
                    duration = 2000,
                    label = '送达校验中...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = 2100.0, y = 4800.0, z = 41.0 },
                        use_bound_vehicle = true,
                    },
                    checkpoint = { type = 'cylinder', radius = 18.0, label = '🛬 走私降落点' },
                },
            },
            {
                id = 'step_unload_equipment',
                title = '卸载敏感设备',
                description = '前往飞机货架尾部，按 E 键拆卸并卸载设备箱，结算金币。',
                type = 'interact',
                data = {
                    coords = { x = 2100.0, y = 4800.0, z = 41.0 },
                    radius = 15.0,
                    duration = 6000,
                    label = '卸载设备箱',
                    in_vehicle = true,
                },
            },
        },
    },

    -- ==========================================================
    -- 任务 4：轻量化偷车与拆拆乐 (新手体验)
    -- ==========================================================
    {
        id = 'vehicle_chop_shop',
        title = '偷车与零件回收',
        description = '顺走一辆指定路边车并将其开到拆车厂进行零件拆解。',
        category = 'crime',
        level = 1,
        required_tags = { role = 'unemployed' },  -- 平民通用标签
        conditions = {
            cooldown_hours = 1,
            min_police = 0,
            daily_limit = 3,
        },
        rewards = {
            money = { type = 'cash', min = 600, max = 1200 },
            rep = { cartel = 10 },
        },
        steps = {
            {
                id = 'step_goto_car',
                title = '寻找目标车辆',
                description = '线人已将目标车辆标记在您的地图上，请前往停车地点。',
                type = 'reach',
                data = { coords = { x = -150.0, y = -1000.0, z = 27.0 }, radius = 15.0 },
            },
            {
                id = 'step_hotwire',
                title = '破解车载 ECU',
                description = '走到车辆身旁，使用电子工具破解中控锁获取点火授权',
                type = 'interact',
                data = {
                    coords = { x = -150.0, y = -1000.0, z = 27.0 },
                    radius = 5.0,
                    duration = 5000,
                    label = '破解车载 ECU 锁',
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_deliver_chop',
                title = '开回拆车厂',
                description = '避开警察，将这辆车安全开回南洛圣都拆车厂。',
                type = 'deliver',
                data = {
                    destCoords = { x = -480.0, y = -1700.0, z = 18.0 },
                    radius = 5.0,
                    label = '拆车厂',
                    vehicleModel = 'sentinel',
                },
            },
            {
                id = 'step_dismantle_door',
                title = '拆解主驾驶门',
                description = '使用电砂轮对车辆左前门进行气割，获取再生材料。',
                type = 'interact',
                data = {
                    coords = { x = -480.0, y = -1700.0, z = 18.0 },
                    radius = 5.0,
                    duration = 4000,
                    label = '气割主车门',
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_dismantle_crush',
                title = '粉碎车辆底盘',
                description = '操作吊机将剩余底盘送入粉碎机，结算报废钢材收益！',
                type = 'interact',
                data = {
                    coords = { x = -475.0, y = -1705.0, z = 18.0 },
                    radius = 5.0,
                    duration = 5000,
                    label = '启动金属粉碎机',
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
        },
    },

    -- ══════════════════════════════════════════════════════════
    -- 🚛 欧卡扩展 — 第 1 批：7 个新运输任务 (v0.8a)
    --
    -- S6f 标定口径（#589）：模板顶层 `travelMin` = 整趟分钟数，quest_econ 直接取它，
    -- 不再按「步骤间直线距离 ÷ 54 km/h」估算。计算口径统一如下：
    --   路线 = 地址池候选地址的期望单程（直线距离均值）× 1.4 绕路系数；
    --          固定目的地的模板用 destCoords 直线距离 × 1.4。
    --   有效速度 = 设计速度 50 km/h × 实测折算系数 0.60 = 30 km/h（8.333 m/s）。
    --   整趟分钟 = 路线 ÷ 30 km/h + 各步 duration 之和 + 25 s 接单/结算固定开销。
    --   `par_min` 只算「绑定完成 → 最后一个交付校验」的交付段（不含返程），向上取整；
    --   `hard_limit_min` = par × 5/3（BuildManifest 的既有默认比例）。
    -- 地址池模板的 destCoords 只是兜底占位，运行时会被 address_pools 里的随机地址替换，
    -- 所以标定必须按池内候选地址的期望值算，不能按兜底坐标算。
    -- ══════════════════════════════════════════════════════════

    -- ==========================================================
    -- 任务 5：ADR 燃油运输 (Lv.4 — 危险品)
    -- ==========================================================
    {
        id = 'euro_fuel_tanker',
        title = 'ADR 燃油运输',
        description = '挂接油罐拖车从港口油库运送航空燃油至佩立托湾加油站。碰撞有泄漏风险，高回报！',
        category = 'logistics',
        level = 4,
        conditions = {
            cooldown_hours = 0,
            min_license = 'heavy',
        },
        vehicle_requirement = {
            allowed_classes = { 10 },
            fallback_model = 'phantom',
            rental_fee_percent = 25,
            rental_deposit = 1500,
        },
        rewards = {
            -- S6f 重平衡：中技能带中位 3,750 $/h × 22.1 min ≈ $1,381。
            money = { type = 'bank', min = 1310, max = 1452 },
            rep = { trucker = 180 },
        },
        -- S6f 标定：paleto_bay_north 7 个候选地址期望单程 10.68 km ÷ 30 km/h
        -- + 交互 17 s + 开销 25 s ≈ 22.1 min。
        travelMin = 22.1,
        logistics_manifest = {
            cargo = 'aviation_fuel',
            units = 1,
            weight_kg = 30000,
            max_weight_kg = 34000,
            class_limits = { [10] = 34000 },
            hazard = 2,
            quality = 100,
            -- S6f：交付段 10.68 km ÷ 30 km/h + 交互 ≈ 21.5 min → par 22；hard = par × 5/3。
            par_min = 22,
            hard_limit_min = 37,
            consignee = 'market',
        },
        -- v0.8: 时效 + 货物损伤配置（time_limit_min 与 manifest.par_min 保持同一口径）
        logistics_ext = {
            time_limit_min = 22,
            early_bonus_pct = 25,
            late_penalty_pct = 10,
            cargo_fragile = true,
            damage_max_penalty_pct = 30,
        },
        -- v0.10: trailer 回收由 placement 节点 + QuestEntityRegistry (on_leave 延迟回收) 管理
        entity_tracking = {
            trailer = {
                bind_step = 'step_hook_tanker_trailer',
                release_step = 'step_unload_fuel',
                detach_countdown_sec = 150,
            },
            truck = {
                bind_step = 'step_bind_tanker',
                require_in_steps = { 'step_deliver_fuel' },
                exit_countdown_sec = 150,
            },
        },
        steps = {
            {
                id = 'step_bind_tanker',
                title = '绑定油罐拖头',
                description = '在港口货运总站签到并验证拖头（或在此处租车，取车点在总站车库）',
                type = 'validator',
                data = {
                    coords = { x = TRUCK_DEPOT.x, y = TRUCK_DEPOT.y, z = TRUCK_DEPOT.z },
                    radius = 25.0,
                    duration = 3000,
                    label = '验证油罐拖头',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10 },
                        fallback_model = 'phantom',
                        rental_fee_percent = 25,
                        rental_deposit = 1500,
                    },
                },
            },
            {
                id = 'step_hook_tanker_trailer',
                title = '挂接油罐拖车',
                description = '油罐拖车已放置在油库空地。请开车前往并倒车挂接。',
                type = 'custom_event',
                data = {
                    event_name = 'trailer_hooked',
                    trailer_model = 'tanker2',
                    spawn_coords = { x = 715.0, y = -2915.0, z = 6.0, heading = 135.0 },
                    backup_coords = {
                        { x = 730.0, y = -2915.0, z = 6.0, heading = 135.0 },
                        { x = 715.0, y = -2930.0, z = 6.0, heading = 135.0 },
                        { x = 700.0, y = -2915.0, z = 6.0, heading = 135.0 },
                    },
                },
            },
            {
                id = 'step_load_fuel',
                title = '装载航空燃油',
                description = '保持挂车连接，在装载区按 E 键灌注燃油',
                type = 'interact',
                data = {
                    coords = { x = 700.0, y = -2900.0, z = 6.0 },
                    radius = 18.0,
                    duration = 6000,
                    label = '灌注航空燃油中...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_deliver_fuel',
                title = '长途运抵目的地',
                description = '驾驶油罐车将燃油运往目的地。注意安全驾驶——碰撞会触发泄漏！',
                type = 'validator',
                data = {
                    address_pool = { pool = 'paleto_bay_north', min_distance = 3000, max_distance = 18000 },
                    radius = 12.0,
                    duration = 3000,
                    label = '油罐交付校验中...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = -700.0, y = -950.0, z = 18.2 },
                        use_bound_vehicle = true,
                        require_trailer = true,
                    },
                },
            },
            {
                id = 'step_unload_fuel',
                title = '卸载燃油',
                description = '将油罐车驶入绿色卸油区，系统自动脱钩回收。油罐将在你离开后消失。',
                type = 'placement',  -- v0.10: 卸货区自动脱钩 + 服务端验证 + on_leave 延迟回收
                data = {
                    dropzone = {
                        relative_to_step = 'step_deliver_fuel',
                        search_radius = { min = 15, max = 40 },
                        zone_radius = 15.0,
                    },
                    action = 'detach_trailer',
                    freeze_on_place = true,
                    invincible_on_place = true,
                    duration = 5000,
                    label = '燃油卸载中...',
                    in_vehicle = true,
                },
            },
        },
    },

    -- ==========================================================
    -- 任务 6：集装箱港运 (Lv.2)
    -- ==========================================================
    {
        id = 'euro_container_haul',
        title = '集装箱港运',
        description = '从洛圣都港口挂接标准 40 英尺集装箱，运往内陆配送中心。目的地随机。',
        category = 'logistics',
        level = 2,
        conditions = {
            cooldown_hours = 0,
            min_license = 'heavy',
        },
        rewards = {
            -- S6f 重平衡：中技能带中位 3,750 $/h × 20.1 min ≈ $1,256。
            money = { type = 'bank', min = 1195, max = 1317 },
            rep = { trucker = 80 },
        },
        -- S6f 标定：sandy_shores_rural 7 个候选地址期望单程 9.73 km ÷ 30 km/h
        -- + 交互 14 s + 开销 25 s ≈ 20.1 min。
        travelMin = 20.1,
        logistics_manifest = {
            cargo = 'container_goods',
            units = 1,
            weight_kg = 24000,
            max_weight_kg = 30000,
            class_limits = { [10] = 30000 },
            hazard = 0,
            quality = 100,
            -- S6f：交付段 9.73 km ÷ 30 km/h + 交互 ≈ 19.6 min → par 20；hard = par × 5/3。
            par_min = 20,
            hard_limit_min = 34,
            consignee = 'market',
        },
        logistics_ext = {
            time_limit_min = 20,
            early_bonus_pct = 15,
            late_penalty_pct = 8,
            cargo_fragile = false,
            damage_max_penalty_pct = 15,
        },
        -- v0.10: trailer 回收由 placement 节点 + QuestEntityRegistry (on_leave 延迟回收) 管理
        entity_tracking = {
            trailer = {
                bind_step = 'step_hook_container',
                release_step = 'step_unload_container',
                detach_countdown_sec = 150,
            },
            truck = {
                bind_step = 'step_bind_container',
                require_in_steps = { 'step_deliver_container' },
                exit_countdown_sec = 150,
            },
        },
        steps = {
            {
                id = 'step_bind_container',
                title = '绑定集装箱拖头',
                description = '在港口货运总站签到并验证拖头（或在此处租车，取车点在总站车库）',
                type = 'validator',
                data = {
                    coords = { x = TRUCK_DEPOT.x, y = TRUCK_DEPOT.y, z = TRUCK_DEPOT.z },
                    radius = 25.0,
                    duration = 3000,
                    label = '验证集装箱拖头',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10 },
                        fallback_model = 'phantom',
                        rental_fee_percent = 20,
                        rental_deposit = 800,
                    },
                },
            },
            {
                id = 'step_hook_container',
                title = '挂接集装箱拖车',
                description = '集装箱拖车已放置在堆场空地。请开车前往并倒车挂接。',
                type = 'custom_event',
                data = {
                    event_name = 'trailer_hooked',
                    trailer_model = 'trailers3',
                    spawn_coords = { x = 820.0, y = -3115.0, z = 6.0, heading = 90.0 },
                    backup_coords = {
                        { x = 835.0, y = -3115.0, z = 6.0, heading = 90.0 },
                        { x = 820.0, y = -3130.0, z = 6.0, heading = 90.0 },
                        { x = 805.0, y = -3115.0, z = 6.0, heading = 90.0 },
                    },
                },
            },
            {
                id = 'step_load_container',
                title = '装载集装箱铅封',
                description = '铅封集装箱并在车内按 E 键完成电子报关。',
                type = 'interact',
                data = {
                    coords = { x = 800.0, y = -3100.0, z = 6.0 },
                    radius = 15.0,
                    duration = 4000,
                    label = '铅封集装箱...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_deliver_container',
                title = '运抵内陆配送中心',
                description = '将集装箱安全送达内陆配送中心。',
                type = 'validator',
                data = {
                    address_pool = { pool = 'sandy_shores_rural', min_distance = 1000, max_distance = 12000 },
                    radius = 12.0,
                    duration = 2500,
                    label = '集装箱交付校验...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = 1200.0, y = -3200.0, z = 4.8 },
                        use_bound_vehicle = true,
                        require_trailer = true,
                    },
                },
            },
            {
                id = 'step_unload_container',
                title = '卸柜交货',
                description = '将货柜驶入绿色卸柜区，系统自动脱钩回收。货柜将在你离开后消失。',
                type = 'placement',  -- v0.10: 卸货区自动脱钩 + 服务端验证 + on_leave 延迟回收
                data = {
                    dropzone = {
                        relative_to_step = 'step_deliver_container',
                        search_radius = { min = 15, max = 40 },
                        zone_radius = 15.0,
                    },
                    action = 'detach_trailer',
                    freeze_on_place = true,
                    invincible_on_place = true,
                    duration = 5000,
                    label = '卸柜交货中...',
                    in_vehicle = true,
                },
            },
        },
    },

    -- ==========================================================
    -- 任务 7：汽车运输专列 (Lv.3)
    -- ==========================================================
    {
        id = 'euro_car_transport',
        title = '汽车运输专列',
        description = '挂接双层汽车运输拖车，将 4 辆新车从洛圣都车仓送往北部经销商。目的地随机。',
        category = 'logistics',
        level = 3,
        conditions = {
            cooldown_hours = 0,
            min_license = 'heavy',
        },
        rewards = {
            -- S6f 重平衡：中技能带中位 3,750 $/h × 19.6 min ≈ $1,225。
            money = { type = 'bank', min = 1165, max = 1285 },
            rep = { trucker = 120 },
        },
        -- S6f 标定：paleto_bay_north 7 个候选地址期望单程 9.44 km ÷ 30 km/h
        -- + 交互 16 s + 开销 25 s ≈ 19.6 min。
        travelMin = 19.6,
        logistics_manifest = {
            cargo = 'vehicles',
            units = 4,
            weight_kg = 8000,
            max_weight_kg = 12000,
            class_limits = { [10] = 12000 },
            hazard = 0,
            quality = 100,
            -- S6f：交付段 9.44 km ÷ 30 km/h + 交互 ≈ 19.0 min → par 20；hard = par × 5/3。
            par_min = 20,
            hard_limit_min = 34,
            consignee = 'market',
        },
        logistics_ext = {
            time_limit_min = 20,
            early_bonus_pct = 20,
            late_penalty_pct = 10,
            cargo_fragile = true,
            damage_max_penalty_pct = 25,
        },
        -- v0.10: trailer 回收由 placement 节点 + QuestEntityRegistry (on_leave 延迟回收) 管理
        entity_tracking = {
            trailer = {
                bind_step = 'step_hook_car_trailer',
                release_step = 'step_unload_cars',
                detach_countdown_sec = 150,
            },
            truck = {
                bind_step = 'step_bind_transporter',
                require_in_steps = { 'step_deliver_cars' },
                exit_countdown_sec = 150,
            },
        },
        steps = {
            {
                id = 'step_bind_transporter',
                title = '绑定汽车运输拖头',
                description = '驾驶半挂拖头进入车仓验证区。',
                type = 'validator',
                data = {
                    coords = { x = 500.0, y = -2000.0, z = 20.0 },
                    radius = 25.0,
                    duration = 3000,
                    label = '验证运输拖头',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10 },
                        fallback_model = 'hauler',
                        rental_fee_percent = 22,
                        rental_deposit = 1000,
                    },
                },
            },
            {
                id = 'step_hook_car_trailer',
                title = '挂接汽车运输拖车',
                description = '双层汽车运输拖车已放置在车仓空地。请开车前往并倒车挂接。',
                type = 'custom_event',
                data = {
                    event_name = 'trailer_hooked',
                    trailer_model = 'tr2',
                    spawn_coords = { x = 515.0, y = -2015.0, z = 20.0, heading = 270.0 },
                    backup_coords = {
                        { x = 515.0, y = -2030.0, z = 20.0, heading = 270.0 },
                        { x = 530.0, y = -2015.0, z = 20.0, heading = 270.0 },
                        { x = 500.0, y = -2015.0, z = 20.0, heading = 270.0 },
                    },
                },
            },
            {
                id = 'step_load_cars',
                title = '装载新车',
                description = '4 辆新车依次驶上拖车。车内按 E 键完成固定。',
                type = 'interact',
                data = {
                    coords = { x = 500.0, y = -2000.0, z = 20.0 },
                    radius = 15.0,
                    duration = 6000,
                    label = '固定新车中...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_deliver_cars',
                title = '运抵经销商',
                description = '驾驶汽车运输车将新车送达经销商。目的地随机。转弯注意车身长度！',
                type = 'validator',
                data = {
                    address_pool = { pool = 'paleto_bay_north', min_distance = 1000, max_distance = 10000 },
                    radius = 12.0,
                    duration = 2500,
                    label = '车辆交付校验...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = -55.0, y = -1100.0, z = 25.4 },
                        use_bound_vehicle = true,
                        require_trailer = true,
                    },
                },
            },
            {
                id = 'step_unload_cars',
                title = '卸载新车',
                description = '将运输车驶入绿色卸车区，系统自动脱钩回收。挂车将在你离开后消失。',
                type = 'placement',  -- v0.10: 卸货区自动脱钩 + 服务端验证 + on_leave 延迟回收
                data = {
                    dropzone = {
                        relative_to_step = 'step_deliver_cars',
                        search_radius = { min = 15, max = 40 },
                        zone_radius = 15.0,
                    },
                    action = 'detach_trailer',
                    freeze_on_place = true,
                    invincible_on_place = true,
                    duration = 5000,
                    label = '新车卸载中...',
                    in_vehicle = true,
                },
            },
        },
    },

    -- ==========================================================
    -- 任务 8：冷链生鲜配送 (Lv.2 — 时效敏感)
    -- ==========================================================
    {
        id = 'euro_refrigerated',
        title = '冷链生鲜配送',
        description = '驾驶冷藏箱货从洛圣都码头冷库运送进口生鲜。超时贬值！目的地随机。',
        category = 'logistics',
        level = 2,
        conditions = {
            cooldown_hours = 0,
            min_license = 'driver',
        },
        rewards = {
            -- S6f 重平衡：中技能带中位 3,750 $/h × 45.0 min ≈ $2,813。
            money = { type = 'bank', min = 2670, max = 2956 },
            rep = { trucker = 60 },
        },
        -- S6f 标定：单程 11.03 km（码头 → 葡萄籽镇）+ 返程 11.10 km，合计 22.13 km
        -- ÷ 30 km/h + 交互 17 s + 开销 25 s ≈ 45.0 min。返程计入 $/h，不计入 par。
        travelMin = 45.0,
        logistics_manifest = {
            cargo = 'fresh_produce',
            units = 1,
            weight_kg = 12000,
            max_weight_kg = 16000,
            class_limits = { [10] = 16000, [11] = 8000 },
            hazard = 1,
            temp_c = -18,
            quality = 100,
            -- S6f：交付段 11.03 km ÷ 30 km/h + 装卸 ≈ 22.2 min → par 23；hard = par × 5/3。
            par_min = 23,
            hard_limit_min = 39,
            consignee = 'market',
        },
        logistics_ext = {
            time_limit_min = 23,
            early_bonus_pct = 30,
            late_penalty_pct = 15,
            cargo_fragile = true,
            damage_max_penalty_pct = 20,
        },
        steps = {
            {
                id = 'step_bind_reefer',
                title = '绑定冷藏箱货',
                description = '在港口货运总站签到并验证拖头（或在此处租车，取车点在总站车库）',
                type = 'validator',
                data = {
                    coords = { x = TRUCK_DEPOT.x, y = TRUCK_DEPOT.y, z = TRUCK_DEPOT.z },
                    radius = 20.0,
                    duration = 3000,
                    label = '验证冷藏箱货',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10, 11 },
                        fallback_model = 'benson',
                        rental_fee_percent = 18,
                        rental_deposit = 500,
                    },
                },
            },
            {
                id = 'step_load_produce',
                title = '装载进口生鲜',
                description = '在冷库装载区按 E 键装载温控生鲜货物。',
                type = 'interact',
                data = {
                    coords = { x = 1000.0, y = -3000.0, z = 6.0 },
                    radius = 15.0,
                    duration = 5000,
                    label = '装载温控货物...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_deliver_produce',
                title = '急送葡萄籽镇',
                description = '⏱ 时效运输！15 分钟内送达葡萄籽镇农贸市场。超时将逐分钟扣款！',
                type = 'validator',
                data = {
                    coords = { x = 2100.0, y = 4800.0, z = 41.0 },
                    radius = 10.0,
                    duration = 2000,
                    label = '生鲜交付校验...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = 2100.0, y = 4800.0, z = 41.0 },
                        use_bound_vehicle = true,
                    },
                },
            },
            {
                id = 'step_unload_produce',
                title = '卸货签收',
                description = '车内按 E 键完成卸货与冷链签收单。',
                type = 'interact',
                data = {
                    coords = { x = 2100.0, y = 4800.0, z = 41.0 },
                    radius = 10.0,
                    duration = 4000,
                    label = '卸货签收中...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_return_reefer',
                title = '归还租赁箱货',
                description = '租用箱货开回码头退押金，私家车直接完成。',
                type = 'validator',
                data = {
                    coords = { x = 970.0, y = -3050.0, z = 6.0 },
                    radius = 15.0,
                    duration = 3000,
                    label = '归还租赁箱货',
                    in_vehicle = true,
                    validator_id = 'validate_rental_cleanup',
                    validator_data = {
                        returnCoords = { x = 970.0, y = -3050.0, z = 6.0 },
                    },
                },
            },
        },
    },

    -- ==========================================================
    -- 任务 9：超大件工程运输 (Lv.5 — 最高难度)
    -- ==========================================================
    {
        id = 'euro_oversized_construction',
        title = '超大件工程运输',
        description = '挂接重型平板拖车，运送特大桥梁预制梁段至山区水坝工地。需要警车护送。',
        category = 'logistics',
        level = 5,
        conditions = {
            cooldown_hours = 0,
            min_license = 'heavy',
        },
        rewards = {
            -- S6f 重平衡：这趟天生超载 20 t，中位罚款 ≈ 20 t × 6.0 km × $3 ≈ $360（S6c）。
            -- 毛收入按 4,850 $/h × 12.8 min ≈ $1,035；扣掉中位罚款后净额 ≈ 3,170 $/h，
            -- 仍在中技能带内（毛 $/h 贴近带上沿是这条的已知代价，不是漏标定）。
            money = { type = 'bank', min = 985, max = 1085 },
            rep = { trucker = 250 },
        },
        -- S6f 标定：sandy_shores_rural 6 个满足 ≥3 km 的候选地址期望单程 6.04 km
        -- ÷ 30 km/h + 交互 20 s + 开销 25 s ≈ 12.8 min。
        travelMin = 12.8,
        logistics_manifest = {
            cargo = 'bridge_beam',
            units = 1,
            weight_kg = 80000,
            -- 超大件：80 t 货对 60 t 法定载重 —— 这趟天生超载 20 t，罚款是已知成本。
            max_weight_kg = 60000,
            class_limits = { [10] = 60000 },
            -- S6f 护栏豁免：设计内超载（罚款照扣），不是载重上限配错。
            overload_allowed = true,
            hazard = 0,
            quality = 100,
            -- S6f：交付段 6.04 km ÷ 30 km/h + 吊装交互 ≈ 12.3 min → par 13；hard = par × 5/3。
            par_min = 13,
            hard_limit_min = 22,
            consignee = 'market',
        },
        logistics_ext = {
            time_limit_min = 13,
            early_bonus_pct = 20,
            late_penalty_pct = 10,
            cargo_fragile = true,
            damage_max_penalty_pct = 35,
        },
        -- v0.10: trailer 回收由 placement 节点 + QuestEntityRegistry (on_leave 延迟回收) 管理
        entity_tracking = {
            trailer = {
                bind_step = 'step_hook_oversized_trailer',
                release_step = 'step_unload_beam',
                detach_countdown_sec = 150,
            },
            truck = {
                bind_step = 'step_bind_oversized',
                require_in_steps = { 'step_deliver_beam' },
                exit_countdown_sec = 150,
            },
        },
        steps = {
            {
                id = 'step_bind_oversized',
                title = '绑定重型拖头',
                description = '驾驶半挂拖头进入市区工场验证区。自有拖头享受 100% 收益。',
                type = 'validator',
                data = {
                    coords = { x = 600.0, y = -200.0, z = 35.0 },
                    radius = 25.0,
                    duration = 3000,
                    label = '验证重型拖头',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10 },
                        fallback_model = 'phantom',
                        rental_fee_percent = 28,
                        rental_deposit = 2000,
                    },
                },
            },
            {
                id = 'step_hook_oversized_trailer',
                title = '挂接超大件平板拖车',
                description = '重型平板拖车已放置在工场空地。请开车前往并倒车挂接。',
                type = 'custom_event',
                data = {
                    event_name = 'trailer_hooked',
                    trailer_model = 'trailers3',
                    spawn_coords = { x = 615.0, y = -215.0, z = 35.0, heading = 225.0 },
                    backup_coords = {
                        { x = 600.0, y = -215.0, z = 35.0, heading = 225.0 },
                        { x = 615.0, y = -230.0, z = 35.0, heading = 225.0 },
                        { x = 630.0, y = -215.0, z = 35.0, heading = 225.0 },
                    },
                },
            },
            {
                id = 'step_load_beam',
                title = '吊装桥梁预制梁段',
                description = '起重机吊装 40 米预制梁段到平板拖车上。车内按 E 键固定。',
                type = 'interact',
                data = {
                    coords = { x = 600.0, y = -200.0, z = 35.0 },
                    radius = 18.0,
                    duration = 8000,
                    label = '吊装固定梁段中...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_deliver_beam',
                title = '重载运输到山区工地',
                description = '拖带 80 吨超大件运往山区工地。目的地随机。限速行驶，注意转弯！',
                type = 'validator',
                data = {
                    address_pool = { pool = 'sandy_shores_rural', min_distance = 3000, max_distance = 15000 },
                    radius = 15.0,
                    duration = 3000,
                    label = '超大件交付校验...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = 250.0, y = -1350.0, z = 30.9 },
                        use_bound_vehicle = true,
                        require_trailer = true,
                    },
                },
            },
            {
                id = 'step_unload_beam',
                title = '脱钩交货',
                description = '将超大件拖车驶入绿色卸货区，系统自动脱钩回收。挂车将在你离开后消失。',
                type = 'placement',  -- v0.10: 卸货区自动脱钩 + 服务端验证 + on_leave 延迟回收
                data = {
                    dropzone = {
                        relative_to_step = 'step_deliver_beam',
                        search_radius = { min = 15, max = 40 },
                        zone_radius = 15.0,
                    },
                    action = 'detach_trailer',
                    freeze_on_place = true,
                    invincible_on_place = true,
                    duration = 6000,
                    label = '脱钩验收中...',
                    in_vehicle = true,
                },
            },
        },
    },

    -- ==========================================================
    -- 任务 10：原木山运 (Lv.2 — 自然风光路线)
    -- ==========================================================
    {
        id = 'euro_timber_haul',
        title = '原木山运',
        description = '从佩立托森林锯木厂挂接原木拖车运送木材。目的地随机。',
        category = 'logistics',
        level = 2,
        conditions = {
            cooldown_hours = 0,
            min_license = 'heavy',
        },
        rewards = {
            -- S6f 重平衡：中技能带中位 3,750 $/h × 22.4 min ≈ $1,400。
            money = { type = 'bank', min = 1330, max = 1470 },
            rep = { trucker = 70 },
        },
        -- S6f 标定：port_logistics 7 个候选地址期望单程 10.88 km ÷ 30 km/h
        -- + 交互 14 s + 开销 25 s ≈ 22.4 min。
        travelMin = 22.4,
        logistics_manifest = {
            cargo = 'timber',
            units = 1,
            weight_kg = 25000,
            max_weight_kg = 30000,
            class_limits = { [10] = 30000 },
            hazard = 0,
            quality = 100,
            -- S6f：交付段 10.88 km ÷ 30 km/h + 交互 ≈ 21.9 min → par 22；hard = par × 5/3。
            par_min = 22,
            hard_limit_min = 37,
            consignee = 'market',
        },
        logistics_ext = {
            time_limit_min = 22,
            early_bonus_pct = 15,
            late_penalty_pct = 8,
            cargo_fragile = false,
            damage_max_penalty_pct = 15,
        },
        -- v0.10: trailer 回收由 placement 节点 + QuestEntityRegistry (on_leave 延迟回收) 管理
        entity_tracking = {
            trailer = {
                bind_step = 'step_hook_timber_trailer',
                release_step = 'step_unload_timber',
                detach_countdown_sec = 150,
            },
            truck = {
                bind_step = 'step_bind_timber',
                require_in_steps = { 'step_deliver_timber' },
                exit_countdown_sec = 150,
            },
        },
        steps = {
            {
                id = 'step_bind_timber',
                title = '绑定原木拖头',
                description = '驾驶半挂拖头进入锯木厂验证区。',
                type = 'validator',
                data = {
                    coords = { x = -600.0, y = 5600.0, z = 30.0 },
                    radius = 25.0,
                    duration = 3000,
                    label = '验证原木拖头',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10 },
                        fallback_model = 'phantom',
                        rental_fee_percent = 20,
                        rental_deposit = 800,
                    },
                },
            },
            {
                id = 'step_hook_timber_trailer',
                title = '挂接原木拖车',
                description = '原木拖车已放置在锯木厂空地。请开车前往并倒车挂接。',
                type = 'custom_event',
                data = {
                    event_name = 'trailer_hooked',
                    trailer_model = 'trailerlogs',
                    spawn_coords = { x = -585.0, y = 5615.0, z = 30.0, heading = 45.0 },
                    backup_coords = {
                        { x = -570.0, y = 5615.0, z = 30.0, heading = 45.0 },
                        { x = -585.0, y = 5600.0, z = 30.0, heading = 45.0 },
                        { x = -600.0, y = 5615.0, z = 30.0, heading = 45.0 },
                    },
                },
            },
            {
                id = 'step_load_timber',
                title = '捆扎原木',
                description = '车内按 E 键完成原木捆扎与安全检查。',
                type = 'interact',
                data = {
                    coords = { x = -600.0, y = 5600.0, z = 30.0 },
                    radius = 15.0,
                    duration = 4000,
                    label = '捆扎原木中...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_deliver_timber',
                title = '运抵洛圣都港口',
                description = '沿山路将原木运往洛圣都港口集装箱码头。',
                type = 'validator',
                data = {
                    address_pool = { pool = 'port_logistics', min_distance = 1500, max_distance = 12000 },
                    radius = 12.0,
                    duration = 2500,
                    label = '原木交付校验...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = -560.0, y = 5300.0, z = 69.2 },
                        use_bound_vehicle = true,
                        require_trailer = true,
                    },
                },
            },
            {
                id = 'step_unload_timber',
                title = '卸木交货',
                description = '将原木拖车驶入绿色卸货区，系统自动脱钩回收。挂车将在你离开后消失。',
                type = 'placement',  -- v0.10: 卸货区自动脱钩 + 服务端验证 + on_leave 延迟回收
                data = {
                    dropzone = {
                        relative_to_step = 'step_deliver_timber',
                        search_radius = { min = 15, max = 40 },
                        zone_radius = 15.0,
                    },
                    action = 'detach_trailer',
                    freeze_on_place = true,
                    invincible_on_place = true,
                    duration = 5000,
                    label = '卸木报关中...',
                    in_vehicle = true,
                },
            },
        },
    },

    -- ══════════════════════════════════════════════════════════
    -- 🚛 S6d 分档合同（epic #587）：身份（trucker 四档）解锁，不在存量 9 条上加门槛
    --
    --   阈值 = 已拍板 0/250/1000/2500 ÷ rep_gain.trucker 0.6：417 / 1,667 / 4,167
    --   运费系数 ×1.05 / ×1.10 / ×1.15 在**接单时**快照进 manifest（server/quest_logistics_tiers.lua）。
    --   三条都进 tools/dev/quest_econ.py 受闸，$/h 落在中技能带。
    -- ══════════════════════════════════════════════════════════

    -- ==========================================================
    -- 任务 12：熟练档 — 冷链专线（医药温控）
    -- ==========================================================
    {
        id = 'euro_v2_reefer',
        title = '冷链专线 · 医药温控',
        description = '熟练货运司机的温控专线：从码头冷库装运医药冷链，全程保持 -18°C 送往佩立托湾诊所。',
        category = 'logistics',
        level = 3,
        logistics_tier = 'journeyman',
        conditions = {
            cooldown_hours = 0,
            min_license = 'driver',
        },
        vehicle_requirement = {
            allowed_classes = { 10, 11 },
            fallback_model = 'benson',
            rental_fee_percent = 18,
            rental_deposit = 500,
        },
        rewards = {
            -- S6f 重平衡：中技能带中位 3,750 $/h × 26.4 min ≈ $1,650（熟练档 ×1.05 另乘）。
            money = { type = 'bank', min = 1570, max = 1730 },
            rep = { trucker = 90 },
        },
        -- S6f 标定：码头冷库 → 佩立托湾诊所 12.89 km ÷ 30 km/h
        -- + 交互 14 s + 开销 25 s ≈ 26.4 min。
        travelMin = 26.4,
        logistics_manifest = {
            cargo = 'frozen_goods',
            units = 1,
            weight_kg = 14000,
            max_weight_kg = 18000,
            class_limits = { [10] = 18000, [11] = 9000 },
            hazard = 1,
            temp_c = -18,
            quality = 100,
            -- S6f：交付段 12.89 km ÷ 30 km/h + 装卸 ≈ 25.9 min → par 26；hard = par × 5/3。
            par_min = 26,
            hard_limit_min = 44,
            consignee = 'market',
        },
        steps = {
            {
                id = 'step_v2r_bind',
                title = '绑定冷链箱货',
                description = '在港口货运总站签到并验证拖头（或在此处租车，取车点在总站车库）',
                type = 'validator',
                data = {
                    coords = { x = TRUCK_DEPOT.x, y = TRUCK_DEPOT.y, z = TRUCK_DEPOT.z },
                    radius = 20.0,
                    duration = 3000,
                    label = '验证冷链箱货',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10, 11 },
                        fallback_model = 'benson',
                        rental_fee_percent = 18,
                        rental_deposit = 500,
                    },
                },
            },
            {
                id = 'step_v2r_load',
                title = '装载医药冷链',
                description = '在冷库装载区按 E 键装载温控医药，检查温控机组是否运转。',
                type = 'interact',
                data = {
                    coords = { x = 1000.0, y = -3000.0, z = 6.0 },
                    radius = 15.0,
                    duration = 5000,
                    label = '装载医药冷链...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_v2r_deliver',
                title = '温控运抵佩立托湾',
                description = '保持 -18°C 驶往佩立托湾诊所。碰撞会破坏温控，收货方按品质扣款。',
                type = 'validator',
                data = {
                    coords = { x = -400.0, y = 6100.0, z = 31.0 },
                    radius = 12.0,
                    duration = 2000,
                    label = '冷链交付校验中...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = -400.0, y = 6100.0, z = 31.0 },
                        use_bound_vehicle = true,
                    },
                },
            },
            {
                id = 'step_v2r_unload',
                title = '冷链签收',
                description = '车内按 E 键完成温控交接与冷链签收单。',
                type = 'interact',
                data = {
                    coords = { x = -400.0, y = 6100.0, z = 31.0 },
                    radius = 10.0,
                    duration = 4000,
                    label = '冷链签收中...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
        },
    },

    -- ==========================================================
    -- 任务 13：专家档 — 危险品专线（需 hazmat 许可）
    -- ==========================================================
    {
        id = 'euro_v2_hazmat',
        title = '危险品专线 · 化工槽罐',
        description = '专家货运司机的危险品专线：挂接化工槽罐从港口油库运往桑迪海岸。必须持危险品运输许可。',
        category = 'logistics',
        level = 4,
        logistics_tier = 'expert',
        conditions = {
            cooldown_hours = 0,
            min_license = 'heavy',
        },
        vehicle_requirement = {
            allowed_classes = { 10 },
            fallback_model = 'phantom',
            rental_fee_percent = 25,
            rental_deposit = 1500,
        },
        rewards = {
            -- S6f 重平衡：中技能带中位 3,750 $/h × 18.1 min ≈ $1,131（专家档 ×1.10 另乘）。
            money = { type = 'bank', min = 1075, max = 1187 },
            rep = { trucker = 150 },
        },
        -- S6f 标定：港口油库 → 桑迪海岸 8.71 km ÷ 30 km/h
        -- + 交互 18 s + 开销 25 s ≈ 18.1 min。
        travelMin = 18.1,
        logistics_manifest = {
            cargo = 'hazmat_chemicals',
            units = 1,
            weight_kg = 28000,
            max_weight_kg = 32000,
            class_limits = { [10] = 32000 },
            hazard = 2,
            quality = 100,
            -- S6f：交付段 8.71 km ÷ 30 km/h + 装卸 ≈ 17.6 min → par 18；hard = par × 5/3。
            par_min = 18,
            hard_limit_min = 30,
            consignee = 'market',
        },
        entity_tracking = {
            trailer = {
                bind_step = 'step_v2h_hook',
                release_step = 'step_v2h_unload',
                detach_countdown_sec = 150,
            },
            truck = {
                bind_step = 'step_v2h_bind',
                require_in_steps = { 'step_v2h_deliver' },
                exit_countdown_sec = 150,
            },
        },
        steps = {
            {
                id = 'step_v2h_bind',
                title = '绑定危险品拖头',
                description = '在港口货运总站签到并验证拖头（或在此处租车，取车点在总站车库）',
                type = 'validator',
                data = {
                    coords = { x = TRUCK_DEPOT.x, y = TRUCK_DEPOT.y, z = TRUCK_DEPOT.z },
                    radius = 25.0,
                    duration = 3000,
                    label = '验证危险品拖头',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10 },
                        fallback_model = 'phantom',
                        rental_fee_percent = 25,
                        rental_deposit = 1500,
                    },
                },
            },
            {
                id = 'step_v2h_hook',
                title = '挂接化工槽罐',
                description = '化工槽罐已放置在油库空地。请开车前往并倒车挂接。',
                type = 'custom_event',
                data = {
                    event_name = 'trailer_hooked',
                    trailer_model = 'tanker2',
                    spawn_coords = { x = 715.0, y = -2915.0, z = 6.0, heading = 135.0 },
                    backup_coords = {
                        { x = 730.0, y = -2915.0, z = 6.0, heading = 135.0 },
                        { x = 715.0, y = -2930.0, z = 6.0, heading = 135.0 },
                        { x = 700.0, y = -2915.0, z = 6.0, heading = 135.0 },
                    },
                },
            },
            {
                id = 'step_v2h_load',
                title = '装载危险化学品',
                description = '保持挂车连接，在装载区按 E 键灌装危险化学品，确认接地与警示标志。',
                type = 'interact',
                data = {
                    coords = { x = 700.0, y = -2900.0, z = 6.0 },
                    radius = 18.0,
                    duration = 6000,
                    label = '灌装危险化学品...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_v2h_deliver',
                title = '运抵桑迪海岸',
                description = '拖带化工槽罐驶往桑迪海岸。危险品运输碰撞会污染货物，务必平稳驾驶。',
                type = 'validator',
                data = {
                    coords = { x = 1700.0, y = 3200.0, z = 40.0 },
                    radius = 12.0,
                    duration = 3000,
                    label = '危险品交付校验中...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = 1700.0, y = 3200.0, z = 40.0 },
                        use_bound_vehicle = true,
                        require_trailer = true,
                    },
                },
            },
            {
                id = 'step_v2h_unload',
                title = '脱钩交接危化品',
                description = '将槽罐驶入绿色卸货区，系统自动脱钩回收。槽罐将在你离开后消失。',
                type = 'placement',
                data = {
                    dropzone = {
                        relative_to_step = 'step_v2h_deliver',
                        search_radius = { min = 15, max = 40 },
                        zone_radius = 15.0,
                    },
                    action = 'detach_trailer',
                    freeze_on_place = true,
                    invincible_on_place = true,
                    duration = 6000,
                    label = '危化品交接中...',
                    in_vehicle = true,
                },
            },
        },
    },

    -- ==========================================================
    -- 任务 14：资深档 — 黑市货源（罚没物资，consignee = police_seized）
    -- ==========================================================
    {
        id = 'euro_v2_blackmarket',
        title = '黑市货源 · 罚没物资转运',
        description = '资深货运司机的黑市货源：把罚没物资从港口货场转运到城外仓库。按黑市价结算，但会进入路检关注名单。',
        category = 'logistics',
        level = 5,
        logistics_tier = 'master',
        -- S6e：只有黑市单允许被劫（另有 consignee=police_seized 的兜底判定）。
        -- 存量 9 条 + euro_v2_reefer 等 PVE 单不写这个字段 = 默认 false。
        hijackable = true,
        conditions = {
            cooldown_hours = 0,
            min_license = 'heavy',
        },
        vehicle_requirement = {
            allowed_classes = { 10 },
            fallback_model = 'phantom',
            rental_fee_percent = 25,
            rental_deposit = 1500,
        },
        rewards = {
            -- S6f 重平衡：中技能带中位 3,750 $/h × 23.4 min ≈ $1,463（资深档 ×1.15 另乘；
            -- police_seized 的 1.5× 黑市价是风险溢价，不进受闸口径）。
            money = { type = 'bank', min = 1390, max = 1536 },
            rep = { trucker = 220 },
        },
        -- S6f 标定：港口货场 → 城外仓库 11.34 km ÷ 30 km/h
        -- + 交互 18 s + 开销 25 s ≈ 23.4 min。
        travelMin = 23.4,
        logistics_manifest = {
            cargo = 'seized_goods',
            units = 1,
            weight_kg = 18000,
            max_weight_kg = 22000,
            class_limits = { [10] = 22000 },
            hazard = 0,
            quality = 100,
            -- S6f：交付段 11.34 km ÷ 30 km/h + 装卸 ≈ 22.8 min → par 23；hard = par × 5/3。
            par_min = 23,
            hard_limit_min = 39,
            consignee = 'police_seized',
        },
        entity_tracking = {
            trailer = {
                bind_step = 'step_v2b_hook',
                release_step = 'step_v2b_unload',
                detach_countdown_sec = 150,
            },
            truck = {
                bind_step = 'step_v2b_bind',
                require_in_steps = { 'step_v2b_deliver' },
                exit_countdown_sec = 150,
            },
        },
        steps = {
            {
                id = 'step_v2b_bind',
                title = '绑定黑市拖头',
                description = '在港口货运总站签到并验证拖头（或在此处租车，取车点在总站车库）',
                type = 'validator',
                data = {
                    coords = { x = TRUCK_DEPOT.x, y = TRUCK_DEPOT.y, z = TRUCK_DEPOT.z },
                    radius = 25.0,
                    duration = 3000,
                    label = '验证黑市拖头',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10 },
                        fallback_model = 'phantom',
                        rental_fee_percent = 25,
                        rental_deposit = 1500,
                    },
                },
            },
            {
                id = 'step_v2b_hook',
                title = '挂接罚没物资拖车',
                description = '罚没物资拖车已放置在货场角落。请开车前往并倒车挂接。',
                type = 'custom_event',
                data = {
                    event_name = 'trailer_hooked',
                    trailer_model = 'trailers3',
                    spawn_coords = { x = 820.0, y = -3115.0, z = 6.0, heading = 90.0 },
                    backup_coords = {
                        { x = 835.0, y = -3115.0, z = 6.0, heading = 90.0 },
                        { x = 820.0, y = -3130.0, z = 6.0, heading = 90.0 },
                        { x = 805.0, y = -3115.0, z = 6.0, heading = 90.0 },
                    },
                },
            },
            {
                id = 'step_v2b_load',
                title = '装载罚没物资',
                description = '车内按 E 键完成罚没物资的铅封与清点，不要留下任何单据。',
                type = 'interact',
                data = {
                    coords = { x = 800.0, y = -3100.0, z = 6.0 },
                    radius = 15.0,
                    duration = 6000,
                    label = '铅封罚没物资...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_v2b_deliver',
                title = '运抵城外仓库',
                description = '拖带罚没物资驶往城外仓库。小心路检——这批货的终点是警局证物仓。',
                type = 'validator',
                data = {
                    coords = { x = 1700.0, y = 4900.0, z = 42.0 },
                    radius = 12.0,
                    duration = 3000,
                    label = '黑市交付校验中...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = 1700.0, y = 4900.0, z = 42.0 },
                        use_bound_vehicle = true,
                        require_trailer = true,
                    },
                },
            },
            {
                id = 'step_v2b_unload',
                title = '脱钩交货',
                description = '将拖车驶入绿色卸货区，系统自动脱钩回收。货会直接进警局证物仓。',
                type = 'placement',
                data = {
                    dropzone = {
                        relative_to_step = 'step_v2b_deliver',
                        search_radius = { min = 15, max = 40 },
                        zone_radius = 15.0,
                    },
                    action = 'detach_trailer',
                    freeze_on_place = true,
                    invincible_on_place = true,
                    duration = 6000,
                    label = '黑市交货中...',
                    in_vehicle = true,
                },
            },
        },
    },

    -- ==========================================================
    -- 任务 11：多站经停快递 (Lv.1 — 新手入门)
    -- 坐标来源: qb-shops GO Postal HQ (69.09,127.68,79.21) + dream-postal 真实送件点
    -- ==========================================================
    {
        id = 'euro_multi_stop_courier',
        title = '多站经停快递',
        description = '从好麦坞 GO Postal 总部出发，经 Alta→Pillbox→Mission Row 三站送达。新手入门。',
        category = 'logistics',
        level = 1,
        required_tags = { role = 'civilian' },
        conditions = {
            cooldown_hours = 0,
            min_license = 'driver',
        },
        vehicle_requirement = {
            allowed_classes = { 10, 11 },
            fallback_model = 'boxville',
            rental_fee_percent = 10,
            rental_deposit = 300,
        },
        rewards = {
            -- S6f 重平衡：低技能带中位 2,100 $/h × 3.3 min ≈ $116。
            money = { type = 'bank', min = 110, max = 122 },
            rep = { trucker = 30 },
        },
        -- S6f 标定：三站环线去程 0.64 km + 返程 0.59 km = 1.22 km ÷ 30 km/h
        -- + 交互 25 s + 开销 25 s ≈ 3.3 min。返程计入 $/h，不计入 par。
        travelMin = 3.3,
        logistics_manifest = {
            cargo = 'parcels',
            units = 3,
            weight_kg = 300,
            max_weight_kg = 3000,
            class_limits = { [10] = 3000, [11] = 3000 },
            hazard = 0,
            quality = 100,
            -- S6f：交付段（绑定 → Mission Row 第三站）0.64 km ÷ 30 km/h + 三站交互 ≈ 1.6 min → par 2。
            par_min = 2,
            hard_limit_min = 4,
            consignee = 'market',
        },
        logistics_ext = {
            time_limit_min = 2,
            early_bonus_pct = 10,
            late_penalty_pct = 5,
            cargo_fragile = false,
            damage_max_penalty_pct = 10,
        },
        steps = {
            {
                id = 'step_bind_courier',
                title = '绑定快递箱货',
                description = '驾驶箱式货车进入好麦坞 GO Postal 总部验证区。新手建议租车起步。',
                type = 'validator',
                data = {
                    coords = { x = 69.09, y = 127.68, z = 79.21 },
                    radius = 20.0,
                    duration = 3000,
                    label = '验证箱式货车',
                    in_vehicle = true,
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = {
                        allowed_classes = { 10, 11 },
                        fallback_model = 'boxville',
                        rental_fee_percent = 10,
                        rental_deposit = 300,
                    },
                },
            },
            {
                id = 'step_load_parcels',
                title = '装载快递包裹',
                description = '在 GO Postal 装载区按 E 键装载三站快递包裹。',
                type = 'interact',
                data = {
                    coords = { x = 69.09, y = 127.68, z = 79.21 },
                    radius = 15.0,
                    duration = 4000,
                    label = '装载快递包裹...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_stop_1',
                title = '第一站：Alta 公寓区',
                description = '送达 Alta 街区收件人 (近军团广场)',
                type = 'validator',
                data = {
                    coords = { x = 207.21, y = -85.17, z = 69.17 },
                    radius = 8.0,
                    duration = 2000,
                    label = 'Alta 签收中...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = 207.21, y = -85.17, z = 69.17 },
                        use_bound_vehicle = true,
                    },
                },
            },
            {
                id = 'step_drop_1',
                title = '卸货第一站',
                description = '车内按 E 键完成 Alta 区卸货。',
                type = 'interact',
                data = {
                    coords = { x = 207.21, y = -85.17, z = 69.17 },
                    radius = 8.0,
                    duration = 3000,
                    label = 'Alta 卸货...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_stop_2',
                title = '第二站：Pillbox Hill 诊所',
                description = '送达 Pillbox Hill 医疗区收件人 (近中央医院)',
                type = 'validator',
                data = {
                    coords = { x = 319.95, y = -121.57, z = 68.35 },
                    radius = 8.0,
                    duration = 2000,
                    label = 'Pillbox 签收中...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = 319.95, y = -121.57, z = 68.35 },
                        use_bound_vehicle = true,
                    },
                },
            },
            {
                id = 'step_drop_2',
                title = '卸货第二站',
                description = '车内按 E 键完成 Pillbox Hill 卸货。',
                type = 'interact',
                data = {
                    coords = { x = 319.95, y = -121.57, z = 68.35 },
                    radius = 8.0,
                    duration = 3000,
                    label = 'Pillbox 卸货...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_stop_3',
                title = '第三站：Mission Row 警局区',
                description = '送达 Mission Row 写字楼收件人 (近洛圣都警局总部)',
                type = 'validator',
                data = {
                    coords = { x = 330.25, y = -202.46, z = 54.09 },
                    radius = 8.0,
                    duration = 2000,
                    label = 'Mission Row 签收中...',
                    in_vehicle = true,
                    validator_id = 'validate_delivery_arrival',
                    validator_data = {
                        destCoords = { x = 330.25, y = -202.46, z = 54.09 },
                        use_bound_vehicle = true,
                    },
                },
            },
            {
                id = 'step_drop_3',
                title = '卸货最后一站',
                description = '车内按 E 键完成最后一站卸货，返回 GO Postal 总部。',
                type = 'interact',
                data = {
                    coords = { x = 330.25, y = -202.46, z = 54.09 },
                    radius = 8.0,
                    duration = 3000,
                    label = 'Mission Row 卸货...',
                    in_vehicle = true,
                    animDict = 'anim@amb@clubhouse@tutorial@bkr_tut_ig3@',
                    animName = 'machinic_loop_mechandplayer',
                },
            },
            {
                id = 'step_return_courier',
                title = '返回 GO Postal 总部',
                description = '驶回好麦坞 GO Postal 总部签退。租用车辆在此退还。',
                type = 'validator',
                data = {
                    coords = { x = 69.09, y = 127.68, z = 79.21 },
                    radius = 15.0,
                    duration = 3000,
                    label = '归还租赁箱货',
                    in_vehicle = true,
                    validator_id = 'validate_rental_cleanup',
                    validator_data = {
                        returnCoords = { x = 69.09, y = 127.68, z = 79.21 },
                    },
                },
            },
        },
    },
}
