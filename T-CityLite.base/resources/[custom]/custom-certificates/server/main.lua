local QBCore = exports['qb-core']:GetCoreObject()

-- ==========================================
--  资质适配层（S4b）：唯一写者是 core-identity
-- ==========================================
--
-- 本资源不再写 metadata.licences / metadata.cert_status；所有状态变更走
-- `exports['core-identity']:service_identity_*`，投影由 core-identity 刷新。
-- 读取优先 metadata.identity.quals，未投影时才回退 legacy 字段（迁移期双读）。

--- 证件类型 → identity 资质目录键（单一映射，反向表由它生成）。
local CERT_TO_QUAL = {
    driver = 'drive.light',
    heavy = 'drive.heavy',
    pilot = 'air.fixed',
    boat = 'boat',
    weapon = 'weapon',
    hazmat = 'hazmat',
}

local QUAL_TO_CERT = {}
for certType, qualId in pairs(CERT_TO_QUAL) do
    QUAL_TO_CERT[qualId] = certType
end

local ISSUER_FALLBACK = 'certificates'

--- 获取玩家的 cert_status 表（legacy 兜底读取）
local function GetCertStatus(player)
    if not player or not player.PlayerData or not player.PlayerData.metadata then
        return nil
    end
    return player.PlayerData.metadata['cert_status']
end

--- 获取玩家的 licences 表（legacy 兜底读取）
local function GetLicences(player)
    if not player or not player.PlayerData or not player.PlayerData.metadata then
        return nil
    end
    return player.PlayerData.metadata['licences']
end

--- 验证证件类型是否合法
local function IsValidCertType(certType)
    return Config.CertificateTypes[certType] ~= nil
end

--- 生成序列号
local function GenerateSerial(player, certType)
    return Config.GenerateSerial(player.PlayerData.citizenid, certType)
end

--- 调 identity 导出的统一入口。
--- FiveM 的 export 方法用冒号调用（代理会剥 self）；测试桩是普通表时也按同一形状
--- 实现，所以这里显式把 proxy 作为 self 传进去。
--- @return boolean ok, string|nil detail
local function identityCall(methodName, ...)
    local proxy = exports['core-identity']
    local fn = type(proxy) == 'table' and proxy[methodName] or nil
    if type(fn) ~= 'function' then
        return false, 'identity_unavailable'
    end
    local called, result, detail = pcall(fn, proxy, ...)
    if not called then
        return false, 'identity_unavailable'
    end
    return result, detail
end

--- 资质状态归一成 legacy 状态名：active → held，其余原样。
--- 投影存在（ quals 是表）就是权威；无行 = unclaimed，不回退 legacy。
local function GetProjectedStatus(player, certType)
    if not player or not player.PlayerData then
        return 'unclaimed'
    end
    local metadata = player.PlayerData.metadata
    local identity = type(metadata) == 'table' and metadata.identity or nil
    local quals = type(identity) == 'table' and identity.quals or nil
    local qualId = CERT_TO_QUAL[certType]
    if type(quals) == 'table' and qualId then
        local row = quals[qualId]
        if type(row) == 'table' and type(row.status) == 'string' then
            if row.status == 'active' then return 'held' end
            if row.status == 'suspended' or row.status == 'revoked'
                or row.status == 'expired' then
                return row.status
            end
        end
        return 'unclaimed'
    end

    local certStatus = GetCertStatus(player)
    local status = type(certStatus) == 'table' and certStatus[certType] or nil
    if status == 'held' or status == 'suspended' or status == 'revoked'
        or status == 'expired' then
        return status
    end
    local licences = GetLicences(player)
    if type(licences) == 'table' and licences[certType] == true then
        return 'held'
    end
    return 'unclaimed'
end

--- identity 失败码 → 兼容旧调用方的错误码。
local function mapFailure(detail, player, certType)
    if detail == 'already_active' then
        return 'already_held'
    end
    if detail == 'use_reinstate' then
        return ('license_%s_use_reinstate'):format(GetProjectedStatus(player, certType))
    end
    return detail or 'license_update_failed'
end

local GrantLicense
local RevokeLicense
local SuspendLicense

--- 设置证件状态（兼容入口）：held→Grant、suspended→Suspend、revoked→Revoke。
--- unclaimed 是“没有资质”的投影值，不允许通过这个入口改回去。
local function SetLicenseStatus(source, certType, newStatus, issuer, reason)
    if not IsValidCertType(certType) then
        return false, ('invalid certificate type: %s'):format(certType)
    end
    if newStatus == 'held' then
        return GrantLicense(source, certType, issuer)
    elseif newStatus == 'suspended' then
        return SuspendLicense(source, certType, issuer, reason)
    elseif newStatus == 'revoked' then
        return RevokeLicense(source, certType, issuer, reason)
    elseif newStatus == 'unclaimed' then
        return false, 'unclaimed_not_allowed'
    end
    return false, ('invalid status: %s'):format(tostring(newStatus))
end

--- 授予证件。状态写入走 identity；suspended/revoked 只能 reinstate。
--- @param source number
--- @param certType string
--- @param issuer string|nil 发证机关/操作者（审计用，默认 certificates）
--- @param ref string|nil 幂等 ref（可选）
--- @param expiresAt string|number|nil
--- @param evidenceRef string|nil
--- @return boolean success
--- @return string message
GrantLicense = function(source, certType, issuer, ref, expiresAt, evidenceRef)
    if not IsValidCertType(certType) then
        return false, ('invalid certificate type: %s'):format(tostring(certType))
    end
    local player = QBCore.Functions.GetPlayer(source)
    if not player then return false, 'player not found' end

    local currentStatus = GetProjectedStatus(player, certType)
    if currentStatus == 'held' then
        return false, 'already_held'
    end
    -- 已吊销/暂停的证只能由 ReinstateLicense 恢复（执法/发证机关操作）；
    -- 市政厅、商店、任务奖励都是自助路径，不能把 revoked/suspended 买回 held。
    if currentStatus == 'suspended' or currentStatus == 'revoked' then
        return false, ('license_%s_use_reinstate'):format(currentStatus)
    end

    local ok, detail = identityCall(
        'service_identity_GrantQualification',
        player.PlayerData.citizenid,
        CERT_TO_QUAL[certType],
        issuer or ISSUER_FALLBACK,
        ref,
        expiresAt,
        evidenceRef or ('certificates:grant:' .. certType))
    if ok == true then
        return true, ('license %s granted'):format(certType)
    end
    if detail == 'duplicate' then
        return true, 'duplicate'
    end
    return false, mapFailure(detail, player, certType)
end

--- 吊销证件（保留实体证件移除；状态写 identity）
RevokeLicense = function(source, certType, issuer, reason)
    if not IsValidCertType(certType) then
        return false, ('invalid certificate type: %s'):format(tostring(certType))
    end
    local player = QBCore.Functions.GetPlayer(source)
    if not player then return false, 'player not found' end

    -- 移除实体证件物品
    local certConfig = Config.CertificateTypes[certType]
    if certConfig and certConfig.item then
        local items = player.PlayerData.items
        if items then
            for _, item in pairs(items) do
                if item and item.name == certConfig.item then
                    exports['qb-inventory']:RemoveItem(source, certConfig.item, 1, false, item.slot,
                        'certificates:revokeLicense')
                    break
                end
            end
        end
    end

    local ok, detail = identityCall(
        'service_identity_RevokeQualification',
        player.PlayerData.citizenid,
        CERT_TO_QUAL[certType],
        issuer or ISSUER_FALLBACK,
        reason or 'certificates:revoke')
    if ok == true then
        return true, ('license %s revoked'):format(certType)
    end
    if detail == 'already_revoked' then
        return true, 'already_revoked'
    end
    return false, mapFailure(detail, player, certType)
end

--- 暂停证件（状态写 identity）
SuspendLicense = function(source, certType, issuer, reason)
    if not IsValidCertType(certType) then
        return false, ('invalid certificate type: %s'):format(tostring(certType))
    end
    local player = QBCore.Functions.GetPlayer(source)
    if not player then return false, 'player not found' end

    local ok, detail = identityCall(
        'service_identity_SuspendQualification',
        player.PlayerData.citizenid,
        CERT_TO_QUAL[certType],
        issuer or ISSUER_FALLBACK,
        reason or 'certificates:suspend')
    if ok == true then
        return true, ('license %s suspended'):format(certType)
    end
    if detail == 'already_suspended' then
        return true, 'already_suspended'
    end
    return false, mapFailure(detail, player, certType)
end

--- 恢复证件（从暂停/吊销/过期恢复）。必须换新 ref；默认由本适配器生成。
local function ReinstateLicense(source, certType, issuer, evidenceRef, ref)
    if not IsValidCertType(certType) then
        return false, ('invalid certificate type: %s'):format(tostring(certType))
    end
    local player = QBCore.Functions.GetPlayer(source)
    if not player then return false, 'player not found' end

    local currentStatus = GetProjectedStatus(player, certType)
    if currentStatus ~= 'suspended' and currentStatus ~= 'revoked'
        and currentStatus ~= 'expired' then
        return false, ('license %s is not suspended or revoked (current: %s)')
            :format(certType, currentStatus)
    end

    local newRef = ref or ('certs:reinstate:%s:%d:%d'):format(
        certType, os.time(), math.random(1, 1000000))
    local ok, detail = identityCall(
        'service_identity_ReinstateQualification',
        player.PlayerData.citizenid,
        CERT_TO_QUAL[certType],
        issuer or ISSUER_FALLBACK,
        newRef,
        evidenceRef or 'certificates:reinstate',
        nil)
    if ok == true then
        return true, ('license %s reinstated'):format(certType)
    end
    return false, mapFailure(detail, player, certType)
end

--- 发放实体证件物品（市政厅申领）
--- @param source number
--- @param certType string
--- @return boolean success
--- @return string message
local function IssueCertificate(source, certType)
    if not IsValidCertType(certType) then
        return false, ('invalid certificate type: %s'):format(certType)
    end
    if certType == 'weapon' then
        -- weaponlicense 走旧的市政厅逻辑
        return false, 'weapon license uses legacy cityhall flow'
    end

    local player = QBCore.Functions.GetPlayer(source)
    if not player then return false, 'player not found' end

    local licences = GetLicences(player)
    local hasLegacyAuthority = type(licences) == 'table' and licences[certType] == true

    -- S2 影子探针：legacy 口径 = licences[certType]==true 且 cert_status 不是
    -- suspended/revoked。新判定从 metadata.identity.quals 读（S4b 的派生投影），
    -- 两边数据源不同，才测得出漂移。探针不改旧判定、失败静默。
    local legacyCertStatus = GetCertStatus(player) or {}
    local legacyStatus = legacyCertStatus[certType] or 'unclaimed'
    local legacyLicence = hasLegacyAuthority
    local legacyAllowed = legacyLicence
        and legacyStatus ~= 'suspended'
        and legacyStatus ~= 'revoked'
    local legacyReason = nil
    if not legacyLicence then
        legacyReason = 'qual_missing'
    elseif legacyStatus == 'suspended' then
        legacyReason = 'qual_suspended'
    elseif legacyStatus == 'revoked' then
        legacyReason = 'qual_revoked'
    end
    pcall(function()
        exports['core-identity']:service_identity_Shadow(
            source, 'cert.issue', legacyAllowed, legacyReason, nil,
            { qual_id = certType })
    end)

    local status = GetProjectedStatus(player, certType)
    if status == 'suspended' then
        return false, ('your %s is suspended — cannot issue certificate'):format(certType)
    end
    if status == 'revoked' then
        return false, ('your %s is revoked — cannot issue certificate'):format(certType)
    end
    if status == 'expired' then
        return false, ('your %s has expired — contact police or career system'):format(certType)
    end

    -- 只有 held（或 legacy 不一致：licences=true 但缺少 cert_status）才能领实体卡。
    -- 真正 unclaimed 的玩家必须先在市政厅/驾校拿到资质，不能靠补卡自助授权。
    local needsGrant = false
    if status == 'unclaimed' then
        if not hasLegacyAuthority then
            return false, ('you do not have %s authority — contact police or career system')
                :format(certType)
        end
        needsGrant = true
    end

    local certConfig = Config.CertificateTypes[certType]
    local itemName = certConfig.item

    -- 检查背包是否已有实体证件
    local hasPhysical = false
    local items = player.PlayerData.items
    if items then
        for _, item in pairs(items) do
            if item and item.name == itemName then
                hasPhysical = true
                break
            end
        end
    end

    if hasPhysical then
        return false, ('you already have your %s certificate in your inventory'):format(certConfig.label)
    end

    -- 扣费 (routes through Player.Functions → EconomyService bridge → DirtyFlush + events)
    local cost = certConfig.cost
    if not player.Functions.RemoveMoney('cash', cost, ('certificate-%s'):format(certType)) then
        return false, ('you need $%s cash to issue the certificate'):format(cost)
    end

    -- 生成序列号并发放物品
    local serial = GenerateSerial(player, certType)
    local info = {
        firstname = player.PlayerData.charinfo.firstname,
        lastname = player.PlayerData.charinfo.lastname,
        birthdate = player.PlayerData.charinfo.birthdate,
        citizenid = player.PlayerData.citizenid,
        serial = serial,
        type = certConfig.label,
        certType = certType,
    }

    local added = exports['qb-inventory']:AddItem(source, itemName, 1, false, info,
        ('certificates:issueCertificate:%s'):format(certType))
    if not added then
        -- 退款
        player.Functions.AddMoney('cash', cost, 'certificate-refund')
        return false, 'failed to add certificate item — $%s refunded'
    end

    -- 状态写入走 identity；失败必须退物 + 退款（先扣费后授权，失败可回滚）。
    if needsGrant then
        local granted, err = GrantLicense(
            source, certType, 'certificates', nil, nil, 'certificates:issue')
        if not granted and err ~= 'already_held' then
            exports['qb-inventory']:RemoveItem(source, itemName, 1, false,
                'certificates:issue-rollback')
            player.Functions.AddMoney('cash', cost, 'certificate-issue-refund')
            return false, err or 'failed to update license status'
        end
    end

    TriggerClientEvent('qb-inventory:client:ItemBox', source, QBCore.Shared.Items[itemName], 'add')
    TriggerClientEvent('QBCore:Notify', source,
        ('You have received your %s (Serial: %s) for $%s'):format(certConfig.label, serial, cost), 'success', 5000)

    return true, serial
end

-- ==========================================
--  Exports（供其他资源调用）
-- ==========================================

exports('GetLicenseStatus', function(source, certType)
    local player = QBCore.Functions.GetPlayer(source)
    if not player then return nil end
    return GetProjectedStatus(player, certType)
end)

exports('HasLicense', function(source, certType)
    local player = QBCore.Functions.GetPlayer(source)
    if not player then return false end
    return GetProjectedStatus(player, certType) == 'held'
end)

exports('GetCertificateSerial', function(source, certType)
    -- 序列号在实体物品的 info 里，这里返回计算值
    local player = QBCore.Functions.GetPlayer(source)
    if not player then return nil end
    if GetProjectedStatus(player, certType) ~= 'held' then return nil end
    return Config.GenerateSerial(player.PlayerData.citizenid, certType)
end)

exports('SetLicenseStatus', SetLicenseStatus)
exports('GrantLicense', GrantLicense)
exports('RevokeLicense', RevokeLicense)
exports('SuspendLicense', SuspendLicense)
exports('ReinstateLicense', ReinstateLicense)
exports('IssueCertificate', IssueCertificate)
exports('GetVehicleLicenseMap', function()
    local map = {}
    for certType, config in pairs(Config.CertificateTypes) do
        for _, vc in ipairs(config.vehicleClasses) do
            map[vc] = certType
        end
    end
    return map
end)

-- ==========================================
--  网络事件（供 qb-menu / police / career 调用）
-- ==========================================

RegisterNetEvent('certificates:server:IssueCertificate', function(certType)
    local src = source
    -- 实体卡补办是自助路径：issuer 只表示来源，不产生新的发证权力。
    local success, msg = IssueCertificate(src, certType)
    if not success then
        TriggerClientEvent('QBCore:Notify', src, msg, 'error', 5000)
    end
end)

RegisterNetEvent('certificates:server:GrantLicense', function(targetId, certType)
    local src = source
    -- 🛡️ Security: 权限检查 — 仅警察/法官/管理员可授予证件
    local caller = QBCore.Functions.GetPlayer(src)
    if not caller then return end
    local callerJob = caller.PlayerData.job.name
    local isAdmin = QBCore.Functions.HasPermission(src, 'admin')
    if callerJob ~= 'police' and callerJob ~= 'judge' and not isAdmin then
        print(('[SECURITY] certificates:server:GrantLicense blocked — unauthorized caller %s (job=%s)'):format(GetPlayerName(src), callerJob))
        return
    end
    local issuer = isAdmin and 'admin' or callerJob
    local success, msg = GrantLicense(tonumber(targetId), certType, issuer)
    if success then
        TriggerClientEvent('QBCore:Notify', src, ('Granted %s license to player %s'):format(certType, targetId),
            'success', 5000)
    else
        TriggerClientEvent('QBCore:Notify', src, msg, 'error', 5000)
    end
end)

RegisterNetEvent('certificates:server:RevokeLicense', function(targetId, certType)
    local src = source
    -- 🛡️ Security: 权限检查
    local caller = QBCore.Functions.GetPlayer(src)
    if not caller then return end
    local callerJob = caller.PlayerData.job.name
    local isAdmin = QBCore.Functions.HasPermission(src, 'admin')
    if callerJob ~= 'police' and callerJob ~= 'judge' and not isAdmin then return end
    local issuer = isAdmin and 'admin' or callerJob
    local success, msg = RevokeLicense(tonumber(targetId), certType, issuer,
        'certificates:server:revoke')
    if success then
        TriggerClientEvent('QBCore:Notify', src, ('Revoked %s license from player %s'):format(certType, targetId),
            'success', 5000)
    else
        TriggerClientEvent('QBCore:Notify', src, msg, 'error', 5000)
    end
end)

RegisterNetEvent('certificates:server:SuspendLicense', function(targetId, certType)
    local src = source
    -- 🛡️ Security: 权限检查
    local caller = QBCore.Functions.GetPlayer(src)
    if not caller then return end
    local callerJob = caller.PlayerData.job.name
    local isAdmin = QBCore.Functions.HasPermission(src, 'admin')
    if callerJob ~= 'police' and callerJob ~= 'judge' and not isAdmin then return end
    local issuer = isAdmin and 'admin' or callerJob
    local success, msg = SuspendLicense(tonumber(targetId), certType, issuer,
        'certificates:server:suspend')
    if success then
        TriggerClientEvent('QBCore:Notify', src, ('Suspended %s license for player %s'):format(certType, targetId),
            'success', 5000)
    else
        TriggerClientEvent('QBCore:Notify', src, msg, 'error', 5000)
    end
end)

RegisterNetEvent('certificates:server:ReinstateLicense', function(targetId, certType)
    local src = source
    -- 🛡️ Security: 权限检查
    local caller = QBCore.Functions.GetPlayer(src)
    if not caller then return end
    local callerJob = caller.PlayerData.job.name
    local isAdmin = QBCore.Functions.HasPermission(src, 'admin')
    if callerJob ~= 'police' and callerJob ~= 'judge' and not isAdmin then return end
    local issuer = isAdmin and 'admin' or callerJob
    local success, msg = ReinstateLicense(tonumber(targetId), certType, issuer,
        'certificates:server:reinstate')
    if success then
        TriggerClientEvent('QBCore:Notify', src, ('Reinstated %s license for player %s'):format(certType, targetId),
            'success', 5000)
    else
        TriggerClientEvent('QBCore:Notify', src, msg, 'error', 5000)
    end
end)

-- ==========================================
--  回调（供客户端查询）
-- ==========================================

QBCore.Functions.CreateCallback('certificates:server:GetPlayerLicenses', function(source, cb)
    local player = QBCore.Functions.GetPlayer(source)
    if not player then return cb({}) end

    local result = {}
    for certType, config in pairs(Config.CertificateTypes) do
        local status = GetProjectedStatus(player, certType)
        result[certType] = {
            label = config.label,
            hasAuthority = status == 'held',
            status = status,
            cost = config.cost,
            item = config.item,
        }
    end

    cb(result)
end)

-- ==========================================
--  启动日志
-- ==========================================

print('[custom-certificates] Certificate License System loaded successfully')
-- 按配置输出，别再手写一份：手写的清单漏了 hazmat 之后，启动日志一直在骗人
-- （配置里有、发证正常，日志却报旧的五个类型）。
do
    local names = {}
    for certType in pairs(Config.CertificateTypes) do names[#names + 1] = certType end
    table.sort(names)
    print(('[custom-certificates] Registered types: %s'):format(table.concat(names, ', ')))
end
print('[custom-certificates] Exports: GetLicenseStatus, HasLicense, GetCertificateSerial, SetLicenseStatus, GrantLicense, RevokeLicense, SuspendLicense, ReinstateLicense, IssueCertificate')
