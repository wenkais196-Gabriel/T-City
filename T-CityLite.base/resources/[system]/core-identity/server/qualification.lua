-- server/qualification.lua — S4b（#542）资质生命周期与唯一写入路径
--
-- 上半部分是纯函数（不碰 DB、不注册事件），lua5.4 可以直接加载：
--   * NormalizeRef / PlanTransition / EffectiveStatus / ProjectLegacyMetadata
--   * 状态机是显式的 TRANSITIONS 表，不做按 action 的 if 链
--
-- 下半部分（`MySQL` 存在时）才是 DB 服务：Get/List/Grant/Suspend/Revoke/
-- Reinstate/ExpireDue。口径：
--   * 唯一写者：custom-certificates / custom-career / custom-quest / qb-cityhall
--     都只调这里，不再写 metadata.licences / metadata.cert_status；
--   * 过期读时判定：SELECT 里用 `IF(expires_at <= NOW(), 'expired', status)`，
--     线上不依赖 Lua 的时钟；每日 reconcile 再把过期行落库（ExpireDue）；
--   * `suspended` 已过期的行一律按 `expired` 处理，reinstate 不能“救活”过期证；
--   * ref 唯一：同一 (citizenid, qual_id) 只有一行；grant 的 ON DUPLICATE KEY
--     UPDATE 只更新状态/发证人/到期/证据，不改 ref（保留首授来源）；
--   * reinstate 必须换新 ref，且 issuer + evidence 必填；
--   * 每次状态变化写 authority_audit，context_json 只放 {from,to,qual_id}，
--     不落 citizenid / 姓名。
--
-- 状态机（PlanTransition）：
--   none      → active      grant（issuer 必填）
--   active    → active      grant = already_active / reinstate = noop
--   active    → suspended   suspend
--   active    → revoked     revoke
--   active    → expired     expire（仅 expires_at <= now）
--   suspended → active      reinstate（新 ref + issuer + evidence）
--   suspended → revoked     revoke
--   suspended → expired     expire（仅 expires_at <= now）
--   revoked   → active      **不允许**；必须 reinstate（新 ref）
--   revoked   → revoked     revoke = noop / grant = use_reinstate
--   expired   → active      reinstate（新 ref + issuer + evidence）
--   expired   → expired     noop

IdentityCore = IdentityCore or {}
IdentityQualification = IdentityQualification or {}

IdentityQualification.STATUS = {
    active = 'active',
    suspended = 'suspended',
    revoked = 'revoked',
    expired = 'expired',
}

IdentityQualification.ACTIONS = {
    grant = true,
    suspend = true,
    revoke = true,
    reinstate = true,
    expire = true,
}

---显式状态机。key 是“当前状态”，`['']` 表示没有行。
---entry: { action = 'insert'|'update'|'noop'|'reject'|'expire',
---         to = 'active'|..., reason = string, requires = {'issuer'|'evidence'|'new_ref'} }
IdentityQualification.TRANSITIONS = {
    grant = {
        [''] = { action = 'insert', to = 'active', requires = { 'issuer' } },
        active = { action = 'noop', reason = 'already_active' },
        suspended = { action = 'reject', reason = 'use_reinstate' },
        revoked = { action = 'reject', reason = 'use_reinstate' },
        expired = { action = 'reject', reason = 'use_reinstate' },
    },
    suspend = {
        [''] = { action = 'reject', reason = 'no_row' },
        active = { action = 'update', to = 'suspended' },
        suspended = { action = 'noop', reason = 'already_suspended' },
        revoked = { action = 'reject', reason = 'revoked' },
        expired = { action = 'reject', reason = 'expired' },
    },
    revoke = {
        [''] = { action = 'reject', reason = 'no_row' },
        active = { action = 'update', to = 'revoked' },
        suspended = { action = 'update', to = 'revoked' },
        revoked = { action = 'noop', reason = 'already_revoked' },
        expired = { action = 'reject', reason = 'expired' },
    },
    reinstate = {
        [''] = { action = 'reject', reason = 'no_row' },
        active = { action = 'noop', reason = 'already_active' },
        suspended = { action = 'update', to = 'active', requires = { 'issuer', 'evidence', 'new_ref' } },
        revoked = { action = 'update', to = 'active', requires = { 'issuer', 'evidence', 'new_ref' } },
        expired = { action = 'update', to = 'active', requires = { 'issuer', 'evidence', 'new_ref' } },
    },
    expire = {
        [''] = { action = 'noop', reason = 'no_row' },
        active = { action = 'expire', to = 'expired' },
        suspended = { action = 'expire', to = 'expired' },
        revoked = { action = 'noop', reason = 'already_revoked' },
        expired = { action = 'noop', reason = 'already_expired' },
    },
}

---规范化 ref：非空、两侧去空白、≤128。非法返回 nil。
---@param ref any
---@return string|nil
function IdentityQualification.NormalizeRef(ref)
    if type(ref) ~= 'string' then
        return nil
    end
    ref = ref:match('^%s*(.-)%s*$')
    if ref == '' or #ref > 128 then
        return nil
    end
    return ref
end

local function normalizeText(value, limit)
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

---解析 DB datetime（`YYYY-MM-DD HH:MM:SS`）或数字时间戳；无法解析返回 nil。
---@param value any
---@return number|nil
local function parseTimestamp(value)
    if type(value) == 'number' then
        return value
    end
    if type(value) ~= 'string' then
        return nil
    end
    local year, month, day, hour, minute, second =
        value:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)[ T](%d%d):(%d%d):(%d%d)')
    if not year or year == '0000' then
        return nil
    end
    return os.time({
        year = tonumber(year),
        month = tonumber(month),
        day = tonumber(day),
        hour = tonumber(hour),
        min = tonumber(minute),
        sec = tonumber(second),
    })
end

---到期判定。`expires_at` 为 nil 表示长期有效。
---@param expiresAt any
---@param now number|nil
---@return boolean
function IdentityQualification.ExpiresDue(expiresAt, now)
    local timestamp = parseTimestamp(expiresAt)
    if not timestamp then
        return false
    end
    return timestamp <= (tonumber(now) or os.time())
end

---读时判定：active/suspended 且已过期 → expired；其余原样。
---线上 SQL 直接用 NOW()，本函数只给纯函数测试与调用方预览用。
---@param row table|nil
---@param now number|nil
---@return string|nil
function IdentityQualification.EffectiveStatus(row, now)
    if type(row) ~= 'table' then
        return nil
    end
    local status = row.status
    if type(status) ~= 'string' then
        return nil
    end
    if (status == 'active' or status == 'suspended')
        and IdentityQualification.ExpiresDue(row.expires_at, now) then
        return 'expired'
    end
    return status
end

local function rejected(reason, fromStatus)
    return { action = 'reject', reason = reason, from = fromStatus or '-' }
end

local function requiredFieldMissing(entry, current, opts)
    if type(entry.requires) ~= 'table' then
        return nil
    end
    for _, field in ipairs(entry.requires) do
        if field == 'issuer' then
            if type(opts.issuer) ~= 'string' or opts.issuer == '' then
                return 'missing_issuer'
            end
        elseif field == 'evidence' then
            if type(opts.evidence_ref) ~= 'string' or opts.evidence_ref == '' then
                return 'missing_evidence'
            end
        elseif field == 'new_ref' then
            local newRef = IdentityQualification.NormalizeRef(opts.ref)
            if not newRef then
                return 'missing_ref'
            end
            if type(current) == 'table' and current.ref == newRef then
                return 'stale_ref'
            end
        end
    end
    return nil
end

---计算一步状态转移。纯函数，不碰 DB。
---@param current table|nil 现有资质行（status 应为读时判定后的有效状态）
---@param action string grant|suspend|revoke|reinstate|expire
---@param opts table { issuer, ref, evidence_ref, now }
---@return table { action, reason, from, to }
function IdentityQualification.PlanTransition(current, action, opts)
    opts = type(opts) == 'table' and opts or {}
    local normalized = type(action) == 'string' and action:lower() or nil
    local transitions = normalized and IdentityQualification.TRANSITIONS[normalized] or nil
    if not transitions then
        return rejected('unknown_action')
    end

    local currentStatus = type(current) == 'table' and current.status or nil
    if type(currentStatus) ~= 'string' or currentStatus == '' then
        currentStatus = ''
    end

    local entry = transitions[currentStatus]
    if type(entry) ~= 'table' then
        return rejected('invalid_status', currentStatus)
    end

    if entry.action == 'reject' then
        return rejected(entry.reason or 'invalid_transition', currentStatus)
    end
    if entry.action == 'noop' then
        return {
            action = 'noop',
            reason = entry.reason,
            from = currentStatus,
            to = currentStatus,
        }
    end

    local missing = requiredFieldMissing(entry, current, opts)
    if missing then
        return rejected(missing, currentStatus)
    end

    -- expire 只在真的到期时落库，否则保持 noop。
    if entry.action == 'expire' then
        if not IdentityQualification.ExpiresDue(
            type(current) == 'table' and current.expires_at or nil, opts.now) then
            return {
                action = 'noop',
                reason = 'not_due',
                from = currentStatus,
                to = currentStatus,
            }
        end
    end

    return {
        action = entry.action,
        reason = entry.reason,
        from = currentStatus,
        to = entry.to,
    }
end

---把资质行投影回 legacy metadata 形状（单向兼容投影）。
---返回六个 legacy 键（driver/heavy/pilot/boat/weapon/hazmat）的
---`licences` 布尔与 `cert_status` 字符串；`business` 不出现。
---接受数组（DB 行）或映射（qual_id → row）。
---@param qualifications table|nil
---@return table { licences = table, cert_status = table }
function IdentityCore.ProjectLegacyMetadata(qualifications)
    local qualMap = {}
    if type(Config) == 'table' and type(Config.QualMap) == 'table' then
        qualMap = Config.QualMap
    end

    local byQual = {}
    if type(qualifications) == 'table' then
        for qualId, row in pairs(qualifications) do
            if type(row) == 'table' then
                local resolvedId = type(row.qual_id) == 'string' and row.qual_id or nil
                if not resolvedId and type(qualId) == 'string' then
                    resolvedId = qualId
                end
                if resolvedId then
                    byQual[resolvedId] = row
                end
            end
        end
    end

    local legacyKeys = {}
    for legacyKey in pairs(qualMap) do
        legacyKeys[#legacyKeys + 1] = legacyKey
    end
    table.sort(legacyKeys)

    local licences = {}
    local certStatus = {}
    for _, legacyKey in ipairs(legacyKeys) do
        local qualId = qualMap[legacyKey]
        local row = byQual[qualId]
        local status = type(row) == 'table' and row.status or nil
        if status == 'active' then
            licences[legacyKey] = true
            certStatus[legacyKey] = 'held'
        elseif status == 'suspended' or status == 'revoked' or status == 'expired' then
            licences[legacyKey] = false
            certStatus[legacyKey] = status
        else
            licences[legacyKey] = false
            certStatus[legacyKey] = 'unclaimed'
        end
    end

    return { licences = licences, cert_status = certStatus }
end

-- ==============================================================
-- DB 服务（仅 FiveM 运行时；裸 lua 探针在此之前的纯函数区结束）
-- ==============================================================

if type(MySQL) ~= 'table' or type(Db) ~= 'table' then
    return
end

if type(exports) ~= 'table' or type(exports['qb-core']) ~= 'table' then
    return
end

local QBCore = exports['qb-core']:GetCoreObject()

local REF_LIMIT = 64
local AUDIT_REASON_LIMIT = 64
local LIST_LIMIT = 200
local EXPIRE_SCAN_LIMIT = 1000
local refSequence = 0
local auditSequence = 0

local SQL_SELECT_ROW = [[
SELECT `id`, `ref`, `citizenid`, `qual_id`, `kind`, `level`,
       `status` AS `stored_status`,
       IF(`expires_at` IS NOT NULL AND `expires_at` <= NOW(), 'expired', `status`) AS `status`,
       `issuer`, `issued_at`, `expires_at`, `evidence_ref`, `grandfathered`
FROM `identity_qualification`
WHERE `citizenid` = ? AND `qual_id` = ?
LIMIT 1
]]

local SQL_SELECT_LIST = [[
SELECT `id`, `ref`, `citizenid`, `qual_id`, `kind`, `level`,
       `status` AS `stored_status`,
       IF(`expires_at` IS NOT NULL AND `expires_at` <= NOW(), 'expired', `status`) AS `status`,
       `issuer`, `issued_at`, `expires_at`, `evidence_ref`, `grandfathered`
FROM `identity_qualification`
WHERE `citizenid` = ?
ORDER BY `qual_id`
LIMIT 200
]]

local SQL_SELECT_BY_REF = [[
SELECT `citizenid`, `qual_id`, `ref`
FROM `identity_qualification`
WHERE `ref` = ?
LIMIT 1
]]

local SQL_SELECT_DUE = [[
SELECT DISTINCT `citizenid`
FROM `identity_qualification`
WHERE `status` IN ('active', 'suspended')
  AND `expires_at` IS NOT NULL
  AND `expires_at` <= NOW()
LIMIT 1000
]]

local SQL_GRANT = [[
INSERT INTO `identity_qualification`
    (`ref`, `citizenid`, `qual_id`, `kind`, `status`, `issuer`,
     `issued_at`, `expires_at`, `evidence_ref`, `grandfathered`)
VALUES (?, ?, ?, ?, 'active', ?, NOW(), NULLIF(?, ''), NULLIF(?, ''), 0)
ON DUPLICATE KEY UPDATE
    `status` = IF(`status` = 'active', VALUES(`status`), `status`),
    `issuer` = IF(`status` = 'active', VALUES(`issuer`), `issuer`),
    `expires_at` = IF(`status` = 'active', VALUES(`expires_at`), `expires_at`),
    `evidence_ref` = IF(`status` = 'active', VALUES(`evidence_ref`), `evidence_ref`),
    `updated_at` = NOW()
]]

local SQL_UPDATE_STATUS = [[
UPDATE `identity_qualification`
SET `ref` = ?, `status` = ?, `issuer` = ?, `expires_at` = NULLIF(?, ''),
    `evidence_ref` = NULLIF(?, ''), `updated_at` = NOW()
WHERE `id` = ? AND `status` = ?
]]

local SQL_AUDIT = [[
INSERT IGNORE INTO `authority_audit`
    (`ref`, `verb`, `target_type`, `target_id`, `decision`, `reason`, `context_json`)
VALUES (?, ?, 'qualification', ?, 'allow', ?, ?)
]]

local SQL_EXPIRE_DUE = [[
UPDATE `identity_qualification`
SET `status` = 'expired', `updated_at` = NOW()
WHERE `status` IN ('active', 'suspended')
  AND `expires_at` IS NOT NULL
  AND `expires_at` <= NOW()
]]

local SQL_EXPIRE_AUDIT = [[
INSERT INTO `authority_audit`
    (`ref`, `verb`, `target_type`, `target_id`, `decision`, `reason`, `context_json`)
VALUES (?, 'identity.qualification.expire', 'qualification', NULL, 'info', 'reconcile', ?)
ON DUPLICATE KEY UPDATE
    `reason` = VALUES(`reason`),
    `context_json` = VALUES(`context_json`)
]]

local function decodeRow(row)
    if type(row) ~= 'table' then
        return nil
    end
    if row.expires_at == '0000-00-00 00:00:00' then
        row.expires_at = nil
    end
    if type(row.status) ~= 'string' then
        row.status = row.stored_status
    end
    return row
end

local function resolveCitizenId(target)
    if type(target) == 'string' and target ~= '' then
        return target
    end
    if type(target) == 'number' and QBCore and QBCore.Functions then
        local player = QBCore.Functions.GetPlayer(target)
        if player and type(player.PlayerData) == 'table' then
            return player.PlayerData.citizenid
        end
    end
    return nil
end

local function validCitizenId(citizenid)
    return type(citizenid) == 'string' and citizenid ~= '' and #citizenid <= 11
end

local function nextRef(qualId)
    refSequence = refSequence + 1
    return ('qual:%s:%d:%d'):format(
        tostring(qualId), os.time(), refSequence)
end

local function normalizeExpires(value)
    if value == nil or value == '' then
        return ''
    end
    local text
    if type(value) == 'number' then
        text = os.date('%Y-%m-%d %H:%M:%S', value)
    elseif type(value) == 'string' then
        text = value
    else
        return nil, 'bad_expires'
    end
    if not text:match('^%d%d%d%d%-%d%d%-%d%d[ T]%d%d:%d%d:%d%d$') then
        return nil, 'bad_expires'
    end
    return text
end

local function refreshCitizen(citizenid)
    if type(IdentityMain) ~= 'table'
        or type(IdentityMain.RefreshProjection) ~= 'function' then
        return
    end
    local player = nil
    if QBCore and QBCore.Functions and QBCore.Functions.GetPlayerByCitizenId then
        player = QBCore.Functions.GetPlayerByCitizenId(citizenid)
    end
    if player then
        pcall(IdentityMain.RefreshProjection, player)
    end
end

local function writeAudit(qualId, action, fromStatus, toStatus, reason)
    auditSequence = auditSequence + 1
    local ref = IdentityCore.AuditRef(
        'qualchange', qualId, fromStatus or '-', toStatus or '-', os.time(), auditSequence)
    local verb = ('identity.qualification.%s'):format(action)
    local context = json.encode({
        from = fromStatus or false,
        to = toStatus or false,
        qual_id = qualId,
    })
    local affected, err = Db.Update(SQL_AUDIT, {
        ref,
        verb,
        qualId,
        normalizeText(reason, AUDIT_REASON_LIMIT) or action,
        context,
    })
    if err then
        return false, err
    end
    return (tonumber(affected) or 0) > 0
end

---读一条资质（target 可以是 source 或 citizenid）。status 已按 DB 时间判定过期。
---@param target number|string
---@param qualId string
---@return table|nil row, string|nil err
function IdentityQualification.Get(target, qualId)
    local citizenid = resolveCitizenId(target)
    if not validCitizenId(citizenid) or type(qualId) ~= 'string' or qualId == '' then
        return nil
    end
    local row, err = Db.Single(SQL_SELECT_ROW, { citizenid, qualId })
    if err then
        return nil, err
    end
    return decodeRow(row)
end

---读一个玩家的全部资质（target 可以是 source 或 citizenid）。
---@param target number|string
---@return table[] rows, string|nil err
function IdentityQualification.List(target)
    local citizenid = resolveCitizenId(target)
    if not validCitizenId(citizenid) then
        return {}
    end
    local rows, err = Db.Query(SQL_SELECT_LIST, { citizenid })
    if not rows then
        return {}, err
    end
    for _, row in ipairs(rows) do
        decodeRow(row)
    end
    return rows, nil
end

local function findRef(ref)
    local row, err = Db.Single(SQL_SELECT_BY_REF, { ref })
    if err then
        return nil, err
    end
    return row
end

local function checkRef(ref, citizenid, qualId)
    local existing, err = findRef(ref)
    if err then
        return nil, err
    end
    if type(existing) ~= 'table' then
        return true
    end
    if existing.citizenid == citizenid and existing.qual_id == qualId then
        return false, 'duplicate'
    end
    return false, 'ref_conflict'
end

local function catalogKind(qualId)
    if type(Config) == 'table' and type(Config.QuaidCatalog) == 'table' then
        local entry = Config.QuaidCatalog[qualId]
        if type(entry) == 'table' and type(entry.kind) == 'string' then
            return entry.kind
        end
    end
    return nil
end

local function applyPlan(current, plan, issuer, ref, expiresAt, evidenceRef)
    local newRef = IdentityQualification.NormalizeRef(ref)
        or (type(current) == 'table' and current.ref)
        or nextRef(current and current.qual_id or 'qual')
    local affected, err = Db.Update(SQL_UPDATE_STATUS, {
        newRef,
        plan.to,
        normalizeText(issuer, REF_LIMIT) or 'system',
        expiresAt or '',
        evidenceRef or '',
        current.id,
        current.stored_status or current.status,
    })
    if err then
        return false, err
    end
    if (tonumber(affected) or 0) == 0 then
        return false, 'conflict'
    end
    return true
end

-- ==============================================================
-- S9a（#653）：首次 air.fixed 的发照证据闸门
-- ==============================================================

local DEFAULT_EXAM_QUAL = 'air.fixed'

local function examQualId()
    if type(Config) == 'table' and type(Config.Exam) == 'table'
        and type(Config.Exam.qual_id) == 'string' then
        return Config.Exam.qual_id
    end
    return DEFAULT_EXAM_QUAL
end

local function examRequired()
    local convar = 'pilot_exam_required'
    if type(Config) == 'table' and type(Config.Exam) == 'table'
        and type(Config.Exam.required_convar) == 'string' then
        convar = Config.Exam.required_convar
    end
    if type(GetConvarInt) ~= 'function' then
        return false
    end
    return tonumber(GetConvarInt(convar, 0)) == 1
end

---issuer 以 admin 开头才算管理/发证机关旁路（如 admin:console）。
---普通 certificates/career/police issuer 没有旁路。
local function isAdminIssuer(issuer)
    return type(issuer) == 'string'
        and issuer:lower():sub(1, 5) == 'admin'
end

---首次 air.fixed 的准入闸门：nil = 放行，否则返回拒绝码。
---只在“无资质行（unclaimed）”且开关打开时生效；held 补卡、终态
---suspended/revoked/expired 的 reinstate 都不经过这里。
---@return string|nil problem
local function firstIssueExamProblem(citizenid, qualId, current, issuer, evidenceRef)
    if current ~= nil or qualId ~= examQualId() or not examRequired() then
        return nil
    end
    if isAdminIssuer(issuer) then
        -- 旁路必须留痕；审计不可用时仍放行，避免管理命令被考试模块拖死。
        if type(IdentityExam) == 'table'
            and type(IdentityExam.AuditBypass) == 'function' then
            IdentityExam.AuditBypass(citizenid, qualId, issuer)
        end
        return nil
    end
    if type(IdentityExam) ~= 'table'
        or type(IdentityExam.ValidateEvidence) ~= 'function' then
        -- fail closed：开关打开但没有考试模块时，宁可不发证。
        return 'exam_required'
    end
    if IdentityExam.ValidateEvidence(evidenceRef, citizenid) ~= true then
        return 'exam_required'
    end
    return nil
end

---授予资质。ref 可选（幂等键）；同一 ref 重复提交返回 `false, 'duplicate'`，
---不同目标复用同一 ref 返回 `false, 'ref_conflict'`。
---@param citizenid string
---@param qualId string
---@param issuer string
---@param ref string|nil
---@param expiresAt string|number|nil
---@param evidenceRef string|nil
---@return boolean ok, string detail
function IdentityQualification.Grant(citizenid, qualId, issuer, ref, expiresAt, evidenceRef)
    if not validCitizenId(citizenid) then
        return false, 'bad_citizenid'
    end
    if type(qualId) ~= 'string' or qualId == '' then
        return false, 'bad_qual'
    end
    local kind = catalogKind(qualId)
    if not kind then
        return false, 'unknown_qual'
    end
    local normalizedIssuer = normalizeText(issuer, REF_LIMIT)
    if not normalizedIssuer then
        return false, 'missing_issuer'
    end
    local normalizedRef = nil
    if ref ~= nil then
        normalizedRef = IdentityQualification.NormalizeRef(ref)
        if not normalizedRef then
            return false, 'bad_ref'
        end
    end
    local normalizedExpires, expiresError = normalizeExpires(expiresAt)
    if not normalizedExpires then
        return false, expiresError
    end
    local normalizedEvidence = normalizeText(evidenceRef, 128) or ''

    if normalizedRef then
        local ok, reason = checkRef(normalizedRef, citizenid, qualId)
        if ok == nil then
            return false, reason or 'db_error'
        end
        if ok == false then
            return false, reason
        end
    end

    local current, readError = IdentityQualification.Get(citizenid, qualId)
    if readError then
        return false, readError
    end

    -- S9a：首次 air.fixed 必须带通过考试的 evidence；其余路径保持原状。
    local examProblem = firstIssueExamProblem(
        citizenid, qualId, current, normalizedIssuer, normalizedEvidence)
    if examProblem then
        return false, examProblem
    end

    local plan = IdentityQualification.PlanTransition(current, 'grant', {
        issuer = normalizedIssuer,
        ref = normalizedRef,
        evidence_ref = normalizedEvidence,
    })
    if plan.action == 'reject' or plan.action == 'noop' then
        return false, plan.reason or 'invalid_transition'
    end

    local grantedRef = normalizedRef or nextRef(qualId)
    local affected, err = Db.Update(SQL_GRANT, {
        grantedRef,
        citizenid,
        qualId,
        kind,
        normalizedIssuer,
        normalizedExpires,
        normalizedEvidence,
    })
    if err then
        return false, err
    end
    if (tonumber(affected) or 0) == 0 then
        -- 并发插入/状态已变：不在这里猜，让调用方重试或走 reinstate。
        return false, 'conflict'
    end

    writeAudit(qualId, 'grant', plan.from, 'active', normalizedIssuer)
    refreshCitizen(citizenid)
    return true, 'active'
end

local function changeStatus(citizenid, qualId, issuer, reason, action)
    if not validCitizenId(citizenid) then
        return false, 'bad_citizenid'
    end
    if type(qualId) ~= 'string' or qualId == '' then
        return false, 'bad_qual'
    end
    local normalizedIssuer = normalizeText(issuer, REF_LIMIT) or 'system'
    local current, readError = IdentityQualification.Get(citizenid, qualId)
    if readError then
        return false, readError
    end

    local plan = IdentityQualification.PlanTransition(current, action, {
        issuer = normalizedIssuer,
        now = os.time(),
    })
    if plan.action == 'reject' then
        return false, plan.reason or 'invalid_transition'
    end
    if plan.action == 'noop' then
        return false, plan.reason or 'noop'
    end

    local ok, err = applyPlan(
        current, plan, normalizedIssuer, current.ref, '', '')
    if not ok then
        return false, err
    end

    writeAudit(qualId, action, plan.from, plan.to, reason)
    refreshCitizen(citizenid)
    return true, plan.to
end

---暂停资质（active → suspended）。
---@param citizenid string
---@param qualId string
---@param issuer string
---@param reason string|nil
---@return boolean ok, string detail
function IdentityQualification.Suspend(citizenid, qualId, issuer, reason)
    return changeStatus(citizenid, qualId, issuer, reason, 'suspend')
end

---吊销资质（active/suspended → revoked）。
---@param citizenid string
---@param qualId string
---@param issuer string
---@param reason string|nil
---@return boolean ok, string detail
function IdentityQualification.Revoke(citizenid, qualId, issuer, reason)
    return changeStatus(citizenid, qualId, issuer, reason, 'revoke')
end

---恢复资质（suspended/revoked/expired → active）。必须换新 ref。
---@param citizenid string
---@param qualId string
---@param issuer string
---@param ref string
---@param evidenceRef string
---@param expiresAt string|number|nil
---@return boolean ok, string detail
function IdentityQualification.Reinstate(citizenid, qualId, issuer, ref, evidenceRef, expiresAt)
    if not validCitizenId(citizenid) then
        return false, 'bad_citizenid'
    end
    if type(qualId) ~= 'string' or qualId == '' then
        return false, 'bad_qual'
    end
    local normalizedIssuer = normalizeText(issuer, REF_LIMIT)
    local normalizedEvidence = normalizeText(evidenceRef, 128)
    local normalizedRef = IdentityQualification.NormalizeRef(ref)
    local normalizedExpires, expiresError = normalizeExpires(expiresAt)
    if not normalizedExpires then
        return false, expiresError
    end

    local current, readError = IdentityQualification.Get(citizenid, qualId)
    if readError then
        return false, readError
    end

    local plan = IdentityQualification.PlanTransition(current, 'reinstate', {
        issuer = normalizedIssuer,
        ref = normalizedRef,
        evidence_ref = normalizedEvidence,
        now = os.time(),
    })
    if plan.action == 'reject' or plan.action == 'noop' then
        return false, plan.reason or 'invalid_transition'
    end

    -- 先让状态机判“必须换新 ref”；同一个旧 ref 不能被误报成 duplicate。
    if normalizedRef then
        local ok, reason = checkRef(normalizedRef, citizenid, qualId)
        if ok == nil then
            return false, reason or 'db_error'
        end
        if ok == false then
            return false, reason
        end
    end

    local ok, err = applyPlan(
        current, plan, normalizedIssuer, normalizedRef, normalizedExpires, normalizedEvidence)
    if not ok then
        return false, err
    end

    writeAudit(qualId, 'reinstate', plan.from, plan.to, normalizedEvidence or 'reinstate')
    refreshCitizen(citizenid)
    return true, 'active'
end

---每日 reconcile：把到期的 active/suspended 行落成 expired，刷新在线玩家，
---写一条只含计数的汇总审计（不落 PII）。
---@return number|nil expired, string|nil err
function IdentityQualification.ExpireDue()
    local dueRows, selectError = Db.Query(SQL_SELECT_DUE, {})
    if not dueRows then
        return nil, selectError
    end

    local affected, err = Db.Update(SQL_EXPIRE_DUE, {})
    if err then
        return nil, err
    end
    local count = tonumber(affected) or 0

    for _, row in ipairs(dueRows) do
        if type(row) == 'table' and type(row.citizenid) == 'string' then
            refreshCitizen(row.citizenid)
        end
    end

    if count > 0 then
        local context = json.encode({ expired = count, source = 'reconcile' })
        local auditRef = ('qual-expire:%s'):format(os.date('%Y%m%d'))
        local _, auditError = Db.Update(SQL_EXPIRE_AUDIT, { auditRef, context })
        if auditError then
            return count, auditError
        end
    end

    return count, nil
end
