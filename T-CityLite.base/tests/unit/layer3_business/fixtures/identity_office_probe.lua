-- identity_office_probe.lua — S6（#544）office 状态机 + DB 服务探针
--
-- 用法:
--   lua5.4 identity_office_probe.lua <core-identity 资源目录>
--
-- 做法：真加载 config.lua / config/agencies.lua / server/identity.lua /
-- server/qualification.lua（纯函数 + 假 Db）/ server/office.lua /
-- server/projection.lua。org.lua 的成员桥用内存桩替换（它自己的 SQL 由
-- test_identity_org.py 的分支覆盖）；这里验证 office.lua 的**决策与参数**：
-- 状态机、org 绑定、成员 left、回填幂等、duty 缓存、审计上下文。
--
-- 假 Db 只实现 office.lua 用到的 SQL 形状，不是 MariaDB 的行为
-- （真库幂等由 tools/dev/migrations_double_apply.py 验）。
--
-- 输出最后一行 JSON：{ ok, failed, results = [{ name, ok, detail }] }。

local RESOURCE = arg[1]
if not RESOURCE then
    error('用法: lua5.4 identity_office_probe.lua <core-identity 资源目录>')
end

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = {
        name = name,
        ok = ok and true or false,
        detail = tostring(detail or ''),
    }
end

local function loadSource(relative)
    local path = RESOURCE .. '/' .. relative
    local chunk, err = loadfile(path)
    assert(chunk, '无法加载 ' .. path .. ': ' .. tostring(err))
    return chunk()
end

-- ==============================================================
-- 0. 固定时钟 + 最小 json + 假 Db
-- ==============================================================

local realTime = os.time
local clock = 1790000000 -- 2026-09-21 左右；具体值不重要，只要固定
os = setmetatable({
    time = function(value)
        if value ~= nil then return realTime(value) end
        return clock
    end,
}, { __index = os })

local function parseDue(value)
    if type(value) == 'number' then return value end
    if type(value) ~= 'string' or value == '' then return nil end
    local year, month, day, hour, minute, second =
        value:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)[ T](%d%d):(%d%d):(%d%d)')
    if not year or year == '0000' then return nil end
    return realTime({
        year = tonumber(year), month = tonumber(month), day = tonumber(day),
        hour = tonumber(hour), min = tonumber(minute), sec = tonumber(second),
    })
end

local function isDue(value)
    local timestamp = parseDue(value)
    return timestamp ~= nil and timestamp <= clock
end

local function encodeJson(value)
    if type(value) == 'table' then
        local keys = {}
        for key in pairs(value) do keys[#keys + 1] = key end
        table.sort(keys)
        local parts = {}
        for _, key in ipairs(keys) do
            parts[#parts + 1] = ('"%s":%s'):format(tostring(key), encodeJson(value[key]))
        end
        return '{' .. table.concat(parts, ',') .. '}'
    elseif type(value) == 'string' then
        return ('%q'):format(value)
    elseif type(value) == 'boolean' or type(value) == 'number' then
        return tostring(value)
    end
    return 'null'
end

json = { encode = encodeJson, decode = function() return nil end }

local state = {
    offices = {},
    quals = {},
    audits = {},
    auditRefs = {},
    players = {},
    units = {},
    nextId = 0,
    qualUpdateError = nil,
}

local function copy(row)
    if type(row) ~= 'table' then return row end
    local out = {}
    for key, value in pairs(row) do out[key] = value end
    return out
end

local function rowId()
    state.nextId = state.nextId + 1
    return state.nextId
end

local function findOfficeById(id)
    for _, row in ipairs(state.offices) do
        if tonumber(row.office_id) == tonumber(id) then return row end
    end
    return nil
end

local function findOfficeByRef(ref)
    for _, row in ipairs(state.offices) do
        if row.ref == ref then return row end
    end
    return nil
end

local function findBranchOffice(citizenid, branch)
    local found = nil
    for _, row in ipairs(state.offices) do
        if row.citizenid == citizenid and row.branch == branch
            and (row.status == 'active' or row.status == 'suspended') then
            found = row
        end
    end
    return found
end

local function effective(row)
    if (row.status == 'active' or row.status == 'suspended') and isDue(row.expires_at) then
        return 'expired'
    end
    return row.status
end

local function findQual(citizenid, qualId)
    for _, row in ipairs(state.quals) do
        if row.citizenid == citizenid and row.qual_id == qualId then
            return row
        end
    end
    return nil
end

local function findQualById(id)
    for _, row in ipairs(state.quals) do
        if tonumber(row.id) == tonumber(id) then return row end
    end
    return nil
end

local function auditContextCount()
    return #state.audits
end

Db = {}

function Db.Single(sql, params)
    params = params or {}
    if sql:find('FROM `identity_office`', 1, true) then
        if sql:find('WHERE `ref` = ?', 1, true) then
            return copy(findOfficeByRef(params[1])), nil
        end
        if sql:find('WHERE `office_id` = ?', 1, true) then
            return copy(findOfficeById(params[1])), nil
        end
        if sql:find('AND `branch` = ?', 1, true) then
            return copy(findBranchOffice(params[1], params[2])), nil
        end
        if sql:find("ORDER BY (`status` = 'active')", 1, true) then
            local best = nil
            for _, row in ipairs(state.offices) do
                if row.citizenid == params[1]
                    and (row.status == 'active' or row.status == 'suspended')
                    and not isDue(row.expires_at) then
                    if not best then
                        best = row
                    elseif row.status == 'active' and best.status ~= 'active' then
                        best = row
                    elseif row.status == best.status and row.office_id > best.office_id then
                        best = row
                    end
                end
            end
            return best and copy(best) or nil, nil
        end
        if sql:find('`office_id` <> ?', 1, true) then
            for _, row in ipairs(state.offices) do
                if row.citizenid == params[1] and row.agency == params[2]
                    and tonumber(row.office_id) ~= tonumber(params[3])
                    and (row.status == 'active' or row.status == 'suspended') then
                    return copy(row), nil
                end
            end
            return nil, nil
        end
    end
    if sql:find('FROM `identity_qualification`', 1, true) then
        if sql:find('WHERE `citizenid` = ? AND `qual_id` = ?', 1, true) then
            return copy(findQual(params[1], params[2])), nil
        end
        if sql:find('WHERE `ref` = ?', 1, true) then
            for _, row in ipairs(state.quals) do
                if row.ref == params[1] then return copy(row), nil end
            end
            return nil, nil
        end
    end
    return nil, nil
end

function Db.Query(sql, params)
    params = params or {}
    if sql:find('FROM `identity_office`', 1, true) then
        if sql:find('`ref` LIKE ?', 1, true) then
            local prefix = tostring(params[1] or ''):gsub('%%$', '')
            local rows = {}
            for _, row in ipairs(state.offices) do
                if row.ref:sub(1, #prefix) == prefix then rows[#rows + 1] = { ref = row.ref } end
            end
            return rows, nil
        end
        if sql:find("WHERE `status` IN ('active', 'suspended')", 1, true)
            and sql:find('`expires_at` <= NOW()', 1, true) then
            local rows = {}
            for _, row in ipairs(state.offices) do
                if (row.status == 'active' or row.status == 'suspended') and isDue(row.expires_at) then
                    rows[#rows + 1] = copy(row)
                end
            end
            return rows, nil
        end
        if sql:find("WHERE `citizenid` = ? AND `status` = 'active'", 1, true) then
            local rows = {}
            for _, row in ipairs(state.offices) do
                if row.citizenid == params[1] and row.status == 'active' then
                    rows[#rows + 1] = copy(row)
                end
            end
            return rows, nil
        end
        if sql:find('ORDER BY `office_id` DESC', 1, true) then
            local rows = {}
            for _, row in ipairs(state.offices) do
                if row.citizenid == params[1] then
                    local item = copy(row)
                    item.stored_status = row.status
                    item.status = effective(row)
                    rows[#rows + 1] = item
                end
            end
            table.sort(rows, function(left, right)
                return tonumber(left.office_id) > tonumber(right.office_id)
            end)
            return rows, nil
        end
    end
    if sql:find('FROM `players`', 1, true) then
        local pageSize = tonumber(params[1]) or #state.players
        local offset = tonumber(params[2]) or 0
        local rows = {}
        for index = offset + 1, math.min(#state.players, offset + pageSize) do
            rows[#rows + 1] = copy(state.players[index])
        end
        return rows, nil
    end
    if sql:find('FROM `police_units`', 1, true) then
        local rows = {}
        for _, row in ipairs(state.units) do rows[#rows + 1] = copy(row) end
        return rows, nil
    end
    return {}, nil
end

function Db.Update(sql, params)
    params = params or {}
    if sql:find('authority_audit', 1, true) then
        local ref = params[1]
        if state.auditRefs[ref] then return 0, nil end
        state.auditRefs[ref] = true
        state.audits[#state.audits + 1] = {
            ref = ref,
            verb = params[2],
            target = params[3],
            reason = params[4],
            context = params[5],
        }
        return 1, nil
    end
    if sql:find('UPDATE `identity_qualification`', 1, true) then
        if state.qualUpdateError then
            return nil, state.qualUpdateError
        end
        -- SQL_UPDATE_STATUS: ref, status, issuer, expires_at, evidence_ref, id, stored_status
        local row = findQualById(params[6])
        if not row then return 0, nil end
        if params[7] and row.status ~= params[7] then return 0, nil end
        row.ref = params[1]
        row.status = params[2]
        row.stored_status = params[2]
        row.issuer = params[3]
        row.expires_at = (params[4] and params[4] ~= '') and params[4] or nil
        row.evidence_ref = (params[5] and params[5] ~= '') and params[5] or nil
        return 1, nil
    end
    if sql:find('UPDATE `identity_office`', 1, true) then
        -- 用 SET 子句区分动作：WHERE 里也会出现 'suspended'/'active'。
        if sql:find("SET `status` = 'suspended'", 1, true) then
            local row = findOfficeById(params[2])
            if not row or row.status ~= 'active' then return 0, nil end
            row.status = 'suspended'
            row.removed_reason = params[1]
            return 1, nil
        end
        if sql:find("SET `status` = 'active'", 1, true) then
            local row = findOfficeById(params[4])
            if not row or row.status ~= 'suspended' then return 0, nil end
            row.status = 'active'
            row.ref = params[1]
            row.removed_reason = nil
            if params[2] and params[2] ~= '' then row.evidence_ref = params[2] end
            if params[3] and params[3] ~= '' then row.expires_at = params[3] end
            return 1, nil
        end
        if sql:find("`status` = 'removed'", 1, true) then
            local row = findOfficeById(params[2])
            if not row or (row.status ~= 'active' and row.status ~= 'suspended') then
                return 0, nil
            end
            row.status = 'removed'
            row.removed_reason = params[1]
            return 1, nil
        end
        if sql:find("`status` = 'expired'", 1, true) then
            local row = findOfficeById(params[1])
            if not row or (row.status ~= 'active' and row.status ~= 'suspended')
                or not isDue(row.expires_at) then
                return 0, nil
            end
            row.status = 'expired'
            row.removed_reason = 'expired'
            return 1, nil
        end
    end
    return 0, nil
end

function Db.Insert(sql, params)
    params = params or {}
    if sql:find('INSERT INTO `identity_office`', 1, true) then
        local duplicate = findBranchOffice(params[2], params[3])
        if duplicate and duplicate.status == 'active' then
            return nil, 'ER_DUP_ENTRY: Duplicate entry'
        end
        local row = {
            office_id = rowId(),
            ref = params[1],
            citizenid = params[2],
            branch = params[3],
            agency = params[4],
            rank_name = params[5],
            jurisdiction = params[6],
            status = 'active',
            issued_by = params[7],
            issued_at = '2026-09-21 00:00:00',
            expires_at = params[8] ~= '' and params[8] or nil,
            evidence_ref = params[9] ~= '' and params[9] or nil,
        }
        state.offices[#state.offices + 1] = row
        return row.office_id, nil
    end
    return nil, 'unknown_insert'
end

MySQL = {}

-- qualification.lua 的 DB 段在加载时需要 exports['qb-core']；office/projection
-- 的刷新路径在探针里没有 IdentityMain，不会真正调用它。
exports = {
    ['qb-core'] = {
        GetCoreObject = function()
            return { Functions = {}, Shared = { Jobs = {}, Gangs = {} } }
        end,
    },
}

-- ==============================================================
-- 0b. org 成员桥桩（org.lua 自己的 SQL 由 test_identity_org.py 覆盖）
-- ==============================================================

IdentityOrg = {}
local orgRows = {}
local memberRows = {}
local ensureCalls = {}
local leaveCalls = {}

local function memberKey(orgId, citizenid)
    return tostring(orgId) .. '|' .. tostring(citizenid)
end

function IdentityOrg.UpsertSeed(seed)
    if type(seed) ~= 'table' or type(seed.org_id) ~= 'string' then
        return nil, 'bad_seed'
    end
    orgRows[seed.org_id] = {
        org_id = seed.org_id,
        label = seed.label,
        type = seed.type,
        status = seed.status or 'active',
    }
    return 1, nil
end

function IdentityOrg.GetOrg(orgId)
    local row = orgRows[orgId]
    return row and copy(row) or nil, nil
end

function IdentityOrg.GetMemberRow(citizenid, orgId)
    local row = memberRows[memberKey(orgId, citizenid)]
    return row and copy(row) or nil, nil
end

function IdentityOrg.EnsureMember(citizenid, orgId, desired, prefix)
    ensureCalls[#ensureCalls + 1] = {
        citizenid = citizenid, org_id = orgId, desired = desired, prefix = prefix,
    }
    local key = memberKey(orgId, citizenid)
    local row = memberRows[key]
    if row and row.status == 'active' then return 0, nil end
    memberRows[key] = {
        org_id = orgId,
        citizenid = citizenid,
        status = 'active',
        post = desired and desired.post,
        rank_name = desired and desired.rank_name,
        is_primary = desired and desired.is_primary or 0,
    }
    return 1, nil
end

function IdentityOrg.LeaveMember(citizenid, orgId)
    leaveCalls[#leaveCalls + 1] = { citizenid = citizenid, org_id = orgId }
    local row = memberRows[memberKey(orgId, citizenid)]
    if not row then return 0, nil end
    row.status = 'left'
    return 1, nil
end

local function seedOrg(orgId, status)
    orgRows[orgId] = { org_id = orgId, status = status or 'active', type = 'agency' }
end

local function seedMember(citizenid, orgId, status)
    memberRows[memberKey(orgId, citizenid)] = {
        org_id = orgId, citizenid = citizenid, status = status or 'active',
        post = 'police', rank_name = 'Officer', is_primary = 1,
    }
end

---S7：给假库种一条资质行，供 court × bar 冲突用例使用。
local function seedQual(citizenid, qualId, status)
    local id = rowId()
    local qualStatus = status or 'active'
    state.quals[#state.quals + 1] = {
        id = id,
        ref = ('qual:%s:%s:%d'):format(citizenid, qualId, id),
        citizenid = citizenid,
        qual_id = qualId,
        kind = 'permit',
        status = qualStatus,
        stored_status = qualStatus,
        issuer = 'probe',
        expires_at = nil,
        evidence_ref = nil,
        grandfathered = 0,
    }
    return state.quals[#state.quals]
end

-- ==============================================================
-- 1. 加载真实源码
-- ==============================================================

assert(loadfile(RESOURCE .. '/config.lua'))()
assert(loadfile(RESOURCE .. '/config/agencies.lua'))()
-- S7：court/da/city/treasury agency 定义与 Config.Budget
assert(loadfile(RESOURCE .. '/config/legal.lua'))()
assert(loadfile(RESOURCE .. '/config/administration.lua'))()
assert(loadfile(RESOURCE .. '/config/treasury.lua'))()
assert(loadfile(RESOURCE .. '/config/policy.lua'))()
assert(loadfile(RESOURCE .. '/server/identity.lua'))()
assert(loadfile(RESOURCE .. '/server/qualification.lua'))()
assert(loadfile(RESOURCE .. '/server/office.lua'))()
assert(loadfile(RESOURCE .. '/server/projection.lua'))()

assert(type(IdentityOffice) == 'table', 'office.lua 没有导出 IdentityOffice')
assert(type(IdentityOffice.Appoint) == 'function', 'office.lua 没有实现 Appoint')

-- ==============================================================
-- 2. 纯函数：状态机 + 读时过期
-- ==============================================================

local function plan(current, action, opts)
    return IdentityOffice.PlanTransition(current, action, opts)
end

local appointNone = plan(nil, 'appoint', { issuer = 'console', ref = 'ref-1' })
check('state_appoint_none_inserts_active',
    appointNone.action == 'insert' and appointNone.to == 'active',
    ('action=%s to=%s'):format(tostring(appointNone.action), tostring(appointNone.to)))

local appointActive = plan({ status = 'active', ref = 'ref-1' }, 'appoint',
    { issuer = 'console', ref = 'ref-2' })
check('state_appoint_active_rejects_already_active',
    appointActive.action == 'reject' and appointActive.reason == 'already_active',
    ('action=%s reason=%s'):format(tostring(appointActive.action), tostring(appointActive.reason)))

local appointSuspended = plan({ status = 'suspended', ref = 'ref-1' }, 'appoint',
    { issuer = 'console', ref = 'ref-2' })
check('state_appoint_suspended_requires_reinstate',
    appointSuspended.action == 'reject' and appointSuspended.reason == 'use_reinstate',
    ('action=%s reason=%s'):format(tostring(appointSuspended.action), tostring(appointSuspended.reason)))

local suspendMissingReason = plan({ status = 'active', ref = 'ref-1' }, 'suspend',
    { issuer = 'console', reason = '' })
check('state_suspend_requires_reason',
    suspendMissingReason.action == 'reject' and suspendMissingReason.reason == 'missing_reason',
    ('action=%s reason=%s'):format(tostring(suspendMissingReason.action), tostring(suspendMissingReason.reason)))

local suspendOk = plan({ status = 'active', ref = 'ref-1' }, 'suspend',
    { issuer = 'console', reason = 'misconduct' })
check('state_suspend_active_updates_suspended',
    suspendOk.action == 'update' and suspendOk.to == 'suspended',
    ('action=%s to=%s'):format(tostring(suspendOk.action), tostring(suspendOk.to)))

local reinstateMissingRef = plan({ status = 'suspended', ref = 'ref-1' }, 'reinstate',
    { issuer = 'console', reason = 'appeal' })
check('state_reinstate_requires_new_ref',
    reinstateMissingRef.action == 'reject' and reinstateMissingRef.reason == 'missing_ref',
    ('action=%s reason=%s'):format(tostring(reinstateMissingRef.action), tostring(reinstateMissingRef.reason)))

local reinstateStaleRef = plan({ status = 'suspended', ref = 'ref-1' }, 'reinstate',
    { issuer = 'console', reason = 'appeal', ref = 'ref-1' })
check('state_reinstate_same_ref_is_rejected',
    reinstateStaleRef.action == 'reject' and reinstateStaleRef.reason == 'stale_ref',
    ('action=%s reason=%s'):format(tostring(reinstateStaleRef.action), tostring(reinstateStaleRef.reason)))

local reinstateOk = plan({ status = 'suspended', ref = 'ref-1' }, 'reinstate',
    { issuer = 'console', reason = 'appeal', ref = 'ref-2' })
check('state_reinstate_suspended_updates_active',
    reinstateOk.action == 'update' and reinstateOk.to == 'active',
    ('action=%s to=%s'):format(tostring(reinstateOk.action), tostring(reinstateOk.to)))

local removeActive = plan({ status = 'active', ref = 'ref-1' }, 'remove',
    { issuer = 'console', reason = 'impeached' })
check('state_remove_active_updates_removed',
    removeActive.action == 'update' and removeActive.to == 'removed',
    ('action=%s to=%s'):format(tostring(removeActive.action), tostring(removeActive.to)))

local removedReinstate = plan({ status = 'removed', ref = 'ref-1' }, 'reinstate',
    { issuer = 'console', reason = 'appeal', ref = 'ref-2' })
check('state_removed_cannot_reinstate',
    removedReinstate.action == 'reject' and removedReinstate.reason == 'removed',
    ('action=%s reason=%s'):format(tostring(removedReinstate.action), tostring(removedReinstate.reason)))

local expiredReinstate = plan({ status = 'expired', ref = 'ref-1' }, 'reinstate',
    { issuer = 'console', reason = 'appeal', ref = 'ref-2' })
check('state_expired_cannot_reinstate',
    expiredReinstate.action == 'reject' and expiredReinstate.reason == 'expired',
    ('action=%s reason=%s'):format(tostring(expiredReinstate.action), tostring(expiredReinstate.reason)))

local removedCount = plan({ status = 'removed', ref = 'ref-1' }, 'remove',
    { issuer = 'console', reason = 'again' })
check('state_remove_removed_is_noop',
    removedCount.action == 'noop' and removedCount.reason == 'already_removed',
    ('action=%s reason=%s'):format(tostring(removedCount.action), tostring(removedCount.reason)))

local expireNotDue = plan({ status = 'active', ref = 'ref-1', expires_at = '2030-01-01 00:00:00' },
    'expire', { now = clock })
check('state_expire_not_due_is_noop',
    expireNotDue.action == 'noop' and expireNotDue.reason == 'not_due',
    ('action=%s reason=%s'):format(tostring(expireNotDue.action), tostring(expireNotDue.reason)))

local expireDue = plan({ status = 'active', ref = 'ref-1', expires_at = '2020-01-01 00:00:00' },
    'expire', { now = clock })
check('state_expire_due_updates_expired',
    expireDue.action == 'expire' and expireDue.to == 'expired',
    ('action=%s to=%s'):format(tostring(expireDue.action), tostring(expireDue.to)))

check('effective_status_rolls_active_past_expiry',
    IdentityOffice.EffectiveStatus(
        { status = 'active', expires_at = '2020-01-01 00:00:00' }, clock) == 'expired'
        and IdentityOffice.EffectiveStatus(
            { status = 'suspended', expires_at = '2030-01-01 00:00:00' }, clock) == 'suspended'
        and IdentityOffice.EffectiveStatus({ status = 'active' }, clock) == 'active',
    '读时过期判定')

check('normalize_ref_rejects_empty_and_overlong',
    IdentityOffice.NormalizeRef('  ok-ref  ') == 'ok-ref'
        and IdentityOffice.NormalizeRef('') == nil
        and IdentityOffice.NormalizeRef(string.rep('x', 97)) == nil,
    'ref 规范化')

-- ==============================================================
-- 3. DB 服务：org 绑定 / 成员桥 / 审计
-- ==============================================================

local function resetState()
    state.offices = {}
    state.quals = {}
    state.audits = {}
    state.auditRefs = {}
    state.players = {}
    state.units = {}
    state.nextId = 0
    state.qualUpdateError = nil
    orgRows = {}
    memberRows = {}
    ensureCalls = {}
    leaveCalls = {}
end

-- 3a. 没有 org / org 非 active / 成员非 active → orphan_office
resetState()
seedOrg('lspd', 'active')
local okNoMember, detailNoMember = IdentityOffice.Appoint(
    'CID0000001', 'lspd', 'Officer', 'console', 'ref-a', 'city', nil, 'probe')
check('appoint_without_member_is_orphan_office',
    okNoMember == false and detailNoMember == 'orphan_office',
    ('ok=%s detail=%s'):format(tostring(okNoMember), tostring(detailNoMember)))

resetState()
seedOrg('lspd', 'disabled')
seedMember('CID0000001', 'lspd', 'active')
local okOrgDisabled, detailOrgDisabled = IdentityOffice.Appoint(
    'CID0000001', 'lspd', 'Officer', 'console', 'ref-b', 'city', nil, 'probe')
check('appoint_with_inactive_org_is_orphan_office',
    okOrgDisabled == false and detailOrgDisabled == 'orphan_office',
    ('ok=%s detail=%s'):format(tostring(okOrgDisabled), tostring(detailOrgDisabled)))

resetState()
seedOrg('lspd', 'active')
seedMember('CID0000001', 'lspd', 'left')
local okMemberLeft, detailMemberLeft = IdentityOffice.Appoint(
    'CID0000001', 'lspd', 'Officer', 'console', 'ref-c', 'city', nil, 'probe')
check('appoint_with_left_member_is_orphan_office',
    okMemberLeft == false and detailMemberLeft == 'orphan_office',
    ('ok=%s detail=%s'):format(tostring(okMemberLeft), tostring(detailMemberLeft)))

-- 3b. LSPD：job 镜像成员 active 时 appoint 成功；不写成员行
resetState()
seedOrg('lspd', 'active')
seedMember('CID0000001', 'lspd', 'active')
local okAppoint, detailAppoint, officeId = IdentityOffice.Appoint(
    'CID0000001', 'lspd', 'Sergeant', 'console', 'ref-ok', 'city', nil, 'probe')
check('appoint_lspd_with_active_member_succeeds',
    okAppoint == true and detailAppoint == 'active' and tonumber(officeId) ~= nil,
    ('ok=%s detail=%s id=%s'):format(
        tostring(okAppoint), tostring(detailAppoint), tostring(officeId)))
check('appoint_lspd_does_not_write_member_bridge',
    #ensureCalls == 0,
    ('ensure_calls=%d'):format(#ensureCalls))

local stored = findOfficeById(officeId)
check('appoint_writes_rank_jurisdiction_and_ref',
    type(stored) == 'table'
        and stored.ref == 'ref-ok'
        and stored.rank_name == 'Sergeant'
        and stored.jurisdiction == 'city'
        and stored.status == 'active'
        and stored.issued_by == 'console',
    ('ref=%s rank=%s jurisdiction=%s'):format(
        stored and stored.ref or 'nil',
        stored and stored.rank_name or 'nil',
        stored and stored.jurisdiction or 'nil'))

check('appoint_writes_audit_without_pii',
    #state.audits == 1
        and state.audits[1].context:find('"from":false', 1, true) ~= nil
        and state.audits[1].context:find('"to":"active"', 1, true) ~= nil
        and state.audits[1].context:find('"agency":"lspd"', 1, true) ~= nil
        and state.audits[1].context:find('"rank":"Sergeant"', 1, true) ~= nil
        and state.audits[1].context:find('"jurisdiction":"city"', 1, true) ~= nil
        and state.audits[1].context:find('citizenid', 1, true) == nil
        and state.audits[1].context:find('CID0000001', 1, true) == nil,
    ('context=%s'):format(state.audits[1] and state.audits[1].context or 'nil'))

-- 3c. ref 幂等 / 冲突
local okDup, detailDup = IdentityOffice.Appoint(
    'CID0000001', 'lspd', 'Sergeant', 'console', 'ref-ok', 'city', nil, 'probe')
check('appoint_same_ref_same_target_is_duplicate',
    okDup == false and detailDup == 'duplicate',
    ('ok=%s detail=%s'):format(tostring(okDup), tostring(detailDup)))

local okConflict, detailConflict = IdentityOffice.Appoint(
    'CID0000002', 'lspd', 'Officer', 'console', 'ref-ok', 'city', nil, 'probe')
check('appoint_same_ref_other_target_is_ref_conflict',
    okConflict == false and detailConflict == 'ref_conflict',
    ('ok=%s detail=%s'):format(tostring(okConflict), tostring(detailConflict)))

-- 3d. 非法 agency / rank / jurisdiction
local okUnknownAgency, detailUnknownAgency = IdentityOffice.Appoint(
    'CID0000001', 'bcso', 'Deputy', 'console', 'ref-d', nil, nil, 'probe')
check('appoint_unknown_agency_is_rejected',
    okUnknownAgency == false and detailUnknownAgency == 'unknown_agency',
    ('ok=%s detail=%s'):format(tostring(okUnknownAgency), tostring(detailUnknownAgency)))
local okUnknownRank, detailUnknownRank = IdentityOffice.Appoint(
    'CID0000001', 'lspd', 'Bogus', 'console', 'ref-e', nil, nil, 'probe')
check('appoint_unknown_rank_is_rejected',
    okUnknownRank == false and detailUnknownRank == 'unknown_rank',
    ('ok=%s detail=%s'):format(tostring(okUnknownRank), tostring(detailUnknownRank)))
local okBadJurisdiction, detailBadJurisdiction = IdentityOffice.Appoint(
    'CID0000001', 'lspd', 'Officer', 'console', 'ref-f', 'county', nil, 'probe')
check('appoint_bad_jurisdiction_is_rejected',
    okBadJurisdiction == false and detailBadJurisdiction == 'bad_jurisdiction',
    ('ok=%s detail=%s'):format(tostring(okBadJurisdiction), tostring(detailBadJurisdiction)))

-- 3e. LSSD：agency 型 org 在 appoint 时写 post='officer'、is_primary=0 的成员行
resetState()
local okLssd, detailLssd = IdentityOffice.Appoint(
    'CID0000003', 'lssd', 'Senior Deputy', 'console', 'ref-lssd', 'county', nil, 'probe')
local lssdMember = memberRows[memberKey('lssd', 'CID0000003')]
check('appoint_lssd_seeds_agency_org_and_officer_member',
    okLssd == true and detailLssd == 'active'
        and type(orgRows.lssd) == 'table' and orgRows.lssd.type == 'agency'
        and type(lssdMember) == 'table' and lssdMember.status == 'active'
        and lssdMember.post == 'officer' and tonumber(lssdMember.is_primary) == 0,
    ('ok=%s org=%s post=%s primary=%s'):format(
        tostring(okLssd), tostring(orgRows.lssd and orgRows.lssd.type),
        tostring(lssdMember and lssdMember.post),
        tostring(lssdMember and lssdMember.is_primary)))

-- 3e2. rank 输入大小写/下划线归一，落库仍是规范名
resetState()
local okRankAlias, detailRankAlias, aliasId = IdentityOffice.Appoint(
    'CID0000004', 'lssd', 'senior_deputy', 'console', 'ref-rank-alias', 'county', nil, 'probe')
local aliasRow = findOfficeById(aliasId)
check('appoint_rank_alias_stores_canonical_name',
    okRankAlias == true and type(aliasRow) == 'table'
        and aliasRow.rank_name == 'Senior Deputy',
    ('ok=%s rank=%s'):format(tostring(okRankAlias), tostring(aliasRow and aliasRow.rank_name)))

-- 3f. suspend → reinstate（新 ref 必填）
resetState()
seedOrg('lspd', 'active')
seedMember('CID0000006', 'lspd', 'active')
local _, _, suspendTargetId = IdentityOffice.Appoint(
    'CID0000006', 'lspd', 'Officer', 'console', 'ref-suspend', 'city', nil, 'probe')
local okSuspend, detailSuspend = IdentityOffice.Suspend(suspendTargetId, 'console', 'misconduct')
check('suspend_active_office_succeeds',
    okSuspend == true and detailSuspend == 'suspended',
    ('ok=%s detail=%s'):format(tostring(okSuspend), tostring(detailSuspend)))
local okReinstateMissing, detailReinstateMissing = IdentityOffice.Reinstate(
    suspendTargetId, 'console', 'appeal', nil)
check('reinstate_without_new_ref_is_rejected',
    okReinstateMissing == false and detailReinstateMissing == 'missing_ref',
    ('ok=%s detail=%s'):format(tostring(okReinstateMissing), tostring(detailReinstateMissing)))
local okReinstate, detailReinstate = IdentityOffice.Reinstate(
    suspendTargetId, 'console', 'appeal', 'ref-reinstate')
check('reinstate_with_new_ref_succeeds',
    okReinstate == true and detailReinstate == 'active'
        and findOfficeById(suspendTargetId).ref == 'ref-reinstate',
    ('ok=%s detail=%s ref=%s'):format(
        tostring(okReinstate), tostring(detailReinstate),
        tostring(findOfficeById(suspendTargetId) and findOfficeById(suspendTargetId).ref)))

-- 3g. remove 不可逆；LSSD 成员走 left
resetState()
seedOrg('lssd', 'active')
seedMember('CID0000004', 'lssd', 'active')
local _, _, lssdOfficeId = IdentityOffice.Appoint(
    'CID0000004', 'lssd', 'Deputy', 'console', 'ref-lssd-2', 'county', nil, 'probe')
local okRemove, detailRemove = IdentityOffice.Remove(lssdOfficeId, 'console', 'impeached')
check('remove_active_office_succeeds',
    okRemove == true and detailRemove == 'removed'
        and findOfficeById(lssdOfficeId).status == 'removed',
    ('ok=%s detail=%s status=%s'):format(
        tostring(okRemove), tostring(detailRemove),
        tostring(findOfficeById(lssdOfficeId) and findOfficeById(lssdOfficeId).status)))
check('remove_lssd_leaves_agency_member',
    #leaveCalls >= 1 and memberRows[memberKey('lssd', 'CID0000004')].status == 'left',
    ('leave_calls=%d member=%s'):format(
        #leaveCalls,
        tostring(memberRows[memberKey('lssd', 'CID0000004')] and
            memberRows[memberKey('lssd', 'CID0000004')].status)))
local okReinstateRemoved, detailReinstateRemoved = IdentityOffice.Reinstate(
    lssdOfficeId, 'console', 'appeal', 'ref-after-removed')
check('remove_is_irreversible',
    okReinstateRemoved == false and detailReinstateRemoved == 'removed',
    ('ok=%s detail=%s'):format(
        tostring(okReinstateRemoved), tostring(detailReinstateRemoved)))

-- 3h. expire due：落 expired + 成员 left + 审计
resetState()
seedOrg('lssd', 'active')
seedMember('CID0000005', 'lssd', 'active')
local _, _, expiringId = IdentityOffice.Appoint(
    'CID0000005', 'lssd', 'Deputy', 'console', 'ref-expire', 'county',
    '2020-01-01 00:00:00', 'probe')
local expiredCount = IdentityOffice.ExpireDue()
check('expire_due_marks_office_expired',
    expiredCount == 1 and findOfficeById(expiringId).status == 'expired',
    ('count=%s status=%s'):format(
        tostring(expiredCount),
        tostring(findOfficeById(expiringId) and findOfficeById(expiringId).status)))
check('expire_due_leaves_agency_member',
    memberRows[memberKey('lssd', 'CID0000005')].status == 'left',
    ('member=%s'):format(
        tostring(memberRows[memberKey('lssd', 'CID0000005')] and
            memberRows[memberKey('lssd', 'CID0000005')].status)))
check('expire_due_writes_audit',
    #state.audits >= 1 and state.audits[#state.audits].verb == 'identity.office.expire',
    ('audit=%s'):format(tostring(state.audits[#state.audits] and
        state.audits[#state.audits].verb)))

-- ==============================================================
-- 4. 回填（Q3=A）：grade → rank、ref 幂等、remove 不复活
-- ==============================================================

resetState()
seedOrg('lspd', 'active')
seedMember('CID1000001', 'lspd', 'active')
seedMember('CID1000002', 'lspd', 'active')
state.players = {
    { citizenid = 'CID1000001', job = { name = 'police', grade = { level = 2 } } },
    { citizenid = 'CID1000002', job = { name = 'police', grade = { level = 9 } } },
    { citizenid = 'CID1000003', job = { name = 'unemployed', grade = { level = 0 } } },
}

local firstSummary, firstError = IdentityOffice.BackfillOffices('startup')
local cid1Office = findOfficeByRef('s6:backfill:CID1000001')
local cid2Office = findOfficeByRef('s6:backfill:CID1000002')
check('backfill_maps_grade_2_to_sergeant',
    firstSummary and firstSummary.appointed == 2
        and cid1Office and cid1Office.rank_name == 'Sergeant'
        and cid2Office and cid2Office.rank_name == 'Chief'
        and firstError == nil,
    ('appointed=%s cid1=%s cid2=%s err=%s'):format(
        tostring(firstSummary and firstSummary.appointed),
        tostring(cid1Office and cid1Office.rank_name),
        tostring(cid2Office and cid2Office.rank_name),
        tostring(firstError)))
check('backfill_skips_non_police_jobs',
    firstSummary and firstSummary.candidates == 2
        and findOfficeByRef('s6:backfill:CID1000003') == nil,
    ('candidates=%s'):format(tostring(firstSummary and firstSummary.candidates)))

local officeCountAfterFirst = #state.offices
local secondSummary = IdentityOffice.BackfillOffices('startup')
check('backfill_is_idempotent_by_ref',
    secondSummary and secondSummary.appointed == 0
        and secondSummary.skipped == 2
        and #state.offices == officeCountAfterFirst,
    ('appointed=%s skipped=%s rows=%d'):format(
        tostring(secondSummary and secondSummary.appointed),
        tostring(secondSummary and secondSummary.skipped), #state.offices))

IdentityOffice.Remove(cid1Office.office_id, 'console', 'impeached')
local removedStatus = findOfficeByRef('s6:backfill:CID1000001').status
local thirdSummary = IdentityOffice.BackfillOffices('startup')
check('backfill_does_not_revive_removed_office',
    removedStatus == 'removed'
        and findOfficeByRef('s6:backfill:CID1000001').status == 'removed'
        and thirdSummary and thirdSummary.appointed == 0
        and thirdSummary.skipped == 2,
    ('status=%s appointed=%s skipped=%s'):format(
        tostring(findOfficeByRef('s6:backfill:CID1000001').status),
        tostring(thirdSummary and thirdSummary.appointed),
        tostring(thirdSummary and thirdSummary.skipped)))

-- agency 种子：只种 org_type='agency' 的 lssd/fib/da/treasury；不重复种 job 型 org。
-- S7 起总数 2 → 4（brief 明确要求同步探针）。
local agencySummary = IdentityOffice.BackfillAgencies()
check('backfill_agencies_seeds_only_agency_orgs',
    agencySummary and agencySummary.seeded == 4
        and type(orgRows.lssd) == 'table' and type(orgRows.fib) == 'table'
        and type(orgRows.da) == 'table' and type(orgRows.treasury) == 'table'
        and orgRows.courthouse == nil and orgRows.cityhall == nil,
    ('seeded=%s failed=%s da=%s treasury=%s court=%s city=%s lspd=%s'):format(
        tostring(agencySummary and agencySummary.seeded),
        tostring(agencySummary and agencySummary.failed),
        tostring(orgRows.da and orgRows.da.type),
        tostring(orgRows.treasury and orgRows.treasury.type),
        tostring(orgRows.courthouse and orgRows.courthouse.type),
        tostring(orgRows.cityhall and orgRows.cityhall.type),
        tostring(orgRows.lspd and orgRows.lspd.type)))

-- ==============================================================
-- 5. duty 缓存（Q4=A）
-- ==============================================================

check('set_duty_updates_cache',
    IdentityOffice.SetDuty('CID1000001', true) == true
        and IdentityOffice.GetDuty('CID1000001') == true
        and IdentityOffice.SetDuty('CID1000001', false) == true
        and IdentityOffice.GetDuty('CID1000001') == false,
    ('duty=%s'):format(tostring(IdentityOffice.GetDuty('CID1000001'))))
check('set_duty_rejects_bad_input',
    IdentityOffice.SetDuty('', true) == false
        and IdentityOffice.SetDuty('CID1000001', 'yes') == false,
    'bad input')

state.units = {
    { citizenid = 'UNIT000001', status = 'available' },
    { citizenid = 'UNIT000002', status = 'off_duty' },
    { citizenid = 'UNIT000003', status = 'on_scene' },
}
local loaded = IdentityOffice.LoadDutyCache()
check('load_duty_cache_from_police_units',
    loaded == 3
        and IdentityOffice.GetDuty('UNIT000001') == true
        and IdentityOffice.GetDuty('UNIT000002') == false
        and IdentityOffice.GetDuty('UNIT000003') == true
        and IdentityOffice.GetDuty('UNIT999999') == nil,
    ('loaded=%s a=%s b=%s c=%s'):format(
        tostring(loaded),
        tostring(IdentityOffice.GetDuty('UNIT000001')),
        tostring(IdentityOffice.GetDuty('UNIT000002')),
        tostring(IdentityOffice.GetDuty('UNIT000003'))))

-- ==============================================================
-- 6. 投影：office 字段齐全，licences/cert_status/orgs 不丢
-- ==============================================================

local projectionOffice = {
    office_id = 42,
    ref = 'ref-project',
    branch = 'security',
    agency = 'lspd',
    rank_name = 'Sergeant',
    jurisdiction = 'city',
    status = 'active',
    expires_at = nil,
}
local projection = IdentityCore.BuildProjection(
    { name = 'police' },
    IdentityCore.MapLegacyCertificates({ cert_status = { driver = 'held', weapon = 'suspended' } }),
    projectionOffice)
local officeView = projection.office or {}
check('projection_office_has_all_required_fields',
    officeView.office_id == 42
        and officeView.ref == 'ref-project'
        and officeView.branch == 'security'
        and officeView.agency == 'lspd'
        and officeView.rank == 2
        and officeView.rank_name == 'Sergeant'
        and officeView.jurisdiction == 'city'
        and officeView.status == 'active'
        and officeView.expires_at == nil,
    ('office=%s'):format(encodeJson(officeView)))
check('projection_keeps_licences_cert_status_and_orgs',
    projection.class == 'public_office'
        and projection.licences.driver == true
        and projection.licences.weapon == false
        and projection.cert_status.driver == 'held'
        and projection.cert_status.weapon == 'suspended'
        and type(projection.orgs) == 'table',
    ('class=%s licences=%s cert=%s orgs=%d'):format(
        tostring(projection.class),
        tostring(projection.licences and projection.licences.driver),
        tostring(projection.cert_status and projection.cert_status.driver),
        type(projection.orgs) == 'table' and #projection.orgs or -1))

local noOfficeProjection = IdentityCore.BuildProjection({ name = 'police' }, {}, nil)
check('projection_without_office_is_nil',
    noOfficeProjection.office == nil,
    ('office=%s'):format(tostring(noOfficeProjection.office)))

-- projection.lua 的第 4 个参数必须一次写全 office。
do
    local written = {}
    local callable = setmetatable({}, {
        __call = function(_, key, value) written[key] = value end,
    })
    local fakePlayer = {
        PlayerData = { job = { name = 'police' }, metadata = {} },
        Functions = { SetMetaData = callable },
    }
    local okApply = IdentityProjection.Apply(fakePlayer, {}, {}, projectionOffice)
    check('projection_apply_writes_office_in_same_write',
        okApply == true
            and type(written.identity) == 'table'
            and type(written.identity.office) == 'table'
            and written.identity.office.office_id == 42
            and written.identity.office.rank == 2,
        ('ok=%s office=%s'):format(
            tostring(okApply),
            encodeJson(written.identity and written.identity.office or {})))
end

-- ==============================================================
-- 7. S7（#545）：court × bar 冲突 + judge/mayor 回填
-- ==============================================================

-- 7a. court 任命：没有 bar 行视为成功（no_row 不是错）。
resetState()
seedOrg('courthouse', 'active')
seedMember('CID2000001', 'courthouse', 'active')
local okCourtNoBar, detailCourtNoBar, courtNoBarId = IdentityOffice.Appoint(
    'CID2000001', 'court', 'Judge', 'console', 'ref-court-no-bar', 'state', nil, 'probe')
check('appoint_court_without_bar_succeeds',
    okCourtNoBar == true and detailCourtNoBar == 'active'
        and tonumber(courtNoBarId) ~= nil,
    ('ok=%s detail=%s id=%s'):format(
        tostring(okCourtNoBar), tostring(detailCourtNoBar), tostring(courtNoBarId)))

-- 7b. court 任命：active bar 自动 suspend。
resetState()
seedOrg('courthouse', 'active')
seedMember('CID2000002', 'courthouse', 'active')
local seededBar = seedQual('CID2000002', 'bar', 'active')
local okCourtBar, detailCourtBar = IdentityOffice.Appoint(
    'CID2000002', 'court', 'Judge', 'console', 'ref-court-bar', 'state', nil, 'probe')
check('appoint_court_suspends_active_bar',
    okCourtBar == true and detailCourtBar == 'active'
        and findQual('CID2000002', 'bar').status == 'suspended'
        and seededBar.status == 'suspended',
    ('ok=%s detail=%s bar=%s'):format(
        tostring(okCourtBar), tostring(detailCourtBar),
        tostring(findQual('CID2000002', 'bar') and findQual('CID2000002', 'bar').status)))

-- 7c. revoked/expired bar 不是 active，不阻塞任命。
resetState()
seedOrg('courthouse', 'active')
seedMember('CID2000003', 'courthouse', 'active')
seedQual('CID2000003', 'bar', 'revoked')
local okCourtRevoked, detailCourtRevoked = IdentityOffice.Appoint(
    'CID2000003', 'court', 'Magistrate', 'console', 'ref-court-revoked', 'state', nil, 'probe')
check('appoint_court_ignores_inactive_bar',
    okCourtRevoked == true and detailCourtRevoked == 'active',
    ('ok=%s detail=%s'):format(tostring(okCourtRevoked), tostring(detailCourtRevoked)))

-- 7d. active bar 但 suspend 失败 → fail-closed 拒绝任命，且不写 office 行。
resetState()
seedOrg('courthouse', 'active')
seedMember('CID2000004', 'courthouse', 'active')
seedQual('CID2000004', 'bar', 'active')
state.qualUpdateError = 'db down'
local okCourtFail, detailCourtFail = IdentityOffice.Appoint(
    'CID2000004', 'court', 'Judge', 'console', 'ref-court-fail', 'state', nil, 'probe')
check('appoint_court_fails_closed_when_bar_suspend_fails',
    okCourtFail == false and detailCourtFail == 'conflict' and #state.offices == 0
        and findQual('CID2000004', 'bar').status == 'active',
    ('ok=%s detail=%s offices=%d bar=%s'):format(
        tostring(okCourtFail), tostring(detailCourtFail), #state.offices,
        tostring(findQual('CID2000004', 'bar') and findQual('CID2000004', 'bar').status)))
state.qualUpdateError = nil

-- 7e. DA 任命不触发 bar suspend（Q1=A 的冲突只属于法官）。
resetState()
seedQual('CID2000005', 'bar', 'active')
local okDa, detailDa = IdentityOffice.Appoint(
    'CID2000005', 'da', 'ADA', 'console', 'ref-da', 'county', nil, 'probe')
check('appoint_da_does_not_touch_bar',
    okDa == true and detailDa == 'active'
        and findQual('CID2000005', 'bar').status == 'active'
        and type(orgRows.da) == 'table' and orgRows.da.type == 'agency',
    ('ok=%s detail=%s bar=%s da_org=%s'):format(
        tostring(okDa), tostring(detailDa),
        tostring(findQual('CID2000005', 'bar') and findQual('CID2000005', 'bar').status),
        tostring(orgRows.da and orgRows.da.type)))

-- 7f. 回填：job=judge → court（grade→rank）、job=mayor → city；police 跳过。
resetState()
seedOrg('courthouse', 'active')
seedOrg('cityhall', 'active')
seedMember('CID3000001', 'courthouse', 'active')
seedMember('CID3000002', 'cityhall', 'active')
state.players = {
    { citizenid = 'CID3000001', job = { name = 'judge', grade = { level = 2 } } },
    { citizenid = 'CID3000002', job = { name = 'mayor', grade = { level = 4 } } },
    { citizenid = 'CID3000003', job = { name = 'police', grade = { level = 2 } } },
}
local civilSummary, civilError = IdentityOffice.BackfillCivilOffices('startup')
local judgeOffice = findOfficeByRef('s7:backfill:CID3000001')
local mayorOffice = findOfficeByRef('s7:backfill:CID3000002')
check('backfill_civil_maps_judge_and_mayor',
    civilSummary and civilSummary.appointed == 2 and civilError == nil
        and judgeOffice and judgeOffice.agency == 'court'
        and judgeOffice.rank_name == 'Magistrate'
        and judgeOffice.jurisdiction == 'state'
        and mayorOffice and mayorOffice.agency == 'city'
        and mayorOffice.rank_name == 'Mayor'
        and mayorOffice.jurisdiction == 'city',
    ('appointed=%s judge=%s/%s mayor=%s/%s err=%s'):format(
        tostring(civilSummary and civilSummary.appointed),
        tostring(judgeOffice and judgeOffice.agency),
        tostring(judgeOffice and judgeOffice.rank_name),
        tostring(mayorOffice and mayorOffice.agency),
        tostring(mayorOffice and mayorOffice.rank_name),
        tostring(civilError)))
check('backfill_civil_skips_non_civil_jobs',
    civilSummary and civilSummary.candidates == 2
        and findOfficeByRef('s7:backfill:CID3000003') == nil,
    ('candidates=%s'):format(tostring(civilSummary and civilSummary.candidates)))

local civilCountAfterFirst = #state.offices
local civilSecond = IdentityOffice.BackfillCivilOffices('startup')
check('backfill_civil_is_idempotent_by_ref',
    civilSecond and civilSecond.appointed == 0
        and civilSecond.skipped == 2
        and #state.offices == civilCountAfterFirst,
    ('appointed=%s skipped=%s rows=%d'):format(
        tostring(civilSecond and civilSecond.appointed),
        tostring(civilSecond and civilSecond.skipped), #state.offices))

IdentityOffice.Remove(judgeOffice.office_id, 'console', 'impeached')
local civilThird = IdentityOffice.BackfillCivilOffices('startup')
check('backfill_civil_does_not_revive_removed_office',
    findOfficeByRef('s7:backfill:CID3000001').status == 'removed'
        and civilThird and civilThird.appointed == 0
        and civilThird.skipped == 2,
    ('status=%s appointed=%s skipped=%s'):format(
        tostring(findOfficeByRef('s7:backfill:CID3000001').status),
        tostring(civilThird and civilThird.appointed),
        tostring(civilThird and civilThird.skipped)))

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
