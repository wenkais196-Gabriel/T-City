-- client/quest_npc_fsm.lua — 出租车 / 公交共用的 NPC 上下车状态机（#531 / #573）
--
-- 纯函数块：不碰 native、不碰全局状态、不写日志。出租车（quest_taxi_client.lua）
-- 与公交（quest_bus_client.lua）都从这里取同一套四段 FSM：
--   ped_spawned → walking_to_car → boarding → seated
-- 以及下车段：
--   leaving → walking → wandering → done
--
-- 两个业务模块只负责「什么时候生成 / 车门在哪 / 座位几号 / 什么算失败」，超时口径
-- 与重试次数只在**这里**定义一份（20 s 走位、5 s 上车、5 s 下车、重试一次后取消）。
-- 探针（taxi_shift_probe / bus_npc_probe）直接抽 [quest-npc-fsm] 块真跑，不复制实现。
--
-- 加载顺序：必须排在 quest_taxi_client.lua / quest_bus_client.lua 之前（fxmanifest）。

-- [quest-npc-fsm] begin
local NPC_FSM_WALK_TIMEOUT_MS = 20000   -- 走到车边 20 s
local NPC_FSM_BOARD_TIMEOUT_MS = 5000   -- 上车 5 s
local NPC_ALIGHT_TIMEOUT_MS = 5000      -- 下车（含走离车 2–3 m）5 s
local NPC_ALIGHT_WANDER_MS = 1000       -- 到点后 1 s 内删除，满足「2 s 内消失」

--- 新会话：ped_spawned = waiting_for_car（已生成，等司机进入接客半径）。
--- 这一状态**不设置 walkDeadline**，所以 too_far 期间不会消耗 20 s 走位计时。
local function NewNpcFsm(now)
    return {
        state = 'ped_spawned',
        retryUsed = false,
        walkDeadline = nil,
        boardDeadline = nil,
        updatedAt = tonumber(now) or 0,
    }
end

--- 超时：任一段超时都退回 walking_to_car 重试一次；重试后再超时 → cancelled。
---@return string action retry / cancel / none
local function NpcFsmTimeout(fsm, now)
    if type(fsm) ~= 'table' then return 'none' end
    if fsm.state ~= 'walking_to_car' and fsm.state ~= 'boarding' then return 'none' end
    if fsm.retryUsed == true then
        fsm.state = 'cancelled'
        fsm.walkDeadline = nil
        fsm.boardDeadline = nil
        return 'cancel'
    end
    fsm.retryUsed = true
    fsm.state = 'walking_to_car'
    fsm.walkDeadline = (tonumber(now) or 0) + NPC_FSM_WALK_TIMEOUT_MS
    fsm.boardDeadline = nil
    return 'retry'
end

--- 推进状态机（纯函数）。
--- flags: driverArrived / atDoor / seated / vehicleGone
---@return string action wait / walk_to_car / walk / board / seated / retry / cancel / none
local function NpcFsmStep(fsm, now, flags)
    if type(fsm) ~= 'table' then return 'none' end
    flags = type(flags) == 'table' and flags or {}
    now = tonumber(now) or 0
    fsm.updatedAt = now
    if fsm.state == 'ped_spawned' then
        if flags.driverArrived == true then
            fsm.state = 'walking_to_car'
            fsm.walkDeadline = now + NPC_FSM_WALK_TIMEOUT_MS
            return 'walk_to_car'
        end
        return 'wait'
    end
    if fsm.state == 'walking_to_car' then
        if flags.vehicleGone == true then
            fsm.state = 'ped_spawned'
            fsm.walkDeadline = nil
            return 'wait'
        end
        if flags.atDoor == true then
            fsm.state = 'boarding'
            fsm.boardDeadline = now + NPC_FSM_BOARD_TIMEOUT_MS
            return 'board'
        end
        -- #550：边界用 >，常量整点不算超时；+1 ms 才触发 retry。
        if now > (fsm.walkDeadline or math.huge) then
            return NpcFsmTimeout(fsm, now)
        end
        return 'walk'
    end
    if fsm.state == 'boarding' then
        if flags.seated == true then
            fsm.state = 'seated'
            fsm.boardDeadline = nil
            return 'seated'
        end
        if flags.vehicleGone == true then
            fsm.state = 'ped_spawned'
            fsm.boardDeadline = nil
            return 'wait'
        end
        if now > (fsm.boardDeadline or math.huge) then
            return NpcFsmTimeout(fsm, now)
        end
        return 'board'
    end
    return 'none'
end

--- 新下车流程：leaving（TaskLeaveVehicle）→ walking（走离车 2–3 m）→ wandering（淡出）→ done。
local function NewNpcAlight(now)
    return {
        state = 'leaving',
        deadline = (tonumber(now) or 0) + NPC_ALIGHT_TIMEOUT_MS,
        wanderUntil = nil,
    }
end

--- 推进下车（纯函数）。flags: inVehicle / atExit。
---@return string action wait_leave / walk_away / walk / wander / delete / timeout_delete / none
local function NpcAlightStep(alight, now, flags)
    if type(alight) ~= 'table' then return 'none' end
    flags = type(flags) == 'table' and flags or {}
    now = tonumber(now) or 0
    if alight.state == 'done' then return 'delete' end
    if alight.state == 'leaving' then
        if flags.inVehicle ~= true then
            alight.state = 'walking'
            return 'walk_away'
        end
        if now > (alight.deadline or math.huge) then
            alight.state = 'done'
            return 'timeout_delete'
        end
        return 'wait_leave'
    end
    if alight.state == 'walking' then
        if flags.atExit == true then
            alight.state = 'wandering'
            alight.wanderUntil = now + NPC_ALIGHT_WANDER_MS
            return 'wander'
        end
        if now > (alight.deadline or math.huge) then
            alight.state = 'done'
            return 'timeout_delete'
        end
        return 'walk'
    end
    if alight.state == 'wandering' then
        if now >= (alight.wanderUntil or math.huge) then
            alight.state = 'done'
            return 'delete'
        end
        return 'wander'
    end
    return 'none'
end
-- [quest-npc-fsm] end

QuestNpcFsm = QuestNpcFsm or {}
QuestNpcFsm.NPC_FSM_WALK_TIMEOUT_MS = NPC_FSM_WALK_TIMEOUT_MS
QuestNpcFsm.NPC_FSM_BOARD_TIMEOUT_MS = NPC_FSM_BOARD_TIMEOUT_MS
QuestNpcFsm.NPC_ALIGHT_TIMEOUT_MS = NPC_ALIGHT_TIMEOUT_MS
QuestNpcFsm.NPC_ALIGHT_WANDER_MS = NPC_ALIGHT_WANDER_MS
QuestNpcFsm.NewNpcFsm = NewNpcFsm
QuestNpcFsm.NpcFsmTimeout = NpcFsmTimeout
QuestNpcFsm.NpcFsmStep = NpcFsmStep
QuestNpcFsm.NewNpcAlight = NewNpcAlight
QuestNpcFsm.NpcAlightStep = NpcAlightStep
