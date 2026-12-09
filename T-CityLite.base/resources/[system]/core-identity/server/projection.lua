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

---把身份投影写回在线玩家。
---@param player table QBCore player object
---@param qualifications table[]|nil DB 中的 qualification 行
---@return boolean ok, string|nil reason
function IdentityProjection.Apply(player, qualifications)
    if type(player) ~= 'table' then
        return false, 'no_player'
    end

    local functions = player.Functions
    if type(functions) ~= 'table' or type(functions.SetMetaData) ~= 'function' then
        return false, 'no_setmetadata'
    end

    local job = nil
    if type(player.PlayerData) == 'table' then
        job = player.PlayerData.job
    end

    local projection = IdentityCore.BuildProjection(job, qualifications)
    functions.SetMetaData('identity', projection)
    functions.SetMetaData('licences', projection.licences)
    functions.SetMetaData('cert_status', projection.cert_status)
    return true
end
