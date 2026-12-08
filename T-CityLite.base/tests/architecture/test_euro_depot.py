"""欧卡总站：接单/验车集中到一个货运公司，旁边有大车车库。

对标「出租车从出租车公司出发 / 公交从总站出发」：

* 港口那 8 条（钢材、重载、油罐、集装箱、冷藏、冷链 v2、危化、黑市）统一在
  `TRUCK_DEPOT`（港口货运总站）签到验车，取车走总站车库 `porttruckdepot`；
* 车行（运车）、伐木场（原木）、市区工场（超大件）、GO Postal（快递）各自保留自己的场站 ——
  它们本来就是不同的公司，硬搬会让玩家空驶 3–9 km；
* 车库遵循 `qb-garages` 的既有规范：`type = 'public'`（**不是 'depot'** —— 那个是扣押场，
  服务端对 type=='depot' 只查 `depotprice > 0` 的车，玩家自己停的车不会列出来）+
  `category = rig` + `requiredLicense = 'heavy'` + `spawnPoint` 至少两个车位
  （对齐同港口的 `dumborigparking`）。
"""

from __future__ import annotations

import json
import math
import re
from pathlib import Path

BASE = Path(__file__).resolve().parents[2]
QUESTS = BASE / "resources/[custom]/custom-quest/config/quests/quest_logistics.lua"
GARAGES = BASE / "resources/[qb]/qb-garages/config.lua"
AUDIT = Path(__file__).resolve().parent / "fixtures/euro_coord_audit.json"

PORT_QUESTS = (
    "euro_trucking_steel", "euro_trucking_heavy_trailer", "euro_fuel_tanker",
    "euro_container_haul", "euro_refrigerated", "euro_v2_reefer",
    "euro_v2_hazmat", "euro_v2_blackmarket",
)
OWN_YARD_QUESTS = {
    "euro_car_transport": (500.0, -2000.0),
    "euro_timber_haul": (-600.0, 5600.0),
    "euro_oversized_construction": (600.0, -200.0),
    "euro_multi_stop_courier": (69.09, 127.68),
}
DEPOT_GARAGE = "porttruckdepot"
COORDS_RE = re.compile(r"coords = \{ x = (-?[\d.]+), y = (-?[\d.]+), z = (-?[\d.]+) \}")
COORDS_ANY_RE = re.compile(r"coords = \{[^}]*\}")


def _quest_chunk(text: str, quest_id: str) -> str:
    start = text.index(f"id = '{quest_id}'")
    nxt = text.find("\n        id = 'euro_", start)
    return text[start:nxt if nxt > 0 else start + 8000]


def _first_step_coords(chunk: str) -> str | None:
    """首步的 coords —— 既可能是字面量，也可能是 `TRUCK_DEPOT` 引用。"""
    steps = chunk.find("steps = {")
    if steps < 0:
        return None
    match = COORDS_ANY_RE.search(chunk, steps)
    return match.group(0) if match else None


def _read_depot(text: str) -> tuple[float, float, float]:
    m = re.search(r"local TRUCK_DEPOT = \{ x = (-?[\d.]+), y = (-?[\d.]+), z = (-?[\d.]+) \}", text)
    assert m, "quest_logistics.lua 里没有 TRUCK_DEPOT 常量"
    return float(m.group(1)), float(m.group(2)), float(m.group(3))


def _read_garage(text: str, garage_id: str) -> str:
    start = text.index(f"    {garage_id} = {{")
    end = text.index("\n    },", start)
    return text[start:end]


def _garage_problems(text: str, garage_id: str, depot: tuple[float, float, float]) -> list[str]:
    problems: list[str] = []
    try:
        block = _read_garage(text, garage_id)
    except ValueError:
        return [f"没有 {garage_id} 这个车库"]

    if "type = 'depot'" in block:
        problems.append("用了 type = 'depot'（那是扣押场：只列 depotprice > 0 的车，"
                        "玩家自己停的车根本看不到）")
    if "type = 'public'" not in block:
        problems.append("不是 type = 'public'（普通停车场，才能存取自有车头）")
    if "category = Config.VehicleClass['rig']" not in block:
        problems.append("category 不是 rig（大车车头必须限制在工业/商用车型）")
    if "requiredLicense = 'heavy'" not in block:
        problems.append("没要求 heavy 执照（车头开出去就违规）")

    spawns = [tuple(map(float, m.groups())) for m in re.finditer(
        r"vector4\((-?[\d.]+),\s*(-?[\d.]+),\s*(-?[\d.]+),\s*(-?[\d.]+)\)", block)]
    if len(spawns) < 2:
        problems.append(f"车位只有 {len(spawns)} 个（至少 2 个，否则半挂会叠在一起）")
    for index, (_x, _y, _z, heading) in enumerate(spawns, 1):
        if not 0.0 <= heading < 360.0:
            problems.append(f"车位 {index} 朝向 {heading} 不在 [0,360)")

    take = re.search(r"takeVehicle = vector3\((-?[\d.]+),\s*(-?[\d.]+),\s*(-?[\d.]+)\)", block)
    if not take:
        return problems + ["没有 takeVehicle（玩家没地方取车）"]
    tx, ty, tz = (float(take.group(i)) for i in (1, 2, 3))
    depot_dist = math.dist((tx, ty, tz), depot)
    if depot_dist > 60.0:
        problems.append(f"取车点离总站签到点 {depot_dist:.0f} m（>60 m，玩家签到后还得跑一趟）")
    for index, (sx, sy, sz, _h) in enumerate(spawns, 1):
        if math.dist((sx, sy, sz), (tx, ty, tz)) > 60.0:
            problems.append(f"车位 {index} 离取车点超过 60 m")
    return problems


def _check_in_offenders(text: str) -> list[str]:
    offenders: list[str] = []
    for quest_id in PORT_QUESTS:
        coords = _first_step_coords(_quest_chunk(text, quest_id))
        if not coords or "TRUCK_DEPOT" not in coords:
            offenders.append(f"{quest_id}: {coords}")
    return offenders


def _own_yard_offenders(text: str) -> list[str]:
    offenders: list[str] = []
    for quest_id, (x, y) in OWN_YARD_QUESTS.items():
        coords = _first_step_coords(_quest_chunk(text, quest_id))
        if not coords:
            offenders.append(f"{quest_id}: 没找到首步坐标")
            continue
        if "TRUCK_DEPOT" in coords:
            offenders.append(f"{quest_id}: 被搬到了总站")
            continue
        literal = COORDS_RE.match(coords)
        if literal is None:
            offenders.append(f"{quest_id}: 首步坐标读不出来 → {coords}")
        elif not (abs(float(literal.group(1)) - x) < 1.0
                  and abs(float(literal.group(2)) - y) < 1.0):
            offenders.append(f"{quest_id}: 首步坐标变了 → {coords}")
    return offenders


def test_check_in_rejects_written_coords():
    """8 条港口任务必须引用 `TRUCK_DEPOT`；谁写死坐标，谁就得自己维护总站搬家。"""
    text = QUESTS.read_text(encoding="utf-8")
    offenders = _check_in_offenders(text)
    assert not offenders, (
        "这些港口任务没有在总站签到（应写 `coords = { x = TRUCK_DEPOT.x, ... }`）：\n"
        + "\n".join(offenders))

    written = text.replace(
        "coords = { x = TRUCK_DEPOT.x, y = TRUCK_DEPOT.y, z = TRUCK_DEPOT.z }",
        "coords = { x = 900.0, y = -3150.0, z = 6.0 }", 1)
    assert written != text, "注入锚点丢了"
    assert _check_in_offenders(written), "把总站引用改回写死坐标却没被抓住"


def test_own_yards_rejects_moved_check_in():
    """车行/伐木场/工场/GO Postal 是不同的公司，不能被一起搬到港口。"""
    text = QUESTS.read_text(encoding="utf-8")
    offenders = _own_yard_offenders(text)
    assert not offenders, "\n".join(offenders)

    moved = text.replace("coords = { x = 500.0, y = -2000.0, z = 20.0 }",
                         "coords = { x = TRUCK_DEPOT.x, y = TRUCK_DEPOT.y, z = TRUCK_DEPOT.z }", 1)
    assert moved != text, "注入锚点丢了"
    assert _own_yard_offenders(moved), "把车行搬到总站却没被抓住"


def test_garage_spec_rejects_off_spec_depot():
    text = QUESTS.read_text(encoding="utf-8")
    garage_text = GARAGES.read_text(encoding="utf-8")
    depot = _read_depot(text)
    problems = _garage_problems(garage_text, DEPOT_GARAGE, depot)
    assert not problems, "\n".join(problems)

    block = _read_garage(garage_text, DEPOT_GARAGE)
    degraded = garage_text.replace(
        block, block.replace("type = 'public'", "type = 'depot'"), 1)
    assert degraded != garage_text, "注入锚点丢了"
    assert any("扣押场" in p for p in _garage_problems(degraded, DEPOT_GARAGE, depot)), (
        "把 public 改成 depot（扣押场）却没被抓住")


def _missing_garage_audit(entries: list[dict]) -> list[str]:
    have = [e for e in entries
            if e["key"].startswith(DEPOT_GARAGE) and e["kind"].startswith("garage")]
    return [] if len(have) >= 3 else [DEPOT_GARAGE]


def test_garage_coords_rejects_unaudited_points():
    payload = json.loads(AUDIT.read_text(encoding="utf-8"))
    entries = payload["entries"]
    assert not _missing_garage_audit(entries), (
        "审计表里没有总站车库的坐标记录（取车点 + 2 个车位），请重跑 audit_euro_coords.py")
    bad = [e for e in entries
           if e["key"].startswith(DEPOT_GARAGE) and e["problems"]]
    assert not bad, "\n".join(f"{e['key']}: {e['problems']}" for e in bad)

    stripped = [e for e in entries if not e["key"].startswith(DEPOT_GARAGE)]
    assert _missing_garage_audit(stripped), "把车库坐标记录删光却没被抓住"


def test_rejects_spawn_slot_far_away():
    garage_text = GARAGES.read_text(encoding="utf-8")
    depot = _read_depot(QUESTS.read_text(encoding="utf-8"))
    broken = garage_text.replace("vector4(876.0, -3160.0, 5.0, 0.0)",
                                 "vector4(1876.0, -3160.0, 5.0, 0.0)", 1)
    assert broken != garage_text
    assert any("超过 60 m" in p for p in _garage_problems(broken, DEPOT_GARAGE, depot))


def test_rejects_garage_without_heavy_licence():
    garage_text = GARAGES.read_text(encoding="utf-8")
    depot = _read_depot(QUESTS.read_text(encoding="utf-8"))
    block = _read_garage(garage_text, DEPOT_GARAGE)
    broken = garage_text.replace(block, block.replace("requiredLicense = 'heavy'", ""), 1)
    assert any("heavy" in p for p in _garage_problems(broken, DEPOT_GARAGE, depot))
