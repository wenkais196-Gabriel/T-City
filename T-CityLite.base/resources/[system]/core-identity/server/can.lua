-- server/can.lua — S2（#540）权限动词化判定（纯函数）
--
-- 契约：本文件不创建线程、不碰数据库、不注册事件/命令。
-- 因此 lua5.4 可以在没有 FiveM 的情况下直接加载（测试探针就是这么做的）。
--
-- 入口只有一个：IdentityCore.Can(actor, verb, target, ctx, policy)。
-- 策略是声明式数据（config/policy.lua），这里只做通用解释，不写按 verb 的 if 链。
-- 返回：('allow'|'deny'|'not_policy', reason)。
-- reason 使用设计 §10.3 的错误码；未登记 verb 返回 not_policy，调用方自行兜底。

IdentityCore = IdentityCore or {}

local function configTable(name)
    if type(Config) == 'table' and type(Config[name]) == 'table' then
        return Config[name]
    end
    return {}
end

local function contains(list, value)
    if type(list) ~= 'table' or type(value) ~= 'string' then
        return false
    end
    for _, item in ipairs(list) do
        if item == value then
            return true
        end
    end
    return false
end

---把 S1 的 metadata.identity.quals 投影或 legacy metadata 归一成
---qual_id → { status, kind, ... } 的索引表。
---@param projection table|nil PlayerData.metadata.identity
---@param metadata table|nil PlayerData.metadata
---@return table<string, table>
local function normalizeQuals(projection, metadata)
    local quals = {}
    local projected = type(projection) == 'table' and projection.quals or nil
    if type(projected) == 'table' then
        -- S1 的 DB 派生投影是权威：即使是空表也代表「没有资质」，
        -- 不能因为 legacy licences 里还有 true 就回退。
        for qualId, entry in pairs(projected) do
            if type(qualId) == 'string' and type(entry) == 'table' then
                quals[qualId] = entry
            end
        end
        return quals
    end

    -- 投影缺失（core-identity 尚未给这个玩家投影）才回退 legacy 映射。
    if type(IdentityCore.MapLegacyCertificates) == 'function' then
        for _, row in ipairs(IdentityCore.MapLegacyCertificates(metadata)) do
            if type(row) == 'table' and type(row.qual_id) == 'string' then
                quals[row.qual_id] = row
            end
        end
    end
    return quals
end

---S2 兼容映射：cert.issue 的 ctx.qual_id 仍可能传 legacy 键
---（driver / pilot / heavy），而投影 quals 用规范键
---（drive.light / air.fixed / drive.heavy）。未知键原样返回；
---nil / 非字符串返回 nil。S4b 把调用点改成规范键后可以删除本函数。
---@param qualId string|nil
---@return string|nil
function IdentityCore.NormalizeQualId(qualId)
    if type(qualId) ~= 'string' then
        return nil
    end
    local mapped = configTable('QualMap')[qualId]
    if type(mapped) == 'string' then
        return mapped
    end
    return qualId
end

---D11 瞬态 actor 视图：job → office，投影 → quals。不写库、不落 office 行。
---nil / 畸形输入安全：返回 nil 或一个字段缺省最少的表，从不抛错。
---@param playerData table|nil PlayerData
---@param projection table|nil PlayerData.metadata.identity
---@return table|nil { citizenid, class, duty, job, office, quals }
function IdentityCore.ResolveActor(playerData, projection)
    if type(playerData) ~= 'table' then
        return nil
    end

    local metadata = type(playerData.metadata) == 'table' and playerData.metadata or {}
    local job = type(playerData.job) == 'table' and playerData.job or nil
    local jobName = job and type(job.name) == 'string' and job.name or nil

    local rawGrade = nil
    if job then
        if type(job.grade) == 'table' then
            rawGrade = job.grade.level
        else
            rawGrade = job.grade
        end
    end
    local grade = tonumber(rawGrade) or 0

    local office = nil
    local officeSpec = jobName and configTable('ActorOffice')[jobName] or nil
    if type(officeSpec) == 'table' then
        office = {
            branch = officeSpec.branch,
            agency = officeSpec.agency,
            rank = grade,
            status = 'active', -- D11：S2 没有 office 行，派生视图固定 active
            jurisdiction = officeSpec.jurisdiction,
        }
    end

    local class = 'civilian'
    if type(projection) == 'table' and type(projection.class) == 'string' then
        class = projection.class
    elseif office ~= nil then
        class = 'public_office'
    end

    return {
        citizenid = type(playerData.citizenid) == 'string' and playerData.citizenid or nil,
        class = class,
        duty = job ~= nil and job.onduty == true,
        job = jobName,
        office = office,
        quals = normalizeQuals(projection, metadata),
    }
end

---通用策略解释器。策略表之外不登记任何 verb。
---@param actor table|nil IdentityCore.ResolveActor 的结果
---@param verb string 例如 'police.arrest'
---@param target table|nil 预留给 S6 的目标校验；S2 不读取
---@param ctx table|nil { region=..., qual_id=..., ... }
---@param policy table|nil 默认 Config.Policy
---@return 'allow'|'deny'|'not_policy' decision, string|nil reason
function IdentityCore.Can(actor, verb, target, ctx, policy)
    local rules = type(policy) == 'table' and policy or configTable('Policy')
    local rule = type(verb) == 'string' and rules[verb] or nil
    if type(rule) ~= 'table' then
        -- 平民的残余权利靠 not_policy 保留；未登记 verb 绝不返回 allow。
        return 'not_policy', 'not_policy'
    end

    if type(actor) ~= 'table' then
        return 'deny', 'no_actor'
    end

    local officeRule = rule.office
    if type(officeRule) == 'table' then
        local office = actor.office
        if type(office) ~= 'table' or office.status ~= 'active' then
            return 'deny', 'no_office'
        end
        if type(office.branch) ~= 'string' or office.branch ~= officeRule.branch then
            return 'deny', 'no_office'
        end
        if not contains(officeRule.agencies, office.agency) then
            return 'deny', 'wrong_agency'
        end
        if (tonumber(office.rank) or 0) < (tonumber(officeRule.min_rank) or 0) then
            return 'deny', 'rank_too_low'
        end
        if officeRule.duty == true and actor.duty ~= true then
            return 'deny', 'off_duty'
        end
        -- legacy 没有区域概念：ctx.region 缺省时跳过辖区比较（S2 调用点传 nil）。
        local region = type(ctx) == 'table' and ctx.region or nil
        if type(region) == 'string'
            and type(officeRule.jurisdictions) == 'table'
            and #officeRule.jurisdictions > 0
            and not contains(officeRule.jurisdictions, region)
        then
            return 'deny', 'out_of_jurisdiction'
        end
    end

    local qualRule = rule.qualification
    if type(qualRule) == 'table' then
        local qualId = nil
        if type(ctx) == 'table' and type(qualRule.param) == 'string' then
            qualId = ctx[qualRule.param]
        end
        if type(qualId) ~= 'string' or qualId == '' then
            return 'deny', 'qual_missing'
        end

        -- S2 兼容：cert.issue 仍传 legacy 键（driver/pilot/heavy），
        -- 先归一到规范 qual_id；S4b 调用点改键后可删掉这一步。
        local normalizedQualId = IdentityCore.NormalizeQualId(qualId)
        if type(normalizedQualId) ~= 'string' then
            return 'deny', 'qual_missing'
        end

        local quals = type(actor.quals) == 'table' and actor.quals or {}
        local qual = quals[normalizedQualId]
        if type(qual) ~= 'table' then
            return 'deny', 'qual_missing'
        end
        if qual.status == 'suspended' then
            return 'deny', 'qual_suspended'
        end
        if qual.status == 'revoked' then
            return 'deny', 'qual_revoked'
        end
        if qual.status ~= (qualRule.status or 'active') then
            return 'deny', 'qual_missing'
        end
    end

    return 'allow', nil
end

---影子对照：legacy 布尔 vs 新决策。mismatch 只看「是否允许」。
---ref_suffix 确定性：同一组输入永远得到同一字符串，供审计 ref 使用。
---@param legacyAllowed boolean
---@param decision string IdentityCore.Can 的第一个返回值
---@return table { mismatch=boolean, ref_suffix=string }
function IdentityCore.ShadowCompare(legacyAllowed, decision)
    local legacy = legacyAllowed == true
    local newAllowed = decision == 'allow'
    local mismatch = legacy ~= newAllowed
    return {
        mismatch = mismatch,
        ref_suffix = ('%s:%s:%s'):format(
            legacy and 'allow' or 'deny',
            tostring(decision or 'nil'),
            mismatch and 'mismatch' or 'match'
        ),
    }
end
