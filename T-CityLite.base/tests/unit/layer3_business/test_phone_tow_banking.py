"""custom-phone #643：拖车费独立银行直扣出口（D-ux-4）。

被测代码是 ``server/banking.lua`` 末尾的两个 callback：

* ``phone:server:requestAiTow`` —— 读余额 → 幂等锁 → 银行直扣 → 派发；
* ``phone:server:towSpawnResult`` —— 客户端生成回报，失败走同一个退款出口。

用例用 lua5.4 沙箱 **真加载** 该文件，只桩 FiveM/QBCore 边界
（exports / QBCore / Player.Functions / 原生函数），不复制实现逻辑。
``TOW_FEE`` / ``TOW_LOCK_MS`` / 退款原因每次从源码文本解析，避免测试和实现
各写一份数字。

反向注入（预期红，注入点见交付报告）：

* ``rollbackTowDebit`` 短路 → 用例 4、5 红；
* 删除余额判定 ``if balance < TOW_FEE then`` → 用例 1 红；
* 删除失败清理 ``towPending[citizenid] = nil`` → 用例 5 红。

最后一条不能只靠「退款次数」观测：``rollbackTowDebit`` 自己还有 ``refunded``
兜底，所以用例同时从 callback 的 upvalue 直接断言 ``towPending`` 已清
（仓库里已有 ``debug.getupvalue`` 的先例）。
"""

import re
import shutil
import subprocess
import tempfile
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
PHONE = BASE / "resources" / "[custom]" / "custom-phone"
BANKING = PHONE / "server" / "banking.lua"

LUA_BIN = shutil.which("lua5.4.exe") or shutil.which("lua5.4")

pytestmark = pytest.mark.skipif(LUA_BIN is None, reason="lua5.4 is not installed")

_SOURCE = BANKING.read_text(encoding="utf-8")


def _lua_int(name: str) -> int:
    match = re.search(rf"^local {name}\s*=\s*(\d+)\b", _SOURCE, re.M)
    assert match, f"{name} 未在 {BANKING} 中定义"
    return int(match.group(1))


def _lua_string(name: str) -> str:
    match = re.search(rf"^local {name}\s*=\s*'([^']*)'", _SOURCE, re.M)
    assert match, f"{name} 未在 {BANKING} 中定义"
    return match.group(1)


TOW_FEE = _lua_int("TOW_FEE")
TOW_LOCK_MS = _lua_int("TOW_LOCK_MS")
TOW_REFUND_REASON = _lua_string("TOW_REFUND_REASON")


PRELUDE = r"""
-- ---------------------------------------------------------------------------
-- 最小 FiveM / QBCore 沙箱。banking.lua 在 dofile 时只读取 exports 和
-- QBCore.Functions.CreateCallback；其余全局（PhoneMoney/PhoneNotify/原生）
-- 在 callback 执行时才用到。
-- ---------------------------------------------------------------------------
local EXPECTED = {
    fee = __TOW_FEE__,
    lock_ms = __TOW_LOCK_MS__,
    refund_reason = [[__TOW_REFUND_REASON__]],
}

local CALLS = {
    remove = {}, add = {}, spawn = {}, spawn_results = {},
    rate_window = {}, rate_reset = {}, logs = {}, notifies = {}, offline_add = {},
}
local STATE = {
    rate_window_allowed = true,
    spawn_accepted = true,
    spawn_reason = nil,
    spawn_callback = nil,
}
local PLAYERS = {}
local CALLBACKS = {}

local function expect(cond, message)
    if not cond then error(message, 2) end
end

local function new_player(source, citizenid, bank)
    local player = {
        PlayerData = {
            source = source,
            citizenid = citizenid,
            charinfo = { phone = '555-0100', firstname = 'Test', lastname = 'Driver' },
            money = { bank = bank, cash = 0 },
        },
    }
    player.Functions = {}
    -- 契约要求成功回执的 new_balance 是扣后余额（任务书 #643 行 2），这里让
    -- PlayerData 随 RemoveMoney 同步更新。注意真机跨资源拿到的 PlayerData 是
    -- 副本（docs/audit/2026-10-21-test-report.md:343、custom-director/server/main.lua:483），
    -- 若 qb-core 不回写副本，banking.lua:445 的 afterDebit 会读到扣前余额；
    -- 该真机风险已写进交付报告，本片不改生产代码。
    player.Functions.RemoveMoney = function(account, amount, reason)
        CALLS.remove[#CALLS.remove + 1] =
            { source = source, account = account, amount = amount, reason = reason }
        if account ~= 'bank' then return false end
        if (player.PlayerData.money.bank or 0) < amount then return false end
        player.PlayerData.money.bank = player.PlayerData.money.bank - amount
        return true
    end
    player.Functions.AddMoney = function(account, amount, reason)
        CALLS.add[#CALLS.add + 1] =
            { source = source, account = account, amount = amount, reason = reason }
        if account ~= 'bank' then return false end
        player.PlayerData.money.bank = (player.PlayerData.money.bank or 0) + amount
        return true
    end
    PLAYERS[source] = player
    return player
end

local QBCore = { Functions = {} }
QBCore.Functions.GetPlayers = function()
    local ids = {}
    for source in pairs(PLAYERS) do ids[#ids + 1] = source end
    return ids
end
QBCore.Functions.GetPlayer = function(source) return PLAYERS[source] end
QBCore.Functions.GetPlayerByCitizenId = function(citizenid)
    for _, player in pairs(PLAYERS) do
        if player.PlayerData.citizenid == citizenid then return player end
    end
end
QBCore.Functions.CreateCallback = function(name, fn) CALLBACKS[name] = fn end

local RESOURCE_EXPORTS = {
    ['qb-core'] = {
        GetCoreObject = function() return QBCore end,
        EconomyAddMoneyOffline = function(citizenid, account, amount, reason, cb)
            CALLS.offline_add[#CALLS.offline_add + 1] =
                { citizenid = citizenid, account = account, amount = amount, reason = reason }
            if cb then cb(true) end
        end,
    },
    ['core-framework'] = {
        RateLimitWindow = function(key, tokens, window_ms)
            CALLS.rate_window[#CALLS.rate_window + 1] =
                { key = key, tokens = tokens, window_ms = window_ms }
            return STATE.rate_window_allowed
        end,
        RateLimitReset = function(key)
            CALLS.rate_reset[#CALLS.rate_reset + 1] = { key = key }
            return true
        end,
    },
    ['custom-vehicles'] = {
        SpawnAtSpots = function(model, spots, options, cb)
            CALLS.spawn[#CALLS.spawn + 1] =
                { model = model, spots = spots, options = options }
            STATE.spawn_callback = cb
            if STATE.spawn_accepted ~= true and type(cb) == 'function' then
                -- 真机 custom-vehicles/server/spawn_at_spots.lua:534-536 在拒绝时
                -- 先同步回调 cb(false, reason, 0, {})，然后才 return false；
                -- 两条通道都会让 phone 侧进入同一个 settle。
                pcall(cb, false, STATE.spawn_reason or 'dispatch_rejected', 0, {})
            end
            return STATE.spawn_accepted, STATE.spawn_reason
        end,
        HandleSpawnResult = function(source, citizenid, request_id, ok, net_id, reason)
            CALLS.spawn_results[#CALLS.spawn_results + 1] = {
                source = source, citizenid = citizenid, request_id = request_id,
                ok = ok, net_id = net_id, reason = reason,
            }
        end,
    },
    ['custom-main'] = {
        LogEconomy = function(title, message, color)
            CALLS.logs[#CALLS.logs + 1] = { title = title, message = message, color = color }
        end,
    },
}

-- CfxLua 的 exports 既是函数（注册）又能 exports['res']:Method(...)（调用）。
-- 冒号语法会把代理表当 self 传进来，wrapper 必须吞掉它，否则参数整体错位。
exports = setmetatable({}, {
    __call = function(_, name, fn)
        RESOURCE_EXPORTS[name] = RESOURCE_EXPORTS[name] or {}
        RESOURCE_EXPORTS[name].__export = fn
    end,
    __index = function(_, resource)
        return setmetatable({}, {
            __index = function(_, method)
                return function(_, ...)
                    local handlers = RESOURCE_EXPORTS[resource]
                    local fn = handlers and handlers[method]
                    if type(fn) ~= 'function' then
                        error(('sandbox: missing export %s:%s'):format(
                            tostring(resource), tostring(method)), 2)
                    end
                    return fn(...)
                end
            end,
        })
    end,
})

PhoneMoney = function(value) return tostring(math.floor(tonumber(value) or 0)) end
PhoneNotify = function(source, payload)
    CALLS.notifies[#CALLS.notifies + 1] = { source = source, payload = payload }
end
GetPlayerName = function(source) return 'Tester' end
GetPlayerPed = function(source) return 1 end
GetEntityCoords = function(ped) return { x = 100.0, y = 200.0, z = 30.0 } end
SetTimeout = function(ms, fn) end
MySQL = { Async = { fetchAll = function(...) end } }
json = { decode = function(raw) return {} end }

dofile([[__BANKING_PATH__]])

-- ---------------------------------------------------------------------------
-- 断言辅助
-- ---------------------------------------------------------------------------
local function call_request(source)
    local response
    CALLBACKS['phone:server:requestAiTow'](source, function(res) response = res end)
    expect(type(response) == 'table', 'requestAiTow 必须同步调用 cb')
    return response
end

local function report_spawn_result(source, request_id, ok, net_id, reason)
    local response
    CALLBACKS['phone:server:towSpawnResult'](
        source,
        function(res) response = res end,
        request_id, ok, net_id, reason)
    expect(type(response) == 'table', 'towSpawnResult 必须同步调用 cb')
    return response
end

local function count_where(list, predicate)
    local n = 0
    for _, item in ipairs(list) do
        if predicate(item) then n = n + 1 end
    end
    return n
end

local function count_add(account, amount, reason)
    return count_where(CALLS.add, function(call)
        return call.account == account and call.amount == amount
            and (reason == nil or call.reason == reason)
    end)
end

local function count_reset(key)
    return count_where(CALLS.rate_reset, function(call) return call.key == key end)
end

-- towPending 是文件级 local，闭包 upvalue 是唯一可观测点。失败清理被删掉时，
-- 第二次回报会再次进入 settle（虽然 refunded 兜底让钱只退一次），这里直接
-- 钉住「结算后条目必须消失」。
local function tow_pending_of(callback_name)
    local fn = CALLBACKS[callback_name]
    expect(type(fn) == 'function', 'missing callback ' .. callback_name)
    expect(type(debug) == 'table' and type(debug.getupvalue) == 'function',
        'lua debug.getupvalue 不可用，无法观测 towPending 清理')
    local index = 1
    while true do
        local name, value = debug.getupvalue(fn, index)
        if name == nil then return nil end
        if name == 'towPending' then return value end
        index = index + 1
    end
end
"""


def _run_lua(body: str) -> subprocess.CompletedProcess:
    assert LUA_BIN is not None
    prelude = (
        PRELUDE
        .replace("__BANKING_PATH__", str(BANKING).replace("\\", "/"))
        .replace("__TOW_FEE__", str(TOW_FEE))
        .replace("__TOW_LOCK_MS__", str(TOW_LOCK_MS))
        .replace("__TOW_REFUND_REASON__", TOW_REFUND_REASON)
    )
    with tempfile.NamedTemporaryFile(
        mode="w", suffix=".lua", delete=False, encoding="utf-8"
    ) as handle:
        handle.write(prelude + "\n" + body)
        script = handle.name
    try:
        return subprocess.run(
            [LUA_BIN, script],
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=20,
        )
    finally:
        Path(script).unlink(missing_ok=True)


def _assert_lua(body: str) -> None:
    result = _run_lua(body)
    assert result.returncode == 0, (
        f"lua exit {result.returncode}\n"
        f"--- stdout ---\n{result.stdout}\n"
        f"--- stderr ---\n{result.stderr}"
    )


# ---------------------------------------------------------------------------
# 7 条契约
# ---------------------------------------------------------------------------

def test_insufficient_balance_does_not_debit_or_dispatch():
    """余额 < TOW_FEE：不扣款、不派发，且先过幂等锁。"""
    _assert_lua(r"""
local source = 1
new_player(source, 'CID-TOW-1', EXPECTED.fee - 1)

local response = call_request(source)

expect(response.code ~= 'ok',
    '余额不足必须返回非 ok，实际 code=' .. tostring(response.code))
expect(response.success ~= true, '余额不足不得返回 success=true')
expect(#CALLS.remove == 0,
    '余额不足不得调用 RemoveMoney，实际 ' .. #CALLS.remove .. ' 次')
expect(#CALLS.spawn == 0,
    '余额不足不得派发拖车，实际 ' .. #CALLS.spawn .. ' 次')
expect(#CALLS.rate_window == 1, '受理前必须先过幂等锁')
expect(CALLS.rate_window[1].key == 'phone:tow:CID-TOW-1',
    '幂等锁 key 必须按 citizenid 隔离，实际 ' .. tostring(CALLS.rate_window[1].key))
expect(CALLS.rate_window[1].window_ms == EXPECTED.lock_ms,
    '幂等窗口必须等于 TOW_LOCK_MS，实际 ' ..
    tostring(CALLS.rate_window[1].window_ms))
""")


def test_sufficient_balance_debits_once_and_dispatches():
    """余额充足：恰好扣 1 次、派发 1 次，回执 new_balance 是扣后余额。"""
    _assert_lua(r"""
local source = 2
local citizenid = 'CID-TOW-2'
local start_balance = EXPECTED.fee + 137
local player = new_player(source, citizenid, start_balance)

local response = call_request(source)

expect(response.success == true,
    '余额充足必须成功，实际 code=' .. tostring(response.code))
expect(response.code == 'ok', '余额充足 code 必须为 ok')
expect(#CALLS.remove == 1, '必须恰好扣款 1 次，实际 ' .. #CALLS.remove .. ' 次')

local debit = CALLS.remove[1]
expect(debit.account == 'bank',
    '扣款账户必须是 bank，实际 ' .. tostring(debit.account))
expect(debit.amount == EXPECTED.fee,
    '扣款金额必须等于 TOW_FEE=' .. EXPECTED.fee ..
    '，实际 ' .. tostring(debit.amount))
expect(type(response.request_id) == 'string' and response.request_id ~= '',
    '成功回执必须带 request_id')
expect(debit.reason == 'phone ai tow fee ' .. response.request_id,
    '扣款 reason 必须可追溯到工单，实际 ' .. tostring(debit.reason))

expect(#CALLS.spawn == 1, '必须恰好派发 1 次，实际 ' .. #CALLS.spawn .. ' 次')
local spawn = CALLS.spawn[1]
expect(spawn.model == 'flatbed',
    '派发模型必须是 flatbed，实际 ' .. tostring(spawn.model))
expect(spawn.options.source == source, '派发 options.source 必须是下单玩家')
expect(spawn.options.citizenid == citizenid, '派发 options.citizenid 必须是下单角色')
expect(spawn.options.requestEvent == 'phone:client:towSpawn',
    '派发必须复用 phone:client:towSpawn，实际 ' ..
    tostring(spawn.options.requestEvent))
expect(type(STATE.spawn_callback) == 'function',
    '派发必须把失败回调交给 custom-vehicles')

expect(response.new_balance == start_balance - EXPECTED.fee,
    '回执 new_balance 必须是扣后余额，实际 ' .. tostring(response.new_balance))
expect(player.PlayerData.money.bank == response.new_balance,
    '回执余额必须与服务端 PlayerData 一致')
expect(count_reset('phone:tow:' .. citizenid) == 0,
    '成功路径不得释放幂等锁（窗口内防连点）')
""")


def test_rate_limit_duplicate_does_not_debit_or_dispatch():
    """RateLimitWindow=false：返回 duplicate，不扣款、不派发、不释放既有锁。"""
    _assert_lua(r"""
STATE.rate_window_allowed = false
local source = 3
local citizenid = 'CID-TOW-3'
new_player(source, citizenid, EXPECTED.fee * 4)

local response = call_request(source)

expect(response.success == false, '重复下单不得成功')
expect(response.code == 'duplicate',
    '重复下单 code 必须是 duplicate，实际 ' .. tostring(response.code))
expect(#CALLS.remove == 0,
    '重复下单不得扣款，实际 ' .. #CALLS.remove .. ' 次')
expect(#CALLS.spawn == 0,
    '重复下单不得派发，实际 ' .. #CALLS.spawn .. ' 次')
expect(#CALLS.rate_window == 1, '必须检查一次幂等窗口')
expect(CALLS.rate_window[1].key == 'phone:tow:' .. citizenid,
    '幂等锁 key 必须按 citizenid 隔离')
expect(CALLS.rate_window[1].tokens == 1,
    '幂等窗口必须是单令牌（1 次/窗口），实际 ' ..
    tostring(CALLS.rate_window[1].tokens))
expect(CALLS.rate_window[1].window_ms == EXPECTED.lock_ms,
    '幂等窗口必须等于 TOW_LOCK_MS')
expect(#CALLS.rate_reset == 0,
    'duplicate 不得释放既有锁，否则连点会穿透窗口')
""")


def test_spawn_rejected_refunds_once_with_rollback_reason():
    """SpawnAtSpots 同步拒绝：按 TOW_REFUND_REASON 原路退回 1 次。"""
    _assert_lua(r"""
STATE.spawn_accepted = false
STATE.spawn_reason = 'no_free_spot'
local source = 4
local citizenid = 'CID-TOW-4'
local start_balance = EXPECTED.fee + 50
local player = new_player(source, citizenid, start_balance)

local response = call_request(source)

expect(response.success == false, '派发同步拒绝不得返回成功')
expect(type(response.message) == 'string'
        and response.message:find('已原路退回', 1, true),
    '失败文案必须告知已原路退回，实际 ' .. tostring(response.message))
expect(#CALLS.remove == 1, '失败路径仍应只有一次扣款')
expect(count_add('bank', EXPECTED.fee, EXPECTED.refund_reason) == 1,
    '同步派发失败必须按 TOW_REFUND_REASON 退款 1 次，实际 ' ..
    count_add('bank', EXPECTED.fee, EXPECTED.refund_reason) .. ' 次')
expect(player.PlayerData.money.bank == start_balance,
    '退款后余额必须回到扣款前，实际 ' ..
    tostring(player.PlayerData.money.bank))
expect(#CALLS.spawn == 1, '同步拒绝也必须先尝试派发 1 次')
expect(count_reset('phone:tow:' .. citizenid) == 1,
    '同步失败必须释放幂等锁')
""")


def test_async_spawn_report_refunds_once_and_clears_pending():
    """towSpawnResult(requestId,false)：退 1 次；同请求重复回报不再退。"""
    _assert_lua(r"""
local source = 5
local citizenid = 'CID-TOW-5'
local start_balance = EXPECTED.fee * 3
local player = new_player(source, citizenid, start_balance)

local response = call_request(source)
expect(response.success == true and response.code == 'ok', '前置派发必须成功')
local request_id = response.request_id
expect(type(request_id) == 'string' and request_id ~= '',
    '前置派发必须带 request_id')

local pending = tow_pending_of('phone:server:towSpawnResult')
expect(type(pending) == 'table', '取不到 towPending 私有表，无法钉住清理契约')
expect(type(pending[citizenid]) == 'table',
    '派发受理后必须登记 pending 请求')

local first = report_spawn_result(source, request_id, false, 0, 'client_spawn_failed')
expect(first.success == true, '回报回执固定 success=true')

expect(count_add('bank', EXPECTED.fee, EXPECTED.refund_reason) == 1,
    '客户端异步失败必须退款 1 次，实际 ' ..
    count_add('bank', EXPECTED.fee, EXPECTED.refund_reason) .. ' 次')
expect(player.PlayerData.money.bank == start_balance,
    '退款后余额必须回到扣款前')
expect(pending[citizenid] == nil,
    '失败结算后必须清掉 towPending[citizenid]；否则同一 requestId ' ..
    '会再次进入结算（refunded 兜底只能保证钱不退两次）')

report_spawn_result(source, request_id, false, 0, 'client_spawn_failed')

expect(count_add('bank', EXPECTED.fee, EXPECTED.refund_reason) == 1,
    '同一 requestId 重复回报不得退第二次，实际 ' ..
    count_add('bank', EXPECTED.fee, EXPECTED.refund_reason) .. ' 次')
expect(#CALLS.spawn_results == 2,
    '两次回报都应转给 custom-vehicles:HandleSpawnResult，实际 ' ..
    #CALLS.spawn_results .. ' 次')
expect(player.PlayerData.money.bank == start_balance, '重复回报后余额不得再变')
""")


def test_failure_releases_rate_limit_lock_and_success_keeps_it():
    """失败路径 RateLimitReset 释放锁；成功路径保留锁到窗口结束。"""
    _assert_lua(r"""
-- 失败路径：同步拒绝 → 必须释放锁
STATE.spawn_accepted = false
STATE.spawn_reason = 'no_free_spot'
local fail_source = 6
local fail_citizenid = 'CID-TOW-6'
new_player(fail_source, fail_citizenid, EXPECTED.fee + 10)

local failed = call_request(fail_source)
expect(failed.success == false, '同步拒绝必须返回失败')
expect(#CALLS.rate_window == 1, '必须检查一次幂等窗口')
expect(CALLS.rate_window[1].key == 'phone:tow:' .. fail_citizenid,
    '幂等锁 key 必须按 citizenid 隔离')
expect(count_reset('phone:tow:' .. fail_citizenid) == 1,
    '失败路径必须调用 RateLimitReset 释放幂等锁，实际 ' ..
    count_reset('phone:tow:' .. fail_citizenid) .. ' 次')

-- 成功路径：不得释放锁（窗口内防连点）
STATE.spawn_accepted = true
STATE.spawn_reason = nil
local ok_source = 7
local ok_citizenid = 'CID-TOW-7'
new_player(ok_source, ok_citizenid, EXPECTED.fee + 10)

local accepted = call_request(ok_source)
expect(accepted.success == true, '派发受理必须返回成功')
expect(count_reset('phone:tow:' .. ok_citizenid) == 0,
    '成功路径不得释放幂等锁，否则窗口内可重复下单')
""")


def test_missing_player_or_citizenid_returns_system_unavailable():
    """非玩家 / citizenid 缺失：system_unavailable，未扣款、未派发。"""
    _assert_lua(r"""
-- 非玩家：GetPlayer 返回 nil
local missing = call_request(99)
expect(missing.success == false, '非玩家不得返回成功')
expect(missing.code == 'system_unavailable',
    '非玩家 code 必须是 system_unavailable，实际 ' .. tostring(missing.code))

-- 有玩家但 citizenid 缺失
local source = 8
new_player(source, '', EXPECTED.fee * 2)
local no_citizenid = call_request(source)
expect(no_citizenid.success == false, '无 citizenid 不得返回成功')
expect(no_citizenid.code == 'system_unavailable',
    '无 citizenid code 必须是 system_unavailable，实际 ' ..
    tostring(no_citizenid.code))

expect(#CALLS.remove == 0,
    '前置身份校验失败不得扣款，实际 ' .. #CALLS.remove .. ' 次')
expect(#CALLS.spawn == 0,
    '前置身份校验失败不得派发，实际 ' .. #CALLS.spawn .. ' 次')
""")
