#!/usr/bin/env python3
"""产业 × 犯罪双轨闭环的数值模型（形状模型，不是基线）。

用途：给「前台上限 CapRatio / 边际费率档位 / 警匪冷却倍率」定值。
所有输入抄自仓库配置，每条都标了来源；输出只用于选参数，不进 CI。

为什么不驱动真 Lua：本模型描述的是**尚未实现**的规则（`industry_laundry` 还不存在），
没有可驱动的实现。S2 合并后，同一组参数要改用
`tests/unit/layer3_business/industry_harness.py` 的装配链跑真代码复算一遍；
在那之前，本文件的结论只能当「看形状」，不能当基线。

判据（改任何输入都要重跑本文件，并在 PR 正文贴新表）：
  1. 峰值小时覆盖率落在 85%–100%；
  2. 6 名罪犯的帮派在 10 天阶段覆盖率 85%–95%（留扩张压力，但不第一周卡死）；
  3. 休闲玩家有效税率 < 20%、重度 > 28%；
  4. 警匪比变化只改「机会数」，不改单次面额。

Run: ``python tools/dev/industry_sim/sim_laundry.py``
"""

from __future__ import annotations

# ── 抄自仓库的常量 ────────────────────────────────────────────────────────────
UNIT_PRICE = 50            # custom-industry/config/sales.lua:35
QUOTA_SEED = 11_000        # custom-industry/config/sales.lua:33  (每阶段全服配额, 件)
PHASES = [("expansion", 10, 1.00), ("competition", 10, 0.85),
          ("maturity", 5, 0.70), ("recession", 3, 0.40)]      # config/cycle.lua:39-52
ROB_BAGS_AVG = 2.0         # qb-storerobbery/server/main.lua:455  (1-3 袋)
ROB_BAG_WORTH = 350.0      # 同上 :20-21  (250-450)
SAFE_EXTRA = 175.0         # 保险箱：2 袋 × 350 × 50% 会做
ROB_CYCLE_MIN = 35         # 30 分钟冷却 + 5 分钟路途
ROB_PER_HOUR = 60 / ROB_CYCLE_MIN

DIRTY_PER_ROB = ROB_BAGS_AVG * ROB_BAG_WORTH + SAFE_EXTRA
DIRTY_PER_HOUR = DIRTY_PER_ROB * ROB_PER_HOUR

# ── 服务器画像（运营实测：上限 64，峰值 40） ─────────────────────────────────
CRIMINALS = [("casual", 6, 2.0), ("regular", 3, 4.0), ("whale", 1, 8.0)]
ORG_SHARES = [("orgA", 0.50), ("orgB", 0.30), ("orgC", 0.20)]

# ── 候选参数 ────────────────────────────────────────────────────────────────
CAP_RATIO = 2.0
# 目标：与扁平 25% 的总回收基本持平（±2%），同时「越大越贵」单调。
# 12/22/30/38 比扁平少回收约 6%（实测 $314,960 vs $336,000），会削弱 sink，
# 所以中档抬 2 点、顶档抬 2 点：12/24/32/40 恰好打平。
BRACKETS = [(30_000, 0.12), (90_000, 0.24), (200_000, 0.32), (None, 0.40)]
SEASON_DAYS = 28


def legal_per_phase(share: float, quota_mult: float) -> float:
    """某组织在某阶段的合法销售额。"""
    return QUOTA_SEED * quota_mult * UNIT_PRICE * share


def legal_per_day() -> float:
    total = sum(QUOTA_SEED * q * UNIT_PRICE for _, _, q in PHASES)
    return total / SEASON_DAYS


def dirty_per_day() -> float:
    return sum(n * h for _, n, h in CRIMINALS) * DIRTY_PER_HOUR


def marginal_fee(amount: float, brackets=BRACKETS) -> float:
    """边际（累进）税费：按本季累计额分档，拆单无效。"""
    fee, prev = 0.0, 0.0
    for upper, rate in brackets:
        if upper is None:
            fee += max(0.0, amount - prev) * rate
            break
        take = min(amount, upper) - prev
        if take > 0:
            fee += take * rate
        prev = upper
        if amount <= upper:
            break
    return fee


def coverage_by_cap_ratio(cap_ratio: float) -> list[tuple[str, float, float, float]]:
    rows = []
    for name, days, q in PHASES:
        dirty = dirty_per_day() * days
        cap = sum(legal_per_phase(s, q) for _, s in ORG_SHARES) * cap_ratio
        rows.append((name, dirty, cap, min(1.0, cap / dirty)))
    return rows


def gang_curve(cap_ratio: float, hours_per_day: float = 16.0, share: float = 0.20):
    """6 名罪犯的帮派（4 休闲 + 2 稳定）自营前台，扩张期。"""
    per_day = hours_per_day * DIRTY_PER_HOUR
    cap = legal_per_phase(share, 1.00) * cap_ratio
    return cap, per_day, min(1.0, cap / (per_day * 10)), cap / per_day


def main() -> int:
    per_day = dirty_per_day()
    print(f"单次抢劫脏钱 ${DIRTY_PER_ROB:.0f}  犯罪侧 ${per_day:,.0f}/天  "
          f"合法销售 ${legal_per_day():,.0f}/天  比值 {per_day / legal_per_day():.2f}:1")

    print("\n[1] 覆盖率扫描（全服口径）")
    header = "  ".join(f"{n[:4]:>18}" for n, *_ in PHASES)
    print(f"{'CapRatio':>9}  {header}")
    for r in (0.5, 0.75, 1.0, 1.5, 2.0, 2.5, 3.0):
        cells = [f"{cap / 1e3:6.0f}k/{dirty / 1e3:6.0f}k={cov:4.0%}"
                 for _, dirty, cap, cov in coverage_by_cap_ratio(r)]
        print(f"{r:>9.2f}  " + "  ".join(f"{c:>18}" for c in cells))

    print("\n[2] 6 名罪犯的帮派 vs 自营前台（扩张期，份额 20%）")
    print(f"{'CapRatio':>9}{'容量':>12}{'日脏钱':>12}{'覆盖率':>9}{'撞顶天数':>10}")
    for r in (0.5, 1.0, 1.5, 2.0, 2.5):
        cap, per_day_g, cov, days = gang_curve(r)
        print(f"{r:>9.1f}{cap:>12,.0f}{per_day_g:>12,.0f}{cov:>9.0%}{min(days, 10):>10.1f}")

    print("\n[3] 边际费率（按季 28 天累计）")
    print(f"{'玩家':<8}{'季脏钱':>12}{'扁平25%':>12}{'累进':>12}{'有效税率':>10}")
    total_prog = total_flat = total_dirty = 0.0
    eff_rates = []
    for name, n, hours in CRIMINALS:
        dirty = hours * SEASON_DAYS * DIRTY_PER_HOUR
        flat, prog = dirty * 0.25, marginal_fee(dirty)
        total_prog += n * prog
        total_flat += n * flat
        total_dirty += n * dirty
        eff_rates.append(prog / dirty)
        print(f"{name:<8}{dirty:>12,.0f}{flat:>12,.0f}{prog:>12,.0f}{prog / dirty:>10.1%}")
    delta = total_prog - total_flat
    print(f"全服合计：脏钱 {total_dirty:,.0f}  扁平 ${total_flat:,.0f}  累进 ${total_prog:,.0f}  "
          f"差额 ${delta:+,.0f} ({delta / total_flat:+.1%})")
    checks = [
        ("总回收与扁平 25% 持平（±2%）", abs(delta) / total_flat <= 0.02),
        ("有效税率随活跃度单调上升", all(a < b for a, b in zip(eff_rates, eff_rates[1:]))),
        ("休闲玩家 < 20%", eff_rates[0] < 0.20),
        ("重度玩家 > 30%", eff_rates[-1] > 0.30),
    ]
    for label, ok in checks:
        print(f"  [{'PASS' if ok else 'FAIL'}] {label}")

    print("\n[4] 警匪比 → 冷却倍率（只改频率，单次面额不变）")
    print(f"{'r':>5}{'倍率':>8}{'次/小时':>9}{'脏钱/小时':>11}")
    for r, mult in ((0.3, 1.25), (1.0, 1.00), (2.0, 0.85), (3.0, 0.75), (4.0, 0.75)):
        per_hour = DIRTY_PER_HOUR / mult if mult else DIRTY_PER_HOUR
        print(f"{r:>5.1f}{mult:>8.2f}{ROB_PER_HOUR / mult:>9.2f}{per_hour:>11,.0f}")

    print("\n[5] 犯罪人数敏感性（每人 3.2h/天，CapRatio=1.0，10 天阶段）")
    for n in (6, 10, 14, 18):
        dirty = n * 3.2 * 10 * DIRTY_PER_HOUR
        cap = legal_per_day() * 10
        print(f"  {n:>2} 名：脏钱 {dirty:>9,.0f}  容量 {cap:>9,.0f}  覆盖 {min(1, cap / dirty):.0%}")

    print("\n[6] 黑市消费口敏感性（CapRatio=1.0）")
    supply = dirty_per_day()
    for sink in (0.0, 0.3, 0.5):
        demand = supply * (1 - sink)
        print(f"  黑市吸走 {sink:.0%}：需求 {demand:>9,.0f}/天  覆盖 {min(1, legal_per_day() / demand):.0%}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
