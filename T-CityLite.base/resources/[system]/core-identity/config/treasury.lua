-- config/treasury.lua — S7（#545）财政分支：州财政监管
--
-- 决策 Q4=A：
--   * `treasury.audit` 只读（余额走 qb-core 的 CityTreasuryBalance，流水只 SELECT）；
--   * `treasury.rate.set` 只写 world_state（region_id='state'、state_key='treasury_rate'）
--     与 authority_audit，**永不写 bank_accounts**；
--   * 费率只是政策值，不自动改利息。
--
-- `treasury` 是 S7 新建的 `type='agency'` 组织（没有 job 镜像）。
--
-- 本文件只放常量，不读 DB、不注册事件。

Config = Config or {}
Config.Agencies = Config.Agencies or {}

Config.Agencies.treasury = {
    label = 'State Treasury',
    branch = 'treasury',
    org = 'treasury',
    org_type = 'agency',
    ranks = {
        { name = 'Auditor', level = 0 },
        { name = 'Senior Auditor', level = 1 },
        { name = 'Director', level = 2 },
        { name = 'Commissioner', level = 3 },
    },
    default_jurisdiction = 'state',
    jurisdictions = { 'state' },
}
