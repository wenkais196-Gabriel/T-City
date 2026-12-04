#!/usr/bin/env python3
"""任务收益的离线估算：把「配置里的价」换算成「每小时能挣多少」。

为什么需要：`04-numbers.md` 的目标带（1,400–2,800 $/h）要靠三项相乘才对得上 ——
站数、单站耗时、单次收益。前两项以前是估的，于是旧壳（taxi / bus_route / tow /
garbage_collection / news_report / recycle）一直停在 $150–800/次，
按 1–2 分钟的实测时长折算就是 **11,000–30,000 $/h**，比新路线高一个数量级。
（旧壳 `hotdog_vendor` 已于 #476 迁移到正式班次 `hotdog_shift`，收入来自 vendor 成交，
本工具按步长估时看不见，改由 tests/architecture/test_hotdog_test_numbers.py 单独断言。）

估算口径（故意保守，宁可估长不估短）：
    travel_s   = 各步骤之间的**直线距离之和** × ROAD_FACTOR / SPEED_MPS
                 （直线距离一定短于实际路线，所以乘 1.4 近似绕路）
    interact_s = 配置里所有 `duration`（毫秒）之和
    overhead_s = 接单 + 结算 + 上下车的固定开销
    hours      = (travel_s + interact_s + overhead_s) / 3600

校准点（2026-11-14 真机，旧壳 `hotdog_vendor` 已于 #476 下线）：同一地点连做 4 步，实测 **0.9 分钟**
（估算 0.6 分钟 = 12 s 交互 + 25 s 开销，差异是玩家操作/对话时间）。

用法：
    python tools/dev/quest_econ.py --list           # 所有任务：估算时长、$/h
    python tools/dev/quest_econ.py --check          # 越出目标带就非零退出（可进 CI）
"""

from __future__ import annotations

import argparse
import math
import re
import sys
from dataclasses import dataclass
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
QUESTS_DIR = REPO / "T-CityLite.base/resources/[custom]/custom-quest/config/quests"

# 物流任务的目的地在 destCoords（不是 coords）；漏掉它的话距离会少算一个数量级
# 注意：只认 "ords" 结尾的小写/驼峰写法，destCoords / returnCoords / coords 都能命中，
# 但不带前缀交替组 —— 带 (?:dest|return)? 会被 Sonar 判成"复杂正则"（复杂度 26 > 20）。
COORD_RE = re.compile(
    r"[cC]oords\s*=\s*\{\s*x\s*=\s*(-?[\d.]+)\s*,\s*y\s*=\s*(-?[\d.]+)\s*,\s*z\s*=\s*(-?[\d.]+)"
)
REWARD_RE = re.compile(
    r"money\s*=\s*\{\s*type\s*=\s*'(\w+)'\s*,\s*min\s*=\s*(\d+)\s*,\s*max\s*=\s*(\d+)"
)
DURATION_RE = re.compile(r"duration\s*=\s*(\d+)")
ID_RE = re.compile(r"id\s*=\s*'([a-z0-9_]+)'")

#: 直线距离 → 实际路线的经验倍数
ROAD_FACTOR = 1.4
#: 城市平均车速（m/s）：54 km/h
SPEED_MPS = 15.0
#: 接单 / 结算 / 上下车的固定开销
OVERHEAD_S = 25.0
#: 目标带（$ / 小时），见 docs/plan/jobs-content/02-design.md §2.2：
#: 低技能 1,400–2,800；中技能 3,000–4,500。
TIER_BANDS = {
    "low": (1400.0, 2800.0),
    "mid": (3000.0, 4500.0),
}
#: 兼容旧的单带调用（清单外任务的"待决策"提示仍按低技能带显示）
BAND_LOW, BAND_HIGH = TIER_BANDS["low"]
#: 判定时允许的余量（估算本身有 ±20% 误差）
BAND_TOLERANCE = 400.0

#: 飞行类：时长由航线决定，不按地面速度估
FLIGHT_HINTS = ("aviation", "pilot", "flight", "airlift")
#: 一次性内容不算 $/h：剧情章节一轮只能玩一遍（conditions.story_arc），执照考试也是
ONCE_MARKER = "story_arc"
CATEGORY_RE = re.compile(r"category\s*=\s*'([a-z_]+)'")

#: 受闸口径：**显式清单**（模板 id → 档位）。清单外的任务一律只报表、不判红。
#: 以前按 category == 'civilian' 自动收编：物流/采矿永远进不来，改名或换 category
#: 又会让闸门静默失效。现在改成"登记才受闸"，新增/改名必须显式写进来。
#: "exempt" = 已登记但估算器看不见时长，暂不判 $/h（目前只有 miner_mid）。
GATED_TIERS = {
    # R1 存量 6 条旧壳（保持原口径：低技能带）；
    # hotdog_vendor 已于 #476 迁移到 hotdog_shift（收入来自 vendor 成交，不在本工具口径内）。
    "taxi_fare": "low",
    "bus_route": "low",
    "tow_service": "low",
    "garbage_collection": "low",
    "recycle_run": "low",
    "news_report": "low",
    # 欧卡物流 9 条：短途/单件/无货损 → low；重型/冷链/有货损或时效 → mid
    "euro_trucking_steel": "low",
    "euro_trucking_heavy_trailer": "mid",
    "euro_fuel_tanker": "mid",
    "euro_container_haul": "mid",
    "euro_car_transport": "mid",
    "euro_refrigerated": "mid",
    "euro_oversized_construction": "mid",
    "euro_timber_haul": "mid",
    "euro_multi_stop_courier": "low",
    # 采矿：采集时长由 custom-mining 运行时决定，配置里没有 duration，估算器看不见。
    # 显式登记为 exempt，替代原来的 miner_ 前缀豁免（前缀一改就会静默放水）。
    "miner_mid": "exempt",
}
#: 采矿链其余模板同样只报表；未登记的 miner_* 仍按前缀豁免。
EXEMPT_PREFIX = ("miner_",)

@dataclass
class QuestEcon:
    name: str
    file: str
    points: int
    distance_m: float
    interact_s: float
    minutes: float
    money_min: int
    money_max: int
    category: str = ""
    once: bool = False

    @property
    def per_hour_mid(self) -> float:
        if self.minutes <= 0:
            return 0.0
        return ((self.money_min + self.money_max) / 2) / self.minutes * 60


def template_blocks(text: str) -> dict[str, str]:
    """按花括号配对切出每个模板（与 quest_map.py 同法，避免跨模板串味）。"""
    out: dict[str, str] = {}
    for match in ID_RE.finditer(text):
        name = match.group(1)
        if name.startswith("step_"):
            continue
        open_at = text.rindex("{", 0, match.start())
        depth = 0
        for pos in range(open_at, len(text)):
            if text[pos] == "{":
                depth += 1
            elif text[pos] == "}":
                depth -= 1
                if depth == 0:
                    out.setdefault(name, text[open_at:pos + 1])
                    break
    return out


def measure(name: str, filename: str, block: str) -> QuestEcon | None:
    points = [(float(x), float(y)) for x, y, _ in COORD_RE.findall(block)]
    reward = REWARD_RE.search(block)
    # 少于 2 个坐标就量不出路程（矿工/洗衣这类是运行时用变量拼步骤的），
    # 强行按 0 距离算会把它们全判成"印钞"——那不是事实，是估算器看不见。
    if len(points) < 2 or not reward:
        return None
    distance = sum(math.dist(points[i], points[i + 1]) for i in range(len(points) - 1))
    interact_s = sum(int(d) for d in DURATION_RE.findall(block)) / 1000.0
    seconds = distance * ROAD_FACTOR / SPEED_MPS + interact_s + OVERHEAD_S
    once = ONCE_MARKER in block or "license" in name or "exam" in name
    cat = CATEGORY_RE.search(block)
    return QuestEcon(
        name=name, file=filename, points=len(points),
        distance_m=distance * ROAD_FACTOR, interact_s=interact_s,
        minutes=seconds / 60.0,
        money_min=int(reward.group(2)), money_max=int(reward.group(3)),
        category=cat.group(1) if cat else "",
        once=once,
    )


def all_quests() -> list[QuestEcon]:
    out: list[QuestEcon] = []
    for cfg in sorted(QUESTS_DIR.rglob("*.lua")):
        text = cfg.read_text(encoding="utf-8", errors="replace")
        for name, block in template_blocks(text).items():
            row = measure(name, cfg.name, block)
            if row:
                out.append(row)
    return out


def is_flight(name: str) -> bool:
    return any(hint in name for hint in FLIGHT_HINTS)


def tier_of(row: "QuestEcon") -> str | None:
    """返回显式清单里的档位；清单外返回 None。"""
    return GATED_TIERS.get(row.name)


def is_gated(row: "QuestEcon") -> bool:
    """受闸 = 在显式清单里且档位是 low/mid；exempt / 一次性都不算。"""
    return tier_of(row) in TIER_BANDS and not row.once


def is_exempt(row: "QuestEcon") -> bool:
    """显式 exempt 或未登记的采矿模板：只报表，不判 $/h。"""
    return tier_of(row) == "exempt" or (not is_gated(row) and row.name.startswith(EXEMPT_PREFIX))


def band_for(row: "QuestEcon") -> tuple[float, float]:
    """任务所属档位的目标带；清单外任务按低技能带显示（与旧报表一致）。"""
    return TIER_BANDS.get(tier_of(row) or "", TIER_BANDS["low"])


def within_band(row: "QuestEcon") -> bool:
    lo, hi = band_for(row)
    return lo - BAND_TOLERANCE <= row.per_hour_mid <= hi + BAND_TOLERANCE


def band_violations(rows) -> list["QuestEcon"]:
    """受闸且越带的模板。--check 与测试共用同一条判定，避免两边口径漂移。"""
    return [row for row in rows if is_gated(row) and not within_band(row)]


def render_table(rows: list[QuestEcon]) -> None:
    print(f"{'任务':<28}{'点':>3}{'路程m':>7}{'交互s':>6}{'估时min':>9}"
          f"{'价格':>13}{'$/h':>8}  判定")
    for row in rows:
        in_band = within_band(row)
        if row.once:
            verdict = "一次性"
        elif is_flight(row.name):
            verdict = "飞行类"
        elif is_gated(row):
            verdict = "OK" if in_band else "越界"
        elif is_exempt(row):
            verdict = "豁免"
        else:
            verdict = "待决策" if not in_band else "OK"
        print(f"{row.name:<28}{row.points:>3}{row.distance_m:>7.0f}{row.interact_s:>6.0f}"
              f"{row.minutes:>9.1f}{f'${row.money_min}-{row.money_max}':>13}"
              f"{row.per_hour_mid:>8.0f}  {verdict}")


def run_check(rows: list[QuestEcon]) -> int:
    """受闸任务必须在各自档位带内；清单外越带的只报告，不阻断（另一轮决策）。"""
    gated = [r for r in rows if is_gated(r)]
    bad = band_violations(gated)
    wait = [r for r in rows
            if not is_gated(r) and not is_exempt(r)
            and not r.once and not is_flight(r.name)
            and not within_band(r)]
    if wait:
        print(f"\n另有 {len(wait)} 个清单外任务越带（本轮不判，价位另行决策）："
              + ", ".join(f"{r.name} {r.per_hour_mid:.0f}$/h" for r in wait[:6]) + " …")
    if not bad:
        print(f"\n受闸任务 {len(gated)} 条全部在目标带内"
              f"（低技能 {TIER_BANDS['low'][0]:.0f}–{TIER_BANDS['low'][1]:.0f} / "
              f"中技能 {TIER_BANDS['mid'][0]:.0f}–{TIER_BANDS['mid'][1]:.0f}，"
              f"各 ±{BAND_TOLERANCE:.0f} $/h）")
        return 0
    print(f"\n越出目标带的任务：", file=sys.stderr)
    for row in bad:
        lo, hi = band_for(row)
        print(f"  {row.name} [{tier_of(row)}]: ${row.money_min}-{row.money_max} / {row.minutes:.1f} min "
              f"= {row.per_hour_mid:.0f} $/h（目标 {lo:.0f}–{hi:.0f}）", file=sys.stderr)
    return 1


def main() -> int:
    ap = argparse.ArgumentParser(description="任务收益估算（$/h）")
    ap.add_argument("--list", action="store_true", help="列出所有任务")
    ap.add_argument("--check", action="store_true", help="越出目标带就非零退出")
    args = ap.parse_args()

    rows = sorted(all_quests(), key=lambda r: -r.per_hour_mid)
    if args.list or not args.check:
        render_table(rows)
    if args.check:
        return run_check(rows)
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
