-- config/legal.lua — S7（#545）法律分支：法院 + 检察院
--
-- 决策 Q1=A：
--   * `court` 复用 S3 已有的 `courthouse` job 组织（type='job'，job=judge）。
--     **不要**把 court 改成 agency 再 Upsert courthouse —— `UpsertSeed` 会把
--     S3 的 job 种子翻成 agency，25 条组织契约会漂移。
--   * `da` 是 S7 新建的 `type='agency'` 组织：没有 job 镜像，appoint 时写
--     `identity_org_member`（post='officer'、is_primary=0）。
--   * magistrate / bailiff 仍挂在 judge job 下，用 court 的 rank ladder 区分；
--     `justice.sentence` 的 min_rank=2 因此保留（grade 2 = Magistrate）。
--
-- 辖区：court=state、da=county。Can() 的 ctx.region 必须是 region_id 或辖区值，
-- nil 一律 unknown_region（不能跳过辖区比较）。
--
-- 本文件只放常量，不读 DB、不注册事件。

Config = Config or {}
Config.Agencies = Config.Agencies or {}

Config.Agencies.court = {
    label = 'Los Santos Courthouse',
    branch = 'legal',
    org = 'courthouse', -- S3 的 job 组织（jobs={'judge'}）
    org_type = 'job',
    ranks = {
        { name = 'Clerk', level = 0 },
        { name = 'Bailiff', level = 1 },
        { name = 'Magistrate', level = 2 },
        { name = 'Judge', level = 3 },
        { name = 'Chief Justice', level = 4 },
    },
    default_jurisdiction = 'state',
    jurisdictions = { 'state' },
}

Config.Agencies.da = {
    label = 'District Attorney Office',
    branch = 'legal',
    org = 'da',
    org_type = 'agency',
    ranks = {
        { name = 'ADA', level = 0 },
        { name = 'Prosecutor', level = 1 },
        { name = 'Senior Prosecutor', level = 2 },
        { name = 'District Attorney', level = 3 },
    },
    default_jurisdiction = 'county',
    jurisdictions = { 'county' },
}
