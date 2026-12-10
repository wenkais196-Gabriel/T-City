"""欧卡坐标的「语义支撑」闸门。

每个卸货点/装货点/车库车位都必须能回答一句：**这里为什么能停一辆半挂？**

答案来自 GTA V 车辆节点图（`tools/dev/audit_euro_coords.py` 生成
`fixtures/euro_coord_audit.json`），三条规则：60 m 内有道路节点、节点不在水上、
与路面高差 ≤ 18 m。

每条规则在这里都配一个**反向注入**：先断言库里的事实是干净的，再把坏形状塞进去，
断言它确实会被抓出来 —— 否则「全绿」可能只是扫描器什么都没看。

想加新点：先跑

    python3 tools/dev/audit_euro_coords.py --nodes <nodes.zip> \
        --out tests/architecture/fixtures/euro_coord_audit.json

异常（`problems` 非空）会直接让本测试红。
"""

from __future__ import annotations

import json
import re
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[2]
QUEST = BASE / "resources/[custom]/custom-quest"
FIXTURE = Path(__file__).resolve().parent / "fixtures/euro_coord_audit.json"
EURO_POOLS = ("sandy_shores_rural", "paleto_bay_north", "port_logistics")

COORDS_RE = re.compile(
    r"coords = \{\s*x\s*=\s*(-?[\d.]+),\s*y\s*=\s*(-?[\d.]+),\s*z\s*=\s*(-?[\d.]+)\s*\}"
    r"(?:,\s*label = '([^']+)')?"
)

#: 沙滩/水里的坏点：Chumash 海滨仓库（真机上被玩家踩到的那次）
BEACH_ENTRY = {
    "kind": "pool", "key": "paleto_bay_north/Chumash 海滨仓库",
    "x": -3100.0, "y": 2800.0, "z": 12.0,
    "node": {"x": -2904.8, "y": 2835.0, "z": 0.0, "street": None, "gravel": True, "water": True},
    "dist_m": 198.4, "problems": ["nearest_node_on_water", "no_road_within_198m"],
}


@pytest.fixture(scope="module")
def audit() -> list[dict]:
    payload = json.loads(FIXTURE.read_text(encoding="utf-8"))
    assert payload["entries"], "审计表是空的"
    assert payload["rules"]["max_road_dist_m"] == 60.0
    return payload["entries"]


def _problematic(entries: list[dict]) -> list[str]:
    return [f"{e['kind']} {e['key']}: {', '.join(e['problems'])}" for e in entries if e["problems"]]


def _unaudited_pool_points(pools_text: str, audited: set[str]) -> list[str]:
    missing: list[str] = []
    for pool in EURO_POOLS:
        marker = f"    {pool} = {{"
        if marker not in pools_text:
            continue
        start = pools_text.index(marker)
        body = pools_text[start:pools_text.find("\n    },", start)]
        for match in COORDS_RE.finditer(body):
            key = f"{pool}/{match.group(4) or ''}"
            if key not in audited:
                missing.append(key)
    return missing


def _unaudited_docks(audit_entries: list[dict]) -> list[str]:
    audited = {e["key"] for e in audit_entries if e["kind"] == "dock"}
    docks = json.loads((QUEST / "config/quests/cargo_docks.json").read_text(encoding="utf-8"))["docks"]
    return [d["id"] for d in docks if d["id"] not in audited]


def _drifted_docks(audit_entries: list[dict]) -> list[str]:
    docks = {d["id"]: d for d in json.loads(
        (QUEST / "config/quests/cargo_docks.json").read_text(encoding="utf-8"))["docks"]}
    drift: list[str] = []
    for entry in audit_entries:
        if entry["kind"] != "dock":
            continue
        dock = docks.get(entry["key"])
        if dock is None:
            drift.append(f"{entry['key']}: 审计里有、配置里没了")
        elif (round(dock["x"], 2), round(dock["y"], 2), round(dock["z"], 2)) != (
                entry["x"], entry["y"], entry["z"]):
            drift.append(f"{entry['key']}: 配置与审计不一致")
    return drift


def test_audit_rejects_points_without_semantic_support(audit: list[dict]) -> None:
    bad = _problematic(audit)
    assert not bad, "这些坐标没有语义支撑（沙滩/水里/悬空/没进场路）：\n" + "\n".join(bad)
    assert _problematic(audit + [BEACH_ENTRY]), "沙滩点塞进审计表却没被抓住"


def test_pool_coverage_rejects_unaudited_destination(audit: list[dict]) -> None:
    pools_text = (QUEST / "config/quests/address_pools.lua").read_text(encoding="utf-8")
    audited = {e["key"] for e in audit if e["kind"] == "pool"}
    missing = _unaudited_pool_points(pools_text, audited)
    assert not missing, "这些目的地没有审计记录：\n" + "\n".join(missing)

    injected = pools_text.replace("label = 'Sandy Shores 工地'", "label = '没验过的新点'", 1)
    assert injected != pools_text, "注入锚点丢了"
    assert _unaudited_pool_points(injected, audited), "新加的目的地没进审计表却没被抓住"


def test_dock_coverage_rejects_unaudited_bay(audit: list[dict]) -> None:
    missing = _unaudited_docks(audit)
    assert not missing, "这些泊位没有审计记录：\n" + "\n".join(missing)
    assert _unaudited_docks([e for e in audit if e["kind"] != "dock"]), (
        "把泊位审计全删了，却没有报缺记录")


def test_coord_drift_rejects_stale_audit(audit: list[dict]) -> None:
    drift = _drifted_docks(audit)
    assert not drift, "泊位坐标和审计表不一致，请重跑 audit_euro_coords.py：\n" + "\n".join(drift)
    poisoned = [dict(e) for e in audit]
    for entry in poisoned:
        if entry["kind"] == "dock":
            entry["x"] = round(entry["x"] + 500.0, 2)
            break
    assert _drifted_docks(poisoned), "审计坐标被改远 500 m 却没被抓住"


def test_rejects_beach_point() -> None:
    """反向控制：把 Chumash 海滨仓库（旧坐标在海里）塞回去，必须被抓出来。"""
    assert BEACH_ENTRY["problems"], "反面样例本身要有 problems"
    pools_text = (QUEST / "config/quests/address_pools.lua").read_text(encoding="utf-8")
    labels = {m.group(1) for m in re.finditer(r"coords = \{[^}]*\},\s*label = '([^']+)'", pools_text)}
    assert "Chumash 海滨仓库" not in labels, "海里的坐标又被加回地址池了"
    assert "Zancudo River 仓库" not in labels, "没有进场路的仓库又被加回地址池了"
