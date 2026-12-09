-- main.lua — custom-career 职业身份服务 v2
--
-- 🏢 组织架构: 职业 → 组织 → 等级 三层信息
--   CareerCache[src] = {
--     job_name, job_label, job_grade_name,    -- 职业信息
--     org_id, org_label, org_type,             -- 组织信息
--     rank_tier, department, district, certs   -- 原有字段
--   }

local QBCore = exports['qb-core']:GetCoreObject()
local CareerCache = {}

-- S4b：career cert id ↔ identity 资质目录键。certs 不再是独立存储：
-- 写入走 core-identity，读取时用 ListQualifications 映射回来。
local CERT_TO_QUAL = {
    pilot_license = 'air.fixed',
    heavy_vehicle = 'drive.heavy',
    firearms_cert = 'weapon',
    boat_license = 'boat',
    hazmat_license = 'hazmat',
}
local QUAL_TO_CERT = {}
for certId, qualId in pairs(CERT_TO_QUAL) do QUAL_TO_CERT[qualId] = certId end

---从 identity 读 active 资质并映射回 career 的 cert id 列表。
local function ReadCertIds(qbPlayer)
    if not qbPlayer or type(qbPlayer.PlayerData) ~= 'table' then return {} end
    local citizenid = qbPlayer.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return {} end

    local ok, rows = pcall(function()
        return exports['core-identity']:service_identity_ListQualifications(citizenid)
    end)
    if not ok or type(rows) ~= 'table' then return {} end

    local certs = {}
    for _, row in ipairs(rows) do
        if type(row) == 'table' and row.status == 'active' then
            local certId = QUAL_TO_CERT[row.qual_id]
            if certId then certs[#certs + 1] = certId end
        end
    end
    table.sort(certs)
    return certs
end

local function DebugPrint(msg)
    print(('[custom-career] %s'):format(msg))
end

-- ==========================================
--        组 织 解 析 辅 助
-- ==========================================

local function ResolveOrgForPlayer(qbPlayer)
    local job = qbPlayer.PlayerData.job
    local gang = qbPlayer.PlayerData.gang
    local orgId, org = QBConfig.Career.ResolvePlayerOrg(job, gang)
    return orgId, org
end

-- ==========================================
--        内 存 缓 存 管 理 (O(1))
-- ==========================================

local function BuildCareerData(qbPlayer, dbResult)
    local job = qbPlayer.PlayerData.job
    local gang = qbPlayer.PlayerData.gang
    local orgId, org = ResolveOrgForPlayer(qbPlayer)

    -- 等级映射
    local targetTier = 'entry'
    if gang and gang.name ~= 'none' then
        local lvl = gang.grade and tonumber(gang.grade.level) or 0
        if lvl >= 4 then targetTier = 'boss'
        elseif lvl >= 2 then targetTier = 'mid' end
    elseif job and job.name ~= 'unemployed' then
        if job.isboss or (job.grade and job.grade.level and job.grade.level >= 4) then
            targetTier = 'leader'
        elseif job.grade and job.grade.level and job.grade.level >= 2 then
            targetTier = 'mid'
        end
    end

    -- 自愈: DB 与实际不一致时修正
    local dbTier = (dbResult and dbResult.rank_tier) and dbResult.rank_tier or 'entry'
    if dbTier ~= targetTier then
        MySQL.Async.execute('UPDATE players SET rank_tier = ? WHERE citizenid = ?',
            { targetTier, qbPlayer.PlayerData.citizenid })
    end

    return {
        -- 职业
        job_name       = job.name or 'unemployed',
        job_label      = job.label or 'Civilian',
        job_grade_name = job.grade and job.grade.name or 'Freelancer',
        -- 组织
        org_id    = orgId,
        org_label = org.label,
        org_type  = org.type,
        -- 帮派 (如有)
        gang_name       = gang and gang.name ~= 'none' and gang.name or nil,
        gang_label      = gang and gang.name ~= 'none' and gang.label or nil,
        gang_grade_name = gang and gang.name ~= 'none' and gang.grade and gang.grade.name or nil,
        -- 阶层 + 扩展
        rank_tier  = targetTier,
        department = (dbResult and dbResult.department) or nil,
        district   = (dbResult and dbResult.district) or nil,
        -- players.certs 是死存储（P3 才删列）；S4b 起只从 identity 读。
        certs      = {},
    }
end

local function LoadPlayerCareer(src)
    local qbPlayer = QBCore.Functions.GetPlayer(src)
    if not qbPlayer then return end
    local cid = qbPlayer.PlayerData.citizenid

    MySQL.single('SELECT rank_tier, department, district FROM players WHERE citizenid = ?',
        { cid }, function(dbResult)
            local data = BuildCareerData(qbPlayer, dbResult)
            CareerCache[src] = data
            Player(src).state:set('career_identity', data, true)
            DebugPrint(('Loaded: %s | 职业: %s | 组织: %s | 等级: %s | 阶层: %s')
                :format(qbPlayer.PlayerData.name, data.job_label, data.org_label,
                    data.job_grade_name, data.rank_tier))
        end)
end

AddEventHandler('QBCore:Server:PlayerLoaded', function(qbPlayer)
    LoadPlayerCareer(qbPlayer.PlayerData.source)
end)

AddEventHandler('onResourceStart', function(resourceName)
    if resourceName ~= GetCurrentResourceName() then return end
    Wait(1000)
    for _, qbPlayer in pairs(QBCore.Functions.GetQBPlayers()) do
        LoadPlayerCareer(qbPlayer.PlayerData.source)
    end
end)

AddEventHandler('playerDropped', function()
    CareerCache[source] = nil
end)

-- ==========================================
--           公 开 导 出 API
-- ==========================================

local RANK_ORDER = {
    apprentice = 1,
    journeyman = 2,
    expert = 3,
    master = 4,
}

local function GetProfessionalConfig()
    local cfg = QBConfig and QBConfig.Career and QBConfig.Career.ProfessionalRanks
    local thresholds = (type(cfg) == 'table' and type(cfg.thresholds) == 'table') and cfg.thresholds or {}
    local repGain = (type(cfg) == 'table' and type(cfg.rep_gain) == 'table') and cfg.rep_gain or {}
    return {
        journeyman = tonumber(thresholds.journeyman) or 250,
        expert = tonumber(thresholds.expert) or 1000,
        master = tonumber(thresholds.master) or 2500,
    }, repGain
end

local function ComputeProfessionalRank(repEffective)
    local thresholds = GetProfessionalConfig()
    local val = tonumber(repEffective) or 0
    if val >= thresholds.master then
        return 'master', nil
    elseif val >= thresholds.expert then
        return 'expert', thresholds.master
    elseif val >= thresholds.journeyman then
        return 'journeyman', thresholds.expert
    else
        return 'apprentice', thresholds.journeyman
    end
end

-- B1（#584）：quest_logistics 历史写的是 `trucking`，而 career 的 rep_gain/jobs
-- 用的是 `trucker`。读取端先认 `trucker`，读不到（nil 或 0）时回退 `trucking`，
-- 已有角色的历史 rep 不会因为键名统一而清零。
local REP_KEY_FALLBACK = {
    trucker = 'trucking',
}

--- 读单个 rep 键；键不存在返回 nil（与"存在但为 0"区分，回退判断需要）。
local function ReadOneRep(qbPlayer, repKey)
    if qbPlayer.Functions and qbPlayer.Functions.GetRep ~= nil then
        local ok, val = pcall(function()
            return qbPlayer.Functions.GetRep(repKey)
        end)
        if ok and tonumber(val) then
            return tonumber(val)
        end
    end
    local metadata = qbPlayer.PlayerData and qbPlayer.PlayerData.metadata
    local repTbl = type(metadata) == 'table' and metadata['rep']
    if type(repTbl) == 'table' then
        return tonumber(repTbl[repKey])
    end
    return nil
end

local function ReadPlayerRep(qbPlayer, repKey)
    if not qbPlayer or type(repKey) ~= 'string' or repKey == '' then return 0 end
    local value = ReadOneRep(qbPlayer, repKey)
    if value == nil or value == 0 then
        local legacyKey = REP_KEY_FALLBACK[repKey]
        if legacyKey then
            local legacy = ReadOneRep(qbPlayer, legacyKey)
            if legacy ~= nil and legacy ~= 0 then
                value = legacy
            end
        end
    end
    return tonumber(value) or 0
end

local function GetProfessionalProfile(src)
    local qbPlayer = QBCore.Functions.GetPlayer(src)
    if not qbPlayer then return nil end

    local playerData = qbPlayer.PlayerData or {}
    local job = type(playerData.job) == 'table' and playerData.job or {}
    local jobName = (type(job.name) == 'string' and job.name ~= '') and job.name or 'unemployed'
    local orgId, org = ResolveOrgForPlayer(qbPlayer)
    local _, repGainMap = GetProfessionalConfig()
    local gain = tonumber(repGainMap[jobName]) or 1.0
    local rawRep = ReadPlayerRep(qbPlayer, jobName)
    local repEffective = rawRep * gain
    local rank, nextThreshold = ComputeProfessionalRank(repEffective)

    local metadata = type(playerData.metadata) == 'table' and playerData.metadata or {}
    local criminalRecord = metadata['criminalrecord']
    local noCriminalRecord = type(criminalRecord) == 'table' and criminalRecord.hasRecord == false
    local isProfessional = (RANK_ORDER[rank] >= RANK_ORDER.expert) and noCriminalRecord

    return {
        job = jobName,
        job_label = job.label or 'Civilian',
        grade = (type(job.grade) == 'table' and job.grade.name) or 'Freelancer',
        grade_level = (type(job.grade) == 'table' and tonumber(job.grade.level)) or 0,
        org = orgId,
        org_label = (org and org.label) or '个人',
        rep = rawRep,
        rep_gain = gain,
        rep_effective = repEffective,
        rank = rank,
        next_threshold = nextThreshold,
        professional = isProfessional,
    }
end

exports('GetProfessionalProfile', GetProfessionalProfile)

local function GetPlayerIdentity(src)
    if CareerCache[src] then
        local qbPlayer = QBCore.Functions.GetPlayer(src)
        if qbPlayer then
            -- 实时刷新职业/帮派名字
            local job = qbPlayer.PlayerData.job
            local gang = qbPlayer.PlayerData.gang
            CareerCache[src].job_name = job.name
            CareerCache[src].job_label = job.label or 'Civilian'
            CareerCache[src].job_grade_name = job.grade and job.grade.name or 'Freelancer'
            if gang and gang.name ~= 'none' then
                CareerCache[src].gang_name = gang.name
                CareerCache[src].gang_label = gang.label
                CareerCache[src].gang_grade_name = gang.grade and gang.grade.name
            end
            -- 动态重新解析组织
            local orgId, org = ResolveOrgForPlayer(qbPlayer)
            CareerCache[src].org_id = orgId
            CareerCache[src].org_label = org.label
            CareerCache[src].org_type = org.type
            CareerCache[src].professional_profile = GetProfessionalProfile(src)
            -- S4b：certs 每次从 identity 的 active 资质映射回来，手机结构不变。
            CareerCache[src].certs = ReadCertIds(qbPlayer)
        end
        return CareerCache[src]
    end

    local qbPlayer = QBCore.Functions.GetPlayer(src)
    if qbPlayer then
        local orgId, org = ResolveOrgForPlayer(qbPlayer)
        local job = qbPlayer.PlayerData.job
        local gang = qbPlayer.PlayerData.gang
        return {
            job_name = job.name, job_label = job.label or 'Civilian',
            job_grade_name = job.grade and job.grade.name or 'Freelancer',
            org_id = orgId, org_label = org.label, org_type = org.type,
            gang_name = (gang and gang.name ~= 'none') and gang.name or nil,
            gang_label = (gang and gang.name ~= 'none') and gang.label or nil,
            gang_grade_name = (gang and gang.name ~= 'none') and gang.grade and gang.grade.name or nil,
            rank_tier = 'entry', department = nil, district = nil,
            certs = ReadCertIds(qbPlayer),
            professional_profile = GetProfessionalProfile(src),
        }
    end
    return nil
end

exports('GetPlayerIdentity', GetPlayerIdentity)

-- ==========================================
--        标 签 比 对 器 (增加 org 标签)
-- ==========================================

-- role 是"身份类别"，不是 job.name：
--   unemployed 也算 civilian；有 gang 就是 gang_member。
local function RoleOf(identity)
    local job = string.lower(identity.job_name or '')
    local gang = identity.gang_name
    if gang and gang ~= 'none' then return 'gang_member' end
    if job == 'police' then return 'police' end
    if job == 'ambulance' then return 'ems' end
    if job == 'judge' or job == 'lawyer' then return 'justice' end
    if job == 'unemployed' then return 'unemployed' end
    return 'civilian'
end

local function RoleMatches(identity, required)
    required = string.lower(tostring(required or ''))
    local job = string.lower(identity.job_name or '')
    local gang = identity.gang_name
    if required == 'civilian' then
        -- 无帮派 + 非执法/司法职业（unemployed 也算平民）
        return (not gang) and job ~= 'police' and job ~= 'ambulance'
            and job ~= 'judge' and job ~= 'lawyer'
    elseif required == 'gang_member' then
        return gang ~= nil and gang ~= 'none'
    elseif required == 'unemployed' then
        return job == 'unemployed'
    elseif required == 'police' then
        return job == 'police'
    elseif required == 'ems' then
        return job == 'ambulance'
    elseif required == 'justice' then
        return job == 'judge' or job == 'lawyer'
    end
    return job == required or RoleOf(identity) == required
end

local function PlayerMatchesTags(src, requiredTags)
    local identity = GetPlayerIdentity(src)
    if not identity then return false end
    local profile = nil
    if requiredTags.rep ~= nil or requiredTags.rep_rank ~= nil then
        profile = GetProfessionalProfile(src)
        if not profile then return false end
    end
    for tag, val in pairs(requiredTags) do
        if tag == 'role'     and not RoleMatches(identity, val) then return false end
        if tag == 'job'      and string.lower(identity.job_name or '') ~= string.lower(tostring(val)) then return false end
        if tag == 'org'      and identity.org_id ~= val then return false end
        if tag == 'tier'     and identity.rank_tier ~= val then return false end
        if tag == 'gang'     and identity.gang_name ~= val then return false end
        if tag == 'department' and identity.department ~= val then return false end
        if tag == 'district' and identity.district ~= val then return false end
        if tag == 'cert' then
            local has = false
            for _, c in ipairs(identity.certs or {}) do if c == val then has = true; break end end
            if not has then return false end
        end
        if tag == 'rep' then
            if type(val) == 'table' then
                local qbPlayer = QBCore.Functions.GetPlayer(src)
                local _, repGainMap = GetProfessionalConfig()
                for repJob, minRep in pairs(val) do
                    local need = tonumber(minRep)
                    if not need then return false end
                    local g = tonumber(repGainMap[repJob]) or 1.0
                    if ReadPlayerRep(qbPlayer, repJob) * g < need then return false end
                end
            else
                local need = tonumber(val)
                if not need or (profile.rep_effective or 0) < need then return false end
            end
        end
        if tag == 'rep_rank' then
            local reqOrder = RANK_ORDER[string.lower(tostring(val or ''))]
            local curOrder = RANK_ORDER[profile.rank or 'apprentice'] or 1
            if not reqOrder or curOrder < reqOrder then return false end
        end
    end
    return true
end

exports('PlayerMatchesTags', PlayerMatchesTags)

-- ==========================================
--       Job / Gang 变更联动 (含组织重解析)
-- ==========================================

AddEventHandler('QBCore:Server:OnJobUpdate', function(src, job)
    if not CareerCache[src] then return end
    local qbPlayer = QBCore.Functions.GetPlayer(src)
    if not qbPlayer or not job then return end

    local orgId, org = ResolveOrgForPlayer(qbPlayer)
    local targetTier = 'entry'
    if job.isboss or (job.grade and job.grade.level and job.grade.level >= 4) then targetTier = 'leader'
    elseif job.grade and job.grade.level and job.grade.level >= 2 then targetTier = 'mid' end

    CareerCache[src].job_name = job.name
    CareerCache[src].job_label = job.label
    CareerCache[src].job_grade_name = job.grade and job.grade.name or '?'
    CareerCache[src].org_id = orgId
    CareerCache[src].org_label = org.label
    CareerCache[src].org_type = org.type
    CareerCache[src].rank_tier = targetTier
    Player(src).state:set('career_identity', CareerCache[src], true)

    MySQL.Async.execute('UPDATE players SET rank_tier = ? WHERE citizenid = ?',
        { targetTier, qbPlayer.PlayerData.citizenid })

    DebugPrint(('JobUpdate: %s → 职业:%s 组织:%s 阶层:%s')
        :format(qbPlayer.PlayerData.name, job.label, org.label, targetTier))

    -- 🌍 Phase 1: 发射漏斗社交信号 (职业变更 = 社交网络变化)
    if EventTypes and EventTypes.Publish then
        local signalType = job.name == 'unemployed' and 'job_left' or 'job_joined'
        EventTypes.Publish(EventTypes.FUNNEL.SOCIAL_SIGNAL,
            qbPlayer.PlayerData.citizenid, signalType,
            { job_name = job.name, job_label = job.label, org_id = orgId, tier = targetTier })
    end
end)

AddEventHandler('QBCore:Server:OnGangUpdate', function(src, gang)
    if not CareerCache[src] then
        -- 确保缓存存在
        local qbPlayer = QBCore.Functions.GetPlayer(src)
        if qbPlayer then LoadPlayerCareer(src) end
    end
    local qbPlayer = QBCore.Functions.GetPlayer(src)
    if not qbPlayer or not gang then return end

    local orgId, org = ResolveOrgForPlayer(qbPlayer)
    local targetTier = 'entry'
    if gang.grade and gang.grade.level then
        local lvl = tonumber(gang.grade.level) or 0
        if lvl >= 4 then targetTier = 'boss'
        elseif lvl >= 2 then targetTier = 'mid' end
    end

    CareerCache[src].gang_name = gang.name ~= 'none' and gang.name or nil
    CareerCache[src].gang_label = gang.name ~= 'none' and gang.label or nil
    CareerCache[src].gang_grade_name = gang.name ~= 'none' and gang.grade and gang.grade.name or nil
    CareerCache[src].org_id = orgId
    CareerCache[src].org_label = org.label
    CareerCache[src].org_type = org.type
    CareerCache[src].rank_tier = targetTier
    Player(src).state:set('career_identity', CareerCache[src], true)

    MySQL.Async.execute('UPDATE players SET rank_tier = ? WHERE citizenid = ?',
        { targetTier, qbPlayer.PlayerData.citizenid })

    DebugPrint(('GangUpdate: %s → 帮派:%s 组织:%s 阶层:%s')
        :format(qbPlayer.PlayerData.name, gang.label, org.label, targetTier))

    -- 🌍 Phase 1: 发射漏斗社交信号 + 世界领土变更事件
    if EventTypes and EventTypes.Publish then
        local signalType = (gang.name == 'none' or not gang.name) and 'gang_left' or 'gang_joined'
        EventTypes.Publish(EventTypes.FUNNEL.SOCIAL_SIGNAL,
            qbPlayer.PlayerData.citizenid, signalType,
            { gang_name = gang.name, gang_label = gang.label, org_id = orgId, tier = targetTier })
    end
end)

-- ==========================================
--        其 他 API (保持不变)
-- ==========================================

local function SetPlayerTier(src, tier)
    local qbPlayer = QBCore.Functions.GetPlayer(src)
    if not qbPlayer then return false end
    tier = tier:lower()
    if not QBConfig.Career.Tiers[tier] then return false end
    if not CareerCache[src] then CareerCache[src] = GetPlayerIdentity(src) end
    CareerCache[src].rank_tier = tier
    Player(src).state:set('career_identity', CareerCache[src], true)
    MySQL.Async.execute('UPDATE players SET rank_tier = ? WHERE citizenid = ?', { tier, qbPlayer.PlayerData.citizenid })
    return true
end
exports('SetPlayerTier', SetPlayerTier)

local function SetPlayerDepartment(src, dept)
    local qbPlayer = QBCore.Functions.GetPlayer(src)
    if not qbPlayer then return false end
    if not CareerCache[src] then CareerCache[src] = GetPlayerIdentity(src) end
    CareerCache[src].department = dept
    Player(src).state:set('career_identity', CareerCache[src], true)
    MySQL.Async.execute('UPDATE players SET department = ? WHERE citizenid = ?', { dept, qbPlayer.PlayerData.citizenid })
    return true
end
exports('SetPlayerDepartment', SetPlayerDepartment)

local function SetPlayerDistrict(src, district)
    local qbPlayer = QBCore.Functions.GetPlayer(src)
    if not qbPlayer then return false end
    if not CareerCache[src] then CareerCache[src] = GetPlayerIdentity(src) end
    CareerCache[src].district = district
    Player(src).state:set('career_identity', CareerCache[src], true)
    MySQL.Async.execute('UPDATE players SET district = ? WHERE citizenid = ?', { district, qbPlayer.PlayerData.citizenid })
    return true
end
exports('SetPlayerDistrict', SetPlayerDistrict)

--- 授予 career 证书：只调 identity（唯一写者），不再写 players.certs / licences。
local function AddPlayerCert(src, certId)
    local qbPlayer = QBCore.Functions.GetPlayer(src)
    if not qbPlayer then return false end
    local qualId = CERT_TO_QUAL[certId]
    if not qualId then return false, 'unknown_cert' end

    local called, granted, reason = pcall(function()
        return exports['core-identity']:service_identity_GrantQualification(
            qbPlayer.PlayerData.citizenid, qualId, 'career', nil, nil, 'career:AddPlayerCert')
    end)
    if not called then return false, 'identity_unavailable' end
    if granted ~= true and reason ~= 'already_active' and reason ~= 'duplicate' then
        return false, reason or 'grant_failed'
    end

    if not CareerCache[src] then CareerCache[src] = GetPlayerIdentity(src) end
    if CareerCache[src] then
        CareerCache[src].certs = ReadCertIds(qbPlayer)
        Player(src).state:set('career_identity', CareerCache[src], true)
    end
    return true
end
exports('AddPlayerCert', AddPlayerCert)

--- 吊销 career 证书：只调 identity；certs 列表由 identity 结果重建。
local function RemovePlayerCert(src, certId)
    local qbPlayer = QBCore.Functions.GetPlayer(src)
    if not qbPlayer then return false end
    local qualId = CERT_TO_QUAL[certId]
    if not qualId then return false, 'unknown_cert' end

    local called, revoked, reason = pcall(function()
        return exports['core-identity']:service_identity_RevokeQualification(
            qbPlayer.PlayerData.citizenid, qualId, 'career', 'career:RemovePlayerCert')
    end)
    if not called then return false, 'identity_unavailable' end
    if revoked ~= true and reason ~= 'already_revoked' then
        return false, reason or 'revoke_failed'
    end

    if not CareerCache[src] then CareerCache[src] = GetPlayerIdentity(src) end
    if CareerCache[src] then
        CareerCache[src].certs = ReadCertIds(qbPlayer)
        Player(src).state:set('career_identity', CareerCache[src], true)
    end
    return true
end
exports('RemovePlayerCert', RemovePlayerCert)

--- 读取单条资质状态（identity 是唯一事实源）。无行返回 nil；导出不可用/返回异常返回 nil, err。
---@param citizenid string
---@param qualId string
---@return string|nil status active|suspended|revoked|expired, string|nil err
local function ReadQualificationStatus(citizenid, qualId)
    if type(citizenid) ~= 'string' or citizenid == '' then
        return nil, 'bad_citizenid'
    end
    local called, row, err = pcall(function()
        return exports['core-identity']:service_identity_GetQualification(citizenid, qualId)
    end)
    if not called then return nil, 'identity_unavailable' end
    if type(row) ~= 'table' then return nil, err end
    local status = row.status
    if status ~= 'active' and status ~= 'suspended'
        and status ~= 'revoked' and status ~= 'expired' then
        return nil, 'invalid_status'
    end
    return status, nil
end

-- ==========================================
--          测试命令 (含组织信息)
-- ==========================================

QBCore.Commands.Add('careertest', '测试多标签+组织+许可证桥接 (Admin)', {}, true, function(source)
    local qbPlayer = QBCore.Functions.GetPlayer(source)
    if not qbPlayer then return end

    TriggerClientEvent('QBCore:Notify', source, '🧪 career v2 联合测试...', 'primary')
    Wait(500)

    local id = exports['custom-career']:GetPlayerIdentity(source)
    if not id then
        TriggerClientEvent('QBCore:Notify', source, '❌ 无法读取身份缓存', 'error')
        return
    end

    TriggerClientEvent('QBCore:Notify', source,
        ('✅ 职业: %s | 组织: %s | 等级: %s | 阶层: %s'):format(
            id.job_label, id.org_label, id.job_grade_name, id.rank_tier), 'success')
    Wait(500)

    local match = exports['custom-career']:PlayerMatchesTags(source, { org = id.org_id, tier = id.rank_tier })
    TriggerClientEvent('QBCore:Notify', source,
        match and '✅ 组织+阶层标签比对一致' or '❌ 标签比对失败', match and 'success' or 'error')
    Wait(500)

    -- 测试不得改坏真实角色的执照状态：先读 air.fixed 原状态再决定是否允许清理。
    --   active                    → Add 幂等验证后保留 active，跳过吊销（skipped_restore）
    --   无行/unclaimed             → Add 产生的测试行用 identity revoke 清掉
    --   suspended/revoked/expired  → 直接跳过，绝不用测试把状态改活
    local pilotQual = CERT_TO_QUAL.pilot_license
    local originalStatus, statusErr = ReadQualificationStatus(
        qbPlayer.PlayerData.citizenid, pilotQual)
    if statusErr then
        TriggerClientEvent('QBCore:Notify', source,
            ('❌ 无法读取飞行执照状态（%s），已跳过执照测试'):format(tostring(statusErr)), 'error')
        print(('[custom-career] /careertest 跳过执照测试：读取 %s 失败（%s）'):format(
            pilotQual, tostring(statusErr)))
    elseif originalStatus == 'suspended' or originalStatus == 'revoked'
        or originalStatus == 'expired' then
        TriggerClientEvent('QBCore:Notify', source,
            ('⏭️ 飞行执照当前状态为 %s，测试不会尝试改写；已跳过执照测试'):format(originalStatus), 'primary')
        print(('[custom-career] /careertest 跳过执照测试：%s 原状态为 %s（不得用测试改活）'):format(
            pilotQual, originalStatus))
    else
        local granted = exports['custom-career']:AddPlayerCert(source, 'pilot_license')
        Wait(500)
        local id2 = exports['custom-career']:GetPlayerIdentity(source)
        local hasCert = false
        for _, c in ipairs((id2 and id2.certs) or {}) do
            if c == 'pilot_license' then hasCert = true end
        end
        TriggerClientEvent('QBCore:Notify', source,
            (granted == true and hasCert) and '✅ 飞行执照授予+桥接成功' or '❌ 执照授予失败',
            (granted == true and hasCert) and 'success' or 'error')
        Wait(500)

        if originalStatus == 'active' then
            -- 原本 active：Add 走 identity 幂等（already_active）。不能调
            -- RemovePlayerCert —— 那会把真实执照吊销；测试只记录 skipped_restore。
            print(('[custom-career] /careertest skipped_restore: %s 原状态 active，保留 active 不吊销'):format(
                pilotQual))
            TriggerClientEvent('QBCore:Notify', source,
                '✅ 飞行执照原为 active（Add 幂等）；已跳过吊销（skipped_restore）', 'success')
        else
            -- 原本无行/unclaimed：测试行由 identity 的 revoke 清掉（状态落 revoked）。
            exports['custom-career']:RemovePlayerCert(source, 'pilot_license')
            local id3 = exports['custom-career']:GetPlayerIdentity(source)
            hasCert = false
            for _, c in ipairs((id3 and id3.certs) or {}) do
                if c == 'pilot_license' then hasCert = true end
            end
            TriggerClientEvent('QBCore:Notify', source,
                not hasCert and '✅ 测试执照已清理' or '❌ 测试执照清理失败',
                not hasCert and 'success' or 'error')
            print(('[custom-career] /careertest restore: %s 原状态 unclaimed，测试行已 revoke'):format(
                pilotQual))
        end
    end

    TriggerClientEvent('QBCore:Notify', source, '🎉 career v2 测试完成', 'success')
end, 'admin')

-- 新增: 查看自己身份
QBCore.Commands.Add('mycareer', '查看你的职业身份信息', {}, false, function(source)
    local id = exports['custom-career']:GetPlayerIdentity(source)
    if not id then
        TriggerClientEvent('QBCore:Notify', source, '身份信息未加载', 'error')
        return
    end
    local lines = {
        ('💼 职业: %s [%s]'):format(id.job_label, id.job_name),
        ('📊 等级: %s'):format(id.job_grade_name),
        ('🏢 组织: %s [%s]'):format(id.org_label, id.org_id),
        ('📐 阶层: %s'):format(id.rank_tier),
    }
    if id.gang_name then
        lines[#lines + 1] = ('🏴 帮派: %s [%s] 等级: %s'):format(id.gang_label, id.gang_name, id.gang_grade_name)
    end
    TriggerClientEvent('chat:addMessage', source, {
        color = { 100, 255, 200 }, multiline = true,
        args = { _L('career_identity_title'), table.concat(lines, '\n') }
    })
end, 'user')

print('[custom-career] 🏢 职业身份服务 v2 已加载 (组织架构: 职业→组织→等级)')
print('[custom-career]   命令: /mycareer /careertest')
