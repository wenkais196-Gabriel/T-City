-- server/org_commands.lua — S3（#541）组织成员控制台命令（restricted；source=0）。
--
-- 命令不做玩法 UI，只给运维/验收用：
--   identity_org_add <cid> <org> <post> [rank]  手工加一条成员关系
--   identity_org_remove <cid> <org>             退出组织（写 left，不删行）
--   identity_org_list <cid>                     列出 active 成员关系
--
-- add 的口径：目标当前 job 命中的组织才设为主职；已有别的 active 主职时拒绝
-- （duplicate_primary）。其余情况加兼职。remove 不碰资产：资产归 org，不归个人。

local function last4(value)
    local text = tostring(value or '')
    if #text <= 4 then return text end
    return text:sub(-4)
end

local function usage(command)
    if command == 'identity_org_add' then
        print('[core-identity] 用法：identity_org_add <citizenid> <org> <post> [rank]')
    elseif command == 'identity_org_remove' then
        print('[core-identity] 用法：identity_org_remove <citizenid> <org>')
    else
        print('[core-identity] 用法：identity_org_list <citizenid>')
    end
end

RegisterCommand('identity_org_add', function(source, args)
    if source ~= 0 then
        print('[core-identity] identity_org_add 只能在控制台执行')
        return
    end

    local citizenid = args[1]
    local orgId = args[2]
    local post = args[3]
    local rankName = args[4]
    if type(citizenid) ~= 'string' or citizenid == ''
        or type(orgId) ~= 'string' or orgId == ''
        or type(post) ~= 'string' or post == '' then
        usage('identity_org_add')
        return
    end

    local ok, err = IdentityOrg.AddMember(citizenid, orgId, post, rankName)
    if not ok then
        print(('[core-identity] 加成员失败（cid ****%s / %s）：%s'):format(
            last4(citizenid), tostring(orgId), tostring(err)))
        return
    end
    print(('[core-identity] 已加成员：cid ****%s → %s（post=%s rank=%s）'):format(
        last4(citizenid), tostring(orgId), tostring(post), tostring(rankName or '-')))
end, true)

RegisterCommand('identity_org_remove', function(source, args)
    if source ~= 0 then
        print('[core-identity] identity_org_remove 只能在控制台执行')
        return
    end

    local citizenid = args[1]
    local orgId = args[2]
    if type(citizenid) ~= 'string' or citizenid == ''
        or type(orgId) ~= 'string' or orgId == '' then
        usage('identity_org_remove')
        return
    end

    local ok, err = IdentityOrg.RemoveMember(citizenid, orgId)
    if not ok then
        print(('[core-identity] 退出组织失败（cid ****%s / %s）：%s'):format(
            last4(citizenid), tostring(orgId), tostring(err)))
        return
    end
    print(('[core-identity] 已退出组织：cid ****%s ← %s（资产仍归组织）'):format(
        last4(citizenid), tostring(orgId)))
end, true)

RegisterCommand('identity_org_list', function(source, args)
    if source ~= 0 then
        print('[core-identity] identity_org_list 只能在控制台执行')
        return
    end

    local citizenid = args[1]
    if type(citizenid) ~= 'string' or citizenid == '' then
        usage('identity_org_list')
        return
    end

    local rows, err = IdentityOrg.ListMemberships(citizenid)
    if not rows then
        print(('[core-identity] 查询成员失败（cid ****%s）：%s'):format(
            last4(citizenid), tostring(err)))
        return
    end

    print(('[core-identity] cid ****%s：active 成员 %d 条'):format(
        last4(citizenid), #rows))
    for _, row in ipairs(rows) do
        local primary = (row.is_primary == true or row.is_primary == 1) and 'yes' or 'no'
        print(('  - %s post=%s rank=%s primary=%s joined=%s'):format(
            tostring(row.org_id),
            tostring(row.post),
            tostring(row.rank_name or '-'),
            primary,
            tostring(row.joined_at)))
    end
end, true)
