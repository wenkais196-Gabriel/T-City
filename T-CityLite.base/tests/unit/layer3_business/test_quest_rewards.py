"""
test_quest_rewards.py — QuestRewards 统一奖励出口测试

覆盖:
- 优先走 core_economy:TriggerReward
- 网关缺失时回退 Player.Functions.AddMoney
- 不重复发放（网关成功时不再走 fallback）
"""

import os
import subprocess
import tempfile
from pathlib import Path
import pytest


BASE = Path(__file__).resolve().parents[3]
REWARDS_LUA = str(BASE / 'resources' / '[custom]' / 'custom-quest' / 'server' / 'quest_rewards.lua')
ALIASES_LUA = str(BASE / 'resources' / '[standalone]' / 'core-framework' / 'shared' / 'money_aliases.lua')
UTIL_LUA = str(BASE / 'resources' / '[standalone]' / 'core-framework' / 'shared' / 'util.lua')


MOCK = r'''
__gatewayCalls = {}
__moneyCalls = {}
__gateway = {
    TriggerReward = function(_, source, activity, amount, options)
        table.insert(__gatewayCalls, { source = source, activity = activity, amount = amount, options = options })
        return true
    end,
}

_G.QBCore = {
    Functions = {
        GetPlayer = function(src)
            return {
                PlayerData = { citizenid = 'CID_TEST', source = src },
                Functions = {
                    AddMoney = function(account, amount, reason)
                        table.insert(__moneyCalls, { account = account, amount = amount, reason = reason })
                        return true
                    end,
                    AddItem = function() return true end,
                    AddRep = function() return true end,
                },
            }
        end,
    },
}

_G.Config = {
    Quest = {
        Rewards = {
            UseAddScaledMoney = true,
            DefaultAccountType = 'bank',
        },
    },
}

-- S6：money_format.lua 变成只转调 core-framework:FormatMoney 的门面。
-- 桩要同时支持 exports('Name', fn) 注册与 exports['res']:Method(...) 调用；
-- 冒号调用会多传方法表，包装器把它剥掉（与 FiveM 导出调用语义一致）。
__framework = {}
local function __colonSafe(fn)
    return function(self, ...)
        if self == __framework then return fn(...) end
        return fn(self, ...)
    end
end
exports = setmetatable({}, {
    __call = function(_, name, fn) __framework[name] = __colonSafe(fn) end,
    __index = function(_, k)
        if k == 'core-framework' then return __framework end
        if k == 'qb-core' then
            return { GetCoreObject = function() return _G.QBCore end }
        end
        if k == 'core_economy' then return __gateway end
        if k == 'custom-logs' then return nil end
        return {}
    end,
})

IsDuplicityVersion = function() return true end
GetResourceState = function(resource) return resource == 'core-framework' and 'started' or 'stopped' end
GetPlayerName = function() return 'Tester' end
TriggerClientEvent = function() end
RegisterNetEvent = function() end
AddEventHandler = function() end
GetLogisticsBinding = nil
CalculateCargoDamagePenalty = nil
CalculateTimeBonus = nil
__printed = {}
print = function(...)
    local parts = {}
    for i = 1, select('#', ...) do parts[i] = tostring((select(i, ...))) end
    table.insert(__printed, table.concat(parts, ' '))
end
'''


def run_rewards_test(test_code: str) -> dict:
    source = open(REWARDS_LUA, encoding='utf-8').read()
    source = source.replace("exports['qb-core']:GetCoreObject()", "QBCore")
    # 金额别名住在 core-framework/shared/money_aliases.lua（fxmanifest 的
    # shared_scripts 里以 '@core-framework/...' 加载），harness 只抽 server 脚本，
    # 所以要把它一起注入，否则 QuestMoney 是 nil；别名转调 FormatMoney，
    # 所以先加载真实 util.lua。
    util = open(UTIL_LUA, encoding='utf-8').read()
    shared = open(ALIASES_LUA, encoding='utf-8').read()
    script = MOCK + '\n' + util + '\n' + shared + '\n' + source + '\n' + test_code

    with tempfile.NamedTemporaryFile(mode='w', suffix='.lua', delete=False) as f:
        f.write(script)
        tmp = f.name

    try:
        result = subprocess.run(['lua5.4', tmp], capture_output=True, text=True, timeout=10)
        return {'ok': result.returncode == 0, 'stderr': result.stderr}
    finally:
        os.unlink(tmp)


def test_gateway_used_when_available():
    result = run_rewards_test("""
QuestRewards.GrantRewards(1, { money = { min = 1000, max = 1000, type = 'bank' } }, 'quest_test')
assert(#__gatewayCalls == 1, 'core_economy gateway should be called once')
assert(__gatewayCalls[1].amount == 1000, 'gateway amount wrong')
assert(__gatewayCalls[1].options.skipHeat == true, 'quest rewards should skip heat')
assert(#__moneyCalls == 0, 'fallback AddMoney must not run when gateway succeeds')
""")
    assert result['ok'], f"Lua error: {result['stderr']}"


def test_fallback_when_gateway_missing():
    result = run_rewards_test("""
__gateway = nil
QuestRewards.GrantRewards(1, { money = { min = 2500, max = 2500, type = 'cash' } }, 'quest_fallback')
assert(#__gatewayCalls == 0, 'gateway should be unavailable')
assert(#__moneyCalls == 1, 'fallback AddMoney should run once')
assert(__moneyCalls[1].account == 'cash', 'fallback account wrong')
assert(__moneyCalls[1].amount == 2500, 'fallback amount wrong')
""")
    assert result['ok'], f"Lua error: {result['stderr']}"


def test_dynamic_rewards_are_settled_elsewhere_not_granted_here():
    """S5b：bus 的 6 行账单由 bus_shift 发放；模板里的静态 rewards 只是估算输入，
    声明 dynamic=true 后 QuestRewards 不能再发一次。"""
    result = run_rewards_test("""
QuestRewards.GrantRewards(1, {
    dynamic = true,
    money = { min = 500, max = 500, type = 'bank' },
    rep = { bus = 25 },
}, 'bus_v1_city')
assert(#__gatewayCalls == 0, 'dynamic rewards must not hit the economy gateway')
assert(#__moneyCalls == 0, 'dynamic rewards must not call AddMoney')
""")
    assert result['ok'], f"Lua error: {result['stderr']}"


def test_payout_audit_catches_a_run_that_cannot_be_verified():
    """发奖必须留一行控制台审计：奖励只往 Discord webhook 走，没配 webhook 时
    本地根本没法核对"给玩家发了多少"。"""
    result = run_rewards_test("""
QuestRewards.GrantRewards(1, { money = { min = 1000, max = 1000, type = 'bank' } }, 'quest_test')
local found = false
for _, line in ipairs(__printed) do
    if line:find('quest_test', 1, true) and line:find('1000', 1, true) then found = true end
end
assert(found, 'payout must be logged with quest id and amount')
""")
    assert result['ok'], f"Lua error: {result['stderr']}"
