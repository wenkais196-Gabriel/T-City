-- identity_core_probe.lua — S1（#539）core-identity 纯函数探针
--
-- 用法:
--   lua5.4 identity_core_probe.lua <core-identity 资源目录>
--
-- 做法：不复制实现，真加载 config.lua + server/identity.lua。
-- identity.lua 按契约只放纯函数（无 FiveM / MySQL / 事件依赖），
-- 所以 lua5.4 可以直接跑；Config 由真实 config.lua 注入。
-- 输出最后一行 JSON：{ ok, failed, results = [{ name, ok, detail }] }。

local RESOURCE = arg[1]
if not RESOURCE then
    error('用法: lua5.4 identity_core_probe.lua <core-identity 资源目录>')
end

local function loadSource(relative)
    local path = RESOURCE .. '/' .. relative
    local chunk, err = loadfile(path)
    assert(chunk, '无法加载 ' .. path .. ': ' .. tostring(err))
    return chunk()
end

loadSource('config.lua')
loadSource('server/identity.lua')
-- S4b：ProjectLegacyMetadata 在 qualification.lua 的纯函数区；没有 MySQL/Db 时
-- 该文件在 DB 服务前 return，所以这里可以直接加载。
loadSource('server/qualification.lua')
loadSource('server/org.lua')
loadSource('server/projection.lua')

assert(type(IdentityCore) == 'table', 'identity.lua 没有导出 IdentityCore')

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = {
        name = name,
        ok = ok and true or false,
        detail = tostring(detail or ''),
    }
end

local function byQual(rows)
    local indexed = {}
    for _, row in ipairs(rows) do indexed[row.qual_id] = row end
    return indexed
end

-- ==============================================================
-- 1. legacy cert_status / licences -> qualification rows
-- ==============================================================

local metadata = {
    cert_status = {
        driver = 'held',
        heavy = 'unclaimed',
        pilot = 'revoked',
        boat = 'held',
        weapon = 'suspended',
        hazmat = 'held',
        business = 'held',      -- 幽灵键：不映射
        mystery = 'held',       -- 未知键：忽略
    },
    licences = {
        driver = true,
        heavy = true,           -- cert_status=unclaimed 时不能靠 licences 回填
        pilot = false,
        boat = true,
        weapon = true,
        hazmat = true,
        business = true,
    },
}

local rows = IdentityCore.MapLegacyCertificates(metadata)
local indexed = byQual(rows)

check('map_row_count', #rows == 5,
    ('rows=%d'):format(#rows))
check('map_driver_held_becomes_active_grandfathered',
    indexed['drive.light'] ~= nil
        and indexed['drive.light'].status == 'active'
        and indexed['drive.light'].grandfathered == 1
        and indexed['drive.light'].kind == 'permit',
    ('row=%s'):format(indexed['drive.light'] and indexed['drive.light'].status or 'nil'))
check('map_unclaimed_builds_no_row',
    indexed['drive.heavy'] == nil,
    'drive.heavy should be absent')
check('map_suspended_is_preserved',
    indexed['weapon'] ~= nil and indexed['weapon'].status == 'suspended',
    ('row=%s'):format(indexed['weapon'] and indexed['weapon'].status or 'nil'))
check('map_revoked_is_preserved',
    indexed['air.fixed'] ~= nil and indexed['air.fixed'].status == 'revoked',
    ('row=%s'):format(indexed['air.fixed'] and indexed['air.fixed'].status or 'nil'))
check('map_hazmat_is_mapped',
    indexed['hazmat'] ~= nil
        and indexed['hazmat'].status == 'active'
        and indexed['hazmat'].kind == 'permit',
    ('row=%s'):format(indexed['hazmat'] and indexed['hazmat'].status or 'nil'))
check('map_business_and_unknown_keys_are_ignored',
    indexed['business'] == nil and indexed['drive.business'] == nil,
    'business must not become a qualification')
check('map_rows_are_sorted_by_qual_id',
    #rows == 5
        and rows[1].qual_id == 'air.fixed'
        and rows[2].qual_id == 'boat'
        and rows[3].qual_id == 'drive.light'
        and rows[4].qual_id == 'hazmat'
        and rows[5].qual_id == 'weapon',
    ('first=%s last=%s'):format(rows[1] and rows[1].qual_id or 'nil',
        rows[#rows] and rows[#rows].qual_id or 'nil'))
check('map_evidence_ref_is_deterministic',
    indexed['drive.light'].evidence_ref == 'legacy:cert_status:driver'
        and indexed['hazmat'].evidence_ref == 'legacy:cert_status:hazmat',
    ('driver=%s'):format(indexed['drive.light'].evidence_ref or 'nil'))

-- licences fallback：老角色没有 cert_status 时，true 视为 active
local fallback = IdentityCore.MapLegacyCertificates({
    licences = { driver = true, heavy = false, weapon = true },
})
local fallbackIndexed = byQual(fallback)
check('map_licences_fallback_true_is_active',
    #fallback == 2
        and fallbackIndexed['drive.light'] ~= nil
        and fallbackIndexed['drive.light'].status == 'active'
        and fallbackIndexed['drive.light'].grandfathered == 1
        and fallbackIndexed['weapon'] ~= nil
        and fallbackIndexed['weapon'].status == 'active',
    ('rows=%d'):format(#fallback))
check('map_licences_fallback_false_builds_no_row',
    fallbackIndexed['drive.heavy'] == nil,
    'heavy=false must not become a row')

local okNil, nilRows = pcall(IdentityCore.MapLegacyCertificates, nil)
check('map_nil_metadata_is_safe',
    okNil and type(nilRows) == 'table' and #nilRows == 0,
    'ok=' .. tostring(okNil) .. ' rows=' .. tostring(okNil and #nilRows or -1))

local okString, stringRows = pcall(IdentityCore.MapLegacyCertificates, 'not-a-table')
check('map_non_table_metadata_is_safe',
    okString and type(stringRows) == 'table' and #stringRows == 0,
    'ok=' .. tostring(okString) .. ' rows=' .. tostring(okString and #stringRows or -1))

local okWeird, weirdRows = pcall(IdentityCore.MapLegacyCertificates, {
    cert_status = 'broken',
    licences = 5,
})
check('map_broken_metadata_shapes_are_safe',
    okWeird and type(weirdRows) == 'table' and #weirdRows == 0,
    'ok=' .. tostring(okWeird) .. ' rows=' .. tostring(okWeird and #weirdRows or -1))

-- S4b：players.certs 是死存储，不能反向影师资质的派生。
local certsRows = IdentityCore.MapLegacyCertificates({
    certs = { 'pilot_license', 'heavy_vehicle' },
})
check('map_player_certs_list_is_ignored',
    #certsRows == 0,
    ('rows=%d'):format(#certsRows))

-- ==============================================================
-- 2. metadata.identity projection
-- ==============================================================

local quals = IdentityCore.MapLegacyCertificates({
    cert_status = { driver = 'held', weapon = 'suspended' },
})

for _, jobName in ipairs({ 'police', 'mayor', 'judge' }) do
    local projection = IdentityCore.BuildProjection({ name = jobName }, quals)
    check('projection_' .. jobName .. '_is_public_office',
        projection.class == 'public_office',
        ('class=%s'):format(tostring(projection.class)))
end

for _, jobName in ipairs({ 'lawyer', 'ambulance', 'unemployed' }) do
    local projection = IdentityCore.BuildProjection({ name = jobName }, quals)
    check('projection_' .. jobName .. '_is_civilian',
        projection.class == 'civilian',
        ('class=%s'):format(tostring(projection.class)))
end

local police = IdentityCore.BuildProjection({ name = 'police' }, quals)
check('projection_shape_office_nil_and_orgs_empty',
    police.version == 1
        and police.office == nil
        and type(police.orgs) == 'table'
        and next(police.orgs) == nil
        and type(police.updated_at) == 'number',
    ('version=%s office=%s updated_at=%s'):format(
        tostring(police.version), tostring(police.office), tostring(police.updated_at)))
check('projection_quals_summary_has_required_fields',
    police.quals['drive.light'] ~= nil
        and police.quals['drive.light'].kind == 'permit'
        and police.quals['drive.light'].status == 'active'
        and police.quals['drive.light'].level == nil
        and police.quals['drive.light'].expires_at == nil
        and police.quals['drive.light'].grandfathered == true
        and police.quals['weapon'] ~= nil
        and police.quals['weapon'].status == 'suspended'
        and police.quals['weapon'].grandfathered == false,
    ('driver=%s weapon=%s'):format(
        police.quals['drive.light'] and police.quals['drive.light'].status or 'nil',
        police.quals['weapon'] and police.quals['weapon'].status or 'nil'))

-- S4b：投影必须同时派生 legacy 兼容字段，且状态等价。
check('projection_derives_legacy_licences',
    police.licences ~= nil
        and police.licences.driver == true
        and police.licences.weapon == false
        and police.licences.heavy == false,
    ('driver=%s weapon=%s heavy=%s'):format(
        tostring(police.licences and police.licences.driver),
        tostring(police.licences and police.licences.weapon),
        tostring(police.licences and police.licences.heavy)))
check('projection_derives_legacy_cert_status',
    police.cert_status ~= nil
        and police.cert_status.driver == 'held'
        and police.cert_status.weapon == 'suspended'
        and police.cert_status.heavy == 'unclaimed'
        and police.cert_status.business == nil,
    ('driver=%s weapon=%s heavy=%s business=%s'):format(
        tostring(police.cert_status and police.cert_status.driver),
        tostring(police.cert_status and police.cert_status.weapon),
        tostring(police.cert_status and police.cert_status.heavy),
        tostring(police.cert_status and police.cert_status.business)))

local okNilJob, nilProjection = pcall(IdentityCore.BuildProjection, nil, quals)
check('projection_nil_job_is_safe',
    okNilJob and type(nilProjection) == 'table' and nilProjection.class == 'civilian',
    'ok=' .. tostring(okNilJob))

local okBrokenJob, brokenProjection = pcall(IdentityCore.BuildProjection, 'police', nil)
check('projection_non_table_job_is_safe',
    okBrokenJob and type(brokenProjection) == 'table'
        and brokenProjection.class == 'civilian',
    'ok=' .. tostring(okBrokenJob))

-- ==============================================================
-- 3. legacy vs DB reconciliation
-- ==============================================================

local legacyRows = {
    { qual_id = 'weapon', status = 'suspended' },
    { qual_id = 'drive.light', status = 'active' },
}
local equalRows = {
    { qual_id = 'drive.light', status = 'active' },
    { qual_id = 'weapon', status = 'suspended' },
}
check('diff_equal_is_empty',
    #IdentityCore.DiffQualifications(legacyRows, equalRows) == 0,
    'equal rows must produce no diff')

local missingDiff = IdentityCore.DiffQualifications(legacyRows, {
    { qual_id = 'drive.light', status = 'active' },
})
check('diff_missing_row_is_reported',
    #missingDiff == 1
        and missingDiff[1].qual_id == 'weapon'
        and missingDiff[1].kind == 'missing'
        and missingDiff[1].legacy_status == 'suspended'
        and missingDiff[1].db_status == nil,
    ('diffs=%d'):format(#missingDiff))

local statusDiff = IdentityCore.DiffQualifications(legacyRows, {
    { qual_id = 'drive.light', status = 'active' },
    { qual_id = 'weapon', status = 'active' },
})
check('diff_status_mismatch_is_reported',
    #statusDiff == 1
        and statusDiff[1].qual_id == 'weapon'
        and statusDiff[1].kind == 'status'
        and statusDiff[1].legacy_status == 'suspended'
        and statusDiff[1].db_status == 'active',
    ('kind=%s'):format(statusDiff[1] and statusDiff[1].kind or 'nil'))

local sortedDiff = IdentityCore.DiffQualifications(
    {
        { qual_id = 'weapon', status = 'active' },
        { qual_id = 'boat', status = 'active' },
        { qual_id = 'air.fixed', status = 'active' },
    },
    {
        { qual_id = 'weapon', status = 'suspended' },
        { qual_id = 'air.fixed', status = 'suspended' },
    })
check('diff_output_is_sorted_by_qual_id',
    #sortedDiff == 3
        and sortedDiff[1].qual_id == 'air.fixed'
        and sortedDiff[2].qual_id == 'boat'
        and sortedDiff[3].qual_id == 'weapon',
    ('order=%s,%s,%s'):format(
        sortedDiff[1] and sortedDiff[1].qual_id or '-',
        sortedDiff[2] and sortedDiff[2].qual_id or '-',
        sortedDiff[3] and sortedDiff[3].qual_id or '-'))

check('diff_nil_inputs_are_safe',
    #IdentityCore.DiffQualifications(nil, nil) == 0
        and #IdentityCore.DiffQualifications(nil, {}) == 0,
    'nil inputs must be treated as empty')

-- ==============================================================
-- 4. deterministic audit refs
-- ==============================================================

local refA = IdentityCore.AuditRef('reconcile', 'CID12345678', 'weapon', 'active', 'suspended')
local refB = IdentityCore.AuditRef('reconcile', 'CID12345678', 'weapon', 'active', 'suspended')
check('audit_ref_is_deterministic',
    refA == refB
        and refA:sub(1, #'reconcile:') == 'reconcile:'
        and refA:find('weapon', 1, true) ~= nil,
    refA)
check('audit_ref_changes_with_inputs',
    refA ~= IdentityCore.AuditRef('reconcile', 'CID12345678', 'weapon', 'active', 'revoked'),
    'different inputs must produce different refs')

-- ==============================================================
-- 3. 投影必须接受 qb-core 的 callable-table SetMetaData，并一次写全
--    （跨资源的 PlayerData 是快照，分两次写会用旧快照覆盖 identity）
-- ==============================================================

do
    local real = {}
    local callable = setmetatable({}, {
        __call = function(_, key, value) real[key] = value end,
    })
    local fake = {
        PlayerData = { job = { name = 'bus' }, metadata = {} }, -- 本地快照故意不更新
        Functions = { SetMetaData = callable },
    }
    local rows = {
        { qual_id = 'drive.light', kind = 'permit', status = 'active', grandfathered = 1 },
    }
    local memberships = {
        { org_id = 'bus_co', post = 'bus', rank = 'Driver', is_primary = true },
    }
    local ok, reason = IdentityProjection.Apply(fake, rows, memberships)
    local projection = real.identity or {}
    check('projection_apply_accepts_callable_setmetadata', ok == true,
        'ok=' .. tostring(ok) .. ' reason=' .. tostring(reason))
    check('projection_apply_writes_version_and_quals',
        projection.version == 1 and type(projection.quals) == 'table'
            and projection.quals['drive.light'] ~= nil,
        'version=' .. tostring(projection.version))
    check('projection_apply_writes_orgs_in_same_write',
        type(projection.orgs) == 'table' and projection.orgs[1]
            and projection.orgs[1].org_id == 'bus_co',
        'orgs=' .. tostring(projection.orgs and #projection.orgs))
    check('projection_apply_still_writes_legacy_keys',
        projection.licences and projection.licences.driver == true
            and projection.cert_status and projection.cert_status.driver == 'held',
        'licences_driver=' .. tostring(projection.licences and projection.licences.driver))
end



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
