-- cases/security_capacity.lua — custom-security 抗容量三件（explosion/entity/projectile）。
--
-- 全部用假时钟（env.now）与桩导出：
--   * core-framework 的 RateLimitTokenBucket 由 tests/agent/lua/stubs/fivem.lua 忠实复刻；
--   * CancelEvent 由本用例注入，只记录调用次数；
--   * custom-logs 的 LogSecurity 走桩的未注册导出日志（env.log），可断言消息内容。
--
-- 覆盖：阈值内放行 / 超限拒绝 / 管理员与 source 0 豁免 / 计数器 / convar 覆盖 /
-- 错误形状（nil source、字符串 cost、负数阈值）不崩溃且被拒 / 审计不含坐标与 PII。

return {
    run = function(ctx)
        local results = {}
        local failed = 0

        local function check(name, fn)
            local record = { name = name, ok = true }
            local ok, err = pcall(fn)
            if not ok then
                record.ok = false
                record.error = tostring(err)
                failed = failed + 1
            end
            results[#results + 1] = record
        end

        local RESOURCE = 'T-CityLite.base/resources/[custom]/custom-security'

        -- 每个场景重新加载 config.lua + capacity.lua：全局表、统计和事件注册都从零开始。
        local function fresh(convars)
            local env = ctx.bootstrap.Load({
                load_main = false,
                convars = convars or {},
                db = {},
            })
            env.ace = env.ace or {}
            env.cancelled = 0
            _G.source = nil
            _G.CancelEvent = function()
                env.cancelled = env.cancelled + 1
            end
            dofile(RESOURCE .. '/config.lua')
            dofile(RESOURCE .. '/server/capacity.lua')
            return env, assert(_G.Security, 'Security missing')
        end

        local function logSecurityLines(env)
            local lines = {}
            for _, item in ipairs(env.log) do
                if item.export == 'custom-logs:LogSecurity' then
                    lines[#lines + 1] = tostring(item.args[2] or '')
                end
            end
            return lines
        end

        -- ------------------------------------------------------------------
        -- explosion：阈值内放行 / 超限拒绝 / 计数
        -- ------------------------------------------------------------------
        check('explosion: 默认 8 次/分钟，阈值内全部放行', function()
            local env, S = fresh()
            env.now = 1000
            for i = 1, 8 do
                local allowed, retry = S.AllowRate(101, 'explosion', 1)
                assert(allowed == true, ('第 %d 次应放行'):format(i))
                assert(retry == 0, ('放行时 retry 应为 0，实际 %s'):format(tostring(retry)))
            end
            assert(S.Stats().perType.explosion.allowed == 8)
        end)

        check('explosion: 第 9 次拒绝且计数器递增', function()
            local env, S = fresh()
            env.now = 1000
            for _ = 1, 8 do assert(S.AllowRate(102, 'explosion', 1) == true) end

            local allowed, retry = S.AllowRate(102, 'explosion', 1)
            assert(allowed == false, '第 9 次必须拒绝')
            assert(type(retry) == 'number' and retry > 0, '被拒时必须回 retryAfterMs')

            local stats = S.Stats()
            assert(stats.denied == 1, tostring(stats.denied))
            assert(stats.perType.explosion.denied == 1, tostring(stats.perType.explosion.denied))
            assert(stats.perType.explosion.allowed == 8, tostring(stats.perType.explosion.allowed))
            -- 导出与全局快照同源
            assert(env.exports.SecurityStats().perType.explosion.denied == 1,
                'SecurityStats 导出的计数不一致')
        end)

        check('explosion: cost 按令牌数计量', function()
            local env, S = fresh()
            env.now = 1000
            assert(S.AllowRate(103, 'explosion', 2) == true)
            assert(S.Stats().perType.explosion.allowed == 2)
            for _ = 1, 6 do assert(S.AllowRate(103, 'explosion', 1) == true) end
            assert(S.AllowRate(103, 'explosion', 1) == false)
        end)

        check('explosion: 省略 cost 时默认消耗 1 个令牌', function()
            local env, S = fresh()
            env.now = 1000
            assert(S.AllowRate(104, 'explosion') == true)
            assert(S.Stats().perType.explosion.allowed == 1)
        end)

        -- ------------------------------------------------------------------
        -- 豁免：admin / god ace，source 0
        -- ------------------------------------------------------------------
        check('explosion: admin 与 god ace 豁免且不计入预算', function()
            local env, S = fresh()
            env.now = 1000
            env.ace['201:admin'] = true
            env.ace['202:god'] = true
            for _ = 1, 50 do assert(S.HandleExplosion(201, {}) == true) end
            for _ = 1, 50 do assert(S.HandleExplosion(202, {}) == true) end
            local stats = S.Stats()
            assert(stats.allowed == 0 and stats.denied == 0,
                ('管理员不应消耗预算：%d/%d'):format(stats.allowed, stats.denied))
        end)

        check('source 0（服务端/引擎）三类事件都放行', function()
            local _, S = fresh()
            assert(S.HandleExplosion(0, {}) == true)
            assert(S.HandleProjectile(0, {}) == true)
            assert(S.HandleEntityCreating(0, 0) == true)
            local stats = S.Stats()
            assert(stats.allowed == 0 and stats.denied == 0, 'source 0 不应计入玩家预算')
        end)

        -- ------------------------------------------------------------------
        -- entity / projectile 默认阈值
        -- ------------------------------------------------------------------
        check('entity: 默认 30 次/分钟，第 31 次拒绝', function()
            local env, S = fresh()
            env.now = 1000
            for i = 1, 30 do
                assert(S.HandleEntityCreating(301, 1000 + i) == true, ('第 %d 个实体应放行'):format(i))
            end
            assert(S.HandleEntityCreating(301, 9999) == false, '第 31 个实体必须拒绝')
            assert(S.Stats().perType.entity.denied == 1)
        end)

        check('projectile: 默认 20 次/分钟，第 21 次拒绝', function()
            local env, S = fresh()
            env.now = 1000
            for i = 1, 20 do
                assert(S.HandleProjectile(401, {}) == true, ('第 %d 个投射物应放行'):format(i))
            end
            assert(S.HandleProjectile(401, {}) == false, '第 21 个投射物必须拒绝')
            assert(S.Stats().perType.projectile.denied == 1)
        end)

        -- ------------------------------------------------------------------
        -- convar 覆盖
        -- ------------------------------------------------------------------
        check('convar 覆盖默认阈值', function()
            local env, S = fresh({ security_explosion_per_minute = '2' })
            env.now = 1000
            assert(S.AllowRate(501, 'explosion', 1) == true)
            assert(S.AllowRate(501, 'explosion', 1) == true)
            assert(S.AllowRate(501, 'explosion', 1) == false, 'convar=2 时第 3 次必须拒绝')
            assert(S.Stats().perType.explosion.denied == 1)
        end)

        check('负数阈值 fail closed：拒绝且不崩溃', function()
            local env, S = fresh({ security_projectile_per_minute = '-5' })
            env.now = 1000
            local ok, allowed = pcall(S.AllowRate, 601, 'projectile', 1)
            assert(ok, '负数阈值不应抛错：' .. tostring(allowed))
            assert(allowed == false, '负数阈值必须拒绝而不是放行')
            assert(S.Stats().perType.projectile.denied == 1)
        end)

        -- ------------------------------------------------------------------
        -- 反向校验：错误形状必须被拒而不是崩溃
        -- ------------------------------------------------------------------
        check('错误形状：nil / 字符串 / 负数 source 被拒', function()
            local _, S = fresh()
            for _, src in ipairs({ 'nil', '12', '-1', '0.5' }) do
                local candidate = src
                if src == 'nil' then candidate = nil end
                local ok, allowed = pcall(S.HandleExplosion, candidate, {})
                assert(ok, ('source=%s 不应抛错'):format(tostring(candidate)))
                assert(allowed == false, ('source=%s 必须拒绝'):format(tostring(candidate)))
            end
            assert(S.Stats().denied == 4, tostring(S.Stats().denied))
        end)

        check('错误形状：未知 bucket / 字符串或越界 cost 被拒', function()
            local _, S = fresh()
            local cases = {
                { 701, 'vehicle', 1 },      -- 未配置的 bucket
                { 702, nil, 1 },            -- bucket 不是字符串
                { 703, 'explosion', '2' },  -- cost 是字符串
                { 704, 'explosion', -1 },   -- 负 cost
                { 705, 'explosion', 0.5 },  -- 小数 cost
                { 706, 'explosion', 999 },  -- 超过桶容量
            }
            for _, item in ipairs(cases) do
                local ok, allowed = pcall(S.AllowRate, item[1], item[2], item[3])
                assert(ok, ('case %d 不应抛错'):format(item[1]))
                assert(allowed == false, ('case %d 必须拒绝'):format(item[1]))
            end
            assert(S.Stats().denied == #cases, tostring(S.Stats().denied))
        end)

        check('限流 owner 抛错时 fail closed', function()
            local env, S = fresh()
            env.now = 1000
            -- 桩的 TokenBucket 会对非法桶状态抛错；真实 owner 不可用时也必须拒绝。
            env.rate_buckets = env.rate_buckets or {}
            env.rate_buckets['sec:801:cap:explosion'] = 42
            local ok, allowed = pcall(S.AllowRate, 801, 'explosion', 1)
            assert(ok, 'owner 抛错不应穿透到事件处理器：' .. tostring(allowed))
            assert(allowed == false, 'owner 不可用时必须 fail closed')
        end)

        -- ------------------------------------------------------------------
        -- 事件注册与 CancelEvent
        -- ------------------------------------------------------------------
        check('三个事件已注册，超限爆炸触发 CancelEvent', function()
            local env, S = fresh()
            env.now = 1000
            for _, name in ipairs({ 'explosionEvent', 'entityCreating', 'startProjectileEvent' }) do
                assert(type(env.event_handlers[name]) == 'table' and #env.event_handlers[name] == 1,
                    name .. ' 未注册或重复注册')
            end

            local handler = env.event_handlers.explosionEvent[1]
            for _ = 1, 8 do handler(901, {}) end
            assert(env.cancelled == 0, '阈值内不应 CancelEvent')
            handler(901, {})
            assert(env.cancelled == 1, ('超限必须 CancelEvent，实际 %d'):format(env.cancelled))
            assert(S.Stats().perType.explosion.denied == 1)

            -- startProjectileEvent 走同一个包装层
            local projectileHandler = env.event_handlers.startProjectileEvent[1]
            for _ = 1, 20 do projectileHandler(902, {}) end
            env.cancelled = 0
            projectileHandler(902, {})
            assert(env.cancelled == 1, '第 21 个投射物必须 CancelEvent')
            assert(S.Stats().perType.projectile.denied == 1)
        end)

        check('explosionEvent: sender 不是数字时回退全局 source', function()
            local env = fresh()
            env.now = 1000
            _G.source = 903
            local handler = env.event_handlers.explosionEvent[1]
            for _ = 1, 8 do handler(nil, {}) end
            assert(env.cancelled == 0, '阈值内不应 CancelEvent')
            handler(nil, {})
            assert(env.cancelled == 1, '超限必须 CancelEvent')
            _G.source = nil
        end)

        check('entityCreating 按 owner 计预算，超限触发 CancelEvent', function()
            local env, S = fresh()
            env.now = 1000
            local handler = env.event_handlers.entityCreating[1]
            _G.source = 1001
            _G.NetworkGetEntityOwner = nil
            for i = 1, 30 do handler(2000 + i) end
            assert(env.cancelled == 0, ('30 个实体不应被取消，实际 %d'):format(env.cancelled))
            handler(2999)
            assert(env.cancelled == 1, '第 31 个实体必须 CancelEvent')
            assert(S.Stats().perType.entity.denied == 1)

            -- source 0（服务端生成）不受预算约束
            _G.source = 0
            handler(3000)
            assert(env.cancelled == 1, 'source 0 不应被取消')
        end)

        check('entityCreating 无全局 source 时按 NetworkGetEntityOwner 归属', function()
            local env, S = fresh()
            env.now = 1000
            _G.source = nil
            _G.NetworkGetEntityOwner = function() return 1501 end
            local handler = env.event_handlers.entityCreating[1]
            for i = 1, 30 do handler(5000 + i) end
            assert(env.cancelled == 0, '阈值内不应 CancelEvent')
            handler(5999)
            assert(env.cancelled == 1, 'owner 超限必须 CancelEvent')
            assert(S.Stats().perType.entity.denied == 1)

            -- 非数字实体：无法归属，按 source 0 放行
            handler(nil)
            assert(env.cancelled == 1, '非数字实体不应被误杀')
            _G.NetworkGetEntityOwner = nil
        end)

        check('entityCreating 无法归属时按 source 0 放行', function()
            local env, S = fresh()
            env.now = 1000
            _G.source = nil
            _G.NetworkGetEntityOwner = nil
            env.event_handlers.entityCreating[1](4000)
            assert(env.cancelled == 0, '无法归属的实体不应被误杀')
            assert(S.Stats().denied == 0)
            assert(S.Stats().allowed == 0)
        end)

        -- ------------------------------------------------------------------
        -- 审计：内容不含坐标/PII，且按玩家/类型节流
        -- ------------------------------------------------------------------
        check('被拒审计只含类型/次数/玩家 id，不含坐标与 PII', function()
            local env, S = fresh()
            env.now = 1000
            for _ = 1, 8 do S.AllowRate(1101, 'explosion', 1) end
            S.AllowRate(1101, 'explosion', 1)

            local lines = logSecurityLines(env)
            assert(#lines == 1, ('应写 1 条安全日志，实际 %d'):format(#lines))
            local text = lines[1]
            assert(text:find('1101', 1, true), '审计应包含玩家服务器 id')
            assert(text:find('爆炸', 1, true), '审计应包含事件类型')
            assert(text:find('累计被拒', 1, true), '审计应包含被拒次数')
            for _, banned in ipairs({ 'vector', 'citizenid', 'license', 'firstname', 'lastname' }) do
                assert(not text:lower():find(banned, 1, true), '审计不应包含 ' .. banned)
            end
            assert(not text:find('%.%d%d'), '审计不应包含坐标数字')
        end)

        check('审计按玩家/类型节流：冷却内重复被拒不重复写日志', function()
            local env, S = fresh()
            env.now = 1000
            for _ = 1, 8 do S.AllowRate(1201, 'explosion', 1) end
            -- 模拟 owner 判定"仍在冷却"：审计应被抑制，但计数照常递增。
            env.export_overrides['__core_framework_defaults'] = {
                RateLimitCooldown = function() return false end,
            }
            S.AllowRate(1201, 'explosion', 1)
            S.AllowRate(1201, 'explosion', 1)
            assert(#logSecurityLines(env) == 0, '冷却内不应重复写安全日志')
            assert(S.Stats().perType.explosion.denied == 2)
        end)

        check('审计通道故障不打断事件处理器（fail closed 仍然拒绝）', function()
            local env, S = fresh()
            env.now = 1000
            for _ = 1, 8 do S.AllowRate(1301, 'explosion', 1) end
            -- 冷却 owner 抛错 → 审计继续尝试写；日志导出抛错 → 被 pcall 吞掉。
            env.export_overrides['__core_framework_defaults'] = {
                RateLimitCooldown = function() error('owner down') end,
            }
            env.export_overrides['custom-logs'] = {
                LogSecurity = function() error('logs down') end,
            }
            local ok, allowed = pcall(S.AllowRate, 1301, 'explosion', 1)
            assert(ok, '审计异常不应穿透到事件处理器：' .. tostring(allowed))
            assert(allowed == false, '审计故障时仍必须拒绝超限事件')
            assert(S.Stats().perType.explosion.denied == 1)
        end)

        return { ok = failed == 0, data = { cases = results, failed = failed } }
    end,
}
