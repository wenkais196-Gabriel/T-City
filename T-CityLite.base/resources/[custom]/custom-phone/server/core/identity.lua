-- server/core/identity.lua — authoritative career identity -> phone role map.
--
-- Loaded before server/main.lua and the app registry. No MySQL access: the only
-- external dependencies are custom-career's identity export and qb-core's
-- metadata.identity projection, both resolved lazily at call time so the module
-- can load in any resource order.
--
-- S8b (#546): display readers get class/office/orgs/quals from
-- metadata.identity. This module only projects that data — it never authorises
-- anything. Authorisation stays server-side (e.g. jobboard.lua re-checks the
-- office before publishing a city project).

-- ----------------------------------------------------
-- Career identity -> phone role resolution
-- ----------------------------------------------------
-- custom-career v2 returns job_name/job_label/org_id/rank_tier/certs and no
-- primary_role. This is the single place custom-phone maps that identity (plus
-- the core-identity projection) onto the roles the NUI/faction/hotline code
-- expects, so no caller can end up indexing a table with nil.
PhoneIdentity = {}

local JOB_ROLE = {
    police = 'police',
    ambulance = 'medic',
    doctor = 'medic',
    ems = 'medic',
    mayor = 'mayor',
    judge = 'justice',
    lawyer = 'justice',
    mechanic = 'mechanic',
    taxi = 'taxi',
    bus = 'bus',
}

-- 只有 active office 的 branch 参与角色映射；停职/免职/过期时必须回退
-- legacy job，不能继续沿用 office 带来的角色。
local OFFICE_ROLE = {
    security = 'police',
    legal = 'justice',
    administration = 'mayor',
    treasury = 'treasury',
}

local VALID_CLASSES = {
    civilian = true,
    public_office = true,
}

---把投影里的 office 裁成 NUI 只读需要的字段。缺失/空表返回 nil。
---@param office any
---@return table|nil
local function normalizeOffice(office)
    if type(office) ~= 'table' then return nil end

    local normalized = {
        office_id = office.office_id,
        branch = type(office.branch) == 'string' and office.branch or nil,
        agency = type(office.agency) == 'string' and office.agency or nil,
        rank = tonumber(office.rank),
        rank_name = type(office.rank_name) == 'string' and office.rank_name or nil,
        jurisdiction = type(office.jurisdiction) == 'string' and office.jurisdiction or nil,
        status = type(office.status) == 'string' and office.status or nil,
    }

    if normalized.office_id == nil
        and normalized.branch == nil
        and normalized.agency == nil
        and normalized.rank == nil
        and normalized.rank_name == nil
        and normalized.jurisdiction == nil
        and normalized.status == nil then
        return nil
    end
    return normalized
end

---复制 orgs 数组（core-identity 已按主职在前排序）；坏行直接跳过。
---@param orgs any
---@return table[]
local function normalizeOrgs(orgs)
    local normalized = {}
    if type(orgs) ~= 'table' then return normalized end
    for _, org in ipairs(orgs) do
        if type(org) == 'table'
            and type(org.org_id) == 'string' and org.org_id ~= '' then
            normalized[#normalized + 1] = {
                org_id = org.org_id,
                post = type(org.post) == 'string' and org.post or nil,
                rank = org.rank,
                is_primary = org.is_primary == true,
            }
        end
    end
    return normalized
end

---复制 quals 映射；只保留显示需要的 status/kind。
---@param quals any
---@return table<string, table>
local function normalizeQuals(quals)
    local normalized = {}
    if type(quals) ~= 'table' then return normalized end
    for qualId, entry in pairs(quals) do
        if type(qualId) == 'string' and qualId ~= ''
            and type(entry) == 'table' then
            normalized[qualId] = {
                status = type(entry.status) == 'string' and entry.status or nil,
                kind = type(entry.kind) == 'string' and entry.kind or nil,
            }
        end
    end
    return normalized
end

--- Normalise an identity table. `job_name` wins; legacy `primary_role` is
--- honoured when the career data has no usable job. An active office branch
--- wins over the legacy job map. A missing identity resolves to the 'none'
--- role instead of nil.
---@param identity table|nil
---@return table
function PhoneIdentity.From(identity)
    identity = type(identity) == 'table' and identity or {}

    local job = type(identity.job_name) == 'string' and identity.job_name:lower() or nil
    if job == '' or job == 'none' then job = nil end

    local office = normalizeOffice(identity.office)

    -- 1) active office branch  2) legacy job map  3) legacy primary_role
    local role
    if office and office.status == 'active' then
        role = OFFICE_ROLE[office.branch]
    end
    if not role then
        if job and job ~= 'unemployed' then
            role = JOB_ROLE[job] or job
        elseif type(identity.primary_role) == 'string'
            and identity.primary_role ~= '' then
            role = identity.primary_role
        end
    end

    local gang = identity.gang_name
    if (not role or role == 'civilian')
        and type(gang) == 'string' and gang ~= '' and gang ~= 'none' then
        role = 'gang'
    end

    local class = VALID_CLASSES[identity.class] and identity.class or nil
    if not class then
        class = office and 'public_office' or 'civilian'
    end

    identity.class = class
    identity.office = office
    identity.orgs = normalizeOrgs(identity.orgs)
    identity.quals = normalizeQuals(identity.quals)
    identity.primary_role = role or 'none'
    identity.job_name = identity.job_name or 'unemployed'
    identity.rank_tier = identity.rank_tier or 'entry'
    identity.certs = type(identity.certs) == 'table' and identity.certs or {}
    return identity
end

--- Career tier for a leader. custom-career uses 'leader' for jobs and 'boss'
--- for gangs, so both count. An office rank never fakes this flag.
---@param identity table|nil
---@return boolean
function PhoneIdentity.IsLeader(identity)
    local tier = type(identity) == 'table' and identity.rank_tier or nil
    return tier == 'leader' or tier == 'boss'
end

---qb-core PlayerData.metadata.identity（S1 起的权威投影）。拿不到返回 nil。
---只读：不写 PlayerData，也不触发 core-identity 的 DB 路径。
---@param source number
---@return table|nil
local function metadataProjection(source)
    local okCore, core = pcall(function()
        return exports['qb-core']:GetCoreObject()
    end)
    if not okCore or type(core) ~= 'table' then return nil end

    local okPlayer, player = pcall(function()
        return core.Functions.GetPlayer(source)
    end)
    if not okPlayer or type(player) ~= 'table' then return nil end

    local data = player.PlayerData
    if type(data) ~= 'table' then return nil end
    local metadata = type(data.metadata) == 'table' and data.metadata or {}
    local projection = metadata.identity
    if type(projection) ~= 'table' then return nil end
    return projection
end

---把 career 身份与 metadata.identity 投影合并成一份新表。
---custom-career 返回的是它自己的 CareerCache 引用；直接挂字段会污染另一个
---资源的缓存（而且 job 更新后不会跟着刷新）。所以先浅拷贝再合并。
---@param source number
---@param career table|nil
---@return table
local function mergeIdentity(source, career)
    local identity = {}
    if career then
        for key, field in pairs(career) do identity[key] = field end
    end

    local projection = metadataProjection(source)
    if projection then
        identity.class = projection.class
        identity.office = projection.office
        identity.orgs = projection.orgs
        identity.quals = projection.quals
    end

    return identity
end

---@param source number
---@return table
function PhoneIdentity.Resolve(source)
    local ok, career = pcall(function()
        return exports['custom-career']:GetPlayerIdentity(source)
    end)
    if not ok or type(career) ~= 'table' then career = nil end
    return PhoneIdentity.From(mergeIdentity(source, career))
end
