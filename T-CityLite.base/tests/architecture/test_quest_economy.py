"""循环型任务的收益必须落在目标带里 —— 否则"干活为主"的经济设计只是一句口号。

背景：`04-numbers.md` 定的是 1,400–2,800 $/h；`02-design.md` §2.2 补了中技能档
3,000–4,500 $/h。新路线按这个算，但存量旧壳与 9 条欧卡物流模板一直没人把
"一次几分钟"折算成"每小时多少"。

2026-11-14 拿到第一个实测：旧壳 `hotdog_vendor` 在同一地点连做 4 步，服务端日志
`🏁 COMPLETING … 用时=0.9 分钟`，当时给的是 $165 现金 → **约 11,000 $/h**，是新路线的 4–8 倍。
这就是"旧壳印钞"的实证。该旧壳已于 #476 下线（迁到 `hotdog_shift`，收入来自 vendor
成交而不是任务奖励，由 tests/architecture/test_hotdog_test_numbers.py 单独守 $/h）。

估算口径在 `tools/dev/quest_econ.py`（唯一实现，本测试只消费它的结果，不复制公式）：
    路程 = 步骤间直线距离之和 × 1.4（近似绕路）/ 15 m/s + 交互时长 + 25 s 固定开销

模板顶层可以写 `travelMin`（整趟分钟数）覆盖上面的距离估算。公交的有效速度
（进站减速 / 停稳 3 s / 起步 / 路口）只有 ~18 km/h，按 54 km/h 估会把 $/h 算高 2–3 倍
（#570 真机）。欧卡（S6f #589）按地址池期望路线 ÷（设计速度 50 km/h × 折算 0.60）
标定。只有有复核依据的模板才许填这个字段。

受闸集合是**显式清单**（`quest_econ.GATED_TIERS`：模板 id → 档位）：登记才受闸，
清单外一律跳过。改名/换 category 不会让闸门静默失效，新增模板必须同时登记档位。

这一条自证用例（名字带 rejects）同时断言两件事，所以它不是"存在即正确"的静态断言：
  1. **真实仓库**：清单与期望逐条一致；20 条受闸任务（9 条旧壳/环卫 + 2 条公交 S5c +
     9 条欧卡物流）$/h 都在各自档位带内；一次性剧情章节不受约束；
     miner_mid 因时长不可见显式豁免。
  2. **坏形状**：清单外不判红；把 ~200,000 $/h 的合成模板塞进受闸清单后，
     `band_violations` 必须把它抓出来（monkeypatch 结束自动恢复）。
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[2]
REPO = BASE.parent
sys.path.insert(0, str(REPO / "tools/dev"))

import quest_econ  # noqa: E402  # type: ignore[reportMissingImports]

#: 存量 6 条旧壳：保持 R1 的口径（低技能带）。
#: hotdog_vendor 已于 #476 迁移到 hotdog_shift，不再登记（vendor 成交收入不走这个估算器）。
SHELLS = {
    "taxi_fare": "low",
    "bus_route": "low",
    "tow_service": "low",
    "garbage_collection": "low",
    "recycle_run": "low",
    "news_report": "low",
    "garbage_v1_city": "low",
    "garbage_v1_district": "low",
    "garbage_v1_full": "low",
}

#: S5c：公交两条环线进闸，中技能档（南环 10 站 / 西线 21 站）。
BUS_SHIFTS = {
    "bus_v1_city": "mid",
    "bus_v2_west": "mid",
}

#: 欧卡物流 9 条：短途/单件/无货损 → low；重型/冷链/有货损或时效 → mid
EURO_LOGISTICS = {
    "euro_trucking_steel": "low",
    "euro_trucking_heavy_trailer": "mid",
    "euro_fuel_tanker": "mid",
    "euro_container_haul": "mid",
    "euro_car_transport": "mid",
    "euro_refrigerated": "mid",
    "euro_oversized_construction": "mid",
    "euro_timber_haul": "mid",
    "euro_multi_stop_courier": "low",
}

#: S6d 分档合同 3 条：熟练/专家/资深，统一中技能档（3,000–4,500 ±400）。
EURO_V2_CONTRACTS = {
    "euro_v2_reefer": "mid",
    "euro_v2_hazmat": "mid",
    "euro_v2_blackmarket": "mid",
}

EXPECTED = {**SHELLS, **BUS_SHIFTS, **EURO_LOGISTICS, **EURO_V2_CONTRACTS}

#: S6f（#589）标定值：设计速度 50 km/h × 实测折算 0.60 = 30 km/h，
#: 路线按地址池期望值（固定目的地按 destCoords）× 1.4 绕路，再加交互与 25 s 开销。
#: 这些数字与模板里的 travelMin 一一对应；改线/改价必须同时回来改这里。
EURO_TRAVEL_MIN = {
    "euro_trucking_steel": 20.1,
    "euro_trucking_heavy_trailer": 22.7,
    "euro_fuel_tanker": 22.1,
    "euro_container_haul": 20.1,
    "euro_car_transport": 19.6,
    "euro_refrigerated": 45.0,
    "euro_oversized_construction": 12.8,
    "euro_timber_haul": 22.4,
    "euro_multi_stop_courier": 3.3,
    "euro_v2_reefer": 26.4,
    "euro_v2_hazmat": 18.1,
    "euro_v2_blackmarket": 23.4,
}

#: ~0.88 分钟给 $3,000 → 约 204,000 $/h，用来证明闸门真的会红。
OVERPAID_SHAPE = """
id = 'injected_overpaid',
category = 'logistics',
rewards = { money = { type = 'bank', min = 3000, max = 3000 } },
steps = { { id = 'step_a', coords = { x = 100.0, y = 200.0, z = 30.0 } },
          { id = 'step_b', coords = { x = 400.0, y = 200.0, z = 30.0 } } }
"""


def _rows() -> dict[str, quest_econ.QuestEcon]:
    return {row.name: row for row in quest_econ.all_quests()}


def _measure_overpaid() -> quest_econ.QuestEcon:
    row = quest_econ.measure("injected_overpaid", "probe.lua", OVERPAID_SHAPE)
    assert row is not None, "估算器看不见这段配置，它就证明不了任何东西"
    assert 190_000 <= row.per_hour_mid <= 215_000, (
        f"坏形状的估算值应该是 ~200,000 $/h，实际 {row.per_hour_mid:.0f}")
    return row


def test_quest_economy_gate_rejects_out_of_band_templates(monkeypatch):
    """一条用例自证闸门：真实仓库必须干净，同一判定喂坏形状必须红。

    名字里的 rejects 是 gate_coverage 的"反向校验"标记：这条用例同时承担
    「清单/受闸/带内」正向断言与「~200,000 $/h 注入必红」反向证明，
    所以拆成多条正向前向规则不会把未证明预算抬上去。
    """
    rows = _rows()

    # ---- 1) 清单必须与测试里的期望逐条一致：改名/降档/漏登记都会在这里红 ----
    for name, tier in EXPECTED.items():
        assert quest_econ.GATED_TIERS.get(name) == tier, (
            f"{name}: 期望档位 {tier}，清单里是 {quest_econ.GATED_TIERS.get(name)}")
    assert quest_econ.GATED_TIERS.get("miner_mid") == "exempt", (
        "miner_mid 必须显式登记为 exempt（配置里没有 duration，估算器看不见采矿时长）")

    # ---- 2) 真实仓库：受闸集合严格一致，23 条全在各自档位带内 ----
    # 清单外的不许被自动收编，清单内的也不许漏
    gated = {name: row for name, row in rows.items() if quest_econ.is_gated(row)}
    assert set(gated) == set(EXPECTED), (
        f"受闸集合不对：多出 {sorted(set(gated) - set(EXPECTED))}，"
        f"缺少 {sorted(set(EXPECTED) - set(gated))}")
    assert len(gated) == 23, (
        f"受闸条数应为 23（9 旧壳/环卫 + 2 公交 + 9 欧卡物流 + 3 分档合同），实际 {len(gated)}"
    )
    assert "miner_mid" not in gated, "miner_mid 是显式豁免，不该受 $/h 闸门约束"
    assert quest_econ.is_exempt(rows["miner_mid"])

    bad = quest_econ.band_violations(gated.values())
    assert not bad, "这些任务的估算收益越出自己的档位带：" + ", ".join(
        f"{row.name}[{quest_econ.tier_of(row)}] {row.per_hour_mid:.0f} $/h "
        f"(目标 {quest_econ.band_for(row)[0]:.0f}–{quest_econ.band_for(row)[1]:.0f})"
        for row in bad)

    # 一次性剧情章节（story_arc）一轮只能玩一遍，$50,000 的大额奖励不是印钞机
    story = [r for r in rows.values() if r.once]
    assert story, "没有识别出任何一次性模板 —— story_arc 标记可能改名了"
    assert not [r for r in story if quest_econ.is_gated(r)], "一次性剧情章节不该受 $/h 闸门约束"

    # ---- 3) 坏形状：清单外不判红；塞进受闸清单后必须红 ----
    probe = _measure_overpaid()
    assert not quest_econ.is_gated(probe), "清单外模板不该被自动收编"
    assert not quest_econ.band_violations([probe]), "清单外模板不该判红"

    # 显式反向控制：category='civilian' 但不在 GATED_TIERS 里时，is_gated 必须为 False
    # （防止有人把“按 category 自动收编”加回去，导致 14 条待决策模板集体变红/变绿）
    civilian_unlisted = quest_econ.measure(
        "unlisted_civilian_probe",
        "probe.lua",
        OVERPAID_SHAPE.replace("id = 'injected_overpaid'", "id = 'unlisted_civilian_probe'")
        .replace("category = 'logistics'", "category = 'civilian'"),
    )
    assert civilian_unlisted is not None
    assert civilian_unlisted.category == "civilian"
    assert not quest_econ.is_gated(civilian_unlisted), (
        "category='civilian' 但不在 GATED_TIERS 里的模板不许被自动收编"
    )

    monkeypatch.setitem(quest_econ.GATED_TIERS, "injected_overpaid", "low")
    assert quest_econ.is_gated(probe)
    assert [r.name for r in quest_econ.band_violations([probe])] == ["injected_overpaid"], (
        f"~200,000 $/h 的模板进了受闸清单却没被判红（实际 {probe.per_hour_mid:.0f} $/h）")


def test_injected_template_is_not_in_registry():
    """注入用例是临时的：清单里不留脏数据（失败时这条会先红）。"""
    assert "injected_overpaid" not in quest_econ.GATED_TIERS


def test_item_conversion_rejects_overvalued_scrap_rewards(monkeypatch):
    """物品折算反向控制：garbage 三档含废料折算在 1,400–2,000 $/h 偏下；
    把其中一档 items 换成 metalscrap × 1000 后，$/h 必须被判越带。"""
    prices = quest_econ.load_market_base_prices()
    assert prices.get("metalscrap") == 12.0, f"metalscrap 市场基准价应从 config.lua 现读为 12：{prices.get('metalscrap')}"
    assert prices.get("glass") == 8.0, f"glass 市场基准价应从 config.lua 现读为 8：{prices.get('glass')}"

    rows = _rows()
    for qid in ("garbage_v1_city", "garbage_v1_district", "garbage_v1_full"):
        assert qid in rows, f"quest_econ 未识别到 {qid}"
        row = rows[qid]
        assert row.items_value_min > 0 and row.items_value_max >= row.items_value_min, (
            f"{qid}: items_value 未计入（{row.items_value_min}..{row.items_value_max}）"
        )
        assert 1400.0 <= row.per_hour_mid <= 2000.0, (
            f"{qid}: 含物品折算后 $/h={row.per_hour_mid:.0f} 不在 1,400–2,000 区间"
        )

    garbage_path = BASE / "resources/[custom]/custom-quest/config/quests/quest_garbage.lua"
    expanded = quest_econ.expand_route_builders(garbage_path.read_text(encoding="utf-8"))
    blocks = quest_econ.template_blocks(expanded)
    city_block = blocks["garbage_v1_city"]
    # 把 items 替换成 metalscrap × 1000（按 12 × 0.95 = $11,400 → 远超低技能带上限）
    start = city_block.index("items = {")
    end = start + len(quest_econ._braced_block(city_block, city_block.index("{", start)))
    inflated_block = city_block[:start] + "items = { { name = 'metalscrap', count = 1000 } }" + city_block[end:]

    inflated = quest_econ.measure("garbage_v1_city", "quest_garbage.lua", inflated_block, market_prices=prices)
    assert inflated is not None
    assert inflated.items_value_min == pytest.approx(1000 * prices["metalscrap"] * quest_econ.SELL_DISCOUNT)
    assert inflated.per_hour_mid > 50_000, f"物品折算后应暴涨，实际 {inflated.per_hour_mid:.0f}"

    monkeypatch.setitem(quest_econ.GATED_TIERS, "garbage_v1_city", "low")
    assert [r.name for r in quest_econ.band_violations([inflated])] == ["garbage_v1_city"], (
        f"metalscrap × 1000 进受闸清单后未被判红（实际 {inflated.per_hour_mid:.0f} $/h）"
    )

def test_garbage_items_guard_rejects_a_completion_count():
    """环卫的 `rewards.items` 只给估算器看，**不能带 count** —— 带了就会被
    `QuestRewards` 在完工时再发一次（`server/quest_rewards.lua:119-127`），
    而真正的发放是每站服务端 AddItem。这条钉住那个坑。"""
    src = (BASE / "resources/[custom]/custom-quest/config/quests/quest_garbage.lua").read_text(encoding="utf-8")
    blocks = quest_econ.template_blocks(quest_econ.expand_route_builders(src))
    for qid in ("garbage_v1_city", "garbage_v1_district", "garbage_v1_full"):
        block = blocks[qid]
        assert "items = {" in block, f"{qid} 没有 items 条目（估算器就看不见废料了）"
        items_block = block[block.index("items = {"):]
        items_block = items_block[:items_block.index("}") + 1]
        assert "count" not in items_block, (
            f"{qid} 的 items 写了 count —— 完工时 QuestRewards 会再发一次，和每站发放重复")


BUS_CONFIG = BASE / "resources/[custom]/custom-quest/config/quests/quest_bus.lua"
LOGISTICS_CONFIG = BASE / "resources/[custom]/custom-quest/config/quests/quest_logistics.lua"


def _bus_block(quest_id: str) -> str:
    """取 `quest_bus.lua` 展开 `buildSteps(LINES.*)` 后的单个模板块。"""
    text = quest_econ.expand_route_builders(BUS_CONFIG.read_text(encoding="utf-8"))
    block = quest_econ.template_blocks(text).get(quest_id)
    assert block, f"quest_econ 切不出 {quest_id} 的模板块"
    return block


def _logistics_block(quest_id: str) -> str:
    """取 `quest_logistics.lua` 里的单个欧卡模板块。"""
    block = quest_econ.template_blocks(
        LOGISTICS_CONFIG.read_text(encoding="utf-8")).get(quest_id)
    assert block, f"quest_econ 切不出 {quest_id} 的模板块"
    return block


def test_travel_min_override_rejects_fast_and_missing_shapes():
    """实测/标定口径的反向控制：快得离谱必须红，删掉覆盖必须回落距离估算。

    正向：两条真机标定的公交模板（#570）+ S6f 的 12 条欧卡模板带 `travel_min`；
          其它受闸模板仍走默认距离估算。
    反向 1：把 `travelMin` 改成 1 分钟（等效 200+ km/h）→ 该线必须越出上限带。
    反向 2：删掉 `travelMin` → 时长必须回到「距离 / 15 m/s + 交互 + 25 s」，
            且 $/h 会高得离谱 —— 既证明默认路径没坏，也证明闸门会拦住漏标定的模板。
    """
    rows = _rows()
    measured = {name: row for name, row in rows.items() if row.travel_min is not None}
    assert set(measured) == {"bus_v1_city", "bus_v2_west", *EURO_TRAVEL_MIN}, (
        f"只有真机/标定过的模板该用覆盖口径，实际：{sorted(measured)}")
    assert measured["bus_v1_city"].travel_min == 15
    assert measured["bus_v2_west"].travel_min == 29
    assert measured["bus_v1_city"].minutes == pytest.approx(15.0)
    assert measured["bus_v2_west"].minutes == pytest.approx(29.0)
    for quest_id, expected in EURO_TRAVEL_MIN.items():
        assert measured[quest_id].travel_min == pytest.approx(expected), (
            f"{quest_id}: travelMin 标定值变了（{measured[quest_id].travel_min} != {expected}），"
            "改线/改价必须同步更新 EURO_TRAVEL_MIN 与模板注释")
        assert measured[quest_id].minutes == pytest.approx(expected)

    # 默认路径没被破坏：没标定的受闸模板仍按距离估算。
    default_row = rows["garbage_v1_city"]
    assert default_row.travel_min is None
    expected_min = (default_row.distance_m / quest_econ.SPEED_MPS
                    + default_row.interact_s + quest_econ.OVERHEAD_S) / 60.0
    assert default_row.minutes == pytest.approx(expected_min)

    cases = (
        ("bus_v1_city", 15, "quest_bus.lua", _bus_block("bus_v1_city")),
        ("bus_v2_west", 29, "quest_bus.lua", _bus_block("bus_v2_west")),
        # S6f：欧卡也要能被同样的反向注入抓住（低技能/中技能各取一条）。
        ("euro_trucking_steel", EURO_TRAVEL_MIN["euro_trucking_steel"],
         "quest_logistics.lua", _logistics_block("euro_trucking_steel")),
        ("euro_v2_hazmat", EURO_TRAVEL_MIN["euro_v2_hazmat"],
         "quest_logistics.lua", _logistics_block("euro_v2_hazmat")),
    )
    for quest_id, measured_min, filename, block in cases:
        _, hi = quest_econ.band_for(rows[quest_id])

        # 反向 1：1 分钟跑完整条线 → $/h 远超上限，band_violations 必须抓出来。
        fast = re.sub(r"\btravelMin\s*=\s*[\d.]+", "travelMin = 1", block, count=1)
        assert fast != block and "travelMin = 1" in fast, f"{quest_id} 的覆盖字段形状变了"
        fast_row = quest_econ.measure(quest_id, filename, fast)
        assert fast_row is not None and fast_row.travel_min == 1
        assert fast_row.per_hour_mid > hi + quest_econ.BAND_TOLERANCE, (
            f"{quest_id}: travelMin=1 时 {fast_row.per_hour_mid:.0f} $/h 没有越过上限")
        assert [r.name for r in quest_econ.band_violations([fast_row])] == [quest_id]

        # 反向 2：删掉覆盖 → 回落到默认距离估算（含交互与固定开销）。
        fallback = re.sub(r"\s*\btravelMin\s*=\s*[\d.]+\s*,?", "", block, count=1)
        assert fallback != block, f"{quest_id} 的 travelMin 没被删掉"
        fallback_row = quest_econ.measure(quest_id, filename, fallback)
        assert fallback_row is not None and fallback_row.travel_min is None
        fallback_min = (fallback_row.distance_m / quest_econ.SPEED_MPS
                        + fallback_row.interact_s + quest_econ.OVERHEAD_S) / 60.0
        assert fallback_row.minutes == pytest.approx(fallback_min)
        assert abs(fallback_row.minutes - measured_min) > 1.0, (
            f"{quest_id}: 删掉 travelMin 后仍在用实测时长（{fallback_row.minutes:.1f} min）")
        assert fallback_row.per_hour_mid > hi + quest_econ.BAND_TOLERANCE, (
            f"{quest_id}: 漏标定后默认估算 {fallback_row.per_hour_mid:.0f} $/h 没有被闸门拦住")
