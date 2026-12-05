-- hotdog_readout_probe.lua — #510 状态板读数纯函数（真跑源码，不复制实现）
--
-- 用法：
--   lua5.4.exe hotdog_readout_probe.lua <quest_hotdog_vendor_client.lua>
--
-- 断言：剩余租金 mm:ss / 已到期；顾客提示优先级；PushStatus 真实接线。
-- 输出：一行 JSON（results/total/passed/failed/ok）；全过退出码 0。
-- 骨架（读源码 / 抽块 / JSON）在 probe_lib.lua，本文件只留断言。

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')
local text = lib.load_source(arg[1])
local fns = lib.load_block(text, 'quest-hotdog-readout',
    { 'FormatRentRemaining', 'CustomerHint' })
local Format, Hint = fns.FormatRentRemaining, fns.CustomerHint
assert(type(Format) == 'function', '标记块没有导出 FormatRentRemaining')
assert(type(Hint) == 'function', '标记块没有导出 CustomerHint')

local results = {}
local function checkCall(name, fn, argument, want)
    local ok, got = pcall(fn, argument)
    lib.check(results, name, ok and got == want,
        ('got=%s want=%s'):format(tostring(got), tostring(want)))
end

-- 1) 剩余租金：永远不为负，也不提前归零
for _, case in ipairs({
    { 'rent_positive_mm_ss', 636000, '10:36' },
    { 'rent_zero_is_expired', 0, '已到期' },
    { 'rent_negative_is_expired', -5000, '已到期' },
    { 'rent_subsecond_never_zero', 999, '00:01' },
    { 'rent_nil_is_unknown', nil, nil },
}) do
    checkCall(case[1], Format, case[2], case[3])
end

-- 2) 顾客提示：到店优先；在途才报距离；过期 / ped 被删清空
for _, case in ipairs({
    { 'hint_offer_wins',
        { hasOffer = true, inbound = true, distance = 15, ageMs = 1000, pedExists = true },
        '顾客在等您' },
    { 'hint_inbound_distance',
        { inbound = true, distance = 15, ageMs = 1000, pedExists = true },
        '顾客正在走来（约 15 米）' },
    { 'hint_no_customer_is_empty', {}, nil },
    { 'hint_distance_expires_after_60s',
        { inbound = true, distance = 15, ageMs = 60001, pedExists = true }, nil },
    { 'hint_deleted_ped_is_empty',
        { inbound = true, distance = 15, ageMs = 1000, pedExists = false }, nil },
}) do
    checkCall(case[1], Hint, case[2], case[3])
end
checkCall('hint_bad_shape_is_nil', Hint, 'ped', nil)

-- 3) 接线：PushStatus 必须真的用这两个函数，并把 remainingText 送进 NUI
local function has(name, needle) lib.check(results, name, lib.contains(text, needle), needle) end
has('push_status_uses_format_rent', 'local remainingText = FormatRentRemaining(remainingMs)')
has('push_status_sends_remaining_text', 'remainingText = remainingText')
has('push_status_uses_customer_hint', 'customerHint = CustomerHint({ hasOffer = true })')
lib.check(results, 'push_status_hint_falls_back_after_nil',
    lib.contains(text, 'local hint = customerHint') and lib.contains(text, 'if not hint then'),
    'CustomerHint nil → 摊位操作提示')
lib.check(results, 'old_inbound_hint_removed',
    not lib.contains(text, 'local function InboundHint('), '旧的 InboundHint 还在')

lib.emit(results)
