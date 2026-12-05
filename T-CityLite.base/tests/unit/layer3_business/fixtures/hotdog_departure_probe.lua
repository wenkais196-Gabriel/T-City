-- hotdog_departure_probe.lua — 真跑源码里的 [quest-hotdog-departure] 状态机
--
-- 用法:
--   lua5.4.exe hotdog_departure_probe.lua <quest_hotdog_vendor_client.lua>
--
-- 断言：
--   1. 四条业务路径：成交 / 拒绝 / 报价超时 / 会话结束；
--   2. 动作时长：成交 ≤1500ms、拒绝 ≤1000ms；
--   3. 走位收尾：到达 / 15s 超时 → delete；动作结束 → leave；
--   4. 接线：登记表、主循环增量推进、会话结束清场都在真实源码里；
--   5. 离场函数不许 SetEntityCoords，也不许新开 while true。
-- 输出：`<name> OK|FAIL <detail>`，末尾 `SUMMARY n/n`；全过退出码 0。

local source = arg[1]
assert(source, '缺少源码路径')

local file = assert(io.open(source, 'r'))
local text = file:read('a')
file:close()

local function extract(name)
    local pattern = '%-%- %[' .. name .. '%] begin\n(.-)\n%-%- %[' .. name .. '%] end'
    local body = text:match(pattern)
    if not body then error('找不到标记块: ' .. name) end
    return body
end

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = { name = name, ok = ok and true or false, detail = detail or '' }
end

local function contains(needle)
    return text:find(needle, 1, true) ~= nil
end

--- 截取 `marker` 到列 0 的 `end`（本仓库的局部函数写法）。
local function function_block(marker)
    local at = text:find(marker, 1, true)
    if not at then return nil end
    local body = text:sub(at)
    local end_at = body:find('\nend\n', 1, true)
    if not end_at then return nil end
    return body:sub(1, end_at + 4)
end

-- ---------------------------------------------------------------------------
-- 1) 纯状态机：真跑源码里的块（不复制实现）
-- ---------------------------------------------------------------------------

local body = extract('quest%-hotdog%-departure')
local chunk = assert(load(body .. '\n_G.__probeDepartureAction = DepartureAction\n',
    'departure'))
chunk()
local Action = _G.__probeDepartureAction
assert(type(Action) == 'function', '标记块没有导出 DepartureAction')

local WAITING = { state = 'waiting' }
local POSING = { state = 'posing', poseUntilMs = 1000 }
local WALKING = { state = 'walking', walkDeadlineMs = 15000 }

--- 跑一次状态机；返回 action 或 nil，坏形状也不许崩。
local function act(customer, event, now)
    local ok, action = pcall(Action, customer, event, now)
    if not ok then return nil, action end
    return action
end

-- 成交：短动作（≤1.5 s），动作名 wave
local deal = act(WAITING, 'deal', 0)
check('deal_pose_then_leave',
    deal ~= nil and deal.kind == 'pose_leave' and deal.pose == 'wave',
    deal and ('kind=%s pose=%s'):format(tostring(deal.kind), tostring(deal.pose))
        or '返回 nil')
check('deal_pose_within_1_5s',
    deal ~= nil and tonumber(deal.poseMs) ~= nil
        and deal.poseMs > 0 and deal.poseMs <= 1500,
    deal and ('poseMs=%s'):format(tostring(deal.poseMs)) or '返回 nil')

-- 拒绝：不满动作（≤1 s）
local reject = act(WAITING, 'reject', 0)
check('reject_pose_then_leave',
    reject ~= nil and reject.kind == 'pose_leave' and reject.pose == 'sulk',
    reject and ('kind=%s pose=%s'):format(tostring(reject.kind), tostring(reject.pose))
        or '返回 nil')
check('reject_pose_within_1s',
    reject ~= nil and tonumber(reject.poseMs) ~= nil
        and reject.poseMs > 0 and reject.poseMs <= 1000,
    reject and ('poseMs=%s'):format(tostring(reject.poseMs)) or '返回 nil')

-- 报价超时：不播动作，直接走
local timeout = act(WAITING, 'timeout', 0)
check('timeout_leaves_without_pose',
    timeout ~= nil and timeout.kind == 'leave' and timeout.pose == nil,
    timeout and ('kind=%s pose=%s'):format(tostring(timeout.kind),
        tostring(timeout.pose)) or '返回 nil')

-- 收摊：一次清掉本摊全部顾客（等待 / 动作 / 走到一半都一样）
local endWaiting = act(WAITING, 'session_end', 0)
local endPosing = act(POSING, 'session_end', 0)
local endWalking = act(WALKING, 'session_end', 0)
check('session_end_clears_all',
    endWaiting ~= nil and endWaiting.kind == 'clear_all'
        and endPosing ~= nil and endPosing.kind == 'clear_all'
        and endWalking ~= nil and endWalking.kind == 'clear_all',
    ('waiting=%s posing=%s walking=%s'):format(
        tostring(endWaiting and endWaiting.kind),
        tostring(endPosing and endPosing.kind),
        tostring(endWalking and endWalking.kind)))

-- 动作结束 → 开始走位
local poseDone = act(POSING, 'pose_done', 1200)
check('pose_done_starts_walk',
    poseDone ~= nil and poseDone.kind == 'leave',
    poseDone and ('kind=%s'):format(tostring(poseDone.kind)) or '返回 nil')

-- 走位收尾：到达 → 删；到 15 s → 删；没到点 → 继续走
local arrived = act(WALKING, 'arrived', 5000)
check('walk_arrived_deletes',
    arrived ~= nil and arrived.kind == 'delete',
    arrived and ('kind=%s'):format(tostring(arrived.kind)) or '返回 nil')
local timedOut = act(WALKING, 'tick', 15000)
check('walk_timeout_deletes',
    timedOut ~= nil and timedOut.kind == 'delete',
    timedOut and ('kind=%s'):format(tostring(timedOut.kind)) or '返回 nil')
local stillWalking = act(WALKING, 'tick', 14999)
check('walk_before_timeout_keeps_walking',
    stillWalking == nil,
    stillWalking and ('kind=%s'):format(tostring(stillWalking.kind)) or 'nil')

-- 已经在离场的人不会被重复登记成新顾客
local reDeal = act(WALKING, 'deal', 1000)
check('walking_ignores_deal', reDeal == nil,
    reDeal and ('kind=%s'):format(tostring(reDeal.kind)) or 'nil')

-- 坏形状一律 nil，不许崩
local badCases = {
    { 'bad_customer_nil', nil, 'deal', 0 },
    { 'bad_customer_string', 'ped', 'deal', 0 },
    { 'bad_event_nil', WAITING, nil, 0 },
    { 'bad_event_number', WAITING, 3, 0 },
}
for _, case in ipairs(badCases) do
    local action, err = act(case[2], case[3], case[4])
    check(case[1], action == nil and err == nil,
        ('action=%s err=%s'):format(tostring(action), tostring(err)))
end

-- ---------------------------------------------------------------------------
-- 2) 接线：登记表 + 主循环增量推进 + 会话结束清场
-- ---------------------------------------------------------------------------

check('registry_exists', contains('local DepartingCustomers = {}'), 'DepartingCustomers')
check('main_loop_updates_departures', contains('UpdateDepartingCustomers(now)'),
    'UpdateDepartingCustomers(now)')
check('state_machine_is_wired', contains('DepartureAction(record, event, now)'),
    'DepartureAction(record, event, now)')
check('resolve_starts_departure',
    contains("BeginCustomerDeparture(offer.localPed, accept and 'deal' or 'reject', offer)"),
    'ResolveOffer 没有登记成交/拒绝离场')
check('booth_closed_clears_customers',
    contains('ClearDepartingCustomers({ questId = questId, boothNetId = boothNetId })'),
    '收摊没有清场')
check('cleanup_quest_clears_customers', contains('ClearDepartingCustomers({ questId = questId })'),
    '任务结束没有清场')

local clear = function_block('local function ClearOffer(')
check('clear_offer_hands_ped_to_departure',
    clear ~= nil and clear:find('BeginCustomerDeparture(offer.localPed', 1, true) ~= nil,
    clear and 'ClearOffer 没有登记离场' or '找不到 ClearOffer')
check('session_end_deletes_local_ped',
    clear ~= nil and clear:find('DeleteEntity(offer.localPed)', 1, true) ~= nil,
    clear and '会话结束没有立即删除 ped' or '找不到 ClearOffer')

local update = function_block('local function UpdateDepartingCustomers(')
check('update_has_no_while_true',
    update ~= nil and update:find('while', 1, true) == nil,
    update and 'UpdateDepartingCustomers 内出现 while' or '找不到 UpdateDepartingCustomers')
check('update_has_no_teleport',
    update ~= nil and update:find('SetEntityCoords', 1, true) == nil,
    update and '离场推进里出现 SetEntityCoords' or '找不到 UpdateDepartingCustomers')

local applyBlock = function_block('local function ApplyDepartureAction(')
check('apply_has_no_teleport',
    applyBlock ~= nil and applyBlock:find('SetEntityCoords', 1, true) == nil,
    applyBlock and '离场动作里出现 SetEntityCoords' or '找不到 ApplyDepartureAction')

local beginBlock = function_block('local function BeginCustomerDeparture(')
check('begin_does_not_touch_active_offer',
    beginBlock ~= nil and beginBlock:find('ActiveOffer', 1, true) == nil,
    beginBlock and '离场登记改动了 ActiveOffer（会占进店名额）'
        or '找不到 BeginCustomerDeparture')

local failures = 0
for _, row in ipairs(results) do
    if not row.ok then failures = failures + 1 end
    print(('%-38s %s  %s'):format(row.name, row.ok and 'OK' or 'FAIL', row.detail))
end
print(('SUMMARY %d/%d'):format(#results - failures, #results))
os.exit(failures == 0 and 0 or 1)
