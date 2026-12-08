"""S6d（#587）—— 欧卡身份：trucker 四档 / 运费系数快照 / 三条分档合同 / 手机展示。

分两层：
  • 静态契约：
      - 存量 9 条模板**不加**档位门槛（V6 表决 3:0），新 3 条 `euro_v2_*` 才写
        `logistics_tier`；三条都登记进 `quest_econ.GATED_TIERS`（中技能档）；
      - 阈值 0/417/1667/4167 与系数 1.00/1.05/1.10/1.15 写在 tiers 模块；
      - 手机 quests app 暴露 `trucker` 查询；Quests/JobBoard 的职业档案卡渲染「可接合同」，
        Quests 列表把未达档位的合同灰显而不是隐藏。
  • 运行时探针（fixtures/euro_identity_probe.lua）：真加载 tiers + validators + manager，
    验四档边界、trucker→trucking 回退、416/1666/4166 拒单、417/1667/4167 接单、
    危险品仍需 hazmat、接单后 rep 变化不影响本趟系数、结算只读 manifest、档案差额。

反向用例（每条都把源码改成错误形状，探针必须红）：
  1. 熟练阈值 417 → 416（rep 416 也能接熟练单）；
  2. 删掉接单时的 SnapshotAccept（系数在 bind 时按实时 rep 重算）；
  3. 删掉 TrackQuest 的档位闸（rep 416 也能接）；
  4. 结算按固定 ×1.15（而不是 manifest 快照）。
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
REPO = BASE.parent
QUEST = BASE / "resources/[custom]/custom-quest"
TIERS = QUEST / "server/quest_logistics_tiers.lua"
VALIDATORS = QUEST / "server/quest_logistics_validators.lua"
MANAGER = QUEST / "server/quest_manager.lua"
LOGISTICS_CONFIG = QUEST / "config/quests/quest_logistics.lua"
PHONE_QUESTS = BASE / "resources/[custom]/custom-phone/server/apps/quests.lua"
PHONE_UI = BASE / "resources/[custom]/custom-phone/web/src/apps/Quests.svelte"
JOB_BOARD_UI = BASE / "resources/[custom]/custom-phone/web/src/apps/JobBoard.svelte"
FIXTURE = Path(__file__).resolve().parent / "fixtures" / "euro_identity_probe.lua"

sys.path.insert(0, str(REPO / "tools" / "dev"))
import quest_econ  # noqa: E402  # type: ignore[reportMissingImports]

from lua_probe import failed_names, parse_probe, run_probe_process  # noqa: E402

LEGACY_IDS = (
    "euro_trucking_steel",
    "euro_trucking_heavy_trailer",
    "euro_fuel_tanker",
    "euro_container_haul",
    "euro_car_transport",
    "euro_refrigerated",
    "euro_oversized_construction",
    "euro_timber_haul",
    "euro_multi_stop_courier",
)

V2_TIERS = {
    "euro_v2_reefer": "journeyman",
    "euro_v2_hazmat": "expert",
    "euro_v2_blackmarket": "master",
}


# ---------------------------------------------------------------------------
# 静态契约
# ---------------------------------------------------------------------------

def _blocks() -> dict[str, str]:
    text = LOGISTICS_CONFIG.read_text(encoding="utf-8")
    return quest_econ.template_blocks(text)


def logistics_tier_of(block: str) -> str | None:
    match = re.search(r"\blogistics_tier\s*=\s*'([a-z_]+)'", block)
    return match.group(1) if match else None


def v2_contract_problems(blocks: dict[str, str], tiers: dict[str, str]) -> list[str]:
    problems: list[str] = []
    for quest_id, expected_tier in tiers.items():
        block = blocks.get(quest_id)
        if block is None:
            problems.append(f"{quest_id}: quest_econ 切不出模板")
            continue
        got = logistics_tier_of(block)
        if got != expected_tier:
            problems.append(f"{quest_id}: logistics_tier={got!r}，期望 {expected_tier!r}")
        if "logistics_manifest" not in block:
            problems.append(f"{quest_id}: 缺 logistics_manifest")
    return problems


def legacy_contract_problems(blocks: dict[str, str], legacy_ids: tuple[str, ...]) -> list[str]:
    """存量 9 条不许加档位门槛（V6）——出现 logistics_tier 就是回归。"""
    return [
        f"{quest_id}: 存量模板出现了 logistics_tier={logistics_tier_of(blocks[quest_id])!r}"
        for quest_id in legacy_ids
        if quest_id in blocks and logistics_tier_of(blocks[quest_id]) is not None
    ]


def gated_tier_problems(mapping: dict[str, str]) -> list[str]:
    """三条分档合同必须显式登记为 mid；漏一条闸门就静默失效。"""
    return [
        f"{quest_id}: GATED_TIERS 里是 {mapping.get(quest_id)!r}，期望 'mid'"
        for quest_id in V2_TIERS
        if mapping.get(quest_id) != "mid"
    ]


def test_v2_contracts_carry_tier_and_manifest():
    blocks = _blocks()
    problems = v2_contract_problems(blocks, V2_TIERS)
    assert not problems, "\n".join(problems)

    reefer = blocks["euro_v2_reefer"]
    hazmat = blocks["euro_v2_hazmat"]
    blackmarket = blocks["euro_v2_blackmarket"]
    assert re.search(r"\bhazard\s*=\s*1\b", reefer), "冷链合同 hazard 应为 1"
    assert re.search(r"\btemp_c\s*=\s*-18\b", reefer), "冷链合同带 temp_c=-18"
    assert re.search(r"\bhazard\s*=\s*2\b", hazmat), "危险品合同 hazard 应为 2（触发 hazmat 许可）"
    assert re.search(r"consignee\s*=\s*'police_seized'", blackmarket), (
        "黑市合同 consignee 必须是 police_seized（S6b 黑市价/证物仓分支）")


def test_v2_contract_rule_rejects_a_missing_or_wrong_tier():
    """反向：漏写档位/写错档位都必须判红。"""
    blocks = _blocks()
    broken = dict(blocks)
    broken["euro_v2_reefer"] = re.sub(
        r"\blogistics_tier\s*=\s*'journeyman'", "logistics_tier = 'apprentice'",
        broken["euro_v2_reefer"], count=1)
    assert v2_contract_problems(broken, V2_TIERS), "档位写错后检查仍然通过"

    removed = dict(blocks)
    removed["euro_v2_hazmat"] = re.sub(
        r"\n\s*logistics_tier\s*=\s*'expert'", "", removed["euro_v2_hazmat"], count=1)
    assert v2_contract_problems(removed, V2_TIERS), "删掉档位后检查仍然通过"


def test_legacy_nine_templates_stay_ungated():
    blocks = _blocks()
    problems = legacy_contract_problems(blocks, LEGACY_IDS)
    assert not problems, "\n".join(problems)

    # 反向控制：给存量模板塞一个档位门槛，必须被判红。
    mutated = dict(blocks)
    mutated["euro_trucking_steel"] = mutated["euro_trucking_steel"].replace(
        "level = 1,", "level = 1,\n        logistics_tier = 'master',", 1)
    assert legacy_contract_problems(mutated, LEGACY_IDS), "存量模板加了门槛却没被判红"


def test_v2_contracts_are_in_quest_econ_gate():
    problems = gated_tier_problems(quest_econ.GATED_TIERS)
    assert not problems, "\n".join(problems)
    assert set(V2_TIERS) <= set(quest_econ.GATED_TIERS), "分档合同漏登记进 quest_econ"

    # 反向：从清单里拿掉一条，必须是红。
    missing = dict(quest_econ.GATED_TIERS)
    missing.pop("euro_v2_blackmarket")
    assert gated_tier_problems(missing), "漏登记黑市合同后检查仍然通过"


def test_tier_module_pins_thresholds_and_multipliers():
    source = TIERS.read_text(encoding="utf-8")
    pins = (
        r"key = 'apprentice', label = '学徒', min = 0,\s+multiplier = 1\.00",
        r"key = 'journeyman', label = '熟练', min = 417,\s+multiplier = 1\.05",
        r"key = 'expert',\s+label = '专家', min = 1667, multiplier = 1\.10",
        r"key = 'master',\s+label = '资深', min = 4167, multiplier = 1\.15",
    )
    for pattern in pins:
        assert re.search(pattern, source), f"四档定义形状变了：{pattern}"
    assert "rep_gain.trucker" in source or "trucker" in source


def test_manager_gates_and_snapshots_freight_tier():
    source = MANAGER.read_text(encoding="utf-8")
    assert "QuestLogisticsTiers.CheckAccess" in source, "TriggerQuest 没有接档位准入闸"
    assert "QuestLogisticsTiers.SnapshotAccept" in source, "TriggerQuest 没有快照运费系数"
    assert "template.logistics_tier" in source


def test_phone_exposes_trucker_tier_and_renders_contracts():
    app = PHONE_QUESTS.read_text(encoding="utf-8")
    assert "trucker = function" in app, "手机 quests app 缺 trucker 查询"
    assert "GetTruckerTier" in app, "trucker 查询没有走 custom-quest 导出"

    quests_ui = PHONE_UI.read_text(encoding="utf-8")
    for token in ("可接合同", "contracts", "lockedContracts", "contract_tier", "还差"):
        assert token in quests_ui, f"Quests.svelte 缺 {token}"
    assert "class=\"blocked\"" in quests_ui or "class:blocked" in quests_ui, (
        "未达档位的合同没有灰显")

    job_ui = JOB_BOARD_UI.read_text(encoding="utf-8")
    for token in ("可接合同", "trucker", "contracts", "还差", "locked"):
        assert token in job_ui, f"JobBoard.svelte 缺 {token}"
    assert "contract-row" in job_ui, "JobBoard 没有把未达档位的合同灰显"


# ---------------------------------------------------------------------------
# 运行时探针
# ---------------------------------------------------------------------------

def _run(tiers: Path = TIERS, validators: Path = VALIDATORS, manager: Path = MANAGER):
    return run_probe_process(FIXTURE, tiers, validators, manager)


def test_euro_identity_probe_passes():
    proc = _run()
    data = parse_probe(proc)
    assert proc.returncode == 0, f"探针失败：\n{proc.stdout}\n{proc.stderr}"
    assert data["ok"] is True and data["failed"] == 0, (
        "有用例失败：\n"
        + "\n".join(f"  {row['name']}: {row['detail']}"
                    for row in data["results"] if not row["ok"])
    )
    names = {row["name"] for row in data["results"]}
    assert {
        "tier_boundaries_and_multipliers", "legacy_trucking_rep_fallback",
        "journeyman_rejected_at_416", "journeyman_accepted_at_417",
        "expert_rejected_at_1666", "expert_accepted_at_1667_with_hazmat",
        "expert_still_needs_hazmat_license",
        "master_rejected_at_4166", "master_accepted_at_4167",
        "freight_multiplier_snapshotted_at_accept",
        "settlement_uses_snapshot_not_live_rep",
        "profile_next_threshold_and_deficit",
        "profile_hides_no_contracts_but_locks_them",
        "profile_master_has_no_next_threshold",
    } <= names, "探针没有覆盖关键判据"


# ---------------------------------------------------------------------------
# 反向用例 1：熟练阈值 417 → 416 → rep 416 也能接 → 探针必须红
# ---------------------------------------------------------------------------

def test_journeyman_threshold_mutation_rejects(tmp_path: Path):
    old = "key = 'journeyman', label = '熟练', min = 417,  multiplier = 1.05"
    text = TIERS.read_text(encoding="utf-8")
    assert old in text, "四档定义形状变了，反向注入目标不存在"
    mutant = tmp_path / "tiers_threshold_416.lua"
    mutant.write_text(text.replace(old, "key = 'journeyman', label = '熟练', min = 416,  multiplier = 1.05", 1),
                      encoding="utf-8")

    proc = _run(tiers=mutant)
    assert proc.returncode != 0, "熟练阈值改成 416 后探针仍然通过 —— rep 416 能接熟练单"
    failed = failed_names(parse_probe(proc))
    assert "journeyman_rejected_at_416" in failed or "tier_boundaries_and_multipliers" in failed


# ---------------------------------------------------------------------------
# 反向用例 2：删掉接单快照 → bind 时按实时 rep 重算 → 探针必须红
# ---------------------------------------------------------------------------

def test_accept_snapshot_removal_mutation_rejects(tmp_path: Path):
    old = ("        local ok, err = pcall(QuestLogisticsTiers.SnapshotAccept, "
           "citizenid, Player, questId)\n")
    text = MANAGER.read_text(encoding="utf-8")
    assert old in text, "接单快照代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "quest_manager_no_snapshot.lua"
    mutant.write_text(text.replace(old, "        local ok, err = true, nil  -- mutated\n", 1),
                      encoding="utf-8")

    proc = _run(manager=mutant)
    assert proc.returncode != 0, "删掉接单快照后探针仍然通过 —— 系数按 bind/结算时 rep 漂移"
    assert "freight_multiplier_snapshotted_at_accept" in failed_names(parse_probe(proc))


# ---------------------------------------------------------------------------
# 反向用例 3：删掉档位闸 → rep 416 也能接 → 探针必须红
# ---------------------------------------------------------------------------

def test_tier_gate_removal_mutation_rejects(tmp_path: Path):
    old = ("        local allowed, tierMessage = QuestLogisticsTiers.CheckAccess(Player, template)\n"
           "        if not allowed then\n"
           "            return false, tierMessage\n"
           "        end\n")
    text = MANAGER.read_text(encoding="utf-8")
    assert old in text, "档位闸代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "quest_manager_no_tier_gate.lua"
    mutant.write_text(text.replace(old, "        -- mutated: tier gate removed\n", 1),
                      encoding="utf-8")

    proc = _run(manager=mutant)
    assert proc.returncode != 0, "删掉档位闸后探针仍然通过 —— rep 416 接走了熟练单"
    failed = failed_names(parse_probe(proc))
    assert "journeyman_rejected_at_416" in failed


# ---------------------------------------------------------------------------
# 反向用例 4：结算按固定 ×1.15（模拟按实时 rep 算）→ 探针必须红
# ---------------------------------------------------------------------------

def test_settlement_live_multiplier_mutation_rejects(tmp_path: Path):
    old = "    local multiplier = tonumber(record.manifest.freight_multiplier) or 1.0\n"
    text = VALIDATORS.read_text(encoding="utf-8")
    assert old in text, "结算读 manifest 系数的代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "validators_live_multiplier.lua"
    mutant.write_text(
        text.replace(old, "    local multiplier = 1.15  -- mutated: live master rep\n", 1),
        encoding="utf-8")

    proc = _run(validators=mutant)
    assert proc.returncode != 0, "结算固定按 ×1.15 后探针仍然通过 —— 快照语义没被守住"
    assert "settlement_uses_snapshot_not_live_rep" in failed_names(parse_probe(proc))
