-- server/can.lua — S2（#540）权限动词化判定（纯函数）
--
-- 契约：本文件不创建线程、不碰数据库、不注册事件/命令。
-- 因此 lua5.4 可以在没有 FiveM 的情况下直接加载（测试探针就是这么做的）。
--
-- 入口只有一个：IdentityCore.Can(actor, verb, target, ctx, policy)。
-- 策略是声明式数据（config/policy.lua），这里只做通用解释，不写按 verb 的 if 链。
-- 返回：('allow'|'deny'|'not_policy', reason)。
-- reason 使用设计 §10.3 的错误码；未登记 verb 返回 not_policy，调用方自行兜底。
-- S7 的 affiliation 规则只解释 `{ org_id }`：actor.orgs 里必须有该组织；投影
-- 缺 status 视为 active（BuildProjectionOrgs 只投影 active 成员行）。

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

---S6 actor 视图：office 只认 `metadata.identity.office` 投影。
---S6 起不再从 Config.ActorOffice 派生「active」office；job 派生只保留为
---`source='legacy'` 的影子兼容，Can() 明确拒绝 legacy（防止把 job 当授权）。
---S7 增加 `orgs`（`metadata.identity.orgs` 数组）：affiliation 规则用它判断律所成员。
---dutyOverride 由服务端缓存注入（police_units 优先，查不到回退 job.onduty）。
---nil / 畸形输入安全：返回 nil 或一个字段缺省最少的表，从不抛错。
---@param playerData table|nil PlayerData
---@param projection table|nil PlayerData.metadata.identity
---@param dutyOverride boolean|nil police_units 派生的 duty（服务端缓存）
---@return table|nil { citizenid, class, duty, job, office, orgs, quals }
function IdentityCore.ResolveActor(playerData, projection, dutyOverride)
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
    if type(projection) == 'table' and type(projection.office) == 'table' then
        office = IdentityCore.OfficeView(projection.office)
    else
        -- S2 影子兼容：job → office 瞬态视图，固定 active。S6 的 Can() 不接受。
        local officeSpec = jobName and configTable('ActorOffice')[jobName] or nil
        if type(officeSpec) == 'table' then
            office = {
                branch = officeSpec.branch,
                agency = officeSpec.agency,
                rank = grade,
                status = 'active',
                jurisdiction = officeSpec.jurisdiction,
                source = 'legacy',
            }
        end
    end

    local class = 'civilian'
    if type(projection) == 'table' and type(projection.class) == 'string' then
        class = projection.class
    elseif office ~= nil then
        class = 'public_office'
    end

    local duty = job ~= nil and job.onduty == true
    if type(dutyOverride) == 'boolean' then
        duty = dutyOverride
    end

    -- S7：组织归属只认投影（S3 的 BuildProjectionOrgs 已是 active-only 数组，
    -- 成员状态缺省按 active 处理；显式 status ~= 'active' 仍拒绝）。
    local orgs = {}
    if type(projection) == 'table' and type(projection.orgs) == 'table' then
        orgs = projection.orgs
    end

    return {
        citizenid = type(playerData.citizenid) == 'string' and playerData.citizenid or nil,
        class = class,
        duty = duty,
        job = jobName,
        office = office,
        orgs = orgs,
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
        if type(office) ~= 'table' then
            return 'deny', 'no_office'
        end
        -- S6：job 派生的 office 只是影子，不是授权真相。
        if office.source == 'legacy' then
            return 'deny', 'no_office'
        end
        if office.status == 'suspended' then
            return 'deny', 'office_suspended'
        end
        if office.status ~= 'active' then
            return 'deny', 'no_office'
        end
        if type(office.branch) ~= 'string' or office.branch ~= officeRule.branch then
            return 'deny', 'no_office'
        end
        if not contains(officeRule.agencies, office.agency) then
            return 'deny', 'wrong_agency'
        end
        if office.rank_error == 'unknown_rank' then
            return 'deny', 'unknown_rank'
        end
        if (tonumber(office.rank) or 0) < (tonumber(officeRule.min_rank) or 0) then
            return 'deny', 'rank_too_low'
        end

        -- 法律依据：例如 FIB 的 field verb 要求 federal。没有联邦罪名目录时
        -- 市区普通逮捕 fail-closed（Q2=A）；S7 才由调用方传 ctx.legal_basis。
        local legalBasis = officeRule.legal_basis
        local requiredBasis = type(legalBasis) == 'table' and legalBasis[office.agency] or nil
        local hasRequiredBasis = false
        if type(requiredBasis) == 'string' then
            local providedBasis = type(ctx) == 'table' and ctx.legal_basis or nil
            if providedBasis ~= requiredBasis then
                return 'deny', 'no_legal_basis'
            end
            hasRequiredBasis = true
        end

        if officeRule.duty == true and actor.duty ~= true then
            return 'deny', 'off_duty'
        end

        -- 辖区：有 office 且规则带 jurisdictions 时，nil 视为 unknown_region；
        -- 不能像 S2 那样跳过比较（否则县警可以在市区开单）。
        local jurisdictions = officeRule.jurisdictions
        if not hasRequiredBasis and type(jurisdictions) == 'table' and #jurisdictions > 0 then
            local region = type(ctx) == 'table' and ctx.region or nil
            local jurisdiction = IdentityCore.JurisdictionForRegion(region)
            if type(jurisdiction) ~= 'string' then
                return 'deny', 'unknown_region'
            end
            if not contains(jurisdictions, jurisdiction) then
                return 'deny', 'out_of_jurisdiction'
            end
            -- office 自己的辖区也必须覆盖目标地点（LSSD 的 county office 不能进市区）。
            if type(office.jurisdiction) == 'string' and office.jurisdiction ~= ''
                and office.jurisdiction ~= jurisdiction then
                return 'deny', 'out_of_jurisdiction'
            end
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

    -- S7 affiliation：actor 必须在指定组织里（投影数组；status 缺省视为 active，
    -- 因为 BuildProjectionOrgs 只投影 active 成员行）。用于 legal.defend 的律所归属。
    local affiliationRule = rule.affiliation
    if type(affiliationRule) == 'table' then
        local wantedOrg = affiliationRule.org_id
        local orgs = type(actor.orgs) == 'table' and actor.orgs or {}
        local member = false
        if type(wantedOrg) == 'string' and wantedOrg ~= '' then
            for _, entry in ipairs(orgs) do
                if type(entry) == 'table'
                    and entry.org_id == wantedOrg
                    and (entry.status == nil or entry.status == 'active') then
                    member = true
                    break
                end
            end
        end
        if not member then
            return 'deny', 'no_affiliation'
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
