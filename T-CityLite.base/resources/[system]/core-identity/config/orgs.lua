-- config/orgs.lua — S3（#541）组织种子：job/gang → identity_org 的唯一映射。
--
-- 决策 D12：`job_name` / `gang_name` 落在 `identity_org` 表上，回填与回退共用同一份映射。
-- 决策 D13：不改 qb-management；成员行由 `QBCore:Server:OnJobUpdate` /
-- `QBCore:Server:OnGangUpdate` 镜像，读者未命中时回退这里。
--
-- 口径（2026-12-08 实测 `custom-career/configs.lua`）：
--   * 19 个 job 组织 + 6 个帮派组织 = 25 条组织实体；
--   * 19 个 job 组织覆盖 21 个 job 名（lscustoms 有 mechanic / mechanic2 / mechanic3）；
--   * `personal` 不是实体（没有资产、没有成员），不落库。
-- D12 正文写「21 个组织」，实际是 21 个 job 名；种子按 25 条落库，测试
-- `test_identity_org.py` 真读 custom-career 配置逐条对比，防止两边漂移。
--
-- 一个 org 可以覆盖多个 job（lscustoms），但 `identity_org.job_name` 是单列 UNIQUE，
-- 所以只存规范 job（jobs[1]）；其余 job 由本文件的 `jobs` 列表参与匹配。
-- 删改这里时同步 `custom-career/configs.lua` 与 `custom-storage/config.lua`。

Config = Config or {}

Config.Orgs = {
    -- ==========================================================
    -- job 组织（19 条）
    -- ==========================================================
    { org_id = 'lspd', label = '洛圣都警察局 (LSPD)', type = 'job',
        jobs = { 'police' }, job_name = 'police' },
    { org_id = 'pillbox', label = 'Pillbox Hill 医疗中心', type = 'job',
        jobs = { 'ambulance' }, job_name = 'ambulance' },
    { org_id = 'cityhall', label = '洛圣都市政厅', type = 'job',
        jobs = { 'mayor' }, job_name = 'mayor' },
    { org_id = 'courthouse', label = '洛圣都法院', type = 'job',
        jobs = { 'judge' }, job_name = 'judge' },
    { org_id = 'lawfirm', label = '洛圣都律师事务所', type = 'job',
        jobs = { 'lawyer' }, job_name = 'lawyer' },
    { org_id = 'mining_co', label = '洛圣都矿业公司', type = 'job',
        jobs = { 'miner' }, job_name = 'miner' },
    { org_id = 'taxi_co', label = '洛圣都出租车公司', type = 'job',
        jobs = { 'taxi' }, job_name = 'taxi' },
    { org_id = 'bus_co', label = '洛圣都公交公司', type = 'job',
        jobs = { 'bus' }, job_name = 'bus' },
    { org_id = 'trucking_co', label = '洛圣都货运物流', type = 'job',
        jobs = { 'trucker' }, job_name = 'trucker' },
    { org_id = 'tow_co', label = '洛圣都拖车服务', type = 'job',
        jobs = { 'tow' }, job_name = 'tow' },
    { org_id = 'lscustoms', label = 'LS Customs 改装连锁', type = 'job',
        jobs = { 'mechanic', 'mechanic2', 'mechanic3' }, job_name = 'mechanic' },
    { org_id = 'beekers', label = 'Beeker\'s Garage', type = 'job',
        jobs = { 'beeker' }, job_name = 'beeker' },
    { org_id = 'bennys', label = 'Benny\'s Original Motor Works', type = 'job',
        jobs = { 'bennys' }, job_name = 'bennys' },
    { org_id = 'news_co', label = '洛圣都新闻社', type = 'job',
        jobs = { 'reporter' }, job_name = 'reporter' },
    { org_id = 'garbage_co', label = '洛圣都环卫局', type = 'job',
        jobs = { 'garbage' }, job_name = 'garbage' },
    { org_id = 'vineyard', label = '洛圣都葡萄酒庄园', type = 'job',
        jobs = { 'vineyard' }, job_name = 'vineyard' },
    { org_id = 'hotdog', label = '热狗连锁摊贩', type = 'job',
        jobs = { 'hotdog' }, job_name = 'hotdog' },
    { org_id = 'cardealer', label = '洛圣都汽车经销商', type = 'job',
        jobs = { 'cardealer' }, job_name = 'cardealer' },
    { org_id = 'realestate', label = '洛圣都地产公司', type = 'job',
        jobs = { 'realestate' }, job_name = 'realestate' },

    -- ==========================================================
    -- 帮派组织（6 条）
    -- ==========================================================
    { org_id = 'cartel', label = 'Cartel 集团', type = 'gang',
        gang = 'cartel', gang_name = 'cartel' },
    { org_id = 'ballas', label = 'Ballas 帮派', type = 'gang',
        gang = 'ballas', gang_name = 'ballas' },
    { org_id = 'vagos', label = 'Vagos 帮派', type = 'gang',
        gang = 'vagos', gang_name = 'vagos' },
    { org_id = 'lostmc', label = 'The Lost MC 摩托帮', type = 'gang',
        gang = 'lostmc', gang_name = 'lostmc' },
    { org_id = 'families', label = 'Families 帮派', type = 'gang',
        gang = 'families', gang_name = 'families' },
    { org_id = 'triads', label = '三合会', type = 'gang',
        gang = 'triads', gang_name = 'triads' },
}
