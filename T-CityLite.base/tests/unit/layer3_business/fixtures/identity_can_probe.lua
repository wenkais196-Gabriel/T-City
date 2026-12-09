-- identity_can_probe.lua — S2（#540）core-identity Can()/策略表/影子对照探针
--
-- 用法:
--   lua5.4 identity_can_probe.lua <core-identity 资源目录>
--
-- 做法：不复制实现，真加载 config.lua + config/policy.lua + server/identity.lua
-- + server/can.lua。can.lua 按契约只放纯函数（无 FiveM / MySQL / 事件依赖），
-- 所以 lua5.4 可以直接跑。
-- shadow.lua 依赖 FiveM 与 MySQL，不在这里加载；它的 pcall / 审计 / 无 PII
-- 由 test_identity_can.py 的静态契约检查。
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

local function makeActor(jobName, grade, onduty, metadata, projection)
    return IdentityCore.ResolveActor(makePlayerData(jobName, grade, onduty, metadata), projection)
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
-- 1. 策略表形状（声明式数据，五个 verb，不多不少）
-- ==============================================================

local policy = type(Config) == 'table' and type(Config.Policy) == 'table'
    and Config.Policy or {}

local policyVerbs = {}
for verb in pairs(policy) do policyVerbs[#policyVerbs + 1] = verb end
table.sort(policyVerbs)

check('policy_has_exactly_six_verbs',
    #policyVerbs == 6
        and policyVerbs[1] == 'cert.issue'
        and policyVerbs[2] == 'document.verify'
        and policyVerbs[3] == 'justice.sentence'
        and policyVerbs[4] == 'police.arrest'
        and policyVerbs[5] == 'police.cite'
        and policyVerbs[6] == 'skill.mining',
    ('verbs=%s'):format(table.concat(policyVerbs, ',')))

local arrestRule = policy['police.arrest'] or {}
local arrestOffice = arrestRule.office or {}
check('policy_arrest_is_security_lspd_rank1_duty_city',
    arrestOffice.branch == 'security'
        and hasValue(arrestOffice.agencies, 'lspd')
        and tonumber(arrestOffice.min_rank) == 1
        and arrestOffice.duty == true
        and hasValue(arrestOffice.jurisdictions, 'city'),
    ('branch=%s agencies=%s min_rank=%s duty=%s'):format(
        tostring(arrestOffice.branch), tostring(arrestOffice.agencies and #arrestOffice.agencies or 0),
        tostring(arrestOffice.min_rank), tostring(arrestOffice.duty)))

local citeOffice = (policy['police.cite'] or {}).office or {}
check('policy_cite_matches_arrest_requirements',
    citeOffice.branch == 'security'
        and hasValue(citeOffice.agencies, 'lspd')
        and tonumber(citeOffice.min_rank) == 1
        and citeOffice.duty == true
        and hasValue(citeOffice.jurisdictions, 'city'),
    ('branch=%s min_rank=%s duty=%s'):format(
        tostring(citeOffice.branch), tostring(citeOffice.min_rank), tostring(citeOffice.duty)))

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
-- 2. ResolveActor：D11 瞬态视图（job → office，不写库）
-- ==============================================================

local policeActor = makeActor('police', 3, true)
check('resolve_police_derives_security_lspd_city',
    type(policeActor) == 'table'
        and type(policeActor.office) == 'table'
        and policeActor.office.branch == 'security'
        and policeActor.office.agency == 'lspd'
        and policeActor.office.rank == 3
        and policeActor.office.status == 'active'
        and policeActor.office.jurisdiction == 'city'
        and policeActor.duty == true
        and policeActor.class == 'public_office'
        and policeActor.job == 'police',
    ('office=%s duty=%s class=%s'):format(
        type(policeActor) == 'table' and type(policeActor.office) or 'nil',
        type(policeActor) == 'table' and tostring(policeActor.duty) or 'nil',
        type(policeActor) == 'table' and tostring(policeActor.class) or 'nil'))

local judgeActor = makeActor('judge', 2, false)
check('resolve_judge_derives_legal_court_state',
    type(judgeActor) == 'table'
        and type(judgeActor.office) == 'table'
        and judgeActor.office.branch == 'legal'
        and judgeActor.office.agency == 'court'
        and judgeActor.office.rank == 2
        and judgeActor.office.jurisdiction == 'state'
        and judgeActor.duty == false,
    ('office=%s duty=%s'):format(
        type(judgeActor) == 'table' and tostring(judgeActor.office) or 'nil',
        type(judgeActor) == 'table' and tostring(judgeActor.duty) or 'nil'))

local civilianActor = makeActor('unemployed', 0, false)
check('resolve_civilian_has_no_office',
    type(civilianActor) == 'table'
        and civilianActor.office == nil
        and civilianActor.class == 'civilian'
        and civilianActor.duty == false,
    ('office=%s class=%s'):format(
        type(civilianActor) == 'table' and tostring(civilianActor.office) or 'nil',
        type(civilianActor) == 'table' and tostring(civilianActor.class) or 'nil'))

local projectedActor = makeActor('unemployed', 0, false, {}, {
    class = 'public_office',
    quals = { ['drive.light'] = { status = 'active', kind = 'permit' } },
})
check('resolve_projection_class_is_preferred',
    projectedActor.class == 'public_office',
    ('class=%s'):format(tostring(projectedActor.class)))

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

-- ==============================================================
-- 3. Can()：police.arrest
-- ==============================================================

expectDecision('arrest_grade1_onduty_allows',
    makeActor('police', 1, true), 'police.arrest', nil, 'allow', nil)
expectDecision('arrest_off_duty_is_denied',
    makeActor('police', 1, false), 'police.arrest', nil, 'deny', 'off_duty')
expectDecision('arrest_grade0_is_rank_too_low',
    makeActor('police', 0, true), 'police.arrest', nil, 'deny', 'rank_too_low')

local okJudge, judgeDecision, judgeReason = can(makeActor('judge', 3, true), 'police.arrest')
check('arrest_judge_has_no_security_office',
    okJudge and judgeDecision == 'deny'
        and (judgeReason == 'no_office' or judgeReason == 'wrong_agency'),
    ('decision=%s reason=%s'):format(tostring(judgeDecision), tostring(judgeReason)))

local fibActor = {
    citizenid = 'CIDSYNTH0001',
    class = 'public_office',
    duty = true,
    job = 'police',
    office = { branch = 'security', agency = 'fib', rank = 3, status = 'active', jurisdiction = 'federal' },
    quals = {},
}
expectDecision('arrest_wrong_agency_is_denied',
    fibActor, 'police.arrest', nil, 'deny', 'wrong_agency')

expectDecision('arrest_out_of_jurisdiction_is_denied',
    makeActor('police', 3, true), 'police.arrest', { region = 'county' },
    'deny', 'out_of_jurisdiction')
expectDecision('arrest_unknown_region_skips_jurisdiction',
    makeActor('police', 1, true), 'police.arrest', { region = 'city' }, 'allow', nil)

local suspendedActor = {
    citizenid = 'CIDSYNTH0002',
    class = 'public_office',
    duty = true,
    job = 'police',
    office = { branch = 'security', agency = 'lspd', rank = 3, status = 'suspended', jurisdiction = 'city' },
    quals = {},
}
expectDecision('arrest_suspended_office_is_denied',
    suspendedActor, 'police.arrest', nil, 'deny', 'no_office')

-- ==============================================================
-- 4. Can()：police.cite / justice.sentence
-- ==============================================================

expectDecision('cite_grade1_onduty_allows',
    makeActor('police', 1, true), 'police.cite', nil, 'allow', nil)
expectDecision('cite_civilian_has_no_office',
    makeActor('unemployed', 0, false), 'police.cite', nil, 'deny', 'no_office')

expectDecision('sentence_judge_grade2_allows_without_duty',
    makeActor('judge', 2, false), 'justice.sentence', nil, 'allow', nil)
expectDecision('sentence_judge_grade0_is_rank_too_low',
    makeActor('judge', 0, true), 'justice.sentence', nil, 'deny', 'rank_too_low')
expectDecision('sentence_police_has_no_legal_office',
    makeActor('police', 3, true), 'justice.sentence', nil, 'deny', 'no_office')

-- ==============================================================
-- 5. Can()：cert.issue（资质从 projection 读，legacy 仅回退）
-- ==============================================================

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

-- S2 兼容映射：cert.issue 调用的 ctx.qual_id 仍是 legacy 键
-- （driver / pilot / heavy），投影 quals 是规范键。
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
-- 6. Can()：document.verify
-- ==============================================================

expectDecision('verify_police_grade1_onduty_allows',
    makeActor('police', 1, true), 'document.verify', { target = 42 }, 'allow', nil)
expectDecision('verify_off_duty_is_denied',
    makeActor('police', 1, false), 'document.verify', { target = 42 },
    'deny', 'off_duty')

-- ==============================================================
-- 6b. Can()：skill.mining（S5）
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
    makeActor('police', 3, true), 'skill.mining', { qual_id = 'mining' },
    'deny', 'qual_missing')

-- ==============================================================
-- 7. 未登记 verb / nil actor
-- ==============================================================

expectDecision('unregistered_verb_returns_not_policy',
    makeActor('police', 3, true), 'police.search', nil, 'not_policy', 'not_policy')
expectDecision('nil_actor_returns_no_actor',
    nil, 'police.arrest', nil, 'deny', 'no_actor')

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
