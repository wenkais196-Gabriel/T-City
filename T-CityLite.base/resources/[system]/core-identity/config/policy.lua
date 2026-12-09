-- config/policy.lua — S2（#540）声明式策略表 + D11 瞬态 office 派生
--
-- 判定逻辑只有一份：server/can.lua 的 IdentityCore.Can。本文件只放数据，
-- 不写 if 链、不读 DB、不注册事件。
--
-- 策略形状（每条 verb）：
--   office = { branch, agencies, min_rank, duty, jurisdictions }
--   qualification = { param, status }
-- 五个 verb 之外不登记：未登记的 verb 由 Can() 返回 not_policy，调用方保留
-- 自己的默认处理（设计 §6.3）。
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

Config.Policy = {
    ['police.arrest'] = {
        office = {
            branch = 'security',
            agencies = { 'lspd' },
            min_rank = 1,
            duty = true,
            jurisdictions = { 'city' },
        },
    },
    ['police.cite'] = {
        office = {
            branch = 'security',
            agencies = { 'lspd' },
            min_rank = 1,
            duty = true,
            jurisdictions = { 'city' },
        },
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
