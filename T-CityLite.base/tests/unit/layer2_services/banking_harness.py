"""banking_harness.py — qb-banking 资金回调的离线 Lua 装配。

为什么用「真源码 + 假运行环境」而不是只读文本断言：授权漏洞和返回值漏洞都是
**行为**问题（同样的 SQL 文本可以既安全又不安全），必须让回调真的跑一遍。
这里加载：

1. FiveM / qb-core 的最小桩（Players / Callbacks / MySQL / exports / json）；
2. qb-core 真实的 ``server/services/security_service.lua``（``ValidateAmount`` 的唯一实现），
   并把它注入 ``_G.Security`` —— 跨资源 ``_G`` 不共享，测试里显式模拟「同进程可达」；
3. qb-banking 的 ``config.lua`` 与 ``server.lua``；
4. 每个用例自己的 Lua 脚本体（``KEY|VALUE`` 输出）。

假 DB 同时维护 ``DB.accounts``（库）与 qb-banking 的 ``Accounts``（内存），
余额守卫用例靠两者分叉来证明「库拒绝时内存不能被改」。
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
from pathlib import Path

#: T-CityLite.base（本文件在 tests/unit/layer2_services/ 下）
BASE = Path(__file__).resolve().parents[3]
RESOURCES = BASE / "resources"
BANKING_DIR = RESOURCES / "[qb]" / "qb-banking"
SERVER_LUA = BANKING_DIR / "server.lua"
CONFIG_LUA = BANKING_DIR / "config.lua"
SECURITY_LUA = RESOURCES / "[qb]" / "qb-core" / "server" / "services" / "security_service.lua"
BANK_RULES_LUA = RESOURCES / "[qb]" / "qb-core" / "server" / "services" / "bank_rules_service.lua"

#: Windows 上裸 ``lua5.4`` 可能被 ShellExecute 当成“.4 文档”弹窗并阻塞；
#: 优先带扩展名，非 Windows 再退回无扩展名的 lua5.4。
LUA_BIN = shutil.which("lua5.4.exe") or shutil.which("lua5.4") or "lua5.4.exe"

STUBS = r"""
-- ══════════════════════════════════════════════════════════════
-- FiveM / qb-core 离线桩：只实现 qb-banking 用到的表面
-- ══════════════════════════════════════════════════════════════
local Players, Callbacks, ExportFns, AuditEvents = {}, {}, {}, {}
local Threads = {}
DB = { accounts = {}, statements = {}, ledger = {}, fail_update = false, fail_insert = false }

QBCore = {
    Functions = {
        GetPlayer = function(src) return Players[tonumber(src)] end,
        GetPlayerByCitizenId = function(cid)
            for _, p in pairs(Players) do
                if p.PlayerData.citizenid == cid then return p end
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
    __index = function(_, name)
        if name == 'qb-core' then
            -- 真实 BankRules 的导出在 _G.BankRulesExports；这里按方法名转发，
            -- 与线上 `exports['qb-core']:BankRulesCanTransfer(...)` 同形。
            return setmetatable({ GetCoreObject = function() return QBCore end }, {
                __index = function(_, method)
                    local fns = _G.BankRulesExports
                    local fn = fns and fns[method]
                    if type(fn) == 'function' then
                        return function(_, ...) return fn(...) end
                    end
                    return function() return true end
                end,
            })
        elseif name == 'core-framework' then
            -- BankRules 的冷却委派给 owner；现有守卫用例不测冷却，直接放行。
            return { RateLimitCooldown = function(_, _key, _ms, _now) return true end }
        end
        return function() return true end
    end,
})

Lang = { t = function(_, key) return key end }
json = {
    encode = function(value)
        if type(value) ~= 'table' then return tostring(value) end
        local parts = {}
        for _, item in ipairs(value) do parts[#parts + 1] = '"' .. tostring(item) .. '"' end
        return '[' .. table.concat(parts, ',') .. ']'
    end,
    decode = function(value)
        if type(value) == 'table' then return value end
        local out = {}
        for item in tostring(value or ''):gmatch('"([^"]*)"') do out[#out + 1] = item end
        return out
    end,
}

GetConvar = function(_, default) return default end
GetCurrentResourceName = function() return 'qb-banking' end
CreateThread = function(fn) Threads[#Threads + 1] = fn end
AddEventHandler = function() end
RegisterNetEvent = function() end
TriggerClientEvent = function() end
TriggerEvent = function(name, ...) AuditEvents[#AuditEvents + 1] = { name = name, args = { ... } } end
GetPlayerName = function(src) return 'Player' .. tostring(src) end
vector3 = function(x, y, z) return { x = x, y = y, z = z } end
print = function() end

MySQL = {
    query = {
        await = function(sql)
            if sql:find('FROM bank_accounts') then
                local rows = {}
                for _, account in pairs(DB.accounts) do rows[#rows + 1] = account end
                return rows
            end
            return {}
        end,
    },
    insert = setmetatable({
        await = function(sql, params)
            if DB.fail_insert then return nil end
            if sql:find('INTO bank_accounts') then
                local account
                if sql:find('citizenid') then
                    account = { citizenid = params[1], account_name = params[2], account_balance = params[3], account_type = params[4], users = params[5] }
                else
                    account = { account_name = params[1], account_balance = params[2], account_type = params[3] }
                end
                DB.accounts[account.account_name] = account
                return #DB.accounts
            elseif sql:find('INTO bank_statements') then
                DB.statements[#DB.statements + 1] = params
                return #DB.statements
            elseif sql:find('INTO economy_ledger') then
                -- BankRules 的兜底两行 INSERT：参数顺序 amount, reason, ref ×2
                DB.ledger[#DB.ledger + 1] = { amount = params[1], direction = 'out', reason = params[2], ref = params[3] }
                DB.ledger[#DB.ledger + 1] = { amount = params[4], direction = 'in', reason = params[5], ref = params[6] }
                return { insertId = #DB.ledger - 1, affectedRows = 2 }
            end
            return 1
        end,
    }, {
        -- 真机 oxmysql 的 MySQL.insert 是可调用 table（lib/MySQL.lua:90）；
        -- 回调形式必须可用，否则 qb-banking 的异步流水写入只会走 pcall 失败分支。
        __call = function(self, sql, params, cb)
            local result = self.await(sql, params)
            if cb then cb(result, result and nil or 'insert_failed') end
            return result
        end,
    }),
    update = {
        await = function(sql, params)
            if DB.fail_update then return 0 end
            if sql:find('account_balance = account_balance %-') then
                local account = DB.accounts[params[2]]
                if not account then return 0 end
                if params[3] ~= nil and account.account_balance < params[3] then return 0 end
                account.account_balance = account.account_balance - params[1]
                return 1
            elseif sql:find('account_balance = account_balance %+') then
                local account = DB.accounts[params[2]]
                if not account then return 0 end
                account.account_balance = account.account_balance + params[1]
                return 1
            end
            return 1
        end,
    },
    rawExecute = { await = function() return 1 end },
}

-- ── 测试用构造器 ───────────────────────────────────────────────
function makePlayer(src, citizenid, jobName, isBoss, gangName, gangBoss, cash, bank)
    local player = {
        PlayerData = {
            source = src,
            citizenid = citizenid,
            charinfo = { firstname = 'Test', lastname = 'User' },
            money = { cash = cash or 0, bank = bank or 0 },
            job = { name = jobName or 'unemployed', isboss = isBoss == true, grade = { level = 0 } },
            gang = { name = gangName or 'none', isboss = gangBoss == true, grade = { level = 0 } },
        },
        failRemove = false,
        failAdd = false,
    }
    player.Functions = {}
    function player.Functions.AddMoney(moneyType, amount, reason)
        if player.failAdd then error('mock AddMoney failure: ' .. tostring(moneyType)) end
        if type(amount) ~= 'number' or amount ~= amount or amount <= 0 then return false end
        if amount > 5000000 then return false end -- qb-core 的 Security.ValidateAmount 单笔上限
        if player.PlayerData.money[moneyType] == nil then return false end
        player.PlayerData.money[moneyType] = player.PlayerData.money[moneyType] + amount
        return true
    end
    function player.Functions.RemoveMoney(moneyType, amount, reason)
        if player.failRemove then return false end
        if type(amount) ~= 'number' or amount ~= amount or amount <= 0 then return false end
        if amount > 5000000 then return false end -- qb-core 的 Security.ValidateAmount 单笔上限
        if player.PlayerData.money[moneyType] == nil then return false end
        if player.PlayerData.money[moneyType] < amount then return false end
        player.PlayerData.money[moneyType] = player.PlayerData.money[moneyType] - amount
        return true
    end
    function player.Functions.GetItemsByName() return {} end
    Players[src] = player
    return player
end

function seedJob(accountName, balance) ExportFns.CreateJobAccount(accountName, balance) end
function seedGang(accountName, balance) ExportFns.CreateGangAccount(accountName, balance) end
function seedShared(ownerSrc, accountName, balance, users)
    ExportFns.CreatePlayerAccount(ownerSrc, accountName, balance, json.encode(users or {}))
end
function memBalance(accountName) return ExportFns.GetAccountBalance(accountName) end
function dbBalance(accountName)
    local account = DB.accounts[accountName]
    return account and account.account_balance or nil
end

function callCallback(name, player, payload)
    local response
    local ok, err = pcall(function()
        Callbacks[name](player.PlayerData.source, function(res) response = res end, payload)
    end)
    if not ok then return { success = false, message = 'handler_error', error = tostring(err) } end
    return response or { success = false, message = 'no_response' }
end

function callWithdraw(player, accountName, amount)
    return callCallback('qb-banking:server:withdraw', player, { accountName = accountName, amount = amount })
end
function callDeposit(player, accountName, amount)
    return callCallback('qb-banking:server:deposit', player, { accountName = accountName, amount = amount })
end
function callInternal(player, fromAccountName, toAccountName, amount)
    return callCallback('qb-banking:server:internalTransfer', player, {
        fromAccountName = fromAccountName, toAccountName = toAccountName, amount = amount,
    })
end
function callExternal(player, fromAccountName, toCitizenId, amount)
    return callCallback('qb-banking:server:externalTransfer', player, {
        fromAccountName = fromAccountName, toAccountNumber = toCitizenId, amount = amount,
    })
end

function auditCount(title)
    local count = 0
    for _, event in ipairs(AuditEvents) do
        if event.name == 'qb-log:server:CreateLog' and event.args[2] == title then count = count + 1 end
    end
    return count
end

function emit(key, value) io.write(tostring(key) .. '|' .. tostring(value) .. '\n') end
"""


def run_banking(body: str, timeout: int = 60, inject_security: bool = True) -> dict[str, str]:
    """拼装「桩 → 真 SecurityService → 真 config/server → body」并解析 KEY|VALUE。

    ``inject_security=False`` 用来验证跨资源线上路径的兜底校验：此时 ``_G.Security``
    不注入（模拟 FiveM 里 qb-banking 看不到 qb-core 的 Bus）。
    """
    security_injection = (
        "_G.Security = _G.Bus and _G.Bus.SecurityService\n"
        if inject_security
        else "_G.Bus = nil -- 模拟跨资源：qb-banking 看不到 qb-core 的 Bus\n"
    )
    script = (
        STUBS
        + "\n"
        + SECURITY_LUA.read_text(encoding="utf-8")
        + "\n"
        + security_injection
        + BANK_RULES_LUA.read_text(encoding="utf-8")
        + "\n"
        + CONFIG_LUA.read_text(encoding="utf-8")
        + "\n"
        + SERVER_LUA.read_text(encoding="utf-8")
        + "\n"
        + body
    )
    handle = tempfile.NamedTemporaryFile(
        mode="w", suffix=".lua", delete=False, encoding="utf-8", newline="\n"
    )
    try:
        handle.write(script)
        handle.close()
        proc = subprocess.run(
            [LUA_BIN, handle.name],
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
