"""S5（#543）—— 平民技能门禁 + 每日产出配额。

分层：

* core-identity 运行时探针（fixtures/identity_skill_gate_probe.lua）：真加载
  `config.lua` / `config/policy.lua` / `server/identity.lua` /
  `server/qualification.lua` / `server/skill_gate.lua`，用假 Db 验证 Check /
  Consume / Usage / BackfillMiners 的决策与参数。假 Db 按 SQL 里**真的写出来的**
  条件求值 —— 删掉原子守卫，超限用例会红。
* custom-mining 运行时探针（fixtures/mining_skill_gate_probe.lua）：真加载
  config / identity_gate / main / smelter，证明门禁来自 core-identity 的 Can()
  而不是 job，且配额拒绝时不产出、不扣原料。
* 静态契约：v4.13 迁移、fixture、manifest 顺序、Bus 方法、industry 白名单。
* 反向注入（实际跑红后还原）：
  1. 删掉 custom-mining 的技能判断 → 无技能用例红；
  2. 配额绕过 DB（只存内存）→ 累加用例红；
  3. UPSERT 去掉上限条件 → 超限用例红；
  4. mining_co 白名单改回 job → 非 org 成员用例红。
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
RESOURCE = BASE / "resources" / "[system]" / "core-identity"
SKILL_GATE = RESOURCE / "server" / "skill_gate.lua"
CONFIG = RESOURCE / "config.lua"
POLICY = RESOURCE / "config" / "policy.lua"
MAIN = RESOURCE / "server" / "main.lua"
MANIFEST = RESOURCE / "fxmanifest.lua"
MIGRATION = BASE / "migrations" / "v4.13_identity_skill_usage.sql"
FIXTURE = BASE / "tests" / "fixtures" / "tcity_schema.sql"

MINING = BASE / "resources" / "[custom]" / "custom-mining"
MINING_MAIN = MINING / "server" / "main.lua"
MINING_SMELTER = MINING / "server" / "smelter.lua"
MINING_GATE = MINING / "server" / "identity_gate.lua"
MINING_MANIFEST = MINING / "fxmanifest.lua"
INDUSTRY = BASE / "resources" / "[custom]" / "custom-industry"
INDUSTRY_CONFIG = INDUSTRY / "config.lua"
INDUSTRY_ACCESS = INDUSTRY / "server" / "access.lua"

IDENTITY_PROBE = Path(__file__).resolve().parent / "fixtures" / "identity_skill_gate_probe.lua"
MINING_PROBE = Path(__file__).resolve().parent / "fixtures" / "mining_skill_gate_probe.lua"

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_probe import (  # noqa: E402
    assert_probe_ok,
    failed_names,
    parse_probe,
    prepare_mutant,
    run_probe_process,
)

REQUIRED_PROBE_CASES = {
    "limit_defaults_are_300_150",
    "limit_unknown_skill_is_nil",
    "policy_skill_mining_reads_qual_id",
    "check_active_allows",
    "check_defaults_to_mining",
    "check_missing_denies",
    "check_suspended_denies",
    "check_revoked_denies",
    "check_expired_reads_as_missing",
    "check_db_error_denies",
    "usage_zero_without_row",
    "consume_first_inserts",
    "consume_accumulates",
    "consume_exact_limit_allows",
    "consume_over_limit_rejected",
    "consume_over_limit_does_not_increase",
    "consume_single_request_over_cap_rejected",
    "consume_bad_units_rejected",
    "consume_unknown_skill_rejected",
    "concurrent_upsert_never_exceeds_limit",
    "day_boundary_resets_usage",
    "backfill_scans_only_miners",
    "backfill_grants_missing_rows",
    "backfill_uses_migration_issuer_and_evidence",
    "backfill_skips_existing_without_reviving",
    "backfill_is_idempotent",
    "backfill_audit_is_counts_only",
}

MINING_SCENARIOS = {
    "no_skill": {"no_skill_no_items", "no_skill_no_event", "no_skill_feedback"},
    "skill_ok": {
        "skill_ok_adds_item", "skill_ok_fires_event", "skill_ok_no_error_feedback",
    },
    "quota_denied": {
        "quota_denied_no_items", "quota_denied_no_event", "quota_denied_feedback",
    },
    "identity_error": {
        "identity_error_fails_closed", "identity_error_feedback",
    },
    "smelt_ok": {"smelt_ok_consumes_inputs", "smelt_ok_adds_ingot"},
    "smelt_quota_denied": {
        "smelt_quota_denied_keeps_inputs",
        "smelt_quota_denied_no_output",
        "smelt_quota_denied_feedback",
    },
    "smelt_no_skill": {"smelt_no_skill_keeps_inputs", "smelt_no_skill_feedback"},
    "smelt_recipes_allowed": {"smelt_recipes_allowed_for_civilian"},
    "smelt_recipes_denied": {"smelt_recipes_denied_without_skill"},
}


# ---------------------------------------------------------------------------
# 运行时探针
# ---------------------------------------------------------------------------

@pytest.fixture(scope="module")
def identity_probe() -> dict:
    proc = run_probe_process(IDENTITY_PROBE, RESOURCE)
    return assert_probe_ok(proc, "core-identity skill gate 探针")


def test_identity_probe_cases_are_all_green(identity_probe):
    assert identity_probe["ok"] is True and identity_probe["failed"] == 0
    names = {row["name"] for row in identity_probe["results"]}
    assert REQUIRED_PROBE_CASES <= names, (
        f"探针缺少用例：{sorted(REQUIRED_PROBE_CASES - names)}"
    )


@pytest.mark.parametrize("scenario", sorted(MINING_SCENARIOS))
def test_mining_probe_scenario(scenario: str):
    proc = run_probe_process(MINING_PROBE, MINING, scenario)
    data = assert_probe_ok(proc, f"custom-mining 技能门禁探针（{scenario}）")
    names = {row["name"] for row in data["results"]}
    assert MINING_SCENARIOS[scenario] <= names, (
        f"{scenario} 缺少用例：{sorted(MINING_SCENARIOS[scenario] - names)}"
    )


# ---------------------------------------------------------------------------
# 配置 / 策略 / 迁移 / 接线
# ---------------------------------------------------------------------------

def test_config_has_daily_limits_and_convars():
    text = CONFIG.read_text(encoding="utf-8")
    assert "Config.SkillDailyLimits" in text
    for token in ("['mining.ore']", "300", "mining_daily_ore",
                  "['mining.bar']", "150", "mining_daily_bar"):
        assert token in text, f"config.lua 缺少每日配额配置：{token}"


def test_policy_registers_skill_mining():
    text = POLICY.read_text(encoding="utf-8")
    assert re.search(
        r"\[\s*'skill\.mining'\s*\]\s*=\s*\{.*?qualification\s*=\s*\{.*?"
        r"param\s*=\s*'qual_id'.*?status\s*=\s*'active'",
        text,
        re.S,
    ), "policy.lua 没有登记 skill.mining 的 qualification 规则"


def migration_problems(sql: str) -> list[str]:
    problems: list[str] = []
    cleaned = re.sub(r"--[^\n]*", "", sql)
    if not re.search(
        r"CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+`identity_skill_usage`", cleaned, re.I
    ):
        problems.append("缺少 CREATE TABLE IF NOT EXISTS identity_skill_usage")
    if not re.search(
        r"PRIMARY\s+KEY\s*\(\s*`citizenid`\s*,\s*`skill_id`\s*,\s*`day`\s*\)",
        cleaned,
        re.I,
    ):
        problems.append("主键必须是 (citizenid, skill_id, day)（原子 UPSERT 的锚点）")
    if not re.search(r"`units`\s+int\s+unsigned\s+NOT\s+NULL", cleaned, re.I):
        problems.append("units 必须是 int unsigned NOT NULL")
    if re.search(r"\bDROP\s+(?:TABLE|DATABASE|INDEX)\b", cleaned, re.I):
        problems.append("S5 迁移只增不删（不要 DROP）")
    if re.search(r"\bALTER\s+TABLE\b", cleaned, re.I):
        problems.append("S5 迁移不改现有表")
    return problems


def test_migration_contract():
    assert MIGRATION.is_file(), f"缺少迁移 {MIGRATION}"
    problems = migration_problems(MIGRATION.read_text(encoding="utf-8"))
    assert not problems, "v4.13 迁移违反 S5 契约：\n" + "\n".join(problems)


def test_reverse_migration_checker_detects_missing_if_not_exists():
    original = MIGRATION.read_text(encoding="utf-8")
    mutated = original.replace(
        "CREATE TABLE IF NOT EXISTS `identity_skill_usage`",
        "CREATE TABLE `identity_skill_usage`",
        1,
    )
    assert mutated != original
    assert migration_problems(mutated), "去掉 IF NOT EXISTS 后检查器仍然全绿"


def test_fixture_has_skill_usage_table():
    text = FIXTURE.read_text(encoding="utf-8")
    assert re.search(
        r"CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+`identity_skill_usage`", text, re.I
    ), "tests/fixtures/tcity_schema.sql 缺少 identity_skill_usage"


def test_manifest_loads_skill_gate_before_main():
    manifest = MANIFEST.read_text(encoding="utf-8")
    assert "'server/skill_gate.lua'" in manifest
    assert manifest.index("'server/skill_gate.lua'") < manifest.index("'server/main.lua'")
    assert manifest.index("'server/qualification.lua'") < manifest.index(
        "'server/skill_gate.lua'")


def test_bus_registers_can_and_skill_methods():
    text = MAIN.read_text(encoding="utf-8")
    for method, target in (
        ("Can", "can"),
        ("SkillUsage", "IdentitySkill.Usage"),
        ("SkillConsume", "IdentitySkill.Consume"),
    ):
        assert re.search(rf"\b{method}\s*=\s*{re.escape(target)}\b", text), (
            f"Bus.Identity 没有注册 {method} = {target}"
        )


# ---------------------------------------------------------------------------
# 适配器静态契约
# ---------------------------------------------------------------------------

def test_custom_mining_no_longer_checks_job():
    for path in (MINING_MAIN, MINING_SMELTER):
        text = path.read_text(encoding="utf-8")
        assert "job.name ~= 'miner'" not in text, f"{path.name} 仍在按 job 判定采矿"
        assert "MiningIdentityGate.Allowed" in text, f"{path.name} 没有走 identity 门禁"
    main = MINING_MAIN.read_text(encoding="utf-8")
    assert "MiningIdentityGate.Consume(" in main and "'mining.ore'" in main
    smelter = MINING_SMELTER.read_text(encoding="utf-8")
    assert "MiningIdentityGate.Consume(" in smelter and "'mining.bar'" in smelter
    assert "MiningIdentityGate.Allowed(source)" in smelter, (
        "冶炼配方回调没有走同一套技能门禁"
    )


def test_custom_mining_manifest_loads_gate_first():
    manifest = MINING_MANIFEST.read_text(encoding="utf-8")
    assert manifest.index("'server/identity_gate.lua'") < manifest.index("'server/main.lua'")
    assert manifest.index("'server/identity_gate.lua'") < manifest.index(
        "'server/smelter.lua'")


def test_custom_industry_mining_co_is_org_and_fail_closed():
    config = INDUSTRY_CONFIG.read_text(encoding="utf-8")
    assert re.search(
        r"mining_co\s*=\s*\{\s*kind\s*=\s*'org'", config
    ), "custom-industry config 没有把 mining_co 改成 org 型"
    access = INDUSTRY_ACCESS.read_text(encoding="utf-8")
    assert "if def.kind == 'org' then" in access, "access.lua 缺少 org 型的硬拒绝分支"
    block = access.split("if def.kind == 'org' then", 1)[1].split("end", 1)[0]
    assert "return false, 0" in block, "org 型未命中没有返回拒绝"


# ---------------------------------------------------------------------------
# 反向注入 1：删掉 custom-mining 的技能判断
# ---------------------------------------------------------------------------

def test_reverse_injection_mining_skill_gate_removed_is_red(tmp_path):
    old = """    if not MiningIdentityGate.Allowed(src) then
        feedback(src, _L(src, 'mining_staff_only'), 'error')
        return
    end
"""
    new = ""
    root = prepare_mutant(
        tmp_path,
        [
            (MINING / "config.lua", "config.lua"),
            (MINING_GATE, "server/identity_gate.lua"),
            (MINING_MAIN, "server/main.lua"),
            (MINING_SMELTER, "server/smelter.lua"),
        ],
        mutate_src=MINING_MAIN,
        mutate_relative="server/main.lua",
        old=old,
        new=new,
    )
    proc = run_probe_process(MINING_PROBE, root, "no_skill")
    data = parse_probe(proc)
    assert data["ok"] is False, "删掉技能判断后，无技能采矿用例仍然全绿"
    assert "no_skill_no_items" in failed_names(data), (
        "无技能用例没有拦住回归：" + str(sorted(failed_names(data)))
    )


# ---------------------------------------------------------------------------
# 反向注入 2：配额只存内存（不写 DB）
# ---------------------------------------------------------------------------

def test_reverse_injection_quota_in_memory_is_red(tmp_path):
    old = "    local affected, err = Db.Update(SQL_UPSERT_USAGE, {"
    new = "    local affected, err = (function() return 1, nil end)(SQL_UPSERT_USAGE, {"
    root = prepare_mutant(
        tmp_path,
        [
            (CONFIG, "config.lua"),
            (POLICY, "config/policy.lua"),
            (RESOURCE / "server" / "identity.lua", "server/identity.lua"),
            (RESOURCE / "server" / "qualification.lua", "server/qualification.lua"),
            (SKILL_GATE, "server/skill_gate.lua"),
        ],
        mutate_src=SKILL_GATE,
        mutate_relative="server/skill_gate.lua",
        old=old,
        new=new,
    )
    proc = run_probe_process(IDENTITY_PROBE, root)
    data = parse_probe(proc)
    assert data["ok"] is False, "配额只存内存后探针仍然全绿"
    assert "consume_accumulates" in failed_names(data), (
        "DB 派生用量用例没有拦住回归：" + str(sorted(failed_names(data)))
    )


# ---------------------------------------------------------------------------
# 反向注入 3：UPSERT 去掉上限条件
# ---------------------------------------------------------------------------

def test_reverse_injection_over_limit_still_increments_is_red(tmp_path):
    old = (
        "    `units` = IF(`units` + VALUES(`units`) <= ?, "
        "`units` + VALUES(`units`), `units`)"
    )
    new = "    `units` = `units` + VALUES(`units`)"
    root = prepare_mutant(
        tmp_path,
        [
            (CONFIG, "config.lua"),
            (POLICY, "config/policy.lua"),
            (RESOURCE / "server" / "identity.lua", "server/identity.lua"),
            (RESOURCE / "server" / "qualification.lua", "server/qualification.lua"),
            (SKILL_GATE, "server/skill_gate.lua"),
        ],
        mutate_src=SKILL_GATE,
        mutate_relative="server/skill_gate.lua",
        old=old,
        new=new,
    )
    proc = run_probe_process(IDENTITY_PROBE, root)
    data = parse_probe(proc)
    assert data["ok"] is False, "去掉 UPSERT 上限条件后探针仍然全绿"
    assert "consume_over_limit_rejected" in failed_names(data), (
        "超限用例没有拦住回归：" + str(sorted(failed_names(data)))
    )


# ---------------------------------------------------------------------------
# 反向注入 4：mining_co 白名单回退 job
# ---------------------------------------------------------------------------

INDUSTRY_ACCESS_PROBE = r"""
local CONFIG = arg[1]
local SOURCE = arg[2]

GetConvar = function(_, default) return default end
exports = {
    ['core-identity'] = {
        service_identity_GetOrgMembership = function(_, _source, _orgId)
            -- identity 明确回答：不是 mining_co 成员。
            return { member = false, level = 0, source = 'db' }
        end,
    },
}

assert(loadfile(CONFIG))()
assert(loadfile(SOURCE))()

local player = {
    PlayerData = {
        source = 7,
        job = { name = 'miner', grade = { level = 4 } },
    },
}
local member = IndustryAccess.OrgMembership(player, 'mining_co')
io.write(member and 'MEMBER' or 'DENIED')
os.exit(member and 1 or 0)
"""


def test_reverse_injection_industry_org_falls_back_to_job_is_red(tmp_path):
    probe = tmp_path / "industry_access_probe.lua"
    probe.write_text(INDUSTRY_ACCESS_PROBE, encoding="utf-8")

    original = run_probe_process(probe, INDUSTRY_CONFIG, INDUSTRY_ACCESS)
    assert original.returncode == 0 and original.stdout.strip() == "DENIED", (
        f"identity 明确 deny 时应当拒绝：{original.stdout} / {original.stderr}"
    )

    # 把白名单改回 job 型 = 「回退 job」的回归形状。
    mutant_config = tmp_path / "industry_config_job.lua"
    mutant_config.write_text(
        INDUSTRY_CONFIG.read_text(encoding="utf-8").replace(
            "mining_co = { kind = 'org', name = 'miner' }",
            "mining_co = { kind = 'job', name = 'miner' }",
            1,
        ),
        encoding="utf-8",
    )
    mutant = run_probe_process(probe, mutant_config, INDUSTRY_ACCESS)
    assert mutant.returncode != 0 or mutant.stdout.strip() != "DENIED", (
        "白名单改回 job 后，非 org 成员的 miner 仍被拒绝（反向注入没有区分度）"
    )
