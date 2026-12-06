-- server/bus_shift.lua — 公交班次基础设施（S5a / #554）
--
-- 一句话：报到后从总站车位发一辆公交，收押金、计时、按四结局回收。
-- 到站判定 / 准点率 / 账单是 S5b（#555），本文件不碰。
--
-- 与 server/taxi_trip.lua 的班次段**同口径**（押金 / 交班时限 / 四结局 / 双侧回收 /
-- 启动孤儿清扫），但只服务 bus 的三条多站路线，不复制出租车行程与 NPC 逻辑。
--
-- 通道（0 新 net event，且不新增 allowlist 条目）：
--   下行 quest:client:nodeValidator（既有 route stop 通道）
--     phase = spawn_bus          → 客户端在服务端选中的车位生成并回报 netId
--     phase = spawn_bus_cleanup  → 客户端清掉本地创建的那辆
--   上行 quest:server:nodeComplete（既有 route stop 通道）
--     nodeType = BUS_SPAWN_RESULT，clientData = { request_id, ok, net_id, reason }
--
-- 服务端仍是权威：选位 / 占用检测 / 实体复验 / 临时钥匙都在 custom-vehicles 的
-- SpawnAtSpots 模块里；本文件只负责班次状态、押金、时限与回收。
--
-- 四结局（与 taxi_shift.lua 文件头一致）：
--   | 结局                              | 押金 | 车         | 任务      |
--   | 正常交班（step_clock_out 完成）    | 全退 | 服务端回收 | completed |
--   | 主动放弃（abandon）                | 退半 | 服务端回收 | abandoned |
--   | 超时（max_minutes 到点仍未交班）   | 没收 | 服务端回收 | failed    |
--   | 掉线 / 资源重启                    | 全退 | 回收/清扫  | abandoned |
--
-- 钱只走 Player.Functions.RemoveMoney / AddMoney（现金），不直接改库、不新开表。

BusShift = BusShift or {}

local BUS_QUEST_IDS = {
    bus_v1_city = true,
    bus_v1_crosstown = true,
    bus_v1_full = true,
}

-- 三条路线共用一套班次实体登记（回收按 citizenid + 'bus_shift' 一次清空）。
local ENTITY_QUEST_ID = 'bus_shift'
local ENTITY_TYPE = 'shift_bus'
local REPORT_STEP = 'step_clock_in'

BusShift.Config = {
    model = 'bus',
    platePrefix = 'BUS',
    -- 模板顶层 deposit 优先；这里是模板缺失时的兜底。
    deposit = 150,
    -- 模板 conditions.max_minutes 优先；这里是模板缺失时的兜底。
    maxShiftMinutes = 30,
    -- 客户端回报窗口。与 taxi 同口径：模块内部还会把下限夹到 15 s。
    spawnTimeoutMs = 20000,
    verifyTimeoutMs = 15000,
    entityPollMs = 500,
    -- 实体必须落在选中的车位多少米内（服务端复验）。
    bayRadiusM = 8.0,
    -- 车位占用检测半径（服务端可见载具）。4 个车位间距 6 m。
    spotRadiusM = 3.5,
    -- pending 超过这个年龄视为客户端没回报的僵尸记录，清掉重发。
    stalePendingSec = 25,
}

--- citizenid:questId → 班次记录
local Shifts = {}
--- citizenid → 班次记录（同一玩家同时只允许一条公交班次）
local ByCitizen = {}
local ShiftSeq = 0
local TimeoutNotified = {}

-- ==============================================================
-- 小工具（名字带 busShift 前缀，避免与 taxi_trip.lua 的同名 local 撞重复实现预算）
-- ==============================================================

--- citizenid 只留后 4 位，日志可 grep 但不落全量 PII。
local function busShiftMask(citizenid)
    local text = tostring(citizenid or '')
    if #text <= 4 then return '**' .. text end
    return '**' .. text:sub(-4)
end

--- [bus] <事件> cid=**xxxx <fields>
local function busShiftLog(event, citizenid, fields)
    local parts = { '[bus]', tostring(event), 'cid=' .. busShiftMask(citizenid) }
    if type(fields) == 'string' and fields ~= '' then parts[#parts + 1] = fields end
    print(table.concat(parts, ' '))
end

local function busShiftNotify(source, text, kind)
    local src = tonumber(source)
    if not src or src <= 0 then return end
    TriggerClientEvent('QBCore:Notify', src, tostring(text), kind or 'primary')
end

local function busShiftKey(citizenid, questId)
    return tostring(citizenid) .. ':' .. tostring(questId)
end

local function busShiftGetPlayer(source, citizenid)
    if source then
        local ok, Player = pcall(function() return exports['qb-core']:GetPlayer(source) end)
        if ok and Player then return Player end
    end
    if citizenid then
        local ok, Player = pcall(function()
            return exports['qb-core']:GetPlayerByCitizenId(citizenid)
        end)
        if ok and Player then return Player end
    end
    return nil
end

--- 调 Player.Functions.*。本 build 的 Functions 是可调用表，所以只判 nil + pcall，
--- 不用 `type(x.Functions.Y) == 'function'`（那会把可调用表判成不存在）。
local function busShiftCallPlayer(Player, method, ...)
    if type(Player) ~= 'table' or Player.Functions == nil then return false, 'no_player' end
    local ok, result = pcall(Player.Functions[method], ...)
    if not ok then return false, tostring(result) end
    return result == true, result
end

-- ==============================================================
-- 模板读取（坐标 / 车位 / 押金 / 时限都只有模板这一份事实源）
-- ==============================================================

local function busShiftTemplate(questId)
    if type(QuestRegistry) ~= 'table' or type(QuestRegistry.GetTemplate) ~= 'function' then
        return nil
    end
    local template = QuestRegistry.GetTemplate(questId)
    return type(template) == 'table' and template or nil
end

--- 总站坐标只从模板读（step_clock_in.data.coords），不在服务端另抄一份。
local function busShiftDepot(questId)
    local template = busShiftTemplate(questId)
    for _, step in ipairs(template and template.steps or {}) do
        if type(step) == 'table' and step.id == REPORT_STEP
            and type(step.data) == 'table' and type(step.data.coords) == 'table' then
            local coords = step.data.coords
            local x, y, z = tonumber(coords.x), tonumber(coords.y), tonumber(coords.z)
            if x and y then return { x = x, y = y, z = z or 0.0 } end
        end
    end
    return nil
end

--- 固定车位表只从模板读（config/quests/quest_bus.lua 的 busSpawns）。
local function busShiftBays(questId)
    local template = busShiftTemplate(questId)
    local raw = template and template.busSpawns or nil
    local bays = {}
    for _, bay in ipairs(type(raw) == 'table' and raw or {}) do
        if type(bay) == 'table' then
            local x, y, z = tonumber(bay.x), tonumber(bay.y), tonumber(bay.z)
            if x and y and z then
                bays[#bays + 1] = { x = x, y = y, z = z, h = tonumber(bay.h) or 0.0 }
            end
        end
    end
    return bays
end

local function busShiftDepositAmount(questId)
    local template = busShiftTemplate(questId)
    local configured = tonumber(template and template.deposit)
    if configured and configured > 0 then return math.floor(configured) end
    return math.max(0, math.floor(tonumber(BusShift.Config.deposit) or 0))
end

local function busShiftMaxMinutes(questId)
    local template = busShiftTemplate(questId)
    local configured = template and template.conditions
        and tonumber(template.conditions.max_minutes)
    if configured and configured > 0 then return configured end
    return BusShift.Config.maxShiftMinutes
end

-- ==============================================================
-- 押金（与 taxi_trip.lua 同口径：held → settled 只发生一次）
-- ==============================================================

local function busShiftTakeDeposit(citizenid, amount)
    local value = math.max(0, math.floor(tonumber(amount) or 0))
    if value <= 0 then return true, 0, nil end
    local Player = busShiftGetPlayer(nil, citizenid)
    if not Player or type(Player.PlayerData) ~= 'table' then
        return false, value, 'no_player'
    end
    local cash = tonumber(Player.PlayerData.money and Player.PlayerData.money.cash) or 0
    local shortfall = math.max(0, value - cash)
    if shortfall > 0 then
        busShiftLog('押金不足', citizenid, ('需要=$%.0f 现金=$%.0f 差额=$%.0f'):format(
            value, cash, shortfall))
        busShiftNotify(Player.PlayerData.source,
            ('现金不足：公交班次押金 $%.0f，还差 $%.0f'):format(value, shortfall), 'error')
        return false, shortfall, 'deposit_missing'
    end
    local ok = busShiftCallPlayer(Player, 'RemoveMoney', 'cash', value, 'bus-deposit')
    if ok ~= true then
        local cashNow = tonumber(Player.PlayerData.money and Player.PlayerData.money.cash) or 0
        local missing = math.max(1, value - cashNow)
        busShiftLog('押金不足', citizenid, ('需要=$%.0f 现金=$%.0f 差额=$%.0f（扣款被拒）'):format(
            value, cashNow, missing))
        busShiftNotify(Player.PlayerData.source,
            ('现金不足：公交班次押金 $%.0f，还差 $%.0f'):format(value, missing), 'error')
        return false, missing, 'deposit_missing'
    end
    busShiftLog('押金收取', citizenid, ('金额=$%.0f 现金余额=$%.0f'):format(
        value, tonumber(Player.PlayerData.money and Player.PlayerData.money.cash) or 0))
    return true, 0, nil
end

local function busShiftGiveDeposit(citizenid, amount, reason)
    local value = math.max(0, math.floor(tonumber(amount) or 0))
    if value <= 0 then return true end
    local Player = busShiftGetPlayer(nil, citizenid)
    local ok = Player ~= nil
        and busShiftCallPlayer(Player, 'AddMoney', 'cash', value, reason) == true
    if ok then
        busShiftLog('押金退回', citizenid, ('金额=$%.0f 原因=%s'):format(
            value, tostring(reason)))
        busShiftNotify(Player.PlayerData.source,
            ('公交班次押金已退：$%.0f'):format(value), 'success')
    else
        busShiftLog('押金退回失败', citizenid, ('金额=$%.0f 原因=%s（玩家不在线或入账被拒）'):format(
            value, tostring(reason)))
    end
    return ok
end

--- 按结局结算押金。幂等：depositState 不是 held 时直接返回，绝不重复扣/退。
local function busShiftSettleDeposit(citizenid, record, reason)
    if type(record) ~= 'table' or record.depositState ~= 'held' then return end
    local amount = math.max(0, math.floor(tonumber(record.deposit) or 0))
    record.depositState = 'settled'
    local refund = amount
    if reason == 'shift_timeout_forfeit' then
        -- 超时是违约：押金全额没收。
        refund = 0
    elseif reason == 'shift_abandoned' then
        -- 主动放弃不是违约：退一半。
        refund = math.floor(amount / 2)
    end
    if refund > 0 then
        record.depositRefunded = refund
        busShiftGiveDeposit(citizenid, refund,
            reason == 'shift_abandoned' and 'bus-deposit-abandon' or 'bus-deposit-refund')
    else
        record.depositForfeited = amount
        busShiftLog('押金没收', citizenid, ('金额=$%.0f 原因=%s'):format(
            amount, tostring(reason)))
        local Player = busShiftGetPlayer(nil, citizenid)
        busShiftNotify(Player and Player.PlayerData and Player.PlayerData.source,
            ('公交班次超时：押金 $%.0f 已没收'):format(amount), 'error')
    end
end

-- ==============================================================
-- 班次实体
-- ==============================================================

local function busShiftVehicleAlive(record)
    if type(record) ~= 'table' then return false end
    local entity = record.entity
    if type(entity) ~= 'number' then
        if type(record.netId) ~= 'number' then return false end
        entity = NetworkGetEntityFromNetworkId(record.netId)
    end
    return type(entity) == 'number' and entity ~= 0 and DoesEntityExist(entity) == true
end

local function busShiftSendCleanup(source, record)
    if not source or source <= 0 or type(record) ~= 'table' then return end
    -- 复用既有 route stop 下行通道；payload 故意不带 coords，
    -- 让 quest_logistics_client 的 validator 处理器直接 return。
    TriggerClientEvent('quest:client:nodeValidator', source, {
        phase = 'spawn_bus_cleanup',
        request_id = record.requestId,
        plate = record.plate,
    })
end

--- 发车失败：退押金 + 清记录 + 玩家可见 + 让任务失败（否则玩家停在无法推进的步骤里）。
local function busShiftFailSpawn(citizenid, record, reason)
    if type(record) ~= 'table' or Shifts[record.key] ~= record then return end
    local key = record.key
    Shifts[key] = nil
    if ByCitizen[citizenid] == record then ByCitizen[citizenid] = nil end
    busShiftSettleDeposit(citizenid, record, 'spawn_failed')

    local text
    if reason == 'all_spots_busy' then
        text = '公交总站的车位都占满了，请稍后再试'
    elseif reason == 'no_bus_spawns' then
        text = '公交总站没有可用车位，请联系管理员'
    elseif reason == 'off_bay' then
        text = '班次车辆没停到车位上，请稍后再试'
    else
        text = ('班次车辆没准备好（原因：%s），请稍后再试'):format(tostring(reason))
    end
    busShiftLog('发车失败', citizenid, ('原因=%s'):format(tostring(reason)))
    busShiftNotify(record.source, text, 'error')

    -- 报到步骤已经完成，没有车就永远推进不下去；直接失败掉，玩家可以重新接单。
    if record.source and type(QuestManager) == 'table'
        and type(QuestManager.FailQuest) == 'function' then
        pcall(QuestManager.FailQuest, record.source, record.questId, 'bus_spawn_failed')
    end
end

--- 收车：押金按结局结算 → 服务端删实体 → 客户端清本地引用（双侧回收）。
---@param citizenid string
---@param questId string
---@param reason string|nil shift_complete / shift_abandoned / shift_timeout_forfeit / player_dropped
---@return boolean ok
---@return string|nil reason
function BusShift.ReleaseShiftBus(citizenid, questId, reason)
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end
    if type(questId) ~= 'string' or questId == '' then return false, 'bad_quest' end
    local key = busShiftKey(citizenid, questId)
    local record = Shifts[key]
    if not record then return false, 'not_spawned' end
    Shifts[key] = nil
    if ByCitizen[citizenid] == record then ByCitizen[citizenid] = nil end
    local releaseReason = tostring(reason or 'shift_end')

    -- 押金先结算：退/没收都只发生一次（记录已从表里摘掉）。
    busShiftSettleDeposit(citizenid, record, releaseReason)

    local sourceKind = 'fallback'
    local recycled = false
    if record.registered == true and type(QuestEntityRegistry) == 'table'
        and type(QuestEntityRegistry.ForceRecycleAll) == 'function' then
        recycled = pcall(QuestEntityRegistry.ForceRecycleAll, citizenid, ENTITY_QUEST_ID)
        if recycled then sourceKind = 'registry' end
    end

    -- 注册表不可用 / 这辆车没登记成功（pending、Register 失败）时兜底直删。
    local entity = record.entity
    if type(entity) ~= 'number' and type(record.netId) == 'number' then
        entity = NetworkGetEntityFromNetworkId(record.netId)
    end
    local alive = type(entity) == 'number' and entity ~= 0 and DoesEntityExist(entity) == true
    if not recycled or alive then
        if alive then pcall(DeleteEntity, entity) end
        if type(record.plate) == 'string' and record.plate ~= '' then
            pcall(function() exports['custom-vehicles']:DeleteVehicleByPlate(record.plate) end)
        end
    end

    local Player = busShiftGetPlayer(nil, citizenid)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    busShiftSendCleanup(source, record)

    busShiftLog('回收', citizenid, ('原因=%s 车牌=%s netId=%s 来源=%s'):format(
        releaseReason, tostring(record.plate), tostring(record.netId or 0), sourceKind))
    return true, nil
end

-- ==============================================================
-- 发车
-- ==============================================================

--- 交班时限：一次性 SetTimeout；回调先核对「还是不是这一班」，旧定时器不会误杀新班次。
---@param citizenid string
---@param record table
function BusShift.ScheduleShiftDeadline(citizenid, record)
    if type(record) ~= 'table' then return end
    local minutes = busShiftMaxMinutes(record.questId)
    if minutes <= 0 or type(SetTimeout) ~= 'function' then return end
    record.shiftStartedAt = record.shiftStartedAt or os.time()
    local seconds = math.floor(minutes * 60)
    record.deadlineAt = record.shiftStartedAt + seconds
    local delayMs = math.max(0, record.deadlineAt - os.time()) * 1000
    SetTimeout(delayMs, function()
        if Shifts[record.key] ~= record then return end
        BusShift.HandleShiftTimeout(citizenid, record.questId)
    end)
end

--- 报到发车：调用 custom-vehicles 的可复用生成模块，在固定车位里挑第一个空的。
---@param citizenid string
---@param questId string
---@return boolean ok
---@return string|nil reason already_spawned / deposit_missing / no_player / no_depot / no_bus_spawns
---@return number|nil shortfall
function BusShift.SpawnShiftBus(citizenid, questId)
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'bad_citizenid' end
    if not BUS_QUEST_IDS[questId] then return false, 'bad_quest' end
    local key = busShiftKey(citizenid, questId)
    TimeoutNotified[key] = nil

    local existing = ByCitizen[citizenid]
    -- 僵尸/重建发车时押金已经收过：沿用到新记录，不能再扣一次、也不能吞掉。
    local carriedDeposit = 0
    if type(existing) == 'table' and existing.depositState == 'held' then
        carriedDeposit = math.max(0, math.floor(tonumber(existing.deposit) or 0))
    end
    if type(existing) == 'table' then
        local age = os.time() - (tonumber(existing.spawnedAt) or 0)
        local stale = existing.pending == true and age > BusShift.Config.stalePendingSec
        if not stale and (existing.pending == true or busShiftVehicleAlive(existing)) then
            busShiftLog('发车跳过', citizenid, ('原因=already_spawned 任务=%s 车牌=%s'):format(
                tostring(existing.questId), tostring(existing.plate)))
            return true, 'already_spawned'
        end
        busShiftLog('发车清理僵尸记录', citizenid, ('任务=%s 车牌=%s 年龄=%s'):format(
            tostring(existing.questId), tostring(existing.plate), tostring(age)))
        if type(existing.plate) == 'string' and existing.plate ~= '' then
            pcall(function() exports['custom-vehicles']:DeleteVehicleByPlate(existing.plate) end)
        end
        Shifts[existing.key] = nil
        ByCitizen[citizenid] = nil
    end

    --- 僵尸记录已经被摘掉；如果后面在发车前置检查就失败，押金必须原路退回。
    local function refundCarriedDeposit()
        if carriedDeposit > 0 and type(existing) == 'table' then
            busShiftSettleDeposit(citizenid, existing, 'spawn_failed')
        end
    end

    local Player = busShiftGetPlayer(nil, citizenid)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    if not source or source <= 0 then
        refundCarriedDeposit()
        return false, 'no_player'
    end
    local depot = busShiftDepot(questId)
    if not depot then
        refundCarriedDeposit()
        return false, 'no_depot'
    end
    local bays = busShiftBays(questId)
    if #bays == 0 then
        refundCarriedDeposit()
        return false, 'no_bus_spawns'
    end

    local deposit = busShiftDepositAmount(questId)
    if carriedDeposit > 0 then
        deposit = carriedDeposit
    else
        local paid, shortfall = busShiftTakeDeposit(citizenid, deposit)
        if not paid then return false, 'deposit_missing', shortfall end
    end

    ShiftSeq = ShiftSeq + 1
    local plate = ('%s%05d'):format(
        tostring(BusShift.Config.platePrefix or 'BUS'), ShiftSeq % 100000)
    local record = {
        key = key,
        citizenid = citizenid,
        questId = questId,
        source = source,
        plate = plate,
        spawnedAt = os.time(),
        pending = true,
        depot = depot,
        bays = bays,
        deposit = deposit,
        depositState = deposit > 0 and 'held' or 'none',
    }
    Shifts[key] = record
    ByCitizen[citizenid] = record
    BusShift.ScheduleShiftDeadline(citizenid, record)

    local function onSpawnResult(spawnOk, plateOrReason, netId, info)
        local current = Shifts[key]
        if current ~= record then
            -- 旧请求被 superseded / 玩家已经收车：车若已生成，按牌删掉，不留孤儿。
            if spawnOk == true then
                pcall(function() exports['custom-vehicles']:DeleteVehicleByPlate(plate) end)
            end
            return
        end
        if spawnOk ~= true then
            busShiftFailSpawn(citizenid, record, tostring(plateOrReason or 'spawn_failed'))
            return
        end

        record.pending = false
        record.netId = tonumber(netId) or 0
        record.entity = info and info.entity or nil
        record.bay = info and info.spotIndex or nil
        record.requestId = info and info.requestId or nil
        record.source = source
        record.registered = false
        if type(QuestEntityRegistry) == 'table'
            and type(QuestEntityRegistry.Register) == 'function' then
            record.registered = pcall(QuestEntityRegistry.Register, citizenid,
                ENTITY_QUEST_ID, ENTITY_TYPE, record.netId, {
                    model = BusShift.Config.model,
                    recyclePolicy = 'on_quest_end',
                }) == true
        end

        busShiftLog('发车', citizenid, ('车位=%s 车牌=%s 钥匙=%s'):format(
            tostring(record.bay or 0), tostring(record.plate),
            (info and info.keyOk) and 'ok' or 'none'))
    end

    local cfg = BusShift.Config
    local called, sent, sendReason = pcall(function()
        return exports['custom-vehicles']:SpawnAtSpots(cfg.model, bays, {
            source = source,
            citizenid = citizenid,
            plate = plate,
            -- 复用既有 route stop 下行通道（客户端 quest_bus_client.lua 消费）。
            requestEvent = 'quest:client:nodeValidator',
            phase = 'spawn_bus',
            requestExtra = {
                role = 'driver',
                mode = 'bus_shift',
                title = '公交 · 班次',
                detail = '正在准备班次车辆…',
                depot = { x = depot.x, y = depot.y, z = depot.z },
                bus_spawns = bays,
            },
            radius = cfg.spotRadiusM,
            verifyRadius = cfg.bayRadiusM,
            timeoutMs = cfg.spawnTimeoutMs,
            verifyTimeoutMs = cfg.verifyTimeoutMs,
            pollMs = cfg.entityPollMs,
        }, onSpawnResult)
    end)
    if not called then
        busShiftFailSpawn(citizenid, record, 'spawn_module_unavailable')
        return false, 'spawn_module_unavailable'
    end
    if sent == false then
        busShiftFailSpawn(citizenid, record, tostring(sendReason or 'spawn_failed'))
        return false, sendReason
    end
    return true, 'pending'
end

--- 客户端生成结果回报（由 main.lua 的 quest:server:nodeComplete 分支转进来）。
--- 鉴权：只按调用方 source 解析 citizenid；requestId 必须命中该玩家自己 pending 的请求；
--- 实体存在 / 载具类型 / bus 模型 / 所选车位 8 m 的复验全部在 custom-vehicles 模块里。
---@param source number
---@param data table { request_id, ok, net_id, reason }
---@return boolean handled
---@return string|nil code
function BusShift.HandleClientSpawnResult(source, data)
    local src = tonumber(source)
    data = type(data) == 'table' and data or {}
    local requestId = data.request_id
    if type(requestId) ~= 'string' or requestId == '' then return false, 'bad_request' end
    local Player = busShiftGetPlayer(src)
    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end
    local citizenid = Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'no_citizenid' end

    local ok, handled, code = pcall(function()
        return exports['custom-vehicles']:HandleSpawnResult(
            src, citizenid, requestId, data.ok == true, tonumber(data.net_id) or 0, data.reason)
    end)
    if not ok then
        busShiftLog('发车回报异常', citizenid, ('err=%s'):format(tostring(handled)))
        return false, 'spawn_module_unavailable'
    end
    return handled == true, code
end

-- ==============================================================
-- 交班时限（与 taxi_trip.lua 的 ScheduleShiftDeadline / HandleShiftTimeout 同口径）
-- ==============================================================

--- 到点仍未交班：押金没收 + 双侧回收 + 任务 failed。幂等。
--- 必须先 ReleaseShiftBus 再 FailQuest：反过来 onQuestFailed 会先按 shift_failed
--- 把押金退回去，超时没收就不成立。
---@param citizenid string
---@param questId string
---@return boolean handled true = 确实结束了一个在途班次
function BusShift.HandleShiftTimeout(citizenid, questId)
    if type(citizenid) ~= 'string' or citizenid == '' then return false end
    if type(questId) ~= 'string' or questId == '' then return false end
    local key = busShiftKey(citizenid, questId)
    local record = Shifts[key]
    local handled = type(record) == 'table'
    local firstNotice = not TimeoutNotified[key]
    if handled then
        if firstNotice then
            busShiftLog('班次超时', citizenid, ('任务=%s 车牌=%s'):format(
                tostring(questId), tostring(record.plate)))
        end
        TimeoutNotified[key] = true
        BusShift.ReleaseShiftBus(citizenid, questId, 'shift_timeout_forfeit')
    end
    local Player = busShiftGetPlayer(nil, citizenid)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    if firstNotice and source and source > 0 and type(QuestManager) == 'table'
        and type(QuestManager.FailQuest) == 'function' then
        TimeoutNotified[key] = true
        pcall(QuestManager.FailQuest, source, questId, 'shift_timeout')
    end
    return handled
end

-- ==============================================================
-- 重启兜底 / 启动孤儿清扫（与 taxi_trip.lua 同口径）
-- ==============================================================

--- 资源停止/重启：把内存里还挂着的押金全额退回。
---@return number refunded 处理的班次记录数
function BusShift.RefundAllShiftDeposits(reason)
    local tag = tostring(reason or 'resource_stop')
    local count = 0
    for _, record in pairs(Shifts) do
        if type(record) == 'table' then
            busShiftSettleDeposit(record.citizenid, record, tag)
            count = count + 1
        end
    end
    Shifts = {}
    ByCitizen = {}
    TimeoutNotified = {}
    return count
end

--- 启动孤儿清扫：上一轮重启后内存表已空，车却还在世界里。
--- 按车牌前缀（BUS）删一次；不轮询、不循环。
---@return number deleted
function BusShift.SweepOrphanBuses()
    local prefix = tostring(BusShift.Config.platePrefix or 'BUS'):upper()
    local vehicles = type(GetAllVehicles) == 'function' and GetAllVehicles() or {}
    local deleted = 0
    for _, vehicle in pairs(vehicles) do
        local okText, text = pcall(GetVehicleNumberPlateText, vehicle)
        local plate = (okText and type(text) == 'string')
            and text:match('^%s*(.-)%s*$') or ''
        if plate ~= '' and plate:upper():sub(1, #prefix) == prefix then
            pcall(DeleteEntity, vehicle)
            deleted = deleted + 1
        end
    end
    if deleted > 0 then
        print(('[bus] 孤儿清扫 车牌前缀=%s 删除=%d'):format(prefix, deleted))
    end
    return deleted
end

-- 测试/诊断用：清内存态（不碰钱、不写库）。
function BusShift.Reset()
    Shifts = {}
    ByCitizen = {}
    ShiftSeq = 0
    TimeoutNotified = {}
end

--- 读班次记录（只读；测试/诊断用，不暴露在网络面）。
---@param citizenid string
---@param questId string|nil
---@return table|nil
function BusShift.GetShiftBus(citizenid, questId)
    if type(citizenid) ~= 'string' then return nil end
    if type(questId) == 'string' and questId ~= '' then
        return Shifts[busShiftKey(citizenid, questId)]
    end
    return ByCitizen[citizenid]
end

-- ==============================================================
-- 接线（复用 quest_manager 已有的服务端事件，不新增 net event）
-- ==============================================================

-- 报到步骤完成 → 发车。事件名是通用的 onStepCompleted（quest_manager 每步都发）。
AddEventHandler('quest:server:onStepCompleted', function(citizenid, questId, stepId)
    if not BUS_QUEST_IDS[questId] or stepId ~= REPORT_STEP then return end
    local ok, reason = BusShift.SpawnShiftBus(citizenid, questId)
    if ok then return end
    local Player = busShiftGetPlayer(nil, citizenid)
    local source = Player and Player.PlayerData and Player.PlayerData.source
    if not source or source <= 0 then return end
    if reason == 'deposit_missing' then
        -- 押金不足不发车：玩家已收到带差额的提示；任务步骤已经推进到第一站，
        -- 不结束掉就会卡在不能推进的步骤里（软锁）。
        if type(QuestManager) == 'table'
            and type(QuestManager.FailQuest) == 'function' then
            pcall(QuestManager.FailQuest, source, questId, 'deposit_missing')
        end
    elseif reason == 'no_depot' or reason == 'no_bus_spawns' then
        -- 配置错误：没有记录可走 failShiftSpawn，这里补上玩家可见提示并结束任务。
        busShiftLog('发车失败', citizenid, ('原因=%s'):format(tostring(reason)))
        busShiftNotify(source, reason == 'no_bus_spawns'
            and '公交总站没有可用车位，请联系管理员'
            or '公交总站坐标缺失，请联系管理员', 'error')
        if type(QuestManager) == 'table'
            and type(QuestManager.FailQuest) == 'function' then
            pcall(QuestManager.FailQuest, source, questId, 'bus_spawn_failed')
        end
    end
end)

AddEventHandler('quest:server:onQuestCompleted', function(citizenid, questId)
    if not BUS_QUEST_IDS[questId] then return end
    BusShift.ReleaseShiftBus(citizenid, questId, 'shift_complete')
end)

AddEventHandler('quest:server:onQuestFailed', function(citizenid, questId, reason)
    if not BUS_QUEST_IDS[questId] then return end
    -- 超时失败必须走没收路径；其他失败（死亡等）不是违约，押金全额退。
    local releaseReason = reason == 'shift_timeout' and 'shift_timeout_forfeit' or 'shift_failed'
    BusShift.ReleaseShiftBus(citizenid, questId, releaseReason)
end)

-- AbandonQuest 不走 onQuestFailed；quest_manager 在写库成功后广播这条**服务端内部**
-- 事件（不是 net event）。手机 App 的放弃走 exports['custom-quest']:AbandonQuest，
-- 不经过 quest:server:abandon 的 net handler，所以必须挂在这里才不会漏。
AddEventHandler('quest:server:onQuestAbandoned', function(citizenid, questId)
    if not BUS_QUEST_IDS[questId] then return end
    BusShift.ReleaseShiftBus(citizenid, questId, 'shift_abandoned')
end)

-- qb-core 在删除玩家前广播 Player 对象；掉线不是玩家能控制的违约 → 押金全退。
AddEventHandler('QBCore:Server:PlayerDropped', function(Player)
    local citizenid = Player and Player.PlayerData and Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return end
    local record = ByCitizen[citizenid]
    if type(record) ~= 'table' then return end
    local questId = record.questId
    BusShift.ReleaseShiftBus(citizenid, questId, 'player_dropped')
    local source = tonumber(Player.PlayerData.source)
    if source and source > 0 and type(QuestManager) == 'table'
        and type(QuestManager.AbandonQuest) == 'function' then
        pcall(QuestManager.AbandonQuest, source, questId)
    end
end)

AddEventHandler('onResourceStart', function(resourceName)
    if type(GetCurrentResourceName) == 'function'
        and resourceName ~= GetCurrentResourceName() then
        return
    end
    -- 等世界里的网络实体同步完再扫；一次性 SetTimeout，不轮询。
    if type(SetTimeout) == 'function' then
        SetTimeout(3000, function() BusShift.SweepOrphanBuses() end)
    else
        BusShift.SweepOrphanBuses()
    end
end)

AddEventHandler('onResourceStop', function(resourceName)
    if type(GetCurrentResourceName) == 'function'
        and resourceName ~= GetCurrentResourceName() then
        return
    end
    BusShift.RefundAllShiftDeposits('resource_stop')
end)

print('[bus-shift] ✅ 公交班次基础设施已就绪（押金 / 30 分钟时限 / 四结局回收）')
