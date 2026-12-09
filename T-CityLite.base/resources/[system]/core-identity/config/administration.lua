-- config/administration.lua — S7（#545）行政分支：市长预算
--
-- 决策 Q3=A：市长支出走 `city` office + 单笔/每日 cap + authority_audit；
-- 余额仍只由 qb-core 的 `City.Spend` 写（core-identity 不直接碰 bank_accounts）。
--
-- `city` 复用 S3 已有的 `cityhall` job 组织（type='job'，job=mayor），
-- 不新建 agency org。ranks 0–2：Clerk / Deputy Mayor / Mayor。
--
-- 本文件只放常量，不读 DB、不注册事件。

Config = Config or {}
Config.Agencies = Config.Agencies or {}

Config.Agencies.city = {
    label = 'City Hall',
    branch = 'administration',
    org = 'cityhall', -- S3 的 job 组织（jobs={'mayor'}）
    org_type = 'job',
    -- 必须与 qb-core jobs.lua 的 mayor 0–4 对齐（这是 backfill rank 的来源）：
    -- 0 Intern / 1 Clerk / 2 Supervisor / 3 Deputy Mayor / 4 Mayor。
    ranks = {
        { name = 'Intern', level = 0 },
        { name = 'Clerk', level = 1 },
        { name = 'Supervisor', level = 2 },
        { name = 'Deputy Mayor', level = 3 },
        { name = 'Mayor', level = 4 },
    },
    default_jurisdiction = 'city',
    jurisdictions = { 'city' },
}

---市长预算 caps（Q3=A）。cap 只限制 `city.budget.spend`；admin `/cityfund`
---是旁路，不占这里的日额度（它只写 `city_treasury_audit`，不进 authority_audit）。
Config.Budget = {
    per_spend = 50000,
    per_day = 200000,
}
