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
---@param job table|nil PlayerData.job
---@param qualifications table[]|nil qualification 行（legacy 或 DB 均可）
---@return table
function IdentityCore.BuildProjection(job, qualifications)
    local publicJobs = configTable('PublicJobs')
    local className = 'civilian'
    local jobName = type(job) == 'table' and job.name or nil
    if type(jobName) == 'string' and type(publicJobs[jobName]) == 'string' then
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
        office = nil, -- S1 没有 org/agency/jurisdiction，office 投影留给 S6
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
