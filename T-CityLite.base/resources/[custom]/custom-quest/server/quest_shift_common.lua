-- server/quest_shift_common.lua — 班次基础设施的共用段（押金 / 四结局 / 回收 / 孤儿清扫）
--
-- 为什么需要它：server/taxi_trip.lua（#533）与 server/bus_shift.lua（S5a / #554）的班次段
-- **同口径**（计划 18-bus-slice-s5.md §4：押金/时限/四结局不要复制第二份）。两边真正同构的
-- 只有「收/退/结算押金 + 回收日志 + 启动孤儿清扫」，其余（车位、生成、时限、事件接线）
-- 仍留在各自模块。这里只收公共段，不接管业务。
--
-- 每个调用方用一份 ctx 参数化差异（不要把资源名写死）：
--   ctx.job          'taxi' | 'bus'  → 日志前缀 [job] 与钱的原因串 job-deposit*
--   ctx.label        '出租车' | '公交班次' → 「…押金 $X」玩家文案
--   ctx.timeoutLabel '出租车班次' | '公交班次' → 超时没收文案
--
-- 钱只走 Player.Functions.RemoveMoney / AddMoney（现金）；金额日志统一 %.0f。
-- 不新增 net event、不新增表。

QuestShiftCommon = QuestShiftCommon or {}

-- ==============================================================
-- 小工具
-- ==============================================================

--- citizenid 只留后 4 位，日志可 grep 但不落全量 PII。
---@param citizenid string|nil
---@return string
local function maskCitizenid(citizenid)
    local text = tostring(citizenid or '')
    if #text <= 4 then return '**' .. text end
    return '**' .. text:sub(-4)
end

QuestShiftCommon.MaskCitizenid = maskCitizenid

--- [<job>] <事件> cid=**xxxx <fields>
---@param job string
---@param event string
---@param citizenid string|nil
---@param fields string|nil
function QuestShiftCommon.Log(job, event, citizenid, fields)
    local parts = { '[' .. tostring(job) .. ']', tostring(event), 'cid=' .. maskCitizenid(citizenid) }
    if type(fields) == 'string' and fields ~= '' then parts[#parts + 1] = fields end
    print(table.concat(parts, ' '))
end

--- 解析在线玩家：优先 source，其次 citizenid。两条路径都包 pcall（资源未起时返回 nil）。
---@param source number|nil
---@param citizenid string|nil
---@return table|nil
function QuestShiftCommon.GetPlayer(source, citizenid)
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
---@param Player table
---@param method string
---@return boolean ok
---@return any result
function QuestShiftCommon.CallPlayer(Player, method, ...)
    if type(Player) ~= 'table' or Player.Functions == nil then return false, 'no_player' end
    local ok, result = pcall(Player.Functions[method], ...)
    if not ok then return false, tostring(result) end
    return result == true, result
end

--- 玩家可见提示（source 无效时静默）。
---@param source number|nil
---@param text string
---@param kind string|nil
function QuestShiftCommon.Notify(source, text, kind)
    local src = tonumber(source)
    if not src or src <= 0 then return end
    TriggerClientEvent('QBCore:Notify', src, tostring(text), kind or 'primary')
end

-- ==============================================================
-- 押金（与两个班次模块同口径：held → settled 只发生一次）
-- ==============================================================

--- 已持有的押金：僵尸/重建发车时沿用金额，不重复扣。
---@param record table|nil
---@return number
function QuestShiftCommon.CarriedDeposit(record)
    if type(record) == 'table' and record.depositState == 'held' then
        return math.max(0, math.floor(tonumber(record.deposit) or 0))
    end
    return 0
end

--- 收押金（现金）。不足时不扣钱，给玩家可读的差额提示。
---@param ctx table { job, label }
---@param citizenid string
---@param amount number
---@return boolean ok
---@return number shortfall
---@return string|nil reason
function QuestShiftCommon.ChargeDeposit(ctx, citizenid, amount)
    local value = math.max(0, math.floor(tonumber(amount) or 0))
    if value <= 0 then return true, 0, nil end
    local Player = QuestShiftCommon.GetPlayer(nil, citizenid)
    if not Player or type(Player.PlayerData) ~= 'table' then
        return false, value, 'no_player'
    end
    local cash = tonumber(Player.PlayerData.money and Player.PlayerData.money.cash) or 0
    local shortfall = math.max(0, value - cash)
    if shortfall > 0 then
        QuestShiftCommon.Log(ctx.job, '押金不足', citizenid,
            ('需要=$%.0f 现金=$%.0f 差额=$%.0f'):format(value, cash, shortfall))
        QuestShiftCommon.Notify(Player.PlayerData.source,
            ('现金不足：%s押金 $%.0f，还差 $%.0f'):format(ctx.label, value, shortfall), 'error')
        return false, shortfall, 'deposit_missing'
    end
    local ok = QuestShiftCommon.CallPlayer(Player, 'RemoveMoney', 'cash', value,
        ctx.job .. '-deposit')
    if ok ~= true then
        -- 余额检查与扣款之间被并发花掉：按当前现金重新算差额，不静默失败。
        local cashNow = tonumber(Player.PlayerData.money and Player.PlayerData.money.cash) or 0
        local missing = math.max(1, value - cashNow)
        QuestShiftCommon.Log(ctx.job, '押金不足', citizenid,
            ('需要=$%.0f 现金=$%.0f 差额=$%.0f（扣款被拒）'):format(value, cashNow, missing))
        QuestShiftCommon.Notify(Player.PlayerData.source,
            ('现金不足：%s押金 $%.0f，还差 $%.0f'):format(ctx.label, value, missing), 'error')
        return false, missing, 'deposit_missing'
    end
    QuestShiftCommon.Log(ctx.job, '押金收取', citizenid,
        ('金额=$%.0f 现金余额=$%.0f'):format(
            value, tonumber(Player.PlayerData.money and Player.PlayerData.money.cash) or 0))
    return true, 0, nil
end

--- 退押金（现金）。玩家已离线时由 qb-core 的 Player 对象兜底（掉线事件里仍可调用）。
---@param ctx table { job, label }
---@param citizenid string
---@param amount number
---@param reason string
---@return boolean ok
function QuestShiftCommon.GiveDeposit(ctx, citizenid, amount, reason)
    local value = math.max(0, math.floor(tonumber(amount) or 0))
    if value <= 0 then return true end
    local Player = QuestShiftCommon.GetPlayer(nil, citizenid)
    local ok = Player ~= nil
        and QuestShiftCommon.CallPlayer(Player, 'AddMoney', 'cash', value, reason) == true
    if ok then
        QuestShiftCommon.Log(ctx.job, '押金退回', citizenid,
            ('金额=$%.0f 原因=%s'):format(value, tostring(reason)))
        QuestShiftCommon.Notify(Player.PlayerData and Player.PlayerData.source,
            ('%s押金已退：$%.0f'):format(ctx.label, value), 'success')
    else
        QuestShiftCommon.Log(ctx.job, '押金退回失败', citizenid,
            ('金额=$%.0f 原因=%s（玩家不在线或入账被拒）'):format(value, tostring(reason)))
    end
    return ok
end

--- 按结局结算押金。幂等：depositState 不是 held 时直接返回，绝不重复扣/退。
--- 四结局：shift_complete 全退 / shift_abandoned 退半 / shift_timeout_forfeit 没收 /
--- 掉线、重启、发车失败等非违约路径全退。
---@param ctx table { job, label, timeoutLabel }
---@param citizenid string
---@param record table
---@param reason string
function QuestShiftCommon.SettleDeposit(ctx, citizenid, record, reason)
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
        QuestShiftCommon.GiveDeposit(ctx, citizenid, refund,
            reason == 'shift_abandoned'
                and (ctx.job .. '-deposit-abandon')
                or (ctx.job .. '-deposit-refund'))
    else
        record.depositForfeited = amount
        QuestShiftCommon.Log(ctx.job, '押金没收', citizenid,
            ('金额=$%.0f 原因=%s'):format(amount, tostring(reason)))
        local Player = QuestShiftCommon.GetPlayer(nil, citizenid)
        QuestShiftCommon.Notify(Player and Player.PlayerData and Player.PlayerData.source,
            ('%s超时：押金 $%.0f 已没收'):format(ctx.timeoutLabel, amount), 'error')
    end
end

--- 资源停止/重启：把内存里还挂着的押金全额退回（记录表由调用方清空）。
---@param ctx table
---@param records table citizenid → record
---@param reason string|nil
---@return number count 处理的班次记录数
function QuestShiftCommon.RefundAllDeposits(ctx, records, reason)
    local tag = tostring(reason or 'resource_stop')
    local count = 0
    for mapKey, record in pairs(records or {}) do
        if type(record) == 'table' then
            -- bus 的记录表按 'citizenid:questId' 存，taxi 直接按 citizenid 存；
            -- 记录自己带 citizenid 时以它为准。
            local citizenid = type(record.citizenid) == 'string' and record.citizenid or mapKey
            QuestShiftCommon.SettleDeposit(ctx, citizenid, record, tag)
            count = count + 1
        end
    end
    return count
end

-- ==============================================================
-- 模板读取（坐标 / 车位只有模板这一份事实源）
-- ==============================================================

--- 从模板的 step.<id>.data.coords 读坐标；模板缺失或字段不全时返回 nil。
---@param template table|nil
---@param stepId string
---@return table|nil { x, y, z }
function QuestShiftCommon.StepCoords(template, stepId)
    local steps = type(template) == 'table' and template.steps or nil
    for _, step in ipairs(type(steps) == 'table' and steps or {}) do
        if type(step) == 'table' and step.id == stepId
            and type(step.data) == 'table' and type(step.data.coords) == 'table' then
            local coords = step.data.coords
            local x, y, z = tonumber(coords.x), tonumber(coords.y), tonumber(coords.z)
            if x and y then return { x = x, y = y, z = z or 0.0 } end
        end
    end
    return nil
end

--- 把模板里的固定车位表归一成 { x, y, z, h }；坏条目跳过。
---@param raw table|nil
---@return table[]
function QuestShiftCommon.ReadSpawnPoints(raw)
    local points = {}
    for _, point in ipairs(type(raw) == 'table' and raw or {}) do
        if type(point) == 'table' then
            local x, y, z = tonumber(point.x), tonumber(point.y), tonumber(point.z)
            if x and y and z then
                points[#points + 1] = { x = x, y = y, z = z, h = tonumber(point.h) or 0.0 }
            end
        end
    end
    return points
end

-- ==============================================================
-- 回收（实体 + 日志）
-- ==============================================================

--- 班次车还在不在（pending 用实体 handle；已发车用 netId 反查）。
---@param record table|nil
---@return boolean
function QuestShiftCommon.VehicleAlive(record)
    if type(record) ~= 'table' then return false end
    local entity = record.entity
    if type(entity) ~= 'number' then
        if type(record.netId) ~= 'number' then return false end
        entity = NetworkGetEntityFromNetworkId(record.netId)
    end
    return type(entity) == 'number' and entity ~= 0 and DoesEntityExist(entity) == true
end

--- 回收班次实体：优先 entity-registry；注册表不可用 / 这辆车没登记成功（pending、
--- Register 失败）时兜底直删，再按车牌扫一遍（客户端可能已经创建、服务端还没看到）。
---@param citizenid string
---@param entityQuestId string
---@param record table
---@return string sourceKind 'registry' | 'fallback'
function QuestShiftCommon.RecycleEntity(citizenid, entityQuestId, record)
    local sourceKind = 'fallback'
    if type(record) ~= 'table' then return sourceKind end
    local recycled = false
    if record.registered == true and type(QuestEntityRegistry) == 'table'
        and type(QuestEntityRegistry.ForceRecycleAll) == 'function' then
        recycled = pcall(QuestEntityRegistry.ForceRecycleAll, citizenid, entityQuestId)
        if recycled then sourceKind = 'registry' end
    end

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
    return sourceKind
end

--- [<job>] 回收 cid=… 原因=… 车牌=… netId=… 来源=registry|fallback
---@param ctx table { job }
---@param citizenid string
---@param reason string
---@param record table
---@param sourceKind string
function QuestShiftCommon.LogRecycle(ctx, citizenid, reason, record, sourceKind)
    QuestShiftCommon.Log(ctx.job, '回收', citizenid,
        ('原因=%s 车牌=%s netId=%s 来源=%s'):format(
            tostring(reason), tostring(record and record.plate),
            tostring(record and record.netId or 0), tostring(sourceKind)))
end

-- ==============================================================
-- 启动孤儿清扫（一次性，不轮询）
-- ==============================================================

--- 按车牌前缀删一遍上一轮重启留下的班次车。
---@param job string 日志前缀
---@param prefix string|nil 车牌前缀（默认由调用方传，空串直接返回）
---@return number deleted
function QuestShiftCommon.SweepOrphans(job, prefix)
    local tag = tostring(prefix or ''):upper()
    if tag == '' then return 0 end
    local vehicles = type(GetAllVehicles) == 'function' and GetAllVehicles() or {}
    local deleted = 0
    for _, vehicle in pairs(vehicles) do
        local okText, text = pcall(GetVehicleNumberPlateText, vehicle)
        local plate = (okText and type(text) == 'string')
            and text:match('^%s*(.-)%s*$') or ''
        if plate ~= '' and plate:upper():sub(1, #tag) == tag then
            pcall(DeleteEntity, vehicle)
            deleted = deleted + 1
        end
    end
    if deleted > 0 then
        print(('[%s] 孤儿清扫 车牌前缀=%s 删除=%d'):format(tostring(job), tag, deleted))
    end
    return deleted
end

print('[quest-shift-common] ✅ 班次押金 / 四结局 / 回收 / 孤儿清扫共用段已就绪')
