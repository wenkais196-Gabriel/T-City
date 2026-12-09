-- server/exam.lua — S9a（#653）飞行员首次发照考试：服务端权威会话 + 证据校验
--
-- 上半部分是纯函数（不碰 DB、不注册事件），lua5.4 可以直接加载：
--   * ValidateRules(rules)                规则常量自检
--   * Checkpoint(session, x, y, z, now)   单次采样判定：顺序/半径/时间窗/teleport
--   * Finish(session, now)                降落判定：降落区/速度/保持时间
--   * ValidateEvidence(ref, citizenid)    证据形状：exam:<exam_id>:<cid 尾 6>
--   * ValidateEvidenceShape 是它的别名（运行时装上后 ValidateEvidence 会再叠
--     “会话必须 passed”，纯形状检查留给探针直接调用）
--
-- 下半部分（Db / IdentityCore / 事件运行时存在时）才是会话服务：
--   * Start(source, citizenid)            建会话（限流：10s/人、最多 10 场）
--   * Get(sessionId)                      读会话
--   * Checkpoint(sessionId, x, y, z)      采样入口（限流：1s/会话）
--   * Abort(sessionId, reason)            主动中止
--   * ValidateEvidence(ref, citizenid)    形状 + 会话 passed/归属
--   * AuditBypass(citizenid, qualId, issuer)  管理 issuer 旁路的专用审计
--
-- 口径：
--   * 判定只信服务端采样；没有“客户端上报 passed”的事件，S9b 也不许加；
--   * 会话只放内存，不新增表；resource stop/断线/超时都写 authority_audit 终止事件；
--   * 审计 context 只放枚举/尾号/原因，不放 citizenid/姓名；citizenid 只进
--     authority_audit.actor_citizenid 既有列。

IdentityExam = IdentityExam or {}
IdentityExam.Sessions = IdentityExam.Sessions or {}

-- ==============================================================
-- 纯函数区（裸 lua5.4 探针加载到这里为止）
-- ==============================================================

local function currentRules()
    if type(Config) == 'table' and type(Config.Exam) == 'table' then
        return Config.Exam
    end
    return nil
end

local function finiteNumber(value)
    return type(value) == 'number'
        and value == value
        and value ~= math.huge
        and value ~= -math.huge
end

local function horizontalDistance(ax, ay, bx, by)
    local dx, dy = ax - bx, ay - by
    return math.sqrt(dx * dx + dy * dy)
end

local function distance3d(ax, ay, az, bx, by, bz)
    local dx, dy, dz = ax - bx, ay - by, az - bz
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local REQUIRED_RULE_NUMBERS = {
    'checkpoint_radius',
    'checkpoint_vertical_tolerance',
    'min_leg_seconds',
    'total_time_seconds',
    'max_speed',
    'landing_radius',
    'landing_vertical_tolerance',
    'landing_speed',
    'landing_hold_seconds',
}

---规则常量自检。返回 true 或 false, reason。
---@param rules table|nil
---@return boolean ok, string|nil reason
function IdentityExam.ValidateRules(rules)
    if type(rules) ~= 'table' then
        return false, 'rules_missing'
    end
    if type(rules.qual_id) ~= 'string' or rules.qual_id == '' then
        return false, 'bad_qual_id'
    end
    if type(rules.required_convar) ~= 'string' or rules.required_convar == '' then
        return false, 'bad_convar'
    end
    for _, key in ipairs(REQUIRED_RULE_NUMBERS) do
        if not finiteNumber(rules[key]) or rules[key] <= 0 then
            return false, ('bad_%s'):format(key)
        end
    end
    if type(rules.checkpoints) ~= 'table' or #rules.checkpoints == 0 then
        return false, 'bad_checkpoints'
    end
    for index, point in ipairs(rules.checkpoints) do
        if type(point) ~= 'table'
            or not finiteNumber(point.x)
            or not finiteNumber(point.y)
            or not finiteNumber(point.z) then
            return false, ('bad_checkpoint_%d'):format(index)
        end
    end
    local landing = rules.landing
    if type(landing) ~= 'table'
        or not finiteNumber(landing.x)
        or not finiteNumber(landing.y)
        or not finiteNumber(landing.z) then
        return false, 'bad_landing'
    end
    return true
end

---单次采样判定。成功推进 `session.next_index` / `session.last_sample`；
---终态直接写 `session.status` / `session.fail_reason`，由运行时负责审计。
---@param session table|nil
---@param x number
---@param y number
---@param z number
---@param now number|nil
---@return table result { status = 'none'|'checkpoint_passed'|'fail', reason?, index? }
function IdentityExam.Checkpoint(session, x, y, z, now)
    local rules = currentRules()
    if type(session) ~= 'table' or session.status ~= 'active' then
        return { status = 'none', reason = 'inactive' }
    end
    if not rules then
        return { status = 'fail', reason = 'rules_missing' }
    end
    if not finiteNumber(x) or not finiteNumber(y) or not finiteNumber(z) then
        return { status = 'none', reason = 'bad_sample' }
    end

    local at = finiteNumber(now) and now or os.time()
    local startedAt = finiteNumber(session.started_at) and session.started_at or at

    -- 总时间窗是硬失败：不能靠“一直在天上飞”规避。
    if at - startedAt > rules.total_time_seconds then
        session.status = 'failed'
        session.fail_reason = 'timeout'
        return { status = 'fail', reason = 'timeout' }
    end

    -- 相邻采样速度：服务端只信自己采到的坐标差，不读客户端速度。
    local previous = session.last_sample
    local speed = 0
    if type(previous) == 'table' and finiteNumber(previous.at) then
        local elapsed = at - previous.at
        if elapsed > 0 then
            local travelled = distance3d(x, y, z, previous.x, previous.y, previous.z)
            speed = travelled / elapsed
            if speed > rules.max_speed then
                session.last_sample = { x = x, y = y, z = z, at = at, speed = speed }
                session.status = 'failed'
                session.fail_reason = 'teleport'
                return { status = 'fail', reason = 'teleport', speed = speed }
            end
        end
    end
    session.last_sample = { x = x, y = y, z = z, at = at, speed = speed }

    local checkpoints = rules.checkpoints
    local index = tonumber(session.next_index) or 0
    if index < 0 then
        index = 0
    end
    if index >= #checkpoints then
        return { status = 'none', reason = 'route_complete' }
    end

    -- 顺序：只认 next_index 对应的下一个检查点；先到后面的圈不推进。
    local checkpoint = checkpoints[index + 1]
    local horizontal = horizontalDistance(x, y, checkpoint.x, checkpoint.y)
    if horizontal > rules.checkpoint_radius
        or math.abs(z - checkpoint.z) > rules.checkpoint_vertical_tolerance then
        return { status = 'none' }
    end

    local lastCheckpointAt = finiteNumber(session.last_checkpoint_at)
        and session.last_checkpoint_at or startedAt
    if at - lastCheckpointAt < rules.min_leg_seconds then
        session.status = 'failed'
        session.fail_reason = 'teleport'
        return {
            status = 'fail',
            reason = 'teleport',
            leg_seconds = at - lastCheckpointAt,
        }
    end

    session.next_index = index + 1
    session.last_checkpoint_at = at
    return { status = 'checkpoint_passed', index = index + 1 }
end

---降落判定：3 个检查点都过了之后由运行时逐采样调用。
---@param session table|nil
---@param now number|nil
---@return table result { status = 'none'|'pass'|'fail', reason?, duration_s?, speed? }
function IdentityExam.Finish(session, now)
    if type(session) ~= 'table' or session.status ~= 'active' then
        return { status = 'none', reason = 'inactive' }
    end

    local at = finiteNumber(now) and now or os.time()
    local startedAt = finiteNumber(session.started_at) and session.started_at or at
    local rules = currentRules()
    if not rules then
        session.status = 'failed'
        session.fail_reason = 'rules_missing'
        return { status = 'fail', reason = 'rules_missing' }
    end

    local index = tonumber(session.next_index) or 0
    if index < #rules.checkpoints then
        return { status = 'none', reason = 'route_incomplete' }
    end
    if at - startedAt > rules.total_time_seconds then
        session.status = 'failed'
        session.fail_reason = 'timeout'
        return { status = 'fail', reason = 'timeout' }
    end

    local sample = session.last_sample
    if type(sample) ~= 'table' or not finiteNumber(sample.x) then
        return { status = 'none', reason = 'no_sample' }
    end

    local landing = rules.landing
    if horizontalDistance(sample.x, sample.y, landing.x, landing.y) > rules.landing_radius
        or math.abs(sample.z - landing.z) > rules.landing_vertical_tolerance then
        session.landing_since = nil
        return { status = 'none', reason = 'outside_landing' }
    end

    local speed = finiteNumber(sample.speed) and sample.speed or 0
    if speed > rules.landing_speed then
        session.landing_since = nil
        session.status = 'failed'
        session.fail_reason = 'landing_hard'
        return { status = 'fail', reason = 'landing_hard', speed = speed }
    end

    if not finiteNumber(session.landing_since) then
        session.landing_since = at
    end
    local held = at - session.landing_since
    if held >= rules.landing_hold_seconds then
        session.status = 'passed'
        session.fail_reason = nil
        return { status = 'pass', duration_s = at - startedAt, speed = speed }
    end
    return { status = 'none', reason = 'landing_hold', hold_seconds = held }
end

---证据形状：`exam:<exam_id>:<citizenid 尾 6>`。
---只做形状/归属形状校验，不查会话；运行时版本会再要求会话 passed。
---@param ref any
---@param citizenid any
---@return boolean
function IdentityExam.ValidateEvidence(ref, citizenid)
    if type(ref) ~= 'string' or type(citizenid) ~= 'string' or citizenid == '' then
        return false
    end
    local examId, tail = ref:match('^exam:([%w%-_]+):([%w]+)$')
    if not examId or #examId == 0 or #examId > 48 then
        return false
    end
    return tail == citizenid:sub(-6)
end

-- 运行时会把同名函数替换成“形状 + 会话 passed”；纯形状留给探针。
IdentityExam.ValidateEvidenceShape = IdentityExam.ValidateEvidence

-- ==============================================================
-- 运行时区（裸 lua5.4 探针没有 Db / 事件函数，到此为止）
-- ==============================================================

if type(Db) ~= 'table'
    or type(IdentityCore) ~= 'table'
    or type(AddEventHandler) ~= 'function'
    or type(GetCurrentResourceName) ~= 'function' then
    return
end

local QBCore = nil
if type(exports) == 'table' and type(exports['qb-core']) == 'table' then
    local resolved, core = pcall(function()
        return exports['qb-core']:GetCoreObject()
    end)
    if resolved then
        QBCore = core
    end
end

local START_COOLDOWN_SECONDS = 10
local CHECKPOINT_COOLDOWN_SECONDS = 1
local MAX_ACTIVE_SESSIONS = 10
local FINISHED_SESSION_TTL = 3600
local AUDIT_REASON_LIMIT = 64

local auditSequence = 0
local startCooldowns = {}

local SQL_AUDIT = [[
INSERT IGNORE INTO `authority_audit`
    (`ref`, `actor_citizenid`, `verb`, `target_type`, `target_id`,
     `decision`, `reason`, `context_json`)
VALUES (?, ?, ?, 'qualification', ?, ?, ?, ?)
]]

-- 审计 context 白名单：只允许枚举/尾号/原因，citizenid 不进来。
local CONTEXT_KEYS = {
    qual_id = true,
    exam_tail = true,
    result = true,
    reason = true,
    issuer = true,
}

local function truncateText(value, limit)
    if type(value) ~= 'string' then
        return nil
    end
    value = value:match('^%s*(.-)%s*$')
    if value == '' then
        return nil
    end
    if #value > limit then
        return value:sub(1, limit)
    end
    return value
end

local function sanitizeContext(values)
    local context = {}
    if type(values) ~= 'table' then
        return context
    end
    for key, value in pairs(values) do
        if CONTEXT_KEYS[key] == true then
            if type(value) == 'number' then
                context[key] = value
            elseif value ~= nil then
                context[key] = tostring(value):sub(1, 64)
            end
        end
    end
    return context
end

local function examTail(examId)
    if type(examId) ~= 'string' or #examId < 4 then
        return 'unknown'
    end
    return examId:sub(-4)
end

---写一条考试事件审计。返回 false 只代表审计没写成，调用方决定是否阻断。
local function writeExamAudit(verb, decision, reason, session)
    if type(IdentityCore.AuditRef) ~= 'function'
        or type(json) ~= 'table'
        or type(json.encode) ~= 'function' then
        return false
    end
    auditSequence = auditSequence + 1
    local examId = type(session) == 'table' and session.exam_id or 'none'
    local eventName = tostring(verb):match('([%w_]+)$') or 'event'
    local ref = IdentityCore.AuditRef(
        'exam', examId, eventName, os.time(), auditSequence)
    local rules = currentRules()
    local context = sanitizeContext({
        qual_id = (type(session) == 'table' and session.qual_id)
            or (rules and rules.qual_id)
            or 'air.fixed',
        exam_tail = examTail(examId),
        -- result 是事件语义（start/pass/fail/abort/expire）；
        -- decision 列另存 info/allow/deny。
        result = eventName,
        reason = truncateText(reason, AUDIT_REASON_LIMIT) or 'unknown',
    })
    local actor = type(session) == 'table' and session.citizenid or nil
    local targetId = type(session) == 'table' and session.qual_id or nil
    local _, err = Db.Update(SQL_AUDIT, {
        ref,
        actor,
        tostring(verb),
        targetId,
        tostring(decision),
        context.reason,
        json.encode(context),
    })
    return err == nil
end

---管理/发证机关（issuer 以 admin 开头）首次发照的旁路审计。
---由 qualification.lua 的 Grant 闸门调用；context 只有 qual_id/issuer。
---@param citizenid string
---@param qualId string
---@param issuer string
---@return boolean ok
function IdentityExam.AuditBypass(citizenid, qualId, issuer)
    if type(IdentityCore.AuditRef) ~= 'function'
        or type(json) ~= 'table'
        or type(json.encode) ~= 'function' then
        return false
    end
    auditSequence = auditSequence + 1
    local ref = IdentityCore.AuditRef(
        'exam', tostring(qualId), 'bypass', os.time(), auditSequence)
    local _, err = Db.Update(SQL_AUDIT, {
        ref,
        citizenid,
        'identity.exam.bypass',
        tostring(qualId),
        'allow',
        'admin_bypass',
        json.encode(sanitizeContext({
            qual_id = tostring(qualId),
            issuer = truncateText(issuer, AUDIT_REASON_LIMIT) or 'admin',
        })),
    })
    return err == nil
end

local function normalizeCitizenId(value)
    if type(value) ~= 'string' then
        return nil
    end
    value = value:match('^%s*(.-)%s*$')
    if value == '' or #value > 11 then
        return nil
    end
    return value
end

local function resolveExamPlayer(source)
    if QBCore and type(QBCore.Functions) == 'table'
        and type(QBCore.Functions.GetPlayer) == 'function' then
        return QBCore.Functions.GetPlayer(source)
    end
    return nil
end

local function sourceConnected(source)
    if type(GetPlayerName) == 'function' then
        return GetPlayerName(source) ~= nil
    end
    return true
end

local randomSeeded = false
local function ensureRandomSeed()
    if randomSeeded then
        return
    end
    randomSeeded = true
    local seed = os.time()
    if type(os.clock) == 'function' then
        seed = seed + math.floor(os.clock() * 1000)
    end
    math.randomseed(seed)
end

local function randomHex(bytes)
    ensureRandomSeed()
    local parts = {}
    for index = 1, bytes do
        parts[#parts + 1] = ('%02x'):format(math.random(0, 255))
    end
    return table.concat(parts)
end

local function makeExamId(citizenid, now)
    return ('flt-%s-%d-%s'):format(citizenid:sub(-6), now, randomHex(2))
end

local function pruneFinishedSessions(now)
    for examId, session in pairs(IdentityExam.Sessions) do
        if session.status ~= 'active' then
            local endedAt = finiteNumber(session.finished_at)
                and session.finished_at or session.started_at
            if finiteNumber(endedAt) and now - endedAt > FINISHED_SESSION_TTL then
                IdentityExam.Sessions[examId] = nil
            end
        end
    end
end

local function activeSessionCount(citizenid)
    local count = 0
    for _, session in pairs(IdentityExam.Sessions) do
        if session.status == 'active' then
            if session.citizenid == citizenid then
                return nil, 'exam_active'
            end
            count = count + 1
        end
    end
    return count, nil
end

---创建考试会话。调用方（S9b 的航校 NPC）必须先完成距离/收费校验；
---本函数只负责限流、绑定与审计。
---@param source number
---@param citizenid string
---@return string|false examId, string detail
function IdentityExam.Start(source, citizenid)
    source = tonumber(source)
    citizenid = normalizeCitizenId(citizenid)
    if not source or source <= 0 then
        return false, 'bad_source'
    end
    if not citizenid then
        return false, 'bad_citizenid'
    end

    local rules = currentRules()
    if not rules then
        return false, 'exam_unavailable'
    end
    local valid, ruleError = IdentityExam.ValidateRules(rules)
    if not valid then
        return false, ruleError or 'bad_rules'
    end

    -- 绑定：玩家在线且 citizenid 必须与传入一致（source 不可被伪造）。
    local player = resolveExamPlayer(source)
    if player then
        local playerCitizenId = type(player.PlayerData) == 'table'
            and player.PlayerData.citizenid or nil
        if playerCitizenId ~= nil and playerCitizenId ~= citizenid then
            return false, 'citizenid_mismatch'
        end
    elseif QBCore and type(QBCore.Functions) == 'table'
        and type(QBCore.Functions.GetPlayer) == 'function' then
        return false, 'player_not_found'
    end

    -- 已有资质（含 held/待恢复）不再开考：考试只负责首次发照的准入。
    if type(IdentityQualification) == 'table'
        and type(IdentityQualification.Get) == 'function' then
        local row, readError = IdentityQualification.Get(citizenid, rules.qual_id)
        if readError then
            return false, 'db_error'
        end
        if type(row) == 'table' then
            if row.status == 'active' then
                return false, 'already_qualified'
            end
            if row.status == 'suspended' or row.status == 'revoked'
                or row.status == 'expired' then
                return false, 'qual_needs_reinstate'
            end
        end
    end

    local now = os.time()
    local lastStart = startCooldowns[citizenid]
    if lastStart and now - lastStart < START_COOLDOWN_SECONDS then
        return false, 'rate_limited'
    end

    pruneFinishedSessions(now)
    local activeCount, duplicate = activeSessionCount(citizenid)
    if duplicate then
        return false, duplicate
    end
    if activeCount >= MAX_ACTIVE_SESSIONS then
        return false, 'exam_capacity'
    end

    local examId = makeExamId(citizenid, now)
    while IdentityExam.Sessions[examId] ~= nil do
        examId = makeExamId(citizenid, now)
    end

    local session = {
        exam_id = examId,
        session_token = randomHex(16),
        citizenid = citizenid,
        source = source,
        qual_id = rules.qual_id,
        started_at = now,
        next_index = 0,
        status = 'active',
        fail_reason = nil,
        last_sample = nil,
        last_checkpoint_at = nil,
        landing_since = nil,
        last_call_at = nil,
        finished_at = nil,
    }
    IdentityExam.Sessions[examId] = session
    startCooldowns[citizenid] = now
    writeExamAudit('identity.exam.start', 'info', 'started', session)
    return examId, session.session_token
end

---@param sessionId string
---@return table|nil
function IdentityExam.Get(sessionId)
    if type(sessionId) ~= 'string' then
        return nil
    end
    return IdentityExam.Sessions[sessionId]
end

local function markFailed(session, reason)
    session.status = 'failed'
    session.fail_reason = reason
    session.finished_at = os.time()
    writeExamAudit('identity.exam.fail', 'deny', reason, session)
end

-- 运行时 Checkpoint 同名覆盖纯函数；先保存纯函数，内部按 session 调用。
local pureCheckpoint = IdentityExam.Checkpoint

---采样入口。第一个参数是 table 时走纯函数（探针直接喂 session）；
---是字符串时走运行时会话（服务端采样线程按 exam_id 调用）。
---返回 status, detail：
---   'active',    { checkpoint = n } | nil
---   'passed',    { duration_s = n, speed = n }
---   'failed',    reason
---   nil,         'not_found' | 'rate_limited' | <terminal status>
---@param sessionOrId table|string
---@param x number
---@param y number
---@param z number
---@param now number|nil 仅纯函数签名使用
---@return string|nil status, table|string|nil detail
function IdentityExam.Checkpoint(sessionOrId, x, y, z, nowOrNil)
    if type(sessionOrId) == 'table' then
        return pureCheckpoint(sessionOrId, x, y, z, nowOrNil)
    end
    local sessionId = sessionOrId
    local session = IdentityExam.Sessions[sessionId]
    if type(session) ~= 'table' then
        return nil, 'not_found'
    end
    if session.status ~= 'active' then
        return nil, session.status
    end
    local rules = currentRules()
    if not rules then
        return nil, 'exam_unavailable'
    end

    local at = os.time()
    if finiteNumber(session.last_call_at)
        and at - session.last_call_at < CHECKPOINT_COOLDOWN_SECONDS then
        return nil, 'rate_limited'
    end
    session.last_call_at = at

    -- 断线/换 source 即失效：旧 source 不再对应在线玩家。
    if not sourceConnected(session.source) then
        markFailed(session, 'disconnect')
        return 'failed', 'disconnect'
    end

    local result = pureCheckpoint(session, x, y, z, at)
    if result.status == 'fail' then
        markFailed(session, result.reason or 'failed')
        return 'failed', result.reason or 'failed'
    end
    if result.status == 'checkpoint_passed' then
        return 'active', { checkpoint = result.index }
    end

    local nextIndex = tonumber(session.next_index) or 0
    if nextIndex >= #rules.checkpoints then
        local finished = IdentityExam.Finish(session, at)
        if finished.status == 'pass' then
            session.finished_at = os.time()
            writeExamAudit('identity.exam.pass', 'allow', 'passed', session)
            return 'passed', {
                duration_s = finished.duration_s,
                speed = finished.speed,
            }
        end
        if finished.status == 'fail' then
            markFailed(session, finished.reason or 'failed')
            return 'failed', finished.reason or 'failed'
        end
    end
    return 'active', nil
end

local ABORT_REASONS = {
    aborted = true,
    player = true,
    player_abort = true,
    resource_stop = true,
    disconnect = true,
    superseded = true,
    vehicle_lost = true,
}

---主动中止会话。reason 只允许白名单枚举，其余落 'aborted'。
---@param sessionId string
---@param reason string|nil
---@return boolean ok, string detail
function IdentityExam.Abort(sessionId, reason)
    local session = IdentityExam.Sessions[sessionId]
    if type(session) ~= 'table' then
        return false, 'not_found'
    end
    if session.status ~= 'active' then
        return false, session.status
    end
    local normalized = type(reason) == 'string' and reason:lower() or 'aborted'
    if ABORT_REASONS[normalized] ~= true then
        normalized = 'aborted'
    end
    session.status = 'aborted'
    session.fail_reason = normalized
    session.finished_at = os.time()
    writeExamAudit('identity.exam.abort', 'info', normalized, session)
    return true, normalized
end

-- 运行时证据校验 = 形状 + 会话 passed + 归属。
local validateShape = IdentityExam.ValidateEvidenceShape
---@param ref any
---@param citizenid any
---@return boolean ok, string|nil detail
function IdentityExam.ValidateEvidence(ref, citizenid)
    if validateShape(ref, citizenid) ~= true then
        return false, 'bad_evidence'
    end
    local examId = ref:match('^exam:([^:]+):')
    local session = examId and IdentityExam.Sessions[examId] or nil
    if type(session) ~= 'table' then
        return false, 'unknown_exam'
    end
    if session.status ~= 'passed' then
        return false, 'exam_not_passed'
    end
    if session.citizenid ~= citizenid then
        return false, 'exam_owner_mismatch'
    end
    return true, 'ok'
end

AddEventHandler('playerDropped', function()
    local droppedSource = tonumber(source)
    if not droppedSource then
        return
    end
    for _, session in pairs(IdentityExam.Sessions) do
        if session.status == 'active' and session.source == droppedSource then
            session.status = 'failed'
            session.fail_reason = 'disconnect'
            session.finished_at = os.time()
            writeExamAudit('identity.exam.fail', 'deny', 'disconnect', session)
        end
    end
end)

AddEventHandler('onResourceStop', function(resourceName)
    if resourceName ~= GetCurrentResourceName() then
        return
    end
    local now = os.time()
    for _, session in pairs(IdentityExam.Sessions) do
        if session.status == 'active' then
            session.status = 'expired'
            session.fail_reason = 'resource_stop'
            session.finished_at = now
            writeExamAudit('identity.exam.expire', 'info', 'resource_stop', session)
        end
    end
end)
