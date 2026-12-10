-- server/identity_gate.lua — S5（#543）技能门禁 / 日配额的适配层
--
-- 唯一判定仍在 core-identity（Can + SkillConsume）；本文件只做两件事：
--   1. pcall 包裹跨资源导出，服务未就绪/重启时 fail closed（不放行）；
--   2. 把返回值收敛成调用方需要的形状，不复制任何业务规则。
--
-- 加载顺序：fxmanifest 必须把本文件排在 main.lua / smelter.lua 之前。

MiningIdentityGate = MiningIdentityGate or {}

local QUAL_ID = 'mining'

---@param src number
---@return boolean allowed, string|nil reason
function MiningIdentityGate.Allowed(src)
    local ok, decision, reason = pcall(function()
        return exports['core-identity']:service_identity_Can(
            src, 'skill.mining', nil, { qual_id = QUAL_ID })
    end)
    if not ok then
        return false, 'identity_unavailable'
    end
    return decision == 'allow', reason
end

---按产出单位扣当天配额。超限不增加、返回 daily_limit + 当前用量。
---@param citizenid string
---@param skillKey string 'mining.ore' | 'mining.bar'
---@param units number
---@return boolean ok, string|nil reason, number|nil used, number|nil limit
function MiningIdentityGate.Consume(citizenid, skillKey, units)
    local callOk, ok, reason, used, limit = pcall(function()
        return exports['core-identity']:service_identity_SkillConsume(
            citizenid, skillKey, units)
    end)
    if not callOk then
        return false, 'identity_unavailable', nil, nil
    end
    return ok == true, reason, used, limit
end
