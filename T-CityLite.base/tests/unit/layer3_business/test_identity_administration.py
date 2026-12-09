"""S7（#545）—— core-identity：市长预算 + 州财政监管。

分层：

* 运行时探针（fixtures/identity_administration_probe.lua）：真加载 config /
  identity / can / administration / treasury，用假 Db + 假 qb-core/core-framework
  导出覆盖：
  - cap 纯函数（单笔 50k / 每日 200k / 非法金额）；
  - Spend 的 Can、cap、`CityTreasurySpend` 调用与 authority_audit 快照；
  - treasury Audit 只读、SetRate 只写 world_state + 审计；
  - 所有执行过的 SQL 都不出现 bank_accounts。
* 静态契约：Config.Budget、qb-core 的 `CityTreasurySpend` 只是 City.Spend 的
  转发（不新增余额写路径）、`/cityfund` 保持 admin 旁路且不占市长日额度、
  treasury 没有 bank_accounts 写。
* 反向注入：绕过单笔 cap → 探针红；treasury 写 bank_accounts → 探针/静态红；
  `/cityfund` 接上市长预算 → 静态检查器红。

    python3 -m pytest -q tests/unit/layer3_business/test_identity_administration.py
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
RESOURCE = BASE / "resources" / "[system]" / "core-identity"
QB_CORE = BASE / "resources" / "[qb]" / "qb-core"
CITY_TREASURY = QB_CORE / "server" / "services" / "city_treasury_service.lua"

CONFIG = RESOURCE / "config.lua"
AGENCIES = RESOURCE / "config" / "agencies.lua"
LEGAL_CFG = RESOURCE / "config" / "legal.lua"
ADMIN_CFG = RESOURCE / "config" / "administration.lua"
TREASURY_CFG = RESOURCE / "config" / "treasury.lua"
POLICY = RESOURCE / "config" / "policy.lua"
IDENTITY = RESOURCE / "server" / "identity.lua"
CAN = RESOURCE / "server" / "can.lua"
ADMINISTRATION = RESOURCE / "server" / "administration.lua"
TREASURY = RESOURCE / "server" / "treasury.lua"
LEGAL = RESOURCE / "server" / "legal.lua"

FIXTURES = Path(__file__).resolve().parent / "fixtures"
ADMIN_PROBE = FIXTURES / "identity_administration_probe.lua"

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_probe import (  # noqa: E402
    assert_probe_ok,
    failed_names,
    parse_probe,
    prepare_mutant,
    run_probe_process,
)

BANK_WRITE = re.compile(
    r"\b(?:INSERT\s+(?:IGNORE\s+)?INTO|REPLACE\s+INTO|UPDATE|DELETE\s+FROM)"
    r"\s+[`\"']?bank_accounts\b",
    re.I,
)

ADMIN_PROBE_FILES = [
    (CONFIG, "config.lua"),
    (AGENCIES, "config/agencies.lua"),
    (LEGAL_CFG, "config/legal.lua"),
    (ADMIN_CFG, "config/administration.lua"),
    (TREASURY_CFG, "config/treasury.lua"),
    (POLICY, "config/policy.lua"),
    (IDENTITY, "server/identity.lua"),
    (CAN, "server/can.lua"),
    (ADMINISTRATION, "server/administration.lua"),
    (TREASURY, "server/treasury.lua"),
]


# ---------------------------------------------------------------------------
# 运行时探针
# ---------------------------------------------------------------------------

@pytest.fixture(scope="module")
def admin_probe() -> dict:
    proc = run_probe_process(ADMIN_PROBE, RESOURCE)
    return assert_probe_ok(proc, "core-identity 预算/财政探针")


REQUIRED_CASES = {
    "caps_allow_below_limits",
    "caps_allow_exactly_per_spend",
    "caps_allow_exactly_per_day",
    "caps_reject_over_per_spend",
    "caps_reject_over_daily",
    "caps_reject_bad_amount",
    "spend_below_caps_calls_treasury",
    "spend_writes_audit_with_office_snapshot",
    "spend_without_office_is_denied",
    "spend_over_per_spend_does_not_call_treasury",
    "spend_over_daily_does_not_call_treasury",
    "spend_treasury_failure_writes_no_audit",
    "spend_concurrent_is_busy",
    "spend_after_release_is_not_busy",
    "balance_city_office_allowed",
    "balance_admin_allowed",
    "balance_civilian_denied",
    "treasury_audit_requires_office",
    "treasury_audit_returns_balance_and_flow",
    "treasury_rate_requires_director",
    "treasury_set_rate_writes_world_state",
    "treasury_set_rate_writes_audit_snapshot",
    "treasury_set_rate_rejects_bad_rate",
    "treasury_never_touches_bank_accounts",
}


def test_probe_cases_are_all_green(admin_probe):
    names = {row["name"] for row in admin_probe["results"]}
    assert REQUIRED_CASES <= names, f"探针缺少用例：{sorted(REQUIRED_CASES - names)}"


# ---------------------------------------------------------------------------
# 静态契约：预算配置 / 唯一余额写路径 / 命令
# ---------------------------------------------------------------------------

def strip_lua_comments(text: str) -> str:
    """注释里的 SQL 不算写路径（项目其余静态闸门同口径）。"""
    text = re.sub(r"--\[(=*)\[.*?\]\1\]", "", text, flags=re.S)
    return re.sub(r"--[^\n]*", "", text)


def bank_write_problems(text: str) -> list[str]:
    return [match.group(0) for match in BANK_WRITE.finditer(strip_lua_comments(text))]


def test_budget_caps_are_config_not_magic_numbers():
    text = ADMIN_CFG.read_text(encoding="utf-8")
    assert "Config.Budget" in text
    assert "per_spend = 50000" in text
    assert "per_day = 200000" in text
    assert "org = 'cityhall'" in text and "org_type = 'job'" in text


def test_city_treasury_spend_is_only_a_forwarder():
    text = CITY_TREASURY.read_text(encoding="utf-8")
    match = re.search(r"exports\('CityTreasurySpend',.*?\nend\)", text, re.S)
    assert match is not None, "qb-core 没有 CityTreasurySpend 导出"
    block = match.group(0)
    assert "City.Spend(amount, reason, ref, actor, cb)" in block, (
        "CityTreasurySpend 没有复用 City.Spend"
    )
    assert not bank_write_problems(block), "CityTreasurySpend 新增了余额写路径"
    # 余额写只允许出现在 City.Deposit / City.Spend 里（且都过 ValidateAmount）。
    assert text.count("UPDATE bank_accounts SET account_balance") == 2


def cityfund_gate_problems(text: str) -> list[str]:
    problems: list[str] = []
    if "RegisterCommand('cityfund'" not in text:
        problems.append("找不到 /cityfund 命令")
    if "QBCore.Functions.HasPermission(source, 'admin')" not in text:
        problems.append("/cityfund 没有 admin 判权")
    if "IdentityAdministration" in text or "city.budget.spend" in text:
        problems.append("/cityfund 不该接市长预算（它是 admin 旁路）")
    if "authority_audit" in text:
        problems.append("/cityfund 不该写 authority_audit（不占市长日额度）")
    return problems


def test_cityfund_remains_an_admin_bypass():
    text = CITY_TREASURY.read_text(encoding="utf-8")
    assert not cityfund_gate_problems(text), "；".join(cityfund_gate_problems(text))

    # 反向：把 admin 旁路接进市长预算后检查器必须红。
    mutated = text.replace(
        "local action = tostring(args[1] or ''):lower()",
        "local action = tostring(args[1] or ''):lower()\n    IdentityAdministration = IdentityAdministration",
        1,
    )
    assert mutated != text
    assert cityfund_gate_problems(mutated), "接上市长预算后检查器仍然全绿"

    # 日额度只统计 authority_audit 的 city.budget.spend；/cityfund 不进这张表。
    admin = ADMINISTRATION.read_text(encoding="utf-8")
    assert "WHERE `verb` = 'city.budget.spend'" in admin
    assert "`created_at` >= CURDATE()" in admin


def test_administration_uses_can_caps_and_owner_export():
    text = ADMINISTRATION.read_text(encoding="utf-8")
    assert "IdentityCore.Can(" in text
    assert "'city.budget.spend'" in text
    assert "{ region = 'city' }" in text
    assert "over_per_spend_cap" in text and "over_daily_cap" in text
    assert "CityTreasurySpend" in text
    assert not bank_write_problems(text), "administration.lua 直接写了 bank_accounts"
    assert "'citybudget'" in text, "缺少 /citybudget 命令"


def test_treasury_is_read_only_and_rate_is_world_state_only():
    text = TREASURY.read_text(encoding="utf-8")
    assert "CityTreasuryBalance" in text, "余额没有走 qb-core owner 导出"
    assert "service_world_state_SetRegionState" in text
    assert "RATE_REGION = 'state'" in text
    assert "RATE_KEY = 'treasury_rate'" in text
    assert "state:treasury_rate" not in text, "world_state 键写成了 state:treasury_rate"
    assert "SELECT" in text and "city_treasury_audit" in text
    assert not bank_write_problems(text), "treasury.lua 写了 bank_accounts"
    assert "'treasury'" in text, "缺少 /treasury 命令"

    # 反向：往 treasury.lua 里塞一条余额写，检查器必须红。
    injected = text + (
        "\nDb.Update('UPDATE bank_accounts SET account_balance = account_balance + ?', { 1 })\n"
    )
    assert bank_write_problems(injected), "注入余额写后静态检查器仍然全绿"


def test_no_s7_file_writes_the_bank_table():
    for path in (ADMINISTRATION, TREASURY, LEGAL):
        problems = bank_write_problems(path.read_text(encoding="utf-8"))
        assert not problems, f"{path.name} 写了 bank_accounts：{problems}"


# ---------------------------------------------------------------------------
# 反向注入：cap / treasury 余额写
# ---------------------------------------------------------------------------

def test_reverse_injection_bypassing_per_spend_cap_is_red(tmp_path):
    root = prepare_mutant(
        tmp_path,
        ADMIN_PROBE_FILES,
        mutate_src=ADMINISTRATION,
        mutate_relative="server/administration.lua",
        old=(
            "    if value > perSpend then\n"
            "        return false, 'over_per_spend_cap'\n"
            "    end"
        ),
        new=(
            "    if false then\n"
            "        return false, 'over_per_spend_cap'\n"
            "    end"
        ),
        name="mutant-budget-cap",
    )
    data = parse_probe(run_probe_process(ADMIN_PROBE, root))
    assert data["ok"] is False, "绕过单笔 cap 后探针仍然全绿"
    failed = failed_names(data)
    assert "caps_reject_over_per_spend" in failed
    assert "spend_over_per_spend_does_not_call_treasury" in failed


def test_reverse_injection_treasury_writes_balance_is_red(tmp_path):
    root = prepare_mutant(
        tmp_path,
        ADMIN_PROBE_FILES,
        mutate_src=TREASURY,
        mutate_relative="server/treasury.lua",
        old="    local rows, queryError = Db.Query(SQL_RECENT_FLOW, {})",
        new=(
            "    Db.Update('UPDATE bank_accounts SET account_balance = account_balance + ?', { 1 })\n"
            "    local rows, queryError = Db.Query(SQL_RECENT_FLOW, {})"
        ),
        name="mutant-treasury-write",
    )
    data = parse_probe(run_probe_process(ADMIN_PROBE, root))
    assert data["ok"] is False, "treasury 写余额后探针仍然全绿"
    assert "treasury_never_touches_bank_accounts" in failed_names(data)
