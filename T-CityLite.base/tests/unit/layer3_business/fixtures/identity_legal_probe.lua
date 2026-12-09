-- identity_legal_probe.lua — S7（#545）法律动作审计探针
--
-- 用法:
--   lua5.4 identity_legal_probe.lua <core-identity 资源目录>
--
-- 做法：真加载 config.lua + config/{agencies,legal,administration,treasury,policy}.lua
-- + server/identity.lua + server/can.lua + server/legal.lua。legal.lua 的 DB 段用
-- 假 Db + 假 QBCore 覆盖；验证：
--   * allow/deny 审计的 ref、decision、reason、target 字段；
--   * actor_office_id 与 context 里的 agency/rank/jurisdiction 快照；
--   * context 不含 citizenid/姓名（PII 只进 actor_citizenid 列）；
--   * deny 按 actor/verb/分钟去重；非法输入返回稳定错误码。
--
-- 输出最后一行 JSON：{ ok, failed, results = [{ name, ok, detail }] }。

local RESOURCE = arg[1]
if not RESOURCE then
    error('用法: lua5.4 identity_legal_probe.lua <core-identity 资源目录>')
end

local function loadSource(relative)
    local path = RESOURCE .. '/' .. relative
    local chunk, err = loadfile(path)
    assert(chunk, '无法加载 ' .. path .. ': ' .. tostring(err))
    return chunk()
end

-- ==============================================================
-- 0. 假 json / Db / QBCore / exports
-- ==============================================================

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
    audits = {},
    auditRefs = {},
}

Db = {}
function Db.Update(sql, params)
    params = params or {}
    if sql:find('authority_audit', 1, true) then
        local ref = params[1]
        if state.auditRefs[ref] then return 0, nil end
        state.auditRefs[ref] = true
        state.audits[#state.audits + 1] = {
            ref = ref,
            actor_citizenid = params[2],
            actor_office_id = params[3],
            verb = params[4],
            target_type = params[5],
            target_id = params[6],
            decision = params[7],
            reason = params[8],
            context = params[9],
        }
        return 1, nil
    end
    return 0, nil
end

local players = {}

local QBCore = {
    Functions = {
        GetPlayer = function(source)
            return players[tonumber(source) or 0]
        end,
    },
}

exports = {
    ['qb-core'] = {
        GetCoreObject = function() return QBCore end,
    },
}

-- office.lua 的 DB 段不在本探针加载；duty 缓存与 legal.defend 无关。
IdentityOffice = {}

-- ==============================================================
-- 1. 加载真实源码
-- ==============================================================

loadSource('config.lua')
loadSource('config/agencies.lua')
loadSource('config/legal.lua')
loadSource('config/administration.lua')
loadSource('config/treasury.lua')
loadSource('config/policy.lua')
loadSource('server/identity.lua')
loadSource('server/can.lua')
loadSource('server/legal.lua')

assert(type(IdentityLegal) == 'table', 'legal.lua 没有导出 IdentityLegal')
assert(type(IdentityLegal.RecordAction) == 'function', 'legal.lua 没有实现 RecordAction')

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = {
        name = name,
        ok = ok and true or false,
        detail = tostring(detail or ''),
    }
end

local function setPlayer(source, citizenid, office)
    players[source] = {
        PlayerData = {
            citizenid = citizenid,
            job = { name = office and 'judge' or 'lawyer', grade = { level = 0 }, onduty = false },
            metadata = {
                identity = {
                    class = office and 'public_office' or 'civilian',
                    office = office,
                    orgs = {},
                    quals = {},
                },
            },
        },
    }
end

local function judgeOffice()
    return {
        office_id = 42,
        ref = 'probe:court:42',
        branch = 'legal',
        agency = 'court',
        rank = 3,
        rank_name = 'Judge',
        jurisdiction = 'state',
        status = 'active',
    }
end

-- ==============================================================
-- 2. 法律动作审计
-- ==============================================================

state.audits = {}
state.auditRefs = {}
setPlayer(1, 'CIDJUDGE0001', judgeOffice())

local okAllow = IdentityLegal.RecordAction(
    1, 'justice.sentence', 'allow', 'sentenced', {
        target_type = 'justice_case',
        target_id = 'CASE-0001',
        from = 'pending',
        to = 'sentenced',
    })
local allowRow = state.audits[1] or {}
check('legal_audit_allow_writes_one_row',
    okAllow == true and #state.audits == 1
        and allowRow.verb == 'justice.sentence'
        and allowRow.decision == 'allow'
        and allowRow.reason == 'sentenced'
        and allowRow.target_type == 'justice_case'
        and allowRow.target_id == 'CASE-0001',
    ('ok=%s rows=%d verb=%s decision=%s target=%s'):format(
        tostring(okAllow), #state.audits, tostring(allowRow.verb),
        tostring(allowRow.decision), tostring(allowRow.target_id)))

check('legal_audit_allow_has_office_snapshot',
    tonumber(allowRow.actor_office_id) == 42
        and allowRow.actor_citizenid == 'CIDJUDGE0001'
        and type(allowRow.context) == 'string'
        and allowRow.context:find('"agency":"court"', 1, true) ~= nil
        and allowRow.context:find('"rank":"Judge"', 1, true) ~= nil
        and allowRow.context:find('"jurisdiction":"state"', 1, true) ~= nil
        and allowRow.context:find('"from":"pending"', 1, true) ~= nil
        and allowRow.context:find('"to":"sentenced"', 1, true) ~= nil,
    ('office_id=%s context=%s'):format(
        tostring(allowRow.actor_office_id), tostring(allowRow.context)))

check('legal_audit_context_has_no_pii',
    allowRow.context ~= nil
        and allowRow.context:find('citizenid', 1, true) == nil
        and allowRow.context:find('CIDJUDGE0001', 1, true) == nil,
    ('context=%s'):format(tostring(allowRow.context)))

-- deny 去重：同一分钟同一 actor/verb/reason 只落一行。
state.audits = {}
state.auditRefs = {}
local okDeny1 = IdentityLegal.RecordAction(
    1, 'justice.sentence', 'deny', 'rank_too_low', { target_id = 'CASE-0002' })
local okDeny2 = IdentityLegal.RecordAction(
    1, 'justice.sentence', 'deny', 'rank_too_low', { target_id = 'CASE-0003' })
check('legal_audit_deny_is_deduped_per_minute',
    okDeny1 == true and okDeny2 == true and #state.audits == 1
        and state.audits[1].decision == 'deny',
    ('rows=%d decision=%s'):format(
        #state.audits, state.audits[1] and tostring(state.audits[1].decision)))

-- 律师没有 office：actor_office_id 落 0（SQL 里 NULLIF(?,0) → NULL）。
state.audits = {}
state.auditRefs = {}
setPlayer(2, 'CIDLAWYER001', nil)
local okLawyer = IdentityLegal.RecordAction(
    2, 'legal.defend', 'allow', 'assigned', {
        target_type = 'justice_case', target_id = 'CASE-0004',
        from = 'unassigned', to = 'assigned',
    })
local lawyerRow = state.audits[1] or {}
check('legal_audit_lawyer_has_no_office_snapshot',
    okLawyer == true and tonumber(lawyerRow.actor_office_id) == 0
        and lawyerRow.context:find('"agency"', 1, true) == nil
        and lawyerRow.context:find('"rank"', 1, true) == nil
        and lawyerRow.context:find('"from":"unassigned"', 1, true) ~= nil,
    ('office_id=%s context=%s'):format(
        tostring(lawyerRow.actor_office_id), tostring(lawyerRow.context)))

-- 非法输入与离线玩家：稳定错误码，不抛错。
local okBadVerb = IdentityLegal.RecordAction(1, '', 'allow', 'x', nil)
local okBadDecision = IdentityLegal.RecordAction(1, 'justice.sentence', 'maybe', 'x', nil)
local okNoPlayer = IdentityLegal.RecordAction(99, 'justice.sentence', 'allow', 'x', nil)
check('legal_audit_rejects_bad_input_with_codes',
    okBadVerb == false and okBadDecision == false and okNoPlayer == false,
    ('bad_verb=%s bad_decision=%s no_player=%s'):format(
        tostring(okBadVerb), tostring(okBadDecision), tostring(okNoPlayer)))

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
