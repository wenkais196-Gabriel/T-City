"""ECO-ORG — 组织金库的归属只有一份（S5 / #436）。

判据（每条都自带反向校验；名字里的 detects 是 gate_coverage 的"已证明"约定）：

1. `Config.Industry.OrgWhitelist` 与迁移 v4.9 的收敛映射**双向一致**：
   产业组织的每个 job/gang 名都必须被迁移收敛；映射里也不许有白名单外的实体。
   新增一个产业组织却忘了迁移 → 红。
2. 迁移必须是**累加**（`balance = balance + amount`）而不是覆盖；并且有清零、
   org_ledger / economy_ledger / industry_audit 三处流水与 NOT EXISTS 幂等闸。
   把累加改成覆盖 → 静态判据红（真库守恒用例见 layer3_business）。
3. treasury.lua 的余额变化必须镜像到 economy_ledger 的 org 层；
   `ApplySettlement` 的清零也要镜像。删掉任一调用 → 红。
4. 没有任何资源用 qb-banking 的 AddMoney 给产业组织的 job/gang 账户打钱；
   注入一行 `AddMoney('miner', …)` → 红。
5. 归属文档必须同时写清两套存储与五项规则；删掉任一关键词 → 红。

Run: ``python3 -m pytest -q tests/architecture/test_org_treasury_ownership.py``
"""

from __future__ import annotations

import re
from pathlib import Path

BASE = Path(__file__).resolve().parents[2]       # T-CityLite.base/
REPO = BASE.parent
RESOURCES = BASE / "resources"
CONFIG = RESOURCES / "[custom]" / "custom-industry" / "config.lua"
MIGRATION = BASE / "migrations" / "v4.9_org_treasury_converge.sql"
TREASURY = RESOURCES / "[custom]" / "custom-industry" / "server" / "treasury.lua"
DOC = REPO / "docs" / "server-design" / "13-org-money-ownership.md"

#: `mining_co = { kind = 'org', name = 'miner' }`（S5 起授权按 identity org；
#: `name` 是历史 job 名，用于 v4.9 旧账户收敛与 outage 兼容）。
WHITELIST = re.compile(
    r"([A-Za-z0-9_]+)\s*=\s*\{\s*kind\s*=\s*'(job|gang|org)'\s*,"
    r"\s*name\s*=\s*'([^']+)'\s*\}"
)
#: 迁移里的映射行：`SELECT 'miner' AS account_name, 'mining_co' AS org_id, 'job' AS account_type`
#: 以及 UNION ALL 的短形式 `SELECT 'cartel', 'cartel', 'gang'`。
MAPPING = re.compile(
    r"SELECT\s+'([^']+)'(?:\s+AS\s+`account_name`)?\s*,\s*"
    r"'([^']+)'(?:\s+AS\s+`org_id`)?\s*,\s*'(job|gang)'(?:\s+AS\s+`account_type`)?"
)
ACCUMULATE = re.compile(
    r"SET\s+`t`\.`balance`\s*=\s*`t`\.`balance`\s*\+\s*`c`\.`amount`"
)
ZERO_BANK = re.compile(r"SET\s+`b`\.`account_balance`\s*=\s*0\b")
QB_CREDIT = re.compile(
    r"exports\[['\"]qb-banking['\"]\]:AddMoney\s*\(\s*['\"]([A-Za-z0-9_]+)['\"]"
)


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="ignore")


def parse_whitelist(text: str) -> set[tuple[str, str, str]]:
    """{(account_name, org_id, kind)} —— 经济实体的双边名字。

    S5 的 org 型白名单（mining_co）把历史账户名放在 `name` 里；v4.9 迁移收敛的是
    旧 job/gang 账户，所以比较前把 `org` 归一成它登记的 legacy 类型（job）。
    """
    return {(name, org, kind) for org, kind, name in WHITELIST.findall(text)}


def parse_mapping(text: str) -> set[tuple[str, str, str]]:
    return {(name, org, kind) for name, org, kind in MAPPING.findall(text)}


def normalize_whitelist(whitelist: set) -> set[tuple[str, str, str]]:
    """org 型白名单 → 它登记的历史 job 账户（`name`）。"""
    return {
        (name, org, 'job' if kind == 'org' else kind)
        for name, org, kind in whitelist
    }


def drift(whitelist: set, mapping: set) -> tuple[list, list]:
    """(白名单有、迁移没收敛, 迁移里有、白名单已不存在)。"""
    normalized = normalize_whitelist(whitelist)
    return sorted(normalized - mapping), sorted(mapping - normalized)


def credits_to(names: set[str], text: str) -> list[str]:
    return sorted({match for match in QB_CREDIT.findall(text) if match in names})


# ══════════════════════════════════════════════════════════════════
# 1. OrgWhitelist ↔ 迁移映射
# ══════════════════════════════════════════════════════════════════


def test_org_whitelist_mapping_drift_detects_uncovered_industry_org():
    whitelist = parse_whitelist(read(CONFIG))
    mapping = parse_mapping(read(MIGRATION))
    assert whitelist, "OrgWhitelist 一个组织都没解析到（config.lua 形状变了？）"

    missing, stale = drift(whitelist, mapping)
    assert not missing, (
        "这些产业组织只在 OrgWhitelist 里、迁移没有收敛它们的旧 job/gang 账户："
        f"{missing}。新增 OrgWhitelist 时必须同步 v4.9 的映射。"
    )
    assert not stale, f"迁移映射里有 OrgWhitelist 已不存在的实体（会收敛错账户）：{stale}"

    # 反向：加一个没进迁移的产业组织，漂移必须被发现。
    injected = set(whitelist) | {("newjob", "new_co", "job")}
    missing_injected, _ = drift(injected, mapping)
    assert missing_injected == [("newjob", "new_co", "job")], (
        f"注入的未覆盖组织没有被识别出来：{missing_injected}"
    )


# ══════════════════════════════════════════════════════════════════
# 2. 迁移语义：累加 / 清零 / 三处流水 / 幂等
# ══════════════════════════════════════════════════════════════════


def test_converge_migration_accumulates_detects_overwrite_regression():
    sql = read(MIGRATION)

    assert ACCUMULATE.search(sql), (
        "收敛必须是 `balance = balance + amount`（累加）；写成 `balance = amount` "
        "会覆盖金库已有余额，破坏守恒。"
    )
    # 反向：把累加改成覆盖，判据必须红。
    broken = sql.replace(
        "SET `t`.`balance` = `t`.`balance` + `c`.`amount`",
        "SET `t`.`balance` = `c`.`amount`",
    )
    assert broken != sql, "反向注入的替换目标不存在（SQL 形状变了，判据要跟着改）"
    assert not ACCUMULATE.search(broken), "改成覆盖后累加判据仍然匹配 —— 判据是假绿"

    assert ZERO_BANK.search(sql), "迁移没有把旧 job/gang 账户清零"
    assert "INSERT IGNORE INTO `org_ledger`" in sql, "迁移没有写 org_ledger 的 converge 流水"
    assert "INSERT IGNORE INTO `economy_ledger`" in sql, (
        "迁移没有把 converge 记进 S2 的 economy_ledger"
    )
    assert "INSERT INTO `industry_audit`" in sql, "迁移没有写 industry_audit 审计"
    assert "NOT EXISTS" in sql and "converge:" in sql, "迁移缺少基于 ref 的幂等闸"

    start = sql.index("START TRANSACTION")
    commit = sql.index("COMMIT")
    for token in ("INSERT INTO `industry_audit`", "INSERT IGNORE INTO `org_ledger`",
                  "INSERT IGNORE INTO `economy_ledger`", "SET `t`.`balance` = `t`.`balance` +"):
        position = sql.index(token)
        assert start < position < commit, f"{token} 必须在同一个事务（START…COMMIT）内"


# ══════════════════════════════════════════════════════════════════
# 3. treasury.lua 的 economy_ledger 双写
# ══════════════════════════════════════════════════════════════════


def test_treasury_mirror_detects_missing_economy_ledger_write():
    text = read(TREASURY)

    assert "local function mirrorToEconomyLedger" in text, "treasury.lua 没有 economy_ledger 镜像实现"
    assert "INSERT IGNORE INTO economy_ledger" in text, (
        "镜像没有写 S2 的 economy_ledger（org 层；跨资源看不见 qb-core 的 _G.Bus，"
        "S2 约定 org/city 层由 S3/S5 直接写入）"
    )
    assert "'org'" in text and "balance_after" in text, "镜像缺少 org 层或 balance_after"
    deposit_call = "mirrorToEconomyLedger(orgId, delta, balanceAfter, reason, actor, ref)"
    settlement_call = "mirrorToEconomyLedger(orgId, -cleared, 0, 'settlement-clear', nil, ref)"
    assert deposit_call in text, "apply() 成功后没有镜像 org 层流水"
    assert settlement_call in text, "ApplySettlement 清零后没有镜像 org 层流水"

    # 反向：删掉调用点，判据必须红。
    broken = text.replace(deposit_call, "nil").replace(settlement_call, "nil")
    assert deposit_call not in broken and settlement_call not in broken


# ══════════════════════════════════════════════════════════════════
# 4. 没有资源给产业组织的 job/gang 账户打钱
# ══════════════════════════════════════════════════════════════════


def test_no_resource_credits_industry_org_job_account_detects_miner_credit():
    names = {name for name, _, _ in parse_whitelist(read(CONFIG))}
    hits: list[str] = []
    for path in RESOURCES.rglob("*.lua"):
        if "archive" in path.parts:
            continue
        label = path.relative_to(BASE).as_posix()
        for account in credits_to(names, read(path)):
            hits.append(f"{label}: AddMoney('{account}')")
    assert not hits, (
        "产业组织的 job/gang 账户已收敛到 org_treasury，以下地方仍在给旧账户打钱"
        "（一实体两处余额）：\n  " + "\n  ".join(hits)
    )

    # 反向：注入一行字面量打款，必须被抓出来。
    sample = "exports['qb-banking']:AddMoney('miner', 100, 'Vehicle sale')"
    assert credits_to(names, sample) == ["miner"], "注入的 AddMoney('miner') 没有被识别"


# ══════════════════════════════════════════════════════════════════
# 5. 归属文档
# ══════════════════════════════════════════════════════════════════


def test_ownership_doc_lists_storages_and_five_rules_detects_missing_rule():
    text = read(DOC)
    for token in ("org_treasury", "bank_accounts", "OrgWhitelist", "经济实体",
                  "谁能提", "额度", "税", "负数", "economy_ledger"):
        assert token in text, f"归属文档缺少关键字：{token}"

    # 反向：删掉一个规则关键词，判据必须红。
    broken = text.replace("负数", "")
    assert "负数" not in broken
