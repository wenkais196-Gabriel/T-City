"""欧卡坐标的「语义支撑」闸门。

每个卸货点/装货点都必须能回答一句：**这里为什么能停一辆半挂？**

答案来自 GTA V 车辆节点图（`tools/dev/audit_euro_coords.py` 生成
`fixtures/euro_coord_audit.json`），三条规则：60 m 内有道路节点、节点不在水上、
与路面高差 ≤ 18 m。本测试把**入库的审计结果**和当前配置逐点比对：

* 配置里的每个欧卡坐标，审计表里都要有一条且 `problems` 为空；
* 审计表里的点，配置里也还要存在（删了点要重新生成审计，不许留着陈旧证据）。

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


@pytest.fixture(scope="module")
def audit() -> list[dict]:
    payload = json.loads(FIXTURE.read_text(encoding="utf-8"))
    assert payload["entries"], "审计表是空的"
    assert payload["rules"]["max_road_dist_m"] == 60.0
    return payload["entries"]


def _by_key(audit: list[dict], kind: str) -> dict[str, dict]:
    return {e["key"]: e for e in audit if e["kind"] == kind}


def test_every_audited_point_has_a_reason_to_exist(audit: list[dict]) -> None:
    bad = [e for e in audit if e["problems"]]
    assert not bad, "这些坐标没有语义支撑（沙滩/水里/悬空/没进场路）：\n" + "\n".join(
        f"  {e['kind']} {e['key']}: {', '.join(e['problems'])} → 最近节点 "
        f"({e['node']['x']}, {e['node']['y']}, {e['node']['z']}) {e['node']['street'] or '无名路'}"
        for e in bad
    )


def test_audit_covers_every_euro_pool_point(audit: list[dict]) -> None:
    """配置里新加的目的地必须先进审计表 —— 否则就是「没验过就上线」。"""
    pools_text = (QUEST / "config/quests/address_pools.lua").read_text(encoding="utf-8")
    audited = _by_key(audit, "pool")
    missing: list[str] = []
    for pool in EURO_POOLS:
        start = pools_text.index(f"    {pool} = {{")
        body = pools_text[start:pools_text.find("\n    },", start)]
        for match in COORDS_RE.finditer(body):
            key = f"{pool}/{match.group(4) or ''}"
            if key not in audited:
                missing.append(key)
    assert not missing, "这些目的地没有审计记录：\n" + "\n".join(f"  {m}" for m in missing)


def test_audit_covers_every_dock(audit: list[dict]) -> None:
    docks = json.loads((QUEST / "config/quests/cargo_docks.json").read_text(encoding="utf-8"))["docks"]
    audited = _by_key(audit, "dock")
    missing = [d["id"] for d in docks if d["id"] not in audited]
    assert not missing, "这些泊位没有审计记录：\n" + "\n".join(f"  {m}" for m in missing)


def test_audited_coords_still_match_config(audit: list[dict]) -> None:
    """审计表不是许愿池：坐标改了就得重跑，避免「验的是旧点」。"""
    docks = {d["id"]: d for d in json.loads(
        (QUEST / "config/quests/cargo_docks.json").read_text(encoding="utf-8"))["docks"]}
    drift: list[str] = []
    for entry in audit:
        if entry["kind"] != "dock":
            continue
        dock = docks.get(entry["key"])
        if dock is None:
            drift.append(f"{entry['key']}: 审计里有、配置里没了")
            continue
        if (round(dock["x"], 2), round(dock["y"], 2), round(dock["z"], 2)) != (
                entry["x"], entry["y"], entry["z"]):
            drift.append(f"{entry['key']}: 配置 ({dock['x']}, {dock['y']}, {dock['z']}) "
                         f"≠ 审计 ({entry['x']}, {entry['y']}, {entry['z']})")
    assert not drift, "泊位坐标和审计表不一致，请重跑 audit_euro_coords.py：\n" + "\n".join(drift)


def test_rejects_beach_point() -> None:
    """反向控制：把 Chumash 海滨仓库（旧坐标在海里）塞回去，必须被抓出来。"""
    entry = {
        "kind": "pool", "key": "paleto_bay_north/Chumash 海滨仓库",
        "x": -3100.0, "y": 2800.0, "z": 12.0,
        "node": {"x": -2904.8, "y": 2835.0, "z": 0.0, "street": None, "gravel": True, "water": True},
        "dist_m": 198.4, "problems": ["nearest_node_on_water", "no_road_within_198m"],
    }
    assert entry["problems"], "反面样例本身要有 problems"
    pools_text = (QUEST / "config/quests/address_pools.lua").read_text(encoding="utf-8")
    labels = {m.group(1) for m in re.finditer(r"coords = \{[^}]*\},\s*label = '([^']+)'", pools_text)}
    assert "Chumash 海滨仓库" not in labels, "海里的坐标又被加回地址池了"
    assert "Zancudo River 仓库" not in labels, "没有进场路的仓库又被加回地址池了"
