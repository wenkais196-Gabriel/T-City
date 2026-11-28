"""S3 / #434 — 市政账户、税改道与宏观快照。

这里加载**真实的** `sink_service.lua`、`city_treasury_service.lua`、
`ledger_service.lua`、`economy_service.lua` 与 `economy_snapshot_service.lua`，
只把 FiveM / MySQL 换成可观测的假实现。假库解析服务真实生成的 SQL，所以
“迁移里的唯一键 / 表名 / 列名改了”会直接让用例红，而不是改一段没人读的字符串。

覆盖：
* 一笔 $1,000 交易税：市政 +800、销毁 200、ledger 有 `bank:out/city:in` 成对行；
* `taxCityRatio = 1.0`：市政 +1,000、销毁 0（同一用例参数化）；
* 同 ref 的市政 Deposit 重放不二次入账；
* 快照生成：`economy_snapshots` 新增一行且字段非零；同周再跑一次是 upsert；
* `/cityfund spend`：非管理员拒绝、管理员扣款 + 审计 + ledger 行；
* 反向注入：把 ratio 强制 0（改真实代码路径）后，“税进市政”用例必须红。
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
SERVICES = QB_CORE / "server" / "services"
LEDGER = SERVICES / "ledger_service.lua"
CITY = SERVICES / "city_treasury_service.lua"
SINK = SERVICES / "sink_service.lua"
ECONOMY = SERVICES / "economy_service.lua"
SNAPSHOT = SERVICES / "economy_snapshot_service.lua"
MANIFEST = QB_CORE / "fxmanifest.lua"
MIGRATION = BASE / "migrations" / "v4.8_city_treasury.sql"
FIXTURE = BASE / "tests" / "fixtures" / "tcity_schema.sql"
CONFIG = QB_CORE / "config.lua"


# ---------------------------------------------------------------------------
# Lua 假环境：FiveM + 会解析真实 SQL 的内存 DB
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
function TriggerEvent(name, ...) return __emit(name, ...) end
function CreateThread(_fn) end
function SetTimeout(_ms, _fn) end
function Wait(_ms) end
Citizen = { CreateThread = CreateThread, Wait = Wait }
function GetCurrentResourceName() return 'qb-core' end
function GetInvokingResource() return 'qb-core' end
function GetPlayerName(src) return 'Player' .. tostring(src) end
function GetResourceState(_name) return 'missing' end
function GetConvar(name, default)
    if name == 'economy_global_multiplier' then return '1.25' end
    return default or ''
end
function GetConvarInt(name, default) return math.floor(tonumber(GetConvar(name, default)) or default or 0) end
function GetConvarFloat(name, default) return tonumber(GetConvar(name, default)) or default or 0 end
function IsDuplicityVersion() return true end
function print(...) end

local __client = {}
function TriggerClientEvent(name, src, data)
    __client[#__client + 1] = { name = name, src = src, data = data }
end
function __last_chat(src)
    for i = #__client, 1, -1 do
        local item = __client[i]
        if item.src == src and item.name == 'chat:addMessage' and item.data and item.data.args then
            return item.data.args[2] or item.data.args[1]
        end
    end
    return nil
end

_G.exports = setmetatable({}, {
    __index = function() return function() return true end end,
    __call = function() return true end,
})

-- ── 唯一金额校验实现（与 qb-core SecurityService 同语义的拒绝式校验）──
_G.Bus = {
    SecurityService = {
        ValidateAmount = function(amount, opts)
            local n = tonumber(amount)
            if not n or n ~= n or n == math.huge or n == -math.huge then return false end
            if n < 0 then return false end
            if n == 0 and not (opts and opts.allowZero) then return false end
            if n > 5000000 then return false end
            return true, n
        end,
    },
}

-- ── QBCore stub ───────────────────────────────────────────────────────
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
        HasPermission = function(src) return _G.__db.admins[src] == true end,
    },
    Config = {
        Economy = {
            taxCityRatio = 0.80,
            cityTaxSinkTypes = { transaction_tax = true, housing_tax = true },
            Sinks = {
                transaction_tax = { enabled = true, rate = 0.05, minAmount = 10000 },
                housing_tax = { enabled = true, rate = 0.005 },
                atm_fee = { enabled = true, rate = 0.02 },
            },
        },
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
        PlayerData = {
            source = src, citizenid = cid, name = 'P' .. tostring(src),
            money = money, metadata = {},
        },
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

-- ── 内存 DB：解析服务真实生成的 SQL ──────────────────────────────────
_G.__db = {
    ledger = {},
    audit = {},
    bank = { city_treasury = 0 },
    snapshots = {},
    next_ledger_id = 1,
    next_audit_id = 1,
    vehicles = 12,
    houses = 7,
    admins = {},
    ledger_inserts = 0,
    audit_inserts = 0,
    snapshot_writes = 0,
}

function __set_ratio(value)
    _G.QBCore.Config.Economy.taxCityRatio = value
end

function __set_city_balance(value)
    _G.__db.bank['city_treasury'] = value
end

function __city_balance()
    return _G.__db.bank['city_treasury'] or 0
end

function __find_ledger(ref)
    for _, row in ipairs(_G.__db.ledger) do
        if row.ref == ref then return row end
    end
    return nil
end

function __ledger_by_layer(layer)
    local out = {}
    for _, row in ipairs(_G.__db.ledger) do
        if row.layer == layer then out[#out + 1] = row end
    end
    return out
end

_G.MySQL = {}

-- 解析 economy_ledger 的 INSERT：`?` 按顺序吃参数，`NULL` 走字面量。
local function rows_from_ledger_sql(sql, params)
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

local function insert_ledger(sql, params, cb)
    local ignore = sql:find('INSERT%s+IGNORE') ~= nil
    local parsed = rows_from_ledger_sql(sql, params)

    -- 非 IGNORE 的多行 INSERT 与真实 InnoDB 一样是整条语句原子：
    -- 任一行撞 ref 就整条失败，不能只插一半。
    if not ignore then
        for _, row in ipairs(parsed) do
            if row.ref and __find_ledger(row.ref) then
                if cb then cb(nil, "Duplicate entry for key 'uniq_ref'") end
                return false
            end
        end
    end

    local firstId = _G.__db.next_ledger_id
    local inserted = 0
    for _, row in ipairs(parsed) do
        if row.ref and __find_ledger(row.ref) then
            -- INSERT IGNORE：重复被静默跳过。
        else
            row.id = _G.__db.next_ledger_id
            _G.__db.next_ledger_id = _G.__db.next_ledger_id + 1
            row.ts = os.date('%Y-%m-%d %H:%M:%S')
            row.pair_id = nil
            table.insert(_G.__db.ledger, row)
            inserted = inserted + 1
        end
    end
    if cb then cb({ insertId = firstId, affectedRows = inserted }, nil) end
    return true
end

function MySQL.insert(sql, params, cb)
    if sql:find('INTO economy_ledger') then
        _G.__db.ledger_inserts = _G.__db.ledger_inserts + 1
        return insert_ledger(sql, params, cb)
    end

    if sql:find('INTO city_treasury_audit') then
        _G.__db.audit_inserts = _G.__db.audit_inserts + 1
        local ref, direction, amount, reason, actor = params[1], params[2], params[3], params[4], params[5]
        if _G.__db.audit[ref] then
            if cb then cb({ insertId = 0, affectedRows = 0 }, nil) end
            return true
        end
        _G.__db.audit[ref] = {
            id = _G.__db.next_audit_id,
            ref = ref, direction = direction, amount = amount,
            reason = reason, actor = actor, balance_after = nil,
        }
        _G.__db.next_audit_id = _G.__db.next_audit_id + 1
        if cb then cb({ insertId = _G.__db.audit[ref].id, affectedRows = 1 }, nil) end
        return true
    end

    if sql:find('INTO economy_snapshots') then
        _G.__db.snapshot_writes = _G.__db.snapshot_writes + 1
        local week = params[1]
        local existed = _G.__db.snapshots[week] ~= nil
        _G.__db.snapshots[week] = {
            week_start = params[1], total_inflow = params[2], total_outflow = params[3],
            total_sink = params[4], vehicle_count = params[5], house_count = params[6],
            global_multiplier = params[7],
        }
        if cb then cb({ insertId = 1, affectedRows = existed and 2 or 1 }, nil) end
        return true
    end

    if cb then cb(nil, 'unhandled insert: ' .. sql:sub(1, 80)) end
    return false
end

function MySQL.update(sql, params, cb)
    if sql:find('UPDATE economy_ledger SET pair_id') then
        local pairId, a, b = params[1], params[2], params[3]
        local affected = 0
        for _, row in ipairs(_G.__db.ledger) do
            if row.ref == a or row.ref == b then
                row.pair_id = pairId
                affected = affected + 1
            end
        end
        if cb then cb({ affectedRows = affected }, nil) end
        return true
    end

    if sql:find('UPDATE city_treasury_audit SET balance_after') then
        local balance, ref = params[1], params[2]
        if _G.__db.audit[ref] then _G.__db.audit[ref].balance_after = balance end
        if cb then cb({ affectedRows = 1 }, nil) end
        return true
    end

    if sql:find('DELETE FROM city_treasury_audit') then
        local ref = params[1]
        local existed = _G.__db.audit[ref]
        _G.__db.audit[ref] = nil
        if cb then cb({ affectedRows = existed and 1 or 0 }, nil) end
        return true
    end

    if sql:find('UPDATE bank_accounts') and sql:find('account_balance = account_balance %+') then
        local amount, name, kind = params[1], params[2], params[3]
        if kind ~= 'city' or _G.__db.bank[name] == nil then
            if cb then cb({ affectedRows = 0 }, nil) end
            return true
        end
        _G.__db.bank[name] = _G.__db.bank[name] + amount
        if cb then cb({ affectedRows = 1 }, nil) end
        return true
    end

    if sql:find('UPDATE bank_accounts') and sql:find('account_balance = account_balance %-') then
        local amount, name, kind, guard = params[1], params[2], params[3], params[4]
        if kind ~= 'city' or _G.__db.bank[name] == nil or _G.__db.bank[name] < guard then
            if cb then cb({ affectedRows = 0 }, nil) end
            return true
        end
        _G.__db.bank[name] = _G.__db.bank[name] - amount
        if cb then cb({ affectedRows = 1 }, nil) end
        return true
    end

    if cb then cb(nil, 'unhandled update: ' .. sql:sub(1, 80)) end
    return false
end

function MySQL.query(sql, params, cb)
    local out = {}

    if sql:find('SUM%(CASE') then
        local since = params[1]
        local inflow, outflow, sink = 0, 0, 0
        for _, row in ipairs(_G.__db.ledger) do
            if row.ts and row.ts >= since then
                if row.direction == 'in' then inflow = inflow + row.amount end
                if row.direction == 'out' then outflow = outflow + row.amount end
                if row.direction == 'out' and type(row.reason) == 'string'
                    and row.reason:sub(1, 5) == 'sink:' then
                    sink = sink + row.amount
                end
            end
        end
        out[1] = { total_inflow = inflow, total_outflow = outflow, total_sink = sink }
    elseif sql:find('FROM player_vehicles') then
        out[1] = { vehicle_count = _G.__db.vehicles, house_count = _G.__db.houses }
    elseif sql:find('FROM city_treasury_audit WHERE ref') then
        local row = _G.__db.audit[params[1]]
        if row then out[1] = { balance_after = row.balance_after } end
    elseif sql:find('FROM bank_accounts') then
        local name, kind = params[1], params[2]
        if _G.__db.bank[name] ~= nil and kind == 'city' then
            out[1] = { account_balance = _G.__db.bank[name] }
        end
    elseif sql:find('FROM economy_ledger WHERE ref IN') then
        for _, row in ipairs(_G.__db.ledger) do
            if row.ref == params[1] or row.ref == params[2] then
                out[#out + 1] = { id = row.id, ref = row.ref }
            end
        end
    elseif sql:find('FROM economy_ledger WHERE ref =') then
        local row = __find_ledger(params[1])
        if row then out[1] = { id = row.id } end
    end

    if cb then cb(out, nil) end
end

-- ── 命令 / 玩家辅助 ───────────────────────────────────────────────────
local __commands = {}
function RegisterCommand(name, handler, restricted)
    __commands[name] = { handler = handler, restricted = restricted }
end
function __run_command(name, src, args)
    local entry = __commands[name]
    if not entry then error('command not registered: ' .. name) end
    entry.handler(src, args, table.concat(args, ' '))
end
"""


def lua_exe() -> str:
    exe = shutil.which("lua5.4") or shutil.which("lua")
    if not exe:
        pytest.skip("lua5.4 不可用")
    return exe


def read(path: Path) -> str:
    if not path.is_file():
        pytest.fail(f"文件不存在：{path}")
    return path.read_text(encoding="utf-8")


def run_lua(body: str, *, sink_source: str | None = None, city_source: str | None = None) -> dict[str, str]:
    parts = [
        LUA_MOCK,
        read(LEDGER),
        read(CITY) if city_source is None else city_source,
        read(ECONOMY),
        read(SINK) if sink_source is None else sink_source,
        read(SNAPSHOT),
        textwrap.dedent(body),
    ]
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
# 税改道：80/20 与 100/0（同一用例参数化）
# ---------------------------------------------------------------------------

@pytest.mark.parametrize(
    "ratio,city_delta,sink_total,pair_rows,ledger_rows",
    [
        (0.80, 800, 200, 2, 3),
        (1.00, 1000, 0, 2, 2),
    ],
)
def test_transaction_tax_split(ratio, city_delta, sink_total, pair_rows, ledger_rows):
    out = run_lua(
        f"""
        __set_ratio({ratio})
        __set_city_balance(5000)
        __make_player(1, 'CID_TAX', {{ bank = 100000, cash = 0, crypto = 0 }})

        -- 税率 5%：20,000 × 5% = 1,000
        local ok, tax = SinkService.ApplyTransactionTax(1, 20000, 'vehicle_sale')
        __say('ok=' .. tostring(ok))
        __say('tax=' .. tostring(tax))
        __say('bank=' .. QBCore.Players[1].PlayerData.money.bank)
        __say('city=' .. __city_balance())
        __say('sink=' .. SinkService.GetTotalSunk())
        __say('skipped=' .. Ledger.Stats().skipped_taxrouted)
        __say('rows=' .. #__db.ledger)

        local pair = 0
        local cityRow, bankRow, sinkRow
        for i, row in ipairs(__db.ledger) do
            if row.pair_id then pair = pair + 1 end
            if row.layer == 'city' and row.direction == 'in' then cityRow = row end
            if row.layer == 'bank' and row.direction == 'out' then
                if type(row.reason) == 'string' and row.reason:sub(1, 5) == 'sink:' then
                    sinkRow = row
                else
                    bankRow = row
                end
            end
            __say('r' .. i .. '=' .. tostring(row.layer) .. ':' .. tostring(row.direction)
                .. ':' .. tostring(row.amount) .. ':' .. tostring(row.ref)
                .. ':' .. tostring(row.pair_id) .. ':' .. tostring(row.reason))
        end
        __say('pair_rows=' .. pair)
        __say('city_rows=' .. #__ledger_by_layer('city'))
        __say('city_amount=' .. tostring(cityRow and cityRow.amount))
        __say('city_pair=' .. tostring(cityRow and cityRow.pair_id))
        __say('bank_amount=' .. tostring(bankRow and bankRow.amount))
        __say('bank_pair=' .. tostring(bankRow and bankRow.pair_id))
        __say('sink_amount=' .. tostring(sinkRow and sinkRow.amount))
        __say('sink_reason=' .. tostring(sinkRow and sinkRow.reason))
        """
    )
    assert out["ok"] == "true"
    assert out["tax"] == "1000"
    assert out["bank"] == "99000"
    assert out["city"] == str(5000 + city_delta)
    assert out["sink"] == str(sink_total)
    assert out["skipped"] == "1", "毛额扣款必须被采集层跳过（否则同笔税两份 bank-out）"
    assert out["rows"] == str(ledger_rows)
    assert out["pair_rows"] == str(pair_rows)
    assert out["city_rows"] == "1"

    # 成对行：bank:out / city:in，金额 = cityShare，pair_id 相同。
    assert out["city_amount"] == str(city_delta)
    assert out["bank_amount"] == str(city_delta)
    assert out["city_pair"] == out["bank_pair"] != "nil", "pair_id 必须相同"

    if sink_total:
        assert out["sink_amount"] == str(sink_total)
        assert out["sink_reason"].startswith("sink:transaction_tax:")
    else:
        assert out["sink_amount"] == "nil"


def test_city_deposit_is_idempotent_by_ref():
    out = run_lua(
        """
        __set_city_balance(1000)
        local City = _G.Bus.CityTreasury
        local first_ok, first_dup
        City.Deposit(250, 'grant', 'dep-1', function(ok, err, info)
            first_ok, first_dup = ok, info and info.duplicate
        end)
        local second_ok, second_dup
        City.Deposit(250, 'grant', 'dep-1', function(ok, err, info)
            second_ok, second_dup = ok, info and info.duplicate
        end)
        __say('first=' .. tostring(first_ok) .. '/' .. tostring(first_dup))
        __say('second=' .. tostring(second_ok) .. '/' .. tostring(second_dup))
        __say('city=' .. __city_balance())
        __say('audit_rows=' .. (function()
            local n = 0
            for _ in pairs(__db.audit) do n = n + 1 end
            return n
        end)())
        """
    )
    assert out["first"] == "true/nil"
    assert out["second"] == "true/true"
    assert out["city"] == "1250", "同 ref 重放不能二次入账"
    assert out["audit_rows"] == "1"


def test_city_deposit_works_when_mysql_is_a_callable_table():
    """真机 oxmysql 的 MySQL.* 是可调用 table（lib/MySQL.lua:90），不是 function。

    #455：`dbFn` 只认 `type(fn) == 'function'` → 真机上市政入账一律 db_unavailable，
    税款只扣了 20%（销毁部分），80% 原路退回，`city_treasury` 永远是 0。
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

        __set_city_balance(1000)
        local City = _G.Bus.CityTreasury
        local ok, err
        City.Deposit(400, 'transaction_tax', 'callable-1', function(o, e) ok, err = o, e end)
        __say('ok=' .. tostring(ok))
        __say('err=' .. tostring(err))
        __say('city=' .. __city_balance())
        """
    )
    assert out["ok"] == "true", out
    assert out["err"] == "nil", out
    assert out["city"] == "1400", "可调用 table 形状下市政必须入账"


# ---------------------------------------------------------------------------
# 快照：一行/周，同周 upsert
# ---------------------------------------------------------------------------

def test_snapshot_is_one_row_per_week_and_upserts():
    out = run_lua(
        """
        __set_ratio(0.80)
        __set_city_balance(0)
        __make_player(1, 'CID_SNAP', { bank = 100000, cash = 0, crypto = 0 })
        SinkService.ApplyTransactionTax(1, 20000, 'vehicle_sale')

        local first_ok, first_snap
        EconomySnapshots.Generate(function(ok, snap) first_ok, first_snap = ok, snap end)
        __say('first_ok=' .. tostring(first_ok))
        __say('week=' .. tostring(first_snap and first_snap.week_start))
        __say('expected_week=' .. (EconomySnapshots.WeekStart(os.time())))
        __say('in=' .. tostring(first_snap and first_snap.total_inflow))
        __say('out=' .. tostring(first_snap and first_snap.total_outflow))
        __say('sink=' .. tostring(first_snap and first_snap.total_sink))
        __say('vehicles=' .. tostring(first_snap and first_snap.vehicle_count))
        __say('houses=' .. tostring(first_snap and first_snap.house_count))
        __say('mult=' .. string.format('%.2f', first_snap and first_snap.global_multiplier or -1))

        local rows_after_first = 0
        for _ in pairs(__db.snapshots) do rows_after_first = rows_after_first + 1 end
        __say('rows_after_first=' .. rows_after_first)

        local second_ok, second_snap
        EconomySnapshots.Generate(function(ok, snap) second_ok, second_snap = ok, snap end)
        local rows_after_second = 0
        for _ in pairs(__db.snapshots) do rows_after_second = rows_after_second + 1 end
        __say('second_ok=' .. tostring(second_ok))
        __say('rows_after_second=' .. rows_after_second)
        __say('writes=' .. __db.snapshot_writes)
        """
    )
    assert out["first_ok"] == "true"
    assert out["week"] == out["expected_week"]
    assert out["in"] == "800"
    assert out["out"] == "1000"
    assert out["sink"] == "200"
    assert out["vehicles"] == "12"
    assert out["houses"] == "7"
    assert out["mult"] == "1.25"
    assert out["rows_after_first"] == "1"
    assert out["second_ok"] == "true"
    assert out["rows_after_second"] == "1", "同 week_start 必须 upsert，不能新增第二行"
    assert out["writes"] == "2"


# ---------------------------------------------------------------------------
# /cityfund spend：非管理员拒绝 / 管理员扣款 + 审计 + ledger
# ---------------------------------------------------------------------------

def test_cityfund_spend_rejects_non_admin_and_allows_admin():
    out = run_lua(
        """
        __set_city_balance(5000)
        __make_player(1, 'CID_PLAYER', { bank = 0, cash = 0, crypto = 0 })
        __make_player(2, 'CID_ADMIN', { bank = 0, cash = 0, crypto = 0 })
        __db.admins[2] = true

        -- 非管理员
        __run_command('cityfund', 1, { 'spend', '300', 'road repair' })
        __say('deny_reply=' .. tostring(__last_chat(1)))
        __say('deny_city=' .. __city_balance())
        __say('deny_audit=' .. (function()
            local n = 0 for _ in pairs(__db.audit) do n = n + 1 end return n
        end)())
        __say('deny_ledger=' .. #__db.ledger)

        -- 管理员
        __run_command('cityfund', 2, { 'spend', '300', 'road repair' })
        __say('allow_reply=' .. tostring(__last_chat(2)))
        __say('allow_city=' .. __city_balance())
        __say('allow_ledger=' .. #__db.ledger)
        local row = __db.ledger[1]
        __say('ledger=' .. tostring(row and row.layer) .. ':' .. tostring(row and row.direction)
            .. ':' .. tostring(row and row.amount) .. ':' .. tostring(row and row.reason))
        for ref, item in pairs(__db.audit) do
            __say('audit=' .. item.direction .. ':' .. item.amount .. ':' .. item.reason
                .. ':' .. tostring(item.actor) .. ':' .. tostring(item.balance_after))
        end

        -- 金额校验拒绝语义
        __run_command('cityfund', 2, { 'spend', '-5', 'bad' })
        __say('negative_city=' .. __city_balance())
        """
    )
    assert "仅管理员" in out["deny_reply"]
    assert out["deny_city"] == "5000"
    assert out["deny_audit"] == "0"
    assert out["deny_ledger"] == "0"
    assert out["allow_city"] == "4700"
    assert out["allow_ledger"] == "1"
    assert out["ledger"] == "city:out:300:cityfund_spend:road repair"
    assert out["audit"] == "out:300:road repair:CID_ADMIN:4700"
    assert out["negative_city"] == "4700", "负数金额必须被 ValidateAmount 拒绝"


def test_cityfund_spend_rejects_insufficient_balance():
    out = run_lua(
        """
        __set_city_balance(100)
        __db.admins[2] = true
        __run_command('cityfund', 2, { 'spend', '300', 'too much' })
        __say('reply=' .. tostring(__last_chat(2)))
        __say('city=' .. __city_balance())
        __say('ledger=' .. #__db.ledger)
        __say('audit=' .. (function()
            local n = 0 for _ in pairs(__db.audit) do n = n + 1 end return n
        end)())
        """
    )
    assert "支出失败" in out["reply"]
    assert out["city"] == "100"
    assert out["ledger"] == "0"
    assert out["audit"] == "0", "余额不足时补偿掉审计 claim，允许以后重试"


# ---------------------------------------------------------------------------
# 反向注入：把 taxCityRatio 强制 0 → “税进市政”必须红
# ---------------------------------------------------------------------------

def test_reverse_forcing_ratio_zero_removes_city_credit():
    """改真实代码路径（不是改假 DB）：把 getTaxCityRatio() 的结果强制 0。

    正向用例 `test_transaction_tax_split[0.8]` 期望市政 +800 / city:in 行；
    这里必须先证明同样的断言在注入后会失败，反向用例才有意义。
    """
    source = read(SINK)
    marker = "local ratio = getTaxCityRatio()"
    assert marker in source, "注入点变了：找不到 ratio 的读取行"
    mutated = source.replace(marker, "local ratio = 0 -- reverse injection", 1)

    out = run_lua(
        """
        __set_ratio(0.80)
        __set_city_balance(5000)
        __make_player(1, 'CID_TAX', { bank = 100000, cash = 0, crypto = 0 })
        SinkService.ApplyTransactionTax(1, 20000, 'vehicle_sale')
        __say('city=' .. __city_balance())
        __say('sink=' .. SinkService.GetTotalSunk())
        __say('city_rows=' .. #__ledger_by_layer('city'))
        __say('rows=' .. #__db.ledger)
        """,
        sink_source=mutated,
    )
    assert out["city"] == "5000", "强制 0 后市政不应增加 → 正向用例的 +800 断言必定红"
    assert out["sink"] == "1000"
    assert out["city_rows"] == "0"
    assert out["rows"] == "1"


# ---------------------------------------------------------------------------
# 静态契约：迁移 / fixture / 接线
# ---------------------------------------------------------------------------

def test_migration_defines_city_treasury_and_snapshot_upsert_key():
    sql = read(MIGRATION)
    assert "enum('shared','job','gang','city')" in sql
    assert "`city_treasury_audit`" in sql
    assert re.search(r"UNIQUE\s+KEY\s+`uniq_ref`\s*\(\s*`ref`\s*\)", sql, re.I)
    assert "uniq_week" in sql and "week_start" in sql
    assert "ON DUPLICATE KEY UPDATE" in sql, "市政账户插入必须幂等且不重置余额"
    # 唯一键补建都要有 information_schema 守卫，才能连跑两次。
    assert sql.count("information_schema.STATISTICS") >= 2
    assert "PREPARE" in sql and "DEALLOCATE PREPARE" in sql


def test_fixture_matches_the_migration():
    fixture = read(FIXTURE)
    assert "enum('shared','job','gang','city')" in fixture
    assert "CREATE TABLE IF NOT EXISTS `city_treasury_audit`" in fixture
    assert re.search(r"UNIQUE\s+KEY\s+`uniq_week`\s*\(\s*`week_start`\s*\)", fixture, re.I)


def test_services_are_wired_and_have_no_new_net_events():
    manifest = read(MANIFEST)
    for entry in (
        "server/services/city_treasury_service.lua",
        "server/services/economy_snapshot_service.lua",
    ):
        assert entry in manifest, f"{entry} 没有在 qb-core fxmanifest 里加载"

    for path in (CITY, SNAPSHOT, SINK):
        source = read(path)
        assert "RegisterNetEvent" not in source, f"{path.name} 不允许新增 net event"
        assert "Citizen.Await" not in source, "服务端闸门禁止新增 Citizen.Await"

    assert "ValidateAmount" in read(CITY), "市政金额入口必须走唯一校验实现"
    config = read(CONFIG)
    assert re.search(r"QBConfig\.Economy\.taxCityRatio\s*=\s*0\.80", config)
