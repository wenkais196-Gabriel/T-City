"""bank_rules_harness.py — 手机/柜台统一转账规则的离线装配（S4 / #435）。

加载顺序刻意与线上一致：

1. FiveM / qb-core 最小桩 + 一个**会记账**的假 MySQL；
2. qb-core 真实的 ``core-framework/server/rate_limit.lua``（冷却的唯一实现）；
3. qb-core 真实的 ``ledger_service.lua``（``_G.Bus.Ledger``）；
4. qb-core 真实的 ``bank_rules_service.lua``（被测的唯一判定）；
5. 手机 ``custom-phone/server/banking.lua`` 或柜台 ``qb-banking/config.lua + server.lua``。

假 MySQL 有两种形状，必须都覆盖：

* ``shape='table'``  —— **真机 oxmysql 的形状**：``MySQL.insert/query/update`` 是
  可调用 table（``lib/MySQL.lua:90``）。此时 S2 的 ``dbFn``（只认 function）会让
  ``Ledger.RecordPair`` 返回 ``db_unavailable``，BankRules 必须走同形状兜底；
* ``shape='function'`` —— S2 单测里的形状：``RecordPair`` 主路径可用。

两条路径写出的两行必须完全同形。测试不模拟 ``OnMoneyChange`` 事件采集
（那是 S2 的测试面），所以 ledger 里只有被测的成对行。
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import textwrap
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
RESOURCES = BASE / "resources"
QB_CORE = RESOURCES / "[qb]" / "qb-core"
PHONE_BANKING = RESOURCES / "[custom]" / "custom-phone" / "server" / "banking.lua"
BANKING_DIR = RESOURCES / "[qb]" / "qb-banking"
BANKING_SERVER = BANKING_DIR / "server.lua"
BANKING_CONFIG = BANKING_DIR / "config.lua"
BANK_RULES = QB_CORE / "server" / "services" / "bank_rules_service.lua"
LEDGER = QB_CORE / "server" / "services" / "ledger_service.lua"
RATE_LIMIT = (RESOURCES / "[standalone]" / "core-framework" / "server" / "rate_limit.lua")

LUA_BIN = shutil.which("lua5.4.exe") or shutil.which("lua5.4") or "lua5.4.exe"

STUBS = r"""
-- ══════════════════════════════════════════════════════════════
-- FiveM / qb-core 最小桩（S4 手机与柜台共用）
-- ══════════════════════════════════════════════════════════════
local Players, Callbacks, ExportFns, Threads = {}, {}, {}, {}
local Handlers, AuditEvents, Notifications = {}, {}, {}

_G.Bus = { RegisterService = function() end }

DB = {
    ledger = {},
    next_id = 1,
    enforce_unique = true,
    players = {},
    statements = {},
    statement_awaits = 0,
    accounts = {},
    offline_credits = {},
    fail_insert = false,
}

function AddEventHandler(name, fn)
    Handlers[name] = Handlers[name] or {}
    table.insert(Handlers[name], fn)
end
function RegisterNetEvent(name, fn) AddEventHandler(name, fn) end
function TriggerEvent(name, ...)
    local list = Handlers[name]
    if not list then return end
    for _, fn in ipairs(list) do fn(...) end
end
function TriggerClientEvent() end
function CreateThread(fn) Threads[#Threads + 1] = fn end
function SetTimeout(_ms, _fn) end
function Wait(_ms) end
Citizen = { CreateThread = CreateThread, Wait = Wait, SetTimeout = SetTimeout }
function GetCurrentResourceName() return 'test' end
function GetInvokingResource() return 'qb-core' end
function GetPlayerName(src) return 'Player' .. tostring(src) end
function GetConvar(_, default) return default end
function vector3(x, y, z) return { x = x, y = y, z = z } end
function print() end
utf8 = utf8 or { len = function(s) return #s end, offset = function(s, n) return n end }

QBCore = {
    Functions = {
        GetPlayer = function(src) return Players[tonumber(src)] end,
        GetPlayers = function()
            local ids = {}
            for id in pairs(Players) do ids[#ids + 1] = id end
            table.sort(ids)
            return ids
        end,
        GetPlayerByCitizenId = function(citizenid)
            for _, player in pairs(Players) do
                if player.PlayerData.citizenid == citizenid then return player end
            end
        end,
        CreateCallback = function(name, fn) Callbacks[name] = fn end,
        CreateUseableItem = function() end,
        GetItemsByName = function() return {} end,
    },
    Commands = { Add = function() end },
    Shared = { Jobs = { police = {}, mayor = {}, ambulance = {} }, Gangs = { cartel = {} } },
    Config = { Money = { MoneyTypes = { cash = true, bank = true }, DontAllowMinus = { 'bank' } } },
}

exports = setmetatable({}, {
    __call = function(_, name, fn) ExportFns[name] = fn end,
    __index = function(_, resource)
        if resource == 'qb-core' then
            local proxy = { GetCoreObject = function() return QBCore end }
            return setmetatable(proxy, {
                __index = function(_, method)
                    if method == 'EconomyAddMoneyOffline' then
                        return function(_, citizenid, moneytype, amount, reason, cb)
                            DB.offline_credits[#DB.offline_credits + 1] = {
                                citizenid = citizenid, moneytype = moneytype,
                                amount = amount, reason = reason,
                            }
                            if cb then cb(true) end
                            return true
                        end
                    end
                    local fns = _G.BankRulesExports
                    local fn = fns and fns[method]
                    if type(fn) == 'function' then
                        return function(_, ...) return fn(...) end
                    end
                    return function() return true end
                end,
            })
        elseif resource == 'core-framework' then
            return {
                RateLimitCooldown = function(_, key, ms, now)
                    return RateLimit.Cooldown(key, ms, now)
                end,
                RateLimitReset = function(_, prefix) return RateLimit.Reset(prefix) end,
            }
        elseif resource == 'custom-main' then
            return {
                LogEconomy = function(_, title, text, _color)
                    AuditEvents[#AuditEvents + 1] = { title = title, text = text }
                end,
            }
        end
        return function() return true end
    end,
})

Lang = { t = function(_, key) return key end }
json = {
    encode = function(value)
        if type(value) ~= 'table' then return tostring(value) end
        local parts = {}
        for key, item in pairs(value) do
            parts[#parts + 1] = ('"%s":"%s"'):format(tostring(key), tostring(item))
        end
        return '{' .. table.concat(parts, ',') .. '}'
    end,
    decode = function(value)
        if type(value) == 'table' then return value end
        local out = {}
        local text = tostring(value or '')
        for key, item in text:gmatch('"([%w_]+)"%s*:%s*"([^"]*)"') do out[key] = item end
        for key, item in text:gmatch('"([%w_]+)"%s*:%s*(%-?%d+%.?%d*)') do out[key] = tonumber(item) end
        return out
    end,
}

-- 手机侧全局：PhoneNotify 是可调用 table（core/notify.lua:136 的真实形状）。
PhoneNotify = setmetatable({}, {
    __call = function(_, targetSrc, notification)
        Notifications[#Notifications + 1] = {
            target = targetSrc, title = notification and notification.title,
            content = notification and notification.content,
        }
    end,
})
function PhoneMoney(value) return tostring(math.floor(tonumber(value) or 0)) end

-- ── 假 MySQL ────────────────────────────────────────────────────
local function trim(text) return (text:gsub('^%s+', ''):gsub('%s+$', '')) end

-- 两种 SQL 都按同一列序写入：layer, citizenid, org_id, amount,
-- direction, balance_after, reason, source_resource, ref。
local function parse_ledger_insert(sql, params)
    local clause = sql:match('[Vv][Aa][Ll][Uu][Ee][Ss](.*)$')
    if not clause then return {} end
    local rows = {}
    local paramIndex = 0
    for rowText in clause:gmatch('%b()') do
        local fields, count = {}, 0
        for raw in rowText:sub(2, -2):gmatch('[^,]+') do
            local field = trim(raw)
            count = count + 1
            if field == '?' then
                paramIndex = paramIndex + 1
                fields[count] = params[paramIndex]
            elseif field:upper() == 'NULL' then
                fields[count] = false
            elseif field:sub(1, 1) == "'" then
                fields[count] = field:sub(2, -2)
            else
                fields[count] = tonumber(field) or field
            end
        end
        local function nullable(value)
            if value == false then return nil end
            return value
        end
        rows[#rows + 1] = {
            layer = fields[1],
            citizenid = nullable(fields[2]),
            org_id = nullable(fields[3]),
            amount = fields[4],
            direction = fields[5],
            balance_after = nullable(fields[6]),
            reason = fields[7],
            source_resource = nullable(fields[8]),
            ref = nullable(fields[9]),
        }
    end
    return rows
end

local function ledger_insert(sql, params, cb)
    local rows = parse_ledger_insert(sql, params)
    local firstId = DB.next_id
    local inserted = 0
    for _, row in ipairs(rows) do
        local duplicate = false
        if DB.enforce_unique and row.ref ~= nil then
            for _, existing in ipairs(DB.ledger) do
                if existing.ref == row.ref then duplicate = true; break end
            end
        end
        if duplicate then
            if not sql:find('INSERT%s+IGNORE') then
                if cb then cb(nil, "Duplicate entry for key 'uniq_ref'") end
                return false
            end
        else
            row.id = DB.next_id
            DB.next_id = DB.next_id + 1
            DB.ledger[#DB.ledger + 1] = row
            inserted = inserted + 1
        end
    end
    local result = { insertId = firstId, affectedRows = inserted }
    if cb then cb(result, nil) end
    return result
end

local function insert_impl(sql, params, cb)
    if DB.fail_insert then
        if cb then cb(nil, '__injected_failure') end
        return nil
    end
    if sql:find('INTO economy_ledger') then
        return ledger_insert(sql, params, cb)
    end
    local result
    if sql:find('INTO bank_statements') then
        DB.statements[#DB.statements + 1] = params
        result = #DB.statements
    elseif sql:find('INTO bank_accounts') then
        local account
        if sql:find('citizenid') then
            account = { citizenid = params[1], account_name = params[2],
                account_balance = params[3], account_type = params[4], users = params[5] }
        else
            account = { account_name = params[1], account_balance = params[2],
                account_type = params[3] }
        end
        DB.accounts[account.account_name] = account
        result = #DB.accounts
    else
        result = 1
    end
    if cb then cb(result, nil) end
    return result
end

local function query_impl(sql, params, cb)
    local rows = {}
    local lower = sql:lower()
    if lower:find('from players', 1, true) and lower:find('phone_number', 1, true) then
        for _, row in ipairs(DB.players) do
            if row.phone_number == params[1] then rows[#rows + 1] = row; break end
        end
    elseif lower:find('economy_ledger', 1, true) and lower:find('where ref in', 1, true) then
        for _, row in ipairs(DB.ledger) do
            if row.ref == params[1] or row.ref == params[2] then
                rows[#rows + 1] = { id = row.id, ref = row.ref }
            end
        end
    elseif lower:find('from bank_statements', 1, true) then
        rows = DB.statements
    elseif lower:find('from bank_accounts', 1, true) then
        for _, account in pairs(DB.accounts) do rows[#rows + 1] = account end
    end
    if cb then cb(rows, nil) end
    return rows
end

local function update_impl(sql, params, cb)
    local affected = 0
    if sql:find('UPDATE economy_ledger') and sql:find('pair_id') then
        local pairId, a, b = params[1], params[2], params[3]
        for _, row in ipairs(DB.ledger) do
            if row.ref == a or row.ref == b then
                row.pair_id = pairId
                affected = affected + 1
            end
        end
    elseif sql:find('account_balance = account_balance %-') then
        local account = DB.accounts[params[2]]
        if account and (params[3] == nil or account.account_balance >= params[3]) then
            account.account_balance = account.account_balance - params[1]
            affected = 1
        end
    elseif sql:find('account_balance = account_balance %+') then
        local account = DB.accounts[params[2]]
        if account then
            account.account_balance = account.account_balance + params[1]
            affected = 1
        end
    else
        affected = 1
    end
    local result = { affectedRows = affected }
    if cb then cb(result, nil) end
    return result
end

local function insert_await(sql, params)
    if sql:find('INTO bank_statements') then
        DB.statement_awaits = DB.statement_awaits + 1
    end
    return insert_impl(sql, params, nil)
end
local function query_await(sql, params) return query_impl(sql, params, nil) end
local function update_await(sql, params) return update_impl(sql, params, nil) end

MYSQL_SHAPE = '__MYSQL_SHAPE__'

local Async = {
    fetchAll = function(sql, params, cb) return query_impl(sql, params, cb) end,
}

if MYSQL_SHAPE == 'function' then
    -- S2 单测形状：dbFn 只认 function，RecordPair 主路径可用。
    MySQL = {
        insert = function(sql, params, cb) return insert_impl(sql, params, cb) end,
        query = function(sql, params, cb) return query_impl(sql, params, cb) end,
        update = function(sql, params, cb) return update_impl(sql, params, cb) end,
        rawExecute = { await = function() return 1 end },
        Async = Async,
    }
else
    -- 真机 oxmysql 形状：可调用 table + `.await` 字段。
    MySQL = {
        insert = setmetatable({ await = insert_await }, {
            __call = function(_, sql, params, cb) return insert_impl(sql, params, cb) end,
        }),
        query = setmetatable({ await = query_await }, {
            __call = function(_, sql, params, cb) return query_impl(sql, params, cb) end,
        }),
        update = setmetatable({ await = update_await }, {
            __call = function(_, sql, params, cb) return update_impl(sql, params, cb) end,
        }),
        rawExecute = { await = function() return 1 end },
        Async = Async,
    }
end

-- ── 测试构造器 ──────────────────────────────────────────────────
function makePlayer(src, citizenid, phone, bank, cash)
    local player = {
        PlayerData = {
            source = src,
            citizenid = citizenid,
            charinfo = { firstname = 'Test', lastname = 'User', phone = phone or tostring(src) },
            money = { cash = cash or 0, bank = bank or 0 },
            job = { name = 'unemployed', isboss = false, grade = { level = 0 } },
            gang = { name = 'none', isboss = false, grade = { level = 0 } },
        },
    }
    player.Functions = {}
    function player.Functions.AddMoney(moneyType, amount, _reason)
        if type(amount) ~= 'number' or amount <= 0 then return false end
        if player.PlayerData.money[moneyType] == nil then return false end
        player.PlayerData.money[moneyType] = player.PlayerData.money[moneyType] + amount
        return true
    end
    function player.Functions.RemoveMoney(moneyType, amount, _reason)
        if type(amount) ~= 'number' or amount <= 0 then return false end
        if player.PlayerData.money[moneyType] == nil then return false end
        if player.PlayerData.money[moneyType] < amount then return false end
        player.PlayerData.money[moneyType] = player.PlayerData.money[moneyType] - amount
        return true
    end
    function player.Functions.GetItemsByName() return {} end
    Players[src] = player
    return player
end

function seedOfflinePlayer(citizenid, phone, firstname, lastname, bank)
    DB.players[#DB.players + 1] = {
        citizenid = citizenid,
        phone_number = phone,
        charinfo = ('{"firstname":"%s","lastname":"%s","phone":"%s"}'):format(
            firstname, lastname, phone),
        money = ('{"cash":0,"bank":%d}'):format(bank or 0),
    }
end

NOW = nil
function setNow(ms) NOW = ms; BankRules._now = function() return NOW end end
function advance(ms) NOW = (NOW or 0) + ms; return NOW end
function configure(overrides) return BankRules.Configure(overrides) end

-- qb-core 服务里有 2s / 60s 的无限后台循环；测试的 Wait 是空实现，
-- 直接把 #Threads 全跑会死循环。只跑目标资源加载之后注册的线程。
TARGET_THREAD_START = 1
function runAllThreads()
    for index = TARGET_THREAD_START, #Threads do
        Threads[index]()
    end
end

function callCallback(name, player, payload)
    local response
    local ok, err = pcall(function()
        Callbacks[name](player.PlayerData.source, function(res) response = res end, payload)
    end)
    if not ok then return { success = false, message = 'handler_error', error = tostring(err) } end
    return response or { success = false, message = 'no_response' }
end

function callPhoneTransfer(fromSrc, toPhone, amount, reason, idempotencyKey)
    local response
    local ok, err = pcall(function()
        Callbacks['phone:server:bankTransfer'](fromSrc, function(res) response = res end,
            toPhone, amount, reason, idempotencyKey)
    end)
    if not ok then return { success = false, message = 'handler_error', error = tostring(err) } end
    return response or { success = false, message = 'no_response' }
end

function callExternal(player, fromAccountName, toCitizenId, amount, idempotencyKey)
    return callCallback('qb-banking:server:externalTransfer', player, {
        fromAccountName = fromAccountName,
        toAccountNumber = toCitizenId,
        amount = amount,
        ref = idempotencyKey,
    })
end

function callWithdraw(player, accountName, amount)
    return callCallback('qb-banking:server:withdraw', player, {
        accountName = accountName, amount = amount,
    })
end

-- ledger 形状：layer|direction|amount|ref 后缀|pair_id|source_resource
function ledgerShape(index)
    local row = DB.ledger[index]
    if not row then return 'nil' end
    local suffix = 'nil'
    if row.ref then
        suffix = row.ref:match('(:out)$') or row.ref:match('(:in)$') or row.ref
    end
    return table.concat({
        tostring(row.layer), tostring(row.direction), tostring(row.amount),
        suffix, tostring(row.pair_id), tostring(row.source_resource),
    }, '|')
end

function ledgerRef(index)
    local row = DB.ledger[index]
    return row and tostring(row.ref) or 'nil'
end

function dumpLedger(prefix)
    for index = 1, #DB.ledger do
        local row = DB.ledger[index]
        emit(prefix .. index, table.concat({
            'layer=' .. tostring(row.layer),
            'direction=' .. tostring(row.direction),
            'amount=' .. tostring(row.amount),
            'reason=' .. tostring(row.reason),
            'ref=' .. tostring(row.ref),
            'pair_id=' .. tostring(row.pair_id),
            'source=' .. tostring(row.source_resource),
            'citizenid=' .. tostring(row.citizenid),
        }, ' '))
    end
end

function emit(key, value) io.write(tostring(key) .. '|' .. tostring(value) .. '\n') end
"""


def _lua_path() -> str:
    return LUA_BIN


def run_lua(
    body: str,
    *,
    target: str = "phone",
    mysql_shape: str = "table",
    phone_source: str | None = None,
    bank_rules_source: str | None = None,
    counter_source: str | None = None,
    run_threads: bool = False,
    timeout: int = 90,
) -> dict[str, str]:
    """装配真实源码 + 假环境，解析 ``KEY|VALUE``。

    ``target='phone'`` 只加载手机 banking.lua；``target='counter'`` 加载
    qb-banking 的 config.lua + server.lua。两边共用同一份 BankRules / Ledger。
    """
    assert target in {"phone", "counter"}, target
    assert mysql_shape in {"table", "function"}, mysql_shape

    parts = [
        STUBS.replace("__MYSQL_SHAPE__", mysql_shape),
        RATE_LIMIT.read_text(encoding="utf-8"),
        LEDGER.read_text(encoding="utf-8"),
        bank_rules_source if bank_rules_source is not None else BANK_RULES.read_text(encoding="utf-8"),
    ]
    if target == "phone":
        parts.append(phone_source if phone_source is not None else PHONE_BANKING.read_text(encoding="utf-8"))
    else:
        # 目标资源的线程从这一条之后开始计数（不碰 qb-core 的后台循环）。
        parts.append("TARGET_THREAD_START = #Threads + 1")
        parts.append(BANKING_CONFIG.read_text(encoding="utf-8"))
        parts.append(counter_source if counter_source is not None else BANKING_SERVER.read_text(encoding="utf-8"))
        if run_threads:
            parts.append("runAllThreads()")
    parts.append(textwrap.dedent(body))

    script = "\n".join(parts)
    handle = tempfile.NamedTemporaryFile(
        mode="w", suffix=".lua", delete=False, encoding="utf-8", newline="\n"
    )
    try:
        handle.write(script)
        handle.close()
        proc = subprocess.run(
            [_lua_path(), handle.name],
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=timeout,
        )
    finally:
        if not handle.closed:
            handle.close()
        os.unlink(handle.name)

    assert proc.returncode == 0, f"Lua 失败：{proc.stderr}\n{proc.stdout}"
    data: dict[str, str] = {}
    for line in proc.stdout.splitlines():
        key, sep, value = line.partition("|")
        if sep:
            data.setdefault(key.strip(), value.strip())
    return data
