-- arrest.lua — 逮捕处理 + 律师通知
--
-- 流程: 警察逮捕 → 登记案件 → 通知律师 → 律师接案(可选)

local QBCore = exports['qb-core']:GetCoreObject()

-- ==============================================================
-- 事件: 警察注册逮捕 (从 qb-policejob 调用)
-- ==============================================================

RegisterNetEvent('justice:server:registerArrest', function(suspectSrc, crimes, officerSrc)
    local src = officerSrc or source

    -- 1. 权限校验: 必须是**在岗**警察。
    -- 原来只判 job.name，结果离岗警员也能立案（桩测试 AC-P1-06 抓到的）。
    local Officer = QBCore.Functions.GetPlayer(src)
    if not Officer then return end
    local OfficerJob = Officer.PlayerData.job
    if not OfficerJob or OfficerJob.name ~= 'police' or OfficerJob.onduty ~= true then return end

    -- 2. 嫌疑人校验
    local Suspect = QBCore.Functions.GetPlayer(suspectSrc)
    if not Suspect then return end

    -- 3. 罪名校验
    if not crimes or type(crimes) ~= 'table' or #crimes == 0 then
        TriggerClientEvent('QBCore:Notify', src, _L(src, 'justice_no_charge'), 'error')
        return
    end

    -- 验证罪名合法性
    local validCrimes = {}
    for _, crimeId in ipairs(crimes) do
        if Config.Justice.Crimes[crimeId] then
            table.insert(validCrimes, crimeId)
        end
    end
    if #validCrimes == 0 then
        TriggerClientEvent('QBCore:Notify', src, _L(src, 'justice_invalid_charge'), 'error')
        return
    end

    -- 4. 创建案件
    local caseId = JusticeService.CreateCase(suspectSrc, src, validCrimes)
    local case = JusticeService.GetCase(caseId)
    if not case then return end

    -- 5. 通知嫌疑人
    local crimeLabels = {}
    local totalMin = 0
    for _, cid in ipairs(validCrimes) do
        local crime = Config.Justice.Crimes[cid]
        crimeLabels[#crimeLabels + 1] = crime.label
        totalMin = totalMin + crime.baseMinutes
    end

    TriggerClientEvent('QBCore:Notify', suspectSrc,
        _L(suspectSrc, 'justice_arrested', table.concat(crimeLabels, ', '), totalMin),
        'error', 10000)

    -- 6. 通知在线律师
    local lawyerSources = {}
    if GetResourceState('core-framework') == 'started' then
        local ok, players = pcall(function()
            return exports['core-framework']:service_job_GetOnlinePlayersByJob('lawyer')
        end)
        if ok and type(players) == 'table' then lawyerSources = players end
    end

    local lawyerNotified = false
    if #lawyerSources >= Config.Justice.Lawyer.minOnlineForAssignment then
        for _, lawyerSrc in ipairs(lawyerSources) do
            TriggerClientEvent('justice:client:lawyerNotify', lawyerSrc, {
                caseId = caseId,
                suspectName = case.suspect.name,
                crimes = crimeLabels,
                baseMinutes = totalMin,
            })
            lawyerNotified = true
        end
    end

    -- 7. 通知警察
    TriggerClientEvent('QBCore:Notify', src,
        _L(src, 'justice_case_registered', caseId, case.suspect.name,
            lawyerNotified and _L(src, 'justice_lawyer_notified') or _L(src, 'justice_no_lawyer_online')
        ), 'primary')

    -- 日志
    if exports['custom-logs'] then
        exports['custom-logs']:LogGeneric('逮捕登记', ('案件 %s | 嫌疑人: %s | 罪名: %s | 警察: %s | 律师通知: %s'):format(
            caseId, case.suspect.name, table.concat(crimeLabels, ','),
            GetPlayerName(src), lawyerNotified and '是' or '否'))
    end
end)

-- ==============================================================
-- 事件: 律师接受案件
-- ==============================================================

RegisterNetEvent('justice:server:lawyerAcceptCase', function(caseId)
    local src = source
    caseId = caseId and tostring(caseId) or ''
    local Lawyer = QBCore.Functions.GetPlayer(src)
    if not Lawyer then
        TriggerClientEvent('QBCore:Notify', src, _L(src, 'justice_lawyer_only'), 'error')
        return
    end

    -- S7：律师不是公职。接受案件必须 bar=active + lawfirm 组织 active 成员；
    -- job='lawyer' 只用于列表显示，不再是授权。
    local allowed, reason = JusticeIdentity.Can(src, 'legal.defend', { qual_id = 'bar' })
    if not allowed then
        JusticeIdentity.Audit(src, 'legal.defend', 'deny', reason, {
            target_type = 'justice_case', target_id = caseId,
        })
        TriggerClientEvent('QBCore:Notify', src, _L(src, 'justice_lawyer_only'), 'error')
        return
    end

    local case = JusticeService.GetCase(caseId)
    if not case then
        TriggerClientEvent('QBCore:Notify', src, _L(src, 'justice_case_not_found'), 'error')
        return
    end

    if case.status ~= 'pending' then
        TriggerClientEvent('QBCore:Notify', src, _L(src, 'justice_case_taken'), 'error')
        return
    end

    JusticeService.AssignLawyer(caseId, src)
    JusticeIdentity.Audit(src, 'legal.defend', 'allow', 'assigned', {
        target_type = 'justice_case', target_id = caseId,
        from = 'unassigned', to = 'assigned',
    })

    -- 通知嫌疑人
    if case.suspect.src and GetPlayerPing(case.suspect.src) >= 0 then
        TriggerClientEvent('QBCore:Notify', case.suspect.src,
            _L(case.suspect.src, 'justice_lawyer_assigned', GetPlayerName(src)),
            'success')
    end

    -- 通知其他律师案件已受理
    local allLawyers = {}
    if GetResourceState('core-framework') == 'started' then
        local ok, players = pcall(function()
            return exports['core-framework']:service_job_GetOnlinePlayersByJob('lawyer')
        end)
        if ok and type(players) == 'table' then allLawyers = players end
    end
    for _, ls in ipairs(allLawyers) do
        if ls ~= src then
            TriggerClientEvent('QBCore:Notify', ls,
                _L(ls, 'justice_case_taken_by', caseId, GetPlayerName(src)), 'primary')
        end
    end

    TriggerClientEvent('QBCore:Notify', src, _L(src, 'justice_case_accepted', caseId, case.suspect.name), 'success')
end)

-- ==============================================================
-- 命令: 警察快速登记
-- ==============================================================
QBCore.Commands.Add('arrest', '逮捕并登记案件 (警察)', {{name='id', help='嫌疑人ID'}, {name='crimes', help='罪名(逗号分隔)'}}, false, function(source, args)
    local suspectId = tonumber(args[1])
    local crimeStr = args[2] or 'assault'

    if not suspectId then
        TriggerClientEvent('QBCore:Notify', source, _L(source, 'justice_arrest_usage'), 'error')
        return
    end

    local crimes = {}
    for c in crimeStr:gmatch('[^,]+') do
        crimes[#crimes + 1] = c:trim()
    end

    TriggerEvent('justice:server:registerArrest', suspectId, crimes, source)
end, 'user')

print('[justice-arrest] 🚔 逮捕处理已加载')
