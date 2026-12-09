"""S2（#540）—— core-identity：Can() + 声明式策略表 + 影子模式。

分两层：

* 运行时探针（fixtures/identity_can_probe.lua）：真加载 config.lua、
  config/policy.lua、server/identity.lua、server/can.lua，覆盖 D11 瞬态
  actor 视图、五个 verb 的 allow/deny 矩阵、未登记 verb 与 ShadowCompare。
  can.lua 按契约只放纯函数，所以不需要 FiveM / MySQL 桩。
* 静态契约：五个调用点都在 pcall(function() ... end) 内、can.lua 保持纯函数、
  shadow.lua 只写 authority_audit 且 context_json 不含 PII、identity.cfg
  默认 shadow、策略表只登记 S2 五个 verb + S5 的 skill.mining。

S2 的行为不变量：旧判定继续决定结果；影子只并行计算并写差异审计。
真机上的 shadow 行落库与旧功能结果不变另见报告的 ⛔ 段。

反向校验（本文件内，内存字符串）：删掉一个调用点的探针、把探针挪出 pcall、
给 context_json 塞 citizenid、给策略表多登记一个 verb —— 检查器必须报错。
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
REPO = BASE.parent
RESOURCE = BASE / "resources" / "[system]" / "core-identity"
POLICY = RESOURCE / "config" / "policy.lua"
CAN = RESOURCE / "server" / "can.lua"
SHADOW = RESOURCE / "server" / "shadow.lua"
IDENTITY_CFG = BASE / "configs" / "modules" / "identity.cfg"
PROBE = Path(__file__).resolve().parent / "fixtures" / "identity_can_probe.lua"
CUSTOM = BASE / "resources" / "[custom]"

CALL_SITES = (
    (CUSTOM / "custom-police" / "server" / "p2_system.lua", "police.arrest"),
    (CUSTOM / "custom-police" / "server" / "p1.lua", "police.cite"),
    (CUSTOM / "custom-justice" / "server" / "trial.lua", "justice.sentence"),
    (CUSTOM / "custom-certificates" / "server" / "main.lua", "cert.issue"),
    (CUSTOM / "custom-documents" / "server" / "main.lua", "document.verify"),
)

# S6：五个执法 verb + S2 的 justice/cert/document + S5 的 skill.mining；
# S7：法律 / 行政 / 财政七个 verb（justice.sentence 已在 S2 登记）。
POLICY_VERBS = {
    "police.arrest",
    "police.cite",
    "police.search",
    "police.impound",
    "police.evidence",
    "justice.sentence",
    "justice.charge",
    "justice.warrant.issue",
    "justice.bail",
    "legal.defend",
    "city.budget.spend",
    "treasury.audit",
    "treasury.rate.set",
    "cert.issue",
    "document.verify",
    "skill.mining",
}

SHADOW_CALL = "service_identity_Shadow"
PCALL_BLOCK = re.compile(r"pcall\(\s*function\(\)(.*?)\bend\s*\)", re.S)
CONTEXT_ENCODE = re.compile(r"json\.encode\s*\(\s*\{(.*?)\}\s*\)", re.S)
NET_EVENT = re.compile(r"\bRegisterNetEvent\b")
POLICY_VERB_RE = re.compile(r"\[\s*['\"]([a-z]+\.[a-z_.]+)['\"]\s*\]\s*=\s*\{")

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_probe import assert_probe_ok, run_probe_process  # noqa: E402


# ---------------------------------------------------------------------------
# 运行时探针
# ---------------------------------------------------------------------------

@pytest.fixture(scope="module")
def probe_data() -> dict:
    proc = run_probe_process(PROBE, RESOURCE)
    return assert_probe_ok(proc, "core-identity Can/策略/影子探针")


def test_probe_cases_are_all_green(probe_data):
    assert probe_data["ok"] is True and probe_data["failed"] == 0
    names = {row["name"] for row in probe_data["results"]}
    required = {
        "agencies_has_exactly_three_security_agencies",
        "agency_orgs_are_lspd_job_and_lssd_fib_agency",
        "agency_rank_ladders_are_0_to_4",
        "jurisdiction_maps_region_ids",
        "agency_legal_basis_is_federal_only_for_fib",
        "agencies_include_s7_legal_admin_treasury",
        "s7_rank_ladders_and_grade2_mapping",
        "s7_budget_caps_are_registered",
        "bar_qual_is_in_catalog",
        "policy_has_exactly_sixteen_verbs",
        "policy_police_arrest_is_security_three_agencies",
        "policy_police_cite_is_security_three_agencies",
        "policy_police_search_is_security_three_agencies",
        "policy_police_impound_is_security_three_agencies",
        "policy_police_evidence_is_security_three_agencies",
        "policy_sentence_is_legal_court_rank2_state_without_duty",
        "policy_cert_reads_qual_id_as_active",
        "policy_skill_mining_reads_qual_id_as_active",
        "policy_document_verify_matches_police",
        "resolve_police_without_projection_is_legacy",
        "resolve_judge_without_projection_is_legacy",
        "resolve_projection_office_maps_rank_name_to_level",
        "resolve_projection_unknown_rank_is_flagged",
        "resolve_civilian_has_no_office",
        "resolve_projection_class_is_preferred",
        "resolve_quals_prefer_projection_over_legacy",
        "resolve_quals_fallback_to_legacy_certificates",
        "resolve_nil_is_safe",
        "resolve_non_table_is_safe",
        "resolve_empty_table_is_safe",
        "resolve_duty_override_beats_job_projection",
        "resolve_duty_override_off_beats_onduty_job",
        "police_arrest_lspd_active_duty_city_allows",
        "police_cite_lspd_active_duty_city_allows",
        "police_search_lspd_active_duty_city_allows",
        "police_impound_lspd_active_duty_city_allows",
        "police_evidence_lspd_active_duty_city_allows",
        "arrest_off_duty_is_denied",
        "arrest_grade0_is_rank_too_low",
        "arrest_suspended_office_is_denied",
        "arrest_removed_office_is_denied",
        "arrest_expired_office_is_denied",
        "arrest_unknown_rank_is_denied",
        "resolve_projection_office_read_time_expiry_is_expired",
        "arrest_projection_expired_at_read_time_is_denied",
        "arrest_projection_not_yet_expired_allows",
        "arrest_legacy_job_office_is_denied",
        "arrest_civilian_has_no_office",
        "arrest_lssd_in_city_is_out_of_jurisdiction",
        "arrest_lssd_in_county_allows",
        "arrest_lspd_in_county_is_out_of_jurisdiction",
        "arrest_nil_region_is_unknown_region",
        "arrest_unknown_region_id_falls_back_to_city",
        "arrest_fib_without_legal_basis_is_denied",
        "arrest_fib_with_federal_basis_skips_jurisdiction",
        "arrest_fib_with_federal_basis_and_nil_region_allows",
        "arrest_wrong_agency_is_denied",
        "sentence_judge_rank2_allows_without_duty",
        "sentence_judge_nil_region_is_unknown_region",
        "sentence_judge_rank1_is_rank_too_low",
        "sentence_police_has_no_legal_office",
        # S7 法律 / 行政 / 财政矩阵
        "s7_sentence_judge_allows",
        "s7_sentence_legacy_judge_job_denied",
        "s7_charge_da_rank0_allows",
        "s7_charge_court_is_wrong_agency",
        "s7_defend_bar_and_lawfirm_allows",
        "s7_defend_missing_bar_denied",
        "s7_defend_missing_lawfirm_denied",
        "s7_defend_left_lawfirm_denied",
        "s7_budget_mayor_allows",
        "s7_treasury_audit_auditor_allows",
        "s7_treasury_rate_director_allows",
        "resolve_projection_keeps_orgs",
        "verify_police_active_duty_city_allows",
        "verify_off_duty_is_denied",
        "cert_active_qual_allows",
        "cert_suspended_qual_is_denied",
        "cert_revoked_qual_is_denied",
        "cert_missing_qual_is_denied",
        "cert_missing_ctx_qual_id_is_denied",
        "cert_legacy_fallback_allows",
        "cert_legacy_driver_aliases_to_drive_light",
        "cert_legacy_pilot_aliases_to_air_fixed",
        "cert_legacy_heavy_aliases_to_drive_heavy",
        "cert_alias_missing_still_denied",
        "normalize_qual_id_is_safe",
        "skill_mining_active_allows",
        "skill_mining_missing_denies",
        "skill_mining_suspended_denies",
        "skill_mining_revoked_denies",
        "skill_mining_police_without_skill_denied",
        "unregistered_verb_returns_not_policy",
        "nil_actor_returns_no_actor",
        "non_table_actor_returns_no_actor",
        "shadow_compare_matching_allow_has_no_mismatch",
        "shadow_compare_matching_deny_has_no_mismatch",
        "shadow_compare_legacy_allow_new_deny_is_mismatch",
        "shadow_compare_legacy_deny_new_allow_is_mismatch",
        "shadow_compare_ref_suffix_is_deterministic",
        "shadow_compare_ref_suffix_tracks_outcome",
    }
    assert required <= names, f"探针缺少用例：{sorted(required - names)}"


# ---------------------------------------------------------------------------
# 静态契约：五个调用点都在 pcall 内
# ---------------------------------------------------------------------------

def shadow_probe_bodies(text: str) -> list[str]:
    return [
        match.group(1)
        for match in PCALL_BLOCK.finditer(text)
        if SHADOW_CALL in match.group(1)
    ]


def unguarded_shadow_probe(text: str) -> bool:
    """把 pcall(function() ... end) 整块剥掉后仍出现探针调用 = 没包住。"""
    return SHADOW_CALL in PCALL_BLOCK.sub("", text)


def call_site_problems(text: str, verb: str) -> list[str]:
    problems: list[str] = []
    bodies = shadow_probe_bodies(text)
    if not bodies:
        problems.append(f"没有 pcall(function() ... end) 里的 {SHADOW_CALL}")
    if not any(verb in body for body in bodies):
        problems.append(f"影子探针没有传 verb={verb}")
    if unguarded_shadow_probe(text):
        problems.append(f"{SHADOW_CALL} 有调用不在 pcall 内")
    return problems


@pytest.mark.parametrize("path,verb", CALL_SITES, ids=[path.name for path, _ in CALL_SITES])
def test_shadow_probe_is_wired_and_guarded(path: Path, verb: str):
    assert path.is_file(), f"缺少调用点文件 {path}"
    problems = call_site_problems(path.read_text(encoding="utf-8"), verb)
    assert not problems, f"{path}: " + "；".join(problems)


def test_reverse_call_site_checker_detects_removed_probe():
    """删掉 p2_system 的探针后检查器必须红（证明不是真空闸门）。"""
    source = CALL_SITES[0][0].read_text(encoding="utf-8")
    assert not call_site_problems(source, "police.arrest")

    removed = source.replace(
        "exports['core-identity']:service_identity_Shadow(", "exports['core-identity']:gone(", 1
    )
    assert removed != source, "探针调用形状变了，反向校验需要更新"
    assert call_site_problems(removed, "police.arrest"), "删掉探针后检查器仍然全绿"


def test_reverse_call_site_checker_detects_unguarded_probe():
    source = CALL_SITES[0][0].read_text(encoding="utf-8")
    unguarded = source + (
        "\nexports['core-identity']:service_identity_Shadow(source, 'police.arrest', true, nil, nil, nil)\n"
    )
    assert unguarded_shadow_probe(unguarded), "探针挪出 pcall 后检查器没有报错"


# ---------------------------------------------------------------------------
# 静态契约：can.lua 纯函数 / shadow.lua 边界 / 策略表 / cfg
# ---------------------------------------------------------------------------

def test_can_lua_stays_pure():
    assert CAN.is_file(), f"缺少 {CAN}"
    text = CAN.read_text(encoding="utf-8")
    for forbidden in ("MySQL", "CreateThread", "RegisterCommand", "AddEventHandler"):
        assert forbidden not in text, f"server/can.lua 必须是纯函数，不应出现 {forbidden}"
    for symbol in (
        "IdentityCore.ResolveActor",
        "IdentityCore.Can",
        "IdentityCore.ShadowCompare",
    ):
        assert symbol in text, f"server/can.lua 缺少 {symbol}"


def shadow_context_block(text: str) -> str:
    match = CONTEXT_ENCODE.search(text)
    assert match is not None, "shadow.lua 没有 json.encode 审计上下文"
    return match.group(1)


def shadow_pii_problems(text: str) -> list[str]:
    block = shadow_context_block(text)
    problems = []
    if "citizenid" in block:
        problems.append("context_json 含 citizenid")
    if "plate" in block:
        problems.append("context_json 含车牌")
    return problems


def test_shadow_lua_is_guarded_and_audits_without_pii():
    assert SHADOW.is_file(), f"缺少 {SHADOW}"
    text = SHADOW.read_text(encoding="utf-8")
    assert re.search(r"pcall\s*\(\s*function", text), "shadow.lua 的探针没有 pcall 包裹"
    assert "IdentityShadow.mode ~= 'shadow'" in text, "shadow.lua 没有模式短路"
    assert "IdentityCore.Can(" in text, "shadow.lua 没有并行计算新判定"
    assert "IdentityCore.ShadowCompare(" in text, "shadow.lua 没有比较 legacy 与新判定"
    assert "authority_audit" in text, "shadow.lua 没有写 authority_audit"
    assert re.search(r"INSERT\s+IGNORE", text, re.I), "影子审计不是 INSERT IGNORE"
    assert "'shadow.'" in text, "审计 verb 没有 shadow. 前缀"
    assert re.search(r"os\.date\s*\(\s*'!%Y-%m-%d'\s*\)", text), (
        "影子审计 ref 没有 UTC 日期"
    )
    assert not shadow_pii_problems(text), "影子审计上下文含 PII：" + "；".join(
        shadow_pii_problems(text)
    )
    block = shadow_context_block(text)
    for key in ("legacy", "new", "reason", "agency", "rank"):
        assert re.search(rf"\b{key}\s*=", block), f"context_json 缺少 {key}"


def test_reverse_shadow_pii_checker_detects_citizenid():
    text = SHADOW.read_text(encoding="utf-8")
    assert not shadow_pii_problems(text)
    mutated = CONTEXT_ENCODE.sub(
        lambda match: "json.encode({\n            legacy = true,\n            citizenid = actor.citizenid,\n        })",
        text,
        count=1,
    )
    assert mutated != text
    assert shadow_pii_problems(mutated), "往 context_json 塞 citizenid 后检查器仍然全绿"


def test_policy_registers_only_the_planned_verbs():
    assert POLICY.is_file(), f"缺少 {POLICY}"
    text = POLICY.read_text(encoding="utf-8")
    verbs = set(POLICY_VERB_RE.findall(text))
    assert verbs == POLICY_VERBS, f"策略表登记了意外 verb：{sorted(verbs ^ POLICY_VERBS)}"

    mutated = text + (
        "\nConfig.Policy['police.not_registered'] = { office = { branch = 'security' } }\n"
    )
    assert set(POLICY_VERB_RE.findall(mutated)) != POLICY_VERBS, (
        "多登记一个 verb 后策略表检查器仍然全绿"
    )


def test_security_office_rules_require_office_and_legal_basis():
    """S6：五个执法 verb 不得退回「只看 job」；FIB 必须有 federal 法律依据。"""
    text = POLICY.read_text(encoding="utf-8")
    assert "SECURITY_OFFICE" in text
    assert "legal_basis = { fib = 'federal' }" in text
    assert "agencies = { 'lspd', 'lssd', 'fib' }" in text
    for verb in ("police.arrest", "police.cite", "police.search",
                 "police.impound", "police.evidence"):
        assert f"['{verb}']" in text, f"策略表缺少 {verb}"


def test_resource_registers_no_net_events():
    hits = [
        path.relative_to(REPO).as_posix()
        for path in RESOURCE.rglob("*.lua")
        if NET_EVENT.search(path.read_text(encoding="utf-8"))
    ]
    assert not hits, f"S2 不新增 net event：{hits}"


def test_identity_cfg_defaults_to_shadow_and_documents_fallbacks():
    cfg = IDENTITY_CFG.read_text(encoding="utf-8")
    assert 'set identity_authority_mode "shadow"' in cfg
    assert "off" in cfg, "identity.cfg 注释没有写明 off 一键回退"
    assert "enforce" in cfg, "identity.cfg 注释没有写明 enforce 在 S2 未实现"


def test_identity_bus_registers_shadow_and_normalizes_mode():
    main = (RESOURCE / "server" / "main.lua").read_text(encoding="utf-8")
    assert re.search(r"\bShadow\s*=\s*IdentityShadow\.Check\b", main), (
        "Bus.Identity 没有注册 Shadow"
    )
    assert re.search(r"\bGet\s*=\s*getIdentity\b", main), "Bus.Identity 没有注册 Get"
    assert re.search(r"\bMode\s*=", main), "Bus.Identity 没有注册 Mode"
    assert "IdentityShadow.SetMode(mode)" in main, "main.lua 没有把解析后的模式传给影子探针"
