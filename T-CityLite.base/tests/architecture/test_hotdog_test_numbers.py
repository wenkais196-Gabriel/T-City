"""热狗正式班次的数值必须自洽，且设计 $/h 落在中技能带里。

数值定稿见 #476 / docs/plan/jobs-content/13-hotdog-remaining-plan.md 片 E：
单价 40/52/68、押金 250、租金 8/min、计费上限 20 min、起始库存 0/0/0。
这些数字最容易在改的时候只改一半——押金调到 250 却忘了把 max_minutes 从 60 降下来，
玩家做完一轮就发现押金早被扣穿。所以把"能算出来的约束"钉死，让下一次改数值时闸门先说话。

真加载模板表（lua5.4），不靠正则猜：
    deposit >= max_minutes × rate_per_min   （满时长也扣不穿押金）
    grace_sec < max_minutes × 60            （免租期不能长过整个计费期）
    common < rare < exotic，且都是偶数        （成品回收按 0.5 折价，避免出现 $7.5）
    0 < first_customer_ms[0] <= first_customer_ms[1] < interval_ms[1]
    inbound_budget_ms >= 25000（覆盖 40 m 步行）、patience_ms >= 20000（决策窗口）
    三档起始库存 >= 0（正式版还要求恰好为 0：成品只许来自 cook→AddStock）

设计 $/h 单独算（quest_econ 按步长估时看不见 vendor 成交，不能把它塞进 GATED_TIERS）：
    24 单/班 × 均价 50.4（40/40/20 分布）− 20 min × 8 = 1,049.6 → 3,148.8 $/h
    打满 32 单（max_offers_per_session）：32 × 50.4 − 160 = 1,452.8 → 4,358.4 $/h
    断言区间 3,000–4,500，且打满时不许超过 4,500。
"""
from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[2]
REPO = BASE.parent
CONFIG = BASE / "resources/[custom]/custom-quest/config/quests/quest_hotdog.lua"

LUA = shutil.which("lua5.4.exe") or shutil.which("lua5.4")

PROBE = Path(__file__).with_name("fixtures") / "hotdog_numbers_probe.lua"

#: 探针输出顺序（与 fixture 里 table.concat 的顺序一一对应）
KEYS = ["deposit", "rate_per_min", "grace_sec", "max_minutes",
        "price_common", "price_rare", "price_exotic",
        "first_lo", "first_hi", "interval_lo", "interval_hi",
        "inbound_budget_ms", "patience_ms", "max_offers",
        "stock_common", "stock_rare", "stock_exotic"]


def load_numbers(path: Path = CONFIG) -> dict[str, float]:
    """真跑模板表（fixture 探针），返回 KEYS 里的全部数值。"""
    assert LUA, "需要 lua5.4 / lua5.4.exe"
    proc = subprocess.run([LUA, str(PROBE), str(path)],
                          capture_output=True, encoding="utf-8", errors="replace",
                          timeout=60, stdin=subprocess.DEVNULL)
    assert proc.returncode == 0, f"{proc.stdout}\n{proc.stderr}"
    values = [float(x) for x in proc.stdout.split()]
    assert len(values) == len(KEYS), f"探针输出 {len(values)} 个数，期望 {len(KEYS)}：{proc.stdout!r}"
    return dict(zip(KEYS, values))


def check(numbers: dict[str, float]) -> list[str]:
    """把不变量写成纯函数，反向用例好复用。"""
    problems: list[str] = []
    deposit_min = numbers["max_minutes"] * numbers["rate_per_min"]
    if numbers["deposit"] < deposit_min:
        problems.append(f"押金 {numbers['deposit']:.0f} < 满时长租金 {deposit_min:.0f}"
                        f"（max_minutes {numbers['max_minutes']:.0f} × rate {numbers['rate_per_min']:.0f}）")
    if numbers["grace_sec"] >= numbers["max_minutes"] * 60:
        problems.append(f"免租 {numbers['grace_sec']:.0f}s 不短于计费期 {numbers['max_minutes'] * 60:.0f}s")
    prices = [numbers["price_common"], numbers["price_rare"], numbers["price_exotic"]]
    if not prices[0] < prices[1] < prices[2]:
        problems.append(f"单价没有递增：{prices}")
    odd = [p for p in prices if p % 2 != 0]
    if odd:
        problems.append(f"单价必须是偶数（回收按 0.5 折价），这些是奇数：{odd}")
    if not 0 < numbers["first_lo"] <= numbers["first_hi"] < numbers["interval_hi"]:
        problems.append(f"顾客节奏不自洽：第一位 {numbers['first_lo']:.0f}–{numbers['first_hi']:.0f}ms，"
                        f"间隔上界 {numbers['interval_hi']:.0f}ms")
    # 顾客从 25–40 m 外走来：40 m 步行约 29 s，走位预算低于 25 s 会让顾客还没到
    # 报价就过期；决策耐心低于 20 s 则玩家刚看到面板就要做决定。
    if numbers["inbound_budget_ms"] < 25000:
        problems.append(f"走位时间 {numbers['inbound_budget_ms']:.0f}ms < 25000ms"
                        "（覆盖不了 40 m 步行）")
    if numbers["patience_ms"] < 20000:
        problems.append(f"决策耐心 {numbers['patience_ms']:.0f}ms < 20000ms"
                        "（玩家来不及看完报价）")
    stocks = [numbers["stock_common"], numbers["stock_rare"], numbers["stock_exotic"]]
    if any(s < 0 for s in stocks):
        problems.append(f"起始库存不能为负：{stocks}")
    return problems


# ---------------------------------------------------------------------------
# 设计口径：收入来自 vendor 成交，不来自 rewards.money
#
# quest_econ 按「步长 + 奖励」估时，热狗模板的 rewards.money 只有 1 块，算出来会是
# 0.4 分钟 / 几十 $/h —— 把它塞进 GATED_TIERS 只会红出一个假信号。所以 $/h 在这里
# 用成交模型单独算：单数 × 均价 − 租金。
# ---------------------------------------------------------------------------

#: 一班 20 分钟内的设计成交单数（不是硬上限；32 是 max_offers_per_session）
DESIGN_ORDERS = 24
#: 品质分布：40% 普通 / 40% 稀有 / 20% 异域
DESIGN_MIX = {"common": 0.4, "rare": 0.4, "exotic": 0.2}
#: 中技能带（docs/plan/jobs-content/02-design.md §2.2）
DESIGN_BAND = (3000.0, 4500.0)


def design_income(numbers: dict[str, float], orders: float = DESIGN_ORDERS,
                  mix: dict[str, float] = DESIGN_MIX) -> dict[str, float]:
    """按成交模型算一班收入。所有输入都来自模板，分布与单数是设计假设。"""
    prices = {quality: numbers[f"price_{quality}"] for quality in mix}
    avg_price = sum(prices[quality] * mix[quality] for quality in mix)
    minutes = numbers["max_minutes"]
    rent = minutes * numbers["rate_per_min"]
    gross = orders * avg_price
    net = gross - rent
    return {
        "orders": orders,
        "avg_price": avg_price,
        "gross": gross,
        "rent": rent,
        "net": net,
        "per_hour": net / minutes * 60 if minutes > 0 else 0.0,
        "prices": prices,
        "mix": dict(mix),
        "rate_per_min": numbers["rate_per_min"],
        "minutes": minutes,
    }


def describe_income(income: dict[str, float]) -> str:
    """失败时把单价 / 租金 / 分布三个来源都摊开，读者能直接看出是哪一项算错。"""
    mix = income["mix"]
    prices = income["prices"]
    return (
        f"{income['orders']:.0f} 单 × 均价 ${income['avg_price']:.1f}"
        f"（单价 common ${prices['common']:.0f} / rare ${prices['rare']:.0f}"
        f" / exotic ${prices['exotic']:.0f}，分布 "
        f"{mix['common']:.0%}/{mix['rare']:.0%}/{mix['exotic']:.0%}）"
        f" − 租金 ${income['rent']:.0f}"
        f"（${income['rate_per_min']:.0f}/min × {income['minutes']:.0f}min）"
        f" = 净 ${income['net']:.1f} → {income['per_hour']:.1f} $/h"
    )


def design_problems(numbers: dict[str, float], orders: float = DESIGN_ORDERS,
                    mix: dict[str, float] = DESIGN_MIX) -> list[str]:
    """设计 $/h 的约束写成纯函数，反向用例好复用。"""
    problems: list[str] = []

    stocks = [numbers["stock_common"], numbers["stock_rare"], numbers["stock_exotic"]]
    if any(stock != 0 for stock in stocks):
        problems.append(
            f"正式版起始库存必须为 0/0/0（成品只许来自 cook→AddStock），实际 {stocks}")

    lo, hi = DESIGN_BAND
    typical = design_income(numbers, orders, mix)
    if not lo <= typical["per_hour"] <= hi:
        problems.append(
            f"设计 $/h 越带（目标 {lo:.0f}–{hi:.0f}）：{describe_income(typical)}")

    # 打满 max_offers_per_session 时也不许越过上界：上限比均值更容易被忽略。
    ceiling = design_income(numbers, numbers["max_offers"], mix)
    if ceiling["per_hour"] > hi:
        problems.append(
            f"打满 {numbers['max_offers']:.0f} 单时越过 {hi:.0f} $/h："
            f"{describe_income(ceiling)}")
    return problems


def test_hotdog_shift_income_design_rejects_out_of_band_values():
    numbers = load_numbers()
    problems = design_problems(numbers)
    assert not problems, (
        "热狗班次的设计 $/h 不自洽（下面每行已经列出单价 / 租金 / 分布，直接对哪项错了）：\n  "
        + "\n  ".join(problems))


def test_rule_catches_a_price_that_breaks_the_shift_income():
    """反向控制：单价抬到 100 时 24 单/班会冲过 4,500 $/h。"""
    numbers = load_numbers()
    numbers["price_common"] = 100
    problems = design_problems(numbers)
    assert any("设计 $/h 越带" in problem for problem in problems), problems
    assert any(f"{design_income(numbers)['per_hour']:.1f}" in problem for problem in problems)


def test_rule_catches_a_rent_that_breaks_the_shift_income():
    """反向控制：租金抬到 20/min 时 24 单/班会跌破 3,000 $/h。"""
    numbers = load_numbers()
    numbers["rate_per_min"] = 20
    problems = design_problems(numbers)
    assert any("设计 $/h 越带" in problem for problem in problems), problems
    assert any(f"{design_income(numbers)['per_hour']:.1f}" in problem for problem in problems)


def test_rule_catches_a_distribution_that_breaks_the_shift_income():
    """反向控制：40/40/20 若变成全普通，收入会跌破 3,000 $/h —— 分布假设不是摆设。"""
    numbers = load_numbers()
    all_common = {"common": 1.0, "rare": 0.0, "exotic": 0.0}
    problems = design_problems(numbers, mix=all_common)
    assert any("设计 $/h 越带" in problem for problem in problems), problems
    assert any(f"{design_income(numbers, mix=all_common)['per_hour']:.1f}" in problem
               for problem in problems)


def test_hotdog_test_numbers_are_self_consistent():
    problems = check(load_numbers())
    assert not problems, "热狗模板的数值不自洽（改数值时请一起算一遍）：\n  " + "\n  ".join(problems)


def test_rule_catches_a_deposit_that_runs_out():
    """反向控制：押金撑不满计费期必须被抓住。"""
    numbers = load_numbers()
    numbers["deposit"] = numbers["max_minutes"] * numbers["rate_per_min"] - 1
    problems = check(numbers)
    assert any("押金" in problem for problem in problems), problems


def test_rule_catches_fractional_recycle_prices():
    """反向控制：单价是奇数 -> 回收价会出小数，必须被抓住。"""
    numbers = load_numbers()
    numbers["price_rare"] = numbers["price_common"] + 1
    problems = check(numbers)
    assert any("偶数" in problem for problem in problems), problems


def test_rule_catches_an_inbound_budget_that_cannot_cover_40m():
    """反向控制：走位时间压到 25 s 以下 -> 40 m 步行会吃掉整段报价。"""
    numbers = load_numbers()
    numbers["inbound_budget_ms"] = 24999
    problems = check(numbers)
    assert any("走位" in problem for problem in problems), problems


def test_rule_catches_a_patience_window_too_short_to_decide():
    """反向控制：决策耐心压到 20 s 以下 -> 面板刚出现就要做决定。"""
    numbers = load_numbers()
    numbers["patience_ms"] = 19999
    problems = check(numbers)
    assert any("耐心" in problem for problem in problems), problems
