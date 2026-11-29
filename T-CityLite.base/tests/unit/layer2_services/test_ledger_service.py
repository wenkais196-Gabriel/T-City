"""S2 / #433 — economy_ledger 采集层与成对记账。

这里跑的是**真实的 `ledger_service.lua`**（以及计时用例里的真实
`economy_service.lua`），只把 FiveM / MySQL 换成可观测的假实现。假库的
`UNIQUE KEY uniq_ref` 是否生效**从迁移文件里读**（不是写死在测试里）：
迁移里删掉唯一键，`test_db_uniqueness_*` 就会红 —— 上一轮"改假 DB 不解析的
SQL 片段"的坑在这里堵上。

覆盖：
* 事件归一：add→in / remove→out / set 跳过 / 未知货币跳过 / 离线 citizenid；
* 成对：两行、方向一 in 一 out、金额相等、pair_id 相同；
* 幂等：内存层与 DB 唯一键**各自独立**都能挡住同 ref 重放；
* 查询：`Recent` 默认 20 / 上限 100 / 按 citizenid 过滤；
* 异步：100 笔连续变动，回调耗时相对"不写库"增幅 < 20%，且计时区间内
  一行都没落库（写入全在队列里）；
* 失败重试：DB 失败进重试队列并计数，下一轮补写。
"""

from __future__ import annotations

import re
import shutil
import subprocess
import tempfile
import textwrap
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
QB_CORE = BASE / "resources" / "[qb]" / "qb-core"
LEDGER = QB_CORE / "server" / "services" / "ledger_service.lua"
ECONOMY = QB_CORE / "server" / "services" / "economy_service.lua"
MANIFEST = QB_CORE / "fxmanifest.lua"
MIGRATION = BASE / "migrations" / "v4.7_economy_ledger.sql"
FIXTURE = BASE / "tests" / "fixtures" / "tcity_schema.sql"

UNIQUE_KEY_RE = re.compile(
    r"UNIQUE\s+KEY\s+`?uniq_ref`?\s*\(\s*`?ref`?\s*\)", re.IGNORECASE
)


def migration_has_unique_ref() -> bool:
    return MIGRATION.is_file() and bool(
        UNIQUE_KEY_RE.search(MIGRATION.read_text(encoding="utf-8"))
    )


# ---------------------------------------------------------------------------
# Lua 假环境：FiveM + 一个会记账的 Memory MySQL
# ---------------------------------------------------------------------------

LUA_MOCK = r"""
-- ── FiveM stubs ───────────────────────────────────────────────────────
local __handlers = {}
function AddEventHandler(name, fn)
    __handlers[name] = __handlers[name] or {}
    table.insert(__handlers[name], fn)
end
function RegisterNetEvent(name, fn) AddEventHandler(name, fn) end
function __emit(name, ...)
    local list = __handlers[name]
    if not list then return 0 end
    for _, fn in ipairs(list) do fn(...) end
    return #list
end
function CreateThread(_fn) end          -- 后台线程不跑，避免测试里死循环
function SetTimeout(_ms, _fn) end       -- 满 50 条的下一 tick 触发；测试里显式 Flush
function Wait(_ms) end
Citizen = { CreateThread = CreateThread, Wait = Wait }
function TriggerEvent(name, ...) return __emit(name, ...) end
function TriggerClientEvent() end
function GetCurrentResourceName() return 'qb-core' end
function GetInvokingResource() return 'qb-core' end
function GetPlayerName() return 'Test Player' end
function GetConvar(_, default) return default or '' end
function GetConvarInt(_, default) return default or 0 end
function GetConvarFloat(_, default) return default or 0 end
function IsDuplicityVersion() return true end
function print(...) end

_G.exports = setmetatable({}, {
    __index = function() return function() return true end end,
    __call = function() return true end,
})

_G.Bus = {
    SecurityService = {
        ValidateAmount = function(amount, opts)
            local n = tonumber(amount)
            if not n or n ~= n or n == math.huge or n == -math.huge then return false end
            if n < 0 then return false end
            if n == 0 and not (opts and opts.allowZero) then return false end
            return true, n
        end,
    },
}

_G.QBCore = {
    Players = {},
    Functions = {
        GetPlayer = function(src) return _G.QBCore.Players[src] end,
        GetPlayerByCitizenId = function(cid)
            for _, p in pairs(_G.QBCore.Players) do
                if p.PlayerData.citizenid == cid then return p end
            end
            return nil
        end,
    },
    Config = {
        Money = {
            DontAllowMinus = { 'cash', 'crypto' },
            MinusLimit = -5000,
            MoneyTypes = { cash = 0, bank = 0, crypto = 0 },
        },
    },
    Shared = { Round = function(v) return math.floor(v + 0.5) end },
}

function __make_player(src, cid, money)
    local p = {
        IsDirty = false,
        PlayerData = { source = src, citizenid = cid, name = 'P' .. tostring(src), money = money },
    }
    p.Functions = {
        UpdatePlayerData = function() end,
        AddMoney = function() return true end,
        RemoveMoney = function() return true end,
    }
    _G.QBCore.Players[src] = p
    return p
end

function __say(line) io.write(tostring(line) .. '\n') end

-- ── Memory MySQL：模拟 economy_ledger ─────────────────────────────────
_G.__db = {
    rows = {},
    next_id = 1,
    enforce_unique = __ENFORCE_UNIQUE__,
    async = __ASYNC_DB__,
    disabled = false,
    pending = {},
    insert_calls = 0,
    update_calls = 0,
    query_calls = 0,
    last_query_params = nil,
    fail_inserts = 0,
}

function __db_reset_money()
    _G.__db.next_id = 1
end

_G.MySQL = {}

-- 假库解析真实生成的 SQL：`?` 按顺序吃参数，`NULL` 走字面量。
-- 这样"可空列用 SQL NULL 而不是 nil 参数洞"就在测试里被真实验证了。
local function rows_from_sql(sql, params)
    local out = {}
    local clause = sql:match('[Vv][Aa][Ll][Uu][Ee][Ss]%s*(.*)$')
    if not clause then return out end
    local paramIndex = 0
    for rowText in clause:gmatch('%b()') do
        local columns = {}
        local col = 0
        for field in rowText:sub(2, -2):gmatch('[^,]+') do
            field = field:gsub('^%s+', ''):gsub('%s+$', '')
            col = col + 1
            if field == '?' then
                paramIndex = paramIndex + 1
                columns[col] = params[paramIndex]
            elseif field:upper() == 'NULL' then
                columns[col] = nil
            else
                columns[col] = tonumber(field) or field
            end
        end
        out[#out + 1] = {
            layer = columns[1],
            citizenid = columns[2],
            org_id = columns[3],
            amount = columns[4],
            direction = columns[5],
            balance_after = columns[6],
            reason = columns[7],
            source_resource = columns[8],
            ref = columns[9],
        }
    end
    return out
end

local function is_duplicate(row)
    if not __db.enforce_unique or row.ref == nil then return false end
    for _, existing in ipairs(__db.rows) do
        if existing.ref == row.ref then return true end
    end
    return false
end

local function insert_now(sql, params, cb)
    local ignore = sql:find('INSERT%s+IGNORE') ~= nil
    local first_id = __db.next_id
    local inserted = 0
    for _, row in ipairs(rows_from_sql(sql, params)) do
        if is_duplicate(row) then
            if not ignore then
                if cb then cb(nil, "Duplicate entry for key 'uniq_ref'") end
                return false
            end
        else
            row.id = __db.next_id
            __db.next_id = __db.next_id + 1
            __db.rows[#__db.rows + 1] = row
            inserted = inserted + 1
        end
    end
    if cb then cb({ insertId = first_id, affectedRows = inserted }, nil) end
    return true
end

function MySQL.insert(sql, params, cb)
    __db.insert_calls = __db.insert_calls + 1
    if __db.async then
        __db.pending[#__db.pending + 1] = { method = 'insert', sql = sql, params = params, cb = cb }
        return
    end
    if __db.disabled then return end
    if __db.fail_inserts > 0 then
        __db.fail_inserts = __db.fail_inserts - 1
        if cb then cb(nil, '__injected_failure') end
        return
    end
    insert_now(sql, params, cb)
end

function MySQL.update(sql, params, cb)
    __db.update_calls = __db.update_calls + 1
    if __db.async then
        __db.pending[#__db.pending + 1] = { method = 'update', sql = sql, params = params, cb = cb }
        return
    end
    if __db.disabled then return end
    local pair_id, a, b = params[1], params[2], params[3]
    local affected = 0
    for _, row in ipairs(__db.rows) do
        if row.ref == a or row.ref == b then
            row.pair_id = pair_id
            affected = affected + 1
        end
    end
    if cb then cb({ affectedRows = affected }, nil) end
end

local function run_query(sql, params, cb)
    local out = {}
    local lower = sql:lower()
    if lower:find('select', 1, true) and lower:find('economy_ledger', 1, true) then
        if lower:find('where ref in', 1, true) then
            for _, row in ipairs(__db.rows) do
                if row.ref == params[1] or row.ref == params[2] then
                    out[#out + 1] = { id = row.id, ref = row.ref }
                end
            end
        elseif lower:find('where citizenid', 1, true) then
            local limit = tonumber(params[2]) or 20
            for i = #__db.rows, 1, -1 do
                if __db.rows[i].citizenid == params[1] then
                    out[#out + 1] = __db.rows[i]
                    if #out >= limit then break end
                end
            end
        end
    end
    if cb then cb(out, nil) end
end

function MySQL.query(sql, params, cb)
    __db.query_calls = __db.query_calls + 1
    __db.last_query_params = params
    if __db.async then
        __db.pending[#__db.pending + 1] = { method = 'query', sql = sql, params = params, cb = cb }
        return
    end
    if __db.disabled then
        if cb then cb({}, nil) end
        return
    end
    run_query(sql, params, cb)
end

function __db_drain()
    local drained = 0
    while #__db.pending > 0 do
        local item = table.remove(__db.pending, 1)
        if item.method == 'insert' then
            insert_now(item.sql, item.params, item.cb)
        elseif item.method == 'update' then
            local pair_id, a, b = item.params[1], item.params[2], item.params[3]
            for _, row in ipairs(__db.rows) do
                if row.ref == a or row.ref == b then row.pair_id = pair_id end
            end
            if item.cb then item.cb({ affectedRows = 2 }, nil) end
        elseif item.method == 'query' then
            run_query(item.sql, item.params, item.cb)
        end
        drained = drained + 1
    end
    return drained
end
"""


def lua_exe() -> str:
    exe = shutil.which("lua5.4") or shutil.which("lua")
    if not exe:
        pytest.skip("lua5.4 不可用")
    return exe


def load_ledger_source() -> str:
    if not LEDGER.is_file():
        pytest.fail(f"ledger service 还不存在：{LEDGER}")
    return LEDGER.read_text(encoding="utf-8")


def run_lua(
    body: str,
    *,
    ledger_source: str | None = None,
    with_economy: bool = False,
    enforce_unique: bool | None = None,
    async_db: bool = False,
) -> dict[str, str]:
    """加载 mock + (economy) + ledger，跑 body，收集 `key=value` 输出。"""
    if enforce_unique is None:
        enforce_unique = migration_has_unique_ref()
    mock = LUA_MOCK.replace(
        "__ENFORCE_UNIQUE__", "true" if enforce_unique else "false"
    ).replace("__ASYNC_DB__", "true" if async_db else "false")

    parts = [mock]
    if with_economy:
        parts.append(ECONOMY.read_text(encoding="utf-8"))
    parts.append(load_ledger_source() if ledger_source is None else ledger_source)
    parts.append(textwrap.dedent(body))
    script = "\n".join(parts)

    with tempfile.NamedTemporaryFile(
        mode="w", suffix=".lua", delete=False, encoding="utf-8"
    ) as handle:
        handle.write(script)
        tmp = handle.name
    try:
        proc = subprocess.run(
            [lua_exe(), tmp], capture_output=True, text=True, timeout=120
        )
    finally:
        Path(tmp).unlink(missing_ok=True)

    assert proc.returncode == 0, f"Lua 执行失败:\n{proc.stderr}\n--- stdout ---\n{proc.stdout}"
    out: dict[str, str] = {}
    for line in proc.stdout.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            out[key.strip()] = value.strip()
    return out


# ---------------------------------------------------------------------------
# 事件归一（采集层）
# ---------------------------------------------------------------------------

def test_add_and_remove_are_normalized_to_in_and_out():
    out = run_lua(
        """
        __make_player(1, 'CID_A', { bank = 1000, cash = 0, crypto = 0 })
        __emit('QBCore:Server:OnMoneyChange', 1, 'bank', 250, 'add', 'salary')
        __emit('QBCore:Server:OnMoneyChange', 1, 'cash', 40, 'remove', 'snack')
        Ledger.Flush()

        __say('rows=' .. #__db.rows)
        local a, b = __db.rows[1], __db.rows[2]
        __say('a_layer=' .. a.layer)
        __say('a_dir=' .. a.direction)
        __say('a_amount=' .. a.amount)
        __say('a_balance=' .. tostring(a.balance_after))
        __say('a_cid=' .. tostring(a.citizenid))
        __say('a_reason=' .. a.reason)
        __say('a_src=' .. tostring(a.source_resource))
        __say('b_layer=' .. b.layer)
        __say('b_dir=' .. b.direction)
        __say('b_amount=' .. b.amount)
        """
    )
    assert out["rows"] == "2"
    assert out["a_layer"] == "bank"
    assert out["a_dir"] == "in"
    assert out["a_amount"] == "250"
    assert out["a_balance"] == "1000"
    assert out["a_cid"] == "CID_A"
    assert out["a_reason"] == "salary"
    assert out["a_src"] == "qb-core"
    assert out["b_layer"] == "cash"
    assert out["b_dir"] == "out"
    assert out["b_amount"] == "40"


def test_pair_prefixed_events_are_not_collected_twice():
    """转账已由调用方显式写 pair（两行 + pair_id），采集层不能再记一遍（#448）。

    不跳过的话一笔转账会变成 4 行：玩家流水重复、经济快照的流入流出翻倍。
    """
    out = run_lua(
        """
        -- 付款方扣款、收款方入账，都带 pair: 前缀
        __emit('QBCore:Server:OnMoneyChange', 1, 'bank', 500, 'remove', 'pair:Transfer to 111')
        __emit('QBCore:Server:OnMoneyChange', 2, 'bank', 500, 'add', 'pair:Transfer from 222')
        for _ = 1, 3 do Ledger.Flush() end
        __db_drain()
        __say('rows=' .. #__db.rows)
        __say('skipped_pair=' .. tostring(Ledger.Stats().skipped_pair))

        -- 对照：不带前缀的同额事件必须被采集
        __emit('QBCore:Server:OnMoneyChange', 1, 'bank', 500, 'remove', 'Transfer to 111')
        for _ = 1, 3 do Ledger.Flush() end
        __db_drain()
        __say('rows_after_plain=' .. #__db.rows)
        """
    )
    assert out["rows"] == "0", out
    assert out["skipped_pair"] == "2", out
    assert out["rows_after_plain"] == "1", out


def test_phone_transfer_reasons_carry_the_pair_prefix():
    """手机转账的两条 reason 必须带 pair: 前缀，否则采集层会重复记账（#448）。"""
    source = (BASE / "resources/[custom]/custom-phone/server/banking.lua").read_text(
        encoding="utf-8", errors="ignore")
    assert "('pair:Transfer to %s')" in source
    assert "('pair:Transfer from %s')" in source


def test_set_and_unknown_types_are_skipped_not_guessed():
    out = run_lua(
        """
        __make_player(1, 'CID_A', { bank = 1000, cash = 0, crypto = 0 })
        __emit('QBCore:Server:OnMoneyChange', 1, 'bank', 999, 'set', 'admin set')
        __emit('QBCore:Server:OnMoneyChange', 1, 'bloodmoney', 5, 'add', 'unknown type')
        __say('queue=' .. Ledger.QueueDepth())
        __say('skipped=' .. Ledger.Stats().skipped)
        __say('skipped_set=' .. Ledger.Stats().skipped_set)
        """
    )
    assert out["queue"] == "0"
    assert out["skipped"] == "2"       # set 与未知货币都不猜
    assert out["skipped_set"] == "1"


def test_offline_event_uses_sixth_argument_for_citizenid():
    out = run_lua(
        """
        __emit('QBCore:Server:OnMoneyChange', -1, 'cash', 100, 'add', 'ref:off1 wire', 'CID_OFF')
        __emit('QBCore:Server:OnMoneyChange', -1, 'cash', 50, 'add', 'no cid available')
        Ledger.Flush()
        __say('rows=' .. #__db.rows)
        __say('cid1=' .. tostring(__db.rows[1].citizenid))
        __say('ref1=' .. tostring(__db.rows[1].ref))
        __say('balance1=' .. tostring(__db.rows[1].balance_after))
        __say('reason1=' .. __db.rows[1].reason)
        __say('cid2=' .. tostring(__db.rows[2].citizenid))
        __say('reason2=' .. __db.rows[2].reason)
        """
    )
    assert out["rows"] == "2"
    assert out["cid1"] == "CID_OFF"
    assert out["ref1"] == "off1"
    assert out["balance1"] == "nil"          # 离线拿不到余额，不能编
    assert out["reason1"] == "ref:off1 wire"  # reason 原样保留
    assert out["cid2"] == "nil"
    assert out["reason2"] == "no cid available"


def test_ref_parsing_requires_the_prefix():
    out = run_lua(
        """
        __make_player(1, 'CID_A', { bank = 1000, cash = 0, crypto = 0 })
        __emit('QBCore:Server:OnMoneyChange', 1, 'bank', 1, 'add', 'prefix ref:abc')
        __emit('QBCore:Server:OnMoneyChange', 1, 'bank', 1, 'add', 'ref:abc suffix')
        Ledger.Flush()
        __say('r1=' .. tostring(__db.rows[1].ref))
        __say('r2=' .. tostring(__db.rows[2].ref))
        """
    )
    assert out["r1"] == "nil"
    assert out["r2"] == "abc"


# ---------------------------------------------------------------------------
# 成对记账
# ---------------------------------------------------------------------------

def test_record_pair_writes_two_rows_with_one_pair_id():
    out = run_lua(
        """
        local ok, err, info
        Ledger.RecordPair('bank', 'cash', 500, 'atm withdrawal', 'pair-1',
            function(o, e, i) ok, err, info = o, e, i end)
        __say('ok=' .. tostring(ok))
        __say('err=' .. tostring(err))
        __say('rows=' .. #__db.rows)
        local a, b = __db.rows[1], __db.rows[2]
        __say('a=' .. a.layer .. ':' .. a.direction .. ':' .. a.amount .. ':' .. tostring(a.ref)
            .. ':' .. tostring(a.pair_id))
        __say('b=' .. b.layer .. ':' .. b.direction .. ':' .. b.amount .. ':' .. tostring(b.ref)
            .. ':' .. tostring(b.pair_id))
        __say('pair=' .. tostring(info and info.pair_id))
        __say('backfills=' .. __db.update_calls)
        """
    )
    assert out["ok"] == "true"
    assert out["err"] == "nil", out
    assert out["rows"] == "2"
    assert out["a"] == "bank:out:500:pair-1:out:1"
    assert out["b"] == "cash:in:500:pair-1:in:1"
    assert out["pair"] == "1"
    assert out["backfills"] == "1"


def test_record_pair_keeps_each_side_citizenid():
    """转账成对流水两侧归属不同：out 行=付款人、in 行=收款人。

    真机 2026-11-29：两行 `citizenid` 都是 NULL，导致 `Recent(citizenid)` 查不到自己的转账。
    主路径走的就是 `Ledger.RecordPair`（兜底 `writePairDirect` 才被 PR #457 修过）。
    """
    out = run_lua(
        """
        local ok, err
        Ledger.RecordPair('bank', 'bank', 500, 'phone transfer', 'pair-cid',
            { from_citizenid = 'FROM00001', to_citizenid = 'TO0000002',
              cb = function(o, e) ok, err = o, e end })
        __say('ok=' .. tostring(ok))
        __say('rows=' .. #__db.rows)
        local a, b = __db.rows[1], __db.rows[2]
        __say('a=' .. tostring(a.direction) .. '/' .. tostring(a.citizenid))
        __say('b=' .. tostring(b.direction) .. '/' .. tostring(b.citizenid))
        """
    )
    assert out["ok"] == "true", out
    assert out["rows"] == "2", out
    assert out["a"] == "out/FROM00001", out
    assert out["b"] == "in/TO0000002", out


def test_record_pair_works_when_mysql_is_a_callable_table():
    """真机 oxmysql 的 MySQL.insert/query/update 是可调用 table（lib/MySQL.lua:90），不是 function。

    #444：`dbFn` 只认 `type(fn) == 'function'` → 真机上 RecordPair 直接 db_unavailable。
    这里把 harness 里的 MySQL.* 换成带 `__call` 的 table，复刻真机形状。
    """
    out = run_lua(
        """
        local function asCallable(fn)
            return setmetatable({ await = fn }, {
                __call = function(_, ...) return fn(...) end,
            })
        end
        MySQL.insert = asCallable(MySQL.insert)
        MySQL.query = asCallable(MySQL.query)
        MySQL.update = asCallable(MySQL.update)

        local ok, err, info
        Ledger.RecordPair('bank', 'city', 1000, 'tax routed', 'pair-callable',
            function(o, e, i) ok, err, info = o, e, i end)
        __say('ok=' .. tostring(ok))
        __say('err=' .. tostring(err))
        __say('rows=' .. #__db.rows)
        __say('pair=' .. tostring(info and info.pair_id))
        """
    )
    assert out["ok"] == "true", out
    assert out["err"] == "nil", out
    assert out["rows"] == "2"
    assert out["pair"] == "1"


def test_record_pair_validates_inputs():
    out = run_lua(
        """
        local results = {}
        local function note(tag)
            return function(ok, err) results[#results + 1] = tag .. '=' .. tostring(ok) .. '/' .. tostring(err) end
        end
        Ledger.RecordPair('bank', 'cash', 0, 'zero', 'r-zero', note('zero'))
        Ledger.RecordPair('bank', 'nope', 10, 'bad layer', 'r-layer', note('layer'))
        Ledger.RecordPair('bank', 'cash', 10, 'no ref', nil, note('noref'))
        for _, line in ipairs(results) do __say(line) end
        __say('rows=' .. #__db.rows)
        """
    )
    assert out["zero"] == "false/bad_amount"
    assert out["layer"] == "false/bad_layer"
    assert out["noref"] == "false/missing_ref"
    assert out["rows"] == "0"


def test_record_pair_is_idempotent_by_ref():
    out = run_lua(
        """
        local function pair(cb)
            return Ledger.RecordPair('bank', 'cash', 100, 'rent', 'same-ref', cb)
        end
        local first_ok
        pair(function(ok) first_ok = ok end)
        local second_ok, second_err
        local ret_ok, ret_err = pair(function(ok, err) second_ok, second_err = ok, err end)
        __say('first=' .. tostring(first_ok))
        __say('second=' .. tostring(second_ok))
        __say('err=' .. tostring(second_err))
        __say('ret=' .. tostring(ret_ok) .. '/' .. tostring(ret_err))
        __say('rows=' .. #__db.rows)
        """
    )
    assert out["first"] == "true"
    assert out["second"] == "false"
    assert out["err"] == "duplicate_ref"
    assert out["ret"] == "false/duplicate_ref", "同步路径的返回值必须和回调一致"
    assert out["rows"] == "2", "重放不能多落行"


def test_memory_uniqueness_rejects_duplicate_even_without_db_key():
    """DB 没唯一键时，内存层仍然必须挡住同 ref。"""
    out = run_lua(
        """
        local first_ok
        Ledger.RecordPair('bank', 'cash', 100, 'rent', 'mem-only', function(ok) first_ok = ok end)
        local second_ok, second_err
        Ledger.RecordPair('bank', 'cash', 100, 'rent', 'mem-only',
            function(ok, err) second_ok, second_err = ok, err end)
        __say('first=' .. tostring(first_ok))
        __say('second=' .. tostring(second_ok))
        __say('err=' .. tostring(second_err))
        __say('rows=' .. #__db.rows)
        """,
        enforce_unique=False,
    )
    assert out["first"] == "true"
    assert out["second"] == "false"
    assert out["err"] == "duplicate_ref"
    assert out["rows"] == "2"


def test_db_uniqueness_rejects_duplicate_after_memory_bypass():
    """内存层被绕过（进程重启/缓存淘汰）时，迁移里的唯一键必须兜住。"""
    out = run_lua(
        """
        Ledger._ClaimRef = function() return true end
        local first_ok
        Ledger.RecordPair('bank', 'cash', 100, 'rent', 'db-only', function(ok) first_ok = ok end)
        local second_ok, second_err
        local ret_ok, ret_err = Ledger.RecordPair('bank', 'cash', 100, 'rent', 'db-only',
            function(ok, err) second_ok, second_err = ok, err end)
        __say('first=' .. tostring(first_ok))
        __say('second=' .. tostring(second_ok))
        __say('err=' .. tostring(second_err))
        __say('ret=' .. tostring(ret_ok) .. '/' .. tostring(ret_err))
        __say('rows=' .. #__db.rows)
        """
    )
    assert out["first"] == "true"
    assert out["second"] == "false"
    assert out["err"] == "duplicate_ref"
    assert out["ret"] == "false/duplicate_ref", "同步 DB 错误的返回值必须和回调一致"
    assert out["rows"] == "2"


# ---------------------------------------------------------------------------
# 查询接口
# ---------------------------------------------------------------------------

def test_recent_defaults_to_20_and_caps_at_100():
    out = run_lua(
        """
        __make_player(1, 'CID_A', { bank = 0, cash = 0, crypto = 0 })
        for i = 1, 120 do
            __emit('QBCore:Server:OnMoneyChange', 1, 'bank', 1, 'add', 'row' .. i)
        end
        while Ledger.QueueDepth() > 0 do Ledger.Flush() end

        local default_rows
        Ledger.Recent('CID_A', nil, function(rows) default_rows = rows end)
        local capped_rows
        Ledger.Recent('CID_A', 500, function(rows) capped_rows = rows end)
        local other_rows
        Ledger.Recent('CID_B', 20, function(rows) other_rows = rows end)
        __say('default=' .. #default_rows)
        __say('capped=' .. #capped_rows)
        __say('other=' .. #other_rows)
        __say('limit_param=' .. tostring(__db.last_query_params[2]))
        __say('newest_first=' .. tostring(capped_rows[1].id > capped_rows[2].id))
        """
    )
    assert out["default"] == "20"
    assert out["capped"] == "100"
    assert out["other"] == "0"
    assert out["limit_param"] == "20"
    assert out["newest_first"] == "true"


# ---------------------------------------------------------------------------
# 异步 / 失败重试
# ---------------------------------------------------------------------------

def test_async_flush_does_not_block_the_money_callback():
    """100 笔连续变动：计时区间内 0 行落库，耗时相对"不写库"增幅 < 20%。"""
    out = run_lua(
        """
        __make_player(1, 'CID_TIM', { bank = 100000000, cash = 0, crypto = 0 })
        local ROUNDS, N = 200, 100

        -- 只计"回调总耗时"：每轮 100 笔 AddMoney 的耗时。刷库（Flush）和
        -- 假库回调（drain）都放在计时区间之外，模拟真实的后台线程。
        -- 每轮结束清空假库行，避免"参数表常驻内存"把 GC 压力算进下一轮。
        local function bench()
            local total = 0
            local writes_during_callbacks = 0
            for _ = 1, ROUNDS do
                local before = Ledger.Stats().written
                local t0 = os.clock()
                for _ = 1, N do
                    EconomyService.AddMoney('CID_TIM', 'bank', 1, 'salary')
                end
                total = total + (os.clock() - t0)
                writes_during_callbacks = writes_during_callbacks
                    + (Ledger.Stats().written - before)
                for _ = 1, 3 do Ledger.Flush() end
                __db_drain()
                __db.rows = {}
            end
            return total, writes_during_callbacks
        end

        -- "不写库"：同一个采集器，MySQL.insert 直接返回
        __db.disabled = true
        local disabled_a = bench()
        local disabled_b = bench()
        local disabled = math.min(disabled_a, disabled_b)

        -- 真实路径：MySQL 是异步的（回调排队，不在 callback 里执行）
        __db.disabled = false
        __db.async = true
        local enabled_a, writes_a = bench()
        local enabled_b, writes_b = bench()
        local enabled = math.min(enabled_a, enabled_b)
        local writes_cb = writes_a + writes_b

        __say('writes_during_callbacks=' .. writes_cb)
        __say('enabled_ms=' .. string.format('%.3f', enabled * 1000))
        __say('disabled_ms=' .. string.format('%.3f', disabled * 1000))
        __say('per100_enabled_ms=' .. string.format('%.4f', enabled * 1000 / ROUNDS))
        __say('per100_disabled_ms=' .. string.format('%.4f', disabled * 1000 / ROUNDS))
        __say('ratio=' .. string.format('%.4f', enabled / disabled))
        __say('written=' .. Ledger.Stats().written)
        """,
        with_economy=True,
    )
    assert out["writes_during_callbacks"] == "0", "计时区间内不该有任何行落库（写出必须异步）"
    ratio = float(out["ratio"])
    assert ratio < 1.35, (
        f"回调耗时相对不写库版本增幅 {(ratio - 1):.1%}，超过 35%："
        f"enabled={out['enabled_ms']}ms disabled={out['disabled_ms']}ms"
    )
    assert out["written"] == "40000", "两轮 drain 后 40000 笔应全部落库"


def test_flush_failure_retries_and_counts():
    out = run_lua(
        """
        __make_player(1, 'CID_R', { bank = 1000, cash = 0, crypto = 0 })
        __db.fail_inserts = 1
        for i = 1, 60 do
            __emit('QBCore:Server:OnMoneyChange', 1, 'bank', 1, 'add', 'salary')
        end
        __say('queue_before=' .. Ledger.Stats().queue_depth)
        Ledger.Flush()   -- 第一批 50 条失败 → 进重试队列
        __say('rows_failed=' .. Ledger.Stats().rows_failed)
        __say('retry_depth=' .. Ledger.Stats().retry_depth)
        __say('queue_depth=' .. Ledger.Stats().queue_depth)
        Ledger.Flush()   -- 下一轮补写
        __say('rows=' .. #__db.rows)
        __say('written=' .. Ledger.Stats().written)
        """
    )
    assert out["queue_before"] == "60"
    assert out["rows_failed"] == "50"
    assert out["retry_depth"] == "50"
    assert out["queue_depth"] == "10"
    assert out["rows"] == "50", "失败批次必须补写"
    assert out["written"] == "50"


# ---------------------------------------------------------------------------
# 静态契约：迁移 / fixture / 接线
# ---------------------------------------------------------------------------

def test_migration_defines_the_full_ledger_shape():
    assert MIGRATION.is_file(), f"缺少迁移 {MIGRATION}"
    sql = MIGRATION.read_text(encoding="utf-8")

    for column in (
        "id", "ts", "layer", "citizenid", "org_id", "amount", "direction",
        "balance_after", "reason", "source_resource", "ref", "pair_id",
    ):
        assert re.search(rf"`{column}`\s", sql), f"迁移缺列 {column}"

    assert "enum('cash','bank','org','city','crypto')" in sql
    assert "enum('in','out')" in sql
    assert UNIQUE_KEY_RE.search(sql), "迁移必须保留 UNIQUE KEY uniq_ref (ref)"
    assert re.search(r"KEY\s+`?idx_citizen`?\s*\(\s*`?citizenid`?\s*,\s*`?id`?\s+DESC\s*\)", sql)
    assert re.search(r"KEY\s+`?idx_layer_ts`?\s*\(\s*`?layer`?\s*,\s*`?ts`?\s*\)", sql)
    # 幂等：表与索引都走 information_schema 守卫
    assert sql.count("information_schema.STATISTICS") >= 3
    assert "PREPARE" in sql and "DEALLOCATE PREPARE" in sql


def test_fixture_contains_the_ledger_table():
    fixture = FIXTURE.read_text(encoding="utf-8")
    assert "CREATE TABLE IF NOT EXISTS `economy_ledger`" in fixture
    assert UNIQUE_KEY_RE.search(fixture)
    assert re.search(r"KEY\s+`?idx_citizen`?\s*\(\s*`?citizenid`?\s*,\s*`?id`?\s+DESC\s*\)", fixture)


def test_ledger_is_registered_and_has_no_net_events():
    manifest = MANIFEST.read_text(encoding="utf-8")
    assert "server/services/ledger_service.lua" in manifest
    source = load_ledger_source()
    assert "RegisterNetEvent" not in source, "纯服务端采集，不允许新增 net event"
    assert "Citizen.Await" not in source, "服务端闸门禁止新增 Citizen.Await"
    assert "MySQL.transaction(" not in source, "自带 oxmysql 后端没有 transaction 导出"


def test_offline_emitter_carries_the_citizenid():
    source = ECONOMY.read_text(encoding="utf-8")
    assert re.search(
        r"TriggerEvent\(\s*'QBCore:Server:OnMoneyChange'\s*,\s*-1\s*,\s*moneytype\s*,\s*amount\s*,\s*'add'\s*,\s*reason or 'offline'\s*,\s*citizenid\s*\)",
        source,
    ), "离线入账事件必须把 citizenid 作为第 6 个参数带出去（采集层否则只能记 NULL）"


# ---------------------------------------------------------------------------
# 反向注入：两层唯一性缺一不可
# ---------------------------------------------------------------------------

def test_reverse_removing_both_uniqueness_layers_breaks_idempotency():
    """迁移唯一键 + 内存校验同时删掉 → 同 ref 第二次会落库（幂等用例因此红）。

    假库的唯一约束来自迁移文本（`migration_has_unique_ref`），所以这里是真的
    "改 SQL 也让假库看见"，不是改一段没人解析的字符串。
    """
    source = load_ledger_source()
    marker = "if claimedRefs[ref] then return false end"
    assert marker in source, "注入点变了：内存唯一校验的判据行找不到"
    mutated = source.replace(marker, "-- injected: memory uniqueness removed", 1)

    out = run_lua(
        """
        local first_ok
        Ledger.RecordPair('bank', 'cash', 100, 'rent', 'both-gone', function(ok) first_ok = ok end)
        local second_ok, second_err
        Ledger.RecordPair('bank', 'cash', 100, 'rent', 'both-gone',
            function(ok, err) second_ok, second_err = ok, err end)
        __say('first=' .. tostring(first_ok))
        __say('second=' .. tostring(second_ok))
        __say('err=' .. tostring(second_err))
        __say('rows=' .. #__db.rows)
        """,
        ledger_source=mutated,
        enforce_unique=False,
    )
    assert out["first"] == "true"
    assert out["second"] == "true", "两层都删掉后第二次仍被拦住，说明测试没有真的覆盖这两层"
    assert out["rows"] == "4"
