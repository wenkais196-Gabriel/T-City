-- identity_gate.lua — S7（#545）core-identity 的 Can()/审计适配层
--
-- 为什么集中在一条窄接口：
--   * custom-justice 不是 authority_audit 的 owner（FIT-02），审计只能回 core-identity；
--   * 判决/辩护的授权必须 fail-closed：identity 服务不可用时拒绝，不回退 job 判定；
--   * 把 pcall 与返回值归一收在一处，调用点只判一个布尔。

JusticeIdentity = JusticeIdentity or {}

---Can() 适配：允许返回 true；任何异常/非 allow 都返回 false。
---@param source number
---@param verb string
---@param ctx table|nil
---@return boolean allowed, string|nil reason
function JusticeIdentity.Can(source, verb, ctx)
    local ok, decision, reason = pcall(function()
        return exports['core-identity']:service_identity_Can(source, verb, nil, ctx)
    end)
    if not ok then
        return false, 'identity_unavailable'
    end
    return decision == 'allow', reason
end

---把法律动作写回 authority_audit（owner = core-identity）。
---@param source number
---@param verb string
---@param decision string 'allow' | 'deny'
---@param reason string|nil
---@param opts table|nil { target_type, target_id, from, to }
function JusticeIdentity.Audit(source, verb, decision, reason, opts)
    pcall(function()
        exports['core-identity']:service_identity_RecordLegalAction(
            source, verb, decision, reason, opts)
    end)
end
