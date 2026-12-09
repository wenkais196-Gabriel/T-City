-- server/office_commands.lua — S6（#544）公职任命控制台命令
--
-- 命令不做玩法 UI，只给运维/验收用（source=0 控制台；QBCore.Commands.Add
-- 的 permission='admin' 注册 ACES，控制台本身不受 restricted 影响）：
--   identity_office_appoint <cid> <agency> <rank> [jurisdiction] [expires] [ref]
--   identity_office_suspend <office_id> <reason...>
--   identity_office_reinstate <office_id> <ref> <reason...>
--   identity_office_remove <office_id> <reason...>
--   identity_office_list <cid>
--   setoffice <cid|playerId> <agency> <rank>    兼容入口（appoint 的简写）
--
-- 输出只含 office_id / agency / rank / 状态；citizenid 最多打印后 4 位。
-- 命令注册保持字面量 QBCore.Commands.Add，tools/dev/scan_commands.py 才能扫到。

local QBCore = exports['qb-core']:GetCoreObject()

local refSequence = 0
local function consoleRef(citizenid)
    refSequence = refSequence + 1
    return ('office:console:%s:%d:%d'):format(
        tostring(citizenid or ''):sub(1, 11), os.time(), refSequence)
end

local function last4(value)
    local text = tostring(value or '')
    if #text <= 4 then return text end
    return text:sub(-4)
end

local function joinFrom(args, first)
    local parts = {}
    for index = first, #args do
        parts[#parts + 1] = tostring(args[index])
    end
    return table.concat(parts, ' ')
end

local function resolveCitizenId(value)
    if type(value) ~= 'string' or value == '' then return nil end
    local numeric = tonumber(value)
    if numeric then
        local player = QBCore.Functions.GetPlayer(numeric)
        if player and type(player.PlayerData) == 'table' then
            return player.PlayerData.citizenid
        end
        return nil
    end
    return value
end

local function isConsole(source)
    if source ~= 0 then
        print('[core-identity] 该命令只能在控制台执行')
        return false
    end
    return true
end

QBCore.Commands.Add('identity_office_appoint',
    '任命公职（LSPD/LSSD/FIB）',
    {
        { name = 'citizenid', help = '目标 citizenid' },
        { name = 'agency', help = 'lspd | lssd | fib' },
        { name = 'rank', help = 'rank 名（如 Officer）' },
        { name = 'jurisdiction', help = '可选，默认 agency 辖区' },
        { name = 'expires', help = '可选，YYYY-MM-DD HH:MM:SS' },
        { name = 'ref', help = '可选，幂等 ref' },
    },
    false,
    function(source, args)
        if not isConsole(source) then return end
        local citizenid = resolveCitizenId(args[1])
        local agency = args[2]
        local rankName = args[3]
        if not citizenid or type(agency) ~= 'string' or type(rankName) ~= 'string' then
            print('[core-identity] 用法：identity_office_appoint <cid> <agency> <rank> [jurisdiction] [expires] [ref]')
            return
        end
        local ok, detail, officeId = IdentityOffice.Appoint(
            citizenid, agency, rankName, 'console',
            args[6] or consoleRef(citizenid), args[4], args[5], 'console:appoint')
        if not ok then
            print(('[core-identity] 任命失败（cid ****%s / %s / %s）：%s'):format(
                last4(citizenid), agency, rankName, tostring(detail)))
            return
        end
        print(('[core-identity] 已任命：cid ****%s → %s %s（office_id=%s jurisdiction=%s）'):format(
            last4(citizenid), tostring(agency), tostring(rankName),
            tostring(officeId), tostring(args[4] or 'default')))
    end,
    'admin')

QBCore.Commands.Add('identity_office_suspend',
    '暂停公职',
    {
        { name = 'office_id', help = 'identity_office.office_id' },
        { name = 'reason', help = '理由' },
    },
    true,
    function(source, args)
        if not isConsole(source) then return end
        local ok, detail = IdentityOffice.Suspend(args[1], 'console', joinFrom(args, 2))
        if not ok then
            print(('[core-identity] 停职失败（office_id=%s）：%s'):format(
                tostring(args[1]), tostring(detail)))
            return
        end
        print(('[core-identity] 已停职：office_id=%s'):format(tostring(args[1])))
    end,
    'admin')

QBCore.Commands.Add('identity_office_reinstate',
    '恢复公职（必须新 ref）',
    {
        { name = 'office_id', help = 'identity_office.office_id' },
        { name = 'ref', help = '新的幂等 ref' },
        { name = 'reason', help = '理由' },
    },
    true,
    function(source, args)
        if not isConsole(source) then return end
        local ok, detail = IdentityOffice.Reinstate(
            args[1], 'console', joinFrom(args, 3), args[2], nil, 'console:reinstate')
        if not ok then
            print(('[core-identity] 恢复失败（office_id=%s）：%s'):format(
                tostring(args[1]), tostring(detail)))
            return
        end
        print(('[core-identity] 已恢复：office_id=%s'):format(tostring(args[1])))
    end,
    'admin')

QBCore.Commands.Add('identity_office_remove',
    '免职（不可逆）',
    {
        { name = 'office_id', help = 'identity_office.office_id' },
        { name = 'reason', help = '理由' },
    },
    true,
    function(source, args)
        if not isConsole(source) then return end
        local ok, detail = IdentityOffice.Remove(args[1], 'console', joinFrom(args, 2))
        if not ok then
            print(('[core-identity] 免职失败（office_id=%s）：%s'):format(
                tostring(args[1]), tostring(detail)))
            return
        end
        print(('[core-identity] 已免职：office_id=%s（不可逆）'):format(tostring(args[1])))
    end,
    'admin')

QBCore.Commands.Add('identity_office_list',
    '列出一个角色的公职',
    {
        { name = 'citizenid', help = '目标 citizenid' },
    },
    true,
    function(source, args)
        if not isConsole(source) then return end
        local citizenid = resolveCitizenId(args[1])
        if not citizenid then
            print('[core-identity] 用法：identity_office_list <citizenid>')
            return
        end
        local rows, err = IdentityOffice.List(citizenid)
        if not rows then
            print(('[core-identity] 查询失败（cid ****%s）：%s'):format(
                last4(citizenid), tostring(err)))
            return
        end
        print(('[core-identity] cid ****%s：office %d 条'):format(
            last4(citizenid), #rows))
        for _, row in ipairs(rows) do
            print(('  - #%s %s %s status=%s jurisdiction=%s ref=%s'):format(
                tostring(row.office_id),
                tostring(row.agency),
                tostring(row.rank_name),
                tostring(row.status),
                tostring(row.jurisdiction),
                tostring(row.ref)))
        end
    end,
    'admin')

---兼容入口：/setoffice <cid|playerId> <agency> <rank>
QBCore.Commands.Add('setoffice',
    '兼容：任命公职（appoint 简写）',
    {
        { name = 'citizenid', help = 'citizenid 或在线 playerId' },
        { name = 'agency', help = 'lspd | lssd | fib' },
        { name = 'rank', help = 'rank 名' },
    },
    true,
    function(source, args)
        if not isConsole(source) then return end
        local citizenid = resolveCitizenId(args[1])
        local agency = args[2]
        local rankName = args[3]
        if not citizenid or type(agency) ~= 'string' or type(rankName) ~= 'string' then
            print('[core-identity] 用法：setoffice <cid|playerId> <agency> <rank>')
            return
        end
        local ok, detail, officeId = IdentityOffice.Appoint(
            citizenid, agency, rankName, 'console:setoffice',
            consoleRef(citizenid), nil, nil, 'console:setoffice')
        if not ok then
            print(('[core-identity] setoffice 失败（cid ****%s / %s / %s）：%s'):format(
                last4(citizenid), agency, rankName, tostring(detail)))
            return
        end
        print(('[core-identity] setoffice 已任命：cid ****%s → %s %s（office_id=%s）'):format(
            last4(citizenid), tostring(agency), tostring(rankName), tostring(officeId)))
    end,
    'admin')
