-- identity_org_probe.lua — S3（#541）core-identity 组织纯函数探针
--
-- 用法:
--   lua5.4 identity_org_probe.lua <core-identity 资源目录> <custom-career/configs.lua>
--
-- 做法：不复制实现，真加载 config.lua + config/orgs.lua + server/identity.lua +
-- server/org.lua 的纯函数部分；再真加载 custom-career 的 Organizations，
-- 逐条对比种子，防止「identity 的组织清单」与业务配置漂移。
--
-- server/org.lua 的成员服务层由 `type(MySQL) == 'table'` 守卫，裸 lua 下整段跳过，
-- 所以本探针不需要 FiveM / MySQL / 事件桩。
-- 输出最后一行 JSON：{ ok, failed, results = [{ name, ok, detail }] }。

local RESOURCE = arg[1]
local CAREER_CONFIG = arg[2]
if not RESOURCE or not CAREER_CONFIG then
    error('用法: lua5.4 identity_org_probe.lua <core-identity 资源目录> <custom-career/configs.lua>')
end

local function loadSource(relative)
    local path = RESOURCE .. '/' .. relative
    local chunk, err = loadfile(path)
    assert(chunk, '无法加载 ' .. path .. ': ' .. tostring(err))
    return chunk()
end

loadSource('config.lua')
loadSource('config/orgs.lua')
loadSource('server/identity.lua')
loadSource('server/org.lua')

assert(type(IdentityCore) == 'table', 'identity.lua 没有导出 IdentityCore')
assert(type(IdentityCore.OrgSeed) == 'function', 'org.lua 没有导出 IdentityCore.OrgSeed')
assert(type(IdentityCore.MatchOrgForJob) == 'function', 'org.lua 没有导出 IdentityCore.MatchOrgForJob')
assert(type(IdentityCore.MatchOrgForGang) == 'function', 'org.lua 没有导出 IdentityCore.MatchOrgForGang')
assert(type(IdentityCore.BuildProjectionOrgs) == 'function', 'org.lua 没有导出 IdentityCore.BuildProjectionOrgs')
assert(type(IdentityCore.PlanMemberTransition) == 'function', 'org.lua 没有导出 IdentityCore.PlanMemberTransition')
assert(type(IdentityCore.MemberRef) == 'function', 'org.lua 没有导出 IdentityCore.MemberRef')

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = {
        name = name,
        ok = ok and true or false,
        detail = tostring(detail or ''),
    }
end

local seeds = IdentityCore.OrgSeed(Config.Orgs)
local seedById = {}
for _, seed in ipairs(seeds) do
    seedById[seed.org_id] = seed
end

-- ==============================================================
-- 1. 种子：数量 / job→org 映射 / 与 custom-career 配置逐条一致
-- ==============================================================

local jobNames = {}
local jobOwner = {}
local gangNames = {}
local duplicateJobs = {}
for _, seed in ipairs(seeds) do
    for _, jobName in ipairs(seed.jobs or {}) do
        jobNames[#jobNames + 1] = jobName
        if jobOwner[jobName] then
            duplicateJobs[#duplicateJobs + 1] = jobName
        end
        jobOwner[jobName] = seed.org_id
    end
    if type(seed.gang) == 'string' and seed.gang ~= '' then
        gangNames[#gangNames + 1] = seed.gang
    end
end

-- D12 写的是「21 个组织」；2026-12-08 实测 custom-career/configs.lua 是
-- 19 个 job 组织 + 6 个帮派组织 = 25 条，其中 19 个 job 组织覆盖 21 个 job 名
-- （lscustoms 有 mechanic / mechanic2 / mechanic3 三个 job）。这里按实际配置锁死：
-- 组织实体 25 条、job 名 21 个、帮派 6 个。
check('seed_org_count', #seeds == 25, ('orgs=%d'):format(#seeds))
check('seed_job_name_count', #jobNames == 21, ('jobs=%d'):format(#jobNames))
check('seed_gang_count', #gangNames == 6, ('gangs=%d'):format(#gangNames))
check('seed_job_mapping_is_unique', #duplicateJobs == 0,
    'duplicates=' .. table.concat(duplicateJobs, ','))
check('seed_lspd_job_name',
    seedById.lspd ~= nil and seedById.lspd.job_name == 'police',
    ('lspd=%s'):format(seedById.lspd and tostring(seedById.lspd.job_name) or 'nil'))
check('seed_courthouse_job_name',
    seedById.courthouse ~= nil and seedById.courthouse.job_name == 'judge',
    ('courthouse=%s'):format(seedById.courthouse and tostring(seedById.courthouse.job_name) or 'nil'))
check('seed_pillbox_job_name',
    seedById.pillbox ~= nil and seedById.pillbox.job_name == 'ambulance',
    ('pillbox=%s'):format(seedById.pillbox and tostring(seedById.pillbox.job_name) or 'nil'))
check('seed_lscustoms_keeps_three_jobs',
    seedById.lscustoms ~= nil
        and #seedById.lscustoms.jobs == 3
        and seedById.lscustoms.jobs[2] == 'mechanic2'
        and seedById.lscustoms.jobs[3] == 'mechanic3',
    ('jobs=%s'):format(seedById.lscustoms and table.concat(seedById.lscustoms.jobs, ',') or 'nil'))

-- 真读 custom-career/configs.lua（纯 Lua，可直接加载）。
local careerChunk, careerErr = loadfile(CAREER_CONFIG)
assert(careerChunk, '无法加载 ' .. CAREER_CONFIG .. ': ' .. tostring(careerErr))
careerChunk()
assert(type(QBConfig) == 'table' and type(QBConfig.Career) == 'table'
    and type(QBConfig.Career.Organizations) == 'table', 'custom-career 配置没有 Organizations')

local careerCount = 0
local drift = {}
local function sameList(left, right)
    if type(left) ~= 'table' or type(right) ~= 'table' or #left ~= #right then
        return false
    end
    for index = 1, #left do
        if left[index] ~= right[index] then return false end
    end
    return true
end
local function expect(condition, why)
    if not condition and #drift < 5 then
        drift[#drift + 1] = why
    end
    return condition
end

for orgId, org in pairs(QBConfig.Career.Organizations) do
    if orgId ~= 'personal' then
        careerCount = careerCount + 1
        local seed = seedById[orgId]
        expect(seed ~= nil, 'missing seed ' .. orgId)
        if seed then
            expect(seed.type == org.type, ('type %s: %s~=%s'):format(
                orgId, tostring(seed.type), tostring(org.type)))
            expect(seed.label == org.label, ('label drift ' .. orgId))
            if org.type == 'job' then
                expect(sameList(seed.jobs, org.jobs), ('jobs drift ' .. orgId))
                expect(seed.job_name == org.jobs[1], ('job_name drift ' .. orgId))
            elseif org.type == 'gang' then
                expect(seed.gang == org.gang, ('gang drift ' .. orgId))
                expect(seed.gang_name == org.gang, ('gang_name drift ' .. orgId))
            end
        end
    end
end

check('seed_matches_career_config',
    careerCount == #seeds and #drift == 0,
    ('career=%d seed=%d drift=%s'):format(careerCount, #seeds, table.concat(drift, '; ')))

-- ==============================================================
-- 2. job / gang → org 匹配
-- ==============================================================

check('match_job_police_is_lspd',
    IdentityCore.MatchOrgForJob(seeds, 'police') == 'lspd',
    tostring(IdentityCore.MatchOrgForJob(seeds, 'police')))
check('match_job_mechanic2_is_lscustoms',
    IdentityCore.MatchOrgForJob(seeds, 'mechanic2') == 'lscustoms',
    tostring(IdentityCore.MatchOrgForJob(seeds, 'mechanic2')))
check('match_job_unknown_is_nil',
    IdentityCore.MatchOrgForJob(seeds, 'astronaut') == nil,
    tostring(IdentityCore.MatchOrgForJob(seeds, 'astronaut')))
check('match_job_unemployed_is_nil',
    IdentityCore.MatchOrgForJob(seeds, 'unemployed') == nil,
    tostring(IdentityCore.MatchOrgForJob(seeds, 'unemployed')))
check('match_job_nil_is_safe',
    IdentityCore.MatchOrgForJob(seeds, nil) == nil
        and IdentityCore.MatchOrgForJob(nil, 'police') == nil,
    'nil inputs must return nil')
check('match_gang_cartel_is_cartel',
    IdentityCore.MatchOrgForGang(seeds, 'cartel') == 'cartel',
    tostring(IdentityCore.MatchOrgForGang(seeds, 'cartel')))
check('match_gang_none_is_nil',
    IdentityCore.MatchOrgForGang(seeds, 'none') == nil,
    tostring(IdentityCore.MatchOrgForGang(seeds, 'none')))
check('match_gang_nil_is_safe',
    IdentityCore.MatchOrgForGang(seeds, nil) == nil
        and IdentityCore.MatchOrgForGang(nil, 'cartel') == nil,
    'nil inputs must return nil')

-- ==============================================================
-- 3. metadata.identity.orgs 投影
-- ==============================================================

local membershipRows = {
    { org_id = 'cartel', post = 'cartel', rank_name = 'Sicario', is_primary = 0, status = 'active' },
    { org_id = 'lspd', post = 'police', rank_name = 'Officer', is_primary = 1, status = 'active' },
    { org_id = 'taxi_co', post = 'taxi', rank_name = 'Driver', is_primary = 0, status = 'left' },
}
local projected = IdentityCore.BuildProjectionOrgs(membershipRows)
check('projection_orgs_primary_first',
    #projected == 2
        and projected[1].org_id == 'lspd'
        and projected[2].org_id == 'cartel',
    ('count=%d first=%s'):format(#projected,
        projected[1] and projected[1].org_id or 'nil'))
check('projection_orgs_fields',
    projected[1].post == 'police'
        and projected[1].rank == 'Officer'
        and projected[1].is_primary == true
        and projected[2].is_primary == false
        and projected[2].rank == 'Sicario',
    ('rank=%s primary=%s'):format(
        projected[1] and projected[1].rank or 'nil',
        projected[1] and tostring(projected[1].is_primary) or 'nil'))
check('projection_orgs_filters_non_active',
    #projected == 2,
    ('count=%d'):format(#projected))
check('projection_orgs_empty_safe',
    #IdentityCore.BuildProjectionOrgs({}) == 0,
    'empty rows must produce empty projection')
check('projection_orgs_nil_safe',
    #IdentityCore.BuildProjectionOrgs(nil) == 0,
    'nil rows must produce empty projection')
check('projection_orgs_ignores_broken_rows',
    #IdentityCore.BuildProjectionOrgs({ {}, { org_id = '' } }) == 0,
    'rows without org_id must be ignored')

-- ==============================================================
-- 4. 成员状态机（active → left；left → active 必须新 ref）
-- ==============================================================

local insert = IdentityCore.PlanMemberTransition(nil, {
    status = 'active', post = 'police', rank_name = 'Officer', is_primary = true,
}, 1000, 'job:CID12345678:lspd:1000')
check('transition_nil_current_inserts',
    insert.action == 'insert'
        and insert.row.status == 'active'
        and insert.row.joined_at == 1000
        and insert.row.left_at == nil,
    ('action=%s'):format(tostring(insert.action)))

local toLeft = IdentityCore.PlanMemberTransition({
    status = 'active', ref = 'job:CID12345678:lspd:1', post = 'police',
    rank_name = 'Officer', is_primary = 1,
}, { status = 'left' }, 2000, 'ignored')
check('transition_active_to_left_sets_left_at',
    toLeft.action == 'left'
        and toLeft.row.status == 'left'
        and toLeft.row.left_at == 2000,
    ('action=%s left_at=%s'):format(
        tostring(toLeft.action), tostring(toLeft.row and toLeft.row.left_at)))

local staleRef = IdentityCore.PlanMemberTransition({
    status = 'left', ref = 'job:CID12345678:lspd:1',
}, { status = 'active', post = 'police', rank_name = 'Officer', is_primary = 1 },
    3000, 'job:CID12345678:lspd:1')
check('transition_left_to_active_same_ref_is_rejected',
    staleRef.action == 'reject' and staleRef.reason == 'stale_ref',
    ('action=%s reason=%s'):format(
        tostring(staleRef.action), tostring(staleRef.reason)))

local reactivated = IdentityCore.PlanMemberTransition({
    status = 'left', ref = 'job:CID12345678:lspd:1',
}, { status = 'active', post = 'police', rank_name = 'Officer', is_primary = 1 },
    3000, 'job:CID12345678:lspd:3000')
check('transition_left_to_active_new_ref_reactivates',
    reactivated.action == 'reactivate'
        and reactivated.row.ref == 'job:CID12345678:lspd:3000'
        and reactivated.row.status == 'active'
        and reactivated.row.joined_at == 3000
        and reactivated.row.left_at == nil,
    ('action=%s ref=%s'):format(
        tostring(reactivated.action),
        reactivated.row and tostring(reactivated.row.ref) or 'nil'))

local noop = IdentityCore.PlanMemberTransition({
    status = 'active', ref = 'r', post = 'police', rank_name = 'Officer', is_primary = 1,
}, { status = 'active', post = 'police', rank_name = 'Officer', is_primary = true },
    4000, 'r')
check('transition_same_active_is_noop',
    noop.action == 'noop',
    ('action=%s'):format(tostring(noop.action)))

local promoted = IdentityCore.PlanMemberTransition({
    status = 'active', ref = 'r', post = 'police', rank_name = 'Officer', is_primary = 0,
}, { status = 'active', post = 'police', rank_name = 'Sergeant', is_primary = true },
    4000, 'r')
check('transition_rank_or_primary_change_updates',
    promoted.action == 'update'
        and promoted.row.rank_name == 'Sergeant'
        and promoted.row.is_primary == 1,
    ('action=%s rank=%s'):format(
        tostring(promoted.action),
        promoted.row and tostring(promoted.row.rank_name) or 'nil'))

local suspended = IdentityCore.PlanMemberTransition({
    status = 'suspended', ref = 'r', post = 'police', rank_name = 'Officer', is_primary = 1,
}, { status = 'active', post = 'police', rank_name = 'Officer', is_primary = 1 }, 5000, 'r2')
check('transition_suspended_to_active_is_rejected',
    suspended.action == 'reject' and suspended.reason == 'suspended',
    ('action=%s reason=%s'):format(
        tostring(suspended.action), tostring(suspended.reason)))

local nilDesired = IdentityCore.PlanMemberTransition(nil, nil, 6000, 'r')
check('transition_nil_desired_is_rejected',
    nilDesired.action == 'reject',
    ('action=%s'):format(tostring(nilDesired.action)))

-- ==============================================================
-- 5. 成员 ref
-- ==============================================================

local refA = IdentityCore.MemberRef('job', 'CID12345678', 'lspd', 1000)
local refB = IdentityCore.MemberRef('job', 'CID12345678', 'lspd', 1000)
check('member_ref_is_deterministic',
    refA == refB
        and refA:sub(1, 4) == 'job:'
        and refA:find('lspd', 1, true) ~= nil,
    refA)
check('member_ref_changes_with_generation',
    refA ~= IdentityCore.MemberRef('job', 'CID12345678', 'lspd', 1001),
    'different generation must produce different refs')

-- ==============================================================
-- 输出
-- ==============================================================

local failures = 0
local encoded = {}
for _, row in ipairs(results) do
    if not row.ok then failures = failures + 1 end
    encoded[#encoded + 1] = ('{"name":%q,"ok":%s,"detail":%q}'):format(
        row.name, row.ok and 'true' or 'false', row.detail)
end
io.write(('{"ok":%s,"failed":%d,"results":[%s]}\n'):format(
    failures == 0 and 'true' or 'false', failures, table.concat(encoded, ',')))
os.exit(failures == 0 and 0 or 1)
