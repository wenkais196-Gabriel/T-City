-- server/quest_route_validators.lua — 多站路线的服务端校验（R1：garbage / bus 共用）
--
-- 消费方是 quest 的 `validator` 步骤：`step.data.validator_id = 'validate_route_stop'`，
-- 由 `nodeComplete`（客户端到达）与 `dashboardStampDelivery`（电子印章）两条腿共用
-- （见 server/quest_step_gate.lua 与 main.lua 的 runStepValidator）。
--
-- 五条判据，顺序即实现顺序：
--   1 参数形状 → 2 玩家存在 → 3 站号合法 → 4 **顺序**（必须等于会话里的下一站）
--   → 5 职业/在岗 → 6 坐标存在 → 7 **距离** → 8 **载具**（可选）
-- 全部通过之后才写会话：先落账再校验会让「被拒的那一次」也推进进度，
-- 玩家跳一站就能把后面的站全顶掉。
--
-- 会话只放内存（0 新表）：键是 citizenid:questId，和 custom-quest 其它内存态
-- （PlayerBindings / TimeTrackers / CargoDamageRecords）同一套做法。

QuestRouteValidators = QuestRouteValidators or {}

-- 本资源里 `QBCore` **不是全局**：custom-quest 所有服务端文件都走 exports 现取核心对象。
-- 写成裸 QBCore，第一次校验就会抛 `attempt to index a nil value (global 'QBCore')`，
-- 而 pcall 只把这句话回给客户端 —— 表现就是一句被截断的 "Validator error: @…"。
local QBCore = exports['qb-core']:GetCoreObject()

--- key → { index = 下一站站号, startedAt = os.time(), loadedCount = 0, loadedItems = {}, stopsDone = 0 }
QuestRouteValidators.Sessions = QuestRouteValidators.Sessions or {}

local Sessions = QuestRouteValidators.Sessions

local function sessionKey(citizenid, questId)
    return tostring(citizenid) .. ':' .. tostring(questId)
end

local function copyItemCounts(items)
    local out = {}
    if type(items) ~= 'table' then return out end
    for k, v in pairs(items) do
        local n = tonumber(v) or 0
        if n > 0 then out[k] = n end
    end
    return out
end

--- 按权重表 roll 一件产出物品名（默认 50/50 metalscrap / glass）
local function pickWeightedItem(weights)
    if type(weights) ~= 'table' or #weights == 0 then
        return math.random(1, 2) == 1 and 'metalscrap' or 'glass'
    end
    local total = 0
    for _, entry in ipairs(weights) do
        local w = tonumber(entry.weight) or 0
        if w > 0 and type(entry.name) == 'string' and entry.name ~= '' then
            total = total + w
        end
    end
    if total <= 0 then
        return weights[1] and weights[1].name or 'metalscrap'
    end
    local roll = math.random() * total
    local acc = 0
    for _, entry in ipairs(weights) do
        local w = tonumber(entry.weight) or 0
        if w > 0 and type(entry.name) == 'string' and entry.name ~= '' then
            acc = acc + w
            if roll <= acc then return entry.name end
        end
    end
    return weights[#weights].name
end

--- 在服务端按站点配置 roll 本站产出件数与品类（绝不信任客户端数量）
local function rollStopLoot(lootCfg, remainingCap)
    if type(lootCfg) ~= 'table' then return {}, 0 end
    local minCount = math.max(1, math.floor(tonumber(lootCfg.min_count) or 1))
    local maxCount = math.max(minCount, math.floor(tonumber(lootCfg.max_count) or minCount))
    local count = (maxCount > minCount) and math.random(minCount, maxCount) or minCount
    if remainingCap and remainingCap >= 0 then
        count = math.min(count, remainingCap)
    end
    if count <= 0 then return {}, 0 end

    local granted = {}
    for _ = 1, count do
        local itemName = pickWeightedItem(lootCfg.weights)
        granted[itemName] = (granted[itemName] or 0) + 1
    end
    return granted, count
end

--- 服务端标准入口发物品：优先 Player.Functions.AddItem，回退 qb-inventory export。
--- 无背包桩的纯离线探测环境返回 true（允许会话记录继续）。
local function grantStopItems(source, Player, grantedMap)
    if next(grantedMap) == nil then return true end
    -- 本 build 的 Functions 成员可能是可调用表：只判 nil，调用一律 pcall（别写 type(...)=='function'）
    local hasPlayerAdd = type(Player.Functions) == 'table' and Player.Functions.AddItem ~= nil
    local inv = (not hasPlayerAdd) and exports and exports['qb-inventory'] or nil
    local hasInvAdd = inv ~= nil and inv.AddItem ~= nil
    if not hasPlayerAdd and not hasInvAdd then
        return true
    end

    local names = {}
    for name in pairs(grantedMap) do names[#names + 1] = name end
    table.sort(names)

    for _, itemName in ipairs(names) do
        local qty = grantedMap[itemName]
        local ok, added
        if hasPlayerAdd then
            ok, added = pcall(Player.Functions.AddItem, itemName, qty, nil, nil, 'quest_route_stop')
        else
            ok, added = pcall(inv.AddItem, inv, source, itemName, qty, nil, nil, 'quest_route_stop')
        end
        if not ok or added == false then
            return false, '背包已满，先回场卸货'
        end
    end
    return true
end

--- 当前会话的下一站站号（没有会话时是第一站）
---@param citizenid string
---@param questId string
---@return number
function QuestRouteValidators.ExpectedIndex(citizenid, questId)
    local session = Sessions[sessionKey(citizenid, questId)]
    local index = session and tonumber(session.index)
    if not index or index < 1 then return 1 end
    return index
end

--- 读取当前路线会话的装车统计副本（供回场结算账单使用）
---@param citizenid string
---@param questId string
---@return table|nil
function QuestRouteValidators.GetSessionSummary(citizenid, questId)
    local session = Sessions[sessionKey(citizenid, questId)]
    if type(session) ~= 'table' then return nil end
    return {
        index = tonumber(session.index) or 1,
        startedAt = session.startedAt,
        loadedCount = tonumber(session.loadedCount) or 0,
        stopsDone = tonumber(session.stopsDone) or 0,
        loadedItems = copyItemCounts(session.loadedItems),
    }
end

--- 清掉一个会话（任务完成 / 放弃 / 失败时调用；重复调用无害）
---@param citizenid string
---@param questId string
---@return boolean cleared
function QuestRouteValidators.ResetSession(citizenid, questId)
    local key = sessionKey(citizenid, questId)
    if Sessions[key] == nil then return false end
    Sessions[key] = nil
    return true
end

--- 校验器入口（签名与 QuestValidators.Register 的约定一致）
---@param source number
---@param stepData table  step.data 里声明的参数（由 QuestStepGate.ValidatorPayload 合成）
---@param questData table  { questId, citizenid, clientData }
---@return boolean passed
---@return string code
function QuestRouteValidators.ValidateStop(source, stepData, questData)
    if type(stepData) ~= 'table' then return false, 'invalid_step' end

    local Player = QBCore.Functions.GetPlayer(source)
    if not Player or not Player.PlayerData then return false, 'no_player' end

    local index = tonumber(stepData.index)
    if not index or index < 1 or index ~= math.floor(index) then return false, 'invalid_index' end

    local citizenid = Player.PlayerData.citizenid
    local questId = (type(questData) == 'table' and questData.questId) or 'unknown'

    -- 4. 顺序：只能完成"下一站"。
    -- 没有会话时（资源/服务器重启、或本趟第一次校验）以**这一步自己声明的站号**为准：
    -- 否则任务在 DB 里停在 N 站而内存会话丢了，第 N 站会被永久判成 out_of_order，
    -- 玩家只能放弃重接才能解开（CC 在 R1·P1 验收里抓到的死锁）。
    local session = Sessions[sessionKey(citizenid, questId)]
    local expected = (session and tonumber(session.index)) or index
    if expected < 1 then expected = index end
    if index ~= expected then
        return false, ('out_of_order: expected %d, got %d'):format(expected, index)
    end

    -- 5. 职业 / 在岗
    if stepData.job then
        local job = Player.PlayerData.job
        if type(job) ~= 'table' or job.name ~= stepData.job then
            return false, 'wrong_job'
        end
        if stepData.require_duty and not job.onduty then
            return false, 'off_duty'
        end
    end

    -- 6. 坐标（必须由服务端配置注入，不接受客户端坐标）
    local coords = stepData.coords
    if type(coords) ~= 'table' or coords.x == nil or coords.y == nil then
        return false, 'no_coords'
    end

    local ped = GetPlayerPed(source)
    if not ped or ped == 0 then return false, 'no_ped' end

    -- 7. 距离
    -- 两点讲究：
    --   a) GetEntityCoords 在服务端可能拿不到（ped 未流入时返回 nil），直接做减法会抛错，
    --      而抛错经 pcall 在客户端只剩一句被截断的 "Validator error: @…/quest_rou…"，
    --      排查时看不到任何有用信息 —— 所以显式 pcall + 取分量，把崩溃降级成错误码。
    --   b) 用分量算距离而不是 vector3 减法：服务端与离线探针都能跑，不依赖 vector3 类型。
    local okCoords, playerCoords = pcall(GetEntityCoords, ped)
    if not okCoords or playerCoords == nil then
        return false, 'no_player_coords'
    end
    local px, py, pz = playerCoords.x, playerCoords.y, playerCoords.z
    if not px or not py then return false, 'no_player_coords' end
    pz = pz or 0.0
    local dz = pz - (tonumber(coords.z) or 0.0)
    local distance = math.sqrt((px - coords.x) ^ 2 + (py - coords.y) ^ 2 + dz ^ 2)
    local radius = tonumber(stepData.radius) or 10.0
    if distance > radius then
        return false, ('too_far: %.1f > %.1f'):format(distance, radius)
    end

    -- 8. 载具（可选）
    if stepData.require_vehicle then
        local vehicle = GetVehiclePedIsIn(ped, false)
        if not vehicle or vehicle == 0 then return false, 'no_vehicle' end
    end

    -- 9. 载具容量上限（读取本趟服务端会话的已装件数，不读背包总量）
    local loadedCount = (session and tonumber(session.loadedCount)) or 0
    local carryCap = tonumber(stepData.carry_cap)
    if carryCap and carryCap >= 0 and loadedCount >= carryCap then
        return false, '车满了，先回场卸货'
    end

    -- 全部判据通过之后才 roll 产出、发物品并落账
    local remainingCap = carryCap and (carryCap - loadedCount) or nil
    local grantedMap, grantedTotal = rollStopLoot(stepData.stop_loot, remainingCap)
    local itemOk, itemErr = grantStopItems(source, Player, grantedMap)
    if not itemOk then
        return false, itemErr or '背包已满，先回场卸货'
    end

    local updatedItems = copyItemCounts(session and session.loadedItems)
    for itemName, qty in pairs(grantedMap) do
        updatedItems[itemName] = (updatedItems[itemName] or 0) + qty
    end

    local key = sessionKey(citizenid, questId)
    Sessions[key] = {
        index = index + 1,
        startedAt = (session and session.startedAt) or os.time(),
        loadedCount = loadedCount + grantedTotal,
        loadedItems = updatedItems,
        stopsDone = ((session and tonumber(session.stopsDone)) or 0) + 1,
    }
    return true, 'ok'
end

QuestValidators.Register('validate_route_stop', QuestRouteValidators.ValidateStop)
print('[quest-route-validators] ✅ validate_route_stop 已注册（多站路线：garbage / bus 共用）')
