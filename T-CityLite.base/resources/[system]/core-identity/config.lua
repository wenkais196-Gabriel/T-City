-- config.lua — core-identity 的 S1 配置
--
-- 决策来源：docs/plan/identity-authority/01-plan.md 的 D8 / D9 / D10（3:0 表决）。
-- 本文件只放常量，不读 DB、不注册事件；server/identity.lua 的纯函数从这里取映射表。

Config = Config or {}

-- D9：legacy cert_status / licences 的键 → v1 资质目录。
-- 只映射已有语义的键；`business` 是历史幽灵键（没有对应玩法消费点），不回填。
Config.QualMap = {
    driver = 'drive.light',
    heavy = 'drive.heavy',
    pilot = 'air.fixed', -- v1 不拆旋翼；air.rotary 留给 S4 的授予路径
    boat = 'boat',
    weapon = 'weapon',
    hazmat = 'hazmat',
}

-- cert_status 状态 → identity_qualification.status。
-- `unclaimed` 不产行（没有资质 ≠ 有一条 unclaimed 资质）；未知状态同样不产行。
Config.CertStatusToQual = {
    held = 'active',
    suspended = 'suspended',
    revoked = 'revoked',
}

-- 只有这三种 job 在 S1 会被投影成 public_office。
-- lawyer / ambulance 不是公职：律师是 bar 资质 + 律所组织，医护是服务岗位。
Config.PublicJobs = {
    police = 'security',
    mayor = 'administration',
    judge = 'legal',
}

-- 回填分页大小；players 表可能很大，禁止一次 SELECT 全表。
Config.BackfillPageSize = 500

-- S5（#543，Q2=A）：平民技能的每日产出配额，按产出单位记账。
-- 配额由 DB 派生（identity_skill_usage），跨重启不清零；convar 只覆盖上限。
-- 纯 Lua 探针没有 GetConvar，缺失时用默认值。
local function dailyLimit(convarName, fallback)
    local raw = nil
    if type(GetConvar) == 'function' then
        raw = GetConvar(convarName, tostring(fallback))
    end
    local value = tonumber(raw)
    if not value or value < 0 then
        return fallback
    end
    return math.floor(value)
end

Config.SkillDailyLimits = {
    ['mining.ore'] = dailyLimit('mining_daily_ore', 300),
    ['mining.bar'] = dailyLimit('mining_daily_bar', 150),
}

-- v1 资质目录（kind 的唯一事实源）。添加新资质时先登记这里。
Config.QuaidCatalog = {
    ['drive.light'] = { kind = 'permit' },
    ['drive.heavy'] = { kind = 'permit' },
    ['drive.bike'] = { kind = 'permit' },
    ['air.fixed'] = { kind = 'permit' },
    ['air.rotary'] = { kind = 'permit' },
    ['boat'] = { kind = 'permit' },
    ['weapon'] = { kind = 'permit' },
    ['hazmat'] = { kind = 'permit' },
    -- S4b：技能目录先落两项（S5 才接玩法/配额），避免授予路径写不进未知 qual。
    ['mining'] = { kind = 'skill' },
    ['fish'] = { kind = 'skill' },
    -- S7（#545）：律师资格。Q2=A 只做门禁，发证先走控制台 identity_qual_grant；
    -- 没有这一行时 Grant 会返回 unknown_qual，legal.defend 永远拿不到凭证。
    ['bar'] = { kind = 'permit' },
}
