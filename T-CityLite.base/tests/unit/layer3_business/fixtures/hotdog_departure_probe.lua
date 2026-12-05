-- hotdog_departure_probe.lua — 真跑 [quest-hotdog-departure] 状态机
--
-- 用法:
--   lua5.4.exe hotdog_departure_probe.lua <quest_hotdog_vendor_client.lua>
--
-- 断言：成交 / 拒绝 / 超时 / 收摊四条路径 + 走位收尾 + 接线形状。
-- 输出：一行 JSON（results/total/passed/failed/ok）；全过退出码 0。
-- 骨架（读源码 / 抽块 / JSON）在 probe_lib.lua，本文件只留断言。

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')
local text = lib.load_source(arg[1])
local fns = lib.load_block(text, 'quest-hotdog-departure', { 'DepartureAction' })
local Action = fns.DepartureAction
assert(type(Action) == 'function', '标记块没有导出 DepartureAction')

local results = {}
local function act(customer, event, now)
    local ok, action = pcall(Action, customer, event, now)
    if not ok then return nil, action end
    return action
end
local function expect(name, action, kind, pose)
    lib.check(results, name, action ~= nil and action.kind == kind
        and (pose == nil or action.pose == pose),
        action and ('kind=' .. tostring(action.kind) .. ' pose=' .. tostring(action.pose)) or 'nil')
end

local WAITING, POSING = { state = 'waiting' }, { state = 'posing', poseUntilMs = 1000 }
local WALKING = { state = 'walking', walkDeadlineMs = 15000 }

-- 成交 / 拒绝：短动作 + 动作名（成交 ≤1.5 s、拒绝 ≤1 s）
local deal = act(WAITING, 'deal', 0)
expect('deal_pose_then_leave', deal, 'pose_leave', 'wave')
lib.check(results, 'deal_pose_within_1_5s',
    deal ~= nil and tonumber(deal.poseMs) ~= nil and deal.poseMs > 0 and deal.poseMs <= 1500,
    deal and ('poseMs=' .. tostring(deal.poseMs)) or 'nil')
local reject = act(WAITING, 'reject', 0)
expect('reject_pose_then_leave', reject, 'pose_leave', 'sulk')
lib.check(results, 'reject_pose_within_1s',
    reject ~= nil and tonumber(reject.poseMs) ~= nil and reject.poseMs > 0 and reject.poseMs <= 1000,
    reject and ('poseMs=' .. tostring(reject.poseMs)) or 'nil')

-- 报价超时：不播动作
local timeout = act(WAITING, 'timeout', 0)
lib.check(results, 'timeout_leaves_without_pose',
    timeout ~= nil and timeout.kind == 'leave' and timeout.pose == nil,
    timeout and ('kind=' .. tostring(timeout.kind)) or 'nil')

-- 收摊：等待 / 动作 / 走到一半的顾客一起清
local endWaiting, endPosing, endWalking =
    act(WAITING, 'session_end', 0), act(POSING, 'session_end', 0), act(WALKING, 'session_end', 0)
lib.check(results, 'session_end_clears_all',
    endWaiting ~= nil and endWaiting.kind == 'clear_all'
        and endPosing ~= nil and endPosing.kind == 'clear_all'
        and endWalking ~= nil and endWalking.kind == 'clear_all', 'clear_all')

-- 动作结束 → 走位；到达 / 15 s 超时 → 删；没到点 → 继续走
expect('pose_done_starts_walk', act(POSING, 'pose_done', 1200), 'leave')
expect('walk_arrived_deletes', act(WALKING, 'arrived', 5000), 'delete')
expect('walk_timeout_deletes', act(WALKING, 'tick', 15000), 'delete')
lib.check(results, 'walk_before_timeout_keeps_walking',
    act(WALKING, 'tick', 14999) == nil, 'nil')
lib.check(results, 'walking_ignores_deal', act(WALKING, 'deal', 1000) == nil, 'nil')

-- 坏形状一律 nil，不许崩
for _, case in ipairs({
    { 'bad_customer_nil', nil, 'deal', 0 },
    { 'bad_customer_string', 'ped', 'deal', 0 },
    { 'bad_event_nil', WAITING, nil, 0 },
    { 'bad_event_number', WAITING, 3, 0 },
}) do
    local action, err = act(case[2], case[3], case[4])
    lib.check(results, case[1], action == nil and err == nil,
        'action=' .. tostring(action) .. ' err=' .. tostring(err))
end

-- 接线：登记表 + 主循环增量推进 + 会话结束清场
local function has(name, needle)
    lib.check(results, name, lib.contains(text, needle), needle)
end
has('registry_exists', 'local DepartingCustomers = {}')
has('main_loop_updates_departures', 'UpdateDepartingCustomers(now)')
has('state_machine_is_wired', 'DepartureAction(record, event, now)')
has('resolve_starts_departure',
    "BeginCustomerDeparture(offer.localPed, accept and 'deal' or 'reject', offer)")
has('booth_closed_clears_customers',
    'ClearDepartingCustomers({ questId = questId, boothNetId = boothNetId })')
has('cleanup_quest_clears_customers', 'ClearDepartingCustomers({ questId = questId })')

local clear = lib.function_block(text, 'local function ClearOffer(')
lib.check(results, 'clear_offer_hands_ped_to_departure',
    clear ~= nil and lib.contains(clear, 'BeginCustomerDeparture(offer.localPed'), 'ClearOffer')
lib.check(results, 'session_end_deletes_local_ped',
    clear ~= nil and lib.contains(clear, 'DeleteEntity(offer.localPed)'), 'ClearOffer')

local update = lib.function_block(text, 'local function UpdateDepartingCustomers(')
lib.check(results, 'update_has_no_while_true',
    update ~= nil and not lib.contains(update, 'while'), 'UpdateDepartingCustomers')
lib.check(results, 'update_has_no_teleport',
    update ~= nil and not lib.contains(update, 'SetEntityCoords'), 'UpdateDepartingCustomers')

local apply = lib.function_block(text, 'local function ApplyDepartureAction(')
lib.check(results, 'apply_has_no_teleport',
    apply ~= nil and not lib.contains(apply, 'SetEntityCoords'), 'ApplyDepartureAction')

local begin = lib.function_block(text, 'local function BeginCustomerDeparture(')
lib.check(results, 'begin_does_not_touch_active_offer',
    begin ~= nil and not lib.contains(begin, 'ActiveOffer'), 'BeginCustomerDeparture')

lib.emit(results)
