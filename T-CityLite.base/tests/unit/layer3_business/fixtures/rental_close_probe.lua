-- rental_close_probe.lua — 真跑 quest_manager.lua 里的 closeRentalFor（file-local）。
--
-- 用法: lua5.4 rental_close_probe.lua <quest_manager.lua> <idempotent|normal|business|exception>
--
-- 为什么要把源码和测试 body 拼进**同一个 chunk**：closeRentalFor 是 `local function`，
-- 从 chunk 外面 loadfile/require 根本看不见它；只有同 chunk 才能像真实调用点那样调用。
-- 输出每行 KEY|VALUE（与 lua_probe.parse_output 同一约定），退出码只表示探针自身没崩。
--
-- 四种形状对应 QuestRental.Close 的真实契约（两返回值：ok, receipt）：
--   idempotent → pcall 展开成 (true, true, {idempotent=true})   —— 会话已关
--   normal     → pcall 展开成 (true, true, {refund,rent,minutes})—— 正常结算
--   business   → pcall 展开成 (true, false, {reason=...})        —— 业务失败
--   exception  → pcall 展开成 (false, '错误串')                   —— 真异常

local SOURCE = assert(arg[1], 'missing quest_manager.lua path')
local SHAPE = assert(arg[2], 'missing shape')

local report = print          -- 报告通道；下面会把 print 换成捕获版
local captured = {}
local capturing = false

GetConvar = function(name, default)
    if name == 'quest_debug' then return 'true' end
    return default or ''
end

-- 假玩家：记录 AddMoney 的调用次数与总额（模拟 QuestRental.Close 内部的真实动钱）
local Player = { PlayerData = { citizenid = 'CID_TEST', source = 1 }, adds = 0, added = 0 }
Player.Functions = {
    -- 与 qb-core 一致：点调用，参数是 (account, amount, reason)
    AddMoney = function(account, amount, reason)
        Player.adds = Player.adds + 1
        Player.added = Player.added + amount
        return true
    end,
    RemoveMoney = function() return true end,
}

exports = setmetatable({}, {
    __index = function(_, resource)
        if resource == 'qb-core' then
            return {
                GetCoreObject = function() return { Functions = {} } end,
                GetPlayer = function(_, src) return Player end,
            }
        end
        return setmetatable({}, { __index = function() return function() return nil end end })
    end,
})

print = function(msg)
    if capturing then captured[#captured + 1] = tostring(msg) end
end

-- 拼进来的 body 是独立 chunk，只能看见全局；把探针的状态挂到全局上。
PROBE_SHAPE = SHAPE
PROBE_PLAYER = Player
PROBE_CAPTURED = captured
PROBE_REPORT = function(key, value) report(tostring(key) .. '|' .. tostring(value)) end
PROBE_CAPTURE = function(on) capturing = on end

local handle = assert(io.open(SOURCE, 'r'))
local sourceText = handle:read('a')
handle:close()

local body = [====[

-- ── 测试 body（与 quest_manager.lua 同一个 chunk）────────────────────────
PROBE_CAPTURE(true)

local shapes = {
    -- 1) 会话已关：QuestRental.Close 返回 (true, { idempotent = true })
    idempotent = function(_, reason)
        return true, { refund = 0, rent = 0, minutes = 0, idempotent = true, reason = reason }
    end,
    -- 2) 正常结算：真实契约会先 AddMoney，再返回 (true, receipt)
    normal = function(player, reason)
        player.Functions.AddMoney('bank', 196, 'quest-rental-refund')
        return true, { refund = 196, rent = 54, minutes = 9, idempotent = false,
                       reason = reason, startedAt = 1700000000 }
    end,
    -- 3) 业务失败：QuestRental.Close 返回 (false, { reason = ... })
    business = function()
        return false, { reason = 'no_player_contract' }
    end,
    -- 4) 真异常：pcall 的第二返回值是错误串
    exception = function()
        error('boom-close-error')
    end,
}

QuestRental = { Close = assert(shapes[PROBE_SHAPE], 'unknown shape: ' .. tostring(PROBE_SHAPE)) }

local ok, result = pcall(closeRentalFor, 1, 'returned', 'quest_hotdog_shift')
PROBE_REPORT('THROWN', ok and '0' or '1')
if not ok then
    PROBE_REPORT('ERR', tostring(result))
else
    PROBE_REPORT('RET', type(result) == 'table' and 'table' or 'nil')
    if type(result) == 'table' then
        PROBE_REPORT('REFUND', tostring(result.refund))
        PROBE_REPORT('RENT', tostring(result.rent))
        PROBE_REPORT('MINUTES', tostring(result.minutes))
    end
end
PROBE_REPORT('ADDS', tostring(PROBE_PLAYER.adds))
PROBE_REPORT('ADDED', tostring(PROBE_PLAYER.added))
PROBE_REPORT('PRINTS', table.concat(PROBE_CAPTURED, ' || '))
]====]

local chunk, err = load(sourceText .. '\n' .. body, '@quest_manager_close_probe')
assert(chunk, err)
chunk()
