-- flight_school_probe.lua — S9b（#653）航校考试闭环探针
--
-- 用法:
--   lua5.4 flight_school_probe.lua <custom-flight-school 资源目录> <core-identity 资源目录>
--
-- 真加载：
--   * core-identity/config/exam.lua（规则唯一来源）
--   * custom-flight-school/config.lua
--   * core-identity/server/exam.lua 的纯函数区（只取 ValidateEvidenceShape）
--   * custom-flight-school/server/main.lua
--
-- 假 Db / 假 identity 服务只验证**决策、参数与清理**，不是 MariaDB/真机行为。
-- 输出最后一行 JSON：{ ok, failed, results = [{ name, ok, detail }] }。

local RESOURCE = arg[1]
local IDENTITY = arg[2]
if not RESOURCE or not IDENTITY then
    error('用法: lua5.4 flight_school_probe.lua <flight-school 目录> <core-identity 目录>')
end

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = {
        name = name,
        ok = ok and true or false,
        detail = tostring(detail or ''),
    }
end

local function loadSource(path)
    local chunk, err = loadfile(path)
    assert(chunk, '无法加载 ' .. path .. ': ' .. tostring(err))
    return chunk()
end

-- ==============================================================
-- 0. 固定时钟 + 假 FiveM 运行时
-- ==============================================================

local realTime = os.time
local clock = 1790000000
os = setmetatable({
    time = function(value)
        if value ~= nil then return realTime(value) end
        return clock
    end,
}, { __index = os })

local SCHOOL = { x = -1150.0, y = -2650.0, z = 13.0 }
local FAR = { x = 5000.0, y = 5000.0, z = 20.0 }

local state = {
    players = {},
    connected = {},
    licenseStatus = {},
    coords = {},
    vehicleByPed = {},
    pedExists = {},
    money = {},
    refunds = {},
    vehicles = {},
    deleted = {},
    entityBuckets = {},
    playerBuckets = {},
    seats = {},
    clientEvents = {},
    notifications = {},
    logs = {},
    examStarts = {},
    checkpoints = {},
    aborts = {},
    grants = {},
    netEvents = {},
    commands = {},
    examStartMode = 'ok',
    examStartDetail = nil,
    checkpointQueue = {},
    checkpointDefault = { 'active', nil },
    grantResult = true,
    grantDetail = nil,
    refuseMoney = false,
    createVehicleFails = false,
    lastExamId = nil,
    convars = {},
}

local function makePlayer(source, citizenid)
    local player = {}
    player.PlayerData = {
        source = source,
        citizenid = citizenid,
        metadata = { licences = {}, cert_status = {} },
        items = {},
        charinfo = { firstname = 'Test', lastname = 'Pilot' },
    }
    player.Functions = {
        RemoveMoney = function(kind, amount, reason)
            state.money[#state.money + 1] = {
                kind = kind, amount = amount, reason = reason, source = source,
            }
            if state.refuseMoney then return false end
            return true
        end,
        AddMoney = function(kind, amount, reason)
            state.refunds[#state.refunds + 1] = {
                kind = kind, amount = amount, reason = reason, source = source,
            }
            return true
        end,
    }
    return player
end

state.players[1] = makePlayer(1, 'CIDONE')
state.players[2] = makePlayer(2, 'CIDFAR')
state.players[3] = makePlayer(3, 'CIDHELD')
state.players[4] = makePlayer(4, 'CIDREVK')
state.players[5] = makePlayer(5, 'CIDSUSP')
state.players[6] = makePlayer(6, 'CIDEXPR')

local QBCoreMock = {
    Functions = {
        GetPlayer = function(source)
            return state.players[tonumber(source) or -1]
        end,
    },
    Commands = {
        Add = function(name, _help, _args, _required, handler)
            state.commands[name] = handler
        end,
    },
}

local function examStartStub(_, source, citizenid)
    state.examStarts[#state.examStarts + 1] = {
        source = source, citizenid = citizenid,
    }
    if state.examStartMode == 'fail' then
        return false, state.examStartDetail or 'exam_active'
    end
    local examId = ('flt-%s-%d-%04x'):format(
        tostring(citizenid):sub(-6), clock, #state.examStarts)
    state.lastExamId = examId
    return examId, 'token-' .. examId
end

local function examCheckpointStub(_, sessionId, x, y, z)
    state.checkpoints[#state.checkpoints + 1] = {
        sessionId = sessionId, x = x, y = y, z = z,
    }
    local entry = table.remove(state.checkpointQueue, 1) or state.checkpointDefault
    return entry[1], entry[2]
end

local function examAbortStub(_, sessionId, reason)
    state.aborts[#state.aborts + 1] = { sessionId = sessionId, reason = reason }
    return true, reason
end

local function examGetStub(_, sessionId)
    for index = #state.examStarts, 1, -1 do
        if state.lastExamId == sessionId and index > 0 then
            return { exam_id = sessionId, status = 'active' }
        end
    end
    return nil
end

local function grantStub(_, source, certType, issuer, ref, expiresAt, evidence)
    state.grants[#state.grants + 1] = {
        source = source, certType = certType, issuer = issuer,
        ref = ref, expiresAt = expiresAt, evidence = evidence,
    }
    if state.grantResult == false then
        return false, state.grantDetail or 'db_error'
    end
    return true, 'license pilot granted'
end

exports = setmetatable({}, {
    __call = function(_, name, fn) rawset(exports, name, fn) end,
    __index = function(_, name)
        if name == 'qb-core' then
            return { GetCoreObject = function() return QBCoreMock end }
        end
        if name == 'core-identity' then
            return {
                service_identity_ExamStart = examStartStub,
                service_identity_ExamCheckpoint = examCheckpointStub,
                service_identity_ExamAbort = examAbortStub,
                service_identity_ExamGet = examGetStub,
            }
        end
        if name == 'custom-certificates' then
            return {
                GetLicenseStatus = function(_, source)
                    return state.licenseStatus[tonumber(source) or -1] or 'unclaimed'
                end,
                GrantLicense = grantStub,
            }
        end
        return {}
    end,
})

local handlers = {}
print = function(...)
    local parts = {}
    for index = 1, select('#', ...) do
        parts[index] = tostring(select(index, ...))
    end
    state.logs[#state.logs + 1] = table.concat(parts, ' ')
end

GetPlayerName = function(source)
    local id = tonumber(source)
    if state.connected[id] then
        return 'player' .. tostring(id)
    end
    return nil
end

GetPlayerPed = function(source)
    local id = tonumber(source)
    if state.pedExists[id] == false then return 0 end
    return id
end

GetEntityCoords = function(ped)
    local id = tonumber(ped)
    return state.coords[id] or { x = 0.0, y = 0.0, z = 0.0 }
end

GetVehiclePedIsIn = function(ped, _last)
    return state.vehicleByPed[tonumber(ped)] or 0
end

local nextVehicle = 1000
CreateVehicleServerSetter = function(model, kind, x, y, z, heading)
    if state.createVehicleFails then return 0 end
    nextVehicle = nextVehicle + 1
    state.vehicles[#state.vehicles + 1] = {
        vehicle = nextVehicle, model = model, kind = kind,
        x = x, y = y, z = z, heading = heading,
    }
    return nextVehicle
end

CreateVehicle = function()
    error('CreateVehicle fallback should not be used when CreateVehicleServerSetter exists')
end

SetEntityRoutingBucket = function(vehicle, bucket)
    state.entityBuckets[#state.entityBuckets + 1] = {
        vehicle = vehicle, bucket = bucket,
    }
end

SetPlayerRoutingBucket = function(source, bucket)
    state.playerBuckets[#state.playerBuckets + 1] = {
        source = source, bucket = bucket,
    }
end

SetPedIntoVehicle = function(ped, vehicle, seat)
    state.seats[#state.seats + 1] = {
        ped = ped, vehicle = vehicle, seat = seat,
    }
    state.vehicleByPed[tonumber(ped)] = vehicle
end

DeleteEntity = function(vehicle)
    state.deleted[#state.deleted + 1] = vehicle
end

TriggerClientEvent = function(name, target, payload)
    state.clientEvents[#state.clientEvents + 1] = {
        name = name, target = target, payload = payload,
    }
    if name == 'QBCore:Notify' then
        state.notifications[#state.notifications + 1] = {
            target = target, payload = payload,
        }
    end
end

TriggerEvent = function() end
CreateThread = function() end
Wait = function() end
RegisterNetEvent = function(name)
    state.netEvents[#state.netEvents + 1] = name
end
RegisterServerEvent = RegisterNetEvent
AddEventHandler = function(name, fn) handlers[name] = fn end
GetCurrentResourceName = function() return 'custom-flight-school' end
GetConvar = function(name, default)
    local value = state.convars[name]
    if value == nil then return default end
    return value
end

-- ==============================================================
-- 1. 加载规则 / 配置 / 服务端
-- ==============================================================

loadSource(IDENTITY .. '/config/exam.lua')
loadSource(RESOURCE .. '/config.lua')

-- exam.lua 的运行时区需要 Db/IdentityCore；这里不给，只保留纯函数区。
Db = nil
IdentityCore = nil
loadSource(IDENTITY .. '/server/exam.lua')
assert(type(IdentityExam) == 'table' and type(IdentityExam.ValidateEvidenceShape) == 'function',
    'core-identity exam.lua 纯函数区没有加载')

loadSource(RESOURCE .. '/server/main.lua')
assert(type(FlightSchool) == 'table' and type(FlightSchool.Start) == 'function',
    'server/main.lua 没有导出 FlightSchool.Start')

-- ==============================================================
-- 2. 探针工具
-- ==============================================================

local function resetScenario()
    FlightSchool.Sessions = {}
    FlightSchool.SessionsBySource = {}
    state.connected = { [1] = true, [2] = true, [3] = true, [4] = true,
        [5] = true, [6] = true }
    state.licenseStatus = {
        [1] = 'unclaimed', [2] = 'unclaimed', [3] = 'held',
        [4] = 'revoked', [5] = 'suspended', [6] = 'expired',
    }
    state.coords = {
        [1] = { x = SCHOOL.x, y = SCHOOL.y, z = SCHOOL.z },
        [2] = { x = FAR.x, y = FAR.y, z = FAR.z },
        [3] = { x = SCHOOL.x, y = SCHOOL.y, z = SCHOOL.z },
        [4] = { x = SCHOOL.x, y = SCHOOL.y, z = SCHOOL.z },
        [5] = { x = SCHOOL.x, y = SCHOOL.y, z = SCHOOL.z },
        [6] = { x = SCHOOL.x, y = SCHOOL.y, z = SCHOOL.z },
    }
    state.vehicleByPed = {}
    state.pedExists = {}
    state.money = {}
    state.refunds = {}
    state.vehicles = {}
    state.deleted = {}
    state.entityBuckets = {}
    state.playerBuckets = {}
    state.seats = {}
    state.clientEvents = {}
    state.notifications = {}
    state.logs = {}
    state.examStarts = {}
    state.checkpoints = {}
    state.aborts = {}
    state.grants = {}
    state.examStartMode = 'ok'
    state.examStartDetail = nil
    state.checkpointQueue = {}
    state.checkpointDefault = { 'active', nil }
    state.grantResult = true
    state.grantDetail = nil
    state.refuseMoney = false
    state.createVehicleFails = false
    state.lastExamId = nil
    state.convars = {}
end

local function lastEvent(name)
    for index = #state.clientEvents, 1, -1 do
        if state.clientEvents[index].name == name then
            return state.clientEvents[index]
        end
    end
    return nil
end

local function countEvents(name)
    local count = 0
    for _, event in ipairs(state.clientEvents) do
        if event.name == name then count = count + 1 end
    end
    return count
end

local function lastLogContains(fragment)
    for index = #state.logs, 1, -1 do
        if state.logs[index]:find(fragment, 1, true) then return true end
    end
    return false
end

local function payloadKeys(payload)
    local keys = {}
    for key in pairs(payload) do keys[#keys + 1] = key end
    table.sort(keys)
    return table.concat(keys, ',')
end

-- ==============================================================
-- 3. 配置：规则来自 identity，本资源不复制
-- ==============================================================

local school = Config.FlightSchool
check('config_school_values',
    type(school) == 'table'
        and school.coords.x == -1150.0
        and school.coords.y == -2650.0
        and school.coords.z == 13.0
        and school.radius == 10.0
        and school.spawn.x == -1130.0
        and school.spawn.y == -2680.0
        and school.spawn.z == 13.5
        and school.spawn.heading == 330.0
        and school.model == 'mammatus'
        and school.fee == 1000,
    ('coords=%s,%s,%s fee=%s model=%s'):format(
        tostring(school and school.coords.x), tostring(school and school.coords.y),
        tostring(school and school.coords.z), tostring(school and school.fee),
        tostring(school and school.model)))

check('config_exam_read_from_identity',
    type(Config.Exam) == 'table'
        and type(Config.Exam.checkpoints) == 'table'
        and #Config.Exam.checkpoints == 3
        and Config.Exam.landing ~= nil
        and school.checkpoints == nil
        and school.landing == nil,
    ('exam_cps=%s school_copy=%s'):format(
        tostring(Config.Exam and #Config.Exam.checkpoints),
        tostring(school and school.checkpoints ~= nil)))

-- ==============================================================
-- 4. 报名：距离 / 资质 / 收费 / 会话 / 载具 / payload
-- ==============================================================

resetScenario()
local startedOk, examId = FlightSchool.Start(1)
local payment = state.money[1]
local session = examId and FlightSchool.Sessions[examId] or nil
check('start_near_unclaimed_ok',
    startedOk == true and type(examId) == 'string' and session ~= nil,
    ('ok=%s exam=%s session=%s'):format(
        tostring(startedOk), tostring(examId), tostring(session ~= nil)))

check('start_charges_cash_once',
    #state.money == 1 and payment ~= nil
        and payment.kind == 'cash' and payment.amount == 1000
        and payment.reason == 'flight-school-exam' and #state.refunds == 0,
    ('money=%s amount=%s reason=%s refunds=%s'):format(
        tostring(#state.money), tostring(payment and payment.amount),
        tostring(payment and payment.reason), tostring(#state.refunds)))

check('start_calls_identity_with_caller_identity',
    #state.examStarts == 1
        and state.examStarts[1].source == 1
        and state.examStarts[1].citizenid == 'CIDONE',
    ('calls=%s src=%s cid=%s'):format(
        tostring(#state.examStarts), tostring(state.examStarts[1] and state.examStarts[1].source),
        tostring(state.examStarts[1] and state.examStarts[1].citizenid)))

local spawned = state.vehicles[1]
check('start_spawns_training_plane',
    #state.vehicles == 1 and spawned ~= nil
        and spawned.model == 'mammatus' and spawned.kind == 'plane'
        and spawned.x == -1130.0 and spawned.y == -2680.0
        and spawned.z == 13.5 and spawned.heading == 330.0
        and session.vehicle == spawned.vehicle,
    ('vehicles=%s model=%s kind=%s pos=%s,%s,%s heading=%s'):format(
        tostring(#state.vehicles), tostring(spawned and spawned.model),
        tostring(spawned and spawned.kind), tostring(spawned and spawned.x),
        tostring(spawned and spawned.y), tostring(spawned and spawned.z),
        tostring(spawned and spawned.heading)))

local entityBucket = state.entityBuckets[1]
local playerBucket
for index = #state.playerBuckets, 1, -1 do
    if state.playerBuckets[index].source == 1 then
        playerBucket = state.playerBuckets[index]
        break
    end
end
check('start_isolates_session_bucket',
    entityBucket ~= nil and entityBucket.bucket == 10001
        and playerBucket ~= nil and playerBucket.bucket == 10001
        and session.bucket == 10001,
    ('entity=%s player=%s session=%s'):format(
        tostring(entityBucket and entityBucket.bucket),
        tostring(playerBucket and playerBucket.bucket),
        tostring(session and session.bucket)))

local seat = state.seats[1]
check('start_puts_player_in_driver_seat',
    seat ~= nil and seat.ped == 1 and seat.vehicle == session.vehicle and seat.seat == -1,
    ('seats=%s ped=%s vehicle=%s seat=%s'):format(
        tostring(#state.seats), tostring(seat and seat.ped),
        tostring(seat and seat.vehicle), tostring(seat and seat.seat)))

local startedEvent = lastEvent('flight_school:client:started')
local payload = startedEvent and startedEvent.payload or {}
local allowedKeys = {
    checkpoints = true, landing = true,
    checkpoint_radius = true, checkpoint_vertical_tolerance = true,
    landing_radius = true, landing_vertical_tolerance = true,
    hud = true,
}
local extraKeys = {}
for key in pairs(payload) do
    if not allowedKeys[key] then extraKeys[#extraKeys + 1] = key end
end
check('start_payload_is_visual_only',
    startedEvent ~= nil and startedEvent.target == 1
        and #extraKeys == 0
        and payload.session_token == nil
        and payload.citizenid == nil
        and payload.exam_id == nil
        and payload.vehicle == nil
        and type(payload.checkpoints) == 'table'
        and #payload.checkpoints == #Config.Exam.checkpoints
        and payload.checkpoints[1].x == Config.Exam.checkpoints[1].x
        and payload.landing.z == Config.Exam.landing.z,
    ('keys=%s extra=%s'):format(payloadKeys(payload), table.concat(extraKeys, ',')))

-- 距离：远处玩家在收费/开考前被拒。
resetScenario()
local farOk, farDetail = FlightSchool.Start(2)
check('start_rejects_outside_school',
    farOk == false and farDetail == 'too_far'
        and #state.money == 0 and #state.examStarts == 0 and #state.vehicles == 0,
    ('ok=%s detail=%s money=%s starts=%s'):format(
        tostring(farOk), tostring(farDetail), tostring(#state.money),
        tostring(#state.examStarts)))

-- 资质：held / revoked / suspended / expired 都不走考试。
resetScenario()
local statusCase = { { 3, 'held' }, { 4, 'revoked' }, { 5, 'suspended' }, { 6, 'expired' } }
local statusProblems = {}
for _, row in ipairs(statusCase) do
    local ok, detail = FlightSchool.Start(row[1])
    if ok ~= false or detail ~= row[2] then
        statusProblems[#statusProblems + 1] = ('%s:%s/%s'):format(
            tostring(row[1]), tostring(ok), tostring(detail))
    end
end
check('start_requires_unclaimed_license',
    #statusProblems == 0 and #state.money == 0 and #state.examStarts == 0,
    table.concat(statusProblems, ';'))

-- ExamStart 失败：退款，不生成载具/会话。
resetScenario()
state.examStartMode = 'fail'
state.examStartDetail = 'rate_limited'
local failStartOk, failStartDetail = FlightSchool.Start(1)
check('start_refunds_when_exam_start_fails',
    failStartOk == false and failStartDetail == 'rate_limited'
        and #state.money == 1 and #state.refunds == 1
        and state.refunds[1].amount == 1000
        and #state.vehicles == 0 and next(FlightSchool.Sessions) == nil,
    ('ok=%s detail=%s refunds=%s vehicles=%s'):format(
        tostring(failStartOk), tostring(failStartDetail),
        tostring(#state.refunds), tostring(#state.vehicles)))

-- 钱不够：不调用 ExamStart。
resetScenario()
state.refuseMoney = true
local poorOk, poorDetail = FlightSchool.Start(1)
check('start_rejects_insufficient_money',
    poorOk == false and poorDetail == 'insufficient_money'
        and #state.examStarts == 0 and #state.vehicles == 0 and #state.refunds == 0,
    ('ok=%s detail=%s starts=%s refunds=%s'):format(
        tostring(poorOk), tostring(poorDetail), tostring(#state.examStarts),
        tostring(#state.refunds)))

-- 载具生成失败：中止会话 + 退款。
resetScenario()
state.createVehicleFails = true
local spawnFailOk, spawnFailDetail = FlightSchool.Start(1)
check('start_refunds_when_vehicle_spawn_fails',
    spawnFailOk == false and spawnFailDetail == 'vehicle_unavailable'
        and #state.refunds == 1 and #state.aborts == 1
        and state.aborts[1].reason == 'aborted'
        and next(FlightSchool.Sessions) == nil,
    ('ok=%s detail=%s refunds=%s aborts=%s'):format(
        tostring(spawnFailOk), tostring(spawnFailDetail),
        tostring(#state.refunds), tostring(#state.aborts)))

-- ==============================================================
-- 5. 采样：服务端坐标 / 绑定载具 / HUD / 通过 / 失败
-- ==============================================================

resetScenario()
FlightSchool.Start(1)
state.coords[1] = { x = 123.5, y = 456.25, z = 789.0 }
local sampleStatus, sampleDetail = FlightSchool.Sample(state.lastExamId)
local checkpointCall = state.checkpoints[1]
check('sample_uses_server_coords',
    sampleStatus == 'active' and sampleDetail ~= nil
        and checkpointCall ~= nil
        and checkpointCall.x == 123.5 and checkpointCall.y == 456.25
        and checkpointCall.z == 789.0,
    ('status=%s x=%s y=%s z=%s'):format(
        tostring(sampleStatus), tostring(checkpointCall and checkpointCall.x),
        tostring(checkpointCall and checkpointCall.y),
        tostring(checkpointCall and checkpointCall.z)))

local hud = lastEvent('flight_school:client:hud')
check('sample_emits_hud',
    hud ~= nil and hud.payload.next_index == 0
        and hud.payload.total == #Config.Exam.checkpoints
        and hud.payload.phase == 'checkpoints',
    ('hud=%s next=%s total=%s phase=%s'):format(
        tostring(hud ~= nil), tostring(hud and hud.payload.next_index),
        tostring(hud and hud.payload.total), tostring(hud and hud.payload.phase)))

-- 不在绑定教练机：前 30 秒是 boarding grace，不失败；过期后才 vehicle_lost。
resetScenario()
FlightSchool.Start(1)
state.vehicleByPed[1] = 999
local graceStatus, graceDetail = FlightSchool.Sample(state.lastExamId)
check('sample_boarding_grace_keeps_session',
    graceStatus == 'active' and graceDetail == 'boarding'
        and next(FlightSchool.Sessions) ~= nil,
    ('status=%s detail=%s sessions=%s'):format(
        tostring(graceStatus), tostring(graceDetail),
        tostring(next(FlightSchool.Sessions) ~= nil)))
local graceSession = FlightSchool.Sessions[state.lastExamId]
graceSession.started_at = os.time() - 60
local lostStatus, lostDetail = FlightSchool.Sample(state.lastExamId)
local finished = lastEvent('flight_school:client:finished')
local bucketReset
for index = #state.playerBuckets, 1, -1 do
    if state.playerBuckets[index].source == 1 then
        bucketReset = state.playerBuckets[index]
        break
    end
end
check('sample_requires_bound_vehicle',
    lostStatus == 'failed' and lostDetail == 'vehicle_lost'
        and #state.aborts == 1 and state.aborts[1].reason == 'vehicle_lost'
        and #state.deleted == 1 and bucketReset ~= nil and bucketReset.bucket == 0
        and next(FlightSchool.Sessions) == nil
        and finished ~= nil and finished.payload.result == 'failed'
        and finished.payload.reason == 'vehicle_lost',
    ('status=%s detail=%s aborts=%s deleted=%s bucket=%s'):format(
        tostring(lostStatus), tostring(lostDetail), tostring(#state.aborts),
        tostring(#state.deleted), tostring(bucketReset and bucketReset.bucket)))

-- 断线：落 failed disconnect 并清理。
resetScenario()
FlightSchool.Start(1)
state.connected[1] = nil
local dropStatus, dropDetail = FlightSchool.Sample(state.lastExamId)
check('sample_cleans_up_on_disconnect',
    dropStatus == 'failed' and dropDetail == 'disconnect'
        and #state.checkpoints == 0
        and #state.deleted == 1 and next(FlightSchool.Sessions) == nil,
    ('status=%s detail=%s checkpoints=%s deleted=%s'):format(
        tostring(dropStatus), tostring(dropDetail),
        tostring(#state.checkpoints), tostring(#state.deleted)))

-- 检查点进度：HUD 推进到最后一段后进入 landing 阶段。
resetScenario()
FlightSchool.Start(1)
state.checkpointQueue = {
    { 'active', { checkpoint = 1 } },
    { 'active', { checkpoint = 2 } },
    { 'active', { checkpoint = 3 } },
}
local progression = {}
for _ = 1, 3 do
    FlightSchool.Sample(state.lastExamId)
    local event = lastEvent('flight_school:client:hud')
    progression[#progression + 1] = ('%s:%s'):format(
        tostring(event.payload.next_index), tostring(event.payload.phase))
end
check('sample_tracks_checkpoint_progress',
    table.concat(progression, ',') == '1:checkpoints,2:checkpoints,3:landing',
    table.concat(progression, ','))

-- rate_limited 不是失败，会话保留。
resetScenario()
FlightSchool.Start(1)
state.checkpointDefault = { nil, 'rate_limited' }
local rateStatus, rateDetail = FlightSchool.Sample(state.lastExamId)
check('sample_rate_limited_keeps_session',
    rateStatus == 'active' and rateDetail == 'rate_limited'
        and next(FlightSchool.Sessions) ~= nil and #state.deleted == 0,
    ('status=%s detail=%s sessions=%s'):format(
        tostring(rateStatus), tostring(rateDetail),
        tostring(next(FlightSchool.Sessions) ~= nil)))

-- 通过：GrantLicense 参数/证据形状 + 清理 + 成功通知。
resetScenario()
FlightSchool.Start(1)
state.checkpointQueue = { { 'passed', { duration_s = 600, speed = 5 } } }
local passStatus, passDetail = FlightSchool.Sample(state.lastExamId)
local grant = state.grants[1]
local evidenceShapeOk = grant ~= nil
    and IdentityExam.ValidateEvidenceShape(grant.evidence, 'CIDONE') == true
    and grant.evidence:sub(-6) == 'CIDONE'
local passNotify = lastEvent('QBCore:Notify')
check('sample_passed_grants_with_exam_evidence',
    passStatus == 'passed'
        and passDetail == nil
        and #state.grants == 1
        and grant.source == 1 and grant.certType == 'pilot'
        and grant.issuer == 'exam:flight'
        and grant.ref == ('exam:%s'):format(state.lastExamId)
        and grant.expiresAt == nil
        and evidenceShapeOk
        and next(FlightSchool.Sessions) == nil
        and #state.deleted == 1,
    ('status=%s grants=%s ref=%s evidence=%s shape=%s'):format(
        tostring(passStatus), tostring(#state.grants),
        tostring(grant and grant.ref), tostring(grant and grant.evidence),
        tostring(evidenceShapeOk)))

local passFinished = lastEvent('flight_school:client:finished')
check('sample_passed_notifies_success',
    passNotify ~= nil and type(passNotify.payload) == 'string'
        and passNotify.payload:find('passed', 1, true) ~= nil
        and passFinished ~= nil and passFinished.payload.result == 'passed',
    tostring(passNotify and passNotify.payload))

-- 发照失败：记录 grant_failed，仍清理会话，不发成功通知。
resetScenario()
FlightSchool.Start(1)
state.checkpointQueue = { { 'passed', {} } }
state.grantResult = false
state.grantDetail = 'db_error'
local grantFailStatus, grantFailDetail = FlightSchool.Sample(state.lastExamId)
check('sample_grant_failure_is_visible',
    grantFailStatus == 'failed' and grantFailDetail == 'grant_failed'
        and lastLogContains('grant_failed')
        and next(FlightSchool.Sessions) == nil
        and #state.deleted == 1,
    ('status=%s detail=%s log=%s'):format(
        tostring(grantFailStatus), tostring(grantFailDetail),
        tostring(lastLogContains('grant_failed'))))

-- 判定失败：原因透传、不发照、清理。
resetScenario()
FlightSchool.Start(1)
state.checkpointQueue = { { 'failed', 'timeout' } }
local timeoutStatus, timeoutDetail = FlightSchool.Sample(state.lastExamId)
local timeoutFinished = lastEvent('flight_school:client:finished')
check('sample_failed_reason_is_propagated',
    timeoutStatus == 'failed' and timeoutDetail == 'timeout'
        and #state.grants == 0
        and next(FlightSchool.Sessions) == nil
        and timeoutFinished ~= nil and timeoutFinished.payload.reason == 'timeout',
    ('status=%s detail=%s grants=%s'):format(
        tostring(timeoutStatus), tostring(timeoutDetail), tostring(#state.grants)))

-- identity 会话丢失：清理并通知。
resetScenario()
FlightSchool.Start(1)
state.checkpointDefault = { nil, 'not_found' }
local lostSessionStatus, lostSessionDetail = FlightSchool.Sample(state.lastExamId)
check('sample_cleans_up_when_identity_session_lost',
    lostSessionStatus == 'failed' and lostSessionDetail == 'session_lost'
        and next(FlightSchool.Sessions) == nil and #state.deleted == 1,
    ('status=%s detail=%s'):format(
        tostring(lostSessionStatus), tostring(lostSessionDetail)))

-- Sweep 每秒采样所有会话（复制 id，Sample 中途删会话不炸）。
resetScenario()
state.licenseStatus[3] = 'unclaimed'
FlightSchool.Start(1)
FlightSchool.Start(3)
state.checkpointDefault = { 'active', nil }
FlightSchool.Sweep()
check('sweep_samples_every_session',
    #state.checkpoints == 2 and #state.examStarts == 2,
    ('checkpoints=%s starts=%s'):format(
        tostring(#state.checkpoints), tostring(#state.examStarts)))

-- ==============================================================
-- 6. 取消 / 命令 / 资源停止 / 断线清理
-- ==============================================================

resetScenario()
FlightSchool.Start(1)
local cancelOk, cancelDetail = FlightSchool.Cancel(1)
local cancelFinished = lastEvent('flight_school:client:finished')
check('cancel_aborts_and_cleans',
    cancelOk == true and cancelDetail == 'player_abort'
        and #state.aborts == 1 and state.aborts[1].reason == 'player_abort'
        and next(FlightSchool.Sessions) == nil and #state.deleted == 1
        and cancelFinished ~= nil and cancelFinished.payload.result == 'aborted',
    ('ok=%s detail=%s aborts=%s'):format(
        tostring(cancelOk), tostring(cancelDetail), tostring(#state.aborts)))

local cancelAgainOk, cancelAgainDetail = FlightSchool.Cancel(1)
check('cancel_without_session_is_reported',
    cancelAgainOk == false and cancelAgainDetail == 'no_session',
    ('ok=%s detail=%s'):format(
        tostring(cancelAgainOk), tostring(cancelAgainDetail)))

-- /flighttest 命令：开始 + cancel 两条路径。
resetScenario()
local command = state.commands.flighttest
command(1, {})
local commandStarted = next(FlightSchool.Sessions) ~= nil
command(1, { 'cancel' })
check('flighttest_command_start_and_cancel',
    type(command) == 'function' and commandStarted
        and next(FlightSchool.Sessions) == nil
        and #state.examStarts == 1,
    ('handler=%s started=%s starts=%s'):format(
        tostring(type(command)), tostring(commandStarted), tostring(#state.examStarts)))

-- 运维开关：flight_school_enabled=0 时不报名、不收费。
resetScenario()
state.convars.flight_school_enabled = '0'
command(1, {})
check('flighttest_command_respects_kill_switch',
    next(FlightSchool.Sessions) == nil and #state.examStarts == 0
        and #state.money == 0,
    ('sessions=%s starts=%s money=%s'):format(
        tostring(next(FlightSchool.Sessions) ~= nil), tostring(#state.examStarts),
        tostring(#state.money)))

-- 资源停止：只处理自己的资源；中止 + 删车 + 还原桶。
resetScenario()
FlightSchool.Start(1)
handlers['onResourceStop']('some-other-resource')
local survivedOtherStop = next(FlightSchool.Sessions) ~= nil
handlers['onResourceStop']('custom-flight-school')
local stopBucket
for index = #state.playerBuckets, 1, -1 do
    if state.playerBuckets[index].source == 1 then
        stopBucket = state.playerBuckets[index]
        break
    end
end
check('resource_stop_cleans_every_session',
    survivedOtherStop
        and next(FlightSchool.Sessions) == nil
        and #state.aborts == 1 and state.aborts[1].reason == 'resource_stop'
        and #state.deleted == 1 and stopBucket ~= nil and stopBucket.bucket == 0,
    ('survived=%s aborts=%s deleted=%s bucket=%s'):format(
        tostring(survivedOtherStop), tostring(#state.aborts),
        tostring(#state.deleted), tostring(stopBucket and stopBucket.bucket)))

-- 玩家断线：清会话/删车，不对已断线的 source 还原路由桶。
resetScenario()
FlightSchool.Start(1)
state.connected[1] = nil
source = 1
handlers['playerDropped']()
source = nil
local droppedBucketCalls = 0
for _, entry in ipairs(state.playerBuckets) do
    if entry.source == 1 and entry.bucket == 0 then
        droppedBucketCalls = droppedBucketCalls + 1
    end
end
check('player_dropped_cleans_without_bucket_call',
    next(FlightSchool.Sessions) == nil and #state.deleted == 1
        and droppedBucketCalls == 0,
    ('sessions=%s deleted=%s reset=%s'):format(
        tostring(next(FlightSchool.Sessions) ~= nil), tostring(#state.deleted),
        tostring(droppedBucketCalls)))

-- 服务端不注册 net event：没有客户端 -> 服务端入口。
check('server_registers_no_net_events',
    #state.netEvents == 0,
    table.concat(state.netEvents, ','))

-- ==============================================================
-- 输出
-- ==============================================================

local failures = 0
local encoded = {}
for _, row in ipairs(results) do
    if not row.ok then failures = failures + 1 end
    encoded[#encoded + 1] = ('{"name":%q,"ok":%s,"detail":%q}'):format(
        row.name, row.ok and 'true' or 'false', row.detail)
end
io.write(('{"ok":%s,"failed":%d,"results":[%s]}\n'):format(
    failures == 0 and 'true' or 'false', failures, table.concat(encoded, ',')))
os.exit(failures == 0 and 0 or 1)
