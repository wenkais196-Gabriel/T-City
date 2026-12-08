-- tests/unit/layer3_business/fixtures/cert_grant_probe.lua
-- 真加载 custom-certificates 的 config.lua + server/main.lua（最小 QBCore stub）。
-- 覆盖：permit 状态机的自助通道 —— GrantLicense 不得把 suspended/revoked 变回 held，
-- 恢复只能走 ReinstateLicense；held 不可重复授予。

local RES = arg[1] or error('need resource dir')

local OUT = {}
local function emit(...)
    local parts = {}
    for index = 1, select('#', ...) do parts[index] = tostring(select(index, ...)) end
    OUT[#OUT + 1] = table.concat(parts, '|')
end

local state = { players = {}, removed = {} }

local function makePlayer(source)
    local player = {}
    player.PlayerData = {
        source = source,
        citizenid = 'CID' .. source,
        metadata = { licences = {}, cert_status = {} },
        items = {},
    }
    player.Functions = {
        SetMetaData = function(key, value) player.PlayerData.metadata[key] = value end,
        RemoveMoney = function() return true end,
        AddMoney = function() return true end,
    }
    return player
end

local QBCoreMock = {
    Functions = {
        GetPlayer = function(source) return state.players[tonumber(source) or -1] end,
        CreateCallback = function() end,
        HasPermission = function() return false end,
    },
    Shared = {
        Items = setmetatable({}, { __index = function(_, key) return { label = tostring(key) } end }),
    },
}

exports = setmetatable({}, {
    __call = function(_, name, fn) rawset(exports, name, fn) end,
    __index = function(_, name)
        if name == 'qb-core' then return { GetCoreObject = function() return QBCoreMock end } end
        if name == 'qb-inventory' then
            return {
                RemoveItem = function(_, src, item, amount)
                    state.removed[#state.removed + 1] = { src = src, item = item, amount = amount }
                    return true
                end,
                AddItem = function() return true end,
            }
        end
        return setmetatable({}, { __index = function() return function() return true end end })
    end,
})

RegisterNetEvent = function() end
RegisterServerEvent = RegisterNetEvent
AddEventHandler = function() end
TriggerClientEvent = function() end
TriggerEvent = function() end
CreateThread = function() end
GetConvar = function(_, default) return default end

local function load_lua(path, chunkname)
    local handle = assert(io.open(path, 'r'))
    local source = handle:read('a')
    handle:close()
    assert(load(source, '@' .. chunkname))()
end

load_lua(RES .. '/config.lua', 'config.lua')
load_lua(RES .. '/server/main.lua', 'main.lua')

state.players[1] = makePlayer(1)
local player = state.players[1]

local function status(kind)
    return player.PlayerData.metadata.cert_status[kind]
end

local function licence(kind)
    return player.PlayerData.metadata.licences[kind]
end

local function reset(statuses)
    player.PlayerData.metadata.cert_status = statuses or {}
    player.PlayerData.metadata.licences = {}
    for kind, value in pairs(statuses or {}) do
        if value == 'held' then
            player.PlayerData.metadata.licences[kind] = true
        end
    end
end

local GrantLicense = exports['GrantLicense']
local ReinstateLicense = exports['ReinstateLicense']
local RevokeLicense = exports['RevokeLicense']

-- ── GrantLicense：revoked 不可自助恢复 ──
reset({ pilot = 'revoked' })
local ok, msg = GrantLicense(1, 'pilot')
emit('GRANT_REVOKED_BLOCKED', tostring(ok == false))
emit('GRANT_REVOKED_MSG', tostring(msg))
emit('GRANT_REVOKED_STATUS', tostring(status('pilot')))
emit('GRANT_REVOKED_LICENCE', tostring(licence('pilot')))

-- ── GrantLicense：suspended 不可自助恢复 ──
reset({ pilot = 'suspended' })
ok, msg = GrantLicense(1, 'pilot')
emit('GRANT_SUSPENDED_BLOCKED', tostring(ok == false))
emit('GRANT_SUSPENDED_MSG', tostring(msg))
emit('GRANT_SUSPENDED_STATUS', tostring(status('pilot')))

-- ── GrantLicense：unclaimed → held ──
reset({})
ok, msg = GrantLicense(1, 'pilot')
emit('GRANT_UNCLAIMED_OK', tostring(ok == true))
emit('GRANT_UNCLAIMED_STATUS', tostring(status('pilot')))
emit('GRANT_UNCLAIMED_LICENCE', tostring(licence('pilot')))

-- ── GrantLicense：held 不可重复授予 ──
ok, msg = GrantLicense(1, 'pilot')
emit('GRANT_HELD_BLOCKED', tostring(ok == false))
emit('GRANT_HELD_MSG', tostring(msg))
emit('GRANT_HELD_STATUS', tostring(status('pilot')))

-- ── ReinstateLicense：suspended → held（唯一恢复通道）──
reset({ pilot = 'suspended' })
ok, msg = ReinstateLicense(1, 'pilot')
emit('REINSTATE_SUSPENDED_OK', tostring(ok == true))
emit('REINSTATE_SUSPENDED_STATUS', tostring(status('pilot')))

-- ── ReinstateLicense：revoked → held（现有语义允许，按实际结果断言）──
reset({ pilot = 'revoked' })
ok, msg = ReinstateLicense(1, 'pilot')
emit('REINSTATE_REVOKED_OK', tostring(ok == true))
emit('REINSTATE_REVOKED_STATUS', tostring(status('pilot')))

-- ── ReinstateLicense：held 不需要恢复 ──
reset({ pilot = 'held' })
ok, msg = ReinstateLicense(1, 'pilot')
emit('REINSTATE_HELD_BLOCKED', tostring(ok == false))

-- ── 先吊销、再试图自助买回：必须拒绝且状态保持 revoked ──
reset({ pilot = 'held' })
ok = RevokeLicense(1, 'pilot')
emit('REVOKE_OK', tostring(ok == true))
ok, msg = GrantLicense(1, 'pilot')
emit('REVOKE_THEN_GRANT_BLOCKED', tostring(ok == false))
emit('REVOKE_THEN_GRANT_STATUS', tostring(status('pilot')))

io.write(table.concat(OUT, '\n'), '\n')
