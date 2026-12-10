-- server/access.lua — 组织权限判定的唯一实现。
--
-- S1 的 /orgfund* 与 S2 的 /orgbuild /orghire /orgfacility 共用这一份判定；
-- 不要在命令文件里复制第二份（复制出来的判定迟早会在一个文件里改、另一个没改）。
--
-- 组织与 job/gang 的映射来自 Config.Industry.OrgWhitelist（见 config.lua）。

IndustryAccess = {}

--- 玩家是否属于 orgId，以及在该组织里的职级。
--- 不限职级：离线补产在玩家上线时按「组织成员」触发，不能要求 Boss。
---@param Player table QBCore 玩家对象
---@param orgId string 组织名（例如 mining_co / cartel）
---@return boolean member
---@return number level 0 when not a member
function IndustryAccess.OrgMembership(Player, orgId)
    local def = Config.Industry.OrgWhitelist[orgId]
    if not def or not Player or not Player.PlayerData then return false, 0 end

    -- S3 / D15：先在 identity 查成员；命中直接返回 level（Boss 判定用）。
    -- S5（#543，Q3=A）：`kind='org'` 的 whitelist（mining_co）以 identity 的回答为准——
    -- 明确回答「不是成员」就拒绝，不回退 job。identity 服务本身不可用（未启动/重启中）
    -- 时仍保留 S3 的 legacy 兼容回退：此时没有可信回答，不能把整个产业锁死。
    local source = Player.PlayerData.source
    local identityOk, identityMembership = pcall(function()
        return exports['core-identity']:service_identity_GetOrgMembership(source, orgId)
    end)
    if identityOk and type(identityMembership) == 'table' then
        if identityMembership.member == true then
            return true, tonumber(identityMembership.level) or 0
        end
        if def.kind == 'org' then
            return false, 0
        end
    end

    local data = Player.PlayerData
    if def.kind == 'org' then
        -- identity 服务不可用（未启动/重启中）没有可信回答：只按配置里显式登记的
        -- legacy 名（name）做 outage 兼容，避免整个产业在 core-identity 重启时锁死。
        -- 注意：这条路径只在 pcall 失败时到达；identity 明确回答「不是成员」已在
        -- 上面直接拒绝，不会回退到这里。
        local job = data.job
        if type(def.name) == 'string' and job and job.name == def.name then
            return true, tonumber(job.grade and job.grade.level) or 0
        end
        return false, 0
    end
    if def.kind == 'job' then
        local job = data.job
        if not job or job.name ~= def.name then return false, 0 end
        return true, tonumber(job.grade and job.grade.level) or 0
    end
    if def.kind == 'gang' then
        local gang = data.gang
        if not gang or gang.name ~= def.name then return false, 0 end
        return true, tonumber(gang.grade and gang.grade.level) or 0
    end

    return false, 0
end

--- 玩家是否属于 orgId 且达到 Grade4。
---@param Player table QBCore 玩家对象
---@param orgId string 组织名（例如 mining_co / cartel）
---@return boolean
function IndustryAccess.IsOrgBoss(Player, orgId)
    local member, level = IndustryAccess.OrgMembership(Player, orgId)
    return member and level >= (Config.Industry.BossGrade or 4)
end
