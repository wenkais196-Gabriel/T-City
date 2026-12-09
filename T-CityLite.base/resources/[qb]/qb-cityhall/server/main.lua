local QBCore = exports['qb-core']:GetCoreObject()
local availableJobs = Config.AvailableJobs

-- Exports

local function AddCityJob(jobName, toCH)
    if availableJobs[jobName] then return false, 'already added' end
    availableJobs[jobName] = {
        ['label'] = toCH.label,
        ['isManaged'] = toCH.isManaged
    }
    return true, 'success'
end

exports('AddCityJob', AddCityJob)

-- Functions

-- 已经拿过的东西不再发：原来任何玩家可以反复触发 `qb-cityhall:server:getIDs`，
-- 每次都给一份 phone / id_card / driver_license（等于无限刷物品）。
local function alreadyHas(Player, item)
    local items = Player.PlayerData and Player.PlayerData.items
    if type(items) ~= 'table' then return false end
    for _, invItem in pairs(items) do
        if type(invItem) == 'table' and invItem.name == item and (invItem.amount or 0) > 0 then
            return true
        end
    end
    return false
end

local function giveStarterItems(src, Player)
    if not Player then return end
    for _, v in pairs(QBCore.Shared.StarterItems) do
        if type(v) == 'table' and type(v.item) == 'string' and not alreadyHas(Player, v.item) then
            local info = {}
            local charinfo = Player.PlayerData.charinfo or {}
            if v.item == 'id_card' then
                info.citizenid = Player.PlayerData.citizenid
                info.firstname = charinfo.firstname
                info.lastname = charinfo.lastname
                info.birthdate = charinfo.birthdate
                info.gender = charinfo.gender
                info.nationality = charinfo.nationality
            elseif v.item == 'driver_license' then
                info.firstname = charinfo.firstname
                info.lastname = charinfo.lastname
                info.birthdate = charinfo.birthdate
                info.type = 'Class C Driver License'
            end
            exports['qb-inventory']:AddItem(src, v.item, 1, false, info, 'qb-cityhall:giveStarterItems')
        end
    end
end

-- Callbacks

QBCore.Functions.CreateCallback('qb-cityhall:server:receiveJobs', function(_, cb)
    cb(availableJobs)
end)

QBCore.Functions.CreateCallback('qb-cityhall:server:getIdentityData', function(source, cb, hallId)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({}) end

    local licensesMeta = Player.PlayerData.metadata['licences']
    local certStatus = Player.PlayerData.metadata['cert_status']
    local availableLicenses = {}

    for license, data in pairs(Config.Cityhalls[hallId].licenses) do
        if not data.metadata then
            -- 无 metadata 的物品（如 id_card）始终显示
            data.canApply = true
            data.applyLabel = data.label
            availableLicenses[license] = data
        elseif certStatus then
            local status = certStatus[data.metadata] or 'unclaimed'
            if status == 'suspended' then
                -- 显示但标注暂停
                data.canApply = false
                data.applyLabel = data.label .. ' [SUSPENDED — Contact Police]'
                availableLicenses[license] = data
            elseif status == 'revoked' then
                -- 显示但标注吊销
                data.canApply = false
                data.applyLabel = data.label .. ' [REVOKED — Contact Police]'
                availableLicenses[license] = data
            elseif status == 'held' then
                -- 已有权限，检查是否有实体证件
                local hasItem = false
                local items = Player.PlayerData.items
                if items then
                    for _, invItem in pairs(items) do
                        if invItem and invItem.name == license then
                            hasItem = true
                            break
                        end
                    end
                end
                if hasItem then
                    data.canApply = false
                    data.applyLabel = data.label .. ' [ALREADY IN INVENTORY]'
                else
                    data.canApply = true
                    data.applyLabel = data.label .. ' (Re-issue — $' .. data.cost .. ')'
                end
                availableLicenses[license] = data
            else
                -- unclaimed：首次申领
                data.canApply = true
                data.applyLabel = data.label .. ' — $' .. data.cost
                availableLicenses[license] = data
            end
        else
            -- 向后兼容：没有 cert_status 的老玩家
            local hasAuthority = licensesMeta and licensesMeta[data.metadata]
            if hasAuthority then
                data.canApply = true
                data.applyLabel = data.label .. ' (Re-issue — $' .. data.cost .. ')'
            else
                data.canApply = true
                data.applyLabel = data.label .. ' — $' .. data.cost
            end
            availableLicenses[license] = data
        end
    end

    cb(availableLicenses)
end)

-- Events

RegisterNetEvent('qb-cityhall:server:requestId', function(item, hall)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    -- 🔒 hall / item 都来自客户端：`Config.Cityhalls` 是数组，坏下标会让这一行抛错；
    --    item 必须是字符串（原来直接拿去索引 licenses）。
    hall = tonumber(hall)
    local cityhall = hall and Config.Cityhalls[hall] or nil
    if type(cityhall) ~= 'table' or type(item) ~= 'string' then return end
    local itemInfo = cityhall.licenses[item]
    if not itemInfo then return end

    local certType = type(itemInfo.metadata) == 'string' and itemInfo.metadata or nil

    local function fail(reason, notify)
        -- 不打印 citizenid：requestId 本身能定位到请求，item + reason 足够排查。
        print(('[qb-cityhall] requestId failed item=%s reason=%s'):format(item, reason))
        if notify then
            TriggerClientEvent('QBCore:Notify', src, notify, 'error', 5000)
        end
    end

    -- 对于证件类物品，先检查背包是否已有实体证件（防止重复申领）
    local licenseStatus = nil
    if certType then
        local items = Player.PlayerData.items
        if items then
            for _, invItem in pairs(items) do
                if invItem and invItem.name == item then
                    TriggerClientEvent('QBCore:Notify', src,
                        ('You already have your %s certificate in your inventory'):format(itemInfo.label), 'error', 5000)
                    return
                end
            end
        end

        -- ① 状态校验必须在扣费之前：revoked/suspended 是执法/发证机关的状态，
        --    市政厅是自助路径，不能现金买回（恢复只能走 reinstate / 补办）。
        licenseStatus = exports['custom-certificates']:GetLicenseStatus(src, certType)
        if licenseStatus == 'suspended' or licenseStatus == 'revoked' then
            fail(('license_%s_use_reinstate'):format(licenseStatus),
                ('%s is %s — contact police / reinstatement'):format(itemInfo.label, licenseStatus))
            return
        end

        -- S9b：pilot 首次发照必须先通过 LSIA 航校考试。只在开关打开时拦；
        -- 默认 pilot_exam_required=0 完全保持现状。held 补卡与 suspended/revoked
        -- 恢复各有自己的路径，不能在这里被误拦。
        if certType == 'pilot' and licenseStatus == 'unclaimed'
            and GetConvarInt('pilot_exam_required', 0) == 1 then
            fail('exam_required',
                'Pilot license requires the flight exam at LSIA flight school')
            return
        end
    end

    -- ② 扣费：cost 为 0 是合法的（免费项目）。P1-5 之后 RemoveMoney(0) 返回 false
    --    （金额必须 > 0），不判这一下会把免费项目卡成"钱不够"。
    local cost = tonumber(itemInfo.cost) or 0
    if cost > 0 then
        if not Player.Functions.RemoveMoney('cash', cost, 'cityhall id') then
            fail('insufficient_money',
                ('You don\'t have enough money on you, you need %s cash'):format(cost))
            return
        end
    end

    local info = {}
    if item == 'id_card' then
        info.citizenid = Player.PlayerData.citizenid
        info.firstname = Player.PlayerData.charinfo.firstname
        info.lastname = Player.PlayerData.charinfo.lastname
        info.birthdate = Player.PlayerData.charinfo.birthdate
        info.gender = Player.PlayerData.charinfo.gender
        info.nationality = Player.PlayerData.charinfo.nationality
    elseif item == 'driver_license' then
        info.firstname = Player.PlayerData.charinfo.firstname
        info.lastname = Player.PlayerData.charinfo.lastname
        info.birthdate = Player.PlayerData.charinfo.birthdate
        info.type = 'Class C Driver License'
        info.serial = ('cert-driver-%s'):format(Player.PlayerData.citizenid)
        info.citizenid = Player.PlayerData.citizenid
    elseif item == 'weaponlicense' then
        info.firstname = Player.PlayerData.charinfo.firstname
        info.lastname = Player.PlayerData.charinfo.lastname
        info.birthdate = Player.PlayerData.charinfo.birthdate
        info.serial = ('cert-weapon-%s'):format(Player.PlayerData.citizenid)
        info.citizenid = Player.PlayerData.citizenid
    elseif item == 'pilot_license' then
        info.firstname = Player.PlayerData.charinfo.firstname
        info.lastname = Player.PlayerData.charinfo.lastname
        info.birthdate = Player.PlayerData.charinfo.birthdate
        info.type = 'Pilot License'
        info.serial = ('cert-pilot-%s'):format(Player.PlayerData.citizenid)
        info.citizenid = Player.PlayerData.citizenid
    elseif item == 'boat_license' then
        info.firstname = Player.PlayerData.charinfo.firstname
        info.lastname = Player.PlayerData.charinfo.lastname
        info.birthdate = Player.PlayerData.charinfo.birthdate
        info.type = 'Boat License'
        info.serial = ('cert-boat-%s'):format(Player.PlayerData.citizenid)
        info.citizenid = Player.PlayerData.citizenid
    elseif item == 'heavy_license' then
        info.firstname = Player.PlayerData.charinfo.firstname
        info.lastname = Player.PlayerData.charinfo.lastname
        info.birthdate = Player.PlayerData.charinfo.birthdate
        info.type = 'Heavy Vehicle License'
        info.serial = ('cert-heavy-%s'):format(Player.PlayerData.citizenid)
        info.citizenid = Player.PlayerData.citizenid
    elseif item == 'hazmat_license' then
        info.firstname = Player.PlayerData.charinfo.firstname
        info.lastname = Player.PlayerData.charinfo.lastname
        info.birthdate = Player.PlayerData.charinfo.birthdate
        info.type = 'Hazardous Materials License'
        info.serial = ('cert-hazmat-%s'):format(Player.PlayerData.citizenid)
        info.citizenid = Player.PlayerData.citizenid
    else
        if cost > 0 then
            Player.Functions.AddMoney('cash', cost, 'cityhall-unknown-item-refund')
        end
        fail('unknown_item')
        return false
    end

    -- ③ 发物：失败必须把刚扣的钱退回去。
    if not exports['qb-inventory']:AddItem(source, item, 1, false, info, 'qb-cityhall:server:requestId') then
        if cost > 0 then
            Player.Functions.AddMoney('cash', cost, 'cityhall-refund')
        end
        fail('add_item_failed',
            ('Failed to add %s — $%s refunded'):format(itemInfo.label, cost))
        return
    end

    -- ④ 授权：只有首次申领（unclaimed / 缺省）才需要。held 是补办实体卡，
    --    再调 GrantLicense 必然 already_held；suspended/revoked 已在 ① 拒绝。
    --    授权失败必须退物 + 退款，玩家不能「有卡无证」或「钱没了」。
    if certType and licenseStatus ~= 'held' then
        local ok, granted, err = pcall(function()
            return exports['custom-certificates']:GrantLicense(source, certType)
        end)
        if not ok or granted ~= true then
            exports['qb-inventory']:RemoveItem(source, item, 1, false, 'qb-cityhall:grant-rollback')
            if cost > 0 then
                Player.Functions.AddMoney('cash', cost, 'cityhall-grant-refund')
            end
            fail(('grant_failed:%s'):format(tostring(ok and err or granted)),
                'Failed to register license — item and payment rolled back')
            return
        end
        TriggerClientEvent('custom-certificates:client:ForceRefreshCache', source)
    end

    -- ⑤ 成功只发一次通知。
    TriggerClientEvent('qb-inventory:client:ItemBox', src, QBCore.Shared.Items[item], 'add')
    TriggerClientEvent('QBCore:Notify', src,
        ('You have received your %s for $%s'):format(itemInfo.label, cost), 'success', 5000)
end)

local driverTestCooldown = {}

RegisterNetEvent('qb-cityhall:server:sendDriverTest', function(instructors)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    -- 🔒 `instructors` 是客户端传来的 citizenid 列表：原来可以塞任意长度，
    --    给离线玩家无限发邮件（每次都会写库）。限制条数 + 格式 + 每人 60 秒一次。
    if type(instructors) ~= 'table' then return end
    local now = os.time()
    if driverTestCooldown[src] and (now - driverTestCooldown[src]) < 60 then return end
    driverTestCooldown[src] = now
    local limit = math.min(#instructors, 10)
    local sent = 0
    for i = 1, limit do
        local citizenid = instructors[i]
        if type(citizenid) == 'string' and #citizenid <= 32 then
        local SchoolPlayer = QBCore.Functions.GetPlayerByCitizenId(citizenid)
        if SchoolPlayer then
            TriggerClientEvent('qb-cityhall:client:sendDriverEmail', SchoolPlayer.PlayerData.source, Player.PlayerData.charinfo)
        else
            local mailData = {
                sender = 'Township',
                subject = 'Driving lessons request',
                message = 'Hello,<br><br>We have just received a message that someone wants to take driving lessons.<br>If you are willing to teach, please contact them:<br>Name: <strong>' .. Player.PlayerData.charinfo.firstname .. ' ' .. Player.PlayerData.charinfo.lastname .. '<br />Phone Number: <strong>' .. Player.PlayerData.charinfo.phone .. '</strong><br><br>Kind regards,<br>Township Los Santos',
                button = {}
            }
            exports['qb-phone']:sendNewMailToOffline(citizenid, mailData)
        end
        sent = sent + 1
        end
    end
    TriggerClientEvent('QBCore:Notify', src, 'An email has been sent to driving schools, and you will be contacted automatically', 'success', 5000)
end)

RegisterNetEvent('qb-cityhall:server:ApplyJob', function(job, cityhallCoords)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    local ped = GetPlayerPed(src)
    local pedCoords = GetEntityCoords(ped)

    local data = {
        ['src'] = src,
        ['job'] = job
    }

    -- 🛡️ Security: 距离校验用**服务端配置里的**市政厅坐标。
    --    原来用的是客户端传进来的 `cityhallCoords` —— 传自己脚下就能远程申请工作。
    local nearCityhall = false
    for _, hallConfig in pairs(Config.Cityhalls) do
        local coords = type(hallConfig) == 'table' and hallConfig.coords or nil
        local ctype = type(coords)
        if coords and (ctype == 'table' or ctype == 'vector3' or ctype == 'vector4') then
            if #(pedCoords - vector3(coords.x, coords.y, coords.z)) < 20.0 then
                nearCityhall = true
                break
            end
        end
    end
    if not nearCityhall or not availableJobs[job] then
        return false
    end

    -- 🛡️ Security: 职业存在性校验
    local JobInfo = QBCore.Shared.Jobs[job]
    if not JobInfo then
        TriggerClientEvent('QBCore:Notify', src, 'Invalid job', 'error')
        return
    end

    -- 🛡️ Security: 职业前置条件校验 (最低等级 = 0 才能从市政厅申请)
    -- grade 必须存在且起始等级为 0
    if not JobInfo.grades or not JobInfo.grades['0'] then
        TriggerClientEvent('QBCore:Notify', src, 'This job cannot be applied for at the city hall', 'error')
        return
    end

    Player.Functions.SetJob(data.job)
    TriggerClientEvent('QBCore:Notify', data.src, Lang:t('info.new_job', { job = JobInfo.label }))
end)

RegisterNetEvent('qb-cityhall:server:getIDs', function()
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    giveStarterItems(src, Player)
end)

RegisterNetEvent('QBCore:Client:UpdateObject', function()
    -- 🔒 这是 qb-core 内部事件：客户端不该能把服务端的 QBCore 引用重新取一遍
    if source ~= 0 then return end
    QBCore = exports['qb-core']:GetCoreObject()
end)

-- Commands

-- 🔧 自愈修复: /drivinglicense 教练指令 → 委托 custom-certificates
QBCore.Commands.Add('drivinglicense', 'Give a drivers license to someone', { { 'id', 'ID of a person' } }, true, function(source, args)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return end -- 控制台 (source=0) 或本帧刚掉线时 GetPlayer 为 nil
    local targetId = tonumber(args[1])
    local SearchedPlayer = QBCore.Functions.GetPlayer(targetId)
    if SearchedPlayer then
        -- 校验是否为驾校教练
        local isInstructor = false
        for i = 1, #Config.DrivingSchools do
            for id = 1, #Config.DrivingSchools[i].instructors do
                if Config.DrivingSchools[i].instructors[id] == Player.PlayerData.citizenid then
                    isInstructor = true
                    break
                end
            end
            if isInstructor then break end
        end
        if not isInstructor then
            TriggerClientEvent('QBCore:Notify', source, '你不是认证驾校教练', 'error')
            return
        end
        -- 🔄 委托给 custom-certificates 统一管理
        local success, msg = exports['custom-certificates']:GrantLicense(targetId, 'driver')
        if success then
            TriggerClientEvent('QBCore:Notify', SearchedPlayer.PlayerData.source, '你已通过考试！前往市政厅领取实体驾照', 'success', 5000)
            TriggerClientEvent('QBCore:Notify', source, ('已授予玩家 %s 驾驶执照权限'):format(targetId), 'success', 5000)
        else
            TriggerClientEvent('QBCore:Notify', source, msg or '此人已持有驾照', 'error')
        end
    else
        TriggerClientEvent('QBCore:Notify', source, 'Player Not Online', 'error')
    end
end)
