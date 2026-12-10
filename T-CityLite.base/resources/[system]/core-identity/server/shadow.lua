-- server/shadow.lua — S2（#540）影子探针
--
-- 行为不变量：旧判定继续决定结果。这里只并行算一遍 Can()，不一致时写
-- authority_audit（verb='shadow.<verb>'、decision='info'、reason='shadow_mismatch'），
-- 绝不改调用方的 allowed / reason，也绝不向上抛错。
--
-- 开关：identity_authority_mode=off 时探针完全不跑；shadow 时才计算。
-- enforce 在 S2 未实现，由 server/main.lua 归一成 shadow（只打 warning）。
--
-- PII：context_json 只放 { legacy, new, reason, agency, rank }；
-- citizenid 只进 actor_citizenid 列，姓名/车牌/位置一律不写。

IdentityShadow = IdentityShadow or {}

IdentityShadow.mode = 'off'

local SQL_SHADOW_AUDIT = [[
INSERT IGNORE INTO `authority_audit`
    (`ref`, `actor_citizenid`, `verb`, `decision`, `reason`, `context_json`)
VALUES (?, ?, ?, 'info', 'shadow_mismatch', ?)
]]

---main.lua 在解析 convar 后调用；off / shadow 之外的值不会到这里。
---@param mode string
function IdentityShadow.SetMode(mode)
    IdentityShadow.mode = mode == 'shadow' and 'shadow' or 'off'
end

---UTC 日期：同一 actor/verb/结果的差异每天最多落一行（ref 唯一 + INSERT IGNORE）。
---@return string
local function utcDate()
    return os.date('!%Y-%m-%d')
end

---影子探针。任何错误只打一行日志，不改变旧判定的结果。
---@param src number|string
---@param verb string
---@param legacyAllowed boolean 旧判定的结果
---@param legacyReason string|nil
---@param target table|nil
---@param ctx table|nil
---@return nil
function IdentityShadow.Check(src, verb, legacyAllowed, legacyReason, target, ctx)
    if IdentityShadow.mode ~= 'shadow' then
        return nil
    end

    local ok, err = pcall(function()
        local QBCore = exports['qb-core']:GetCoreObject()
        local player = QBCore.Functions.GetPlayer(tonumber(src) or 0)
        if not player or type(player.PlayerData) ~= 'table' then
            return
        end

        local playerData = player.PlayerData
        local metadata = type(playerData.metadata) == 'table' and playerData.metadata or {}
        local projection = metadata.identity
        local actor = IdentityCore.ResolveActor(playerData, projection)
        if not actor then
            return
        end

        local decision, newReason = IdentityCore.Can(actor, verb, target, ctx, Config.Policy)
        local comparison = IdentityCore.ShadowCompare(legacyAllowed, decision)
        if not comparison.mismatch then
            return
        end

        local office = type(actor.office) == 'table' and actor.office or {}
        local legacyFlag = legacyAllowed == true
        -- 只放判定结果与非 PII 的身份快照。
        local context = json.encode({
            legacy = legacyFlag,
            new = decision,
            reason = newReason or legacyReason,
            agency = office.agency,
            rank = office.rank,
        })
        -- ref 确定性（含 UTC 日期）：同一 actor/verb/结果每天幂等一行。
        local ref = IdentityCore.AuditRef(
            'shadow',
            verb,
            actor.citizenid or '-',
            utcDate(),
            legacyFlag and 'allow' or 'deny',
            decision,
            newReason or '-'
        )
        Db.Update(SQL_SHADOW_AUDIT, {
            ref,
            actor.citizenid,
            'shadow.' .. verb,
            context,
        })
    end)

    if not ok then
        print(('[core-identity] shadow 探针失败（%s）：%s'):format(
            tostring(verb), tostring(err)))
    end
    return nil
end
