-- server/legal.lua — S7（#545）法律动作审计
--
-- 为什么单独一个文件：`authority_audit` 的 owner 是 core-identity（FIT-02）。
-- custom-justice 不能在别人的表上写，所以法律动作（判决/辩护）通过
-- `Bus.Identity.RecordLegalAction` 回到这里落审计。
--
-- 审计口径（brief）：
--   * `actor_citizenid` 只进独立列，不进 context_json；
--   * context_json 只放 { from, to, agency, rank, jurisdiction, amount? }；
--   * `actor_office_id` 是动作当时的 office 快照；律师没有 office，落 NULL；
--   * deny 按 actor/verb/分钟去重（INSERT IGNORE），allow 每条动作一行。
--
-- 本文件没有 net event；只有 Bus.RegisterService('identity') 暴露一个方法。

IdentityLegal = IdentityLegal or {}

local SQL_AUDIT = [[
INSERT IGNORE INTO `authority_audit`
    (`ref`, `actor_citizenid`, `actor_office_id`, `verb`,
     `target_type`, `target_id`, `decision`, `reason`, `context_json`)
VALUES (?, ?, NULLIF(?, 0), ?, NULLIF(?, ''), NULLIF(?, ''), ?, ?, ?)
]]

if type(Db) ~= 'table' or type(exports) ~= 'table' then
    return
end

local QBCore = exports['qb-core']:GetCoreObject()

local sequence = 0
local REASON_LIMIT = 64
local TARGET_TYPE_LIMIT = 32
local TARGET_ID_LIMIT = 64

local function trimActionText(value, limit)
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

---动作当时的 actor 视图（office 只认投影，与 Can 同源）。
---@param source number
---@return table|nil actor, table|nil player
local function resolveActor(source)
    local player = QBCore.Functions.GetPlayer(tonumber(source) or 0)
    if not player or type(player.PlayerData) ~= 'table' then
        return nil, nil
    end
    local metadata = type(player.PlayerData.metadata) == 'table'
        and player.PlayerData.metadata or {}
    local dutyOverride = nil
    if type(IdentityOffice) == 'table' and type(IdentityOffice.GetDuty) == 'function' then
        dutyOverride = IdentityOffice.GetDuty(player.PlayerData.citizenid)
    end
    local actor = IdentityCore.ResolveActor(
        player.PlayerData, metadata.identity, dutyOverride)
    return actor, player
end

---记录一条法律动作审计。失败只返回原因，不抛错。
---@param source number 操作者 server id
---@param verb string 'justice.sentence' | 'legal.defend'
---@param decision string 'allow' | 'deny'
---@param reason string|nil
---@param opts table|nil { target_type, target_id, from, to, amount }
---@return boolean ok, string|nil err
function IdentityLegal.RecordAction(source, verb, decision, reason, opts)
    if type(verb) ~= 'string' or verb == '' then
        return false, 'bad_verb'
    end
    if decision ~= 'allow' and decision ~= 'deny' then
        return false, 'bad_decision'
    end
    opts = type(opts) == 'table' and opts or {}

    local actor = resolveActor(source)
    if not actor or type(actor.citizenid) ~= 'string' or actor.citizenid == '' then
        return false, 'no_player'
    end

    local office = type(actor.office) == 'table' and actor.office or nil
    -- 白名单：from / to / agency / rank / jurisdiction / amount。nil 键不会落 JSON。
    local context = json.encode({
        from = opts.from,
        to = opts.to,
        agency = office and office.agency or nil,
        rank = office and (office.rank_name or office.rank) or nil,
        jurisdiction = office and office.jurisdiction or nil,
        amount = opts.amount,
    })

    local reasonText = trimActionText(reason, REASON_LIMIT) or decision
    local targetType = trimActionText(opts.target_type, TARGET_TYPE_LIMIT) or ''
    local targetId = trimActionText(opts.target_id, TARGET_ID_LIMIT) or ''

    sequence = sequence + 1
    local ref
    if decision == 'allow' then
        ref = IdentityCore.AuditRef(
            'legal', verb, actor.citizenid, targetId ~= '' and targetId or '-',
            os.time(), sequence)
    else
        -- deny 可能被任意玩家刷；同一 actor/verb/reason/分钟只落一行。
        ref = IdentityCore.AuditRef(
            'legal', verb, actor.citizenid, 'deny', os.date('!%Y%m%d%H%M'), reasonText)
    end

    local officeId = office and tonumber(office.office_id) or 0
    local _, err = Db.Update(SQL_AUDIT, {
        ref,
        actor.citizenid,
        officeId,
        verb,
        targetType,
        targetId,
        decision,
        reasonText,
        context,
    })
    if err then
        return false, err
    end
    return true, nil
end
