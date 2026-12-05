-- hotdog_readout_probe.lua — #510 状态板读数纯函数（真跑源码，不复制实现）
--
-- 用法：
--   lua5.4.exe hotdog_readout_probe.lua <quest_hotdog_vendor_client.lua>
--
-- 从 `-- [quest-hotdog-readout]` 标记块抽 FormatRentRemaining / CustomerHint：
--   1. 剩余租金：正数 → mm:ss；0 / 负数 → 已到期；不足 1 s 也不提前归零；
--   2. 顾客提示：有报价（顾客已到店）优先「顾客在等您」；在途才显示距离；
--      没有顾客 / ped 被删 / 距离提示超过 60 s → nil（清空）；
--   3. 接线：PushStatus 真的用了这两个函数，并把 remainingText 送进 NUI。
-- 输出：每行 `<name> OK|FAIL <detail>`，末尾 `SUMMARY n/n`；全过退出码 0。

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

local body = extract('quest%-hotdog%-readout')
local chunk = assert(load(body
    .. '\n_G.__probeFormatRentRemaining = FormatRentRemaining'
    .. '\n_G.__probeCustomerHint = CustomerHint\n', 'readout'))
chunk()
local Format = _G.__probeFormatRentRemaining
local Hint = _G.__probeCustomerHint
assert(type(Format) == 'function', '标记块没有导出 FormatRentRemaining')
assert(type(Hint) == 'function', '标记块没有导出 CustomerHint')

-- ---------------------------------------------------------------------------
-- 1) 剩余租金：永远不为负，也不提前归零
-- ---------------------------------------------------------------------------

local formatCases = {
    { 'rent_positive_mm_ss', 636000, '10:36' },
    { 'rent_zero_is_expired', 0, '已到期' },
    { 'rent_negative_is_expired', -5000, '已到期' },
    { 'rent_subsecond_never_zero', 999, '00:01' },
    { 'rent_nil_is_unknown', nil, nil },
}
for _, case in ipairs(formatCases) do
    local ok, got = pcall(Format, case[2])
    check(case[1], ok and got == case[3],
        ('input=%s got=%s want=%s'):format(tostring(case[2]), tostring(got),
            tostring(case[3])))
end

-- ---------------------------------------------------------------------------
-- 2) 顾客提示：到店优先；在途才报距离；过期/被删清空
-- ---------------------------------------------------------------------------

local hintCases = {
    {
        'hint_offer_wins',
        { hasOffer = true, inbound = true, distance = 15, ageMs = 1000, pedExists = true },
        '顾客在等您',
    },
    {
        'hint_inbound_distance',
        { inbound = true, distance = 15, ageMs = 1000, pedExists = true },
        '顾客正在走来（约 15 米）',
    },
    {
        'hint_no_customer_is_empty',
        {},
        nil,
    },
    {
        'hint_distance_expires_after_60s',
        { inbound = true, distance = 15, ageMs = 60001, pedExists = true },
        nil,
    },
    {
        'hint_deleted_ped_is_empty',
        { inbound = true, distance = 15, ageMs = 1000, pedExists = false },
        nil,
    },
}
for _, case in ipairs(hintCases) do
    local ok, got = pcall(Hint, case[2])
    check(case[1], ok and got == case[3],
        ('got=%s want=%s'):format(tostring(got), tostring(case[3])))
end

-- 坏形状不许崩
local okBad, bad = pcall(Hint, 'ped')
check('hint_bad_shape_is_nil', okBad and bad == nil,
    ('ok=%s got=%s'):format(tostring(okBad), tostring(bad)))

-- ---------------------------------------------------------------------------
-- 3) 接线：PushStatus 必须真的用这两个函数
-- ---------------------------------------------------------------------------

check('push_status_uses_format_rent',
    contains('local remainingText = FormatRentRemaining(remainingMs)'),
    'PushStatus 没有用 FormatRentRemaining')

check('push_status_sends_remaining_text',
    contains('remainingText = remainingText'),
    'NUI payload 没有 remainingText')

check('push_status_uses_customer_hint',
    contains('customerHint = CustomerHint({ hasOffer = true })'),
    '到店报价没有走 CustomerHint')

check('push_status_hint_falls_back_after_nil',
    contains('local hint = customerHint') and contains('if not hint then'),
    'CustomerHint 返回 nil 后没有回退到摊位操作提示')

check('old_inbound_hint_removed',
    not contains('local function InboundHint('),
    '旧的 InboundHint 还在（距离逻辑有两份实现）')

local failures = 0
for _, row in ipairs(results) do
    if not row.ok then failures = failures + 1 end
    print(('%-38s %s  %s'):format(row.name, row.ok and 'OK' or 'FAIL', row.detail))
end
print(('SUMMARY %d/%d'):format(#results - failures, #results))
os.exit(failures == 0 and 0 or 1)
