-- server/qualification_commands.lua — S4b（#542）资质运维命令（restricted；source=0）
--
-- 命令只给控制台/运维验收用，不提供任何玩法 UI：
--   identity_qual_list      <cid>
--   identity_qual_grant     <cid> <qual> <issuer> [ref] [expires]
--   identity_qual_suspend   <cid> <qual> <issuer> [reason]
--   identity_qual_revoke    <cid> <qual> <issuer> [reason]
--   identity_qual_reinstate <cid> <qual> <issuer> [reason]
--
-- 输出脱敏：citizenid 只打印后 4 位；审计上下文不落 citizenid（见 qualification.lua）。
-- reinstate 的“新 ref / evidence”由命令生成（操作者与理由才是人工输入）。

local function last4(value)
    local text = tostring(value or '')
    if #text <= 4 then return text end
    return text:sub(-4)
end

local function requireConsole(source, command)
    if source ~= 0 then
        print(('[core-identity] %s 只能在控制台执行'):format(command))
        return false
    end
    return true
end

RegisterCommand('identity_qual_list', function(source, args)
    if not requireConsole(source, 'identity_qual_list') then return end
    local citizenid = args[1]
    if type(citizenid) ~= 'string' or citizenid == '' then
        print('[core-identity] 用法：identity_qual_list <citizenid>')
        return
    end

    local rows, err = IdentityQualification.List(citizenid)
    if err then
        print(('[core-identity] 查询失败（cid ****%s）：%s'):format(
            last4(citizenid), tostring(err)))
        return
    end
    if #rows == 0 then
        print(('[core-identity] cid ****%s：没有资质行'):format(last4(citizenid)))
        return
    end

    print(('[core-identity] cid ****%s：资质 %d 条'):format(last4(citizenid), #rows))
    for _, row in ipairs(rows) do
        print(('  - %s %s（issuer=%s expires=%s ref=%s）'):format(
            tostring(row.qual_id),
            tostring(row.status),
            tostring(row.issuer or '-'),
            tostring(row.expires_at or 'never'),
            tostring(row.ref or '-')))
    end
end, true)

local function grantOrChange(source, command, args, runner)
    if not requireConsole(source, command) then return end
    local citizenid, qualId = args[1], args[2]
    if type(citizenid) ~= 'string' or citizenid == ''
        or type(qualId) ~= 'string' or qualId == '' then
        print(('[core-identity] 用法：%s <citizenid> <qual> <issuer> [extra]'):format(command))
        return
    end
    local issuer = args[3]
    if type(issuer) ~= 'string' or issuer == '' then
        print(('[core-identity] %s 需要 issuer（发证机关/操作者）'):format(command))
        return
    end

    local ok, detail = runner(citizenid, qualId, issuer, args)
    if not ok then
        print(('[core-identity] %s 失败（cid ****%s / %s）：%s'):format(
            command, last4(citizenid), tostring(qualId), tostring(detail)))
        return
    end
    print(('[core-identity] %s 成功：cid ****%s / %s → %s'):format(
        command, last4(citizenid), tostring(qualId), tostring(detail)))
end

RegisterCommand('identity_qual_grant', function(source, args)
    grantOrChange(source, 'identity_qual_grant', args, function(citizenid, qualId, issuer, all)
        return IdentityQualification.Grant(
            citizenid, qualId, issuer, all[4], all[5], 'command:grant')
    end)
end, true)

RegisterCommand('identity_qual_suspend', function(source, args)
    grantOrChange(source, 'identity_qual_suspend', args, function(citizenid, qualId, issuer, all)
        return IdentityQualification.Suspend(
            citizenid, qualId, issuer, all[4] or 'command:suspend')
    end)
end, true)

RegisterCommand('identity_qual_revoke', function(source, args)
    grantOrChange(source, 'identity_qual_revoke', args, function(citizenid, qualId, issuer, all)
        return IdentityQualification.Revoke(
            citizenid, qualId, issuer, all[4] or 'command:revoke')
    end)
end, true)

RegisterCommand('identity_qual_reinstate', function(source, args)
    grantOrChange(source, 'identity_qual_reinstate', args, function(citizenid, qualId, issuer, all)
        local reason = all[4] or 'command:reinstate'
        -- 每次恢复都必须有新 ref（旧 ref 重放会被身份服务拒绝）。
        local ref = ('command:%s:%d:%d'):format(
            qualId, os.time(), math.random(1, 1000000))
        return IdentityQualification.Reinstate(
            citizenid, qualId, issuer, ref, ('command:%s'):format(reason), nil)
    end)
end, true)
