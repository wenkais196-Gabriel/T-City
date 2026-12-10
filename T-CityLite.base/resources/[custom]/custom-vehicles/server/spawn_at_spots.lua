-- spawn_at_spots.lua — 固定生成点选空位 + 服务端复验的可复用载具生成模块（服务端）
--
-- 为什么收在 custom-vehicles：
--   任务车 / 租车 / 班次车都需要同一套语义：固定车位、占用检测、实体同步等待、
--   发钥匙、失败可诊断。各业务自己写一套的下场是每处都复现「车生成在墙里」「服务端看不见」
--   「失败后留孤儿车」。
--
-- 真机教训（2026-12-06 出租车班次，entity_missing）：
--   客户端 CreateVehicle(..., isNetwork=true) 之后 NetworkGetNetworkIdFromEntity 已经有非零
--   netId，但服务端 NetworkGetEntityFromNetworkId 仍返回 0。此时只认 netId、只等 2.4 s
--   就判 entity_missing 会假失败，而车已经出现在世界里。正确的就绪判据是三条信号的并集：
--     1) NetworkGetEntityFromNetworkId(netId) 非 0 且 DoesEntityExist；
--     2) GetAllVehicles() 里按车牌命中（GetVehicleNumberPlateText 去尾空格后比较）；
--     3) 命中的实体 DoesEntityExist。
--   客户端必须在生成后调用 SetNetworkIdCanMigrate(netId, true)（见 client/spawn_at_spots.lua）：
--   不允许迁移的网络对象在创建者离开 scope 后无法交给服务端，服务端会一直解析不到。
--
-- 跨资源接口（**不注册新的 net event**，请求/回报事件由调用方传进来，复用调用方已有事件）：
--   服务端 exports['custom-vehicles']:SpawnAtSpots(model, spots, opts, cb)
--     opts.source         number   生成载具的玩家 source（必填）
--     opts.citizenid      string|nil 默认按 source 查 qb-core
--     opts.plate          string|nil 不传则按 opts.platePrefix 生成
--     opts.requestEvent   string   调用方已有的服务端→客户端事件（必填）
--     opts.phase          string   塞进请求 payload 的 phase（默认 spawn_at_spots）
--     opts.cleanupPhase   string   清理请求的 phase（默认 <phase>_cleanup）
--     opts.requestExtra   table    额外字段（HUD 文案等），不会覆盖标准字段
--     opts.radius         number   占用检测半径（默认 3.5 m）
--     opts.verifyRadius   number   复验时实体必须落在所选车位多少米内（默认 8.0 m）
--     opts.timeoutMs      number   等客户端回报的窗口（下限 15 s）
--     opts.verifyTimeoutMs number  回报后等实体可见的窗口（默认/下限 15 s）
--     opts.pollMs         number   复验轮询间隔（默认 500 ms）
--     cb(ok, plate|reason, netId, info)
--       info = { entity, netId, plate, spotIndex, spot, keyOk, via, requestId }
--   客户端 exports['custom-vehicles']:SpawnAtSpots(request, resultEvent)
--   resultEvent 的参数固定为 (requestId, ok, netId, reason)。
--   服务端 exports['custom-vehicles']:HandleSpawnResult(source, citizenid, requestId, ok, netId, reason)
--   服务端 exports['custom-vehicles']:DeleteVehicleByPlate(plate)
--
-- 结构化失败原因：no_cab_spawns / all_spots_busy / model_load_failed / create_failed /
--   netid_not_ready / client_timeout / net_sync_timeout / entity_type / model_mismatch /
--   off_bay / owner_mismatch。调用方负责文案。

local SPAWN_DEFAULTS = {
    radius = 3.5,
    verifyRadius = 8.0,
    pollMs = 500,
    verifyTimeoutMs = 15000,
    clientTimeoutMs = 20000,
    minWindowMs = 15000,
    platePrefix = 'CV',
}

--- [key] = request；key 优先用 citizenid（重连换 source 也不叠加）
local PendingSpawns = {}
--- [key] = 上一次的车牌：重复报到时先按车牌收掉上一辆，不叠加。
local LastPlate = {}
local RequestSeq = 0
local PlateSeq = 0

--- 车牌归一化：原生 GetVehicleNumberPlateText 可能带尾空格（甚至前后空格）。
--- 反向用例：删掉这里的去空格后，带尾空格的车牌必须匹配失败。
---@param text string|nil
---@return string|nil
local function normalizePlate(text)
    if type(text) ~= 'string' then return nil end
    local trimmed = text:match('^%s*(.-)%s*$')
    if not trimmed or trimmed == '' then return nil end
    return trimmed:upper()
end

-- [vehicle-spawn-spot] begin
-- 纯函数块：探针真跑（fixtures/vehicle_spawn_spot_probe.lua），不复制实现。

local SPAWN_SPOT_RADIUS_M = 3.5

--- 两点距离（不依赖 vector3；服务端 GetEntityCoords 返回 vector3）。
---@param a table|vector3
---@param b table|vector3
---@return number
local function spawnPointDistance(a, b)
    local kindA, kindB = type(a), type(b)
    if (kindA ~= 'table' and kindA ~= 'vector3')
        or (kindB ~= 'table' and kindB ~= 'vector3') then
        return math.huge
    end
    local dx = (tonumber(a.x) or 0) - (tonumber(b.x) or 0)
    local dy = (tonumber(a.y) or 0) - (tonumber(b.y) or 0)
    local dz = (tonumber(a.z) or 0) - (tonumber(b.z) or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

--- 生成点是否被**服务端可见**的载具占用。
--- 只信 GetAllVehicles + GetEntityCoords：客户端视野外的车服务端本来就看不到，
--- 用一个看不见的信号判占用会让「车位明明空着却发不出车」。
---@param spot table { x, y, z }
---@param radius number|nil
---@return boolean
--- 车位是否被占。
--- 2026-12-07 真机：总站只有一个实测车位，上一班没被收走的班次车（车牌前缀 BUS/TX）
--- 会把车位一直占着，发车永远 all_spots_busy。`ignorePrefix` 让调用方把这些
--- 「自己人的遗留车」排除在占用判定之外（真正的清理由调用方做）。
---@param spot table
---@param radius number|nil
---@param ignorePrefix string|nil
---@return boolean
local function isSpotBusy(spot, radius, ignorePrefix)
    local limit = tonumber(radius) or SPAWN_SPOT_RADIUS_M
    local vehicles = GetAllVehicles and GetAllVehicles() or {}
    local prefix = type(ignorePrefix) == 'string' and ignorePrefix ~= '' and ignorePrefix or nil
    for _, vehicle in pairs(vehicles) do
        local skip = false
        if prefix then
            local okPlate, plate = pcall(GetVehicleNumberPlateText, vehicle)
            if okPlate and type(plate) == 'string'
                and plate:gsub('%s+$', ''):sub(1, #prefix) == prefix then
                skip = true
            end
        end
        if not skip then
            local okCoords, coords = pcall(GetEntityCoords, vehicle)
            if okCoords and coords and spawnPointDistance(coords, spot) < limit then
                return true
            end
        end
    end
    return false
end

--- 按顺序挑第一个空位。
---@param spots table|nil { { x, y, z, h }, ... }
---@param radius number|nil
---@return number|nil index 有效车位列表里的序号（从 1 开始）
---@return table|string spotOrReason 选中车位 / 'no_cab_spawns' / 'all_spots_busy'
local function pickFreeSpot(spots, radius, ignorePrefix)
    local bays = {}
    for _, spot in ipairs(type(spots) == 'table' and spots or {}) do
        if type(spot) == 'table' then
            local x, y, z = tonumber(spot.x), tonumber(spot.y), tonumber(spot.z)
            if x and y and z then
                bays[#bays + 1] = { x = x, y = y, z = z, h = tonumber(spot.h) or 0.0 }
            end
        end
    end
    if #bays == 0 then return nil, 'no_cab_spawns' end
    for index, bay in ipairs(bays) do
        if not isSpotBusy(bay, radius, ignorePrefix) then return index, bay end
    end
    return nil, 'all_spots_busy'
end
-- [vehicle-spawn-spot] end

--- 按车牌找服务端可见载具并删除。生成车牌是系统唯一分配的，按牌删是安全的。
---@param plate string|nil
---@return number deleted
local function deleteVehiclesByPlate(plate)
    local wanted = normalizePlate(plate)
    if not wanted then return 0 end
    local deleted = 0
    local vehicles = GetAllVehicles and GetAllVehicles() or {}
    for _, vehicle in pairs(vehicles) do
        local okText, text = pcall(GetVehicleNumberPlateText, vehicle)
        if okText and normalizePlate(text) == wanted then
            pcall(DeleteEntity, vehicle)
            deleted = deleted + 1
        end
    end
    return deleted
end

--- 实体是否存在（BOOL native 可能返回 1/0）。
---@param entity number|nil
---@return boolean
local function entityUsable(entity)
    if type(entity) ~= 'number' or entity == 0 then return false end
    local okExists, exists = pcall(DoesEntityExist, entity)
    return okExists and (exists == true or exists == 1)
end

--- netId → 实体；解析不到返回 0。
---@param netId number|nil
---@return number entity
local function resolveByNetId(netId)
    local id = tonumber(netId)
    if not id or id <= 0 then return 0 end
    local ok, entity = pcall(NetworkGetEntityFromNetworkId, id)
    if ok and entityUsable(entity) then return entity end
    return 0
end

--- 车牌 → 实体；去尾空格后比较。netId 解析失败时的兜底。
---@param plate string|nil
---@return number entity
local function resolveByPlate(plate)
    local wanted = normalizePlate(plate)
    if not wanted then return 0 end
    local vehicles = GetAllVehicles and GetAllVehicles() or {}
    for _, vehicle in pairs(vehicles) do
        local okText, text = pcall(GetVehicleNumberPlateText, vehicle)
        if okText and normalizePlate(text) == wanted and entityUsable(vehicle) then
            return vehicle
        end
    end
    return 0
end

--- 模型哈希：服务端优先 GetHashKey，退回 joaat；都不可用时不阻断复验。
---@param modelName string
---@return number|nil
local function modelHash(modelName)
    local okHash, hash = pcall(GetHashKey, modelName)
    if okHash and type(hash) == 'number' then return hash end
    local okJoaat, value = pcall(joaat, modelName)
    if okJoaat and type(value) == 'number' then return value end
    return nil
end

--- 复验一个候选实体。只有位置/归属/模型都过才算成功。
---@param request table
---@param entity number
---@return boolean ok
---@return string|nil reason
local function verifyCandidate(request, entity)
    local okType, entityType = pcall(GetEntityType, entity)
    if not (okType and type(entityType) == 'number' and entityType == 2) then
        return false, 'entity_type'
    end
    local expected = modelHash(request.model)
    if expected then
        local okModel, entityModel = pcall(GetEntityModel, entity)
        if not okModel or entityModel ~= expected then return false, 'model_mismatch' end
    end
    local okCoords, coords = pcall(GetEntityCoords, entity)
    if not okCoords or not coords then return false, 'entity_missing' end
    if spawnPointDistance(coords, request.spot) > request.verifyRadius then
        return false, 'off_bay'
    end
    if request.source and request.source > 0 then
        local okOwner, owner = pcall(NetworkGetEntityOwner, entity)
        if okOwner and type(owner) == 'number' and owner ~= 0 and owner ~= request.source then
            return false, 'owner_mismatch'
        end
    end
    return true, nil
end

--- 发钥匙：custom-vehicles 自己的 KeyManager（下线自动释放的临时钥匙）。
---@param plate string
---@param citizenid string|nil
---@return boolean
local function giveTempKeys(plate, citizenid)
    if type(citizenid) ~= 'string' or citizenid == '' then return false end
    -- 必须走 export：`GiveTempKeys` 内部除了写服务端 KeyManager，还会给玩家推
    -- `custom-vehicles:client:keysUpdated`；直接调 KeyManager.GiveTempKeys 只写服务端，
    -- 客户端 keyCache 仍是 false → 上车被 SetVehicleDoorsLocked(veh,2) 反锁（真机 2026-12-06）。
    local ok, granted = pcall(function()
        return exports['custom-vehicles']:GiveTempKeys(plate, citizenid)
    end)
    if not ok then
        ok = pcall(function()
            if type(KeyManager) == 'table' and type(KeyManager.GiveTempKeys) == 'function' then
                return KeyManager.GiveTempKeys(plate, citizenid)
            end
            return nil
        end)
    end
    return ok and granted ~= nil and granted ~= false
end

--- 让客户端删掉它本地创建的那辆（服务端看不见时这是唯一的清理路径）。
--- 复用调用方的 requestEvent（不新增 net event），phase 用 <phase>_cleanup。
---@param request table
local function notifyClientCleanup(request)
    if not request.requestEvent or not request.source or request.source <= 0 then return end
    local extra = type(request.extra) == 'table' and request.extra or {}
    local payload = {
        visible = false,
        role = extra.role,
        mode = extra.mode,
        phase = request.cleanupPhase,
        request_id = request.requestId,
        plate = request.plate,
    }
    pcall(TriggerClientEvent, request.requestEvent, request.source, payload)
end

--- 失败收尾：先清服务端能看到的车，再让客户端清它本地那辆，最后回调业务。
---@param request table
---@param reason string
--- 前向声明：failPendingSpawn 在超时兜底时要用它（定义在本文件后面）。
local finishPendingSpawn

local function failPendingSpawn(request, reason)
    -- 2026-12-07 真机：bus 的上行回报走的是 `quest:server:nodeComplete` 这条既有通道，
    -- 有时整条回报根本到不了服务端（客户端日志显示已生成、服务端零痕迹）→ 20 s 后
    -- client_timeout，玩家看到的就是「车出来了但没钥匙、车门打不开」。
    -- 放弃之前先按车牌在服务端扫一遍：车其实已经在世界里，那就当成功收尾。
    if type(request.plate) == 'string' and request.plate ~= '' then
        local recovered = resolveByPlate(request.plate)
        -- 只认「停在预期车位附近」的那辆：否则远端有同牌车（或测试桩）会被误判成功。
        local nearEnough = false
        if recovered ~= 0 and type(request.spot) == 'table' then
            local okCoords, coords = pcall(GetEntityCoords, recovered)
            local limit = tonumber(request.verifyRadius) or SPAWN_DEFAULTS.verifyRadius or 8.0
            if okCoords and coords and spawnPointDistance(coords, request.spot) <= limit then
                nearEnough = true
            end
        end
        if nearEnough then
            print(('[vehicles] 发车回报丢失，按车牌兜底恢复 车牌=%s 原因=%s'):format(
                tostring(request.plate), tostring(reason)))
            finishPendingSpawn(request, recovered, 'plate_fallback')
            return
        end
    end
    local key = request.key
    if PendingSpawns[key] == request then PendingSpawns[key] = nil end
    request.done = true
    local deleted = deleteVehiclesByPlate(request.plate)
    notifyClientCleanup(request)
    print(('[vehicles] 发车失败 车牌=%s 原因=%s 服务端已删=%d'):format(
        tostring(request.plate), tostring(reason), deleted))
    if type(request.cb) == 'function' then
        local okCb, cbErr = pcall(request.cb, false, tostring(reason), 0, {
            requestId = request.requestId,
            plate = request.plate,
            deleted = deleted,
        })
        if not okCb then
            print(('[vehicles] 发车回调异常 车牌=%s 原因=%s 错误=%s'):format(
                tostring(request.plate), tostring(reason), tostring(cbErr)))
        end
    end
end

--- 成功收尾：补写车牌、发临时钥匙、回调业务（业务在回调里登记实体会话）。
---@param request table
---@param entity number
---@param via string
finishPendingSpawn = function(request, entity, via)
    local key = request.key
    if PendingSpawns[key] ~= request then return end
    PendingSpawns[key] = nil
    request.done = true

    local netId = 0
    local okNet, value = pcall(NetworkGetNetworkIdFromEntity, entity)
    if okNet and type(value) == 'number' then netId = value end
    if netId == 0 then netId = request.clientNetId or 0 end

    pcall(SetVehicleNumberPlateText, entity, request.plate)
    local keyOk = giveTempKeys(request.plate, request.citizenid)
    -- 2026-12-07 真机：钥匙在服务端拿到了（日志 钥匙=ok），但玩家车门还是锁着 ——
    -- export 的推送走 GetPlayers() 遍历，在这条路径上不一定命中该玩家。
    -- 这里再对**本次请求的 source** 单播一次，保证客户端 keyCache 立刻变成 hasKeys=true。
    if request.source and request.source > 0 then
        TriggerClientEvent('custom-vehicles:client:keysUpdated', request.source, {
            plate = request.plate,
            hasKeys = true,
            keyType = 'temp',
            isOwner = false,
        })
    end
    LastPlate[key] = request.plate
    print(('[vehicles] 发车成功 车牌=%s 车位=%d netId=%s 来源=%s 钥匙=%s'):format(
        request.plate, request.spotIndex or 0, tostring(netId), tostring(via),
        keyOk and 'ok' or 'none'))
    if type(request.cb) == 'function' then
        local okCb, cbErr = pcall(request.cb, true, request.plate, netId, {
            entity = entity,
            netId = netId,
            plate = request.plate,
            spotIndex = request.spotIndex,
            spot = request.spot,
            keyOk = keyOk,
            via = via,
            requestId = request.requestId,
        })
        if not okCb then
            print(('[vehicles] 发车回调异常 车牌=%s 来源=%s 错误=%s'):format(
                tostring(request.plate), tostring(via), tostring(cbErr)))
        end
    end
end

--- 非阻塞、可续的复验链：每轮打日志，超时才判死。
--- 判据取并集：netId 可解析 / 车牌命中 / 实体存在（三者任一给出可用实体）。
---@param request table
---@param attempt number 上一轮的轮次（从 0 开始）
local function verifySpawn(request, attempt)
    if PendingSpawns[request.key] ~= request or request.done then return end
    attempt = attempt + 1

    local byNetId = resolveByNetId(request.clientNetId)
    local byPlate = resolveByPlate(request.plate)
    print(('[vehicles] 发车等待 第 %d 轮 车牌=%s netId=%s netId解析=%s 车牌命中=%s'):format(
        attempt, tostring(request.plate), tostring(request.clientNetId or 0),
        byNetId ~= 0 and 'true' or 'false', byPlate ~= 0 and 'true' or 'false'))

    local candidates = {}
    if byNetId ~= 0 then candidates[#candidates + 1] = { entity = byNetId, via = 'netid' } end
    if byPlate ~= 0 and byPlate ~= byNetId then
        candidates[#candidates + 1] = { entity = byPlate, via = 'plate' }
    end
    for _, candidate in ipairs(candidates) do
        local ok, reason = verifyCandidate(request, candidate.entity)
        if ok then
            finishPendingSpawn(request, candidate.entity, candidate.via)
            return
        end
        request.lastReason = reason
    end

    if GetGameTimer() >= request.verifyDeadline then
        failPendingSpawn(request, request.lastReason or 'net_sync_timeout')
        return
    end
    if SetTimeout then
        SetTimeout(request.pollMs, function() verifySpawn(request, attempt) end)
    end
end

--- 客户端回报（调用方在自己的 net event handler 里转进来）。
---@param source number
---@param citizenid string|nil
---@param requestId string
---@param spawnOk boolean
---@param netId number|string|nil
---@param reason string|nil
---@return boolean handled
---@return string|nil code
local function handleSpawnResult(source, citizenid, requestId, spawnOk, netId, reason)
    local key = (type(citizenid) == 'string' and citizenid ~= '') and ('cid:' .. citizenid)
        or ('src:' .. tostring(source))
    local request = PendingSpawns[key]
    if type(request) ~= 'table' then return false, 'no_pending' end
    if type(requestId) ~= 'string' or request.requestId ~= requestId then
        return false, 'stale_request'
    end
    if request.reported then return false, 'duplicate_report' end
    request.reported = true
    request.clientNetId = tonumber(netId) or 0

    if spawnOk ~= true then
        local tag = tostring(reason or 'client_failed'):gsub('[^%w_]', '_'):sub(1, 32)
        if tag == '' then tag = 'client_failed' end
        failPendingSpawn(request, tag)
        return false, tag
    end

    request.verifyDeadline = GetGameTimer() + request.verifyTimeoutMs
    verifySpawn(request, 0)
    return true, nil
end

--- 查 citizenid（调用方不传时按 source）。
---@param source number
---@param citizenid string|nil
---@return string|nil
local function resolveCitizenid(source, citizenid)
    if type(citizenid) == 'string' and citizenid ~= '' then return citizenid end
    local ok, player = pcall(function() return exports['qb-core']:GetPlayer(source) end)
    if ok and player and type(player.PlayerData) == 'table' then
        local cid = player.PlayerData.citizenid
        if type(cid) == 'string' and cid ~= '' then return cid end
    end
    return nil
end

--- 生成请求入口。
---@param model string
---@param spots table
---@param opts table
---@param cb function|nil
---@return boolean sent
---@return string|nil reason
local function spawnAtSpots(model, spots, opts, cb)
    if type(model) ~= 'string' or model == '' then
        if type(cb) == 'function' then pcall(cb, false, 'bad_model', 0, {}) end
        return false, 'bad_model'
    end
    if type(spots) ~= 'table' then
        if type(cb) == 'function' then pcall(cb, false, 'no_cab_spawns', 0, {}) end
        return false, 'no_cab_spawns'
    end
    opts = type(opts) == 'table' and opts or {}
    local source = tonumber(opts.source)
    if not source or source <= 0 then
        if type(cb) == 'function' then pcall(cb, false, 'no_player', 0, {}) end
        return false, 'no_player'
    end
    if type(opts.requestEvent) ~= 'string' or opts.requestEvent == '' then
        if type(cb) == 'function' then pcall(cb, false, 'bad_request_event', 0, {}) end
        return false, 'bad_request_event'
    end
    local citizenid = resolveCitizenid(source, opts.citizenid)
    if not citizenid then
        if type(cb) == 'function' then pcall(cb, false, 'no_player', 0, {}) end
        return false, 'no_player'
    end
    local key = 'cid:' .. citizenid

    -- 幂等保护：同一玩家重复报到时，先收掉上一辆（按车牌），不叠加。
    local previous = PendingSpawns[key]
    if type(previous) == 'table' then
        PendingSpawns[key] = nil
        previous.done = true
        deleteVehiclesByPlate(previous.plate)
        notifyClientCleanup(previous)
        print(('[vehicles] 重复发车 先收上一辆 车牌=%s'):format(tostring(previous.plate)))
        if type(previous.cb) == 'function' then
            pcall(previous.cb, false, 'superseded', 0, {
                requestId = previous.requestId,
                plate = previous.plate,
            })
        end
    end

    local plate = normalizePlate(opts.plate)
    if not plate then
        PlateSeq = PlateSeq + 1
        plate = ('%s%05d'):format(
            tostring(opts.platePrefix or SPAWN_DEFAULTS.platePrefix), PlateSeq % 100000)
    end
    local oldPlate = LastPlate[key]
    if oldPlate and oldPlate ~= plate then
        local removed = deleteVehiclesByPlate(oldPlate)
        if removed > 0 then
            print(('[vehicles] 重复发车 清理旧车牌=%s 数量=%d'):format(oldPlate, removed))
        end
    end

    local radius = tonumber(opts.radius) or SPAWN_DEFAULTS.radius
    local spotIndex, spotOrReason = pickFreeSpot(spots, radius, opts.ignorePlatePrefix)
    if not spotIndex then
        if type(cb) == 'function' then pcall(cb, false, spotOrReason, 0, {}) end
        return false, spotOrReason
    end
    local spot = spotOrReason

    local phase = tostring(opts.phase or 'spawn_at_spots')
    RequestSeq = RequestSeq + 1
    local request = {
        key = key,
        source = source,
        citizenid = citizenid,
        plate = plate,
        model = model,
        spot = spot,
        spotIndex = spotIndex,
        requestId = ('spawn:%d:%d:%d'):format(os.time(), source, RequestSeq),
        requestEvent = opts.requestEvent,
        phase = phase,
        cleanupPhase = tostring(opts.cleanupPhase or (phase .. '_cleanup')),
        extra = type(opts.requestExtra) == 'table' and opts.requestExtra or {},
        pollMs = math.max(50, tonumber(opts.pollMs) or SPAWN_DEFAULTS.pollMs),
        verifyRadius = tonumber(opts.verifyRadius) or SPAWN_DEFAULTS.verifyRadius,
        verifyTimeoutMs = math.max(SPAWN_DEFAULTS.minWindowMs,
            tonumber(opts.verifyTimeoutMs) or SPAWN_DEFAULTS.verifyTimeoutMs),
        clientTimeoutMs = math.max(SPAWN_DEFAULTS.minWindowMs,
            tonumber(opts.timeoutMs) or SPAWN_DEFAULTS.clientTimeoutMs),
        cb = cb,
        reported = false,
        done = false,
    }
    PendingSpawns[key] = request
    LastPlate[key] = plate

    local payload = {}
    for field, value in pairs(request.extra) do payload[field] = value end
    payload.phase = phase
    payload.request_id = request.requestId
    payload.plate = plate
    payload.model = model
    payload.spot = { x = spot.x, y = spot.y, z = spot.z, h = spot.h }
    payload.spot_index = spotIndex
    -- 客户端的模型/网络登记预算比服务端的回报窗口少 2 s：让失败原因能先到服务端，
    -- 而不是两边同时到点、随机输给 client_timeout。
    payload.timeout_ms = math.max(5000, request.clientTimeoutMs - 2000)

    pcall(TriggerClientEvent, request.requestEvent, source, payload)
    print(('[vehicles] 发车请求 玩家=%d 车牌=%s 车位=%d 模型=%s 窗口=%dms'):format(
        source, plate, spotIndex, tostring(model), request.clientTimeoutMs))

    -- 2026-12-07 真机（公交）：不要把「开始找车」押在客户端回报上。
    -- 车是客户端造的，服务端 1–2 拍就能按车牌看到；原来只有回报到达才开复验链，
    -- bus 的上行回报在这条链上不落地 → 玩家要等满 20 s 才靠 timeout 兜底拿到钥匙，
    -- 感受就是「车早早出来了，车门要过很久才开」。这里请求一发出就起复验链，
    -- 回报到达只是提前命中，不是唯一路径（taxi 一直走的就是这条快路）。
    -- 仅调用方显式要求时启用（bus 的上行回报不落地，必须自带复验；
    -- taxi 走自己的回报通道且探针已按「回报驱动」钉死，不开）。
    print(('[vehicles] 发车请求已受理 车牌=%s eager=%s'):format(
        tostring(plate), tostring(opts.eagerVerify)))
    if SetTimeout and opts.eagerVerify then
        request.verifyDeadline = GetGameTimer() + request.verifyTimeoutMs
        -- 先给客户端回报 1.5 s 的优先权：回报到了走原路（更快、带 netId），
        -- 没到再从车牌自己找 —— 两步都不依赖对方。
        local firstPoll = math.max(tonumber(request.pollMs) or 0, 1500)
        SetTimeout(firstPoll, function() verifySpawn(request, 0) end)
    end

    if SetTimeout then
        SetTimeout(request.clientTimeoutMs, function()
            -- 已经回报过的请求只等实体可见，不能再按「客户端没回报」判死。
            if PendingSpawns[key] == request and not request.done and not request.reported then
                failPendingSpawn(request, 'client_timeout')
            end
        end)
    end
    return true, 'pending'
end

exports('SpawnAtSpots', function(model, spots, opts, cb)
    local ok, sent, reason = pcall(spawnAtSpots, model, spots, opts, cb)
    if not ok then
        print(('[vehicles] SpawnAtSpots 异常: %s'):format(tostring(sent)))
        if type(cb) == 'function' then pcall(cb, false, 'module_error', 0, {}) end
        return false, 'module_error'
    end
    return sent, reason
end)

exports('HandleSpawnResult', function(source, citizenid, requestId, spawnOk, netId, reason)
    local ok, handled, code = pcall(handleSpawnResult,
        tonumber(source), citizenid, requestId, spawnOk, netId, reason)
    if not ok then
        print(('[vehicles] HandleSpawnResult 异常: %s'):format(tostring(handled)))
        return false, 'module_error'
    end
    return handled, code
end)

exports('DeleteVehicleByPlate', function(plate)
    return deleteVehiclesByPlate(plate)
end)

print('[vehicles] 载具生成模块已加载 v1（spots + netId + 车牌并集复验）')
