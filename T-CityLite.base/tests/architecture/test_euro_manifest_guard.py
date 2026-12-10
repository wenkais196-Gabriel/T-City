"""欧卡货单 manifest 的结构自洽性 —— S6f（#589）的架构护栏。

`logistics_manifest` 是欧卡结算 / 超载 / 时效的事实源（S6a–S6e）。下面三种形状
不是运行时能兜的配置错误，必须在架构层拦住：

  * `par_min >= hard_limit_min`：交付段一出发就注定超硬上限 → 每趟都被拒收；
  * `units <= 0`：件数层按「全缺」结算 → 运费扣光；
  * `weight_kg` 超过车型上限却没有 `overload_allowed`：把设计外的超载罚款
    带进每一趟（超大件是唯一显式豁免：罚款是已知成本，见模板注释）。

反向校验（名字带 rejects）：拿真实模板改出上述形状，`manifest_problems`
必须报错。这样这条护栏不是「存在即正确」的静态断言。
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

BASE = Path(__file__).resolve().parents[2]
REPO = BASE.parent
sys.path.insert(0, str(REPO / "tools/dev"))

import quest_econ  # noqa: E402  # type: ignore[reportMissingImports]

LOGISTICS_CONFIG = (
    BASE / "resources/[custom]/custom-quest/config/quests/quest_logistics.lua")

#: 欧卡 12 条：存量 9 条 + S6d 的 3 条分档合同。
EURO_IDS = (
    "euro_trucking_steel",
    "euro_trucking_heavy_trailer",
    "euro_fuel_tanker",
    "euro_container_haul",
    "euro_car_transport",
    "euro_refrigerated",
    "euro_oversized_construction",
    "euro_timber_haul",
    "euro_multi_stop_courier",
    "euro_v2_reefer",
    "euro_v2_hazmat",
    "euro_v2_blackmarket",
)

MANIFEST_RE = re.compile(r"\blogistics_manifest\s*=\s*\{")


def _manifest(block: str) -> str | None:
    match = MANIFEST_RE.search(block)
    if not match:
        return None
    return quest_econ._braced_block(block, match.end() - 1)


def _number(manifest: str, name: str) -> float | None:
    match = re.search(rf"\b{re.escape(name)}\s*=\s*(-?[\d.]+)", manifest)
    return float(match.group(1)) if match else None


def _class_limits(manifest: str) -> dict[int, float]:
    """`class_limits = { [10] = 32000, [11] = 8000 }` → {10: 32000, 11: 8000}。"""
    match = re.search(r"\bclass_limits\s*=\s*\{", manifest)
    if not match:
        return {}
    body = quest_econ._braced_block(manifest, match.end() - 1)
    return {
        int(class_id): float(limit)
        for class_id, limit in re.findall(r"\[(\d+)\]\s*=\s*([\d.]+)", body)
    }


def manifest_problems(block: str) -> list[str]:
    """返回 manifest 的结构问题；空列表 = 自洽。

    车型上限取 `class_limits` 的最大值（任务允许的最佳车型；运行时
    `WeightLimitFor` 就按这个顺序查表）。没有 class_limits 时才回退
    `max_weight_kg`。`overload_allowed = true` 是唯一豁免（超大件）。
    """
    manifest = _manifest(block)
    if manifest is None:
        return ["缺少 logistics_manifest"]

    problems: list[str] = []

    units = _number(manifest, "units")
    if units is None or units <= 0:
        problems.append(f"units={units:g} 必须 > 0" if units is not None
                        else "缺少 units")

    par = _number(manifest, "par_min")
    hard = _number(manifest, "hard_limit_min")
    if par is None or hard is None:
        problems.append("par_min / hard_limit_min 必须显式声明")
    elif not (0 < par < hard):
        problems.append(
            f"par_min={par:g} 必须 > 0 且 < hard_limit_min={hard:g}"
            "（否则交付段注定超硬上限）")

    weight = _number(manifest, "weight_kg")
    if weight is None or weight <= 0:
        problems.append(f"weight_kg={weight:g} 必须 > 0" if weight is not None
                        else "缺少 weight_kg")

    limits = _class_limits(manifest)
    nominal = _number(manifest, "max_weight_kg")
    limit = max(limits.values()) if limits else nominal
    if limit is None or limit <= 0:
        problems.append("class_limits / max_weight_kg 至少要有一个 > 0 的车型上限")

    overload_allowed = (
        re.search(r"\boverload_allowed\s*=\s*true\b", manifest) is not None)
    if (weight is not None and weight > 0 and limit is not None and limit > 0
            and weight > limit and not overload_allowed):
        problems.append(
            f"weight_kg={weight:g} 超过车型上限 {limit:g}，且未标 overload_allowed")

    return problems


def _euro_blocks() -> dict[str, str]:
    text = LOGISTICS_CONFIG.read_text(encoding="utf-8")
    blocks = quest_econ.template_blocks(text)
    missing = [qid for qid in EURO_IDS if qid not in blocks]
    assert not missing, f"quest_econ 切不出这些欧卡模板：{missing}"
    return {qid: blocks[qid] for qid in EURO_IDS}


def test_euro_manifest_limits_rejects_inconsistent_shapes():
    """正向：12 条欧卡模板全部自洽；反向：四种坏形状都必须被报出来。"""
    blocks = _euro_blocks()
    problems = {qid: manifest_problems(block) for qid, block in blocks.items()}
    assert not any(problems.values()), "这些欧卡 manifest 不自洽：\n" + "\n".join(
        f"  {qid}: {'；'.join(items)}" for qid, items in problems.items() if items)

    steel = blocks["euro_trucking_steel"]
    par = _number(_manifest(steel), "par_min")
    assert par is not None and par > 1, "steel 的 par_min 形状变了，反向注入目标不存在"

    # 反向 1：hard_limit_min 比 par_min 还小 → 时效层永远拒收。
    broken = re.sub(r"\bhard_limit_min\s*=\s*\d+",
                    f"hard_limit_min = {par - 1:g}", steel, count=1)
    assert broken != steel
    hard_problems = manifest_problems(broken)
    assert any("hard_limit_min" in item for item in hard_problems), (
        f"hard_limit_min < par_min 没有被判红：{hard_problems}")

    # 反向 2：units = 0 → 交付时按全缺扣光运费。
    broken = re.sub(r"\bunits\s*=\s*\d+", "units = 0", steel, count=1)
    assert broken != steel
    assert any("units=0" in item for item in manifest_problems(broken))

    # 反向 3：weight_kg 超过车型上限且没有 overload_allowed。
    broken = re.sub(r"\bweight_kg\s*=\s*\d+", "weight_kg = 99999", steel, count=1)
    assert broken != steel
    assert any("overload_allowed" in item for item in manifest_problems(broken))

    # 反向 4：超大件的豁免不是永久的 —— 删掉 flag 就必须报载重超限。
    oversized = blocks["euro_oversized_construction"]
    assert "overload_allowed = true" in oversized
    broken = re.sub(r"\s*\boverload_allowed\s*=\s*true\s*,?", "", oversized, count=1)
    assert broken != oversized
    assert any("overload_allowed" in item for item in manifest_problems(broken))

    # 反向 5：没有 manifest 的模板不能被漏过。
    assert manifest_problems("id = 'euro_probe', steps = {}") == ["缺少 logistics_manifest"]
