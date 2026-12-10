-- server/capacity.lua — 抗容量三件：爆炸 / 实体 / 投射物预算
--
-- 目标不是反作弊，而是公开 Beta（无白名单）下让"单个玩家循环刷"打不死服务器：
--   * explosionEvent       —— 超限 CancelEvent（source 0 与 admin/god 放行）
--   * entityCreating       —— 按实体 owner 计预算，超限 CancelEvent
--   * startProjectileEvent —— 超限 CancelEvent
--
-- 限流原语只走 core-framework 的 `RateLimitTokenBucket`（全仓唯一令牌桶实现），
-- 本文件不维护第二份桶/冷却表。审计只写事件类型、次数、玩家服务器 id，
-- 不写坐标、citizenid、玩家名（CONSTITUTION 第 7 条）。
--
-- 公开接口（同时供单测与运维诊断）：
--   Security.AllowRate(src, bucket, cost) -> allowed, retryAfterMs
--   Security.HandleExplosion(src, ev) -> allowed
--   Security.HandleEntityCreating(src, entity) -> allowed
--   Security.HandleProjectile(src, ev) -> allowed
--   Security.Stats() -> { allowed, denied, perType = { [bucket] = { allowed, denied } } }
--   导出 `SecurityStats()` 返回同一份快照。
--
-- 限流键格式：`sec:<src>:cap:<bucket>`。前缀与 server/security.lua 的
-- playerDropped 清理（`sec:<src>:`）一致，玩家下线即回收。

local Security = {}
_G.Security = Security

local LABELS = {
    explosion = '爆炸(explosionEvent)',
    entity = '实体(entityCreating)',
    projectile = '投射物(startProjectileEvent)',
}

-- 统计口径：allowed 按成功请求消耗的令牌数（cost）计；denied 按"被拒次数"计 ——
-- 一次 cost=3 的请求被拒只算 1 次，符合"被拒次数"的语义。
local stats = { allowed = 0, denied = 0, perType = {} }

local function typeStats(bucket)
    local entry = stats.perType[bucket]
    if not entry then
        entry = { allowed = 0, denied = 0 }
        stats.perType[bucket] = entry
    end
    return entry
end

-- 配置形状校验：阈值必须是正整数；0 / 负数 / nil / NaN 一律视为配置错误。
-- 安全默认是 fail closed —— 宁可拦住对应事件，也不要在配置写错时静默放行。
local function validLimit(value)
    if type(value) ~= 'number' or value ~= value then return nil end
    if value < 1 or value == math.huge then return nil end
    return math.floor(value)
end

local function buildLimits()
    local config = (QBConfig and QBConfig.Custom and QBConfig.Custom.Security) or {}
    local function pair(value)
        local limit = validLimit(value)
        if not limit then return { ratePerMinute = 0, burst = 0 } end
        -- burst 取与每分钟额度相同：首分钟最多放行 N 次，之后按 N/min 匀速回填。
        return { ratePerMinute = limit, burst = limit }
    end
    return {
        explosion = pair(config.ExplosionPerMinute),
        entity = pair(config.EntityPerMinute),
        projectile = pair(config.ProjectilePerMinute),
    }
end

Security.Limits = buildLimits()
Security.LogCooldownMs = validLimit(
    (QBConfig and QBConfig.Custom and QBConfig.Custom.Security or {}).CapacityLogCooldownMs) or 10000

local function validPlayerId(src)
    return type(src) == 'number' and src == src and src >= 1 and src % 1 == 0
end

-- 被拒审计：只写类型 / 累计被拒次数 / 玩家服务器 id。
-- 每玩家每类型最多每 LogCooldownMs 一条，避免"循环被拒"把日志通道自己打成 DoS。
-- 冷却键同样带 `sec:<src>:` 前缀，由 server/security.lua 的 playerDropped 回收。
local function auditDenial(bucket, src, deniedCount)
    local key = ('sec:%s:cap-log:%s'):format(src, bucket)
    local ok, allowed = pcall(function()
        return exports['core-framework']:RateLimitCooldown(key, Security.LogCooldownMs)
    end)
    if ok and allowed == false then return end

    local text = ('**事件类型**: %s\n**玩家ID**: %d\n**该类累计被拒**: %d'):format(
        LABELS[bucket] or bucket, src, deniedCount)
    pcall(function()
        exports['custom-logs']:LogSecurity('容量防护拦截', text, 16711680)
    end)
end

local function deny(bucket, src, retryAfter)
    local entry = typeStats(bucket)
    entry.denied = entry.denied + 1
    stats.denied = stats.denied + 1
    if validPlayerId(src) then
        auditDenial(bucket, src, entry.denied)
    end
    return false, tonumber(retryAfter) or 0
end

--- 每玩家事件预算门面（令牌桶 owner 是 core-framework）。
---@param src number 玩家服务器 id（必须是正整数；source 0 由调用方提前放行）
---@param bucket string 'explosion' | 'entity' | 'projectile'
---@param cost number|nil 本次消耗的令牌数，默认 1；必须是 1..burst 的整数
---@return boolean allowed
---@return number retryAfterMs
function Security.AllowRate(src, bucket, cost)
    if type(bucket) ~= 'string' or bucket == '' then
        return deny('invalid', src, 0)
    end

    local limit = Security.Limits[bucket]
    if not limit or limit.ratePerMinute < 1 or limit.burst < 1 then
        -- 未知 bucket 或阈值配置错误：拒绝（fail closed），而不是放行。
        return deny(bucket, src, 0)
    end

    if not validPlayerId(src) then
        return deny(bucket, src, 0)
    end

    local amount = 1
    if cost ~= nil then
        -- 只收数字：字符串 "3"、负数、小数、超过桶容量的 cost 都按非法请求拒绝。
        if type(cost) ~= 'number' or cost ~= cost then
            return deny(bucket, src, 0)
        end
        if cost < 1 or cost % 1 ~= 0 or cost > limit.burst then
            return deny(bucket, src, 0)
        end
        amount = cost
    end

    local key = ('sec:%s:cap:%s'):format(src, bucket)
    local allowed, retryAfter = true, 0
    for _ = 1, amount do
        local ok, granted, retry = pcall(function()
            return exports['core-framework']:RateLimitTokenBucket(
                key, limit.ratePerMinute, limit.burst)
        end)
        -- owner 不可用时 fail closed：宁可拒绝可归属玩家的事件，也不放行。
        if not ok or granted ~= true then
            allowed = false
            retryAfter = tonumber(retry) or 0
            break
        end
    end

    local entry = typeStats(bucket)
    if not allowed then
        entry.denied = entry.denied + 1
        stats.denied = stats.denied + 1
        auditDenial(bucket, src, entry.denied)
        return false, retryAfter
    end
    entry.allowed = entry.allowed + amount
    stats.allowed = stats.allowed + amount
    return true, 0
end

local function isAdmin(src)
    if not validPlayerId(src) then return false end
    if type(IsPlayerAceAllowed) ~= 'function' then return false end
    local ok, allowed = pcall(function()
        return IsPlayerAceAllowed(src, 'admin') == true
            or IsPlayerAceAllowed(src, 'god') == true
    end)
    return ok and allowed == true
end

local function guard(src, bucket)
    -- source 0 = 服务端/引擎产生的事件，不占任何玩家预算。
    if type(src) == 'number' and src == 0 then return true end
    -- nil / 字符串 / 负数/ 小数：无法归属到玩家，拒绝而不是崩溃。
    if not validPlayerId(src) then return deny(bucket, src, 0) end
    if isAdmin(src) then return true end
    return Security.AllowRate(src, bucket, 1)
end

-- 三个 handler 的判定逻辑与事件注册分开：单测直接调这些函数，不需要触发原生事件。
function Security.HandleExplosion(src, ev) -- luacheck: ignore ev
    return guard(src, 'explosion')
end

function Security.HandleEntityCreating(src, entity) -- luacheck: ignore entity
    return guard(src, 'entity')
end

function Security.HandleProjectile(src, ev) -- luacheck: ignore ev
    return guard(src, 'projectile')
end

--- 只读快照：运维/诊断用，不含任何玩家身份信息。
function Security.Stats()
    local snapshot = { allowed = stats.allowed, denied = stats.denied, perType = {} }
    for bucket, entry in pairs(stats.perType) do
        snapshot.perType[bucket] = { allowed = entry.allowed, denied = entry.denied }
    end
    return snapshot
end

exports('SecurityStats', Security.Stats)

-- ==========================================
--             事 件 注 册
-- ==========================================

-- explosionEvent / startProjectileEvent 的 handler 首参是 sender（玩家服务器 id）；
-- 某些构建只设置全局 source，这里做一次兼容回退。
local function eventSource(sender)
    if type(sender) == 'number' then return sender end
    local globalSource = source
    if type(globalSource) == 'number' then return globalSource end
    return nil
end

-- entityCreating 的 handler 首参是实体句柄，没有 sender；优先用全局 source，
-- 拿不到时用 NetworkGetEntityOwner 归属到创建者。解析失败按 source 0 处理
-- （服务端生成的实体），避免误杀系统刷车/刷道具。
local function resolveEntityOwner(entity)
    if type(entity) ~= 'number' or entity ~= entity or entity < 1 then return 0 end
    if type(NetworkGetEntityOwner) ~= 'function' then return 0 end
    local ok, owner = pcall(NetworkGetEntityOwner, entity)
    if not ok or type(owner) ~= 'number' or owner ~= owner or owner % 1 ~= 0 then
        return 0
    end
    if owner >= 1 then return owner end
    return 0 -- -1 / 0：非联网实体或服务器生成
end

AddEventHandler('explosionEvent', function(sender, ev)
    if Security.HandleExplosion(eventSource(sender), ev) == false then
        CancelEvent()
    end
end)

AddEventHandler('entityCreating', function(entity)
    local src = source
    if type(src) ~= 'number' or src <= 0 then
        src = resolveEntityOwner(entity)
    end
    if Security.HandleEntityCreating(src, entity) == false then
        CancelEvent()
    end
end)

AddEventHandler('startProjectileEvent', function(sender, ev)
    if Security.HandleProjectile(eventSource(sender), ev) == false then
        CancelEvent()
    end
end)
