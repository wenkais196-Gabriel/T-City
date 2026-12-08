"""S6a（#584）—— 欧卡货单 manifest + 三层验收 + 押金扣/退 + rep 键。

分两层：
  • 静态契约：9 条欧卡模板写 `rep = { trucker = ... }`（不写历史键 `trucking`），
    并带 `logistics_manifest`；反向喂旧形状必须判红。
  • 运行时探针（fixtures/euro_logistics_probe.lua）：真加载 validators + quest_settle，
    验 manifest 生成、押金幂等扣/退、件数 2/12 → 扣 1/6、品质 50 → 按比例、
    <30/超硬上限拒收、40% 封顶、客户端件数不生效、交付步才记 deliveredAt、
    账单行与 [euro] 结算日志字段一一对应。

三条反向用例各自把源码改成错误形状，探针必须红：
  1. 件数改成客户端上报；
  2. 时效改回归还步计时；
  3. 押金守卫删掉 → 重复扣。
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
REPO = BASE.parent
VALIDATORS = BASE / "resources/[custom]/custom-quest/server/quest_logistics_validators.lua"
SETTLE = BASE / "resources/[custom]/custom-quest/server/quest_settle.lua"
MANAGER = BASE / "resources/[custom]/custom-quest/server/quest_manager.lua"
LOGISTICS_CONFIG = BASE / "resources/[custom]/custom-quest/config/quests/quest_logistics.lua"
FIXTURE = Path(__file__).resolve().parent / "fixtures" / "euro_logistics_probe.lua"

sys.path.insert(0, str(REPO / "tools" / "dev"))
import quest_econ  # noqa: E402  # type: ignore[reportMissingImports]

from lua_probe import parse_probe, run_probe_process  # noqa: E402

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

MANIFEST_FIELDS = (
    "cargo", "units", "weight_kg", "hazard",
    "quality", "par_min", "hard_limit_min", "consignee",
)


# ---------------------------------------------------------------------------
# 静态契约：rep 键 + 货单字段
# ---------------------------------------------------------------------------

def rep_key_is_trucker(block: str) -> bool:
    """模板必须写 `rep = { trucker = N }`，不能残留历史键 `trucking`。"""
    has_trucker = re.search(r"rep\s*=\s*\{\s*trucker\s*=\s*\d+", block) is not None
    has_trucking = re.search(r"rep\s*=\s*\{\s*trucking\s*=", block) is not None
    return has_trucker and not has_trucking


def manifest_block(block: str) -> str | None:
    match = re.search(r"logistics_manifest\s*=\s*\{", block)
    if not match:
        return None
    return quest_econ._braced_block(block, match.end() - 1)


def manifest_has_all_fields(block: str) -> bool:
    braced = manifest_block(block)
    if braced is None:
        return False
    return all(re.search(rf"\b{field}\s*=", braced) for field in MANIFEST_FIELDS)


def _euro_blocks() -> dict[str, str]:
    text = LOGISTICS_CONFIG.read_text(encoding="utf-8")
    blocks = quest_econ.template_blocks(text)
    missing = [qid for qid in EURO_IDS if qid not in blocks]
    assert not missing, f"quest_econ 切不出这些欧卡模板：{missing}"
    return {qid: blocks[qid] for qid in EURO_IDS}


def test_euro_templates_use_trucker_rep_and_manifest():
    for qid, block in _euro_blocks().items():
        assert rep_key_is_trucker(block), (
            f"{qid}: rep 键不是 trucker（历史 trucking 会让职业档案读不到）")
        assert manifest_has_all_fields(block), (
            f"{qid}: 缺少 logistics_manifest 或字段不全（{MANIFEST_FIELDS}）")


def test_rep_key_rule_rejects_the_historical_trucking_shape():
    """反向校验：写回旧键 `trucking` 必须判红。"""
    old = "rewards = { money = { min = 100, max = 120 }, rep = { trucking = 50 } },"
    assert not rep_key_is_trucker(old)
    assert rep_key_is_trucker(
        "rewards = { money = { min = 100, max = 120 }, rep = { trucker = 50 } },")


def test_manifest_rule_rejects_a_template_without_the_new_fields():
    """反向校验：没有 logistics_manifest 的旧模板必须判红。"""
    old = "id = 'euro_probe', rewards = { money = { min = 10, max = 10 } }, steps = {}"
    assert not manifest_has_all_fields(old)


def manager_settles_deposit_on_every_terminal_path(src: str) -> bool:
    """完成 / 失败 / 放弃三条终结路径都要退押金，并清掉货单账本。"""
    return (
        "settleLogisticsFor(citizenid, questId, 'completed')" in src
        and "settleLogisticsFor(citizenid, questId, reason or 'failed')" in src
        and "settleLogisticsFor(citizenid, questId, 'abandoned')" in src
        and "clearLogisticsManifestFor(citizenid, questId)" in src
    )


def test_manager_settles_logistics_deposit_on_complete_fail_abandon():
    assert manager_settles_deposit_on_every_terminal_path(
        MANAGER.read_text(encoding="utf-8"))


def test_manager_settlement_rule_rejects_a_missing_abandon_path():
    """反向：只接完成/失败、漏掉放弃，必须判红。"""
    partial = """
    settleLogisticsFor(citizenid, questId, 'completed')
    settleLogisticsFor(citizenid, questId, reason or 'failed')
    clearLogisticsManifestFor(citizenid, questId)
    """
    assert not manager_settles_deposit_on_every_terminal_path(partial)


# ---------------------------------------------------------------------------
# 运行时探针（正向）
# ---------------------------------------------------------------------------

def _run_probe(validators: Path = VALIDATORS):
    return run_probe_process(FIXTURE, validators, SETTLE)


def _failing(proc) -> set[str]:
    data = parse_probe(proc)
    return {row["name"] for row in data["results"] if not row["ok"]}


def test_euro_logistics_probe_passes():
    proc = _run_probe()
    data = parse_probe(proc)
    assert proc.returncode == 0, f"探针失败：\n{proc.stdout}\n{proc.stderr}"
    assert data["ok"] is True and data["failed"] == 0, (
        "有用例失败：\n"
        + "\n".join(f"  {row['name']}: {row['detail']}"
                    for row in data["results"] if not row["ok"])
    )
    names = {row["name"] for row in data["results"]}
    assert {
        "deposit_charged_once", "deposit_refund_once", "units_ignore_client_report",
        "cleanup_step_does_not_record_acceptance", "bill_damage_matches_field",
    } <= names, "探针没有覆盖关键判据"


# ---------------------------------------------------------------------------
# 反向用例 1：件数改成客户端上报 → 探针必须红
# ---------------------------------------------------------------------------

def test_units_client_report_mutation_rejects(tmp_path: Path):
    old = (
        "    local deliveredUnits, unitsMissing = serverDeliveredUnits(\n"
        "        src, citizenid, questId, record.manifest, stepData)\n"
    )
    new = (
        "    local deliveredUnits, unitsMissing = "
        "tonumber(questData.clientData and questData.clientData.units) or 0, false\n"
    )
    text = VALIDATORS.read_text(encoding="utf-8")
    assert old in text, "件数判定代码形状变了，反向注入目标不存在"
    mutant = tmp_path / "validators_client_units.lua"
    mutant.write_text(text.replace(old, new, 1), encoding="utf-8")

    proc = _run_probe(mutant)
    assert proc.returncode != 0, "件数改成客户端上报后探针仍然通过 —— 探针没在验服务端权威"
    assert "units_ignore_client_report" in _failing(proc)


# ---------------------------------------------------------------------------
# 反向用例 2：时效改回归还步计时 → 探针必须红
# ---------------------------------------------------------------------------

def test_delivery_time_mutation_rejects(tmp_path: Path):
    text = VALIDATORS.read_text(encoding="utf-8")
    delivery_old = "    record.deliveredAt = os.time()\n"
    cleanup_old = (
        "    local binding = getBinding(citizenid, questId)\n"
        "    if not binding then return true, '自有载具无需归还' end\n"
    )
    cleanup_new = (
        "    local mutatedRecord = getManifestRecord(citizenid, questId)\n"
        "    if mutatedRecord then mutatedRecord.deliveredAt = os.time() end\n"
        "    local binding = getBinding(citizenid, questId)\n"
        "    if not binding then return true, '自有载具无需归还' end\n"
    )
    assert delivery_old in text, "交付步 deliveredAt 代码形状变了"
    assert cleanup_old in text, "归还步代码形状变了"
    mutant = tmp_path / "validators_cleanup_time.lua"
    mutant.write_text(
        # 交付步不再记真实时刻（留一个非 nil 占位，避免算术崩掉掩盖判据），
        # 归还步反而写 deliveredAt —— 正是这次反向注入要抓的错误形状。
        text.replace(delivery_old,
                     "    record.deliveredAt = record.startedAt or os.time()  -- mutated\n", 1)
            .replace(cleanup_old, cleanup_new, 1),
        encoding="utf-8",
    )

    proc = _run_probe(mutant)
    assert proc.returncode != 0, "时效改回归还步后探针仍然通过"
    assert "cleanup_step_does_not_record_acceptance" in _failing(proc)


# ---------------------------------------------------------------------------
# 反向用例 3：押金幂等守卫删掉 → 重复扣 → 探针必须红
# ---------------------------------------------------------------------------

def test_deposit_double_charge_mutation_rejects(tmp_path: Path):
    old = (
        "    if existing and existing.charged and not existing.refunded then\n"
        "        -- 同一趟重复校验/重进判定点：沿用已扣押金，绝不重复扣。\n"
        "        return true, 0, nil\n"
        "    end\n"
    )
    text = VALIDATORS.read_text(encoding="utf-8")
    assert old in text, "押金幂等守卫形状变了，反向注入目标不存在"
    mutant = tmp_path / "validators_double_deposit.lua"
    mutant.write_text(text.replace(old, "    -- mutated: idempotency guard removed\n", 1),
                      encoding="utf-8")

    proc = _run_probe(mutant)
    assert proc.returncode != 0, "押金守卫删掉后探针仍然通过 —— 重复扣没有被抓住"
    assert "deposit_idempotent_on_rebind" in _failing(proc)


# ---------------------------------------------------------------------------
# 探针 JSON 自身可读（防止 stdout 协议被改坏）
# ---------------------------------------------------------------------------

def test_probe_output_is_valid_json():
    proc = _run_probe()
    lines = [line for line in proc.stdout.splitlines() if line.strip().startswith("{")]
    assert lines, "探针没有输出 JSON"
    data = json.loads(lines[-1])
    assert isinstance(data["results"], list) and data["results"]
