-- server/projection.lua — 只写 metadata.identity
--
-- 边界（S1 行为不变）：投影绝不写 licences / cert_status / job / gang / qualifications。
-- 那些 legacy 字段仍由 qb-core / custom-certificates 维护；S1 只新增一个只读投影，
-- 让后续切片（S2/S8）有权威身份可读，而不改变任何一个旧判定。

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
    return true
end
