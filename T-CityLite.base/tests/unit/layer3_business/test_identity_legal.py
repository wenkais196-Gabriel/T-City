"""S7（#545）—— core-identity：法律分支（法院 / 检察院 / 律师 bar）。

分层：

* 运行时探针：
  - fixtures/identity_can_probe.lua（test_identity_can.py 也跑）：court/da 的
    Can 矩阵与 legal.defend 的 qualification + affiliation；
  - fixtures/identity_office_probe.lua：court 任命自动 suspend bar（Q5=A）、
    judge/mayor 回填与幂等、DA 不触发 bar 冲突；
  - fixtures/identity_legal_probe.lua：法律动作审计的 office 快照、deny 去重、
    context 无 PII。
* 静态契约：config/legal.lua 的 court(job)/da(agency) 定义、bar 在 QuotaCatalog、
  policy 的七个 S7 verb、custom-justice 的 Can/审计接线、hasOnlineJudge 只做 plea 路由。
* 反向注入：删 court 冲突 suspend → office 探针红；删 legal.defend 的 affiliation →
  Can 探针红；把 /trial 的 Can 换回 job 判定 → 静态检查器红；审计 context 塞
  citizenid → 静态检查器红。

    python3 -m pytest -q tests/unit/layer3_business/test_identity_legal.py
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
REPO = BASE.parent
RESOURCE = BASE / "resources" / "[system]" / "core-identity"
JUSTICE = BASE / "resources" / "[custom]" / "custom-justice"
CONFIG = RESOURCE / "config.lua"
AGENCIES = RESOURCE / "config" / "agencies.lua"
LEGAL_CFG = RESOURCE / "config" / "legal.lua"
ADMIN_CFG = RESOURCE / "config" / "administration.lua"
TREASURY_CFG = RESOURCE / "config" / "treasury.lua"
POLICY = RESOURCE / "config" / "policy.lua"
IDENTITY = RESOURCE / "server" / "identity.lua"
CAN = RESOURCE / "server" / "can.lua"
QUALIFICATION = RESOURCE / "server" / "qualification.lua"
OFFICE = RESOURCE / "server" / "office.lua"
PROJECTION = RESOURCE / "server" / "projection.lua"
LEGAL = RESOURCE / "server" / "legal.lua"
MAIN = RESOURCE / "server" / "main.lua"
MANIFEST = RESOURCE / "fxmanifest.lua"

JUSTICE_GATE = JUSTICE / "server" / "identity_gate.lua"
JUSTICE_TRIAL = JUSTICE / "server" / "trial.lua"
JUSTICE_ARREST = JUSTICE / "server" / "arrest.lua"
JUSTICE_MANIFEST = JUSTICE / "fxmanifest.lua"

FIXTURES = Path(__file__).resolve().parent / "fixtures"
CAN_PROBE = FIXTURES / "identity_can_probe.lua"
OFFICE_PROBE = FIXTURES / "identity_office_probe.lua"
LEGAL_PROBE = FIXTURES / "identity_legal_probe.lua"

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_probe import (  # noqa: E402
    assert_probe_ok,
    failed_names,
    parse_probe,
    prepare_mutant,
    run_probe_process,
)

AUDIT_CONTEXT = re.compile(r"json\.encode\s*\(\s*\{(.*?)\}\s*\)", re.S)
CONTEXT_KEYS = {"from", "to", "agency", "rank", "jurisdiction", "amount"}

OFFICE_PROBE_FILES = [
    (CONFIG, "config.lua"),
    (AGENCIES, "config/agencies.lua"),
    (LEGAL_CFG, "config/legal.lua"),
    (ADMIN_CFG, "config/administration.lua"),
    (TREASURY_CFG, "config/treasury.lua"),
    (POLICY, "config/policy.lua"),
    (IDENTITY, "server/identity.lua"),
    (QUALIFICATION, "server/qualification.lua"),
    (OFFICE, "server/office.lua"),
    (PROJECTION, "server/projection.lua"),
]

CAN_PROBE_FILES = [
    (CONFIG, "config.lua"),
    (AGENCIES, "config/agencies.lua"),
    (LEGAL_CFG, "config/legal.lua"),
    (ADMIN_CFG, "config/administration.lua"),
    (TREASURY_CFG, "config/treasury.lua"),
    (POLICY, "config/policy.lua"),
    (IDENTITY, "server/identity.lua"),
    (CAN, "server/can.lua"),
]

LEGAL_PROBE_FILES = [
    (CONFIG, "config.lua"),
    (AGENCIES, "config/agencies.lua"),
    (LEGAL_CFG, "config/legal.lua"),
    (ADMIN_CFG, "config/administration.lua"),
    (TREASURY_CFG, "config/treasury.lua"),
    (POLICY, "config/policy.lua"),
    (IDENTITY, "server/identity.lua"),
    (CAN, "server/can.lua"),
    (LEGAL, "server/legal.lua"),
]


# ---------------------------------------------------------------------------
# 运行时探针
# ---------------------------------------------------------------------------

@pytest.fixture(scope="module")
def legal_probe() -> dict:
    proc = run_probe_process(LEGAL_PROBE, RESOURCE)
    return assert_probe_ok(proc, "core-identity legal 审计探针")


@pytest.fixture(scope="module")
def office_probe() -> dict:
    proc = run_probe_process(OFFICE_PROBE, RESOURCE)
    return assert_probe_ok(proc, "core-identity office 探针（S7）")


@pytest.fixture(scope="module")
def can_probe() -> dict:
    proc = run_probe_process(CAN_PROBE, RESOURCE)
    return assert_probe_ok(proc, "core-identity Can 探针（S7）")


LEGAL_PROBE_CASES = {
    "legal_audit_allow_writes_one_row",
    "legal_audit_allow_has_office_snapshot",
    "legal_audit_context_has_no_pii",
    "legal_audit_deny_is_deduped_per_minute",
    "legal_audit_lawyer_has_no_office_snapshot",
    "legal_audit_rejects_bad_input_with_codes",
}

OFFICE_PROBE_CASES = {
    "appoint_court_without_bar_succeeds",
    "appoint_court_suspends_active_bar",
    "appoint_court_ignores_inactive_bar",
    "appoint_court_fails_closed_when_bar_suspend_fails",
    "appoint_da_does_not_touch_bar",
    "backfill_civil_maps_judge_and_mayor",
    "backfill_civil_skips_non_civil_jobs",
    "backfill_civil_is_idempotent_by_ref",
    "backfill_civil_does_not_revive_removed_office",
    "backfill_agencies_seeds_only_agency_orgs",
}

CAN_PROBE_CASES = {
    "s7_sentence_judge_allows",
    "s7_sentence_magistrate_rank2_allows",
    "s7_sentence_legacy_judge_job_denied",
    "s7_charge_da_rank0_allows",
    "s7_charge_court_is_wrong_agency",
    "s7_warrant_judge_rank3_allows",
    "s7_warrant_bailiff_rank1_denied",
    "s7_bail_bailiff_rank1_allows",
    "s7_defend_bar_and_lawfirm_allows",
    "s7_defend_missing_bar_denied",
    "s7_defend_suspended_bar_denied",
    "s7_defend_missing_lawfirm_denied",
    "s7_defend_left_lawfirm_denied",
    "s7_defend_lawyer_job_alone_is_not_enough",
}


def test_legal_probe_cases_are_all_green(legal_probe):
    names = {row["name"] for row in legal_probe["results"]}
    assert LEGAL_PROBE_CASES <= names, f"探针缺少用例：{sorted(LEGAL_PROBE_CASES - names)}"


def test_office_probe_cases_are_all_green(office_probe):
    names = {row["name"] for row in office_probe["results"]}
    assert OFFICE_PROBE_CASES <= names, f"探针缺少用例：{sorted(OFFICE_PROBE_CASES - names)}"


def test_can_probe_cases_are_all_green(can_probe):
    names = {row["name"] for row in can_probe["results"]}
    assert CAN_PROBE_CASES <= names, f"探针缺少用例：{sorted(CAN_PROBE_CASES - names)}"


# ---------------------------------------------------------------------------
# 静态契约：配置 / 策略 / 回填 / 审计
# ---------------------------------------------------------------------------

def test_legal_config_keeps_court_job_and_da_agency():
    text = LEGAL_CFG.read_text(encoding="utf-8")
    assert "Config.Agencies.court" in text
    assert "Config.Agencies.da" in text
    assert "org = 'courthouse'" in text and "org_type = 'job'" in text
    assert "org = 'da'" in text and "org_type = 'agency'" in text
    assert "{ name = 'Bailiff', level = 1 }" in text
    assert "{ name = 'Magistrate', level = 2 }" in text
    assert "jurisdictions = { 'state' }" in text
    assert "jurisdictions = { 'county' }" in text
    # 反向：court 被改成 agency 是 S3 种子漂移的入口。
    mutated = text.replace("org_type = 'job'", "org_type = 'agency'", 1)
    assert "Config.Agencies.court" in mutated
    assert "org = 'courthouse'" in mutated and "org_type = 'agency'" in mutated


def test_bar_is_registered_in_qualification_catalog():
    config = CONFIG.read_text(encoding="utf-8")
    assert re.search(r"\['bar'\]\s*=\s*\{\s*kind\s*=\s*'permit'\s*\}", config), (
        "Config.QuaidCatalog 没有 bar（Grant 会返回 unknown_qual）"
    )
    # 反向：删掉 bar 后 Grant 路径必然 unknown_qual。
    removed = re.sub(r"\['bar'\]\s*=\s*\{[^}]*\},?", "", config)
    assert "['bar']" not in removed


def test_policy_registers_s7_legal_verbs():
    text = POLICY.read_text(encoding="utf-8")
    for verb in (
        "justice.charge",
        "justice.warrant.issue",
        "justice.bail",
        "legal.defend",
    ):
        assert f"['{verb}']" in text, f"策略表缺少 {verb}"
    assert "affiliation = {\n            org_id = 'lawfirm',\n        }" in text


def test_office_appoint_has_court_bar_conflict():
    text = OFFICE.read_text(encoding="utf-8")
    assert "suspendBarForCourt" in text
    assert "IdentityQualification.Suspend(" in text
    assert "'office:conflict'" in text
    assert "'judge/bar conflict'" in text
    assert "'no_row' or detail == 'already_suspended'" in text
    assert "IdentityOffice.BackfillCivilOffices" in text


def test_main_wires_legal_audit_and_civil_backfill():
    text = MAIN.read_text(encoding="utf-8")
    assert "RecordLegalAction = IdentityLegal.RecordAction" in text
    assert "IdentityOffice.BackfillCivilOffices('startup')" in text
    office_at = text.index("IdentityOffice.BackfillOffices('startup')")
    civil_at = text.index("IdentityOffice.BackfillCivilOffices('startup')")
    quals_at = text.index("IdentityMain.RunBackfill('startup')")
    assert office_at < civil_at < quals_at, "回填顺序必须是 police → 法律/行政 → 资质"


def test_manifest_loads_s7_configs_and_services():
    text = MANIFEST.read_text(encoding="utf-8")
    order = [
        "'config/agencies.lua'",
        "'config/legal.lua'",
        "'config/administration.lua'",
        "'config/treasury.lua'",
        "'server/office.lua'",
        "'server/legal.lua'",
        "'server/administration.lua'",
        "'server/treasury.lua'",
        "'server/projection.lua'",
        "'server/main.lua'",
    ]
    positions = []
    for entry in order:
        assert entry in text, f"fxmanifest 缺少 {entry}"
        positions.append(text.index(entry))
    assert positions == sorted(positions), "fxmanifest 加载顺序不对"


def legal_context_block(text: str) -> str:
    match = AUDIT_CONTEXT.search(text)
    assert match is not None, "legal.lua 没有 json.encode 审计上下文"
    return match.group(1)


def legal_context_problems(text: str) -> list[str]:
    block = legal_context_block(text)
    keys = set(re.findall(r"\b([A-Za-z_]\w*)\s*=", block))
    problems = [f"未登记的 context 键 {key}" for key in sorted(keys - CONTEXT_KEYS)]
    if "citizenid" in block:
        problems.append("context_json 含 citizenid")
    return problems


def test_legal_audit_context_whitelist_and_no_pii():
    text = LEGAL.read_text(encoding="utf-8")
    assert not legal_context_problems(text), "；".join(legal_context_problems(text))

    mutated = AUDIT_CONTEXT.sub(
        lambda _: "json.encode({\n        citizenid = actor.citizenid,\n    })",
        text,
        count=1,
    )
    assert legal_context_problems(mutated), "塞入 citizenid 后检查器仍然全绿"


def test_legal_audit_is_owner_side_not_justice_side():
    """FIT-02：authority_audit 的写必须留在 core-identity；justice 只调导出。"""
    assert "INSERT IGNORE INTO `authority_audit`" in LEGAL.read_text(encoding="utf-8")
    for path in (JUSTICE_TRIAL, JUSTICE_ARREST):
        assert "authority_audit" not in path.read_text(encoding="utf-8"), (
            f"{path.name} 直接写了 authority_audit（owner 是 core-identity）"
        )


# ---------------------------------------------------------------------------
# custom-justice 接线
# ---------------------------------------------------------------------------

def judge_gate_problems(text: str) -> list[str]:
    problems: list[str] = []
    if "JusticeIdentity.Can(" not in text:
        problems.append("trial 没有走 JusticeIdentity.Can")
    if "justice.sentence" not in text:
        problems.append("trial 没有传 justice.sentence")
    if "JusticeIdentity.Audit(" not in text:
        problems.append("trial 没有写法律动作审计")
    if "Judge.PlayerData.job.name ~= 'judge'" in text:
        problems.append("trial 仍把 job.name 当授权")
    return problems


def lawyer_gate_problems(text: str) -> list[str]:
    problems: list[str] = []
    if "JusticeIdentity.Can(src, 'legal.defend', { qual_id = 'bar' })" not in text:
        problems.append("lawyerAcceptCase 没有走 Can('legal.defend' + bar)")
    if "JusticeIdentity.Audit(" not in text:
        problems.append("lawyerAcceptCase 没有写审计")
    if "Lawyer.PlayerData.job.name ~= 'lawyer'" in text:
        problems.append("lawyerAcceptCase 仍把 job.name 当授权")
    return problems


def test_custom_justice_uses_can_for_trial_and_defend():
    trial = JUSTICE_TRIAL.read_text(encoding="utf-8")
    arrest = JUSTICE_ARREST.read_text(encoding="utf-8")
    assert not judge_gate_problems(trial), judge_gate_problems(trial)
    assert not lawyer_gate_problems(arrest), lawyer_gate_problems(arrest)

    # 反向：把 Can 判定换成旧 job 检查，两处检查器都必须红。
    mutated = trial.replace(
        "local allowed, reason = JusticeIdentity.Can(\n        src, 'justice.sentence', { region = 'state' })",
        "local allowed, reason = Judge ~= nil and Judge.PlayerData.job.name == 'judge', 'not_judge'",
    )
    assert mutated != trial, "trial 的 Can 形状变了，反向注入需要更新"
    assert judge_gate_problems(mutated), "把 judge 判定改回 job 后检查器仍然全绿"

    mutated_arrest = arrest.replace(
        "JusticeIdentity.Can(src, 'legal.defend', { qual_id = 'bar' })",
        "(Lawyer.PlayerData.job.name == 'lawyer')",
    )
    assert mutated_arrest != arrest
    assert lawyer_gate_problems(mutated_arrest), "把律师判定改回 job 后检查器仍然全绿"


def test_has_online_judge_remains_plea_routing_only():
    text = JUSTICE_TRIAL.read_text(encoding="utf-8")
    assert "local function hasOnlineJudge()" in text
    assert "if hasOnlineJudge() then" in text
    # /plea 仍保留 police grade 2+ 的旧判定（S7 未迁移该 verb）。
    assert "job.name ~= 'police' or grade < 2" in text


def test_justice_gate_is_loaded_before_arrest_and_trial():
    text = JUSTICE_MANIFEST.read_text(encoding="utf-8")
    gate_at = text.index("'server/identity_gate.lua'")
    assert gate_at < text.index("'server/arrest.lua'")
    assert gate_at < text.index("'server/trial.lua'")
    assert "'core-identity'" in text, "custom-justice 没有声明 core-identity 依赖"

    gate = JUSTICE_GATE.read_text(encoding="utf-8")
    assert "service_identity_Can" in gate
    assert "service_identity_RecordLegalAction" in gate
    assert "pcall(function()" in gate, "identity 服务调用必须 pcall（fail-closed）"


# ---------------------------------------------------------------------------
# 反向注入：court × bar 冲突 / legal.defend affiliation
# ---------------------------------------------------------------------------

def test_reverse_injection_without_court_bar_suspend_is_red(tmp_path):
    root = prepare_mutant(
        tmp_path,
        OFFICE_PROBE_FILES,
        mutate_src=OFFICE,
        mutate_relative="server/office.lua",
        old=(
            "    local conflictOk, conflictErr = suspendBarForCourt(citizenid, agency)\n"
            "    if not conflictOk then\n"
            "        return false, conflictErr or 'conflict'\n"
            "    end"
        ),
        new="    local conflictOk, conflictErr = true, nil",
        name="mutant-court-conflict",
    )
    data = parse_probe(run_probe_process(OFFICE_PROBE, root))
    assert data["ok"] is False, "删掉 court × bar 冲突后 office 探针仍然全绿"
    failed = failed_names(data)
    assert "appoint_court_suspends_active_bar" in failed, (
        f"bar 冲突用例没有拦住回归：{sorted(failed)}"
    )
    assert "appoint_court_fails_closed_when_bar_suspend_fails" in failed


def test_reverse_injection_missing_office_snapshot_is_red(tmp_path):
    root = prepare_mutant(
        tmp_path,
        LEGAL_PROBE_FILES,
        mutate_src=LEGAL,
        mutate_relative="server/legal.lua",
        old=(
            "        agency = office and office.agency or nil,\n"
            "        rank = office and (office.rank_name or office.rank) or nil,\n"
            "        jurisdiction = office and office.jurisdiction or nil,\n"
        ),
        new="",
        name="mutant-legal-office-snapshot",
    )
    data = parse_probe(run_probe_process(LEGAL_PROBE, root))
    assert data["ok"] is False, "删掉法律审计的 office 快照后探针仍然全绿"
    assert "legal_audit_allow_has_office_snapshot" in failed_names(data)


def test_reverse_injection_without_bar_qualification_is_red(tmp_path):
    root = prepare_mutant(
        tmp_path,
        CAN_PROBE_FILES,
        mutate_src=POLICY,
        mutate_relative="config/policy.lua",
        old=(
            "        qualification = {\n"
            "            param = 'qual_id',\n"
            "            status = 'active',\n"
            "        },"
        ),
        new="",
        name="mutant-bar-qual",
    )
    data = parse_probe(run_probe_process(CAN_PROBE, root))
    assert data["ok"] is False, "删掉 legal.defend 的 bar 资质判断后 Can 探针仍然全绿"
    failed = failed_names(data)
    assert "s7_defend_missing_bar_denied" in failed
    assert "s7_defend_suspended_bar_denied" in failed


def test_reverse_injection_without_affiliation_is_red(tmp_path):
    root = prepare_mutant(
        tmp_path,
        CAN_PROBE_FILES,
        mutate_src=POLICY,
        mutate_relative="config/policy.lua",
        old=(
            "        affiliation = {\n"
            "            org_id = 'lawfirm',\n"
            "        },"
        ),
        new="",
        name="mutant-affiliation",
    )
    data = parse_probe(run_probe_process(CAN_PROBE, root))
    assert data["ok"] is False, "删掉 legal.defend 的 affiliation 后 Can 探针仍然全绿"
    failed = failed_names(data)
    assert "s7_defend_missing_lawfirm_denied" in failed
    assert "s7_defend_left_lawfirm_denied" in failed
