-- server/main.lua — S9b（#653）航校考试会话：收费、教练机、服务端采样、发照
--
-- 口径：
--   * 判定只信服务端采样。没有客户端 -> 服务端的 checkpoint/passed 事件；
--     客户端只收 started/hud/finished 画标记，永远不参与通过判定。
--   * 考试规则来自 core-identity/config/exam.lua（Config.Exam），本资源不复制。
--   * 收费走 Player.Functions.RemoveMoney；ExamStart/载具生成失败原路退回。
--   * 每场考试独立 routing bucket；断线/取消/资源停止都会删车、清桶、删会话。
--   * 审计/资质写入仍归 core-identity，本资源只调用 service_identity_*。

FlightSchool = FlightSchool or {}
FlightSchool.Sessions = FlightSchool.Sessions or {}
FlightSchool.SessionsBySource = FlightSchool.SessionsBySource or {}

local QBCore = exports['qb-core']:GetCoreObject()

local REASON_MESSAGES = {
    bad_source = 'Flight exam could not start',
    bad_citizenid = 'Flight exam could not start',
    player_not_found = 'Player not found',
    too_far = 'You must be at the LSIA flight school',
    held = 'You already hold a pilot license — collect or re-issue it at city hall',
    suspended = 'Your pilot license is suspended — contact the authorities',
    revoked = 'Your pilot license is revoked — contact the authorities',
    expired = 'Your pilot license has expired — contact the authorities',
    license_unavailable = 'License service is unavailable — try again later',
    insufficient_money = 'You need $1000 cash for the flight exam',
    exam_active = 'You already have an active flight exam',
    rate_limited = 'Please wait a moment before retrying',
    exam_capacity = 'The flight school is busy — try again later',
    already_qualified = 'You already hold a pilot license',
    qual_needs_reinstate = 'Your pilot license must be reinstated first',
    service_unavailable = 'Flight exam service is unavailable',
    identity_unavailable = 'Flight exam service is unavailable',
    vehicle_unavailable = 'Training aircraft unavailable — fee refunded',
    exam_start_failed = 'Flight exam could not start — fee refunded',
    session_lost = 'Flight exam session expired',
    exam_unavailable = 'Flight exam service is unavailable',
    timeout = 'Flight exam timed out — try again',
    teleport = 'Flight exam failed: teleporting is not allowed',
    landing_hard = 'Landing was too hard — try again',
    landing_fast = 'Landing was too fast — try again',
    vehicle_lost = 'You left the training aircraft — exam failed',
    disconnect = 'Flight exam failed: disconnected',
    grant_failed = 'Flight exam passed but the license could not be registered — contact staff',
}

local function reasonMessage(reason)
    reason = tostring(reason or 'unknown')
    return REASON_MESSAGES[reason] or ('Flight exam failed: %s'):format(reason)
end

local function schoolConfig()
    if type(Config) == 'table' and type(Config.FlightSchool) == 'table' then
        return Config.FlightSchool
    end
    return nil
end

local function examRules()
    if type(Config) == 'table' and type(Config.Exam) == 'table' then
        return Config.Exam
    end
    return nil
end

local function distance3d(a, b)
    local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function isConnected(source)
    if type(GetPlayerName) ~= 'function' then
        return true
    end
    return GetPlayerName(source) ~= nil
end

local function notify(source, message, kind)
    if type(source) ~= 'number' or source <= 0 or type(message) ~= 'string' then
        return
    end
    TriggerClientEvent('QBCore:Notify', source, message, kind or 'primary', 5000)
end

---删会话 + 删教练机 + 还原路由桶。`reset_bucket=false` 用于玩家已断线。
local function cleanupSession(session, resetBucket)
    if type(session) ~= 'table' then
        return
    end
    if FlightSchool.Sessions[session.exam_id] == session then
        FlightSchool.Sessions[session.exam_id] = nil
    end
    if FlightSchool.SessionsBySource[session.source] == session.exam_id then
        FlightSchool.SessionsBySource[session.source] = nil
    end
    if session.vehicle and session.vehicle ~= 0 and type(DeleteEntity) == 'function' then
        pcall(DeleteEntity, session.vehicle)
    end
    if resetBucket and type(SetPlayerRoutingBucket) == 'function' then
        pcall(SetPlayerRoutingBucket, session.source, 0)
    end
end

---通知客户端停止绘制，并清理服务端状态。
local function finishSession(session, result, reason)
    TriggerClientEvent('flight_school:client:finished', session.source, {
        result = result,
        reason = reason,
    })
    cleanupSession(session, true)
end

local function pilotLicenseStatus(source)
    local ok, status = pcall(function()
        return exports['custom-certificates']:GetLicenseStatus(source, 'pilot')
    end)
    if not ok then
        return nil
    end
    return status
end

---三个 identity 入口用字面量调用：服务契约扫描器能看见调用面。
local function examStart(source, citizenid)
    local ok, examId, detail = pcall(function()
        return exports['core-identity']:service_identity_ExamStart(source, citizenid)
    end)
    if not ok then
        return false, 'identity_unavailable'
    end
    return examId, detail
end

local function examCheckpoint(sessionId, x, y, z)
    local ok, status, detail = pcall(function()
        return exports['core-identity']:service_identity_ExamCheckpoint(sessionId, x, y, z)
    end)
    if not ok then
        return nil, 'identity_unavailable'
    end
    return status, detail
end

local function examAbort(sessionId, reason)
    local ok, aborted, detail = pcall(function()
        return exports['core-identity']:service_identity_ExamAbort(sessionId, reason)
    end)
    if not ok then
        return false, 'identity_unavailable'
    end
    return aborted, detail
end

local function spawnTrainingVehicle(school, bucket)
    local spawn = school.spawn
    if type(spawn) ~= 'table' then
        return nil
    end
    local heading = tonumber(spawn.heading) or 0.0
    local vehicle
    if type(CreateVehicleServerSetter) == 'function' then
        vehicle = CreateVehicleServerSetter(school.model, 'plane',
            spawn.x, spawn.y, spawn.z, heading)
    else
        vehicle = CreateVehicle(school.model,
            spawn.x, spawn.y, spawn.z, heading, true, true)
    end
    if not vehicle or vehicle == 0 then
        return nil
    end
    if type(SetEntityRoutingBucket) == 'function' then
        pcall(SetEntityRoutingBucket, vehicle, bucket)
    end
    return vehicle
end

---客户端只拿视觉数据：检查点/降落/半径/HUD 文案。
---不含 session token、citizenid、载具 net id 或任何判定参数。
local function buildStartedPayload(school, rules)
    local checkpoints = {}
    for index, point in ipairs(rules.checkpoints) do
        checkpoints[index] = { x = point.x, y = point.y, z = point.z }
    end
    local landing = rules.landing
    local hud = type(school.hud) == 'table' and school.hud or {}
    return {
        checkpoints = checkpoints,
        landing = { x = landing.x, y = landing.y, z = landing.z },
        checkpoint_radius = rules.checkpoint_radius,
        checkpoint_vertical_tolerance = rules.checkpoint_vertical_tolerance,
        landing_radius = rules.landing_radius,
        landing_vertical_tolerance = rules.landing_vertical_tolerance,
        hud = {
            title = hud.title or 'Pilot Flight Exam',
            checkpoint = hud.checkpoint or 'Checkpoint',
            landing = hud.landing or 'Land at Sandy Shores',
            hint = hud.hint or '',
            cancel = hud.cancel or '/flighttest cancel',
        },
    }
end

---只在有活跃会话时跑采样线程；最后一场结束就退出，避免空转轮询。
local function ensureSampler()
    if FlightSchool.SamplerRunning then
        return
    end
    FlightSchool.SamplerRunning = true
    CreateThread(function()
        while next(FlightSchool.Sessions) ~= nil do
            Wait(1000)
            FlightSchool.Sweep()
        end
        FlightSchool.SamplerRunning = false
        -- 线程退出与新会话之间没有 Wait；这里再确认一次，避免漏掉启动竞态。
        if next(FlightSchool.Sessions) ~= nil then
            ensureSampler()
        end
    end)
end

local function buildHudPayload(session, rules, detail)
    local nextIndex = tonumber(session.next_index) or 0
    if type(detail) == 'table' and tonumber(detail.checkpoint) then
        nextIndex = tonumber(detail.checkpoint)
    end
    session.next_index = nextIndex

    local total = #rules.checkpoints
    local remaining = rules.total_time_seconds - (os.time() - session.started_at)
    if remaining < 0 then
        remaining = 0
    end
    return {
        next_index = nextIndex,
        total = total,
        phase = nextIndex >= total and 'landing' or 'checkpoints',
        remaining_s = remaining,
    }
end

local function grantPilotLicense(session)
    local ref = ('exam:%s'):format(session.exam_id)
    local evidence = ('exam:%s:%s'):format(session.exam_id, session.citizenid:sub(-6))
    local ok, granted, detail = pcall(function()
        return exports['custom-certificates']:GrantLicense(
            session.source, 'pilot', 'exam:flight', ref, nil, evidence)
    end)
    if not ok then
        return false, 'export_error'
    end
    return granted == true, detail
end

local function handlePass(session)
    local granted, detail = grantPilotLicense(session)
    if granted then
        notify(session.source,
            'Flight exam passed — collect your pilot license at city hall ($150)', 'success')
        finishSession(session, 'passed', nil)
        return 'passed'
    end
    -- 只记录问题本身，不打印 citizenid / token。
    print(('[custom-flight-school] grant_failed exam_tail=%s reason=%s'):format(
        tostring(session.exam_id):sub(-4), tostring(detail)))
    notify(session.source, reasonMessage('grant_failed'), 'error')
    finishSession(session, 'failed', 'grant_failed')
    return 'failed', 'grant_failed'
end

---报名并开始考试。调用方 /flighttest 之外也可能复用（测试/未来 NPC 菜单）。
---@param source number
---@return boolean ok, string detail
function FlightSchool.Start(source)
    source = tonumber(source)
    if not source or source <= 0 then
        return false, 'bad_source'
    end

    local school = schoolConfig()
    local rules = examRules()
    if not school or not rules then
        return false, 'service_unavailable'
    end
    if FlightSchool.SessionsBySource[source] then
        return false, 'exam_active'
    end

    local player = QBCore.Functions.GetPlayer(source)
    if not player or type(player.PlayerData) ~= 'table' then
        return false, 'player_not_found'
    end
    local citizenid = player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then
        return false, 'bad_citizenid'
    end

    local ped = GetPlayerPed(source)
    if not ped or ped == 0 then
        return false, 'player_not_found'
    end
    if distance3d(GetEntityCoords(ped), school.coords) > (tonumber(school.radius) or 10.0) then
        return false, 'too_far'
    end

    -- 只有 unclaimed 走考试；held（补卡）与 suspended/revoked/expired（恢复）
    -- 都有各自的现成路径，不能在这里收费。
    local status = pilotLicenseStatus(source)
    if status ~= 'unclaimed' then
        return false, status or 'license_unavailable'
    end

    local fee = tonumber(school.fee) or 0
    if fee > 0 and not player.Functions.RemoveMoney('cash', fee, 'flight-school-exam') then
        return false, 'insufficient_money'
    end

    local examId, examDetail = examStart(source, citizenid)
    if not examId then
        if fee > 0 then
            player.Functions.AddMoney('cash', fee, 'flight-school-exam-refund')
        end
        return false, tostring(examDetail or 'exam_start_failed')
    end

    local bucket = math.floor(tonumber(school.bucket_base) or 10000) + source
    local vehicle = spawnTrainingVehicle(school, bucket)
    if not vehicle then
        examAbort(examId, 'aborted')
        if fee > 0 then
            player.Functions.AddMoney('cash', fee, 'flight-school-exam-refund')
        end
        return false, 'vehicle_unavailable'
    end

    local session = {
        exam_id = examId,
        citizenid = citizenid,
        source = source,
        vehicle = vehicle,
        bucket = bucket,
        started_at = os.time(),
        next_index = 0,
        entered_at = nil,
        boarding_notified = false,
    }
    FlightSchool.Sessions[examId] = session
    FlightSchool.SessionsBySource[source] = examId

    if type(SetPlayerRoutingBucket) == 'function' then
        pcall(SetPlayerRoutingBucket, source, bucket)
    end
    if type(SetPedIntoVehicle) == 'function' then
        pcall(SetPedIntoVehicle, ped, vehicle, -1)
    end

    TriggerClientEvent('flight_school:client:started', source,
        buildStartedPayload(school, rules))
    TriggerClientEvent('flight_school:client:hud', source,
        buildHudPayload(session, rules, nil))
    ensureSampler()
    return true, examId
end

---服务端一次采样。返回 'active'|'passed'|'failed' 或 nil。
---玩家必须仍然在线、仍在绑定教练机的驾驶位；坐标只取服务端 GetEntityCoords。
function FlightSchool.Sample(sessionId)
    local session = type(sessionId) == 'string' and FlightSchool.Sessions[sessionId] or nil
    if not session then
        return nil, 'not_found'
    end

    local rules = examRules()
    if not rules then
        notify(session.source, reasonMessage('exam_unavailable'), 'error')
        finishSession(session, 'failed', 'exam_unavailable')
        return 'failed', 'exam_unavailable'
    end

    if not isConnected(session.source) then
        finishSession(session, 'failed', 'disconnect')
        return 'failed', 'disconnect'
    end

    local ped = GetPlayerPed(session.source)
    if not ped or ped == 0 then
        examAbort(session.exam_id, 'vehicle_lost')
        notify(session.source, reasonMessage('vehicle_lost'), 'error')
        finishSession(session, 'failed', 'vehicle_lost')
        return 'failed', 'vehicle_lost'
    end

    local vehicle = type(GetVehiclePedIsIn) == 'function'
        and GetVehiclePedIsIn(ped, false) or 0
    -- 有些 server build 没有 GetVehiclePedIsIn（它是客户端 native）；用
    -- GetPedInVehicleSeat 反查绑定载具的驾驶位，不能因此把考生判成离机。
    if vehicle == 0 and type(GetPedInVehicleSeat) == 'function' then
        local seatPed = GetPedInVehicleSeat(session.vehicle, -1)
        if seatPed and seatPed ~= 0 and seatPed == ped then
            vehicle = session.vehicle
        end
    end
    if vehicle ~= session.vehicle then
        local school = schoolConfig()
        local grace = tonumber(school and school.boarding_grace_seconds) or 30
        if not session.entered_at and (os.time() - session.started_at) <= grace then
            if not session.boarding_notified then
                session.boarding_notified = true
                notify(session.source, 'Enter the training aircraft to begin', 'primary')
            end
            return 'active', 'boarding'
        end
        examAbort(session.exam_id, 'vehicle_lost')
        notify(session.source, reasonMessage('vehicle_lost'), 'error')
        finishSession(session, 'failed', 'vehicle_lost')
        return 'failed', 'vehicle_lost'
    end
    session.entered_at = session.entered_at or os.time()

    local coords = GetEntityCoords(ped)
    local status, detail = examCheckpoint(session.exam_id, coords.x, coords.y, coords.z)

    if status == 'active' then
        local hud = buildHudPayload(session, rules, detail)
        TriggerClientEvent('flight_school:client:hud', session.source, hud)
        return 'active', hud
    end
    if status == 'passed' then
        return handlePass(session)
    end
    if status == 'failed' then
        local reason = type(detail) == 'string' and detail or 'failed'
        notify(session.source, reasonMessage(reason), 'error')
        finishSession(session, 'failed', reason)
        return 'failed', reason
    end

    local reason = type(detail) == 'string' and detail or 'not_found'
    if reason == 'rate_limited' then
        return 'active', 'rate_limited'
    end
    if reason == 'not_found' then
        notify(session.source, reasonMessage('session_lost'), 'error')
        finishSession(session, 'failed', 'session_lost')
        return 'failed', 'session_lost'
    end
    notify(session.source, reasonMessage(reason), 'error')
    finishSession(session, 'failed', reason)
    return 'failed', reason
end

---玩家主动取消（/flighttest cancel）。清会话、删车、还原路由桶。
function FlightSchool.Cancel(source)
    source = tonumber(source)
    local sessionId = source and FlightSchool.SessionsBySource[source] or nil
    local session = sessionId and FlightSchool.Sessions[sessionId] or nil
    if not session then
        return false, 'no_session'
    end
    examAbort(session.exam_id, 'player_abort')
    notify(session.source, 'Flight exam cancelled', 'primary')
    finishSession(session, 'aborted', 'player_abort')
    return true, 'player_abort'
end

---每秒一次；先复制 id，Sample 内部会删会话。
function FlightSchool.Sweep()
    local ids = {}
    for sessionId in pairs(FlightSchool.Sessions) do
        ids[#ids + 1] = sessionId
    end
    for _, sessionId in ipairs(ids) do
        local ok, err = pcall(FlightSchool.Sample, sessionId)
        if not ok then
            print(('[custom-flight-school] sample_error exam_tail=%s error=%s'):format(
                tostring(sessionId):sub(-4), tostring(err)))
        end
    end
end

local function flightTestCommand(source, args)
    source = tonumber(source) or 0
    if source <= 0 then
        return
    end
    if type(args) == 'table' and tostring(args[1] or ''):lower() == 'cancel' then
        local cancelled, detail = FlightSchool.Cancel(source)
        if not cancelled and detail == 'no_session' then
            notify(source, 'No active flight exam', 'error')
        end
        return
    end
    local started, detail = FlightSchool.Start(source)
    if not started then
        notify(source, reasonMessage(detail), 'error')
    end
end

QBCore.Commands.Add('flighttest', 'Start or cancel the pilot flight exam', {}, false,
    function(source, args)
        -- 运维开关：默认开启；把 flight_school_enabled 设成 0/false 可临时关闭报名。
        local enabled = GetConvar('flight_school_enabled', '1')
        if enabled == '0' or tostring(enabled):lower() == 'false' then
            notify(tonumber(source) or 0, 'The flight school is closed', 'error')
            return
        end
        flightTestCommand(source, args)
    end, 'user')

AddEventHandler('playerDropped', function()
    local dropped = tonumber(source)
    if not dropped then
        return
    end
    local ids = {}
    for sessionId, session in pairs(FlightSchool.Sessions) do
        if session.source == dropped then
            ids[#ids + 1] = sessionId
        end
    end
    for _, sessionId in ipairs(ids) do
        local session = FlightSchool.Sessions[sessionId]
        if session then
            cleanupSession(session, false)
        end
    end
end)

AddEventHandler('onResourceStop', function(resourceName)
    if resourceName ~= GetCurrentResourceName() then
        return
    end
    local ids = {}
    for sessionId in pairs(FlightSchool.Sessions) do
        ids[#ids + 1] = sessionId
    end
    for _, sessionId in ipairs(ids) do
        local session = FlightSchool.Sessions[sessionId]
        if session then
            examAbort(sessionId, 'resource_stop')
            TriggerClientEvent('flight_school:client:finished', session.source, {
                result = 'aborted',
                reason = 'resource_stop',
            })
            cleanupSession(session, true)
        end
    end
end)
