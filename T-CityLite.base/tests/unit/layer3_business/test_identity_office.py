"""S6（#544）—— core-identity：公职 office + 安全分支（LSPD / LSSD / FIB）。

分层：

* 运行时探针（fixtures/identity_office_probe.lua）：真加载 config.lua /
  config/agencies.lua / server/identity.lua / server/qualification.lua /
  server/office.lua / server/projection.lua，用假 Db + 内存 org 桥覆盖：
  office 状态机、org 绑定（orphan_office）、LSSD 成员桥、remove/expire 走
  left、grade → rank 回填、ref 幂等（remove 不复活）、duty 缓存、投影字段。
* 运行时探针（fixtures/identity_can_probe.lua，见 test_identity_can.py）：
  Can() 的 status / agency / jurisdiction / legal_basis / duty / rank 矩阵。
* 静态契约：fxmanifest 顺序、Bus 新方法、回填顺序、审计上下文无 PII、
  控制台命令 admin、custom-police 五个 verb 的桥接与 fail-closed。
* 反向注入：删 status / 删 jurisdiction / 删 duty / 不校验 org /
  「用 client/job 当授权」五类，检查器必须红。

    python3 -m pytest -q tests/unit/layer3_business/test_identity_office.py
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
REPO = BASE.parent
RESOURCE = BASE / "resources" / "[system]" / "core-identity"
POLICE = BASE / "resources" / "[custom]" / "custom-police"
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
MAIN = RESOURCE / "server" / "main.lua"
COMMANDS = RESOURCE / "server" / "office_commands.lua"
MANIFEST = RESOURCE / "fxmanifest.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "identity_office_probe.lua"
CAN_PROBE = Path(__file__).resolve().parent / "fixtures" / "identity_can_probe.lua"

POLICE_POLICY = POLICE / "shared" / "policy.lua"
POLICE_AUDIT = POLICE / "server" / "audit.lua"
POLICE_UNITS = POLICE / "server" / "p0_units.lua"
POLICE_INTERACTIONS = POLICE / "server" / "interactions.lua"
POLICE_COMMANDS = POLICE / "server" / "commands.lua"
POLICE_VEHICLE = POLICE / "server" / "vehicle.lua"
POLICE_P1 = POLICE / "server" / "p1.lua"
POLICE_P2_EVIDENCE = POLICE / "server" / "p2_evidence.lua"
POLICE_P2_SYSTEM = POLICE / "server" / "p2_system.lua"

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_probe import (  # noqa: E402
    assert_probe_ok,
    failed_names,
    parse_probe,
    prepare_mutant,
    run_probe_process,
)

NET_EVENT = re.compile(r"\bRegisterNetEvent\b")
AUDIT_CONTEXT = re.compile(r"json\.encode\s*\(\s*\{(.*?)\}\s*\)", re.S)


# ---------------------------------------------------------------------------
# 运行时探针
# ---------------------------------------------------------------------------

@pytest.fixture(scope="module")
def office_probe() -> dict:
    proc = run_probe_process(PROBE, RESOURCE)
    return assert_probe_ok(proc, "core-identity office 探针")


REQUIRED_CASES = {
    "state_appoint_none_inserts_active",
    "state_appoint_active_rejects_already_active",
    "state_appoint_suspended_requires_reinstate",
    "state_suspend_requires_reason",
    "state_suspend_active_updates_suspended",
    "state_reinstate_requires_new_ref",
    "state_reinstate_same_ref_is_rejected",
    "state_reinstate_suspended_updates_active",
    "state_remove_active_updates_removed",
    "state_removed_cannot_reinstate",
    "state_expired_cannot_reinstate",
    "state_remove_removed_is_noop",
    "state_expire_not_due_is_noop",
    "state_expire_due_updates_expired",
    "effective_status_rolls_active_past_expiry",
    "normalize_ref_rejects_empty_and_overlong",
    "appoint_without_member_is_orphan_office",
    "appoint_with_inactive_org_is_orphan_office",
    "appoint_with_left_member_is_orphan_office",
    "appoint_lspd_with_active_member_succeeds",
    "appoint_lspd_does_not_write_member_bridge",
    "appoint_writes_rank_jurisdiction_and_ref",
    "appoint_writes_audit_without_pii",
    "appoint_same_ref_same_target_is_duplicate",
    "appoint_same_ref_other_target_is_ref_conflict",
    "appoint_unknown_agency_is_rejected",
    "appoint_unknown_rank_is_rejected",
    "appoint_bad_jurisdiction_is_rejected",
    "appoint_lssd_seeds_agency_org_and_officer_member",
    "appoint_rank_alias_stores_canonical_name",
    "suspend_active_office_succeeds",
    "reinstate_without_new_ref_is_rejected",
    "reinstate_with_new_ref_succeeds",
    "remove_active_office_succeeds",
    "remove_lssd_leaves_agency_member",
    "remove_is_irreversible",
    "expire_due_marks_office_expired",
    "expire_due_leaves_agency_member",
    "expire_due_writes_audit",
    "backfill_maps_grade_2_to_sergeant",
    "backfill_skips_non_police_jobs",
    "backfill_is_idempotent_by_ref",
    "backfill_does_not_revive_removed_office",
    "backfill_agencies_seeds_only_agency_orgs",
    "set_duty_updates_cache",
    "set_duty_rejects_bad_input",
    "load_duty_cache_from_police_units",
    "projection_office_has_all_required_fields",
    "projection_keeps_licences_cert_status_and_orgs",
    "projection_without_office_is_nil",
    "projection_apply_writes_office_in_same_write",
}


def test_probe_cases_are_all_green(office_probe):
    names = {row["name"] for row in office_probe["results"]}
    assert REQUIRED_CASES <= names, f"探针缺少用例：{sorted(REQUIRED_CASES - names)}"


def test_five_rejection_classes_have_runtime_cases(office_probe):
    """五类拒绝（停职/越辖区/下班/低 rank/孤儿 office）都要有可执行用例。"""
    can_data = assert_probe_ok(
        run_probe_process(CAN_PROBE, RESOURCE), "core-identity Can 探针")
    names = {row["name"] for row in can_data["results"]}
    names |= {row["name"] for row in office_probe["results"]}
    required = {
        "arrest_suspended_office_is_denied",
        "arrest_lssd_in_city_is_out_of_jurisdiction",
        "arrest_off_duty_is_denied",
        "arrest_grade0_is_rank_too_low",
        "appoint_without_member_is_orphan_office",
    }
    assert required <= names, f"缺少拒绝类用例：{sorted(required - names)}"


# ---------------------------------------------------------------------------
# 静态契约
# ---------------------------------------------------------------------------

def test_manifest_loads_office_between_org_and_projection():
    text = MANIFEST.read_text(encoding="utf-8")
    order = [
        "'config/agencies.lua'",
        "'server/identity.lua'",
        "'server/can.lua'",
        "'server/org.lua'",
        "'server/qualification.lua'",
        "'server/office.lua'",
        "'server/projection.lua'",
        "'server/office_commands.lua'",
        "'server/main.lua'",
    ]
    positions = []
    for entry in order:
        assert entry in text, f"fxmanifest 缺少 {entry}"
        positions.append(text.index(entry))
    assert positions == sorted(positions), "fxmanifest 加载顺序不对"


def test_office_lua_has_explicit_state_machine():
    text = OFFICE.read_text(encoding="utf-8")
    for symbol in (
        "IdentityOffice.TRANSITIONS",
        "IdentityOffice.PlanTransition",
        "IdentityOffice.EffectiveStatus",
        "IdentityOffice.Appoint",
        "IdentityOffice.Suspend",
        "IdentityOffice.Reinstate",
        "IdentityOffice.Remove",
        "IdentityOffice.ExpireDue",
        "IdentityOffice.BackfillOffices",
        "IdentityOffice.LoadDutyCache",
    ):
        assert symbol in text, f"office.lua 缺少 {symbol}"
    for status in ("active", "suspended", "removed", "expired"):
        assert f"{status} = '{status}'" in text, f"office 状态机缺少 {status}"


def test_main_wires_office_backfill_in_order_and_registers_bus_methods():
    text = MAIN.read_text(encoding="utf-8")
    agency_at = text.index("IdentityOffice.BackfillAgencies()")
    office_at = text.index("IdentityOffice.BackfillOffices('startup')")
    quals_at = text.index("IdentityMain.RunBackfill('startup')")
    assert agency_at < office_at < quals_at, (
        "回填顺序必须是 org 成员 → agency 种子 → office → 资质"
    )
    for method in (
        "SetDuty = IdentityOffice.SetDuty",
        "GetOffice = IdentityOffice.Get",
        "ListOffices = IdentityOffice.List",
        "AppointOffice = IdentityOffice.Appoint",
        "SuspendOffice = IdentityOffice.Suspend",
        "ReinstateOffice = IdentityOffice.Reinstate",
        "RemoveOffice = IdentityOffice.Remove",
    ):
        assert method in text, f"Bus.Identity 缺少 {method}"
    assert "IdentityOffice.LoadDutyCache()" in text, "启动没有加载 duty 缓存"
    assert "IdentityOffice.ReconcileMembership" in text, "job/gang 变化没有 office 级联"


def test_office_audit_context_has_no_pii():
    text = OFFICE.read_text(encoding="utf-8")
    match = AUDIT_CONTEXT.search(text)
    assert match is not None, "office.lua 没有 json.encode 审计上下文"
    block = match.group(1)
    for key in ("from", "to", "agency", "rank", "jurisdiction"):
        assert re.search(rf"\b{key}\s*=", block), f"审计上下文缺少 {key}"
    assert "citizenid" not in block, "审计上下文含 citizenid"

    # 反向：塞进 citizenid 后检查器必须报。
    mutated = AUDIT_CONTEXT.sub(
        lambda _: "json.encode({ from = false, citizenid = 'CID' })", text, count=1
    )
    assert "citizenid" in AUDIT_CONTEXT.search(mutated).group(1)


def test_backfill_offices_skips_by_ref_not_by_active_office():
    text = OFFICE.read_text(encoding="utf-8")
    start = text.index("function IdentityOffice.BackfillOffices(")
    block = text[start:]
    assert "'s6:backfill:'" in block
    assert "if seen[ref] then" in block, "回填没有按 ref 是否已存在判断"
    assert "GetEffective(citizenid)" not in block, (
        "回填不能用「没有 active office」判断（remove 的会复活）"
    )


def test_console_commands_are_admin_and_office_only():
    text = COMMANDS.read_text(encoding="utf-8")
    for command in (
        "identity_office_appoint",
        "identity_office_suspend",
        "identity_office_reinstate",
        "identity_office_remove",
        "identity_office_list",
        "setoffice",
    ):
        assert f"'{command}'" in text, f"缺少命令 {command}"
    assert text.count("QBCore.Commands.Add") >= 6
    assert text.count("'admin')") >= 6, "office 命令没有注册 admin 权限"
    assert "source ~= 0" in text, "office 命令没有限定控制台"


def test_identity_resource_still_registers_no_net_events():
    hits = [
        path.relative_to(REPO).as_posix()
        for path in RESOURCE.rglob("*.lua")
        if NET_EVENT.search(path.read_text(encoding="utf-8"))
    ]
    assert not hits, f"S6 不新增 net event：{hits}"


# ---------------------------------------------------------------------------
# custom-police 桥接（五个 verb / duty / 审计）
# ---------------------------------------------------------------------------

def search_gate_problems(text: str) -> list[str]:
    """SearchPlayer 必须走 PolicePolicy.Can；只把 job.type 当授权要报错。"""
    problems: list[str] = []
    start = text.find("RegisterNetEvent('police:server:SearchPlayer'")
    assert start >= 0, "找不到 SearchPlayer handler"
    end = text.find("RegisterNetEvent('police:server:CuffPlayer'", start)
    block = text[start:end if end >= 0 else len(text)]
    if "PolicePolicy.Can(PlayerData, 'search.player'" not in block:
        problems.append("SearchPlayer 没有走 PolicePolicy.Can('search.player')")
    if "PlayerData.job.type ~= 'leo'" in block:
        problems.append("SearchPlayer 仍把 job.type 当授权")
    return problems


def test_custom_police_migrates_five_verbs_to_identity_bridge():
    policy = POLICE_POLICY.read_text(encoding="utf-8")
    for capability, verb in (
        ("arrest.create", "police.arrest"),
        ("citation.issue", "police.cite"),
        ("search.player", "police.search"),
        ("impound.vehicle", "police.impound"),
        ("evidence.register", "police.evidence"),
    ):
        assert f"['{capability}']" in policy and f"'{verb}'" in policy, (
            f"PolicePolicy 没有把 {capability} 桥到 {verb}"
        )
    assert "service_identity_Can" in policy
    assert "return false, 'not_policy'" in policy, "identity not_policy 没有 fail-closed"
    assert "PolicePolicy.RegionFor" in policy, "没有按目标坐标解析 region"

    assert not search_gate_problems(POLICE_INTERACTIONS.read_text(encoding="utf-8"))
    assert "PolicePolicy.Can(Player.PlayerData, 'impound.vehicle')" in (
        POLICE_COMMANDS.read_text(encoding="utf-8"))
    assert "PolicePolicy.Can(Player.PlayerData, 'impound.vehicle')" in (
        POLICE_VEHICLE.read_text(encoding="utf-8"))
    assert "PolicePolicy.Can(actor, 'citation.issue', targetData)" in (
        POLICE_P1.read_text(encoding="utf-8"))
    assert "PolicePolicy.Can(actor, 'arrest.create', targetData)" in (
        POLICE_P2_SYSTEM.read_text(encoding="utf-8"))
    assert "PolicePolicy.Can(actor, 'evidence.register', targetData)" in (
        POLICE_P2_EVIDENCE.read_text(encoding="utf-8"))


def test_custom_police_pushes_duty_after_police_units_write():
    text = POLICE_UNITS.read_text(encoding="utf-8")
    assert "service_identity_SetDuty" in text, "police_units 写入后没有推送 duty"
    upsert_at = text.index("local function upsertUnit(")
    push_at = text.index("pushIdentityDuty(citizenid, status ~= 'off_duty')", upsert_at)
    assert push_at > upsert_at, "upsertUnit 没有把状态推进 identity 缓存"
    # 启动回填在 core-identity 侧读 police_units（LoadDutyCache），不重复查全表。
    main = MAIN.read_text(encoding="utf-8")
    assert "IdentityOffice.LoadDutyCache()" in main


def test_custom_police_audit_appends_office_snapshot():
    text = POLICE_AUDIT.read_text(encoding="utf-8")
    assert "service_identity_GetOffice" in text
    assert "office_snapshot=" in text
    for key in ("office_id", "branch", "agency", "rank", "jurisdiction"):
        assert key in text, f"office_snapshot 缺少 {key}"
    assert "withOfficeSnapshot(detail, actorCid, actorKind)" in text


# ---------------------------------------------------------------------------
# 反向注入 1–4：Can() / office 绑定
# ---------------------------------------------------------------------------

CAN_MUTANT_FILES = [
    (CONFIG, "config.lua"),
    (AGENCIES, "config/agencies.lua"),
    # S7 起探针也加载这三个配置文件（court/da/city/treasury）。
    (LEGAL_CFG, "config/legal.lua"),
    (ADMIN_CFG, "config/administration.lua"),
    (TREASURY_CFG, "config/treasury.lua"),
    (POLICY, "config/policy.lua"),
    (IDENTITY, "server/identity.lua"),
    (CAN, "server/can.lua"),
]

OFFICE_MUTANT_FILES = [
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


def run_mutant_can(tmp_path: Path, old: str, new: str, name: str):
    root = prepare_mutant(
        tmp_path,
        CAN_MUTANT_FILES,
        mutate_src=CAN,
        mutate_relative="server/can.lua",
        old=old,
        new=new,
        name=name,
    )
    return parse_probe(run_probe_process(CAN_PROBE, root))


def test_reverse_injection_remove_status_check_is_red(tmp_path):
    data = run_mutant_can(
        tmp_path,
        "if office.status == 'suspended' then\n            return 'deny', 'office_suspended'\n        end\n        if office.status ~= 'active' then\n            return 'deny', 'no_office'\n        end",
        "",
        "mutant-status",
    )
    assert data["ok"] is False, "删掉 status 判断后探针仍然全绿"
    failed = failed_names(data)
    assert "arrest_suspended_office_is_denied" in failed, (
        f"停职用例没有拦住回归：{sorted(failed)}"
    )


def test_reverse_injection_remove_jurisdiction_check_is_red(tmp_path):
    data = run_mutant_can(
        tmp_path,
        "local jurisdictions = officeRule.jurisdictions",
        "local jurisdictions = nil",
        "mutant-jurisdiction",
    )
    assert data["ok"] is False, "删掉 jurisdiction 判断后探针仍然全绿"
    failed = failed_names(data)
    assert "arrest_lssd_in_city_is_out_of_jurisdiction" in failed
    assert "arrest_nil_region_is_unknown_region" in failed, (
        f"nil region 用例没有拦住回归：{sorted(failed)}"
    )


def test_reverse_injection_remove_duty_check_is_red(tmp_path):
    data = run_mutant_can(
        tmp_path,
        "if officeRule.duty == true and actor.duty ~= true then",
        "if false and officeRule.duty == true and actor.duty ~= true then",
        "mutant-duty",
    )
    assert data["ok"] is False, "删掉 duty 判断后探针仍然全绿"
    assert "arrest_off_duty_is_denied" in failed_names(data)


def test_reverse_injection_skip_org_binding_is_red(tmp_path):
    root = prepare_mutant(
        tmp_path,
        OFFICE_MUTANT_FILES,
        mutate_src=OFFICE,
        mutate_relative="server/office.lua",
        old="    local bound, bindErr = checkBinding(citizenid, agency)\n    if not bound then\n        return false, bindErr or 'orphan_office'\n    end",
        new="    local bound, bindErr = true, nil",
        name="mutant-org-binding",
    )
    data = parse_probe(run_probe_process(PROBE, root))
    assert data["ok"] is False, "office 不校验绑定 org 后探针仍然全绿"
    failed = failed_names(data)
    assert "appoint_without_member_is_orphan_office" in failed, (
        f"孤儿权力用例没有拦住回归：{sorted(failed)}"
    )


# ---------------------------------------------------------------------------
# 反向注入 5：把 client/job 判定当授权
# ---------------------------------------------------------------------------

def test_reverse_injection_search_gate_job_type_only_is_red():
    source = POLICE_INTERACTIONS.read_text(encoding="utf-8")
    assert not search_gate_problems(source)

    start = source.index("RegisterNetEvent('police:server:SearchPlayer'")
    end = source.index("RegisterNetEvent('police:server:CuffPlayer'", start)
    block = source[start:end]
    mutated_block = block.replace(
        "if not PolicePolicy.Can(PlayerData, 'search.player', SearchedPlayer.PlayerData) then return end",
        "if PlayerData.job.type ~= 'leo' then return end",
    ).replace(
        "if not PolicePolicy.Can(PlayerData, 'search.player') then return end",
        "",
    )
    assert mutated_block != block, "SearchPlayer 的代码形状变了，反向注入需要更新"
    mutated = source[:start] + mutated_block + source[end:]
    assert search_gate_problems(mutated), "把 job.type 当授权后检查器仍然全绿"
