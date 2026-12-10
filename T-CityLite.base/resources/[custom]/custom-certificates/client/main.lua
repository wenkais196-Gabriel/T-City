local QBCore = exports['qb-core']:GetCoreObject()
local PlayerData = {}

-- ==========================================
--  客户端缓存（高性能：内存查询，零 DB 访问）
-- ==========================================

local licenseCache = {}       -- { driver = true, pilot = false, ... } legacy 兜底
local certStatusCache = {}    -- { driver = 'held', pilot = 'unclaimed', ... } legacy 兜底
local qualCache = {}          -- S4b：metadata.identity.quals（权威投影）
local hasProjection = false

-- 证件类型 → identity 资质目录键
local CERT_TO_QUAL = {
    driver = 'drive.light',
    heavy = 'drive.heavy',
    pilot = 'air.fixed',
    boat = 'boat',
    weapon = 'weapon',
    hazmat = 'hazmat',
}

--- 刷新本地缓存（从 PlayerData 读取，O(1)）
local function RefreshCache()
    if not PlayerData or not PlayerData.metadata then return end
    local licences = PlayerData.metadata['licences']
    local certStatus = PlayerData.metadata['cert_status']
    local identity = PlayerData.metadata['identity']

    if licences then
        licenseCache = licences
    end
    if certStatus then
        certStatusCache = certStatus
    end

    hasProjection = type(identity) == 'table' and type(identity.quals) == 'table'
    qualCache = hasProjection and identity.quals or {}
end

--- 资质状态归一成 legacy 状态名；投影存在时它是权威。
local function GetQualStatus(certType)
    if hasProjection then
        local qualId = CERT_TO_QUAL[certType]
        local row = qualId and qualCache[qualId] or nil
        if type(row) == 'table' and type(row.status) == 'string' then
            if row.status == 'active' then return 'held' end
            if row.status == 'suspended' or row.status == 'revoked'
                or row.status == 'expired' then
                return row.status
            end
        end
        return 'unclaimed'
    end
    local status = certStatusCache[certType]
    if status == 'held' or status == 'suspended' or status == 'revoked'
        or status == 'expired' then
        return status
    end
    if licenseCache[certType] == true then return 'held' end
    return 'unclaimed'
end

--- 航空硬拦：投影里 air.fixed 或 air.rotary 为 active；无投影回退 legacy pilot。
local function CanFly()
    if hasProjection then
        local fixed = qualCache['air.fixed']
        local rotary = qualCache['air.rotary']
        return (type(fixed) == 'table' and fixed.status == 'active')
            or (type(rotary) == 'table' and rotary.status == 'active')
    end
    return licenseCache['pilot'] == true and certStatusCache['pilot'] == 'held'
end

-- ==========================================
--  Exports（供 qb-garages 等其他资源以 O(1) 客户端速度查询）
-- ==========================================

--- 检查玩家是否持有指定证件
exports('HasLicense', function(certType)
    return GetQualStatus(certType) == 'held'
end)

--- 获取证件状态字符串
exports('GetLicenseStatus', function(certType)
    return GetQualStatus(certType)
end)

--- 获取所有证件状态
exports('GetAllLicenses', function()
    local result = {}
    for certType, config in pairs(Config.CertificateTypes) do
        local status = GetQualStatus(certType)
        result[certType] = {
            label = config.label,
            hasAuthority = status == 'held',
            status = status,
        }
    end
    return result
end)

--- 根据车辆类别获取所需的证件类型
exports('GetRequiredLicenseForVehicleClass', function(vehicleClass)
    for certType, config in pairs(Config.CertificateTypes) do
        for _, vc in ipairs(config.vehicleClasses) do
            if vc == vehicleClass then
                return certType
            end
        end
    end
    return nil
end)

--- 检查玩家是否可以驾驶指定车辆类别
--- 🔧 P0 修复: 恢复真实校验 — 航空器(15/16)必须持有 pilot 执照且状态为 held
exports('CanDriveVehicleClass', function(vehicleClass)
    local requiredLicense = nil
    for certType, config in pairs(Config.CertificateTypes) do
        for _, vc in ipairs(config.vehicleClasses) do
            if vc == vehicleClass then
                requiredLicense = certType
                break
            end
        end
        if requiredLicense then break end
    end
    -- 无证件要求的车辆类别（如 emergency、military、cycle 等）始终允许
    if not requiredLicense then return true end

    -- 🛡️ 航空器(15=直升机, 16=飞机)强制校验
    if vehicleClass == 15 or vehicleClass == 16 then
        -- 豁免: 警局/医护执勤期间 (方便救援/拦截)
        local jobData = QBCore.Functions.GetPlayerData().job
        if jobData and (jobData.type == 'leo' or jobData.type == 'ems') and jobData.onduty then
            return true
        end
        -- 平民玩家必须持有 air.fixed / air.rotary（投影 active）；无投影回退 legacy pilot
        return CanFly()
    end

    -- 其他需要执照的载具类别：允许无证驾驶以方便警察扮演
    return true
end)

-- ==========================================
--  事件处理：数据同步
-- ==========================================

RegisterNetEvent('QBCore:Client:OnPlayerLoaded', function()
    PlayerData = QBCore.Functions.GetPlayerData()
    RefreshCache()
end)

RegisterNetEvent('QBCore:Player:SetPlayerData', function(val)
    PlayerData = val
    RefreshCache()
end)

-- 🔧 强制刷新缓存 —— 服务端发完执照后直接推送，绕开 QBCore 事件链路竞态
RegisterNetEvent('custom-certificates:client:ForceRefreshCache', function()
    PlayerData = QBCore.Functions.GetPlayerData()
    RefreshCache()
end)

-- ==========================================
--  启动
-- ==========================================

AddEventHandler('onResourceStart', function(res)
    if res ~= GetCurrentResourceName() then return end
    PlayerData = QBCore.Functions.GetPlayerData()
    RefreshCache()
end)

-- 🔧 P0 修复: 1000ms 慢循环 — 无证平民驾驶航空器时强制切断引擎并踢出
CreateThread(function()
    while true do
        Wait(1000)
        local ped = PlayerPedId()
        if IsPedInAnyVehicle(ped, false) then
            local veh = GetVehiclePedIsIn(ped, false)
            if GetPedInVehicleSeat(veh, -1) == ped then
                local vehClass = GetVehicleClass(veh)
                if vehClass == 15 or vehClass == 16 then
                    -- 豁免警医执勤
                    local jobData = QBCore.Functions.GetPlayerData().job
                    local isService = jobData and (jobData.type == 'leo' or jobData.type == 'ems') and jobData.onduty
                    if not isService then
                        local hasLicense = CanFly()
                        if not hasLicense then
                            SetVehicleEngineOn(veh, false, true, true)
                            TaskLeaveVehicle(ped, veh, 0)
                            QBCore.Functions.Notify('🚨 警告：你没有飞行执照，系统已强行切断航空器引擎！', 'error', 5000)
                        end
                    end
                end
            end
        end
    end
end)
