"""S4b（#542 剩余）—— 资质/许可统一 + 授予路径适配。

分五层：

* 运行时探针（fixtures/identity_qualification_probe.lua）：真加载
  `config.lua` / `server/identity.lua` / `server/qualification.lua`，覆盖
  `NormalizeRef` / `PlanTransition` 全矩阵 / 读时过期 / 投影派生 / DB 服务
  （grant 幂等 ref、revoke/suspend/reinstate、每日过期扫描、审计不落 PII）。
  下半部分用假 Db + 假 qb-core export，验证的是**决策与参数**，不是 MariaDB。
* 门禁运行时：复用 `garages_probe.lua` / `shops_probe.lua` 的新增场景——
  地面 unclaimed 放行、suspended/revoked/expired 拒绝；航空硬拦；
  武器购买要求 weapon active。
* 静态契约：v4.12 迁移只加索引、manifest 顺序、Bus 六个新方法登记、
  适配器不再写 legacy 存储、StarterItems / 默认驾照 / business 幽灵键清理。
* 反向注入（必须实际跑红再还原）：revoked→active、删 ref 重复检查、
  投影读 players.certs、unclaimed 当拒绝、武器不检查 weapon。

反向注入的前三种在临时副本里跑 Lua 探针；后两种跑真实门禁资源。
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
REPO = BASE.parent
RESOURCE = BASE / "resources" / "[system]" / "core-identity"
QUALIFICATION = RESOURCE / "server" / "qualification.lua"
IDENTITY = RESOURCE / "server" / "identity.lua"
MIGRATION = BASE / "migrations" / "v4.12_identity_qualification.sql"
CONTRACTS = BASE / "tests" / "architecture" / "service_contracts.json"
CERT_SERVER = BASE / "resources" / "[custom]" / "custom-certificates" / "server" / "main.lua"
CAREER_SERVER = BASE / "resources" / "[custom]" / "custom-career" / "server" / "main.lua"
QUEST_SERVER = BASE / "resources" / "[custom]" / "custom-quest" / "server" / "main.lua"
DOCUMENTS_SERVER = BASE / "resources" / "[custom]" / "custom-documents" / "server" / "main.lua"
DOCUMENTS_CONFIG = BASE / "resources" / "[custom]" / "custom-documents" / "config.lua"
GARAGES_SERVER = BASE / "resources" / "[qb]" / "qb-garages" / "server" / "main.lua"
GARAGES_CLIENT = BASE / "resources" / "[qb]" / "qb-garages" / "client" / "main.lua"
SHOPS_SERVER = BASE / "resources" / "[qb]" / "qb-shops" / "server" / "main.lua"
VEHICLESHOP_BUS = BASE / "resources" / "[qb]" / "qb-vehicleshop" / "server" / "bus.lua"
QB_SHARED = BASE / "resources" / "[qb]" / "qb-core" / "shared" / "main.lua"
QB_CONFIG = BASE / "resources" / "[qb]" / "qb-core" / "config.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "identity_qualification_probe.lua"
GARAGES_PROBE = Path(__file__).resolve().parent / "fixtures" / "garages_probe.lua"
SHOPS_PROBE = Path(__file__).resolve().parent / "fixtures" / "shops_probe.lua"

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_probe import (  # noqa: E402
    assert_probe_ok,
    failed_names,
    parse_probe,
    prepare_mutant,
    run_probe_process,
)

REQUIRED_PROBE_CASES = {
    "normalize_ref_trims",
    "normalize_ref_rejects_empty",
    "normalize_ref_rejects_over_128",
    "effective_status_active_is_active",
    "effective_status_past_expiry_is_expired",
    "effective_status_suspended_past_reads_expired",
    "effective_status_revoked_past_stays_revoked",
    "plan_grant_none_inserts",
    "plan_grant_requires_issuer",
    "plan_grant_active_is_noop",
    "plan_grant_suspended_use_reinstate",
    "plan_grant_revoked_rejected",
    "plan_grant_expired_rejected",
    "plan_suspend_active_updates",
    "plan_suspend_suspended_noop",
    "plan_suspend_revoked_rejected",
    "plan_suspend_no_row_rejected",
    "plan_revoke_active_updates",
    "plan_revoke_suspended_updates",
    "plan_revoke_revoked_noop",
    "plan_revoke_no_row_rejected",
    "plan_reinstate_active_noop",
    "plan_reinstate_same_ref_is_stale",
    "plan_reinstate_requires_new_ref",
    "plan_reinstate_requires_evidence",
    "plan_reinstate_requires_issuer",
    "plan_reinstate_any_terminal_allows_new_ref",
    "plan_expire_due_updates",
    "plan_expire_not_due_noop",
    "plan_expire_revoked_noop",
    "plan_unknown_action_rejected",
    "projection_legacy_licences",
    "projection_legacy_cert_status",
    "projection_legacy_has_no_business",
    "projection_legacy_accepts_map",
    "projection_legacy_empty_safe",
    "map_player_certs_list_is_ignored",
    "db_grant_new_row_active",
    "db_grant_refreshes_online_projection",
    "db_audit_verb_is_qualification_grant",
    "db_grant_duplicate_ref_same_target",
    "db_duplicate_does_not_change_ref",
    "db_grant_ref_conflict_other_target",
    "db_grant_active_is_already_active",
    "db_grant_unknown_qual_rejected",
    "db_grant_missing_issuer_rejected",
    "db_grant_revoked_use_reinstate",
    "db_suspend_active_updates",
    "db_suspend_twice_is_noop",
    "db_grant_after_suspend_blocked",
    "db_reinstate_same_ref_stale",
    "db_reinstate_missing_ref_rejected",
    "db_reinstate_missing_evidence_rejected",
    "db_reinstate_new_ref_reactivates",
    "db_expired_is_read_as_expired",
    "db_suspend_expired_rejected",
    "db_grant_expired_use_reinstate",
    "db_reinstate_expired_allowed",
    "db_expire_due_count",
    "db_expire_audit_is_summary",
    "db_expire_refreshes_online_only",
    "db_audit_context_has_no_citizenid",
}


@pytest.fixture(scope="module")
def probe_data() -> dict:
    proc = run_probe_process(PROBE, RESOURCE)
    return assert_probe_ok(proc, "core-identity qualification 探针")


def test_probe_cases_are_all_green(probe_data):
    assert probe_data["ok"] is True and probe_data["failed"] == 0
    names = {row["name"] for row in probe_data["results"]}
    assert REQUIRED_PROBE_CASES <= names, (
        f"探针缺少用例：{sorted(REQUIRED_PROBE_CASES - names)}"
    )


# ---------------------------------------------------------------------------
# v4.12 迁移契约
# ---------------------------------------------------------------------------

def migration_problems(sql: str) -> list[str]:
    problems: list[str] = []
    sql = re.sub(r"--[^\n]*", "", sql)
    if not re.search(
        r"CREATE\s+INDEX\s+IF\s+NOT\s+EXISTS\s+`?\w+`?\s+ON\s+`identity_qualification`"
        r"\s*\(\s*`status`\s*,\s*`expires_at`\s*\)",
        sql,
        re.I,
    ):
        problems.append("缺少 (status, expires_at) 的 CREATE INDEX IF NOT EXISTS")
    if re.search(r"\bDROP\s+(?:TABLE|DATABASE|INDEX)\b", sql, re.I):
        problems.append("S4b 迁移只增不删（不要 DROP）")
    if re.search(r"\bALTER\s+TABLE\b", sql, re.I):
        problems.append("S4b 迁移不改现有表（用 CREATE INDEX IF NOT EXISTS）")
    if re.search(r"\bINSERT\s+INTO\b|\bUPDATE\s+`", sql, re.I):
        problems.append("S4b 迁移不应写数据（只加索引）")
    return problems


def test_migration_contract():
    assert MIGRATION.is_file(), f"缺少迁移 {MIGRATION}"
    problems = migration_problems(MIGRATION.read_text(encoding="utf-8"))
    assert not problems, "v4.12 迁移违反 S4b 契约：\n" + "\n".join(problems)


def test_reverse_migration_checker_detects_missing_index():
    original = MIGRATION.read_text(encoding="utf-8")
    # 注释里也出现过同样的短语；只改真实的 DDL 行。
    mutated = original.replace(
        "CREATE INDEX IF NOT EXISTS `idx_qual_status_expires`",
        "CREATE INDEX `idx_qual_status_expires`",
        1,
    )
    assert mutated != original
    assert migration_problems(mutated), "删掉 IF NOT EXISTS 后检查器仍然全绿"


# ---------------------------------------------------------------------------
# 资源静态契约：manifest / Bus / 服务契约登记
# ---------------------------------------------------------------------------

def test_manifest_wires_qualification_before_main():
    manifest = (RESOURCE / "fxmanifest.lua").read_text(encoding="utf-8")
    for script in ("'server/qualification.lua'", "'server/qualification_commands.lua'"):
        assert script in manifest, f"fxmanifest 缺少 {script}"
    assert manifest.index("'server/qualification.lua'") < manifest.index("'server/main.lua'")
    assert manifest.index("'server/qualification_commands.lua'") < manifest.index(
        "'server/main.lua'")


def test_bus_registers_qualification_methods():
    main = (RESOURCE / "server" / "main.lua").read_text(encoding="utf-8")
    for method, target in (
        ("GetQualification", "IdentityQualification.Get"),
        ("ListQualifications", "IdentityQualification.List"),
        ("GrantQualification", "IdentityQualification.Grant"),
        ("SuspendQualification", "IdentityQualification.Suspend"),
        ("RevokeQualification", "IdentityQualification.Revoke"),
        ("ReinstateQualification", "IdentityQualification.Reinstate"),
    ):
        assert re.search(rf"\b{method}\s*=\s*{re.escape(target)}", main), (
            f"Bus.Identity 没有注册 {method} = {target}"
        )


def test_service_contracts_registers_qualification_methods():
    contracts = json.loads(CONTRACTS.read_text(encoding="utf-8"))
    methods = contracts["services"]["identity"]["methods"]
    for method in (
        "GetQualification",
        "ListQualifications",
        "GrantQualification",
        "SuspendQualification",
        "RevokeQualification",
        "ReinstateQualification",
    ):
        assert method in methods, f"service_contracts.json 缺少 identity.{method}"
        assert methods[method]["reviewed"] is True, f"{method} 没有复核标记"


def test_qualification_sql_is_parameterised_and_has_no_select_star():
    text = QUALIFICATION.read_text(encoding="utf-8")
    assert "SELECT *" not in text.upper()
    assert "?" in text
    assert re.search(r"LIMIT\s+\d+", text, re.I)
    assert "FROM `identity_qualification`" in text
    # 审计 context 只允许枚举/计数，不能把 citizenid 拼进去。
    assert re.search(
        r"json\.encode\(\{\s*from\s*=.+?to\s*=.+?qual_id\s*=",
        text,
        re.S,
    ), "审计 context 形状变了：应只有 from/to/qual_id"


# ---------------------------------------------------------------------------
# 适配器静态契约
# ---------------------------------------------------------------------------

def test_certificates_is_an_adapter_not_a_writer():
    text = CERT_SERVER.read_text(encoding="utf-8")
    assert "service_identity_GrantQualification" in text
    assert "service_identity_RevokeQualification" in text
    assert "service_identity_SuspendQualification" in text
    assert "service_identity_ReinstateQualification" in text
    assert "SetMetaData('licences'" not in text, "custom-certificates 不得再写 licences"
    assert "SetMetaData('cert_status'" not in text, "custom-certificates 不得再写 cert_status"
    assert "license_%s_use_reinstate" in text
    assert "'unclaimed_not_allowed'" in text


def test_career_reads_certs_from_identity_not_players_column():
    text = CAREER_SERVER.read_text(encoding="utf-8")
    assert "service_identity_GrantQualification" in text
    assert "service_identity_RevokeQualification" in text
    assert "service_identity_ListQualifications" in text
    assert "UPDATE players SET certs" not in text, "custom-career 仍写 players.certs"
    assert "SetMetaData('licences'" not in text, "custom-career 仍写 licences"
    assert "licences['driver'] = true" not in text, "pilot 授予仍隐式送 driver"


def test_quest_commands_have_no_metadata_fallback():
    text = QUEST_SERVER.read_text(encoding="utf-8")
    # 注释里说明“不再写 metadata.licences”是允许的；判的是真实赋值/写入。
    code = re.sub(r"--[^\n]*", "", text)
    grant = code.split("RegisterCommand('grantheavy'", 1)[1].split(
        "RegisterCommand('debugquest'", 1)[0]
    assert "licences['heavy']" not in grant, "/grantheavy 仍直接写 heavy 布尔"
    assert "SetMetaData('licences'" not in grant
    assert "exports['custom-certificates']:GrantLicense" in grant
    assert "exports['custom-certificates']:RevokeLicense" in grant


def test_documents_drop_business_and_read_projection():
    server = DOCUMENTS_SERVER.read_text(encoding="utf-8")
    config = DOCUMENTS_CONFIG.read_text(encoding="utf-8")
    assert "'business'" not in server, "custom-documents 仍在查验 business"
    assert "business = " not in config, "custom-documents 仍登记 business 标签"
    assert "metadata.identity" in server, "custom-documents 没有读 identity 投影"
    assert "expired = " in config, "CertStatusLabels 缺少 expired"


def test_starter_items_and_defaults_match_s4b():
    shared = re.sub(r"--[^\n]*", "", QB_SHARED.read_text(encoding="utf-8"))
    starter = re.search(r"QBShared\.StarterItems\s*=\s*\{(.*?)\n\}", shared, re.S)
    assert starter is not None, "找不到 StarterItems 块"
    assert "driver_license" not in starter.group(1), "StarterItems 仍自动发 driver_license"
    assert "phone" in starter.group(1) and "id_card" in starter.group(1)

    config = re.sub(r"--[^\n]*", "", QB_CONFIG.read_text(encoding="utf-8"))
    licences = re.search(r"licences\s*=\s*\{(.*?)\}", config, re.S)
    cert_status = re.search(r"cert_status\s*=\s*\{(.*?)\}", config, re.S)
    assert licences and "driver = false" in licences.group(1)
    assert cert_status and "driver = 'unclaimed'" in cert_status.group(1)
    assert "business" not in licences.group(1), "licences 仍有 business 幽灵键"
    assert "business" not in cert_status.group(1), "cert_status 仍有 business 幽灵键"


def test_gate_resources_read_identity_projection():
    for path in (GARAGES_SERVER, GARAGES_CLIENT, SHOPS_SERVER, VEHICLESHOP_BUS):
        text = path.read_text(encoding="utf-8")
        assert "metadata.identity" in text or "playerQuals" in text, (
            f"{path.relative_to(REPO).as_posix()} 没有读 identity 投影"
        )
        assert "quals" in text, f"{path.relative_to(REPO).as_posix()} 没有读 quals"


# ---------------------------------------------------------------------------
# 运行时门禁：地面软执法 / 航空硬拦 / 武器 active
# ---------------------------------------------------------------------------

def _run_gate_probe(probe: Path, resource: Path) -> dict[str, str]:
    proc = run_probe_process(probe, resource)
    assert proc.returncode == 0, f"门禁探针失败：{proc.stderr}\n{proc.stdout}"
    data: dict[str, str] = {}
    for line in proc.stdout.splitlines():
        key, sep, value = line.partition("|")
        if sep:
            data.setdefault(key.strip(), value.strip())
    assert "HANDLER_ERROR" not in data, f"handler 抛错：{data.get('HANDLER_ERROR')}"
    return data


def test_garages_ground_and_aviation_gates():
    data = _run_gate_probe(GARAGES_PROBE, BASE / "resources" / "[qb]" / "qb-garages")
    for key in (
        "SPAWN_DRIVER_UNCLAIMED_ALLOWED",
        "SPAWN_DRIVER_SUSPENDED_BLOCKED",
        "SPAWN_DRIVER_REVOKED_BLOCKED",
        "SPAWN_DRIVER_EXPIRED_BLOCKED",
        "SPAWN_PILOT_UNCLAIMED_BLOCKED",
        "SPAWN_PILOT_ACTIVE_ALLOWED",
        "SPAWN_ROTARY_ACTIVE_ALLOWED",
        "SPAWN_PILOT_LEGACY_HELD_ALLOWED",
        "SPAWN_DRIVER_LEGACY_SUSPENDED_BLOCKED",
    ):
        assert data.get(key) == "true", f"{key}={data.get(key)}（期望 true）"


def test_shops_weapon_gate():
    data = _run_gate_probe(SHOPS_PROBE, BASE / "resources" / "[qb]" / "qb-shops")
    for key in (
        "WEAPON_UNCLAIMED_BLOCKED",
        "WEAPON_KNIFE_STILL_VISIBLE",
        "WEAPON_ACTIVE_ALLOWED",
        "WEAPON_SUSPENDED_BLOCKED",
        "WEAPON_REVOKED_BLOCKED",
        "WEAPON_LEGACY_HELD_ALLOWED",
        "WEAPON_LEGACY_UNCLAIMED_BLOCKED",
    ):
        assert data.get(key) == "true", f"{key}={data.get(key)}（期望 true）"


# ---------------------------------------------------------------------------
# 反向注入 1：PlanTransition 允许 revoked → active
# ---------------------------------------------------------------------------

def test_reverse_injection_revoked_to_active_is_red(tmp_path):
    old = "        revoked = { action = 'reject', reason = 'use_reinstate' },"
    new = "        revoked = { action = 'update', to = 'active' },"
    root = prepare_mutant(
        tmp_path,
        [
            (RESOURCE / "config.lua", "config.lua"),
            (IDENTITY, "server/identity.lua"),
            (QUALIFICATION, "server/qualification.lua"),
        ],
        mutate_src=QUALIFICATION,
        mutate_relative="server/qualification.lua",
        old=old,
        new=new,
    )
    proc = run_probe_process(PROBE, root)
    data = parse_probe(proc)
    assert data["ok"] is False, "revoked→active 注入后探针仍然全绿"
    assert "plan_grant_revoked_rejected" in failed_names(data), (
        "revoked→active 没有被 grant 用例拦住：" + json.dumps(failed_names(data), ensure_ascii=False)
    )


# ---------------------------------------------------------------------------
# 反向注入 2：去掉 ref 重复检查
# ---------------------------------------------------------------------------

def test_reverse_injection_missing_ref_check_is_red(tmp_path):
    old = "    if existing.citizenid == citizenid and existing.qual_id == qualId then"
    new = "    if false and existing.citizenid == citizenid and existing.qual_id == qualId then"
    root = prepare_mutant(
        tmp_path,
        [
            (RESOURCE / "config.lua", "config.lua"),
            (IDENTITY, "server/identity.lua"),
            (QUALIFICATION, "server/qualification.lua"),
        ],
        mutate_src=QUALIFICATION,
        mutate_relative="server/qualification.lua",
        old=old,
        new=new,
    )
    proc = run_probe_process(PROBE, root)
    data = parse_probe(proc)
    assert data["ok"] is False, "去掉 ref 重复检查后探针仍然全绿"
    assert "db_grant_duplicate_ref_same_target" in failed_names(data), (
        "ref 幂等用例没有拦住：" + json.dumps(failed_names(data), ensure_ascii=False)
    )


# ---------------------------------------------------------------------------
# 反向注入 3：投影改回读 players.certs
# ---------------------------------------------------------------------------

def test_reverse_injection_projection_reads_players_certs_is_red(tmp_path):
    old = "            elseif licences[legacyKey] == true then"
    new = (
        "            elseif licences[legacyKey] == true"
        " or (type(metadata.certs) == 'table' and #metadata.certs > 0) then"
    )
    root = prepare_mutant(
        tmp_path,
        [
            (RESOURCE / "config.lua", "config.lua"),
            (IDENTITY, "server/identity.lua"),
            (QUALIFICATION, "server/qualification.lua"),
        ],
        mutate_src=IDENTITY,
        mutate_relative="server/identity.lua",
        old=old,
        new=new,
    )
    proc = run_probe_process(PROBE, root)
    data = parse_probe(proc)
    assert data["ok"] is False, "投影读 players.certs 后探针仍然全绿"
    assert "map_player_certs_list_is_ignored" in failed_names(data), (
        "players.certs 用例没有拦住：" + json.dumps(failed_names(data), ensure_ascii=False)
    )


# ---------------------------------------------------------------------------
# 反向注入 4：把 unclaimed 当拒绝（地面软执法）
# ---------------------------------------------------------------------------

def test_reverse_injection_unclaimed_rejected_is_red(tmp_path):
    old = "    return status ~= 'suspended' and status ~= 'revoked' and status ~= 'expired'"
    new = "    return status == 'active'"
    root = prepare_mutant(
        tmp_path,
        [
            (BASE / "resources" / "[qb]" / "qb-garages" / "config.lua", "config.lua"),
            (GARAGES_SERVER, "server/main.lua"),
        ],
        mutate_src=GARAGES_SERVER,
        mutate_relative="server/main.lua",
        old=old,
        new=new,
    )
    data = _run_gate_probe(GARAGES_PROBE, root)
    assert data["SPAWN_DRIVER_UNCLAIMED_ALLOWED"] == "false", (
        "把 unclaimed 当拒绝后，新角色地面取车用例仍然放行"
    )


# ---------------------------------------------------------------------------
# 反向注入 5：武器购买不检查 weapon
# ---------------------------------------------------------------------------

def test_reverse_injection_weapon_gate_removed_is_red(tmp_path):
    old = "    if license == 'weapon' then"
    new = "    if false then"
    root = prepare_mutant(
        tmp_path,
        [
            (BASE / "resources" / "[qb]" / "qb-shops" / "config.lua", "config.lua"),
            (SHOPS_SERVER, "server/main.lua"),
        ],
        mutate_src=SHOPS_SERVER,
        mutate_relative="server/main.lua",
        old=old,
        new=new,
    )
    data = _run_gate_probe(SHOPS_PROBE, root)
    assert data["WEAPON_UNCLAIMED_BLOCKED"] == "false", (
        "去掉 weapon 硬拦后，unclaimed 玩家仍然买不到枪（门禁用例没有区分度）"
    )
