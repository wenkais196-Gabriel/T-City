-- server/projection.lua — 写 metadata.identity + legacy 兼容投影
--
-- S4b 起投影派生三个键：
--   * metadata.identity     —— 新读者用（class/office/orgs/quals）；
--   * metadata.licences     —— legacy 兼容布尔（qb-garages / qb-shops 等）；
--   * metadata.cert_status  —— legacy 兼容状态（documents / cityhall 等）。
--
-- 边界：legacy 两个键只是**单向派生**，唯一写者仍是 core-identity；
-- custom-certificates / custom-career / cityhall / quest 不再直接写它们。
-- job / gang / qualifications 不在本文件范围内（qb-core 与 S1 各自维护）。

IdentityProjection = IdentityProjection or {}

---qb-core 的 Player.Functions 是代理表，SetMetaData 可能是带 __call 的表而不是 function；
---只判 type == 'function' 会把所有真机投影静默拒掉（S4b 真机取证发现）。
local function isCallable(value)
    if type(value) == 'function' then return true end
    if type(value) == 'table' then
        local mt = getmetatable(value)
        return type(mt) == 'table' and type(mt.__call) == 'function'
    end
    return false
end

---把身份投影写回在线玩家。
---@param player table QBCore player object
---@param qualifications table[]|nil DB 中的 qualification 行
---@param memberships table[]|nil 组织成员行（S3；nil = 不写 orgs）
---@param office table|nil identity_office 的有效行（S6；nil = 没有可用公职）
---@return boolean ok, string|nil reason
function IdentityProjection.Apply(player, qualifications, memberships, office)
    if type(player) ~= 'table' then
        return false, 'no_player'
    end

    local functions = player.Functions
    if type(functions) ~= 'table' or not isCallable(functions.SetMetaData) then
        return false, 'no_setmetadata'
    end

    local job = nil
    if type(player.PlayerData) == 'table' then
        job = player.PlayerData.job
    end

    local projection = IdentityCore.BuildProjection(job, qualifications, office)
    if type(memberships) == 'table' and type(IdentityCore.BuildProjectionOrgs) == 'function' then
        projection.orgs = IdentityCore.BuildProjectionOrgs(memberships)
    end
    -- 只写一次 identity：跨资源拿到的 PlayerData 是快照，分两次写会用旧快照覆盖新投影。
    functions.SetMetaData('identity', projection)
    functions.SetMetaData('licences', projection.licences)
    functions.SetMetaData('cert_status', projection.cert_status)
    return true
end
