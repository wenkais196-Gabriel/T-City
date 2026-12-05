-- hotdog_vendor_keys_probe.lua — 真跑源码里的 [quest-hotdog-vendor-keys] 块
--
-- 用法:
--   lua5.4.exe hotdog_vendor_keys_probe.lua <quest_hotdog_vendor_client.lua>
--
-- 断言：
--   1. 纯函数映射：vk + 面板状态 → action（报价 / 菜单 / 仅靠近 / 空闲 / 坏形状）；
--   2. 接线：主循环真的调用 PollVendorKeys，轮询用 IsRawKeyDown 读硬件按键；
--   3. #490 焦点修复：报价不再调用 Focus.Acquire；
--   4. Y/N 真的发到 quest:server:vendorAction（而不是没人监听的本地事件）；
--   5. 250 ms 去重仍在，且轮询没有新开 while true。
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
-- 1) 纯函数：真跑源码里的块（不复制实现）
-- ---------------------------------------------------------------------------

local body = extract('quest%-hotdog%-vendor%-keys')
local chunk = assert(load(body .. '\n_G.__probeVendorKeyAction = VendorKeyAction\n',
    'vendor-keys'))
chunk()
local Action = _G.__probeVendorKeyAction
assert(type(Action) == 'function', '标记块没有导出 VendorKeyAction')

local OFFER = { offerVisible = true, menuVisible = false, nearBooth = false }
local MENU = { offerVisible = false, menuVisible = true, nearBooth = false }
local NEAR = { offerVisible = false, menuVisible = false, nearBooth = true }
local IDLE = { offerVisible = false, menuVisible = false, nearBooth = false }
local OFFER_NEAR = { offerVisible = true, menuVisible = false, nearBooth = true }
local MENU_NEAR = { offerVisible = false, menuVisible = true, nearBooth = true }

local CASES = {
    { 'offer_y_accepts', 0x59, OFFER, 'offer_accept' },
    { 'offer_n_rejects', 0x4E, OFFER, 'offer_reject' },
    { 'offer_esc_closes', 0x1B, OFFER, 'offer_close' },
    { 'offer_g_is_blocked', 0x47, OFFER, nil },
    { 'offer_e_is_blocked', 0x45, OFFER, nil },
    { 'offer_up_is_ignored', 0x26, OFFER, nil },
    { 'offer_near_still_modal', 0x47, OFFER_NEAR, nil },
    { 'menu_up', 0x26, MENU, 'menu_up' },
    { 'menu_down', 0x28, MENU, 'menu_down' },
    { 'menu_enter_buys', 0x0D, MENU, 'menu_buy' },
    { 'menu_esc_closes', 0x1B, MENU, 'menu_close' },
    { 'menu_y_is_ignored', 0x59, MENU, nil },
    { 'menu_g_is_ignored', 0x47, MENU, nil },
    { 'menu_near_still_modal', 0x47, MENU_NEAR, nil },
    { 'near_e_interacts', 0x45, NEAR, 'owner_interact' },
    { 'near_g_cooks', 0x47, NEAR, 'owner_cook' },
    { 'near_y_is_ignored', 0x59, NEAR, nil },
    { 'near_esc_is_ignored', 0x1B, NEAR, nil },
    { 'idle_e_is_ignored', 0x45, IDLE, nil },
    { 'idle_g_is_ignored', 0x47, IDLE, nil },
}
for _, case in ipairs(CASES) do
    local name, vk, state, want = case[1], case[2], case[3], case[4]
    local got = Action(vk, state)
    check(name, got == want,
        ('vk=0x%02X got=%s want=%s'):format(vk, tostring(got), tostring(want)))
end

-- ---------------------------------------------------------------------------
-- 2) 坏形状不许崩：vk / state 非预期类型一律 nil
-- ---------------------------------------------------------------------------

local BAD_SHAPES = {
    { 'bad_vk_nil', nil, OFFER },
    { 'bad_vk_string', '0x59', OFFER },
    { 'bad_vk_table', {}, OFFER },
    { 'bad_state_nil', 0x59, nil },
    { 'bad_state_string', 0x59, 'offer' },
    { 'bad_state_number', 0x59, 1 },
}
for _, case in ipairs(BAD_SHAPES) do
    local ok, got = pcall(Action, case[2], case[3])
    check(case[1], ok and got == nil,
        ('pcall=%s got=%s'):format(tostring(ok), tostring(got)))
end

-- ---------------------------------------------------------------------------
-- 3) 接线：轮询挂在主循环上，不是全局常开的新 while true
-- ---------------------------------------------------------------------------

check('raw_key_native_used', contains('IsRawKeyDown'), 'IsRawKeyDown')
check('poll_function_exists', contains('local function PollVendorKeys('), 'PollVendorKeys')
check('poll_called_from_main_loop', contains('PollVendorKeys(keyState)'), 'keyState')
check('poll_uses_mapping', contains('VendorKeyAction(vk, state)'), 'VendorKeyAction(vk, state)')
check('poll_dispatches_through_dedupe', contains('DispatchVendorAction(action)'),
    'DispatchVendorAction(action)')
check('dedupe_250ms_intact', contains('ACTION_DEDUPE_MS = 250'), 'ACTION_DEDUPE_MS = 250')

local poll = function_block('local function PollVendorKeys(')
check('poll_has_no_while_true',
    poll ~= nil and poll:find('while', 1, true) == nil,
    poll and 'PollVendorKeys 内出现 while' or '找不到 PollVendorKeys')

-- ---------------------------------------------------------------------------
-- 4) #490 焦点修复：报价是纯展示，不再抢焦点
-- ---------------------------------------------------------------------------

check('offer_does_not_acquire_focus', not contains("Focus.Acquire('offer')"),
    "仍存在 Focus.Acquire('offer')")

-- ---------------------------------------------------------------------------
-- 5) Y/N 必须发到服务端唯一的 vendorAction 通道
-- ---------------------------------------------------------------------------

local resolve = function_block('local function ResolveOffer(')
check('resolve_sends_vendor_action',
    resolve ~= nil
        and resolve:find("TriggerServerEvent('quest:server:vendorAction'", 1, true) ~= nil,
    resolve and 'ResolveOffer 没有 TriggerServerEvent' or '找不到 ResolveOffer')
check('resolve_sends_accept_and_reject',
    resolve ~= nil and resolve:find("'accept'", 1, true) ~= nil
        and resolve:find("'reject'", 1, true) ~= nil,
    'accept/reject 动作名不全')
check('resolve_hides_panel',
    resolve ~= nil and resolve:find('HideOffer()', 1, true) ~= nil,
    'ResolveOffer 没有收起面板')

local failures = 0
for _, row in ipairs(results) do
    if not row.ok then failures = failures + 1 end
    print(('%-34s %s  %s'):format(row.name, row.ok and 'OK' or 'FAIL', row.detail))
end
print(('SUMMARY %d/%d'):format(#results - failures, #results))
os.exit(failures == 0 and 0 or 1)
