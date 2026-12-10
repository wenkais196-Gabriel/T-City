-- server/commands.lua — 只读状态 / 手动回填（restricted；console source=0）
--
-- S1 不提供 Grant/Revoke（S4），也不提供任何改身份的入口。
-- 输出只含计数与资质 ID；citizenid 最多打印后 4 位。

local QBCore = exports['qb-core']:GetCoreObject()

local SQL_STATUS = [[
SELECT `qual_id`, `kind`, `status`
FROM `identity_qualification`
WHERE `citizenid` = ?
ORDER BY `qual_id`
]]

local function last4(value)
    local text = tostring(value or '')
    if #text <= 4 then
        return text
    end
    return text:sub(-4)
end

local function printBackfill(summary)
    print(('[core-identity] 回填：角色 %d（有资质 %d），资质 %d，新写入 %d，失败 %d'):format(
        summary.scanned,
        summary.characters_with_quals,
        summary.qualifications,
        summary.inserted,
        summary.failed))
end

RegisterCommand('identity_backfill', function(source)
    if source ~= 0 then
        print('[core-identity] identity_backfill 只能在控制台执行')
        return
    end
    local summary, err = IdentityMain.RunBackfill('command')
    if not summary then
        print(('[core-identity] identity_backfill 失败：%s'):format(tostring(err)))
        return
    end
    printBackfill(summary)
end, true)

---S5：job.name='miner' 的 mining 资质回填（启动时已跑一次；此命令可重跑）。
RegisterCommand('identity_skill_backfill', function(source)
    if source ~= 0 then
        print('[core-identity] identity_skill_backfill 只能在控制台执行')
        return
    end
    local summary, err = IdentitySkill.BackfillMiners('command')
    if not summary then
        print(('[core-identity] identity_skill_backfill 失败：%s'):format(tostring(err)))
        return
    end
    print(('[core-identity] 采矿技能回填：角色 %d，授予 %d，跳过 %d，失败 %d%s'):format(
        summary.scanned, summary.granted, summary.skipped, summary.failed,
        err and ('（首个错误：' .. tostring(err) .. '）') or ''))
end, true)

RegisterCommand('identity_status', function(source, args)
    if source ~= 0 then
        print('[core-identity] identity_status 只能在控制台执行')
        return
    end

    local citizenid = args[1]
    if type(citizenid) ~= 'string' or citizenid == '' then
        print('[core-identity] 用法：identity_status <citizenid>')
        return
    end

    local rows, err = Db.Query(SQL_STATUS, { citizenid })
    if not rows then
        print(('[core-identity] 查询失败（cid 尾号 %s）：%s'):format(
            last4(citizenid), tostring(err)))
        return
    end

    local counts = { active = 0, suspended = 0, revoked = 0, other = 0 }
    for _, row in ipairs(rows) do
        local status = type(row.status) == 'string' and row.status or 'other'
        counts[status] = (counts[status] or 0) + 1
    end

    print(('[core-identity] cid ****%s：资质 %d（active %d / suspended %d / revoked %d / other %d）'):format(
        last4(citizenid),
        #rows,
        counts.active,
        counts.suspended,
        counts.revoked,
        counts.other))

    local player = nil
    if QBCore and QBCore.Functions and QBCore.Functions.GetPlayerByCitizenId then
        player = QBCore.Functions.GetPlayerByCitizenId(citizenid)
    end
    if player and type(player.PlayerData) == 'table' then
        local legacy = IdentityCore.MapLegacyCertificates(player.PlayerData.metadata)
        local diffs = IdentityCore.DiffQualifications(legacy, rows)
        print(('[core-identity] 与 legacy 差异：%d 条'):format(#diffs))
        for _, diff in ipairs(diffs) do
            print(('  - %s %s（legacy=%s db=%s）'):format(
                diff.qual_id,
                diff.kind,
                tostring(diff.legacy_status),
                tostring(diff.db_status)))
        end
    end
end, true)
