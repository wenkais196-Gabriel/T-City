-- hotdog_vendor_keys_probe.lua — 真跑 [quest-hotdog-vendor-keys] 块
--
-- 用法:
--   lua5.4.exe hotdog_vendor_keys_probe.lua <quest_hotdog_vendor_client.lua>
--
-- 断言：按键映射矩阵 / 坏形状 / 主循环接线 / #490 焦点 / Y/N 服务端通道。
-- 输出：一行 JSON（results/total/passed/failed/ok）；全过退出码 0。
-- 骨架（读源码 / 抽块 / JSON）在 probe_lib.lua，本文件只留断言。

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')
local text = lib.load_source(arg[1])
local fns = lib.load_block(text, 'quest-hotdog-vendor-keys', { 'VendorKeyAction' })
local Action = fns.VendorKeyAction
assert(type(Action) == 'function', '标记块没有导出 VendorKeyAction')

local results = {}
local function check(name, ok, detail) lib.check(results, name, ok, detail) end
local function has(name, needle) check(name, lib.contains(text, needle), needle) end

local OFFER  = { offerVisible = true, menuVisible = false, nearBooth = false }
local MENU   = { offerVisible = false, menuVisible = true, nearBooth = false }
local NEAR   = { offerVisible = false, menuVisible = false, nearBooth = true }
local IDLE   = { offerVisible = false, menuVisible = false, nearBooth = false }
local OFFER_NEAR = { offerVisible = true, menuVisible = false, nearBooth = true }
local MENU_NEAR  = { offerVisible = false, menuVisible = true, nearBooth = true }

-- 1) 纯函数映射：面板优先级 = 菜单 > 报价 > 仅靠近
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
    local got = Action(case[2], case[3])
    check(case[1], got == case[4],
        ('vk=0x%02X got=%s want=%s'):format(case[2], tostring(got), tostring(case[4])))
end

-- 2) 坏形状不许崩：vk / state 非预期类型一律 nil
for _, case in ipairs({
    { 'bad_vk_nil', nil, OFFER },
    { 'bad_vk_string', '0x59', OFFER },
    { 'bad_vk_table', {}, OFFER },
    { 'bad_state_nil', 0x59, nil },
    { 'bad_state_string', 0x59, 'offer' },
    { 'bad_state_number', 0x59, 1 },
}) do
    local ok, got = pcall(Action, case[2], case[3])
    check(case[1], ok and got == nil, 'pcall=' .. tostring(ok) .. ' got=' .. tostring(got))
end

-- 3) 接线：轮询挂在主循环上，不是全局常开的新 while true
has('raw_key_native_used', 'IsRawKeyDown')
has('poll_function_exists', 'local function PollVendorKeys(')
has('poll_called_from_main_loop', 'PollVendorKeys(keyState)')
has('poll_uses_mapping', 'VendorKeyAction(vk, state)')
has('poll_dispatches_through_dedupe', 'DispatchVendorAction(action)')
has('dedupe_250ms_intact', 'ACTION_DEDUPE_MS = 250')

local poll = lib.function_block(text, 'local function PollVendorKeys(')
check('poll_has_no_while_true',
    poll ~= nil and not lib.contains(poll, 'while'), 'PollVendorKeys')

-- 4) #490 焦点修复：报价是纯展示，不再抢焦点
check('offer_does_not_acquire_focus',
    not lib.contains(text, "Focus.Acquire('offer')"), "Focus.Acquire('offer')")

-- 5) Y/N 必须发到服务端唯一的 vendorAction 通道
local resolve = lib.function_block(text, 'local function ResolveOffer(')
check('resolve_sends_vendor_action',
    resolve ~= nil and lib.contains(resolve, "TriggerServerEvent('quest:server:vendorAction'"),
    'ResolveOffer 没有 TriggerServerEvent')
check('resolve_sends_accept_and_reject',
    resolve ~= nil and lib.contains(resolve, "'accept'") and lib.contains(resolve, "'reject'"),
    'accept/reject 动作名不全')
check('resolve_hides_panel',
    resolve ~= nil and lib.contains(resolve, 'HideOffer()'), 'ResolveOffer 没有收起面板')

lib.emit(results)
