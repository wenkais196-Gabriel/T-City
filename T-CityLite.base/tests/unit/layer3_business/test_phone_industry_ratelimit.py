"""custom-phone #451：产业 App 写动作的限流（sell / hire / upgrade_stock / deposit / withdraw）。

被测单位是 ``server/apps/industry.lua`` 注册进 ``PhoneApps`` 的 ``actions`` 四张表。
用例用 lua5.4 沙箱 **真加载** 该文件，只桩 FiveM / QBCore 边界（``exports`` /
``GetResourceState`` / ``PhoneApps.Register`` / ``Money``），不复制实现逻辑。

限流本身由 ``core-framework`` 的 ``RateLimitCooldown`` 提供（RATE-01：唯一实现），
所以桩里**按真实语义**实现它（上次放行时间 + 冷却比较），而不是恒返回 true —— 否则
用例只能证明「调用了某个导出」，证明不了「第二次会被拒」。

反向注入（预期红，注入点见交付报告）：

* 删掉任一 ``if rateLimited(source, '<action>') then …`` → 对应的「第二次被拒」用例红；
* 把 ``rateLimited`` 里的 ``return allowed == false`` 改成 ``return false`` → 四条全红；
* 把键改成不区分动作（去掉 ``action``）→ 「四个动作互不共享冷却」用例红。

另一个判据同样重要：被限流时**不能触达 custom-industry**（否则限流只是加了一行代码，
DB 开销照样发生）。用例统计 stub 里真实导出被调用的次数来断言这一点。
"""

import shutil
import subprocess
import tempfile
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
INDUSTRY_APP = BASE / "resources" / "[custom]" / "custom-phone" / "server" / "apps" / "industry.lua"

LUA_BIN = shutil.which("lua5.4.exe") or shutil.which("lua5.4")

pytestmark = pytest.mark.skipif(LUA_BIN is None, reason="lua5.4 is not installed")

PRELUDE = r"""
-- 最小 FiveM 沙箱：只提供 industry.lua 在 dofile 时会读的全局。
local NOW = 0                       -- 假时钟（毫秒），用例自己推进
local COOLDOWN = {}                 -- key -> 上次放行时间
local LIMIT_CALLS = {}              -- key -> 被传入的冷却毫秒（最后一次）
local INDUSTRY_CALLS = {
    estimate = 0, sell = 0, hire = 0, withdraw = 0, deposit = 0, snapshot = 0, access = 0,
}
local CORE_AVAILABLE = true
local REGISTERED = nil

local function fail(message) error(message, 2) end
local function expect(cond, message) if not cond then fail(message) end end

-- 真实语义：距离上次放行 < ms 就拒绝，否则记下本次时间并放行。
-- 注意：FiveM 的 `exports['res']:Name(...)` 是**方法调用**，冒号会把 exports 表作为第一个
-- 实参传进来；桩必须同时接受 `(key, ms)` 与 `(自表, key, ms)` 两种形状，否则键会变成表、
-- 冷却永远不生效 —— 这个坑会让整组用例假绿。
local function rate_limit_cooldown(a, b, c)
    local key, ms = a, b
    if type(a) == 'table' then key, ms = b, c end
    if type(key) ~= 'string' or key == '' then return true end
    LIMIT_CALLS[key] = ms
    local last = COOLDOWN[key]
    if last and (NOW - last) < (ms or 0) then return false end
    COOLDOWN[key] = NOW
    return true
end

local INDUSTRY = {
    CanAccessIndustry = function() INDUSTRY_CALLS.access = INDUSTRY_CALLS.access + 1 return true end,
    GetIndustrySnapshot = function()
        INDUSTRY_CALLS.snapshot = INDUSTRY_CALLS.snapshot + 1
        return { orgId = 'org_a', balance = 100000, isBoss = true, gradeName = 'Boss',
                 producedUnits = 10, facility = { label = '厂', level = 1, workstations = 2,
                 workstationCap = 4, stock = 10, stockCap = 100 },
                 demand = { globalRemaining = 10, globalTotal = 10, orgRemaining = 5, orgCap = 5,
                 unitPrice = 25 }, sellable = { maxQty = 2 } }
    end,
    EstimateIndustrySale = function()
        INDUSTRY_CALLS.estimate = INDUSTRY_CALLS.estimate + 1
        return { ok = true, qty = 2, revenue = 50, unitPrice = 25 }
    end,
    SellIndustryStock = function()
        INDUSTRY_CALLS.sell = INDUSTRY_CALLS.sell + 1
        return true, nil, { qty = 2, revenue = 50, unit_price = 25 }
    end,
    HireIndustryWorkstation = function() INDUSTRY_CALLS.hire = INDUSTRY_CALLS.hire + 1 return true, nil, 500, 3 end,
    WithdrawIndustryFunds = function()
        INDUSTRY_CALLS.withdraw = INDUSTRY_CALLS.withdraw + 1
        return true, nil, { amount = 100, net = 80, tax = 20 }
    end,
    -- #430：存款动作同样走导出；限流用例只需要它能成功被调一次。
    DepositIndustryFunds = function()
        INDUSTRY_CALLS.deposit = INDUSTRY_CALLS.deposit + 1
        return true, nil, { amount = 100, balance = 200, created = false }
    end,
}

exports = setmetatable({}, {
    __index = function(_, name)
        if name == 'custom-industry' then return INDUSTRY end
        if name == 'core-framework' then
            if not CORE_AVAILABLE then
                -- 导出不存在的真实形状：索引到 nil 再调用会抛错
                return nil
            end
            return { RateLimitCooldown = rate_limit_cooldown }
        end
        return nil
    end,
})

function GetResourceState(name) return name == 'custom-industry' and 'started' or 'stopped' end
function Money(value) return tostring(value) end
function print(...) end

PhoneApps = { Register = function(meta) REGISTERED = meta end }

-- 用例侧 helpers
local function reset()
    NOW = 0
    COOLDOWN = {}
    LIMIT_CALLS = {}
    INDUSTRY_CALLS = {
        estimate = 0, sell = 0, hire = 0, withdraw = 0, deposit = 0, snapshot = 0, access = 0,
    }
    CORE_AVAILABLE = true
end

local function advance(ms) NOW = NOW + ms end

local function action(name)
    expect(REGISTERED ~= nil, 'PhoneApps.Register 没有被调用')
    local fn = REGISTERED.actions and REGISTERED.actions[name]
    expect(type(fn) == 'function', ('action %s 没有注册'):format(name))
    return fn
end

local CHECKS = {}
local function check(name, fn)
    reset()
    local ok, err = pcall(fn)
    if not ok then
        io.write(('FAIL %s :: %s\n'):format(name, tostring(err)))
        CHECKS[#CHECKS + 1] = { name = name, ok = false }
        return
    end
    io.write(('PASS %s\n'):format(name))
    CHECKS[#CHECKS + 1] = { name = name, ok = true }
end
"""

CHECKS_LUA = r"""
-- ① sell：连发两次，第二次被拒，且第二次没有触达 custom-industry（报价与卖出都不打）
check('sell 连发第二次被拒且不再触达产业导出', function()
    local sell = action('sell')
    local first = sell(1, { orgId = 'org_a', qty = 2 })
    expect(first.ok == true, '第一次 sell 应通过，实际：' .. tostring(first.error))
    local est_after_first, sold_after_first = INDUSTRY_CALLS.estimate, INDUSTRY_CALLS.sell

    local second = sell(1, { orgId = 'org_a', qty = 2 })
    expect(second.ok == false, '第二次 sell 必须被拒')
    expect(second.error == 'rate_limited', '错误码必须是 rate_limited，实际：' .. tostring(second.error))
    expect(type(second.detail) == 'string' and #second.detail > 0, '被限流时必须给玩家一句可读文案')
    expect(INDUSTRY_CALLS.estimate == est_after_first, '被限流时不应再调 EstimateIndustrySale')
    expect(INDUSTRY_CALLS.sell == sold_after_first, '被限流时不应再调 SellIndustryStock')
end)

-- ② 冷却过后可以再次通过（1 秒窗口）
check('sell 冷却窗口过后放行', function()
    local sell = action('sell')
    expect(sell(1, { orgId = 'org_a', qty = 2 }).ok == true, '第一次应通过')
    expect(sell(1, { orgId = 'org_a', qty = 2 }).ok == false, '1 秒内第二次应被拒')
    advance(1000)
    local third = sell(1, { orgId = 'org_a', qty = 2 })
    expect(third.ok == true, '过了冷却窗口应放行，实际：' .. tostring(third.error))
end)

-- ③ 四个动作各自独立的窗口：hire / upgrade_stock 5 秒，withdraw 2 秒
check('四个动作的冷却毫秒数与键名', function()
    local sell, hire, upgrade, deposit, withdraw =
        action('sell'), action('hire'), action('upgrade_stock'), action('deposit'), action('withdraw')
    sell(1, { orgId = 'org_a', qty = 2 })
    hire(1, { orgId = 'org_a' })
    upgrade(1, { orgId = 'org_a' })
    deposit(1, { orgId = 'org_a', amount = 100 })
    withdraw(1, { orgId = 'org_a', amount = 100 })

    expect(LIMIT_CALLS['industry:1:sell'] == 1000,
        'sell 冷却应为 1000ms，实际：' .. tostring(LIMIT_CALLS['industry:1:sell']))
    expect(LIMIT_CALLS['industry:1:hire'] == 5000,
        'hire 冷却应为 5000ms，实际：' .. tostring(LIMIT_CALLS['industry:1:hire']))
    expect(LIMIT_CALLS['industry:1:upgrade_stock'] == 5000,
        'upgrade_stock 冷却应为 5000ms，实际：' .. tostring(LIMIT_CALLS['industry:1:upgrade_stock']))
    expect(LIMIT_CALLS['industry:1:withdraw'] == 2000,
        'withdraw 冷却应为 2000ms，实际：' .. tostring(LIMIT_CALLS['industry:1:withdraw']))
    expect(LIMIT_CALLS['industry:1:deposit'] == 2000,
        'deposit 冷却应为 2000ms（#430 与提现对称），实际：' .. tostring(LIMIT_CALLS['industry:1:deposit']))
end)

-- ④ hire / upgrade_stock / withdraw 同样会被拒（不是只有 sell 接了限流）
check('hire / upgrade_stock / withdraw 连发第二次都被拒', function()
    local hire, upgrade, deposit, withdraw =
        action('hire'), action('upgrade_stock'), action('deposit'), action('withdraw')
    expect(hire(2, { orgId = 'org_a' }).ok == true, 'hire 第一次应通过')
    expect(hire(2, { orgId = 'org_a' }).error == 'rate_limited', 'hire 第二次应被限流')

    expect(upgrade(2, { orgId = 'org_a' }).ok == true, 'upgrade_stock 第一次应通过')
    expect(upgrade(2, { orgId = 'org_a' }).error == 'rate_limited', 'upgrade_stock 第二次应被限流')

    expect(withdraw(2, { orgId = 'org_a', amount = 100 }).ok == true, 'withdraw 第一次应通过')
    expect(withdraw(2, { orgId = 'org_a', amount = 100 }).error == 'rate_limited', 'withdraw 第二次应被限流')

    expect(deposit(2, { orgId = 'org_a', amount = 100 }).ok == true, 'deposit 第一次应通过')
    expect(deposit(2, { orgId = 'org_a', amount = 100 }).error == 'rate_limited', 'deposit 第二次应被限流')
end)

-- ⑤ 不同玩家互不影响（键里有 src）
check('不同玩家的冷却互不影响', function()
    local sell = action('sell')
    expect(sell(3, { orgId = 'org_a', qty = 2 }).ok == true, '玩家 3 第一次应通过')
    expect(sell(4, { orgId = 'org_a', qty = 2 }).ok == true, '玩家 4 的第一次不应被玩家 3 影响')
end)

-- ⑥ 同一玩家的两个动作不共享冷却（键里有 action）
check('同一玩家的 sell 不占用 hire 的窗口', function()
    local sell, hire = action('sell'), action('hire')
    expect(sell(5, { orgId = 'org_a', qty = 2 }).ok == true, 'sell 应通过')
    expect(hire(5, { orgId = 'org_a' }).ok == true, 'sell 之后立刻 hire 不应被拒')
end)

-- ⑦ core-framework 没起：不锁死玩家（可用性优先，安全边界在产业侧）
check('core-framework 缺导出时不锁死玩家', function()
    CORE_AVAILABLE = false
    local sell = action('sell')
    local res = sell(6, { orgId = 'org_a', qty = 2 })
    expect(res.ok == true, '导出缺失时应放行，实际：' .. tostring(res.error))
end)

local failed = 0
for _, entry in ipairs(CHECKS) do if not entry.ok then failed = failed + 1 end end
io.write(('SUMMARY total=%d failed=%d\n'):format(#CHECKS, failed))
if failed > 0 then os.exit(1) end
"""


def _run() -> subprocess.CompletedProcess:
    program = PRELUDE + "\ndofile([[__TARGET__]])\n" + CHECKS_LUA
    program = program.replace("__TARGET__", str(INDUSTRY_APP).replace("\\", "/"))
    with tempfile.TemporaryDirectory() as tmp:
        script = Path(tmp) / "industry_ratelimit_probe.lua"
        script.write_text(program, encoding="utf-8")
        return subprocess.run(
            [LUA_BIN, str(script)],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=60,
        )


def test_industry_actions_are_rate_limited():
    proc = _run()
    assert proc.returncode == 0, f"限流用例失败：\n{proc.stdout}\n{proc.stderr}"
    assert "SUMMARY total=7 failed=0" in proc.stdout, proc.stdout
    assert proc.stdout.count("PASS ") == 7, proc.stdout
