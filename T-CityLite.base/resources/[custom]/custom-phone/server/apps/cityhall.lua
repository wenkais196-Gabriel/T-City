-- server/apps/cityhall.lua — 市政厅 App（只读身份卡 + 执照/许可 + 签发记录）。
--
-- 事实源：
--   * 姓名/职业/组织：custom-career 的 GetPlayerIdentity；拿不到就退回
--     qb-core 的 Player.PlayerData.charinfo / job；
--   * 身份类别与资质状态：core-identity 的 service_identity_Get 投影；
--   * 明细：core-identity 的 service_identity_ListQualifications（只取当前 source 的 cid）。
--
-- 只读：没有网络事件、没有写库、没有客户端入参。客户端传 citizenid/name 一律不读，
-- 查询只认 source。任何导出失败都返回 error='identity_unavailable' + 空数组，不抛错。

local QUAL_LABELS = {
    ['drive.light'] = '轻型车辆驾照',
    ['drive.heavy'] = '重型车辆驾照',
    ['drive.bike'] = '摩托车驾照',
    ['air.fixed'] = '固定翼飞行执照',
    ['air.rotary'] = '旋翼飞行执照',
    ['boat'] = '船舶驾驶执照',
    ['weapon'] = '武器执照',
    ['hazmat'] = '危险品运输许可',
    ['mining'] = '采矿资格',
    ['fish'] = '渔业资格',
}

---QBCore 只在查询时惰性解析并缓存：资源加载顺序不保证 qb-core 已就绪。
local function core()
    if type(_G.QBCore) == 'table' then return _G.QBCore end
    local ok, value = pcall(function() return exports['qb-core']:GetCoreObject() end)
    if ok and type(value) == 'table' then
        _G.QBCore = value
        return value
    end
    return nil
end

local function cityhallPlayerData(source)
    local qb = core()
    local player = qb and qb.Functions and qb.Functions.GetPlayer(source)
    if not player or type(player.PlayerData) ~= 'table' then return nil end
    return player.PlayerData
end

---custom-career 的职业/组织投影；资源没起或导出不存在时返回 nil（走 PlayerData 兜底）。
local function careerIdentity(source)
    local ok, identity = pcall(function()
        return exports['custom-career']:GetPlayerIdentity(source)
    end)
    if ok and type(identity) == 'table' then return identity end
    return nil
end

---core-identity 的身份投影（class / office / quals）。失败返回 nil。
local function identityProjection(source)
    local ok, identity = pcall(function()
        return exports['core-identity']:service_identity_Get(source)
    end)
    if ok and type(identity) == 'table' then return identity end
    return nil
end

---core-identity 的资质明细。返回 nil 表示不可用（DB 错误或导出缺失）。
local function qualificationRows(citizenid)
    if type(citizenid) ~= 'string' or citizenid == '' then return nil end
    local ok, rows, err = pcall(function()
        return exports['core-identity']:service_identity_ListQualifications(citizenid)
    end)
    if not ok or type(rows) ~= 'table' or err ~= nil then
        return nil
    end
    return rows
end

---SQL datetime 原样返回；数字时间戳转成可读字符串；空值/零日期返回 nil。
local function datetime(value)
    if type(value) == 'number' then
        return os.date('%Y-%m-%d %H:%M:%S', value)
    end
    if type(value) ~= 'string' or value == '' or value == '0000-00-00 00:00:00' then
        return nil
    end
    return value
end

---ref 只下发后 6 位：完整 ref 不离开服务端。
local function refTail(ref)
    if type(ref) ~= 'string' or ref == '' then return nil end
    return ref:sub(-6)
end

local function buildProfile(data, career)
    local charinfo = type(data.charinfo) == 'table' and data.charinfo or {}
    local job = type(data.job) == 'table' and data.job or {}
    local grade = type(job.grade) == 'table' and job.grade or {}
    local careerData = type(career) == 'table' and career or {}

    local first = type(charinfo.firstname) == 'string' and charinfo.firstname or ''
    local last = type(charinfo.lastname) == 'string' and charinfo.lastname or ''
    local name = (first .. ' ' .. last):match('^%s*(.-)%s*$')

    local rank = careerData.job_grade_name
    if type(rank) ~= 'string' or rank == '' then
        rank = type(grade.name) == 'string' and grade.name or nil
    end

    return {
        name = (name ~= '' and name) or nil,
        citizenid = data.citizenid,
        birthdate = charinfo.birthdate,
        phone = charinfo.phone,
        job_label = careerData.job_label or job.label,
        job_name = careerData.job_name or job.name,
        org_id = careerData.org_id,
        org_label = careerData.org_label,
        rank = rank,
        -- 下面两项由调用方用 identity 投影补齐；先给安全默认值。
        class = 'civilian',
        public_office = false,
    }
end

---把一条 DB 资质投影成 UI 需要的形状。
---status 以 metadata.identity.quals 的投影为准；投影缺失时才用 DB 读时判定值。
local function projectQualification(row, projectedQuals)
    if type(row) ~= 'table' then return nil end
    local qualId = type(row.qual_id) == 'string' and row.qual_id or ''
    if qualId == '' then return nil end

    local status = type(row.status) == 'string' and row.status or nil
    local projected = type(projectedQuals) == 'table' and projectedQuals[qualId] or nil
    if type(projected) == 'table' and type(projected.status) == 'string' then
        status = projected.status
    end
    if type(status) ~= 'string' or status == '' then
        status = 'unknown'
    end

    return {
        qual_id = qualId,
        label = QUAL_LABELS[qualId] or qualId,
        kind = row.kind,
        status = status,
        issuer = row.issuer,
        issued_at = datetime(row.issued_at),
        expires_at = datetime(row.expires_at),
        grandfathered = row.grandfathered == true or tonumber(row.grandfathered) == 1,
        ref_tail = refTail(row.ref),
    }
end

local function sortedRecords(qualifications)
    local records = {}
    for _, entry in ipairs(qualifications) do
        records[#records + 1] = entry
    end
    table.sort(records, function(left, right)
        local leftAt = tostring(left.issued_at or '')
        local rightAt = tostring(right.issued_at or '')
        if leftAt == rightAt then
            return tostring(left.qual_id) < tostring(right.qual_id)
        end
        return leftAt > rightAt
    end)
    -- 记录页最多 50 条：签发时间倒序，超出的旧记录不展示。
    while #records > 50 do
        table.remove(records)
    end
    return records
end

local function unavailable(profile)
    return {
        profile = profile or {},
        quals = {},
        records = {},
        generated_at = os.time(),
        error = 'identity_unavailable',
    }
end

PhoneApps.Register({
    id = 'cityhall',
    label = '市政厅',
    icon = '🏛️',
    audience = {},
    queries = {
        -- 只认 source；函数签名里没有 params，客户端传什么都不参与查询。
        snapshot = function(source)
            local data = cityhallPlayerData(source)
            if not data then
                return unavailable()
            end

            local profile = buildProfile(data, careerIdentity(source))
            local identity = identityProjection(source)
            if not identity then
                return unavailable(profile)
            end

            local className = type(identity.class) == 'string' and identity.class or 'civilian'
            profile.class = className
            profile.public_office = className == 'public_office' or identity.office ~= nil

            local rows = qualificationRows(data.citizenid)
            if not rows then
                return unavailable(profile)
            end

            local qualifications = {}
            for _, row in ipairs(rows) do
                local entry = projectQualification(row, identity.quals)
                if entry then
                    qualifications[#qualifications + 1] = entry
                end
            end

            return {
                profile = profile,
                quals = qualifications,
                records = sortedRecords(qualifications),
                generated_at = os.time(),
                error = nil,
            }
        end,
    },
    actions = {},
})
