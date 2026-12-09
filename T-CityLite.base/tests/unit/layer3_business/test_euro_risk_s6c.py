"""S6c（#586）—— 欧卡风险：超载罚款 / 危险品许可 / 保险。

分两层：
  • 静态契约：9 条欧卡 manifest 都带载重上限表（max_weight_kg + class_limits）；
    TriggerQuest 有 hazard>=2 的 hazmat 门控；custom-career 能授予 hazmat_license；
    手机任务卡把 insured 开关带到服务端；迁移/回滚说明存在。
  • 运行时探针：
      fixtures/euro_risk_probe.lua   — 真加载 validators + settle，验超载罚款
        （ceil(超载 t) × km × $3）、结算扣款、账单「超载罚款/保险费」两行、
        保险货损扣减减半 + 8% 保费、拒收不叠罚款/保费。
      fixtures/euro_hazard_probe.lua — 真跑 quest_manager.TriggerQuest，验无证拒单
        （不落库）、有证接单、普通货单不需要证、保险选项传入服务端选择表。

三条反向用例各自把源码改成错误形状，探针必须红：
  1. 跳过重量判定（limitKg > 0 and weightKg > limitKg → false）；
  2. 删掉危险品门控（无证也能接）；
  3. 保险后货损扣减不减半。
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
REPO = BASE.parent
QUEST = BASE / "resources/[custom]/custom-quest"
VALIDATORS = QUEST / "server/quest_logistics_validators.lua"
SETTLE = QUEST / "server/quest_settle.lua"
MANAGER = QUEST / "server/quest_manager.lua"
LOGISTICS_CONFIG = QUEST / "config/quests/quest_logistics.lua"
CAREER_MAIN = BASE / "resources/[custom]/custom-career/server/main.lua"
PHONE_QUESTS = BASE / "resources/[custom]/custom-phone/server/apps/quests.lua"
PHONE_UI = BASE / "resources/[custom]/custom-phone/web/src/apps/Quests.svelte"
MIGRATION_DOC = REPO / "docs/plan/jobs-content/20-euro-s6c-hazmat-migration.md"
RISK_FIXTURE = Path(__file__).resolve().parent / "fixtures" / "euro_risk_probe.lua"
HAZARD_FIXTURE = Path(__file__).resolve().parent / "fixtures" / "euro_hazard_probe.lua"

sys.path.insert(0, str(REPO / "tools" / "dev"))
import quest_econ  # noqa: E402  # type: ignore[reportMissingImports]

from lua_probe import failed_names, parse_probe, run_probe_process  # noqa: E402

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
)


# ---------------------------------------------------------------------------
# 静态契约
# ---------------------------------------------------------------------------

def manifest_block(block: str) -> str | None:
    match = re.search(r"logistics_manifest\s*=\s*\{", block)
    if not match:
        return None
    return quest_econ._braced_block(block, match.end() - 1)


def manifest_has_weight_limits(block: str) -> bool:
    braced = manifest_block(block)
    if braced is None:
        return False
    return bool(re.search(r"\bmax_weight_kg\s*=", braced)) and bool(
        re.search(r"\bclass_limits\s*=\s*\{", braced))


def manager_has_hazmat_gate(source: str) -> bool:
    """接单时必须查询 hazmat 许可，并给出中文拒绝原因。"""
    return (
        bool(re.search(r"HasLicense\s*\(\s*source\s*,\s*'hazmat'\s*\)", source))
        and "需要危险品运输许可" in source
        and "hazardLevel >= 2" in source
    )


def career_maps_hazmat(source: str) -> bool:
    """S4b 起 Add/Remove 共用一张 CERT_TO_QUAL 映射；两处都必须真的查它。"""
    return bool(re.search(r"hazmat_license\s*=\s*'hazmat'", source)) and (
        source.count("CERT_TO_QUAL[certId]") >= 2
    )


def _euro_blocks() -> dict[str, str]:
    text = LOGISTICS_CONFIG.read_text(encoding="utf-8")
    blocks = quest_econ.template_blocks(text)
    missing = [qid for qid in EURO_IDS if qid not in blocks]
    assert not missing, f"quest_econ 切不出这些欧卡模板：{missing}"
    return {qid: blocks[qid] for qid in EURO_IDS}


def test_euro_manifests_carry_weight_limits():
    for qid, block in _euro_blocks().items():
        assert manifest_has_weight_limits(block), (
            f"{qid}: manifest 缺载重上限表（max_weight_kg + class_limits）")


def test_weight_limit_rule_rejects_a_manifest_without_limits():
    """反向：只有 weight_kg、没有上限表 → 必须判红。"""
    assert not manifest_has_weight_limits(
        "logistics_manifest = { cargo = 'x', weight_kg = 1000 }")
    assert manifest_has_weight_limits(
        "logistics_manifest = { weight_kg = 1000, max_weight_kg = 2000, "
        "class_limits = { [10] = 2000 } }")


def test_quest_manager_gates_hazard_without_license():
    assert manager_has_hazmat_gate(MANAGER.read_text(encoding="utf-8"))


def test_hazard_gate_rule_rejects_a_missing_check():
    """反向：删掉门控后判定必须红。"""
    without_gate = MANAGER.read_text(encoding="utf-8").replace(
        "if hazardLevel >= 2 then", "if false then", 1)
    assert not manager_has_hazmat_gate(without_gate)


def test_career_license_bridge_grants_hazmat():
    assert career_maps_hazmat(CAREER_MAIN.read_text(encoding="utf-8")), (
        "custom-career 的 AddPlayerCert / RemovePlayerCert 没接 hazmat_license → hazmat")


def test_phone_accept_passes_the_insurance_choice():
    phone = PHONE_QUESTS.read_text(encoding="utf-8")
    assert "params.insured == true" in phone, "手机服务端没校验 insured"
    assert "options = { insured = true }" in phone, "手机服务端没把 insured 传给 TriggerQuest"
    assert "questExport('TriggerQuest', source, questId, options)" in phone


def test_quests_ui_exposes_the_insurance_toggle():
    ui = PHONE_UI.read_text(encoding="utf-8")
    assert "insuranceChoice" in ui, "任务卡没有保险开关状态"
    assert "货损保险" in ui, "任务卡没有保险文案"
    assert "insured" in ui, "接取动作没有携带保险选择"
    # 开关只按服务端的 insurance_available 显示（不在前端猜 category/id）
    assert "insurance_available === true" in ui, "保险开关没有按服务端字段显示"
    availability = (QUEST / "server/quest_availability.lua").read_text(encoding="utf-8")
    assert "insurance_available" in availability, "手机列表 DTO 没有 insurance_available"


def test_hazmat_migration_runbook_exists():
    assert MIGRATION_DOC.is_file(), f"缺迁移/回滚说明：{MIGRATION_DOC}"
    text = MIGRATION_DOC.read_text(encoding="utf-8")
    assert "迁移" in text and "回滚" in text and "hazmat_license" in text


def test_validators_apply_insurance_and_overload_at_settlement():
    source = VALIDATORS.read_text(encoding="utf-8")
    assert "SetLogisticsInsurance" in source and "GetLogisticsInsurance" in source
    assert "manifest.insured = true" in source
    assert "overloadFine" in source and "insurancePremium" in source
    settle = SETTLE.read_text(encoding="utf-8")
    assert "overload_fine" in settle and "超载罚款" in settle
    assert "insurance" in settle and "保险费" in settle


# ---------------------------------------------------------------------------
# 运行时探针
# ---------------------------------------------------------------------------

def _run_risk(validators: Path = VALIDATORS):
    return run_probe_process(RISK_FIXTURE, validators, SETTLE)


def _run_hazard(manager: Path = MANAGER):
    return run_probe_process(HAZARD_FIXTURE, manager)


def _probe_data(proc):
    return parse_probe(proc)


def test_euro_risk_probe_passes():
    proc = _run_risk()
    data = _probe_data(proc)
    assert proc.returncode == 0, f"探针失败：\n{proc.stdout}\n{proc.stderr}"
    assert data["ok"] is True and data["failed"] == 0, (
        "有用例失败：\n"
        + "\n".join(f"  {row['name']}: {row['detail']}"
                    for row in data["results"] if not row["ok"])
    )
    names = {row["name"] for row in data["results"]}
    assert {
        "manifest_carries_weight_limits", "overload_fine_per_tonne_km",
        "no_fine_when_under_limit", "overload_fine_prorates_partial_tonnes",
        "unknown_vehicle_class_uses_max_limit",
        "class_limits_are_per_vehicle_class", "settlement_deducts_overload_fine",
        "bill_has_overload_row", "insured_choice_written_to_manifest",
        "insurance_premium_is_eight_percent", "insurance_halves_damage_deduction",
        "insurance_applies_at_settlement", "uninsured_keeps_full_deduction",
        "uninsured_manifest_defaults_false",
        "bill_has_insurance_row", "rejected_run_has_no_fine_or_premium",
    } <= names, "探针没有覆盖关键判据"


def test_euro_hazard_probe_passes():
    proc = _run_hazard()
    data = _probe_data(proc)
    assert proc.returncode == 0, f"探针失败：\n{proc.stdout}\n{proc.stderr}"
    assert data["ok"] is True and data["failed"] == 0, (
        "有用例失败：\n"
        + "\n".join(f"  {row['name']}: {row['detail']}"
                    for row in data["results"] if not row["ok"])
    )
    names = {row["name"] for row in data["results"]}
    assert {
        "hazard_rejected_without_license", "hazard_rejection_does_not_create_quest",
        "hazard_accepted_with_license", "normal_cargo_does_not_require_hazmat",
        "insurance_option_reaches_choice_store",
        "missing_insurance_option_overrides_to_false",
    } <= names, "探针没有覆盖关键判据"


# ---------------------------------------------------------------------------
# 反向用例 1：跳过重量判定 → 超载罚款为 0 → 探针必须红
# ---------------------------------------------------------------------------

def test_overload_skip_mutation_rejects(tmp_path: Path):
    old = "    if limitKg > 0 and weightKg > limitKg then\n"
    text = VALIDATORS.read_text(encoding="utf-8")
    assert old in text, "超载判定代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "validators_no_overload.lua"
    mutant.write_text(text.replace(old, "    if false then  -- mutated\n", 1),
                      encoding="utf-8")

    proc = _run_risk(mutant)
    assert proc.returncode != 0, "跳过重量判定后探针仍然通过"
    assert "overload_fine_per_tonne_km" in failed_names(_probe_data(proc))


# ---------------------------------------------------------------------------
# 反向用例 2：删掉危险品门控 → 无证也能接 → 探针必须红
# ---------------------------------------------------------------------------

def test_hazard_gate_removal_mutation_rejects(tmp_path: Path):
    old = (
        "        if not hasHazmat then\n"
        "            return false, '需要危险品运输许可（hazmat）'\n"
        "        end\n"
    )
    text = MANAGER.read_text(encoding="utf-8")
    assert old in text, "危险品门控代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "quest_manager_no_hazmat.lua"
    mutant.write_text(text.replace(old, "        -- mutated: gate removed\n", 1),
                      encoding="utf-8")

    proc = _run_hazard(mutant)
    assert proc.returncode != 0, "删掉危险品门控后探针仍然通过 —— 无证也能接危险品单"
    assert "hazard_rejected_without_license" in failed_names(_probe_data(proc))


# ---------------------------------------------------------------------------
# 反向用例 3：保险后货损扣减不减半 → 探针必须红
# ---------------------------------------------------------------------------

def test_insurance_not_halved_mutation_rejects(tmp_path: Path):
    old = (
        "    if insured then\n"
        "        unitsDeduction = math.floor(unitsDeduction / 2 + 0.5)\n"
        "        cargoDeduction = math.floor(cargoDeduction / 2 + 0.5)\n"
        "    end\n"
    )
    text = VALIDATORS.read_text(encoding="utf-8")
    assert old in text, "保险减半代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "validators_insurance_no_halve.lua"
    mutant.write_text(text.replace(old, "    -- mutated: insurance halving removed\n", 1),
                      encoding="utf-8")

    proc = _run_risk(mutant)
    assert proc.returncode != 0, "保险后货损扣减没减半，探针仍然通过"
    assert "insurance_halves_damage_deduction" in failed_names(_probe_data(proc))
