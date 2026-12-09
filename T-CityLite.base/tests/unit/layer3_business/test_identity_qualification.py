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
