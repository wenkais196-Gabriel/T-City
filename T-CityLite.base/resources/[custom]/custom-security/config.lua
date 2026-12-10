QBConfig = QBConfig or {}
QBConfig.Custom = QBConfig.Custom or {}

-- 统一走 core-framework 的公共实现（原先这里有一份相同的解析）：
-- 用函数包一层，导出在调用时解析；资源启动顺序由 fxmanifest 的 dependencies 保证。
local GetIntConvar = function(...) return exports['core-framework']:ConvarInt(...) end

-- 统一走 core-framework 的公共实现（原先这里有一份相同的解析）：
-- 用函数包一层，导出在调用时解析；资源启动顺序由 fxmanifest 的 dependencies 保证。
local GetFloatConvar = function(...) return exports['core-framework']:ConvarFloat(...) end

-- 统一走 core-framework 的公共实现（原先这里有一份相同的解析）：
-- 用函数包一层，导出在调用时解析；资源启动顺序由 fxmanifest 的 dependencies 保证。
local GetBoolConvar = function(...) return exports['core-framework']:ConvarBool(...) end

-- 通用常规配置
QBConfig.Custom.General = {
    EnableDebug = true
}

-- 安全防刷配置
QBConfig.Custom.Security = {
    RateLimitMs = GetIntConvar('security_rate_limit_ms', 1000),             -- 敏感行为防刷冷却时长 (ms)
    MaxAddMoneyLimit = GetFloatConvar('security_max_add_money_limit', 50000.0), -- 单次资金变动上限
    MaxAddItemLimit = GetIntConvar('security_max_add_item_limit', 20),      -- 单次同类物品赋予上限
    MaxInteractionDistance = GetFloatConvar('security_max_interaction_distance', 10.0), -- 最大防瞬移交易距离
    CheckVehicleSpawn = GetBoolConvar('security_check_vehicle_spawn', true), -- 是否启用刷车服务端严格审查
    CheckWeaponGive = GetBoolConvar('security_check_weapon_give', true),    -- 是否审计指令武器获取

    -- 抗容量预算（公开 Beta 无白名单）：目标不是反作弊，而是让单个玩家循环刷
    -- explosionEvent / entityCreating / startProjectileEvent 时打不死服务器。
    -- 阈值 <= 0 视为配置错误：对应事件会被拒绝（fail closed），不会静默放行。
    -- 8 次/分钟：榴弹/油罐连环爆炸通常 3–6 次，正常交火很难连续超过 8，
    --             而脚本循环刷爆炸会瞬间撞线。
    ExplosionPerMinute = GetIntConvar('security_explosion_per_minute', 8),
    -- 30 次/分钟：改车（反复替换配件）、摆摊、掉物品等正常玩法峰值约 10–20，
    --              30 留出余量，同时挡住"每秒刷一堆实体"的脚本。
    EntityPerMinute = GetIntConvar('security_entity_per_minute', 30),
    -- 20 次/分钟：RPG/榴弹发射器的正常使用频率远低于此；客户端循环刷投射物很快超限。
    ProjectilePerMinute = GetIntConvar('security_projectile_per_minute', 20),
    -- 同一玩家同一类型被拒后，审计最多每 10 秒写一条：否则"循环被拒"本身
    -- 会把 Discord webhook / 本地日志打成 DoS。
    CapacityLogCooldownMs = GetIntConvar('security_capacity_log_cooldown_ms', 10000)
}
