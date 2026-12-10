"""S1（#539）—— core-identity：统一身份真相 + authority_audit。

分两层：

* 运行时探针（fixtures/identity_core_probe.lua）：真加载 config.lua 与
  server/identity.lua，覆盖 legacy cert_status/licences → qualification 映射、
  metadata.identity 投影、legacy vs DB 对账、确定性审计 ref。
  identity.lua 按契约只放纯函数，所以不需要 FiveM / MySQL 桩。
* 静态契约：迁移幂等（只 CREATE TABLE IF NOT EXISTS）、三张表的唯一键与
  active_branch 生成列、identity_office 的写者只有 server/office.lua（S6）、
  资源里没有 net event、投影不碰 job/gang（S4b 起只允许 projection.lua 派生
  licences/cert_status）、boot.json 顺序与 table_owners 登记。

S1 的纯函数不变量保持不变。S2 起 `identity.cfg` 默认 `shadow`：影子只并行计算，
旧判定仍决定结果；Can()/策略/影子的用例在 test_identity_can.py。
这里只证明 S1「新逻辑只写不判」的静态边界，真机启动另见报告的 ⛔ 段。

反向校验（本文件内，内存字符串）：把迁移里的 UNIQUE 删掉后
``migration_problems`` 必须报错；把 INSERT INTO identity_office 喂给
``office_insert_statements`` 必须被识别 —— 防止闸门写坏后永久假绿。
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
MIGRATION = BASE / "migrations" / "v4.10_identity_core.sql"
BOOT = BASE / "configs" / "boot.json"
OWNERS = BASE / "tests" / "architecture" / "table_owners.json"
IDENTITY_CFG = BASE / "configs" / "modules" / "identity.cfg"
PROBE = Path(__file__).resolve().parent / "fixtures" / "identity_core_probe.lua"

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_probe import assert_probe_ok, run_probe_process  # noqa: E402

TABLES = ("identity_office", "identity_qualification", "authority_audit")

FORBIDDEN_METADATA_WRITES = re.compile(
    r"SetMetaData\s*\(\s*['\"](?:licences|cert_status|job|gang|qualifications)['\"]"
)
NET_EVENT = re.compile(r"\bRegisterNetEvent\b")
OFFICE_INSERT = re.compile(
    r"\bINSERT\s+(?:IGNORE\s+)?INTO\s+`?identity_office`?\b", re.I
)

SERVER_SCRIPTS = (
    "'@core-framework/bus.lua'",
    "'@oxmysql/lib/MySQL.lua'",
    "'@core-framework/server/db.lua'",
    "'config.lua'",
    "'config/agencies.lua'",
    "'config/policy.lua'",
    "'config/orgs.lua'",
    "'server/identity.lua'",
    "'server/can.lua'",
    "'server/org.lua'",
    "'server/qualification.lua'",
    "'server/skill_gate.lua'",
    # S6：office 依赖 org 成员桥，必须在 projection/main 之前
    "'server/office.lua'",
    "'server/projection.lua'",
    "'server/reconcile.lua'",
    "'server/shadow.lua'",
    "'server/qualification_commands.lua'",
    "'server/office_commands.lua'",
    "'server/main.lua'",
    "'server/commands.lua'",
    "'server/org_commands.lua'",
)


# ---------------------------------------------------------------------------
# 运行时探针
# ---------------------------------------------------------------------------

@pytest.fixture(scope="module")
def probe_data() -> dict:
    proc = run_probe_process(PROBE, RESOURCE)
    return assert_probe_ok(proc, "core-identity 纯函数探针")


def test_probe_cases_are_all_green(probe_data):
    assert probe_data["ok"] is True and probe_data["failed"] == 0
    names = {row["name"] for row in probe_data["results"]}
    required = {
        "map_driver_held_becomes_active_grandfathered",
        "map_unclaimed_builds_no_row",
        "map_suspended_is_preserved",
        "map_revoked_is_preserved",
        "map_hazmat_is_mapped",
        "map_business_and_unknown_keys_are_ignored",
        "map_player_certs_list_is_ignored",
        "projection_police_is_public_office",
        "projection_lawyer_is_civilian",
        "projection_nil_job_is_safe",
        "projection_derives_legacy_licences",
        "projection_derives_legacy_cert_status",
        "projection_apply_accepts_callable_setmetadata",
        "projection_apply_writes_version_and_quals",
        "projection_apply_writes_orgs_in_same_write",
        "projection_apply_still_writes_legacy_keys",
        "diff_equal_is_empty",
        "diff_missing_row_is_reported",
        "diff_status_mismatch_is_reported",
        "audit_ref_is_deterministic",
    }
    assert required <= names, f"探针缺少用例：{sorted(required - names)}"


# ---------------------------------------------------------------------------
# 静态契约：迁移
# ---------------------------------------------------------------------------

def table_block(sql: str, table: str) -> str | None:
    match = re.search(
        rf"CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+`{table}`\s*\((.*?)\)\s*ENGINE\s*=",
        sql,
        re.I | re.S,
    )
    return match.group(1) if match else None


def migration_problems(sql: str) -> list[str]:
    """返回迁移违反 S1 契约的地方（空 = 通过）。纯函数，供反向校验直接调用。"""
    problems: list[str] = []

    for table in TABLES:
        block = table_block(sql, table)
        if block is None:
            problems.append(f"缺少 CREATE TABLE IF NOT EXISTS `{table}`")
            continue
        if not re.search(r"UNIQUE\s+KEY\s+`?\w+`?\s*\(\s*`ref`\s*\)", block, re.I):
            problems.append(f"{table}.ref 没有 UNIQUE 键（幂等 ref 无法兜底）")

    office = table_block(sql, "identity_office")
    if office is not None:
        if not re.search(
            r"`active_branch`[^\n]*GENERATED\s+ALWAYS\s+AS[^\n]*STORED", office, re.I
        ):
            problems.append("identity_office.active_branch 不是 STORED 生成列")
        if not re.search(
            r"UNIQUE\s+KEY\s+`?\w+`?\s*\(\s*`citizenid`\s*,\s*`active_branch`\s*\)",
            office,
            re.I,
        ):
            problems.append("identity_office 缺少 (citizenid, active_branch) 唯一键")

    qual = table_block(sql, "identity_qualification")
    if qual is not None:
        if not re.search(
            r"UNIQUE\s+KEY\s+`?\w+`?\s*\(\s*`citizenid`\s*,\s*`qual_id`\s*\)",
            qual,
            re.I,
        ):
            problems.append("identity_qualification 缺少 (citizenid, qual_id) 唯一键")
        if not re.search(r"\bKEY\s+`?\w+`?\s*\(\s*`status`\s*\)", qual, re.I):
            problems.append("identity_qualification 缺少 status 索引")

    audit = table_block(sql, "authority_audit")
    if audit is not None:
        if not re.search(
            r"\bKEY\s+`?\w+`?\s*\(\s*`verb`\s*,\s*`created_at`\s*\)", audit, re.I
        ):
            problems.append("authority_audit 缺少 (verb, created_at) 索引")

    if re.search(r"\bDROP\s+(?:TABLE|DATABASE)\b", sql, re.I):
        problems.append("迁移包含 DROP：S1 只增不删")

    for match in re.finditer(r"\bCREATE\s+TABLE\s+(?!IF\s+NOT\s+EXISTS\b)", sql, re.I):
        problems.append(f"非幂等 CREATE TABLE：{match.group(0)!r}")

    for match in re.finditer(r"\bINSERT\s+(?:IGNORE\s+)?INTO\b.*?;", sql, re.I | re.S):
        statement = match.group(0)
        if "IGNORE" not in statement.upper().split("INTO", 1)[0] and (
            "ON DUPLICATE KEY UPDATE" not in statement.upper()
        ):
            problems.append("回填 INSERT 既不 IGNORE 也没有 ON DUPLICATE KEY UPDATE")

    return problems


def office_insert_statements(text: str) -> list[str]:
    return [match.group(0) for match in OFFICE_INSERT.finditer(text)]


def test_migration_contract():
    assert MIGRATION.is_file(), f"缺少迁移 {MIGRATION}"
    problems = migration_problems(MIGRATION.read_text(encoding="utf-8"))
    assert not problems, "v4.10 迁移违反 S1 契约：\n" + "\n".join(problems)


def test_reverse_migration_checker_detects_missing_unique():
    """删掉迁移里的 UNIQUE 后检查器必须报错（证明不是真空闸门）。"""
    original = MIGRATION.read_text(encoding="utf-8")
    mutated = original.replace("UNIQUE KEY", "KEY")
    assert mutated != original, "迁移里没有 UNIQUE KEY，反向校验失去意义"
    problems = migration_problems(mutated)
    assert any("UNIQUE" in problem for problem in problems), (
        "删掉 UNIQUE 后检查器仍然全绿：" + repr(problems)
    )


def test_identity_office_writer_is_confined_to_office_lua():
    """S1 的 D8 在 S6 解禁：office 行只有 office.lua 的任命服务能写。

    其他文件（含命令层）必须调用 IdentityOffice.Appoint/SetStatus，不能自己
    INSERT identity_office —— 否则「唯一写者」和审计会被绕开。
    """
    sources = sorted(RESOURCE.rglob("*.lua"))
    hits = {
        path.name
        for path in sources
        if path.is_file() and office_insert_statements(path.read_text(encoding="utf-8"))
    }
    assert hits == {"office.lua"}, (
        f"identity_office 的写者必须是 server/office.lua，实测：{sorted(hits)}"
    )


def test_reverse_office_insert_detector_is_not_vacuous():
    sample = "MySQL.insert('INSERT INTO identity_office (ref) VALUES (?)', { ref })"
    assert office_insert_statements(sample), "identity_office 写入检测器失效"


# ---------------------------------------------------------------------------
# 静态契约：资源边界
# ---------------------------------------------------------------------------

def _resource_lua() -> list[Path]:
    return sorted(RESOURCE.rglob("*.lua"))


def test_identity_lua_stays_pure():
    files = _resource_lua()
    assert files, f"{RESOURCE} 下没有 Lua 源码"
    identity = (RESOURCE / "server" / "identity.lua").read_text(encoding="utf-8")
    for forbidden in ("CreateThread", "MySQL", "RegisterCommand", "RegisterNetEvent", "AddEventHandler"):
        assert forbidden not in identity, (
            f"server/identity.lua 必须是纯函数，不应出现 {forbidden}"
        )


def test_resource_registers_no_net_events():
    hits = [
        path.relative_to(REPO).as_posix()
        for path in _resource_lua()
        if NET_EVENT.search(path.read_text(encoding="utf-8"))
    ]
    assert not hits, f"S1 不新增 net event：{hits}"


def test_only_projection_writes_legacy_identity_fields():
    """S4b 边界变更：projection.lua 是唯一允许派生 legacy 兼容字段的文件。

    job/gang 仍由 qb-core 写；qualifications 不在本资源写。其他 core-identity
    文件如果直接写 licences/cert_status，就会绕过唯一写者。
    """
    allowed = (RESOURCE / "server" / "projection.lua")
    hits = [
        path.relative_to(REPO).as_posix()
        for path in _resource_lua()
        if path != allowed
        and FORBIDDEN_METADATA_WRITES.search(path.read_text(encoding="utf-8"))
    ]
    assert not hits, f"只有 projection.lua 可以派生 legacy 字段：{hits}"

    projection = allowed.read_text(encoding="utf-8")
    assert re.search(r"SetMetaData\s*\(\s*'identity'", projection), (
        "projection.lua 没有写 metadata.identity"
    )
    assert "SetMetaData('licences', projection.licences)" in projection, (
        "projection.lua 没有派生 metadata.licences"
    )
    assert "SetMetaData('cert_status', projection.cert_status)" in projection, (
        "projection.lua 没有派生 metadata.cert_status"
    )


def test_manifest_wires_scripts_in_order():
    manifest = (RESOURCE / "fxmanifest.lua").read_text(encoding="utf-8")
    assert "lua54 'yes'" in manifest
    positions = []
    for script in SERVER_SCRIPTS:
        assert script in manifest, f"fxmanifest 缺少 {script}"
        positions.append(manifest.index(script))
    assert positions == sorted(positions), "server_scripts 顺序与契约不一致"

    deps = re.search(r"dependencies\s*\{(.*?)\}", manifest, re.S)
    assert deps is not None, "fxmanifest 没有 dependencies"
    names = re.findall(r"['\"]([^'\"]+)['\"]", deps.group(1))
    assert names == ["qb-core", "core-framework", "oxmysql"], names


def test_identity_service_is_registered_on_the_bus():
    """S2 要读 `Identity.Get`；registration 必须在、且 manifest 真接线（check_bus_wiring 同口径）。"""
    main = (RESOURCE / "server" / "main.lua").read_text(encoding="utf-8")
    assert re.search(r"Bus\.RegisterService\(\s*'identity'", main), (
        "core-identity 没有注册 Bus.Identity 服务"
    )
    assert re.search(r"\bGet\s*=\s*getIdentity\b", main), "Identity.Get 没有接到 getIdentity"
    assert re.search(r"\bMode\s*=", main), "Identity.Mode 没有注册"
    manifest = (RESOURCE / "fxmanifest.lua").read_text(encoding="utf-8")
    assert "'@core-framework/bus.lua'" in manifest, (
        "使用 Bus.RegisterService 但 manifest 未 include @core-framework/bus.lua"
    )


def test_qb_core_is_resolved_through_exports_not_global():
    """跨资源 Lua state 看不到 qb-core 的全局 QBCore；必须 GetCoreObject。"""
    for name in ("server/main.lua", "server/commands.lua"):
        text = (RESOURCE / name).read_text(encoding="utf-8")
        assert "exports['qb-core']:GetCoreObject()" in text, (
            f"{name} 没有通过 exports['qb-core']:GetCoreObject() 取核心对象"
        )


def test_config_keeps_s1_defaults():
    config = (RESOURCE / "config.lua").read_text(encoding="utf-8")
    assert "Config.BackfillPageSize = 500" in config
    assert "Config.PublicJobs" in config
    for qual_id in (
        "drive.light",
        "drive.heavy",
        "air.fixed",
        "air.rotary",
        "boat",
        "weapon",
        "hazmat",
    ):
        assert f"['{qual_id}']" in config, f"QuaidCatalog 缺少 {qual_id}"
    assert "'business'" not in re.search(
        r"Config\.QualMap\s*=\s*\{(.*?)\}", config, re.S
    ).group(1), "business 幽灵键不得回填"


def test_identity_cfg_is_shadow_by_default_and_ensured():
    cfg = IDENTITY_CFG.read_text(encoding="utf-8")
    assert 'set identity_authority_mode "shadow"' in cfg
    assert re.search(r"^\s*ensure\s+core-identity\s*$", cfg, re.M)
    assert "identity_authority_mode" in (
        RESOURCE / "server" / "main.lua"
    ).read_text(encoding="utf-8")


# ---------------------------------------------------------------------------
# 登记：boot.json / table_owners.json
# ---------------------------------------------------------------------------

def test_boot_json_puts_identity_right_after_core():
    modules = json.loads(BOOT.read_text(encoding="utf-8"))["modules"]
    assert "identity.cfg" in modules, "boot.json 没有 identity.cfg"
    index = modules.index("identity.cfg")
    assert index > 0 and modules[index - 1] == "core.cfg", (
        f"identity.cfg 必须紧跟 core.cfg，实际前一个是 {modules[index - 1]!r}"
    )


def test_table_owners_registers_core_identity():
    registry = json.loads(OWNERS.read_text(encoding="utf-8"))
    assert "core-identity" in registry["scan"], (
        "table_owners.json 的 scan 没有 core-identity，FIT-02 不会扫这个 owner"
    )
    owner = next(
        (row for row in registry["owners"] if row["owner"] == "core-identity"), None
    )
    assert owner is not None, "table_owners.json 缺少 core-identity owner 块"
    assert "identity_*" in owner["tables"]
    assert "authority_audit" in owner["tables"]


def test_cross_resource_scan_has_a_directory_mapping():
    """FIT-02 的 scan 清单只认 RESOURCE_DIRS；缺映射会以 KeyError 红。"""
    source = (
        BASE / "tests" / "architecture" / "test_cross_resource_writes.py"
    ).read_text(encoding="utf-8")
    assert re.search(
        r'"core-identity"\s*:\s*RESOURCES\s*/\s*"\[system\]"\s*/\s*"core-identity"\s*/\s*"server"',
        source,
    ), "test_cross_resource_writes.py 的 RESOURCE_DIRS 没有 core-identity"


def test_startup_catchup_refreshes_online_players():
    """客户端自动重连早于 PlayerLoaded 时，启动后必须补跑投影。

    真机取证：core-identity 晚启动/重启时在线玩家的 metadata.identity 为空；
    `onResourceStart` 还可能早于 handler 注册，因此必须是启动线程 + 等待。
    """
    text = (RESOURCE / "server" / "main.lua").read_text(encoding="utf-8")
    assert "CreateThread" in text
    assert "Wait(3000)" in text
    assert "GetQBPlayers" in text
    assert "EnsurePlayer" in text
    assert "AddEventHandler('onResourceStart'" not in text, "onResourceStart 对自身资源不可靠，不能作为补偿路径"
