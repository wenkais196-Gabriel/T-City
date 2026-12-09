-- pilot_exam_probe.lua — S9a（#653）飞行考试纯规则 + 首次发照闸门探针
--
-- 用法:
--   lua5.4 pilot_exam_probe.lua <core-identity 资源目录>
--
-- 做法：真加载 config.lua / config/exam.lua / server/identity.lua /
-- server/exam.lua / server/qualification.lua。
-- 上半部分只测纯函数；下半部分用假 Db + 假 qb-core 验证：
--   * Grant 的首次 air.fixed 证据闸门（flag=0/1、admin 旁路、held/revoked 不误伤）；
--   * 运行时会话 Start/Checkpoint/Abort/ValidateEvidence 与审计。
-- 假 Db 只实现本探针用到的 SQL 形状，验证的是**决策与参数**，不是 MariaDB 行为。
--
-- 输出最后一行 JSON：{ ok, failed, results = [{ name, ok, detail }] }。

local RESOURCE = arg[1]
if not RESOURCE then
    error('用法: lua5.4 pilot_exam_probe.lua <core-identity 资源目录>')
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
-- 0. 固定时钟 + 假 Db + 假 FiveM 运行时
-- ==============================================================

local realTime = os.time
local clock = 1790000000 -- 固定时钟；需要推进时直接改这个 upvalue
os = setmetatable({
    time = function(value)
        if value ~= nil then return realTime(value) end
        return clock
    end,
}, { __index = os })

local state = {
    rows = {},
    audits = {},
    nextId = 0,
    refreshCalls = {},
}

local function rowId()
    state.nextId = state.nextId + 1
    return state.nextId
end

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

local function findRow(citizenid, qualId)
    for _, row in ipairs(state.rows) do
        if row.citizenid == citizenid and row.qual_id == qualId then
            return row
        end
    end
    return nil
end

local function findRef(ref)
    for _, row in ipairs(state.rows) do
        if row.ref == ref then return row end
    end
    return nil
end

local function effective(row)
    if (row.status == 'active' or row.status == 'suspended')
        and isDue(row.expires_at) then
        return 'expired'
    end
    return row.status
end

local function snapshot(row)
    local copy = {}
    for key, value in pairs(row) do copy[key] = value end
    copy.stored_status = row.status
    copy.status = effective(row)
    return copy
end

local function putRow(citizenid, qualId, status, ref)
    local row = {
        id = rowId(),
        ref = ref or ('seed:' .. qualId .. ':' .. tostring(#state.rows + 1)),
        citizenid = citizenid,
        qual_id = qualId,
        kind = 'permit',
        level = nil,
        status = status,
        issuer = 'seed',
        issued_at = '2026-01-01 00:00:00',
        expires_at = nil,
        evidence_ref = 'seed',
        grandfathered = 0,
    }
    state.rows[#state.rows + 1] = row
    return row
end

local function audit(ref, verb, targetId, reason, context, decision, actor)
    for _, entry in ipairs(state.audits) do
        if entry.ref == ref then return 1 end
    end
    state.audits[#state.audits + 1] = {
        ref = ref,
        verb = verb,
        target_id = targetId,
        reason = reason,
        context = context,
        decision = decision,
        actor = actor,
    }
    return 1
end

Db = {}

function Db.Query(sql, params)
    params = params or {}
    if sql:find('SELECT DISTINCT `citizenid`', 1, true) then
        local rows, seen = {}, {}
        for _, row in ipairs(state.rows) do
            if (row.status == 'active' or row.status == 'suspended')
                and isDue(row.expires_at) and not seen[row.citizenid] then
                seen[row.citizenid] = true
                rows[#rows + 1] = { citizenid = row.citizenid }
            end
        end
        return rows, nil
    end
    if sql:find('FROM `identity_qualification`', 1, true) then
        local rows = {}
        for _, row in ipairs(state.rows) do
            if row.citizenid == params[1] then
                rows[#rows + 1] = snapshot(row)
            end
        end
        return rows, nil
    end
    return {}, nil
end

function Db.Single(sql, params)
    params = params or {}
    if sql:find('WHERE `ref` = ?', 1, true) then
        local row = findRef(params[1])
        return row and { citizenid = row.citizenid, qual_id = row.qual_id, ref = row.ref } or nil, nil
    end
    if sql:find('WHERE `citizenid` = ? AND `qual_id` = ?', 1, true) then
        local row = findRow(params[1], params[2])
        return row and snapshot(row) or nil, nil
    end
    return nil, nil
end

function Db.Update(sql, params)
    params = params or {}
    if sql:find('INSERT INTO `identity_qualification`', 1, true) then
        local ref, citizenid, qualId, kind = params[1], params[2], params[3], params[4]
        local issuer, expiresAt, evidence = params[5], params[6], params[7]
        local existing = findRow(citizenid, qualId)
        if existing then
            if existing.status == 'active' then
                existing.issuer = issuer
                existing.expires_at = (expiresAt ~= '' and expiresAt) or nil
                existing.evidence_ref = (evidence ~= '' and evidence) or nil
                return 1
            end
            return 0
        end
        state.rows[#state.rows + 1] = {
            id = rowId(), ref = ref, citizenid = citizenid, qual_id = qualId,
            kind = kind, level = nil, status = 'active', issuer = issuer,
            issued_at = '2026-12-09 12:00:00',
            expires_at = (expiresAt ~= '' and expiresAt) or nil,
            evidence_ref = (evidence ~= '' and evidence) or nil,
            grandfathered = 0,
        }
        return 1
    end

    if sql:find('authority_audit', 1, true) then
        -- exam.lua 的审计 SQL 带 actor_citizenid；qualification.lua 的不带。
        if sql:find('`actor_citizenid`', 1, true) then
            return audit(
                params[1], params[3], params[4], params[6], params[7], params[5], params[2])
        end
        return audit(params[1], params[2], params[3], params[4], params[5], 'allow', nil)
    end

    if sql:find('UPDATE `identity_qualification`', 1, true) then
        if sql:find("SET `status` = 'expired'", 1, true) then
            local affected = 0
            for _, row in ipairs(state.rows) do
                if (row.status == 'active' or row.status == 'suspended')
                    and isDue(row.expires_at) then
                    row.status = 'expired'
                    affected = affected + 1
                end
            end
            return affected
        end

        local ref, status, issuer = params[1], params[2], params[3]
        local expiresAt, evidence = params[4], params[5]
        local id, expected = tonumber(params[6]), params[7]
        for _, row in ipairs(state.rows) do
            if row.id == id then
                if row.status ~= expected then return 0 end
                row.ref = ref
                row.status = status
                row.issuer = issuer
                row.expires_at = (expiresAt ~= '' and expiresAt) or nil
                row.evidence_ref = (evidence ~= '' and evidence) or nil
                return 1
            end
        end
        return 0
    end

    return 0
end

-- 假 FiveM 运行时：qualification/exam 的运行时区只依赖这些。
MySQL = {}
json = {
    encode = function(value)
        if type(value) ~= 'table' then return tostring(value) end
        local keys = {}
        for key in pairs(value) do keys[#keys + 1] = tostring(key) end
        table.sort(keys)
        local parts = {}
        for _, key in ipairs(keys) do
            local entry = value[key]
            if type(entry) == 'string' then
                parts[#parts + 1] = ('"%s":"%s"'):format(key, entry)
            else
                parts[#parts + 1] = ('"%s":%s'):format(key, tostring(entry))
            end
        end
        return '{' .. table.concat(parts, ',') .. '}'
    end,
}

local connected = { [7] = true, [8] = true, [9] = true, [10] = true, [11] = true }
local players = {
    [7] = { PlayerData = { source = 7, citizenid = 'CIDSAME', metadata = {} } },
    [8] = { PlayerData = { source = 8, citizenid = 'CIDNEW', metadata = {} } },
    [9] = { PlayerData = { source = 9, citizenid = 'CIDNINE', metadata = {} } },
    [10] = { PlayerData = { source = 10, citizenid = 'CIDHOLD', metadata = {} } },
    [11] = { PlayerData = { source = 11, citizenid = 'CIDREVK', metadata = {} } },
}

local function playerByCitizenId(citizenid)
    for _, player in pairs(players) do
        if player.PlayerData.citizenid == citizenid then
            return player
        end
    end
    return nil
end

local QBCoreMock = {
    Functions = {
        GetPlayer = function(source)
            local id = tonumber(source)
            if connected[id] then return players[id] end
            return nil
        end,
        GetPlayerByCitizenId = playerByCitizenId,
    },
}

exports = {
    ['qb-core'] = {
        GetCoreObject = function(_) return QBCoreMock end,
    },
}

GetPlayerName = function(source)
    local id = tonumber(source)
    if connected[id] and players[id] then
        return players[id].PlayerData.citizenid
    end
    return nil
end

IdentityMain = {
    RefreshProjection = function(player)
        state.refreshCalls[#state.refreshCalls + 1] = player.PlayerData.citizenid
        return true
    end,
}

local convars = { pilot_exam_required = 0 }
GetConvar = function(_, default) return default end
GetConvarInt = function(name, default)
    local value = convars[name]
    if value == nil then return default end
    return value
end

local handlers = {}
AddEventHandler = function(name, fn) handlers[name] = fn end
GetCurrentResourceName = function() return 'core-identity' end
RegisterNetEvent = function() end
TriggerClientEvent = function() end
TriggerEvent = function() end
CreateThread = function() end
Wait = function() end

loadSource('config.lua')
loadSource('config/exam.lua')
loadSource('server/identity.lua')
loadSource('server/exam.lua')
loadSource('server/qualification.lua')

assert(type(IdentityExam) == 'table', 'exam.lua 没有导出 IdentityExam')
assert(type(IdentityExam.Sessions) == 'table', 'exam.lua 没有 Sessions')
assert(type(IdentityExam.ValidateEvidenceShape) == 'function', '缺少纯证据形状函数')
assert(type(IdentityExam.AuditBypass) == 'function', 'exam.lua 运行时区没有加载')
assert(type(IdentityQualification) == 'table', 'qualification.lua 没有导出 IdentityQualification')

local rules = Config.Exam

local function deepCopy(value)
    if type(value) ~= 'table' then return value end
    local copy = {}
    for key, nested in pairs(value) do
        copy[key] = deepCopy(nested)
    end
    return copy
end

local function newSession(overrides)
    local session = {
        exam_id = 'flt-IDSAME-1790000000-abcd',
        session_token = 'probe-token',
        citizenid = 'CIDSAME',
        source = 7,
        qual_id = 'air.fixed',
        started_at = clock,
        next_index = 0,
        status = 'active',
        fail_reason = nil,
    }
    for key, value in pairs(overrides or {}) do
        session[key] = value
    end
    return session
end

local function putSession(examId, citizenid, status, source)
    IdentityExam.Sessions[examId] = {
        exam_id = examId,
        session_token = 'probe-token',
        citizenid = citizenid,
        source = source or 7,
        qual_id = 'air.fixed',
        started_at = clock,
        next_index = #rules.checkpoints,
        status = status,
        fail_reason = nil,
    }
    return IdentityExam.Sessions[examId]
end

local function lastAudit(verb)
    for index = #state.audits, 1, -1 do
        if state.audits[index].verb == verb then
            return state.audits[index]
        end
    end
    return nil
end

local cp1 = rules.checkpoints[1]
local cp2 = rules.checkpoints[2]

-- ==============================================================
-- 1. 纯函数：ValidateRules
-- ==============================================================

local rulesOk, rulesReason = IdentityExam.ValidateRules(rules)
check('rules_valid', rulesOk == true, tostring(rulesReason))

local badRules = deepCopy(rules)
badRules.checkpoints = {}
local badCheckpointOk, badCheckpointReason = IdentityExam.ValidateRules(badRules)
check('rules_reject_empty_checkpoints', badCheckpointOk == false,
    tostring(badCheckpointReason))

badRules = deepCopy(rules)
badRules.total_time_seconds = 0
local badWindowOk, badWindowReason = IdentityExam.ValidateRules(badRules)
check('rules_reject_zero_window', badWindowOk == false,
    tostring(badWindowReason))

check('rules_checkpoint_count_three',
    type(rules.checkpoints) == 'table' and #rules.checkpoints == 3,
    ('count=%s'):format(type(rules.checkpoints) == 'table' and #rules.checkpoints or 'nil'))

-- ==============================================================
-- 2. 纯函数：Checkpoint 顺序 / 半径 / 时间窗 / teleport
-- ==============================================================

local orderSession = newSession()
local orderResult = IdentityExam.Checkpoint(
    orderSession, cp2.x, cp2.y, cp2.z, clock + 30)
check('checkpoint_requires_order',
    orderResult.status == 'none' and orderSession.next_index == 0,
    ('status=%s next=%s'):format(
        tostring(orderResult.status), tostring(orderSession.next_index)))

local outsideSession = newSession({
    last_sample = {
        x = cp1.x + rules.checkpoint_radius + 50,
        y = cp1.y,
        z = cp1.z,
        at = clock + 9,
    },
})
local outsideResult = IdentityExam.Checkpoint(
    outsideSession,
    cp1.x + rules.checkpoint_radius + 50,
    cp1.y,
    cp1.z,
    clock + 10)
check('checkpoint_outside_radius_no_pass',
    outsideResult.status == 'none' and outsideSession.next_index == 0,
    ('status=%s next=%s'):format(
        tostring(outsideResult.status), tostring(outsideSession.next_index)))

local passSession = newSession({
    last_sample = { x = cp1.x - 50, y = cp1.y, z = cp1.z, at = clock + 9 },
})
local passResult = IdentityExam.Checkpoint(passSession, cp1.x, cp1.y, cp1.z, clock + 10)
check('checkpoint_passes_in_order',
    passResult.status == 'checkpoint_passed'
        and passResult.index == 1
        and passSession.next_index == 1,
    ('status=%s index=%s next=%s'):format(
        tostring(passResult.status), tostring(passResult.index),
        tostring(passSession.next_index)))

local legSession = newSession()
local legResult = IdentityExam.Checkpoint(legSession, cp1.x, cp1.y, cp1.z, clock + 5)
check('checkpoint_min_leg_is_teleport',
    legResult.status == 'fail' and legResult.reason == 'teleport'
        and legSession.status == 'failed',
    ('status=%s reason=%s'):format(
        tostring(legResult.status), tostring(legResult.reason)))

local timeoutSession = newSession()
local timeoutResult = IdentityExam.Checkpoint(
    timeoutSession, cp1.x, cp1.y, cp1.z, clock + rules.total_time_seconds + 1)
check('checkpoint_total_timeout',
    timeoutResult.status == 'fail' and timeoutResult.reason == 'timeout'
        and timeoutSession.status == 'failed',
    ('status=%s reason=%s'):format(
        tostring(timeoutResult.status), tostring(timeoutResult.reason)))

local teleportSession = newSession({
    last_sample = { x = cp1.x - 200, y = cp1.y, z = cp1.z, at = clock + 9 },
})
local teleportResult = IdentityExam.Checkpoint(
    teleportSession, cp1.x, cp1.y, cp1.z, clock + 10)
check('checkpoint_teleport_speed',
    teleportResult.status == 'fail' and teleportResult.reason == 'teleport'
        and teleportSession.status == 'failed',
    ('status=%s reason=%s speed=%s'):format(
        tostring(teleportResult.status), tostring(teleportResult.reason),
        tostring(teleportResult.speed)))

check('checkpoint_records_speed',
    type(passSession.last_sample) == 'table'
        and passSession.last_sample.speed > 0
        and passSession.last_sample.speed < rules.max_speed,
    ('speed=%s'):format(tostring(passSession.last_sample and passSession.last_sample.speed)))

-- ==============================================================
-- 3. 纯函数：Finish 降落判定
-- ==============================================================

local incompleteSession = newSession()
local incompleteResult = IdentityExam.Finish(incompleteSession, clock + 100)
check('finish_route_incomplete_none',
    incompleteResult.status == 'none' and incompleteResult.reason == 'route_incomplete',
    ('status=%s reason=%s'):format(
        tostring(incompleteResult.status), tostring(incompleteResult.reason)))

local landing = rules.landing
local hardSession = newSession({
    next_index = #rules.checkpoints,
    last_sample = {
        x = landing.x, y = landing.y, z = landing.z,
        at = clock + 100, speed = rules.landing_speed + 5,
    },
})
local hardResult = IdentityExam.Finish(hardSession, clock + 100)
check('finish_landing_hard',
    hardResult.status == 'fail' and hardResult.reason == 'landing_hard'
        and hardSession.status == 'failed',
    ('status=%s reason=%s'):format(
        tostring(hardResult.status), tostring(hardResult.reason)))

local outsideLandingSession = newSession({
    next_index = #rules.checkpoints,
    last_sample = {
        x = landing.x + rules.landing_radius + 100, y = landing.y, z = landing.z,
        at = clock + 100, speed = 1,
    },
})
local outsideLandingResult = IdentityExam.Finish(outsideLandingSession, clock + 100)
check('finish_outside_landing_none',
    outsideLandingResult.status == 'none'
        and outsideLandingResult.reason == 'outside_landing'
        and outsideLandingSession.landing_since == nil,
    ('status=%s reason=%s'):format(
        tostring(outsideLandingResult.status), tostring(outsideLandingResult.reason)))

local holdSession = newSession({
    next_index = #rules.checkpoints,
    last_sample = {
        x = landing.x, y = landing.y, z = landing.z,
        at = clock + 300, speed = 5,
    },
})
local holdStart = IdentityExam.Finish(holdSession, clock + 300)
local holdPass = IdentityExam.Finish(holdSession, clock + 300 + rules.landing_hold_seconds)
check('finish_pass_after_hold',
    holdStart.status == 'none' and holdStart.reason == 'landing_hold'
        and holdPass.status == 'pass'
        and holdSession.status == 'passed',
    ('start=%s pass=%s status=%s'):format(
        tostring(holdStart.status), tostring(holdPass.status),
        tostring(holdSession.status)))

local finishTimeoutSession = newSession({
    next_index = #rules.checkpoints,
    last_sample = {
        x = landing.x, y = landing.y, z = landing.z,
        at = clock + 100, speed = 1,
    },
})
local finishTimeout = IdentityExam.Finish(
    finishTimeoutSession, clock + rules.total_time_seconds + 1)
check('finish_total_timeout',
    finishTimeout.status == 'fail' and finishTimeout.reason == 'timeout',
    ('status=%s reason=%s'):format(
        tostring(finishTimeout.status), tostring(finishTimeout.reason)))

-- ==============================================================
-- 4. 纯函数：证据形状
-- ==============================================================

local shapeOk = IdentityExam.ValidateEvidenceShape(
    'exam:flt-IDSAME-1790000000-abcd:IDSAME', 'CIDSAME')
check('evidence_shape_accepts', shapeOk == true, tostring(shapeOk))

check('evidence_shape_rejects_wrong_tail',
    IdentityExam.ValidateEvidenceShape(
        'exam:flt-IDSAME-1790000000-abcd:WRONG', 'CIDSAME') == false,
    'tail mismatch must be rejected')

check('evidence_shape_rejects_bad_prefix',
    IdentityExam.ValidateEvidenceShape(
        'certificates:grant:pilot:IDSAME', 'CIDSAME') == false,
    'non-exam ref must be rejected')

check('evidence_shape_rejects_malformed',
    IdentityExam.ValidateEvidenceShape(nil, 'CIDSAME') == false
        and IdentityExam.ValidateEvidenceShape('', 'CIDSAME') == false
        and IdentityExam.ValidateEvidenceShape('exam:abc', 'CIDSAME') == false
        and IdentityExam.ValidateEvidenceShape('exam:flt-x:IDSAME', nil) == false,
    'nil/empty/malformed must be rejected')

-- ==============================================================
-- 5. 运行时会话：Start / Checkpoint / Abort / ValidateEvidence
-- ==============================================================

local examId, sessionToken = IdentityExam.Start(8, 'CIDNEW')
local startedSession = IdentityExam.Sessions[examId]
check('runtime_start_creates_session',
    type(examId) == 'string'
        and examId:match('^flt%-CIDNEW%-%d+%-%x%x%x%x$') ~= nil
        and type(sessionToken) == 'string' and #sessionToken == 32
        and sessionToken:match('^%x+$') ~= nil
        and type(startedSession) == 'table'
        and startedSession.status == 'active'
        and startedSession.next_index == 0
        and startedSession.source == 8,
    ('exam=%s token=%s status=%s'):format(
        tostring(examId), tostring(sessionToken),
        tostring(startedSession and startedSession.status)))

local startAudit = lastAudit('identity.exam.start')
check('runtime_start_audit_no_citizenid',
    startAudit ~= nil
        and startAudit.context ~= nil
        and startAudit.context:find('CIDNEW', 1, true) == nil,
    startAudit and tostring(startAudit.context) or 'missing start audit')

local rateOk, rateDetail = IdentityExam.Start(8, 'CIDNEW')
check('runtime_start_rate_limited',
    rateOk == false and rateDetail == 'rate_limited',
    ('ok=%s detail=%s'):format(tostring(rateOk), tostring(rateDetail)))

clock = clock + 11
local duplicateOk, duplicateDetail = IdentityExam.Start(8, 'CIDNEW')
check('runtime_start_duplicate_active',
    duplicateOk == false and duplicateDetail == 'exam_active',
    ('ok=%s detail=%s'):format(tostring(duplicateOk), tostring(duplicateDetail)))

putRow('CIDHOLD', 'air.fixed', 'active', 'ref-hold')
local holdOk, holdDetail = IdentityExam.Start(10, 'CIDHOLD')
check('runtime_start_rejects_active_qual',
    holdOk == false and holdDetail == 'already_qualified',
    ('ok=%s detail=%s'):format(tostring(holdOk), tostring(holdDetail)))

putRow('CIDREVK', 'air.fixed', 'revoked', 'ref-revoked')
local revokedStartOk, revokedStartDetail = IdentityExam.Start(11, 'CIDREVK')
check('runtime_start_rejects_revoked_qual',
    revokedStartOk == false and revokedStartDetail == 'qual_needs_reinstate',
    ('ok=%s detail=%s'):format(
        tostring(revokedStartOk), tostring(revokedStartDetail)))

-- 容量：当前 1 场活跃 + 9 场伪造活跃 = 10，Start 必须拒绝。
for index = 1, 9 do
    putSession(('flt-CAP%03d-%d-cafe'):format(index, clock), 'CIDCAP' .. index, 'active')
end
local capacityOk, capacityDetail = IdentityExam.Start(9, 'CIDNINE')
check('runtime_start_capacity',
    capacityOk == false and capacityDetail == 'exam_capacity',
    ('ok=%s detail=%s'):format(tostring(capacityOk), tostring(capacityDetail)))

local firstCheckpoint, firstDetail = IdentityExam.Checkpoint(
    examId, cp1.x - 500, cp1.y, cp1.z)
local secondCheckpoint, secondDetail = IdentityExam.Checkpoint(
    examId, cp1.x - 500, cp1.y, cp1.z)
check('runtime_checkpoint_rate_limited',
    firstCheckpoint == 'active' and secondCheckpoint == nil
        and secondDetail == 'rate_limited',
    ('first=%s second=%s detail=%s'):format(
        tostring(firstCheckpoint), tostring(secondCheckpoint), tostring(secondDetail)))

connected[8] = false
clock = clock + 2
local dropCheckpoint, dropDetail = IdentityExam.Checkpoint(
    examId, cp1.x - 500, cp1.y, cp1.z)
check('runtime_checkpoint_disconnect',
    dropCheckpoint == 'failed' and dropDetail == 'disconnect'
        and startedSession.status == 'failed'
        and startedSession.fail_reason == 'disconnect',
    ('status=%s detail=%s session=%s'):format(
        tostring(dropCheckpoint), tostring(dropDetail),
        tostring(startedSession.status)))

local abortExamId = IdentityExam.Start(9, 'CIDNINE')
local abortOk, abortDetail = IdentityExam.Abort(abortExamId, 'player_abort')
check('runtime_abort_writes_audit',
    abortOk == true and abortDetail == 'player_abort'
        and IdentityExam.Sessions[abortExamId].status == 'aborted'
        and lastAudit('identity.exam.abort') ~= nil,
    ('ok=%s detail=%s audit=%s'):format(
        tostring(abortOk), tostring(abortDetail),
        tostring(lastAudit('identity.exam.abort') ~= nil)))

local passedExamId = 'flt-IDSAME-1790000000-abcd'
putSession(passedExamId, 'CIDSAME', 'active')
local passedRef = 'exam:' .. passedExamId .. ':IDSAME'
local notPassedOk, notPassedDetail = IdentityExam.ValidateEvidence(passedRef, 'CIDSAME')
IdentityExam.Sessions[passedExamId].status = 'passed'
local passedOk, passedDetail = IdentityExam.ValidateEvidence(passedRef, 'CIDSAME')
check('runtime_validate_requires_passed',
    notPassedOk == false and notPassedDetail == 'exam_not_passed'
        and passedOk == true and passedDetail == 'ok',
    ('before=%s/%s after=%s/%s'):format(
        tostring(notPassedOk), tostring(notPassedDetail),
        tostring(passedOk), tostring(passedDetail)))

local mismatchOk, mismatchDetail = IdentityExam.ValidateEvidence(passedRef, 'XXIDSAME')
check('runtime_validate_owner_mismatch',
    mismatchOk == false and mismatchDetail == 'exam_owner_mismatch',
    ('ok=%s detail=%s'):format(tostring(mismatchOk), tostring(mismatchDetail)))

local droppedExamId = 'flt-DROP-1'
putSession(droppedExamId, 'CIDSAME', 'active', 7)
source = 7
handlers['playerDropped']()
check('runtime_player_dropped_fails_session',
    IdentityExam.Sessions[droppedExamId].status == 'failed'
        and IdentityExam.Sessions[droppedExamId].fail_reason == 'disconnect',
    ('status=%s reason=%s'):format(
        tostring(IdentityExam.Sessions[droppedExamId].status),
        tostring(IdentityExam.Sessions[droppedExamId].fail_reason)))

local stopExamId = 'flt-STOP-1'
putSession(stopExamId, 'CIDSAME', 'active', 7)
handlers['onResourceStop']('core-identity')
check('runtime_resource_stop_expires_session',
    IdentityExam.Sessions[stopExamId].status == 'expired'
        and IdentityExam.Sessions[stopExamId].fail_reason == 'resource_stop'
        and lastAudit('identity.exam.expire') ~= nil,
    ('status=%s reason=%s'):format(
        tostring(IdentityExam.Sessions[stopExamId].status),
        tostring(IdentityExam.Sessions[stopExamId].fail_reason)))

-- ==============================================================
-- 6. Grant 首次发照闸门
-- ==============================================================

local function evidenceRef(examIdValue, citizenid)
    return ('exam:%s:%s'):format(examIdValue, citizenid:sub(-6))
end

convars.pilot_exam_required = 0
local flagOffOk, flagOffDetail = IdentityQualification.Grant(
    'CIDG000', 'air.fixed', 'cityhall')
check('gate_flag_off_allows_first',
    flagOffOk == true and flagOffDetail == 'active'
        and findRow('CIDG000', 'air.fixed') ~= nil,
    ('ok=%s detail=%s'):format(tostring(flagOffOk), tostring(flagOffDetail)))

convars.pilot_exam_required = 1
local missingOk, missingDetail = IdentityQualification.Grant(
    'CIDG001', 'air.fixed', 'cityhall')
check('gate_flag_on_missing_evidence_rejected',
    missingOk == false and missingDetail == 'exam_required'
        and findRow('CIDG001', 'air.fixed') == nil,
    ('ok=%s detail=%s row=%s'):format(
        tostring(missingOk), tostring(missingDetail),
        tostring(findRow('CIDG001', 'air.fixed') ~= nil)))

local unpassedExamId = 'flt-IDG002-1790000000-aa02'
putSession(unpassedExamId, 'CIDG002', 'active')
local unpassedOk, unpassedDetail = IdentityQualification.Grant(
    'CIDG002', 'air.fixed', 'cityhall', nil, nil, evidenceRef(unpassedExamId, 'CIDG002'))
check('gate_flag_on_unpassed_exam_rejected',
    unpassedOk == false and unpassedDetail == 'exam_required'
        and findRow('CIDG002', 'air.fixed') == nil,
    ('ok=%s detail=%s row=%s'):format(
        tostring(unpassedOk), tostring(unpassedDetail),
        tostring(findRow('CIDG002', 'air.fixed') ~= nil)))

local passedExam = 'flt-IDG003-1790000000-aa03'
putSession(passedExam, 'CIDG003', 'passed')
local gatePassedRef = evidenceRef(passedExam, 'CIDG003')
local gatePassedOk, gatePassedDetail = IdentityQualification.Grant(
    'CIDG003', 'air.fixed', 'cityhall', nil, nil, gatePassedRef)
local gatePassedRow = findRow('CIDG003', 'air.fixed')
check('gate_flag_on_passed_exam_allowed',
    gatePassedOk == true and gatePassedDetail == 'active'
        and gatePassedRow ~= nil
        and gatePassedRow.status == 'active'
        and gatePassedRow.evidence_ref == gatePassedRef,
    ('ok=%s detail=%s evidence=%s'):format(
        tostring(gatePassedOk), tostring(gatePassedDetail),
        tostring(gatePassedRow and gatePassedRow.evidence_ref)))

local adminOk, adminDetail = IdentityQualification.Grant(
    'CIDG005', 'air.fixed', 'admin:console')
local bypassAudit = lastAudit('identity.exam.bypass')
check('gate_flag_on_admin_bypass_allows',
    adminOk == true and adminDetail == 'active'
        and findRow('CIDG005', 'air.fixed') ~= nil
        and bypassAudit ~= nil,
    ('ok=%s detail=%s audit=%s'):format(
        tostring(adminOk), tostring(adminDetail), tostring(bypassAudit ~= nil)))

check('gate_admin_bypass_audit_has_no_citizenid',
    bypassAudit ~= nil
        and bypassAudit.context ~= nil
        and bypassAudit.context:find('CIDG005', 1, true) == nil,
    bypassAudit and tostring(bypassAudit.context) or 'missing bypass audit')

putRow('CIDG006', 'air.fixed', 'active', 'ref-held')
local heldOk, heldDetail = IdentityQualification.Grant(
    'CIDG006', 'air.fixed', 'certificates')
check('gate_flag_on_held_reissue_not_exam_required',
    heldOk == false and heldDetail == 'already_active'
        and findRow('CIDG006', 'air.fixed').ref == 'ref-held',
    ('ok=%s detail=%s ref=%s'):format(
        tostring(heldOk), tostring(heldDetail),
        tostring(findRow('CIDG006', 'air.fixed').ref)))

putRow('CIDG007', 'air.fixed', 'revoked', 'ref-revoked-grant')
local revokedGrantOk, revokedGrantDetail = IdentityQualification.Grant(
    'CIDG007', 'air.fixed', 'certificates')
check('gate_flag_on_revoked_grant_use_reinstate',
    revokedGrantOk == false and revokedGrantDetail == 'use_reinstate'
        and findRow('CIDG007', 'air.fixed').status == 'revoked',
    ('ok=%s detail=%s status=%s'):format(
        tostring(revokedGrantOk), tostring(revokedGrantDetail),
        tostring(findRow('CIDG007', 'air.fixed').status)))

local reinstateOk, reinstateDetail = IdentityQualification.Reinstate(
    'CIDG007', 'air.fixed', 'police', 'ref-reinstate', 'reinstate-evidence')
check('gate_flag_on_revoked_reinstate_allowed',
    reinstateOk == true and reinstateDetail == 'active'
        and findRow('CIDG007', 'air.fixed').status == 'active',
    ('ok=%s detail=%s'):format(tostring(reinstateOk), tostring(reinstateDetail)))

local otherOk, otherDetail = IdentityQualification.Grant(
    'CIDG008', 'drive.light', 'cityhall')
check('gate_flag_on_other_qual_ungated',
    otherOk == true and otherDetail == 'active',
    ('ok=%s detail=%s'):format(tostring(otherOk), tostring(otherDetail)))

local ordinaryOk, ordinaryDetail = IdentityQualification.Grant(
    'CIDG009', 'air.fixed', 'police')
check('gate_flag_on_ordinary_issuer_gated',
    ordinaryOk == false and ordinaryDetail == 'exam_required'
        and findRow('CIDG009', 'air.fixed') == nil,
    ('ok=%s detail=%s'):format(tostring(ordinaryOk), tostring(ordinaryDetail)))

local ownerExam = 'flt-IDG00A-1790000000-aa0a'
putSession(ownerExam, 'CIDG00A', 'passed')
local ownerOk, ownerDetail = IdentityQualification.Grant(
    'XXIDG00A', 'air.fixed', 'cityhall', nil, nil, evidenceRef(ownerExam, 'XXIDG00A'))
check('gate_flag_on_passed_evidence_owner_mismatch',
    ownerOk == false and ownerDetail == 'exam_required'
        and findRow('XXIDG00A', 'air.fixed') == nil,
    ('ok=%s detail=%s'):format(tostring(ownerOk), tostring(ownerDetail)))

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
