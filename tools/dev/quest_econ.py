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
    items_val  = rewards.items 中每种可交易商品数量中值 × custom-market basePrice × 0.95
                 （价格表从 custom-market/config.lua 现读；0.95 为市场卖出折价）
    per_hour   = (money_mid + items_val) / hours

实测/标定覆盖（可选，优先级最高）：
    模板顶层写 `travelMin = <每趟分钟数>` 时，**整趟时长直接取它**，不再用
    距离 / 车速 + 交互 + 开销估算。两类可复核的标定依据：
      * **真机标定**：跑一趟取结算日志的「用时」，例如公交（#570）：
        进站减速、停稳 3 s、起步、路口让有效速度降到 ~18 km/h，而默认口径按 54 km/h
        算，能差 2–3 倍（南环 4.4 km 实测 ≈15 min，闸门估算 5.9 min）。
      * **设计标定**（S6f 欧卡 #589）：路线取地址池候选地址的期望单程（固定目的地取
        destCoords）× 1.4 绕路系数，除以「设计速度 50 km/h × 实测折算 0.60」，
        再加交互与 25 s 开销；模板注释必须写明路线来源与折算系数。
    没有可复核依据就不要填 `travelMin`，宁可继续用默认距离估算
    （闸门宁可偏乐观，也不要填一个编出来的数）。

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
MARKET_CONFIG = REPO / "T-CityLite.base/resources/[custom]/custom-market/config.lua"

#: custom-market 卖出折价（见 custom-market/server/main.lua MarketService.Sell）
SELL_DISCOUNT = 0.95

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
#: 真机标定的整趟分钟数（模板顶层字段，见模块文档字符串）
TRAVEL_MIN_RE = re.compile(r"\btravelMin\s*=\s*([\d.]+)")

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
    # S2 #477：环卫三档改成「按件产出 + 废料变现」，现金下调、物品按市场价折算；
    # 登记进受闸清单，否则下一轮改价没人拦。
    "garbage_v1_city": "low",
    "garbage_v1_district": "low",
    "garbage_v1_full": "low",
    "recycle_run": "low",
    "news_report": "low",
    # S5c：公交两条环线进闸（南环 10 站 / 西线 21 站）。中技能档（3,000–4,500）：
    # 要求 bus 职业 + 驾照前置，不是随手可接的入门活。模板里的 money 是
    # 「2.5 人/站、全部准点」的账单净额估算；真实发放由 bus_shift 动态结算。
    "bus_v1_city": "mid",
    "bus_v2_west": "mid",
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
    # S6d：分档合同（熟练/专家/资深）都是中技能档；漏登记等于闸门静默失效。
    "euro_v2_reefer": "mid",
    "euro_v2_hazmat": "mid",
    "euro_v2_blackmarket": "mid",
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
    items_value_min: float = 0.0
    items_value_max: float = 0.0
    #: 模板里写了的实测整趟分钟数；None = 走默认距离估算。
    travel_min: float | None = None

    @property
    def per_hour_mid(self) -> float:
        if self.minutes <= 0:
            return 0.0
        cash_mid = (self.money_min + self.money_max) / 2
        items_mid = (self.items_value_min + self.items_value_max) / 2
        return (cash_mid + items_mid) / self.minutes * 60


def _braced_block(text: str, open_at: int) -> str | None:
    """从左花括号位置起配对截取整段 `{ ... }`。"""
    depth = 0
    for pos in range(open_at, len(text)):
        ch = text[pos]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[open_at:pos + 1]
    return None


def _fmt_step_point(point: tuple[str, str, str], duration: int | None = None) -> str:
    """把一个 (x, y, z) 坐标写成估算器认得的 `{ coords = {...} }` 步骤。"""
    duration_part = f", duration = {duration}" if duration else ""
    return (
        f"{{ coords = {{ x = {point[0]}, y = {point[1]}, z = {point[2]} }}"
        f"{duration_part} }}"
    )


def load_market_base_prices(path: Path = MARKET_CONFIG) -> dict[str, float]:
    """从 custom-market/config.lua 现读商品 basePrice 表，避免工具内另抄一份价格。"""
    text = path.read_text(encoding="utf-8", errors="replace")
    marker = re.search(r"Config\.Market\.Commodities\s*=\s*\{", text)
    if not marker:
        return {}
    block = _braced_block(text, marker.end() - 1)
    if not block:
        return {}
    prices: dict[str, float] = {}
    entry_re = re.compile(r"([a-z0-9_]+)\s*=\s*\{([^}]*?)\}", re.S)
    base_re = re.compile(r"basePrice\s*=\s*([\d.]+)")
    for match in entry_re.finditer(block):
        bp = base_re.search(match.group(2))
        if bp:
            prices[match.group(1)] = float(bp.group(1))
    return prices


def _expand_line_builders(text: str, call_re: re.Pattern[str]) -> str:
    """展开 S5c 的 `steps = buildSteps(LINES.south)` 双环线模板。

    配置把站表放在 `local SOUTH_STATIONS` / `local WEST_STATIONS`，`LINES` 表负责
    把 south/west 映射到站表。站表第 1 项是总站：展开成「总站 → 各站 → 总站」，
    与 `buildSteps` 生成的步骤顺序一致（也把 2×3000 ms 的签到/交班交互算进去）。
    """
    point_re = re.compile(
        r"\{\s*x\s*=\s*(-?[\d.]+)\s*,\s*y\s*=\s*(-?[\d.]+)\s*,\s*z\s*=\s*(-?[\d.]+)"
    )
    lines_m = re.search(r"local\s+LINES\s*=\s*\{", text)
    lines_block = _braced_block(text, lines_m.end() - 1) if lines_m else None
    station_points: dict[str, list[tuple[str, str, str]]] = {}
    if lines_block:
        link_re = re.compile(
            r"(\w+)\s*=\s*\{[^{}]*?\bstations\s*=\s*([A-Za-z_][A-Za-z0-9_]*)",
            re.S,
        )
        for key, table_name in link_re.findall(lines_block):
            table_m = re.search(
                rf"local\s+{re.escape(table_name)}\s*=\s*\{{", text
            )
            if not table_m:
                continue
            table_block = _braced_block(text, table_m.end() - 1)
            if table_block:
                station_points[key] = point_re.findall(table_block)

    def _replace(match: re.Match[str]) -> str:
        points = station_points.get(match.group(1)) or []
        if not points:
            return match.group(0)
        entries = [_fmt_step_point(points[0], 3000)]
        entries.extend(_fmt_step_point(point) for point in points[1:])
        entries.append(_fmt_step_point(points[0], 3000))
        return "steps = { " + ", ".join(entries) + " }"

    return call_re.sub(_replace, text)


def expand_route_builders(text: str) -> str:
    """展开 `steps = buildSteps(N, ...)` 路线模板（quest_garbage / quest_bus）。

    这类配置把 `DEPOT` 与 `STOPS` 放在文件顶部、用函数拼接 steps，模板块里只有
    `steps = buildSteps(4, ...)`。直接扫模板块会拿到 0 个坐标，所以按顶部表展开成等价
    的静态坐标与 duration 列表，再交回 `template_blocks` / `measure`。
    """
    lines_call_re = re.compile(r"\bsteps\s*=\s*buildSteps\s*\(\s*LINES\.(\w+)\s*\)")
    if lines_call_re.search(text):
        return _expand_line_builders(text, lines_call_re)

    call_re = re.compile(r"\bsteps\s*=\s*buildSteps\s*\(\s*(\d+)(?:\s*,[^)]*)?\)")
    if not call_re.search(text):
        return text

    depot_m = re.search(
        r"local\s+DEPOT\s*=\s*\{\s*x\s*=\s*(-?[\d.]+)\s*,\s*y\s*=\s*(-?[\d.]+)\s*,\s*z\s*=\s*(-?[\d.]+)",
        text,
    )
    stops_m = re.search(r"local\s+STOPS\s*=\s*\{", text)
    fn_m = re.search(r"local\s+function\s+buildSteps\b", text)
    if not depot_m or not stops_m or not fn_m:
        return text

    stops_block = _braced_block(text, stops_m.end() - 1)
    if not stops_block:
        return text
    point_re = re.compile(r"\{\s*x\s*=\s*(-?[\d.]+)\s*,\s*y\s*=\s*(-?[\d.]+)\s*,\s*z\s*=\s*(-?[\d.]+)")
    stops = point_re.findall(stops_block)
    if not stops:
        return text

    depot = depot_m.groups()
    # 从 buildSteps 函数体拆出进站 / 单站循环 / 回站三段的 duration
    fn_tail = text[fn_m.start():]
    loop_m = re.search(r"for\s+\w+\s*=\s*1\s*,\s*\w+\s+do", fn_tail)
    end_loop_m = re.search(r"\n    end\b", fn_tail[loop_m.end():]) if loop_m else None
    pre_durs = post_durs = loop_durs = []
    if loop_m and end_loop_m:
        pre_src = fn_tail[:loop_m.start()]
        loop_src = fn_tail[loop_m.end():loop_m.end() + end_loop_m.start()]
        post_src = fn_tail[loop_m.end() + end_loop_m.end():]
        pre_durs = [int(d) for d in DURATION_RE.findall(pre_src)]
        loop_durs = [int(d) for d in DURATION_RE.findall(loop_src)]
        post_durs = [int(d) for d in DURATION_RE.findall(post_src)]

    def _replace(match: re.Match[str]) -> str:
        n = min(int(match.group(1)), len(stops))
        entries = [_fmt_step_point(depot, sum(pre_durs) if pre_durs else None)]
        per_stop_dur = sum(loop_durs) if loop_durs else None
        for idx in range(n):
            entries.append(_fmt_step_point(stops[idx], per_stop_dur))
        entries.append(_fmt_step_point(depot, sum(post_durs) if post_durs else None))
        return "steps = { " + ", ".join(entries) + " }"

    return call_re.sub(_replace, text)


def _items_value_range(block: str, market_prices: dict[str, float]) -> tuple[float, float]:
    """解析模板 `rewards.items` 并按 `basePrice * SELL_DISCOUNT` 折算最小/最大现金价值。"""
    rewards_m = re.search(r"\brewards\s*=\s*\{", block)
    if not rewards_m:
        return 0.0, 0.0
    rewards_block = _braced_block(block, rewards_m.end() - 1)
    if not rewards_block:
        return 0.0, 0.0
    items_m = re.search(r"\bitems\s*=\s*\{", rewards_block)
    if not items_m:
        return 0.0, 0.0
    items_block = _braced_block(rewards_block, items_m.end() - 1)
    if not items_block:
        return 0.0, 0.0

    val_min = 0.0
    val_max = 0.0
    entry_re = re.compile(r"\{([^{}]*?)\}")
    name_re = re.compile(r"name\s*=\s*'([a-z0-9_]+)'")
    count_re = re.compile(r"\bcount\s*=\s*(\d+)")
    min_re = re.compile(r"\bmin\s*=\s*(\d+)")
    max_re = re.compile(r"\bmax\s*=\s*(\d+)")

    for entry_m in entry_re.finditer(items_block):
        body = entry_m.group(1)
        nm = name_re.search(body)
        if not nm:
            continue
        base_price = market_prices.get(nm.group(1), 0.0)
        if base_price <= 0:
            continue
        cm = count_re.search(body)
        if cm:
            lo = hi = int(cm.group(1))
        else:
            min_m = min_re.search(body)
            max_m = max_re.search(body)
            if min_m:
                lo = int(min_m.group(1))
                hi = int(max_m.group(1)) if max_m else lo
            else:
                lo = hi = 1
        unit_sell = base_price * SELL_DISCOUNT
        val_min += lo * unit_sell
        val_max += hi * unit_sell
    return val_min, val_max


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


def measure(
    name: str,
    filename: str,
    block: str,
    market_prices: dict[str, float] | None = None,
) -> QuestEcon | None:
    points = [(float(x), float(y)) for x, y, _ in COORD_RE.findall(block)]
    reward = REWARD_RE.search(block)
    # 少于 2 个坐标就量不出路程（矿工/洗衣这类是运行时用变量拼步骤的），
    # 强行按 0 距离算会把它们全判成"印钞"——那不是事实，是估算器看不见。
    if len(points) < 2 or not reward:
        return None
    if market_prices is None:
        market_prices = load_market_base_prices()
    items_min, items_max = _items_value_range(block, market_prices)
    distance = sum(math.dist(points[i], points[i + 1]) for i in range(len(points) - 1))
    interact_s = sum(int(d) for d in DURATION_RE.findall(block)) / 1000.0
    # 实测覆盖优先：模板顶层 travelMin 就是整趟分钟数（含交互与开销），有它就不再做距离估算。
    travel_match = TRAVEL_MIN_RE.search(block)
    travel_min = float(travel_match.group(1)) if travel_match else None
    if travel_min is not None and travel_min <= 0:
        travel_min = None          # 0 / 负数视为没填，回落到默认口径
    if travel_min is not None:
        seconds = travel_min * 60.0
    else:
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
        items_value_min=items_min,
        items_value_max=items_max,
        travel_min=travel_min,
    )


def all_quests(market_prices: dict[str, float] | None = None) -> list[QuestEcon]:
    if market_prices is None:
        market_prices = load_market_base_prices()
    out: list[QuestEcon] = []
    for cfg in sorted(QUESTS_DIR.rglob("*.lua")):
        text = expand_route_builders(cfg.read_text(encoding="utf-8", errors="replace"))
        for name, block in template_blocks(text).items():
            row = measure(name, cfg.name, block, market_prices=market_prices)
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
    # 「口径」列让人一眼看出这条用的是实测分钟数还是默认距离估算。
    print(f"{'任务':<28}{'点':>3}{'路程m':>7}{'交互s':>6}{'时长min':>9}{'口径':>6}"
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
        items_mid = (row.items_value_min + row.items_value_max) / 2
        price_str = f"${row.money_min}-{row.money_max}"
        if items_mid > 0:
            price_str += f"+{items_mid:.0f}"
        source = "实测" if row.travel_min is not None else "距离"
        print(f"{row.name:<28}{row.points:>3}{row.distance_m:>7.0f}{row.interact_s:>6.0f}"
              f"{row.minutes:>9.1f}{source:>6}{price_str:>13}"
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
        source = "实测" if row.travel_min is not None else "距离估算"
        print(f"  {row.name} [{tier_of(row)}]: ${row.money_min}-{row.money_max} / "
              f"{row.minutes:.1f} min（{source}） = {row.per_hour_mid:.0f} $/h"
              f"（目标 {lo:.0f}–{hi:.0f}）", file=sys.stderr)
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
