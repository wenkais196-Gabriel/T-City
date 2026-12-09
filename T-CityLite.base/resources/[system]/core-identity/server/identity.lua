-- server/identity.lua — core-identity 的纯函数层
--
-- 契约：本文件不创建线程、不碰数据库、不注册事件/命令。
-- 因此 lua5.4 可以在没有 FiveM 的情况下直接加载（测试探针就是这么做的）。
-- 所有映射都从 Config 读取；Config 缺失时安全降级为空表。

IdentityCore = IdentityCore or {}

local function configTable(name)
    if type(Config) == 'table' and type(Config[name]) == 'table' then
        return Config[name]
    end
    return {}
end

local function asArray(value)
    if type(value) == 'table' then
        return value
    end
    return {}
end

---解析 DB datetime 或数字时间戳；无法解析返回 nil。office 的读时过期判定用。
---@param value any
---@return number|nil
local function parseExpires(value)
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

---office 读时过期：expires_at 为 nil 表示长期有效。
---Can() 读的是投影快照；投影可能是在到期前写的，所以判定时必须再算一次。
---@param expiresAt any
---@param now number|nil
---@return boolean
function IdentityCore.OfficeExpiresDue(expiresAt, now)
    local timestamp = parseExpires(expiresAt)
    if not timestamp then
        return false
    end
    return timestamp <= (tonumber(now) or os.time())
end

---@param agency any
---@return table|nil
function IdentityCore.AgencyConfig(agency)
    if type(agency) ~= 'string' or agency == '' then
        return nil
    end
    local agencies = configTable('Agencies')
    local definition = agencies[agency]
    if type(definition) ~= 'table' then
        return nil
    end
    return definition
end

---agency 内的 rank 名 → 数字等级；未知 agency/rank 返回 nil。
---Can() 比数字，但 identity_office 只存 rank_name，所以必须先过这张表。
---@param agency string|nil
---@param rankName string|nil
---@return number|nil
function IdentityCore.ResolveRank(agency, rankName)
    if type(rankName) ~= 'string' or rankName == '' then
        return nil
    end
    local definition = IdentityCore.AgencyConfig(agency)
    if not definition or type(definition.ranks) ~= 'table' then
        return nil
    end
    -- 控制台/手机输入的 rank 可能大小写不一致，或用下划线代替空格
    -- （/setoffice <cid> lssd Senior_Deputy）；权威存储仍是 rank.name。
    local wanted = rankName:lower():gsub('_', ' ')
    for _, rank in ipairs(definition.ranks) do
        if type(rank) == 'table' and type(rank.name) == 'string'
            and rank.name:lower() == wanted then
            return tonumber(rank.level)
        end
    end
    return nil
end

---rank 输入 → 定义里的规范 rank 名；未知返回 nil。
---@param agency string|nil
---@param rankName string|nil
---@return string|nil
function IdentityCore.CanonicalRankName(agency, rankName)
    if type(rankName) ~= 'string' or rankName == '' then return nil end
    local definition = IdentityCore.AgencyConfig(agency)
    if not definition or type(definition.ranks) ~= 'table' then return nil end
    local wanted = rankName:lower():gsub('_', ' ')
    for _, rank in ipairs(definition.ranks) do
        if type(rank) == 'table' and type(rank.name) == 'string'
            and rank.name:lower() == wanted then
            return rank.name
        end
    end
    return nil
end

---数字等级 → rank 名；未知 agency/level 返回 nil（S6 回填用 0–4）。
---@param agency string|nil
---@param level number|nil
---@return string|nil
function IdentityCore.RankName(agency, level)
    local definition = IdentityCore.AgencyConfig(agency)
    local wanted = tonumber(level)
    if not definition or type(definition.ranks) ~= 'table' or wanted == nil then
        return nil
    end
    for _, rank in ipairs(definition.ranks) do
        if type(rank) == 'table' and tonumber(rank.level) == wanted then
            return rank.name
        end
    end
    return nil
end

---region_id → 辖区。nil / 非字符串返回 nil（调用方判 unknown_region）；
---已知映射走 Config.RegionJurisdiction；直接传辖区值（city/county/state/
---federal/water/base）原样返回；其余未知字符串按 `city` 兜底（brief 口径）。
---@param region any
---@return string|nil
function IdentityCore.JurisdictionForRegion(region)
    if type(region) ~= 'string' or region == '' then
        return nil
    end
    local mapped = configTable('RegionJurisdiction')[region]
    if type(mapped) == 'string' then
        return mapped
    end
    if region == 'city' or region == 'county' or region == 'state'
        or region == 'federal' or region == 'water' or region == 'base' then
        return region
    end
    return 'city'
end

---office 行 → 判定/投影共用的视图。rank 优先取数字列；只有 rank_name 时
---按 agency 的衔级表映射，映射不到标 rank_error='unknown_rank'（Can 拒绝）。
---@param row table|nil
---@return table|nil
function IdentityCore.OfficeView(row)
    if type(row) ~= 'table' then
        return nil
    end
    local rankName = type(row.rank_name) == 'string' and row.rank_name or nil
    local rank = tonumber(row.rank)
    local rankError = nil
    if rank == nil then
        rank = IdentityCore.ResolveRank(row.agency, rankName)
        if rank == nil then
            rankError = 'unknown_rank'
        end
    end
    -- 读时过期：投影可能是到期前写的，Can() 不能只信快照里的 status。
    local status = row.status
    if (status == 'active' or status == 'suspended')
        and IdentityCore.OfficeExpiresDue(row.expires_at) then
        status = 'expired'
    end
    return {
        office_id = row.office_id,
        ref = row.ref,
        branch = row.branch,
        agency = row.agency,
        rank = rank,
        rank_name = rankName,
        jurisdiction = row.jurisdiction,
        status = status,
        expires_at = row.expires_at,
        rank_error = rankError,
        source = type(row.source) == 'string' and row.source or 'projection',
    }
end

---把 office 视图裁成 metadata.identity.office 的投影形状（brief 指定的九个键）。
---@param view table|nil
---@return table|nil
local function projectOffice(view)
    if type(view) ~= 'table' then
        return nil
    end
    return {
        office_id = view.office_id,
        ref = view.ref,
        branch = view.branch,
        agency = view.agency,
        rank = view.rank,
        rank_name = view.rank_name,
        jurisdiction = view.jurisdiction,
        status = view.status,
        expires_at = view.expires_at,
    }
end

---把 legacy metadata 映射成 qualification 行。
---@param metadata table|nil PlayerData.metadata
---@return table[] rows { qual_id, kind, status, grandfathered, evidence_ref }
function IdentityCore.MapLegacyCertificates(metadata)
    local rows = {}
    if type(metadata) ~= 'table' then
        return rows
    end

    local qualMap = configTable('QualMap')
    local statusMap = configTable('CertStatusToQual')
    local catalog = configTable('QuaidCatalog')
    local certStatus = type(metadata.cert_status) == 'table' and metadata.cert_status or {}
    local licences = type(metadata.licences) == 'table' and metadata.licences or {}

    -- 固定按 legacy 键排序，保证输出与 pairs 的遍历顺序无关。
    local legacyKeys = {}
    for legacyKey in pairs(qualMap) do
        legacyKeys[#legacyKeys + 1] = legacyKey
    end
    table.sort(legacyKeys)

    for _, legacyKey in ipairs(legacyKeys) do
        local qualId = qualMap[legacyKey]
        if type(qualId) == 'string' then
            local status = nil
            local evidence = nil
            local rawStatus = certStatus[legacyKey]
            if type(rawStatus) == 'string' then
                -- cert_status 是更精确的存储：unclaimed / 未知值一律不产行，
                -- 不能因为 licences 里还是 true 就把它救回来。
                local mapped = statusMap[rawStatus]
                if type(mapped) == 'string' then
                    status = mapped
                    evidence = 'legacy:cert_status:' .. legacyKey
                end
            elseif licences[legacyKey] == true then
                -- 老角色可能没有 cert_status，只有兼容布尔；true 视为 active。
                status = 'active'
                evidence = 'legacy:licences:' .. legacyKey
            end

            if status ~= nil then
                local entry = catalog[qualId]
                rows[#rows + 1] = {
                    qual_id = qualId,
                    kind = type(entry) == 'table' and entry.kind or 'permit',
                    status = status,
                    -- D9：现有玩家的 driver 不追溯考试，标 grandfathered。
                    grandfathered = legacyKey == 'driver' and 1 or 0,
                    evidence_ref = evidence,
                }
            end
        end
    end

    table.sort(rows, function(left, right)
        return left.qual_id < right.qual_id
    end)
    return rows
end

---构造 PlayerData.metadata.identity 投影。
---S4b 起同时派生 legacy 兼容字段 licences / cert_status（只读投影，不是第二份真相）；
---真正的映射在 Server/qualification.lua 的 IdentityCore.ProjectLegacyMetadata。
---S6 起投影 `office`（identity_office 的有效行；nil = 没有可用公职）。
---@param job table|nil PlayerData.job
---@param qualifications table[]|nil qualification 行（legacy 或 DB 均可）
---@param office table|nil identity_office 行（status 已按读时判定）
---@return table
function IdentityCore.BuildProjection(job, qualifications, office)
    local publicJobs = configTable('PublicJobs')
    local officeView = IdentityCore.OfficeView(office)
    local className = 'civilian'
    local jobName = type(job) == 'table' and job.name or nil
    if officeView ~= nil then
        className = 'public_office'
    elseif type(jobName) == 'string' and type(publicJobs[jobName]) == 'string' then
        className = 'public_office'
    end

    local quals = {}
    for _, row in ipairs(asArray(qualifications)) do
        if type(row) == 'table' and type(row.qual_id) == 'string' then
            quals[row.qual_id] = {
                kind = row.kind,
                status = row.status,
                level = row.level,
                expires_at = row.expires_at,
                grandfathered = row.grandfathered == true or row.grandfathered == 1,
            }
        end
    end

    local legacy = { licences = {}, cert_status = {} }
    if type(IdentityCore.ProjectLegacyMetadata) == 'function' then
        legacy = IdentityCore.ProjectLegacyMetadata(qualifications)
    end

    return {
        version = 1,
        class = className,
        office = projectOffice(officeView),
        orgs = {},    -- 组织实体在 S3
        quals = quals,
        licences = legacy.licences,
        cert_status = legacy.cert_status,
        updated_at = os.time(),
    }
end

---比较 legacy 资质与 DB 资质；空数组表示等价。
---S1 只记录不修正（D10），差异由 main.lua 写 authority_audit。
---@param legacy_rows table[]|nil
---@param db_rows table[]|nil
---@return table[] diffs { qual_id, kind='missing'|'status', legacy_status, db_status }
function IdentityCore.DiffQualifications(legacy_rows, db_rows)
    local dbByQual = {}
    for _, row in ipairs(asArray(db_rows)) do
        if type(row) == 'table' and type(row.qual_id) == 'string' then
            dbByQual[row.qual_id] = row
        end
    end

    local diffs = {}
    for _, legacy in ipairs(asArray(legacy_rows)) do
        if type(legacy) == 'table' and type(legacy.qual_id) == 'string' then
            local stored = dbByQual[legacy.qual_id]
            if stored == nil then
                diffs[#diffs + 1] = {
                    qual_id = legacy.qual_id,
                    kind = 'missing',
                    legacy_status = legacy.status,
                    db_status = nil,
                }
            elseif stored.status ~= legacy.status then
                diffs[#diffs + 1] = {
                    qual_id = legacy.qual_id,
                    kind = 'status',
                    legacy_status = legacy.status,
                    db_status = stored.status,
                }
            end
        end
    end

    table.sort(diffs, function(left, right)
        return left.qual_id < right.qual_id
    end)
    return diffs
end

---确定性 ref：同一组输入永远得到同一字符串，供唯一键/INSERT IGNORE 防重复。
---@param kind string
---@return string
function IdentityCore.AuditRef(kind, ...)
    local parts = { tostring(kind or 'ref') }
    for index = 1, select('#', ...) do
        parts[#parts + 1] = tostring(select(index, ...))
    end
    return table.concat(parts, ':')
end
