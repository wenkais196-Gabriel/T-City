-- tests/unit/layer3_business/fixtures/career_test_command_probe.lua
-- 真加载 custom-career 的 configs.lua + server/main.lua（最小 QBCore/identity stub），
-- 捕获 /careertest 的 handler 后按 air.fixed 原状态跑五种场景。
--
-- 断言目标：测试命令不得把真实角色的执照状态改坏。
--   active                    → 保留 active（skipped_restore），不调 revoke
--   无行/unclaimed             → 测试行被 revoke 清掉
--   suspended/revoked/expired  → 不 grant、不 revoke，状态原样保留

local RES = arg[1] or error('need resource dir')

local OUT = {}
local function emit(key, value)
    OUT[#OUT + 1] = key .. '|' .. tostring(value)
end

local commands = {}
local notifications = {}
local state = { quals = {}, calls = {} }

local identityStub = {
    service_identity_GetQualification = function(_, _citizenid, qualId)
        local row = state.quals[qualId]
        if not row then return nil end
        return { qual_id = qualId, status = row.status }
    end,
    service_identity_ListQualifications = function(_, _citizenid)
        local rows = {}
        for qualId, row in pairs(state.quals) do
            rows[#rows + 1] = { qual_id = qualId, status = row.status }
        end
        table.sort(rows, function(a, b) return a.qual_id < b.qual_id end)
        return rows
    end,
    service_identity_GrantQualification = function(_, _citizenid, qualId)
        state.calls[#state.calls + 1] = 'grant:' .. qualId
        local row = state.quals[qualId]
        if row then
            if row.status == 'active' then return false, 'already_active' end
            return false, 'use_reinstate'
        end
        state.quals[qualId] = { status = 'active' }
        return true, 'active'
    end,
    service_identity_RevokeQualification = function(_, _citizenid, qualId)
        state.calls[#state.calls + 1] = 'revoke:' .. qualId
        local row = state.quals[qualId]
        if not row then return false, 'no_row' end
        if row.status == 'revoked' then return false, 'already_revoked' end
        if row.status == 'expired' then return false, 'expired' end
        row.status = 'revoked'
        return true, 'revoked'
    end,
}

local exported = {}
-- 同资源 exports 用冒号调用；真实 FiveM 代理会剥 self，普通表 stub 需要显式剥。
local selfProxy = setmetatable({}, {
    __index = function(_, method)
        return function(_, ...) return exported[method](...) end
    end,
})

exports = setmetatable({}, {
    __call = function(_, name, fn) exported[name] = fn end,
    __index = function(_, name)
        if name == 'qb-core' then
            return { GetCoreObject = function() return QBCore end }
        end
        if name == 'core-identity' then return identityStub end
        if name == 'custom-career' then return selfProxy end
        error('unexpected export: ' .. tostring(name))
    end,
})

local players = {}
QBCore = {
    Functions = {
        GetPlayer = function(src) return players[tonumber(src) or -1] end,
        GetQBPlayers = function() return players end,
    },
    Commands = {
        Add = function(name, _description, _args, _restricted, cb)
            commands[name] = cb
        end,
    },
}

MySQL = {
    single = function() end,
    Async = { execute = function() end },
}
json = {
    encode = function() return '{}' end,
    decode = function() return {} end,
}
function AddEventHandler() end
function Wait() end
function CreateThread() end
function GetCurrentResourceName() return 'custom-career' end
function Player(_src)
    return { state = { set = function() end } }
end
function _L(key) return tostring(key) end
function TriggerClientEvent(_event, _target, message, _kind)
    notifications[#notifications + 1] = tostring(message)
end

local function makePlayer(src)
    players[src] = {
        PlayerData = {
            source = src,
            citizenid = 'CID' .. tostring(src),
            name = 'Tester',
            job = {
                name = 'police',
                label = 'Police',
                isboss = false,
                grade = { name = 'Officer', level = 2 },
            },
            gang = { name = 'none', label = 'None', grade = { name = 'None', level = 0 } },
            metadata = {
                rep = {},
                criminalrecord = { hasRecord = false },
            },
        },
        Functions = {
            GetRep = function() return 0 end,
        },
    }
end

local function load_lua(path)
    local handle = assert(io.open(path, 'r'))
    local source = handle:read('a')
    handle:close()
    assert(load(source, '@' .. path))()
end

load_lua(RES .. '/configs.lua')
load_lua(RES .. '/server/main.lua')

makePlayer(1)

local function run(name, initialStatus)
    state.quals = {}
    state.calls = {}
    notifications = {}
    if initialStatus then
        state.quals['air.fixed'] = { status = initialStatus }
    end
    local handler = assert(commands['careertest'], '/careertest 未注册')
    handler(1)
    local row = state.quals['air.fixed']
    emit(name .. '_STATUS', row and row.status or 'none')
    emit(name .. '_CALLS', table.concat(state.calls, ','))
    emit(name .. '_NOTIFY', table.concat(notifications, ' || '))
end

run('ACTIVE', 'active')
run('UNCLAIMED', nil)
run('SUSPENDED', 'suspended')
run('REVOKED', 'revoked')
run('EXPIRED', 'expired')

io.write(table.concat(OUT, '\n'), '\n')
