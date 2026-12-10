-- fxmanifest.lua — custom-quest 通用任务系统
--
-- v0.7.0 — 数据驱动的通用任务基础设施（增强版）
--
-- 核心能力:
--   - 任务状态机 (Not Started → In Progress → Step N → Completed/Failed)
--   - 6 种步骤类型 (reach / collect / script_trigger / custom_event / validator / reward)
--   - 外部脚本联动 API (OnCustomEvent / CompleteStep / RegisterStepValidator / TriggerQuest)
--   - 纵深安全防御 (Nonce Token / Rate Limit / 顺序强制 / 距离校验 / 速度检测 / 全局熔断)
--   - PolyZone 自动 reach 检测 + 客户端重连恢复
--   - 外部配置文件 (config/quests/*.lua)
--   - 步骤事件广播 + 自定义事件反向索引
--
-- 设计原则: 模块化·高性能·安全·可拓展

fx_version 'cerulean'
game 'gta5'
lua54 'yes'
author 'T-City Lite'
description 'Data-driven quest/mission system with state machine, security guards, and external script API'
version '0.7.0'

-- v0.7.0: 声明外部任务配置文件（使其可通过 LoadResourceFile 访问）
ui_page 'html/vendor.html'

files {
    'config/quests/quest_miner.lua',
    'config/quests/quest_chain_miner.lua',
    'config/quests/quest_logistics.lua',
    'config/quests/quest_hotdog.lua',      -- 热狗正式班次：租车 → 摆摊 → 做/卖 → 还车（#476）
    'config/quests/hotdog_roads.json',
    'config/quests/bus_stops.json',      -- 原版 49 个公交站台（DurtyFree 数据转储），bus 站点出处      -- 生成物：摆摊「挡车道」判据用的路面点（tools/dev/booth_roads.py）
    'config/quests/quest_cartel_initiation.lua',
    'config/quests/quest_cartel_drug_run.lua',
    'config/quests/quest_chain_cartel.lua',
    -- v1.0.0: 乐高积木模板
    'config/quests/lego/bank_escort.lua',
    -- P2: 驾考 + 飞行 + 公共服务 + 民航 + 市井商业
    'config/quests/quest_driver_exam.lua',
    'config/quests/quest_pilot_exam.lua',
    'config/quests/quest_public_services.lua',   -- taxi_fare 旧壳（deprecated，不进 catalog）
    'config/quests/taxi_shift.lua',              -- S4 #480：玩家乘客出租车班次
    'config/quests/quest_garbage.lua',
    'config/quests/quest_bus.lua',
    'config/quests/quest_legal_aviation.lua',
    'config/quests/quest_civilian_misc.lua',
    -- v0.8b: 配送地址池
    'config/quests/address_pools.lua',
    -- v0.7 story-engine: 三个序章
    'config/quests/quest_cartel_ch1_first_blood.lua',
    'config/quests/quest_police_ch1_first_shift.lua',
    'config/quests/quest_civilian_ch1_first_dollar.lua',
    -- v0.7 story-engine: Cartel 线 Ch1-Ch3
    'config/quests/quest_cartel_ch2_territory_war.lua',
    'config/quests/quest_cartel_ch3_empire_shadow.lua',
    'config/quests/quest_cartel_ch4_benevolent_king.lua',
    'config/quests/quest_cartel_ch4_fugitive.lua',
    'config/quests/quest_cartel_ch4_tyrant.lua',
    -- v0.7 story-engine: Police 线 Ch1-Ch3
    'config/quests/quest_police_ch2_corruption_web.lua',
    'config/quests/quest_police_ch3_abyss.lua',
    'config/quests/quest_police_ch4_hero.lua',
    'config/quests/quest_police_ch4_silent_guardian.lua',
    'config/quests/quest_police_ch4_martyr.lua',
    -- v0.7 story-engine: Civilian 线 Ch1-Ch3
    'config/quests/quest_civilian_ch2_startup_struggle.lua',
    'config/quests/quest_civilian_ch3_cost_of_empire.lua',
    'config/quests/quest_civilian_ch4_mogul.lua',
    'config/quests/quest_civilian_ch4_artisan.lua',
    'config/quests/quest_civilian_ch4_survivor.lua',

    'fonts/hotdog_ui.ttf',   -- 中文字形子集（GTA 原生字体没有 CJK，见 tools/dev/build_quest_font.py）

    'html/vendor.html',   -- 摊位/报价/购买菜单（CEF 渲染中文；原生 DrawText 没有 CJK 字形）
}

shared_scripts {
    'config.lua',
    '@core-framework/shared/money_aliases.lua',
}

server_scripts {
    '@core-framework/bus.lua',
    '@oxmysql/lib/MySQL.lua',
    -- S7: 受众感知广播（旁观者推送用 Broadcast.Scope 按坐标收窄受众）；
    -- 必须排在 MySQL 之后，写法与 custom-police 的 fxmanifest 一致。
    '@core-framework/server/broadcast.lua',
    'server/quest_cache.lua',
    'server/quest_db.lua',
    'server/quest_registry.lua',
    'server/quest_validators.lua',
    'server/quest_step_gate.lua',            -- 阶段D C1: validator 步骤的服务端闸（纯函数）
    'server/quest_route_validators.lua',      -- R1: 多站路线校验器（validate_route_stop）
    'server/quest_rental.lua',
    'server/quest_minigame.lua',           -- S3 内核：小游戏 nonce + 品质映射（CC 实现）
    'server/quest_booth.lua',              -- S2：摊位摆放判定（服务端权威）+ 实体登记/回收
    'server/quest_vendor.lua',             -- S4：顾客会话（NPC 报价 / 玩家购买 / Tick 推进）
    'server/quest_vendor_bridge.lua',      -- S4 接线：开卖/Tick/动作事件（只开一条 vendorAction）
    'server/quest_settle.lua',              -- S5：结算账单（六行 + 幂等回执）
    'server/quest_shift_common.lua',        -- S5a：班次押金/四结局/回收/孤儿清扫共用段（必须先于 taxi/bus）
    'server/taxi_trip.lua',                 -- S4 #480：玩家乘客行程状态机 + 里程采样 + 结算
    'server/bus_shift.lua',                 -- S5a #554：公交班次（押金/模板交班时限/四结局回收）
    'server/quest_logistics_cargo.lua',       -- S6b: 交付去向三分支（market/storage/police_seized）+ 货场仓单
    'server/quest_logistics_tiers.lua',       -- S6d: 货运身份四档 + 运费系数快照 + 合同解锁
    'server/quest_logistics_city.lua',        -- S6e: 路检 / 罚没 heat / 代运 / 劫货隔离
    'server/quest_logistics_validators.lua',
    'server/quest_entity_tracker.lua',       -- v0.9: 实体追踪（脱钩/下车倒计时）
    'server/quest_entity_registry.lua',       -- v0.10: 实体注册表 + 延迟回收策略
    'server/quest_entity_placement.lua',      -- v0.10: placement 节点服务端
    'server/quest_cargo_docks.lua',           -- 卸货泊位（/dockhere 采集 + 只读查询）
    'server/quest_address_resolver.lua',
    'server/quest_cooldown.lua',
    'server/quest_daily_limit.lua',       -- R2：把 conditions.daily_limit 接上（之前是死字段）
    'server/quest_rewards.lua',
    'server/quest_security.lua',
    -- v1.0.0: 新增模块 — 排他锁 / 组队
    -- ⚠️ quest_nodes.lua removed — replaced by atom_nodes (Event-Driven Node Engine)
    'server/quest_mutex.lua',
    'server/quest_group.lua',
    'server/quest_manager.lua',
    'server/quest_availability.lua',      -- 只读：手机任务列表的数据源（TriggerQuest 仍是接取权威）
    'server/main.lua',
}

client_scripts {
    -- 客户端共享助手（加载期包含，零调用开销；必须排在其它 client 脚本之前）
    '@core-framework/client/shared.lua',
    'client/main.lua',
    'client/vendor_focus.lua',                -- S6: 热狗摊 CEF 焦点唯一所有者（必须在 vendor client 之前）
    'client/quest_checkpoint.lua',            -- v0.11: Native Checkpoint 管理器
    'client/quest_pos_collector.lua',         -- v0.11: 航空坐标采集工具
    'client/quest_logistics_client.lua',
    'client/quest_logistics_hud.lua',         -- 欧卡货运左上角卡片（与热狗/出租/公交同锚点）
    'client/quest_entity_placement.lua',     -- v0.10: placement 节点客户端
    'client/quest_hotdog_client.lua',        -- S2: 热狗推车生成/推车/摆放预览（服务端 quest_booth.lua 裁决）
    'client/quest_hotdog_vendor_client.lua', -- S4: 顾客报价 / 玩家购买 / 摊位状态条（原生 DrawText）
    'client/quest_npc_fsm.lua',              -- #573：出租车 / 公交共用的 NPC 上下车状态机（纯函数）
    'client/quest_taxi_client.lua',          -- S4 #480：出租车行程 HUD（CEF，中文走 NUI）
    'client/quest_bus_client.lua',           -- S5a #554：公交发车 + #573 NPC 上下客（复用 route stop 通道，0 新 net event）
    'client/quest_cargo_damage.lua',
}

dependencies {
    'qb-core',
    'oxmysql',
    'core-framework',
    'production-freeze',
}

-- v0.11: 测试套件（仅在 quest_test_mode=1 时加载）
-- 用法: setr quest_test_mode 1; refresh; ensure custom-quest
server_script 'tests/server/quest_flow_test.lua'       -- /quest_flow_test
client_script 'tests/client/quest_client_test.lua'     -- /quest_client_test