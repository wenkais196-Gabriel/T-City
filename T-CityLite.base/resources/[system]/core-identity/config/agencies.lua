-- config/agencies.lua — S6（#544）安全分支的三家 agency + 辖区 + 法律依据
--
-- 决策 Q1=A：LSPD 继续由 job（job_name='police'）镜像成员行；LSSD / FIB 是
-- `type='agency'` 的独立 identity_org，没有 job。agency 组织**不进 Config.Orgs**：
-- S3 的 25 条组织种子契约不能因为 S6 漂移；这里的种子由
-- IdentityOffice.BackfillAgencies() 独立 upsert。
--
-- 决策 Q4=A：安全分支统一保留 job='police' 作为工资/UI 投影，duty 仍走
-- police_units；本文件只描述 office 的机关/衔级/辖区，不描述 duty。
--
-- 辖区映射：Regions.RegionOf(x, y) 返回 south_ls / central_ls / ... 这些
-- region_id，不是 city/county。custom-police 在服务端按目标坐标（没有目标就按
-- actor 坐标）解析 region_id，core-identity 在这里映射成辖区；未知 region_id
-- 按 `city` 兜底，nil 由 Can() 判 `unknown_region`（不能跳过辖区比较）。
--
-- 本文件只放常量，不读 DB、不注册事件。

Config = Config or {}

---三家安全分支 agency。ranks 的 level 是 Can() 比较用的数字；
---rank_name 是 identity_office 的实际存储（权威判定读名字，数字只是比较键）。
Config.Agencies = {
    lspd = {
        label = 'Los Santos Police Department',
        branch = 'security',
        org = 'lspd',
        org_type = 'job', -- 成员行由 job='police' 镜像（S3 已有 lspd 组织）
        ranks = {
            { name = 'Recruit', level = 0 },
            { name = 'Officer', level = 1 },
            { name = 'Sergeant', level = 2 },
            { name = 'Lieutenant', level = 3 },
            { name = 'Chief', level = 4 },
        },
        default_jurisdiction = 'city',
        jurisdictions = { 'city' },
    },
    lssd = {
        label = 'Los Santos County Sheriff Department',
        branch = 'security',
        org = 'lssd',
        org_type = 'agency', -- S6 新建：appoint 时写成员行，remove/expire 走 left
        ranks = {
            { name = 'Deputy', level = 0 },
            { name = 'Senior Deputy', level = 1 },
            { name = 'Sergeant', level = 2 },
            { name = 'Lieutenant', level = 3 },
            { name = 'Sheriff', level = 4 },
        },
        default_jurisdiction = 'county',
        jurisdictions = { 'county' },
    },
    fib = {
        label = 'Federal Investigation Bureau',
        branch = 'security',
        org = 'fib',
        org_type = 'agency',
        ranks = {
            { name = 'Special Agent', level = 0 },
            { name = 'Senior Agent', level = 1 },
            { name = 'Supervisory Agent', level = 2 },
            { name = 'ASAC', level = 3 },
            { name = 'SAC', level = 4 },
        },
        default_jurisdiction = 'federal',
        jurisdictions = { 'federal' },
        -- Q2=A：FIB 的 field verb 必须有联邦法律依据；S6 没有联邦罪名目录，
        -- 市区普通逮捕会 fail-closed。S7 接联邦罪名后才传 ctx.legal_basis。
        legal_basis = 'federal',
    },
}

---agency → 法律依据。Can() 的 office 规则用 `legal_basis = { fib = 'federal' }`
---（见 config/policy.lua），这里是给读者/命令展示用的同一份事实。
Config.LegalBasis = {
    fib = 'federal',
}

---region_id → 辖区。未知 region_id 由 IdentityCore.JurisdictionForRegion
---按 `city` 兜底；nil / 空串不兜底（Can 判 unknown_region）。
Config.RegionJurisdiction = {
    -- city
    south_ls = 'city',
    central_ls = 'city',
    west_ls = 'city',
    mirror_park = 'city',
    east_ls = 'city',
    vinewood = 'city',
    city_wide = 'city',
    -- county
    sandy = 'county',
    paleto = 'county',
    west_coast = 'county',
    northwest = 'county',
}
