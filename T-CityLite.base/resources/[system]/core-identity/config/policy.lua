-- config/policy.lua — S2（#540）声明式策略表 + D11 瞬态 office 派生
--
-- 判定逻辑只有一份：server/can.lua 的 IdentityCore.Can。本文件只放数据，
-- 不写 if 链、不读 DB、不注册事件。
--
-- 策略形状（每条 verb）：
--   office = { branch, agencies, min_rank, duty, jurisdictions }
--   qualification = { param, status }
--   affiliation = { org_id }
-- 未登记的 verb 由 Can() 返回 not_policy，调用方保留自己的默认处理（设计 §6.3）。
--
-- S7（#545）：法律 / 行政 / 财政分支。`legal.defend` 不是 office 动词：
-- 律师是 bar 资质 + 律所组织成员（affiliation），所以它同时读 qualification
-- 与 affiliation 两条规则。
--
-- D11（影子模式口径）：S2 没有 identity_office 行（S6 才写），也没有 org（S3）。
-- Can() 用的 office 是瞬态视图，从 PlayerData.job 派生，不写库、不落行；
-- S6 再把派生换成 identity_office 查询。

Config = Config or {}

-- job.name → 瞬态 office。rank 取 job.grade.level，status 固定 active。
-- 其他人 office=nil；这份映射只服务 S2 的影子对照，不是授权真相。
Config.ActorOffice = {
    police = { branch = 'security', agency = 'lspd', jurisdiction = 'city' },
    judge = { branch = 'legal', agency = 'court', jurisdiction = 'state' },
}

-- S6（#544）：安全分支三家 agency + 五个执法 verb。
-- 辖区列表是「这个动词允许的辖区集合」；office 自己的 jurisdiction 还要与
-- 目标 region 一致（LSPD 只在 city、LSSD 只在 county）。FIB 规则带
-- legal_basis={fib='federal'}：没有 ctx.legal_basis 时 fail-closed，有 federal
-- 时跳过辖区（S7 才接联邦罪名）。
local SECURITY_OFFICE = {
    branch = 'security',
    agencies = { 'lspd', 'lssd', 'fib' },
    min_rank = 1,
    duty = true,
    jurisdictions = { 'city', 'county' },
    legal_basis = { fib = 'federal' },
}

Config.Policy = {
    ['police.arrest'] = {
        office = SECURITY_OFFICE,
    },
    ['police.cite'] = {
        office = SECURITY_OFFICE,
    },
    ['police.search'] = {
        office = SECURITY_OFFICE,
    },
    ['police.impound'] = {
        office = SECURITY_OFFICE,
    },
    ['police.evidence'] = {
        office = SECURITY_OFFICE,
    },
    ['justice.sentence'] = {
        office = {
            branch = 'legal',
            agencies = { 'court' },
            min_rank = 2,
            -- 法官不打卡：duty 不参与判定。
            duty = false,
            jurisdictions = { 'state' },
        },
    },
    -- S7（#545）：法律分支。court 的 rank 2 = Magistrate，rank 1 = Bailiff。
    ['justice.charge'] = {
        office = {
            branch = 'legal',
            agencies = { 'da' },
            min_rank = 0,
            duty = false,
            jurisdictions = { 'county' },
        },
    },
    ['justice.warrant.issue'] = {
        office = {
            branch = 'legal',
            agencies = { 'court' },
            min_rank = 2,
            duty = false,
            jurisdictions = { 'state' },
        },
    },
    ['justice.bail'] = {
        office = {
            branch = 'legal',
            agencies = { 'court' },
            min_rank = 1,
            duty = false,
            jurisdictions = { 'state' },
        },
    },
    -- 律师不是公职：bar active + lawfirm 组织 active 成员。调用方传 ctx.qual_id='bar'。
    ['legal.defend'] = {
        qualification = {
            param = 'qual_id',
            status = 'active',
        },
        affiliation = {
            org_id = 'lawfirm',
        },
    },
    -- S7（#545）：行政 / 财政。cap 与审计在 server/administration.lua、treasury.lua。
    ['city.budget.spend'] = {
        office = {
            branch = 'administration',
            agencies = { 'city' },
            -- qb-core mayor 的正式市长是 grade 4（Mayor）；3 是 Deputy Mayor。
            min_rank = 4,
            duty = false,
            jurisdictions = { 'city' },
        },
    },
    ['treasury.audit'] = {
        office = {
            branch = 'treasury',
            agencies = { 'treasury' },
            min_rank = 0,
            duty = false,
            jurisdictions = { 'state' },
        },
    },
    ['treasury.rate.set'] = {
        office = {
            branch = 'treasury',
            agencies = { 'treasury' },
            min_rank = 2,
            duty = false,
            jurisdictions = { 'state' },
        },
    },
    ['cert.issue'] = {
        qualification = {
            param = 'qual_id',
            status = 'active',
        },
    },
    ['document.verify'] = {
        office = {
            branch = 'security',
            agencies = { 'lspd' },
            min_rank = 1,
            duty = true,
            jurisdictions = { 'city' },
        },
    },
    -- S5（#543）：平民技能门禁。采矿不再要求 job=miner，只看 mining 资质。
    ['skill.mining'] = {
        qualification = {
            param = 'qual_id',
            status = 'active',
        },
    },
}
