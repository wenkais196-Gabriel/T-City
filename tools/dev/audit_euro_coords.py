#!/usr/bin/env python3
"""欧卡（euro）坐标审计：用 GTA V 车辆节点图给每个坐标找「语义支撑」。

判定规则（三条，全部可机械复核）：

1. 60 m 内必须有道路节点 —— 否则货车没有进场路（山坡、沙滩、空地）；
2. 最近节点不能是 IsOnWater —— 否则坐标在水里/海滩；
3. 与最近节点的高差 ≤ 18 m —— 否则坐标悬空（屋顶、峡谷底部、离地）。

数据来源：https://github.com/VIRUXE/gtav-coordinate-lookup 的 data/nodes.zip
（GTA V 车辆节点图，21.2 万节点，含 StreetName / IsOnWater / IsGravelRoad / Position）。

用法：

    python3 tools/dev/audit_euro_coords.py --nodes <nodes.zip> \
        --out T-CityLite.base/tests/architecture/fixtures/euro_coord_audit.json

输出的 JSON 是**入库的**审计证据，`test_euro_coord_audit.py` 拿它和配置逐点比对。
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
import zipfile
from pathlib import Path

RESOURCE = Path("resources/[custom]/custom-quest")
GARAGES_CONFIG = Path("resources/[qb]/qb-garages/config.lua")
EURO_POOLS = ("sandy_shores_rural", "paleto_bay_north", "port_logistics")
# 大车车库：总站车库 + 两个既有的 rig 车库（用来证明新点不是例外）
AUDITED_GARAGES = ("porttruckdepot", "rigdepot", "dumborigparking")

MAX_ROAD_DIST_M = 60.0     # 进场路最大距离
MAX_Z_OFFSET_M = 18.0      # 与路面最大高差

NODE_RE = re.compile(
    r'"StreetName":\s*"([^"]*)",\s*'
    r'"IsValidForGps":\s*(true|false),\s*'
    r'"IsJunction":\s*(true|false),\s*'
    r'"IsFreeway":\s*(true|false),\s*'
    r'"IsGravelRoad":\s*(true|false),\s*'
    r'"IsBackroad":\s*(true|false),\s*'
    r'"IsOnWater":\s*(true|false),\s*'
    r'"IsPedCrossway":\s*(true|false),.*?'
    r'"Position":\s*\{\s*"X":\s*(-?[\d.]+),\s*"Y":\s*(-?[\d.]+),\s*"Z":\s*(-?[\d.]+)',
    re.S,
)
COORDS_RE = re.compile(
    r"coords = \{\s*x\s*=\s*(-?[\d.]+),\s*y\s*=\s*(-?[\d.]+),\s*z\s*=\s*(-?[\d.]+)\s*\}"
    r"(?:,\s*label = '([^']+)')?"
)
QUEST_RE = re.compile(r"id = '(euro_[a-z0-9_]+)'")


def load_nodes(zip_path: Path) -> list[dict]:
    with zipfile.ZipFile(zip_path) as zf:
        names = [n for n in zf.namelist() if n.endswith(".json")]
        raw = zf.read(names[0]).decode("utf-8", "replace")
    nodes = []
    for m in NODE_RE.finditer(raw):
        nodes.append({
            "street": m.group(1),
            "gravel": m.group(5) == "true",
            "backroad": m.group(6) == "true",
            "water": m.group(7) == "true",
            "x": float(m.group(9)),
            "y": float(m.group(10)),
            "z": float(m.group(11)),
        })
    if not nodes:
        raise SystemExit(f"{zip_path}: 没解析出节点，格式变了？")
    return nodes


class Nearest:
    """100 m 网格 + 3×3 邻格搜索（21 万节点下毫秒级）。"""

    CELL = 100.0

    def __init__(self, nodes: list[dict]) -> None:
        self.nodes = nodes
        self.grid: dict[tuple[int, int], list[dict]] = {}
        for n in nodes:
            self.grid.setdefault((int(n["x"] // self.CELL), int(n["y"] // self.CELL)), []).append(n)

    def __call__(self, x: float, y: float) -> tuple[dict, float]:
        cx, cy = int(x // self.CELL), int(y // self.CELL)
        best, best_d = None, float("inf")
        for dx in range(-2, 3):
            for dy in range(-2, 3):
                for n in self.grid.get((cx + dx, cy + dy), ()):
                    d = math.hypot(n["x"] - x, n["y"] - y)
                    if d < best_d:
                        best, best_d = n, d
        if best is None:                       # 掉进空白格：退化为全量
            for n in self.nodes:
                d = math.hypot(n["x"] - x, n["y"] - y)
                if d < best_d:
                    best, best_d = n, d
        if best is None:
            raise SystemExit("节点图为空，无法审计")
        return best, best_d


def audit_point(nearest: Nearest, kind: str, key: str, x: float, y: float, z: float) -> dict:
    node, dist = nearest(x, y)
    problems = []
    if node["water"]:
        problems.append("nearest_node_on_water")
    if dist > MAX_ROAD_DIST_M:
        problems.append(f"no_road_within_{dist:.0f}m")
    if abs(node["z"] - z) > MAX_Z_OFFSET_M:
        problems.append(f"z_offset_{abs(node['z'] - z):.0f}m")
    return {
        "kind": kind,
        "key": key,
        "x": round(x, 2),
        "y": round(y, 2),
        "z": round(z, 2),
        "node": {
            "x": round(node["x"], 2),
            "y": round(node["y"], 2),
            "z": round(node["z"], 2),
            "street": node["street"] or None,
            "gravel": node["gravel"],
            "water": node["water"],
        },
        "dist_m": round(dist, 1),
        "problems": problems,
    }


def read_pools(text: str) -> dict[str, list[tuple[float, float, float, str]]]:
    pools: dict[str, list[tuple[float, float, float, str]]] = {}
    for m in re.finditer(r"^    ([a-z_]+) = \{", text, re.M):
        name = m.group(1)
        body = text[m.end():text.find("\n    },", m.end())]
        pools[name] = [
            (float(c.group(1)), float(c.group(2)), float(c.group(3)), c.group(4) or "")
            for c in COORDS_RE.finditer(body)
        ]
    return pools


def read_garages(text: str) -> dict[str, dict]:
    """从 qb-garages/config.lua 里抠出车库的 takeVehicle 与 spawnPoint 坐标。

    只做「够用」的解析：`id = {` 到下一个同级 `},` 之间取 vector3/vector4。
    不做 Lua 求值 —— 这个文件是数据表，正则足够且没有执行副作用。
    """
    garages: dict[str, dict] = {}
    for block in re.finditer(r"^\s{4}([A-Za-z0-9_]+) = \{(.*?)^\s{4}\},", text, re.M | re.S):
        body = block.group(2)
        take = re.search(r"takeVehicle = vector3\((-?[\d.]+),\s*(-?[\d.]+),\s*(-?[\d.]+)\)", body)
        if not take:
            continue
        spawn = [
            (float(m.group(1)), float(m.group(2)), float(m.group(3)), float(m.group(4)))
            for m in re.finditer(
                r"vector4\((-?[\d.]+),\s*(-?[\d.]+),\s*(-?[\d.]+),\s*(-?[\d.]+)\)", body)
        ]
        garages[block.group(1)] = {
            "take": (float(take.group(1)), float(take.group(2)), float(take.group(3))),
            "spawn": spawn,
        }
    return garages


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--resource", type=Path, default=RESOURCE,
                    help="custom-quest 资源目录（含 config/quests）")
    ap.add_argument("--nodes", type=Path, required=True, help="nodes.zip")
    ap.add_argument("--out", type=Path, required=True, help="输出的审计 JSON")
    args = ap.parse_args()

    nearest = Nearest(load_nodes(args.nodes))
    quests_dir = args.resource / "config/quests"

    entries: list[dict] = []
    pools = read_pools((quests_dir / "address_pools.lua").read_text(encoding="utf-8"))
    for pool in EURO_POOLS:
        for x, y, z, label in pools.get(pool, []):
            entries.append(audit_point(nearest, "pool", f"{pool}/{label}", x, y, z))

    docks = json.loads((quests_dir / "cargo_docks.json").read_text(encoding="utf-8"))["docks"]
    for dock in docks:
        entries.append(audit_point(nearest, "dock", dock["id"], dock["x"], dock["y"], dock["z"]))

    logistics = (quests_dir / "quest_logistics.lua").read_text(encoding="utf-8")
    for quest_id in QUEST_RE.findall(logistics):
        chunk = logistics[logistics.find(f"id = '{quest_id}'"):][:6000]
        pickup = COORDS_RE.search(chunk)
        if pickup:
            entries.append(audit_point(
                nearest, "pickup", quest_id,
                float(pickup.group(1)), float(pickup.group(2)), float(pickup.group(3))))
        dest = re.search(
            r"destCoords = \{ x = (-?[\d.]+), y = (-?[\d.]+), z = (-?[\d.]+)", chunk)
        if dest:
            entries.append(audit_point(
                nearest, "dest", quest_id,
                float(dest.group(1)), float(dest.group(2)), float(dest.group(3))))

    if GARAGES_CONFIG.exists():
        garages = read_garages(GARAGES_CONFIG.read_text(encoding="utf-8"))
        for garage_id in AUDITED_GARAGES:
            garage = garages.get(garage_id)
            if garage is None:
                print(f"  ⚠️ 车库 {garage_id} 不存在于 {GARAGES_CONFIG}", file=sys.stderr)
                continue
            tx, ty, tz = garage["take"]
            entries.append(audit_point(nearest, "garage_take", garage_id, tx, ty, tz))
            for index, (sx, sy, sz, _h) in enumerate(garage["spawn"]):
                entries.append(audit_point(
                    nearest, "garage_spawn", f"{garage_id}#{index + 1}", sx, sy, sz))

    payload = {
        "generated_by": "tools/dev/audit_euro_coords.py",
        "source": "GTA V vehicle node graph (gtav-coordinate-lookup data/nodes.zip)",
        "rules": {"max_road_dist_m": MAX_ROAD_DIST_M, "max_z_offset_m": MAX_Z_OFFSET_M},
        "entries": entries,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(payload, ensure_ascii=False, indent=1), encoding="utf-8")

    bad = [e for e in entries if e["problems"]]
    print(f"审计 {len(entries)} 个点 → {args.out}")
    for e in bad:
        print(f"  ⚠️ {e['kind']:6s} {e['key'][:40]:42s} {', '.join(e['problems'])}")
    print(f"异常 {len(bad)} 个")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
