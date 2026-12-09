-- identity_can_probe.lua — S2（#540）/ S6（#544）core-identity Can() 探针
--
-- 用法:
--   lua5.4 identity_can_probe.lua <core-identity 资源目录>
--
-- 做法：不复制实现，真加载 config.lua + config/agencies.lua + config/policy.lua
-- + server/identity.lua + server/can.lua。can.lua 按契约只放纯函数
-- （无 FiveM / MySQL / 事件依赖），所以 lua5.4 可以直接跑。
-- 输出最后一行 JSON：{ ok, failed, results = [{ name, ok, detail }] }。

local RESOURCE = arg[1]
if not RESOURCE then
    error('用法: lua5.4 identity_can_probe.lua <core-identity 资源目录>')
end

local function loadSource(relative)
    local path = RESOURCE .. '/' .. relative
    local chunk, err = loadfile(path)
    assert(chunk, '无法加载 ' .. path .. ': ' .. tostring(err))
    return chunk()
end

loadSource('config.lua')
loadSource('config/agencies.lua')
-- S7：court/da/city/treasury agency 定义与 Config.Budget
loadSource('config/legal.lua')
loadSource('config/administration.lua')
loadSource('config/treasury.lua')
loadSource('config/policy.lua')
loadSource('server/identity.lua')
loadSource('server/can.lua')

assert(type(IdentityCore) == 'table', 'can.lua 没有导出 IdentityCore')
assert(type(IdentityCore.Can) == 'function', 'can.lua 没有实现 IdentityCore.Can')

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = {
        name = name,
        ok = ok and true or false,
        detail = tostring(detail or ''),
    }
end

local function hasValue(list, value)
    if type(list) ~= 'table' then return false end
    for _, item in ipairs(list) do
        if item == value then return true end
    end
    return false
end

local function makePlayerData(jobName, grade, onduty, metadata)
    return {
        citizenid = 'CIDPROBE0001',
        job = { name = jobName, grade = { level = grade }, onduty = onduty == true },
        metadata = metadata or {},
    }
end

---projection = { office = {...} } 的简写；rank 可省略，走 rank_name 映射。
local function officeProjectionFor(branch, agency, rankName, rank, status, jurisdiction, expiresAt)
    return {
        class = 'public_office',
        office = {
            office_id = 1,
            ref = 'probe:office:1',
            branch = branch,
            agency = agency,
            rank = rank,
            rank_name = rankName,
            status = status or 'active',
            jurisdiction = jurisdiction,
            expires_at = expiresAt,
        },
    }
end

local function officeProjection(agency, rankName, rank, status, jurisdiction, expiresAt)
    return officeProjectionFor(
        'security', agency, rankName, rank, status, jurisdiction, expiresAt)
end

local function makeActor(jobName, grade, onduty, metadata, projection, dutyOverride)
    return IdentityCore.ResolveActor(
        makePlayerData(jobName, grade, onduty, metadata), projection, dutyOverride)
end

local function lspdActor(rank, onduty, status, jurisdiction)
    return makeActor('police', rank, onduty, {}, officeProjection(
        'lspd', IdentityCore.RankName('lspd', rank) or 'Officer',
        rank, status or 'active', jurisdiction or 'city'))
end

local function can(actorValue, verb, ctx, policy)
    local ok, decision, reason = pcall(IdentityCore.Can, actorValue, verb, nil, ctx, policy)
    return ok, decision, reason
end

local function expectDecision(name, actorValue, verb, ctx, expectedDecision, expectedReason, policy)
    local ok, decision, reason = can(actorValue, verb, ctx, policy)
    local pass = ok and decision == expectedDecision
    if expectedReason ~= nil then
        pass = pass and reason == expectedReason
    end
    check(name, pass, ('ok=%s decision=%s reason=%s expected=%s/%s'):format(
        tostring(ok), tostring(decision), tostring(reason),
        tostring(expectedDecision), tostring(expectedReason)))
end

-- ==============================================================
-- 1. agency 配置 / rank / 辖区（S6）
-- ==============================================================

local agencies = type(Config) == 'table' and type(Config.Agencies) == 'table'
    and Config.Agencies or {}

check('agencies_has_exactly_three_security_agencies',
    agencies.lspd ~= nil and agencies.lssd ~= nil and agencies.fib ~= nil
        and agencies.lspd.branch == 'security'
        and agencies.lssd.branch == 'security'
        and agencies.fib.branch == 'security',
    ('agencies=%s'):format(tostring(agencies)))

check('agency_orgs_are_lspd_job_and_lssd_fib_agency',
    agencies.lspd.org == 'lspd' and agencies.lspd.org_type == 'job'
        and agencies.lssd.org == 'lssd' and agencies.lssd.org_type == 'agency'
        and agencies.fib.org == 'fib' and agencies.fib.org_type == 'agency',
    ('lspd=%s lssd=%s fib=%s'):format(
        tostring(agencies.lspd and agencies.lspd.org_type),
        tostring(agencies.lssd and agencies.lssd.org_type),
        tostring(agencies.fib and agencies.fib.org_type)))

check('agency_rank_ladders_are_0_to_4',
    #agencies.lspd.ranks == 5 and #agencies.lssd.ranks == 5 and #agencies.fib.ranks == 5
        and IdentityCore.ResolveRank('lspd', 'Recruit') == 0
        and IdentityCore.ResolveRank('lspd', 'Sergeant') == 2
        and IdentityCore.ResolveRank('lspd', 'Chief') == 4
        and IdentityCore.ResolveRank('lssd', 'Sheriff') == 4
        and IdentityCore.ResolveRank('fib', 'SAC') == 4
        and IdentityCore.ResolveRank('fib', 'Bogus') == nil,
    ('lspd_sergeant=%s fib_bogus=%s'):format(
        tostring(IdentityCore.ResolveRank('lspd', 'Sergeant')),
        tostring(IdentityCore.ResolveRank('fib', 'Bogus'))))

check('jurisdiction_maps_region_ids',
    IdentityCore.JurisdictionForRegion('south_ls') == 'city'
        and IdentityCore.JurisdictionForRegion('central_ls') == 'city'
        and IdentityCore.JurisdictionForRegion('sandy') == 'county'
        and IdentityCore.JurisdictionForRegion('paleto') == 'county'
        and IdentityCore.JurisdictionForRegion('city_wide') == 'city'
        and IdentityCore.JurisdictionForRegion('city') == 'city'
        and IdentityCore.JurisdictionForRegion('county') == 'county'
        and IdentityCore.JurisdictionForRegion('atlantis') == 'city'
        and IdentityCore.JurisdictionForRegion(nil) == nil,
    ('south_ls=%s sandy=%s unknown=%s nil=%s'):format(
        tostring(IdentityCore.JurisdictionForRegion('south_ls')),
        tostring(IdentityCore.JurisdictionForRegion('sandy')),
        tostring(IdentityCore.JurisdictionForRegion('atlantis')),
        tostring(IdentityCore.JurisdictionForRegion(nil))))

check('agency_legal_basis_is_federal_only_for_fib',
    type(Config.LegalBasis) == 'table'
        and Config.LegalBasis.fib == 'federal'
        and Config.LegalBasis.lspd == nil
        and Config.LegalBasis.lssd == nil,
    ('fib=%s'):format(tostring(Config.LegalBasis and Config.LegalBasis.fib)))

-- ==============================================================
-- 2. 策略表形状（声明式数据；S6 起九个 verb）
-- ==============================================================

local policy = type(Config) == 'table' and type(Config.Policy) == 'table'
    and Config.Policy or {}

local policyVerbs = {}
for verb in pairs(policy) do policyVerbs[#policyVerbs + 1] = verb end
table.sort(policyVerbs)

local expectedVerbs = {
    'cert.issue',
    'city.budget.spend',
    'document.verify',
    'justice.bail',
    'justice.charge',
    'justice.sentence',
    'justice.warrant.issue',
    'legal.defend',
    'police.arrest',
    'police.cite',
    'police.evidence',
    'police.impound',
    'police.search',
    'skill.mining',
    'treasury.audit',
    'treasury.rate.set',
}
check('policy_has_exactly_sixteen_verbs',
    #policyVerbs == #expectedVerbs,
    ('verbs=%s'):format(table.concat(policyVerbs, ',')))
for index, verb in ipairs(expectedVerbs) do
    check('policy_verb_' .. index .. '_is_' .. verb:gsub('%.', '_'),
        policyVerbs[index] == verb,
        ('got=%s want=%s'):format(tostring(policyVerbs[index]), verb))
end

for _, verb in ipairs({
    'police.arrest', 'police.cite', 'police.search',
    'police.impound', 'police.evidence',
}) do
    local office = (policy[verb] or {}).office or {}
    check('policy_' .. verb:gsub('%.', '_') .. '_is_security_three_agencies',
        office.branch == 'security'
            and hasValue(office.agencies, 'lspd')
            and hasValue(office.agencies, 'lssd')
            and hasValue(office.agencies, 'fib')
            and tonumber(office.min_rank) == 1
            and office.duty == true
            and hasValue(office.jurisdictions, 'city')
            and hasValue(office.jurisdictions, 'county')
            and type(office.legal_basis) == 'table'
            and office.legal_basis.fib == 'federal',
        ('branch=%s agencies=%s min_rank=%s duty=%s legal=%s'):format(
            tostring(office.branch),
            tostring(office.agencies and #office.agencies or 0),
            tostring(office.min_rank), tostring(office.duty),
            tostring(office.legal_basis and office.legal_basis.fib)))
end

local sentenceOffice = (policy['justice.sentence'] or {}).office or {}
check('policy_sentence_is_legal_court_rank2_state_without_duty',
    sentenceOffice.branch == 'legal'
        and hasValue(sentenceOffice.agencies, 'court')
        and tonumber(sentenceOffice.min_rank) == 2
        and not sentenceOffice.duty
        and hasValue(sentenceOffice.jurisdictions, 'state'),
    ('branch=%s min_rank=%s duty=%s'):format(
        tostring(sentenceOffice.branch), tostring(sentenceOffice.min_rank),
        tostring(sentenceOffice.duty)))

local certRule = policy['cert.issue'] or {}
check('policy_cert_reads_qual_id_as_active',
    type(certRule.qualification) == 'table'
        and certRule.qualification.param == 'qual_id'
        and certRule.qualification.status == 'active',
    ('qualification=%s'):format(tostring(certRule.qualification)))

local skillRule = policy['skill.mining'] or {}
local skillQual = skillRule.qualification or {}
check('policy_skill_mining_reads_qual_id_as_active',
    type(skillRule.office) ~= 'table'
        and skillQual.param == 'qual_id'
        and skillQual.status == 'active',
    ('qualification=%s'):format(tostring(skillQual)))

local verifyOffice = (policy['document.verify'] or {}).office or {}
check('policy_document_verify_matches_police',
    verifyOffice.branch == 'security'
        and hasValue(verifyOffice.agencies, 'lspd')
        and tonumber(verifyOffice.min_rank) == 1
        and verifyOffice.duty == true
        and hasValue(verifyOffice.jurisdictions, 'city'),
    ('branch=%s min_rank=%s duty=%s'):format(
        tostring(verifyOffice.branch), tostring(verifyOffice.min_rank),
        tostring(verifyOffice.duty)))

-- ==============================================================
-- 2b. S7（#545）agency / 策略形状
-- ==============================================================

check('agencies_include_s7_legal_admin_treasury',
    type(agencies.court) == 'table' and agencies.court.branch == 'legal'
        and agencies.court.org == 'courthouse' and agencies.court.org_type == 'job'
        and type(agencies.da) == 'table' and agencies.da.branch == 'legal'
        and agencies.da.org == 'da' and agencies.da.org_type == 'agency'
        and type(agencies.city) == 'table' and agencies.city.branch == 'administration'
        and agencies.city.org == 'cityhall' and agencies.city.org_type == 'job'
        and type(agencies.treasury) == 'table' and agencies.treasury.branch == 'treasury'
        and agencies.treasury.org == 'treasury' and agencies.treasury.org_type == 'agency',
    ('court=%s da=%s city=%s treasury=%s'):format(
        tostring(agencies.court and agencies.court.org_type),
        tostring(agencies.da and agencies.da.org_type),
        tostring(agencies.city and agencies.city.org_type),
        tostring(agencies.treasury and agencies.treasury.org_type)))

check('s7_rank_ladders_and_grade2_mapping',
    IdentityCore.ResolveRank('court', 'Magistrate') == 2
        and IdentityCore.ResolveRank('court', 'Judge') == 3
        and IdentityCore.ResolveRank('court', 'Chief Justice') == 4
        and IdentityCore.ResolveRank('court', 'Bailiff') == 1
        and IdentityCore.ResolveRank('da', 'ADA') == 0
        and IdentityCore.ResolveRank('da', 'District Attorney') == 3
        and IdentityCore.ResolveRank('city', 'Mayor') == 4
        and IdentityCore.ResolveRank('treasury', 'Director') == 2
        and IdentityCore.ResolveRank('treasury', 'Commissioner') == 3,
    ('court_magistrate=%s city_mayor=%s treasury_director=%s'):format(
        tostring(IdentityCore.ResolveRank('court', 'Magistrate')),
        tostring(IdentityCore.ResolveRank('city', 'Mayor')),
        tostring(IdentityCore.ResolveRank('treasury', 'Director'))))

check('s7_budget_caps_are_registered',
    type(Config.Budget) == 'table'
        and tonumber(Config.Budget.per_spend) == 50000
        and tonumber(Config.Budget.per_day) == 200000,
    ('per_spend=%s per_day=%s'):format(
        tostring(Config.Budget and Config.Budget.per_spend),
        tostring(Config.Budget and Config.Budget.per_day)))

check('bar_qual_is_in_catalog',
    type(Config.QuaidCatalog) == 'table'
        and type(Config.QuaidCatalog.bar) == 'table'
        and Config.QuaidCatalog.bar.kind == 'permit',
    ('bar=%s'):format(tostring(Config.QuaidCatalog and Config.QuaidCatalog.bar)))

local chargeOffice = (policy['justice.charge'] or {}).office or {}
check('policy_charge_is_da_rank0_county',
    chargeOffice.branch == 'legal'
        and hasValue(chargeOffice.agencies, 'da')
        and tonumber(chargeOffice.min_rank) == 0
        and not chargeOffice.duty
        and hasValue(chargeOffice.jurisdictions, 'county'),
    ('agencies=%s min_rank=%s'):format(
        tostring(chargeOffice.agencies and #chargeOffice.agencies or 0),
        tostring(chargeOffice.min_rank)))

local warrantOffice = (policy['justice.warrant.issue'] or {}).office or {}
local bailOffice = (policy['justice.bail'] or {}).office or {}
check('policy_warrant_and_bail_are_court_state',
    warrantOffice.branch == 'legal' and hasValue(warrantOffice.agencies, 'court')
        and tonumber(warrantOffice.min_rank) == 2
        and hasValue(warrantOffice.jurisdictions, 'state')
        and bailOffice.branch == 'legal' and hasValue(bailOffice.agencies, 'court')
        and tonumber(bailOffice.min_rank) == 1
        and hasValue(bailOffice.jurisdictions, 'state'),
    ('warrant_rank=%s bail_rank=%s'):format(
        tostring(warrantOffice.min_rank), tostring(bailOffice.min_rank)))

local defendRule = policy['legal.defend'] or {}
check('policy_legal_defend_reads_bar_and_lawfirm',
    type(defendRule.office) ~= 'table'
        and type(defendRule.qualification) == 'table'
        and defendRule.qualification.param == 'qual_id'
        and defendRule.qualification.status == 'active'
        and type(defendRule.affiliation) == 'table'
        and defendRule.affiliation.org_id == 'lawfirm',
    ('qual=%s affiliation=%s'):format(
        tostring(defendRule.qualification and defendRule.qualification.param),
        tostring(defendRule.affiliation and defendRule.affiliation.org_id)))

local budgetOffice = (policy['city.budget.spend'] or {}).office or {}
check('policy_budget_is_city_mayor',
    budgetOffice.branch == 'administration'
        and hasValue(budgetOffice.agencies, 'city')
        and tonumber(budgetOffice.min_rank) == 4
        and not budgetOffice.duty
        and hasValue(budgetOffice.jurisdictions, 'city'),
    ('branch=%s min_rank=%s'):format(
        tostring(budgetOffice.branch), tostring(budgetOffice.min_rank)))

local auditOffice = (policy['treasury.audit'] or {}).office or {}
local rateOffice = (policy['treasury.rate.set'] or {}).office or {}
check('policy_treasury_audit_and_rate_are_state',
    auditOffice.branch == 'treasury'
        and hasValue(auditOffice.agencies, 'treasury')
        and tonumber(auditOffice.min_rank) == 0
        and hasValue(auditOffice.jurisdictions, 'state')
        and rateOffice.branch == 'treasury'
        and hasValue(rateOffice.agencies, 'treasury')
        and tonumber(rateOffice.min_rank) == 2
        and hasValue(rateOffice.jurisdictions, 'state'),
    ('audit_rank=%s rate_rank=%s'):format(
        tostring(auditOffice.min_rank), tostring(rateOffice.min_rank)))

-- ==============================================================
-- 3. ResolveActor：office 只认投影；job 派生降级为 legacy 影子
-- ==============================================================

local policeActor = makeActor('police', 3, true)
check('resolve_police_without_projection_is_legacy',
    type(policeActor) == 'table'
        and type(policeActor.office) == 'table'
        and policeActor.office.source == 'legacy'
        and policeActor.office.agency == 'lspd'
        and policeActor.office.rank == 3
        and policeActor.duty == true
        and policeActor.job == 'police',
    ('office_source=%s agency=%s rank=%s'):format(
        policeActor.office and tostring(policeActor.office.source) or 'nil',
        policeActor.office and tostring(policeActor.office.agency) or 'nil',
        policeActor.office and tostring(policeActor.office.rank) or 'nil'))

local judgeActor = makeActor('judge', 2, false)
check('resolve_judge_without_projection_is_legacy',
    type(judgeActor) == 'table'
        and type(judgeActor.office) == 'table'
        and judgeActor.office.source == 'legacy'
        and judgeActor.office.agency == 'court'
        and judgeActor.office.rank == 2
        and judgeActor.office.jurisdiction == 'state'
        and judgeActor.duty == false,
    ('office_source=%s agency=%s'):format(
        judgeActor.office and tostring(judgeActor.office.source) or 'nil',
        judgeActor.office and tostring(judgeActor.office.agency) or 'nil'))

local projectedActor = makeActor('police', 0, false, {}, officeProjection(
    'lspd', 'Sergeant', nil, 'active', 'city'))
check('resolve_projection_office_maps_rank_name_to_level',
    type(projectedActor.office) == 'table'
        and projectedActor.office.source == 'projection'
        and projectedActor.office.rank == 2
        and projectedActor.office.rank_name == 'Sergeant'
        and projectedActor.office.rank_error == nil
        and projectedActor.class == 'public_office',
    ('rank=%s rank_error=%s source=%s'):format(
        tostring(projectedActor.office and projectedActor.office.rank),
        tostring(projectedActor.office and projectedActor.office.rank_error),
        tostring(projectedActor.office and projectedActor.office.source)))

local unknownRankActor = makeActor('police', 0, false, {}, officeProjection(
    'lspd', 'Bogus', nil, 'active', 'city'))
check('resolve_projection_unknown_rank_is_flagged',
    type(unknownRankActor.office) == 'table'
        and unknownRankActor.office.rank == nil
        and unknownRankActor.office.rank_error == 'unknown_rank',
    ('rank_error=%s'):format(
        tostring(unknownRankActor.office and unknownRankActor.office.rank_error)))

local civilianActor = makeActor('unemployed', 0, false)
check('resolve_civilian_has_no_office',
    type(civilianActor) == 'table'
        and civilianActor.office == nil
        and civilianActor.class == 'civilian'
        and civilianActor.duty == false,
    ('office=%s class=%s'):format(
        tostring(civilianActor.office), tostring(civilianActor.class)))

local projectedClass = makeActor('unemployed', 0, false, {}, {
    class = 'public_office',
    quals = { ['drive.light'] = { status = 'active', kind = 'permit' } },
})
check('resolve_projection_class_is_preferred',
    projectedClass.class == 'public_office',
    ('class=%s'):format(tostring(projectedClass.class)))

local prefixedActor = makeActor('unemployed', 0, false, {
    cert_status = { driver = 'revoked' },
}, {
    class = 'civilian',
    quals = { ['drive.light'] = { status = 'active', kind = 'permit' } },
})
check('resolve_quals_prefer_projection_over_legacy',
    prefixedActor.quals['drive.light'] ~= nil
        and prefixedActor.quals['drive.light'].status == 'active',
    ('status=%s'):format(
        prefixedActor.quals['drive.light'] and prefixedActor.quals['drive.light'].status or 'nil'))

local fallbackActor = makeActor('unemployed', 0, false, {
    cert_status = { driver = 'held' },
})
check('resolve_quals_fallback_to_legacy_certificates',
    fallbackActor.quals['drive.light'] ~= nil
        and fallbackActor.quals['drive.light'].status == 'active',
    ('status=%s'):format(
        fallbackActor.quals['drive.light'] and fallbackActor.quals['drive.light'].status or 'nil'))

local okNilActor, nilActor = pcall(IdentityCore.ResolveActor, nil)
check('resolve_nil_is_safe', okNilActor and nilActor == nil,
    'ok=' .. tostring(okNilActor))
local okStringActor, stringActor = pcall(IdentityCore.ResolveActor, 'not-a-table')
check('resolve_non_table_is_safe', okStringActor and stringActor == nil,
    'ok=' .. tostring(okStringActor))
local okEmptyActor, emptyActor = pcall(IdentityCore.ResolveActor, {})
check('resolve_empty_table_is_safe',
    okEmptyActor and type(emptyActor) == 'table' and emptyActor.office == nil,
    'ok=' .. tostring(okEmptyActor))

-- Q4=A：服务端缓存注入的 duty 覆盖 job.onduty。
local overrideActor = makeActor('police', 3, false, {}, officeProjection(
    'lspd', 'Lieutenant', 3, 'active', 'city'), true)
check('resolve_duty_override_beats_job_projection',
    overrideActor.duty == true,
    ('duty=%s'):format(tostring(overrideActor.duty)))
local overrideOff = makeActor('police', 3, true, {}, officeProjection(
    'lspd', 'Lieutenant', 3, 'active', 'city'), false)
check('resolve_duty_override_off_beats_onduty_job',
    overrideOff.duty == false,
    ('duty=%s'):format(tostring(overrideOff.duty)))

-- ==============================================================
-- 4. Can()：五个执法 verb（LSPD 基线）
-- ==============================================================

local cityCtx = { region = 'city' }
for _, verb in ipairs({
    'police.arrest', 'police.cite', 'police.search',
    'police.impound', 'police.evidence',
}) do
    expectDecision(verb:gsub('%.', '_') .. '_lspd_active_duty_city_allows',
        lspdActor(3, true), verb, cityCtx, 'allow', nil)
end

expectDecision('arrest_off_duty_is_denied',
    lspdActor(3, false), 'police.arrest', cityCtx, 'deny', 'off_duty')
expectDecision('arrest_grade0_is_rank_too_low',
    lspdActor(0, true), 'police.arrest', cityCtx, 'deny', 'rank_too_low')
expectDecision('arrest_suspended_office_is_denied',
    lspdActor(3, true, 'suspended'), 'police.arrest', cityCtx,
    'deny', 'office_suspended')
expectDecision('arrest_removed_office_is_denied',
    lspdActor(3, true, 'removed'), 'police.arrest', cityCtx, 'deny', 'no_office')
expectDecision('arrest_expired_office_is_denied',
    lspdActor(3, true, 'expired'), 'police.arrest', cityCtx, 'deny', 'no_office')
expectDecision('arrest_unknown_rank_is_denied',
    makeActor('police', 0, true, {}, officeProjection(
        'lspd', 'Bogus', nil, 'active', 'city')),
    'police.arrest', cityCtx, 'deny', 'unknown_rank')

-- 读时过期：投影可能是到期前写的，Can() 必须按 expires_at 重新判定。
local staleOfficeActor = makeActor('police', 3, true, {}, officeProjection(
    'lspd', 'Lieutenant', 3, 'active', 'city', '2020-01-01 00:00:00'))
check('resolve_projection_office_read_time_expiry_is_expired',
    type(staleOfficeActor.office) == 'table'
        and staleOfficeActor.office.status == 'expired',
    ('status=%s'):format(
        staleOfficeActor.office and tostring(staleOfficeActor.office.status) or 'nil'))
expectDecision('arrest_projection_expired_at_read_time_is_denied',
    staleOfficeActor, 'police.arrest', cityCtx, 'deny', 'no_office')
local futureOfficeActor = makeActor('police', 3, true, {}, officeProjection(
    'lspd', 'Lieutenant', 3, 'active', 'city', '2030-01-01 00:00:00'))
expectDecision('arrest_projection_not_yet_expired_allows',
    futureOfficeActor, 'police.arrest', cityCtx, 'allow', nil)

-- S6：job 派生的 legacy office 不再被 Can 接受。
expectDecision('arrest_legacy_job_office_is_denied',
    makeActor('police', 3, true), 'police.arrest', cityCtx, 'deny', 'no_office')
expectDecision('arrest_civilian_has_no_office',
    makeActor('unemployed', 0, true), 'police.arrest', cityCtx, 'deny', 'no_office')

-- 辖区
expectDecision('arrest_lssd_in_city_is_out_of_jurisdiction',
    makeActor('police', 3, true, {}, officeProjection(
        'lssd', 'Sergeant', 2, 'active', 'county')),
    'police.arrest', cityCtx, 'deny', 'out_of_jurisdiction')
expectDecision('arrest_lssd_in_county_allows',
    makeActor('police', 3, true, {}, officeProjection(
        'lssd', 'Sergeant', 2, 'active', 'county')),
    'police.arrest', { region = 'sandy' }, 'allow', nil)
expectDecision('arrest_lspd_in_county_is_out_of_jurisdiction',
    lspdActor(3, true), 'police.arrest', { region = 'sandy' },
    'deny', 'out_of_jurisdiction')
expectDecision('arrest_nil_region_is_unknown_region',
    lspdActor(3, true), 'police.arrest', nil, 'deny', 'unknown_region')
expectDecision('arrest_unknown_region_id_falls_back_to_city',
    lspdActor(3, true), 'police.arrest', { region = 'atlantis' }, 'allow', nil)

-- FIB（Q2=A）
local fibActor = makeActor('police', 3, true, {}, officeProjection(
    'fib', 'ASAC', 3, 'active', 'federal'))
expectDecision('arrest_fib_without_legal_basis_is_denied',
    fibActor, 'police.arrest', cityCtx, 'deny', 'no_legal_basis')
expectDecision('arrest_fib_with_federal_basis_skips_jurisdiction',
    fibActor, 'police.arrest', { region = 'city', legal_basis = 'federal' },
    'allow', nil)
expectDecision('arrest_fib_with_federal_basis_and_nil_region_allows',
    fibActor, 'police.arrest', { legal_basis = 'federal' }, 'allow', nil)

local wrongAgencyActor = makeActor('police', 3, true, {}, {
    class = 'public_office',
    office = { branch = 'security', agency = 'bcso', rank = 3,
        rank_name = 'Sergeant', status = 'active', jurisdiction = 'county',
        source = 'projection' },
})
expectDecision('arrest_wrong_agency_is_denied',
    wrongAgencyActor, 'police.arrest', { region = 'sandy' }, 'deny', 'wrong_agency')

-- ==============================================================
-- 5. Can()：justice.sentence / document.verify / cert / skill
-- ==============================================================

local judgeProjection = {
    class = 'public_office',
    office = {
        office_id = 2, ref = 'probe:judge',
        branch = 'legal', agency = 'court', rank = 2, rank_name = 'Judge',
        status = 'active', jurisdiction = 'state', source = 'projection',
    },
}
expectDecision('sentence_judge_rank2_allows_without_duty',
    makeActor('judge', 2, false, {}, judgeProjection),
    'justice.sentence', { region = 'state' }, 'allow', nil)
expectDecision('sentence_judge_nil_region_is_unknown_region',
    makeActor('judge', 2, false, {}, judgeProjection),
    'justice.sentence', nil, 'deny', 'unknown_region')
expectDecision('sentence_judge_rank1_is_rank_too_low',
    makeActor('judge', 0, false, {}, {
        class = 'public_office',
        office = { branch = 'legal', agency = 'court', rank = 1,
            rank_name = 'Magistrate', status = 'active',
            jurisdiction = 'state', source = 'projection' },
    }), 'justice.sentence', { region = 'state' }, 'deny', 'rank_too_low')
expectDecision('sentence_police_has_no_legal_office',
    lspdActor(3, true), 'justice.sentence', { region = 'state' },
    'deny', 'no_office')

expectDecision('verify_police_active_duty_city_allows',
    lspdActor(1, true), 'document.verify', { target = 42, region = 'city' },
    'allow', nil)
expectDecision('verify_off_duty_is_denied',
    lspdActor(1, false), 'document.verify', { target = 42, region = 'city' },
    'deny', 'off_duty')

local activeQualActor = makeActor('unemployed', 0, false, {}, {
    class = 'civilian',
    quals = { ['drive.light'] = { status = 'active', kind = 'permit' } },
})
expectDecision('cert_active_qual_allows',
    activeQualActor, 'cert.issue', { qual_id = 'drive.light' }, 'allow', nil)

local suspendedQualActor = makeActor('unemployed', 0, false, {}, {
    class = 'civilian',
    quals = { ['drive.light'] = { status = 'suspended', kind = 'permit' } },
})
expectDecision('cert_suspended_qual_is_denied',
    suspendedQualActor, 'cert.issue', { qual_id = 'drive.light' },
    'deny', 'qual_suspended')

local revokedQualActor = makeActor('unemployed', 0, false, {}, {
    class = 'civilian',
    quals = { ['drive.light'] = { status = 'revoked', kind = 'permit' } },
})
expectDecision('cert_revoked_qual_is_denied',
    revokedQualActor, 'cert.issue', { qual_id = 'drive.light' },
    'deny', 'qual_revoked')

local missingQualActor = makeActor('unemployed', 0, false, {}, {
    class = 'civilian',
    quals = {},
})
expectDecision('cert_missing_qual_is_denied',
    missingQualActor, 'cert.issue', { qual_id = 'drive.light' },
    'deny', 'qual_missing')
expectDecision('cert_missing_ctx_qual_id_is_denied',
    activeQualActor, 'cert.issue', nil, 'deny', 'qual_missing')

local legacyQualActor = makeActor('unemployed', 0, false, {
    cert_status = { driver = 'held' },
})
expectDecision('cert_legacy_fallback_allows',
    legacyQualActor, 'cert.issue', { qual_id = 'drive.light' }, 'allow', nil)

local aliasDriverActor = makeActor('unemployed', 0, false, {}, {
    class = 'civilian',
    quals = { ['drive.light'] = { status = 'active', kind = 'permit' } },
})
expectDecision('cert_legacy_driver_aliases_to_drive_light',
    aliasDriverActor, 'cert.issue', { qual_id = 'driver' }, 'allow', nil)

local aliasPilotActor = makeActor('unemployed', 0, false, {}, {
    class = 'civilian',
    quals = { ['air.fixed'] = { status = 'active', kind = 'permit' } },
})
expectDecision('cert_legacy_pilot_aliases_to_air_fixed',
    aliasPilotActor, 'cert.issue', { qual_id = 'pilot' }, 'allow', nil)

local aliasHeavyActor = makeActor('unemployed', 0, false, {}, {
    class = 'civilian',
    quals = { ['drive.heavy'] = { status = 'active', kind = 'permit' } },
})
expectDecision('cert_legacy_heavy_aliases_to_drive_heavy',
    aliasHeavyActor, 'cert.issue', { qual_id = 'heavy' }, 'allow', nil)

expectDecision('cert_alias_missing_still_denied',
    aliasDriverActor, 'cert.issue', { qual_id = 'business' }, 'deny', 'qual_missing')

local okNilNorm, nilNorm = pcall(IdentityCore.NormalizeQualId, nil)
local okNumberNorm, numberNorm = pcall(IdentityCore.NormalizeQualId, 42)
local okUnknownNorm, unknownNorm = pcall(IdentityCore.NormalizeQualId, 'business')
local okKnownNorm, knownNorm = pcall(IdentityCore.NormalizeQualId, 'driver')
check('normalize_qual_id_is_safe',
    okNilNorm and nilNorm == nil
        and okNumberNorm and numberNorm == nil
        and okUnknownNorm and unknownNorm == 'business'
        and okKnownNorm and knownNorm == 'drive.light',
    ('nil=%s number=%s unknown=%s known=%s'):format(
        tostring(nilNorm), tostring(numberNorm), tostring(unknownNorm), tostring(knownNorm)))

-- ==============================================================
-- 6. Can()：skill.mining（S5）
-- ==============================================================

local civilianMiner = makeActor('unemployed', 0, false, {}, {
    class = 'civilian',
    quals = { ['mining'] = { status = 'active', kind = 'skill' } },
})
expectDecision('skill_mining_active_allows',
    civilianMiner, 'skill.mining', { qual_id = 'mining' }, 'allow', nil)

expectDecision('skill_mining_missing_denies',
    makeActor('unemployed', 0, false), 'skill.mining', { qual_id = 'mining' },
    'deny', 'qual_missing')

local suspendedMiner = makeActor('unemployed', 0, false, {}, {
    class = 'civilian',
    quals = { ['mining'] = { status = 'suspended', kind = 'skill' } },
})
expectDecision('skill_mining_suspended_denies',
    suspendedMiner, 'skill.mining', { qual_id = 'mining' },
    'deny', 'qual_suspended')

local revokedMiner = makeActor('unemployed', 0, false, {}, {
    class = 'civilian',
    quals = { ['mining'] = { status = 'revoked', kind = 'skill' } },
})
expectDecision('skill_mining_revoked_denies',
    revokedMiner, 'skill.mining', { qual_id = 'mining' },
    'deny', 'qual_revoked')

expectDecision('skill_mining_police_without_skill_denied',
    lspdActor(3, true), 'skill.mining', { qual_id = 'mining' },
    'deny', 'qual_missing')

-- ==============================================================
-- 6b. S7（#545）法律 / 行政 / 财政 Can 矩阵
-- ==============================================================

local function s7Actor(branch, agency, rankName, rank, jurisdiction, orgs, quals)
    local projection = officeProjectionFor(
        branch, agency, rankName, rank, 'active', jurisdiction)
    projection.orgs = orgs or {}
    projection.quals = quals or {}
    return makeActor('unemployed', 0, false, {}, projection)
end

-- 法院：sentence / warrant / bail
local judgeS7 = s7Actor('legal', 'court', 'Judge', 3, 'state')
expectDecision('s7_sentence_judge_allows',
    judgeS7, 'justice.sentence', { region = 'state' }, 'allow', nil)
expectDecision('s7_sentence_magistrate_rank2_allows',
    s7Actor('legal', 'court', 'Magistrate', 2, 'state'),
    'justice.sentence', { region = 'state' }, 'allow', nil)
expectDecision('s7_sentence_clerk_rank0_denied',
    s7Actor('legal', 'court', 'Clerk', 0, 'state'),
    'justice.sentence', { region = 'state' }, 'deny', 'rank_too_low')
expectDecision('s7_sentence_legacy_judge_job_denied',
    makeActor('judge', 3, false), 'justice.sentence', { region = 'state' },
    'deny', 'no_office')
expectDecision('s7_sentence_judge_in_city_denied',
    judgeS7, 'justice.sentence', { region = 'city' }, 'deny', 'out_of_jurisdiction')

local daActor = s7Actor('legal', 'da', 'ADA', 0, 'county')
expectDecision('s7_charge_da_rank0_allows',
    daActor, 'justice.charge', { region = 'sandy' }, 'allow', nil)
expectDecision('s7_charge_da_in_city_denied',
    daActor, 'justice.charge', { region = 'city' }, 'deny', 'out_of_jurisdiction')
expectDecision('s7_charge_court_is_wrong_agency',
    judgeS7, 'justice.charge', { region = 'sandy' }, 'deny', 'wrong_agency')

local bailiff = s7Actor('legal', 'court', 'Bailiff', 1, 'state')
expectDecision('s7_warrant_judge_rank3_allows',
    judgeS7, 'justice.warrant.issue', { region = 'state' }, 'allow', nil)
expectDecision('s7_warrant_bailiff_rank1_denied',
    bailiff, 'justice.warrant.issue', { region = 'state' }, 'deny', 'rank_too_low')
expectDecision('s7_bail_bailiff_rank1_allows',
    bailiff, 'justice.bail', { region = 'state' }, 'allow', nil)
expectDecision('s7_bail_clerk_rank0_denied',
    s7Actor('legal', 'court', 'Clerk', 0, 'state'),
    'justice.bail', { region = 'state' }, 'deny', 'rank_too_low')

-- 市长预算
local mayor = s7Actor('administration', 'city', 'Mayor', 4, 'city')
expectDecision('s7_budget_mayor_allows',
    mayor, 'city.budget.spend', { region = 'city' }, 'allow', nil)
expectDecision('s7_budget_deputy_mayor_denied',
    s7Actor('administration', 'city', 'Deputy Mayor', 1, 'city'),
    'city.budget.spend', { region = 'city' }, 'deny', 'rank_too_low')
expectDecision('s7_budget_mayor_in_county_denied',
    mayor, 'city.budget.spend', { region = 'sandy' }, 'deny', 'out_of_jurisdiction')

-- 财政
local auditor = s7Actor('treasury', 'treasury', 'Auditor', 0, 'state')
local director = s7Actor('treasury', 'treasury', 'Director', 2, 'state')
expectDecision('s7_treasury_audit_auditor_allows',
    auditor, 'treasury.audit', { region = 'state' }, 'allow', nil)
expectDecision('s7_treasury_rate_auditor_denied',
    auditor, 'treasury.rate.set', { region = 'state' }, 'deny', 'rank_too_low')
expectDecision('s7_treasury_rate_director_allows',
    director, 'treasury.rate.set', { region = 'state' }, 'allow', nil)
expectDecision('s7_treasury_audit_civilian_denied',
    makeActor('unemployed', 0, false), 'treasury.audit', { region = 'state' },
    'deny', 'no_office')

-- 律师：bar 资质 + lawfirm 组织（不是 office）
local function defendActor(qualStatus, orgs)
    local projection = { class = 'civilian', orgs = orgs or {}, quals = {} }
    if qualStatus then
        projection.quals.bar = { status = qualStatus, kind = 'permit' }
    end
    return makeActor('lawyer', 0, false, {}, projection)
end

local activeLawyer = defendActor('active', { { org_id = 'lawfirm' } })
expectDecision('s7_defend_bar_and_lawfirm_allows',
    activeLawyer, 'legal.defend', { qual_id = 'bar' }, 'allow', nil)
expectDecision('s7_defend_missing_bar_denied',
    defendActor(nil, { { org_id = 'lawfirm' } }),
    'legal.defend', { qual_id = 'bar' }, 'deny', 'qual_missing')
expectDecision('s7_defend_suspended_bar_denied',
    defendActor('suspended', { { org_id = 'lawfirm' } }),
    'legal.defend', { qual_id = 'bar' }, 'deny', 'qual_suspended')
expectDecision('s7_defend_missing_lawfirm_denied',
    defendActor('active', {}),
    'legal.defend', { qual_id = 'bar' }, 'deny', 'no_affiliation')
expectDecision('s7_defend_left_lawfirm_denied',
    defendActor('active', { { org_id = 'lawfirm', status = 'left' } }),
    'legal.defend', { qual_id = 'bar' }, 'deny', 'no_affiliation')
expectDecision('s7_defend_missing_ctx_qual_denied',
    activeLawyer, 'legal.defend', nil, 'deny', 'qual_missing')
expectDecision('s7_defend_lawyer_job_alone_is_not_enough',
    makeActor('lawyer', 0, false, {}, {
        class = 'civilian',
        orgs = {},
        quals = { bar = { status = 'active', kind = 'permit' } },
    }),
    'legal.defend', { qual_id = 'bar' }, 'deny', 'no_affiliation')

check('resolve_projection_keeps_orgs',
    type(activeLawyer.orgs) == 'table' and #activeLawyer.orgs == 1
        and activeLawyer.orgs[1].org_id == 'lawfirm',
    ('orgs=%d'):format(type(activeLawyer.orgs) == 'table' and #activeLawyer.orgs or -1))
check('resolve_without_projection_has_empty_orgs',
    type(makeActor('unemployed', 0, false).orgs) == 'table'
        and #makeActor('unemployed', 0, false).orgs == 0,
    'orgs 缺省空表')

-- ==============================================================
-- 7. 未登记 verb / nil actor
-- ==============================================================

expectDecision('unregistered_verb_returns_not_policy',
    lspdActor(3, true), 'police.not_registered', cityCtx, 'not_policy', 'not_policy')
expectDecision('nil_actor_returns_no_actor',
    nil, 'police.arrest', cityCtx, 'deny', 'no_actor')

local okWeird, weirdDecision = pcall(IdentityCore.Can, 'not-an-actor', 'police.arrest')
check('non_table_actor_returns_no_actor',
    okWeird and weirdDecision == 'deny',
    ('ok=%s decision=%s'):format(tostring(okWeird), tostring(weirdDecision)))

-- ==============================================================
-- 8. ShadowCompare：legacy vs new 的确定性对照
-- ==============================================================

local sameAllow = IdentityCore.ShadowCompare(true, 'allow')
check('shadow_compare_matching_allow_has_no_mismatch',
    sameAllow.mismatch == false,
    'mismatch=' .. tostring(sameAllow.mismatch))
local sameDeny = IdentityCore.ShadowCompare(false, 'deny')
check('shadow_compare_matching_deny_has_no_mismatch',
    sameDeny.mismatch == false,
    'mismatch=' .. tostring(sameDeny.mismatch))
local legacyAllowsNewDeny = IdentityCore.ShadowCompare(true, 'deny')
check('shadow_compare_legacy_allow_new_deny_is_mismatch',
    legacyAllowsNewDeny.mismatch == true,
    'mismatch=' .. tostring(legacyAllowsNewDeny.mismatch))
local legacyDenyNewAllow = IdentityCore.ShadowCompare(false, 'allow')
check('shadow_compare_legacy_deny_new_allow_is_mismatch',
    legacyDenyNewAllow.mismatch == true,
    'mismatch=' .. tostring(legacyDenyNewAllow.mismatch))

local suffixA = IdentityCore.ShadowCompare(true, 'deny').ref_suffix
local suffixB = IdentityCore.ShadowCompare(true, 'deny').ref_suffix
check('shadow_compare_ref_suffix_is_deterministic',
    type(suffixA) == 'string' and suffixA ~= '' and suffixA == suffixB,
    ('a=%s b=%s'):format(tostring(suffixA), tostring(suffixB)))
check('shadow_compare_ref_suffix_tracks_outcome',
    suffixA ~= IdentityCore.ShadowCompare(false, 'allow').ref_suffix
        and suffixA ~= IdentityCore.ShadowCompare(true, 'allow').ref_suffix,
    ('deny=%s allowDeny=%s'):format(
        tostring(suffixA),
        tostring(IdentityCore.ShadowCompare(false, 'allow').ref_suffix)))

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
