-- tests/unit/layer3_business/fixtures/cityhall_probe.lua
-- 真加载 qb-cityhall 的 config.lua + server/main.lua。
-- 覆盖：证件申领的索引校验、新手三件套不可重复领取、驾校邮件条数上限、申请工作的距离用服务端坐标。

local RES = arg[1] or error('need resource dir')

local OUT = {}
local function emit(...)
    local parts = {}
    for index = 1, select('#', ...) do parts[index] = tostring(select(index, ...)) end
    OUT[#OUT + 1] = table.concat(parts, '|')
end

local clock = 1000000
os = setmetatable({ time = function() return clock end, date = os.date }, { __index = os })

local state = {
    added = {},
    removed = {},       -- RemoveItem 回滚调用
    refunded = {},      -- AddMoney 退款调用
    mails = {},
    jobs = {},
    money = {},
    licenses = {},      -- GrantLicense 调用（不是玩家持证状态）
    players = {},
    notifications = {},
    events = {},        -- 事件序列：money / add / license / refund / remove
    coords = nil,
    refuseMoney = false,
    addItemResult = nil,
    grantResult = nil,
}

local function makePlayer(source, citizenid)
    local player = {}
    player.PlayerData = {
        source = source, citizenid = citizenid or ('CID' .. source),
        license = 'LIC' .. source,
        job = { name = 'unemployed', onduty = false, grade = { level = 0 } },
        metadata = { licences = {}, cert_status = {} },
        money = { cash = 5000, bank = 5000 },
        items = {},
        charinfo = { firstname = 'Test', lastname = 'Player', birthdate = '1990-01-01', gender = 0, nationality = 'FR', phone = '555-0100' },
    }
    player.Functions = {
        SetMetaData = function(key, value) player.PlayerData.metadata[key] = value end,
        RemoveMoney = function(kind, amount)
            state.money[#state.money + 1] = { kind = kind, amount = amount }
            state.events[#state.events + 1] = 'money'
            if state.refuseMoney then return false end
            return true
        end,
        AddMoney = function(kind, amount, reason)
            state.refunded[#state.refunded + 1] = { kind = kind, amount = amount, reason = reason }
            state.events[#state.events + 1] = 'refund'
            return true
        end,
        SetJob = function(name, grade) state.jobs[#state.jobs + 1] = { name = name, grade = grade } end,
    }
    return player
end

local QBCoreMock = {
    Functions = {
        GetPlayer = function(source) return state.players[tonumber(source) or -1] end,
        GetPlayerByCitizenId = function(cid)
            for _, player in pairs(state.players) do
                if player.PlayerData.citizenid == cid then return player end
            end
            return nil
        end,
        CreateCallback = function() end,
        HasPermission = function() return false end,
        GetDutyCount = function() return 0 end,
    },
    Shared = {
        Items = setmetatable({}, { __index = function(_, key) return { label = tostring(key) } end }),
        StarterItems = { { item = 'phone' }, { item = 'id_card' }, { item = 'driver_license' } },
        Jobs = setmetatable({}, {
            __index = function(_, key)
                if key == 'trucker' then
                    return { label = 'Trucker', grades = { ['0'] = { name = 'Trainee' } } }
                end
                if key == 'police' then
                    return { label = 'Police', grades = { ['0'] = { name = 'Cadet' } } }
                end
                return nil
            end,
        }),
    },
    Commands = { Add = function() end },
}

local handlers = {}
RegisterNetEvent = function(name, fn) handlers[name] = fn end
RegisterServerEvent = RegisterNetEvent
AddEventHandler = function(name, fn) handlers[name] = fn end
TriggerClientEvent = function(name, target, ...)
    if name == 'QBCore:Notify' then
        state.notifications[#state.notifications + 1] = { target = target, args = { ... } }
    end
end
TriggerEvent = function() end
CreateThread = function() end
SetTimeout = function() end
Wait = function() end
GetGameTimer = function() return clock end
GetConvar = function(_, default) return default end
local convars = { pilot_exam_required = 0 }
GetConvarInt = function(name, default)
    local value = convars[name]
    if value == nil then return default end
    return value
end
GetPlayerName = function(source) return 'player' .. tostring(source) end
GetPlayerPed = function(source) return source end

local vectorMeta = {}
vectorMeta.__sub = function(a, b)
    return setmetatable({ x = (a.x or 0) - (b.x or 0), y = (a.y or 0) - (b.y or 0), z = (a.z or 0) - (b.z or 0) }, vectorMeta)
end
vectorMeta.__len = function(a) return math.sqrt((a.x or 0) ^ 2 + (a.y or 0) ^ 2 + (a.z or 0) ^ 2) end
local function vec3(x, y, z) return setmetatable({ x = x or 0.0, y = y or 0.0, z = z or 0.0 }, vectorMeta) end
local function vec4(x, y, z, w) local v = vec3(x, y, z); v.w = w; return v end
vector2 = function(x, y) return { x = x, y = y } end
vector3 = vec3
vector4 = vec4
GetEntityCoords = function() return state.coords or vec3(0.0, 0.0, 0.0) end

Lang = { t = function(a, b) local key = type(a) == 'string' and a or b; return tostring(key) end }
json = { encode = function() return '{}' end, decode = function() return {} end }
MySQL = {
    query = { await = function() return {} end },
    single = { await = function() return nil end },
    scalar = { await = function() return 0 end },
    insert = function() end,
    update = function() end,
}

exports = setmetatable({}, {
    __call = function(_, name, fn) rawset(exports, name, fn) end,
    __index = function(_, name)
        if name == 'qb-core' then return { GetCoreObject = function() return QBCoreMock end } end
        if name == 'qb-inventory' then
            return {
                AddItem = function(_, src, item, amount)
                    state.added[#state.added + 1] = { src = src, item = item, amount = amount }
                    state.events[#state.events + 1] = 'add'
                    return state.addItemResult ~= false
                end,
                RemoveItem = function(_, src, item, amount)
                    state.removed[#state.removed + 1] = { src = src, item = item, amount = amount }
                    state.events[#state.events + 1] = 'remove'
                    return true
                end,
            }
        end
        if name == 'custom-certificates' then
            return {
                GetLicenseStatus = function(_, src, kind)
                    local player = state.players[tonumber(src) or -1]
                    if not player then return nil end
                    -- 与 custom-certificates 的 GetProjectedStatus 一致：
                    -- 没有行 = unclaimed（不是 nil）。
                    local certStatus = player.PlayerData.metadata.cert_status
                    return certStatus and certStatus[kind] or 'unclaimed'
                end,
                GrantLicense = function(_, src, kind)
                    state.licenses[#state.licenses + 1] = { src = src, kind = kind }
                    state.events[#state.events + 1] = 'license'
                    if state.grantResult == false then return false, 'stub grant failed' end
                    local player = state.players[tonumber(src) or -1]
                    if player then
                        player.PlayerData.metadata.cert_status[kind] = 'held'
                        player.PlayerData.metadata.licences[kind] = true
                    end
                    return true, 'ok'
                end,
            }
        end
        if name == 'qb-phone' then
            return { sendNewMailToOffline = function(_, cid) state.mails[#state.mails + 1] = cid end }
        end
        return setmetatable({}, { __index = function() return function() return true end end })
    end,
})

local function load_lua(path, chunkname)
    local handle = assert(io.open(path, 'r'))
    local source = handle:read('a')
    handle:close()
    source = source:gsub('`([A-Za-z0-9_]+)`', "GetHashKey('%1')")
    source = source:gsub('vec3%(', 'vector3(')
    source = source:gsub('vec4%(', 'vector4(')
    assert(load(source, '@' .. chunkname))()
end
GetHashKey = function(value) return 'hash:' .. tostring(value) end

load_lua(RES .. '/config.lua', 'config.lua')
load_lua(RES .. '/server/main.lua', 'main.lua')

local function fireAs(src, name, ...)
    _G.source = src
    local handler = handlers[name]
    if not handler then error('handler 未注册: ' .. name) end
    local ok, err = pcall(handler, ...)
    _G.source = nil
    if not ok then OUT[#OUT + 1] = 'HANDLER_ERROR|' .. name .. '|' .. tostring(err) end
    return ok
end

state.players[1] = makePlayer(1)
state.players[2] = makePlayer(2, 'CIDSCHOOL')

-- 先把"新手三件套"标记为已领取（模拟正常玩家），让后面的取证流程不被它干扰
state.players[1].PlayerData.items = {
    { name = 'phone', amount = 1 }, { name = 'id_card', amount = 1 }, { name = 'driver_license', amount = 1 },
}

-- ── 1. requestId：坏 hall / 坏 item 不崩 ──
emit('SCENARIO', 'request-id')
emit('ID_BAD_HALL_SAFE', tostring(fireAs(1, 'qb-cityhall:server:requestId', 'id_card', 'not-a-hall')))
emit('ID_BAD_HALL_INDEX_SAFE', tostring(fireAs(1, 'qb-cityhall:server:requestId', 'id_card', 99)))
emit('ID_BAD_ITEM_SAFE', tostring(fireAs(1, 'qb-cityhall:server:requestId', 42, 1)))

-- ── 2. getIDs：已有的东西不再发（原来可以无限刷）──
emit('SCENARIO', 'starter-items')
state.added = {}
fireAs(1, 'qb-cityhall:server:getIDs')
emit('STARTER_REPEAT_NOTHING_ADDED', tostring(#state.added == 0))

state.added = {}
state.players[1].PlayerData.items = {}         -- 新角色：什么都没有
fireAs(1, 'qb-cityhall:server:getIDs')
emit('STARTER_FIRST_TIME_ADDED', tostring(#state.added == 3))
state.added = {}
fireAs(1, 'qb-cityhall:server:getIDs')          -- 但背包没同步（还没真正入包）→ 仍会补发；用第二次的语义说明
emit('STARTER_REPEAT_WITH_EMPTY_BAG', tostring(#state.added))

-- ── 3. sendDriverTest：条数上限 ──
emit('SCENARIO', 'driver-test')
state.mails = {}
local many = {}
for index = 1, 50 do many[index] = 'CID' .. index end
clock = clock + 100
fireAs(1, 'qb-cityhall:server:sendDriverTest', many)
emit('DRIVERTEST_MAIL_COUNT', tostring(#state.mails))
state.mails = {}
fireAs(1, 'qb-cityhall:server:sendDriverTest', many)   -- 冷却内
emit('DRIVERTEST_COOLDOWN', tostring(#state.mails == 0))

-- ── 4. ApplyJob：距离必须用服务端配置里的市政厅坐标 ──
emit('SCENARIO', 'apply-job')
local hall = Config.Cityhalls[1]
state.coords = vec3(hall.coords.x, hall.coords.y, hall.coords.z)
-- 正常客户端传的就是这间市政厅的坐标
state.jobs = {}
fireAs(1, 'qb-cityhall:server:ApplyJob', 'trucker', vec3(hall.coords.x, hall.coords.y, hall.coords.z))
emit('APPLY_JOB_OK', tostring(#state.jobs == 1 and state.jobs[1].name == 'trucker'))

state.jobs = {}
fireAs(1, 'qb-cityhall:server:ApplyJob', 'police', vec3(0.0, 0.0, 0.0))
emit('APPLY_JOB_NOT_IN_LIST_REJECTED', tostring(#state.jobs == 0))

-- 玩家在远处，但把"市政厅坐标"谎报成自己脚下 → 必须仍被拒
state.coords = vec3(5000.0, 5000.0, 0.0)
state.jobs = {}
fireAs(1, 'qb-cityhall:server:ApplyJob', 'trucker', vec3(5000.0, 5000.0, 0.0))
emit('APPLY_JOB_REMOTE_REJECTED', tostring(#state.jobs == 0))

-- ── 5. 证件申领：先校验状态 → 扣费 → 发物 → 授权；任一步失败都回滚 ──
local function resetCertScenario(certStatus, licences)
    state.money = {}
    state.licenses = {}
    state.added = {}
    state.refunded = {}
    state.removed = {}
    state.events = {}
    state.refuseMoney = false
    state.addItemResult = nil
    state.grantResult = nil
    state.players[1].PlayerData.items = {}
    state.players[1].PlayerData.metadata.cert_status = certStatus or {}
    state.players[1].PlayerData.metadata.licences = licences or {}
end

local function countEvents(name)
    local n = 0
    for _, ev in ipairs(state.events) do
        if ev == name then n = n + 1 end
    end
    return n
end

emit('SCENARIO', 'cert-request-id')

-- 1. 未持有 + 拒付：不能先授权，也不能发物
resetCertScenario()
state.refuseMoney = true
fireAs(1, 'qb-cityhall:server:requestId', 'pilot_license', 1)
emit('PILOT_NO_MONEY_NO_LICENCE',
    tostring(#state.added == 0 and #state.licenses == 0 and #state.money == 1
        and countEvents('refund') == 0 and countEvents('remove') == 0
        and state.players[1].PlayerData.metadata.cert_status.pilot == nil))

-- 2. 有钱：先扣费、再发物、最后只授权一次
resetCertScenario()
fireAs(1, 'qb-cityhall:server:requestId', 'pilot_license', 1)
local moneyAt, licenseAt = nil, nil
for index, ev in ipairs(state.events) do
    if ev == 'money' and not moneyAt then moneyAt = index end
    if ev == 'license' and not licenseAt then licenseAt = index end
end
emit('PILOT_PAID_THEN_GRANTED_ONCE',
    tostring(#state.money == 1 and #state.licenses == 1 and #state.added == 1
        and moneyAt ~= nil and licenseAt ~= nil and moneyAt < licenseAt
        and state.players[1].PlayerData.metadata.cert_status.pilot == 'held'))

-- 3. 发物失败：退款一次，授权不调用
resetCertScenario()
state.addItemResult = false
fireAs(1, 'qb-cityhall:server:requestId', 'pilot_license', 1)
emit('PILOT_ADD_ITEM_FAIL_REFUNDED',
    tostring(#state.refunded == 1 and #state.licenses == 0 and #state.removed == 0
        and state.players[1].PlayerData.metadata.cert_status.pilot == nil))

-- 4. 授权失败：退回物品 + 退款，状态不变
resetCertScenario()
state.grantResult = false
fireAs(1, 'qb-cityhall:server:requestId', 'pilot_license', 1)
emit('PILOT_GRANT_FAIL_ROLLED_BACK',
    tostring(#state.licenses == 1 and #state.removed == 1 and #state.refunded == 1
        and #state.money == 1 and state.removed[1].item == 'pilot_license'
        and state.players[1].PlayerData.metadata.cert_status.pilot == nil))

-- 5. revoked / suspended：扣费之前就拒绝，状态不变（吊销不可自助买回）
resetCertScenario({ pilot = 'revoked' }, { pilot = false })
fireAs(1, 'qb-cityhall:server:requestId', 'pilot_license', 1)
emit('REVOKED_REJECTED_BEFORE_CHARGE',
    tostring(#state.money == 0 and #state.licenses == 0 and #state.added == 0
        and countEvents('refund') == 0 and countEvents('remove') == 0))
emit('REVOKED_STILL_REVOKED',
    tostring(state.players[1].PlayerData.metadata.cert_status.pilot == 'revoked'))

resetCertScenario({ pilot = 'suspended' }, { pilot = false })
fireAs(1, 'qb-cityhall:server:requestId', 'pilot_license', 1)
emit('SUSPENDED_REJECTED_BEFORE_CHARGE',
    tostring(#state.money == 0 and #state.licenses == 0 and #state.added == 0))
emit('SUSPENDED_STILL_SUSPENDED',
    tostring(state.players[1].PlayerData.metadata.cert_status.pilot == 'suspended'))

-- 6. held 补办：发卡但不再授权（GrantLicense 对 held 必然 already_held）
resetCertScenario({ pilot = 'held' }, { pilot = true })
fireAs(1, 'qb-cityhall:server:requestId', 'pilot_license', 1)
emit('HELD_REISSUE_NO_REGRANT',
    tostring(#state.licenses == 0 and #state.added == 1 and #state.money == 1
        and state.players[1].PlayerData.metadata.cert_status.pilot == 'held'))

-- ── 7. S9b：pilot 首次申领的航校考试闸门 ──
-- 默认 pilot_exam_required=0 完全保持现状；=1 时 unclaimed 在扣费之前拒绝。
emit('SCENARIO', 'pilot-exam-gate')

convars.pilot_exam_required = 0
resetCertScenario()
fireAs(1, 'qb-cityhall:server:requestId', 'pilot_license', 1)
emit('CITYHALL_EXAM_FLAG_OFF_UNCLAIMED_ALLOWED',
    tostring(#state.money == 1 and #state.added == 1 and #state.licenses == 1))

convars.pilot_exam_required = 1
resetCertScenario()
fireAs(1, 'qb-cityhall:server:requestId', 'pilot_license', 1)
local examNotify = state.notifications[#state.notifications]
emit('CITYHALL_EXAM_FLAG_ON_UNCLAIMED_BLOCKED',
    tostring(#state.money == 0 and #state.added == 0 and #state.licenses == 0
        and countEvents('refund') == 0 and countEvents('remove') == 0))
emit('CITYHALL_EXAM_FLAG_ON_NOTIFY_HAS_FLIGHT_SCHOOL',
    tostring(examNotify ~= nil and examNotify.args[1] ~= nil
        and tostring(examNotify.args[1]):lower():find('flight exam', 1, true) ~= nil))

-- held 补卡不受考试闸门影响（也不重新授权）。
resetCertScenario({ pilot = 'held' }, { pilot = true })
fireAs(1, 'qb-cityhall:server:requestId', 'pilot_license', 1)
emit('CITYHALL_EXAM_FLAG_ON_HELD_REISSUE_ALLOWED',
    tostring(#state.money == 1 and #state.added == 1 and #state.licenses == 0))

-- 非 pilot 证件不受影响。
resetCertScenario()
fireAs(1, 'qb-cityhall:server:requestId', 'driver_license', 1)
emit('CITYHALL_EXAM_FLAG_ON_OTHER_CERT_ALLOWED',
    tostring(#state.money == 1 and #state.added == 1 and #state.licenses == 1))

-- revoked/suspended 仍走原来的 reinstatement 拒绝，不被误报成 exam_required。
resetCertScenario({ pilot = 'revoked' }, { pilot = false })
fireAs(1, 'qb-cityhall:server:requestId', 'pilot_license', 1)
emit('CITYHALL_EXAM_FLAG_ON_REVOKED_STILL_REINSTATE',
    tostring(#state.money == 0 and #state.added == 0 and #state.licenses == 0))

emit('SCENARIO', 'done')
io.write(table.concat(OUT, '\n'), '\n')
