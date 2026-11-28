"""S5 / #436 — 组织金库收敛：economy_ledger 双写 + 迁移守恒。

两类断言：

1. **离线（真跑 Lua）**：`Treasury` 的每次余额变化在 org_ledger 成功之后追加一条
   `economy_ledger` 的 org 层流水（INSERT IGNORE + 全局唯一 ref）；镜像失败不影响
   资金动作（org_ledger 是权威业务流水）。
2. **真库（有 DB 时跑，否则 skip）**：迁移 v4.9 在种子库上连跑两次 ——
   余额守恒、旧 job/gang 账户清零、org_ledger / economy_ledger / industry_audit
   各留下 converge 记录。反向注入：把迁移里的累加改成覆盖，守恒断言必须红：

       $env:TCITY_CONVERGE_MIGRATION = '<覆盖版副本>.sql'
       python -m pytest tests/unit/layer3_business/test_org_treasury_converge.py -q
       $env:TCITY_CONVERGE_MIGRATION = $null      # 恢复正式迁移

   连接参数取 `TCITY_DB_*`；未设置时回落到 `TCITY_SERVER_CFG` 指向的 server.cfg
   的 mysql_connection_string（与 tools/dev/db_query.py 同一口径）。
"""

from __future__ import annotations

import os
import re
import uuid
from pathlib import Path

import pytest

from industry_harness import (
    PROBE_COMMON,
    TREASURY_MODULES,
    TREASURY_PROBE,
    _run,
    read_text,
)

BASE = Path(__file__).resolve().parents[3]          # T-CityLite.base/
MIGRATION = BASE / "migrations" / "v4.9_org_treasury_converge.sql"
SCHEMA = BASE / "tests" / "fixtures" / "tcity_schema.sql"
TABLES = ("bank_accounts", "org_treasury", "org_ledger", "industry_audit", "economy_ledger")
DSN = re.compile(r"mysql://([^:]+):([^@]+)@([^/?]+)/([^?\"\s]+)")
TREASURY_SRC = BASE / "resources" / "[custom]" / "custom-industry" / "server" / "treasury.lua"

#: 在 S1 金库探针上只补 `economy_ledger` 的 INSERT IGNORE：按参数形状同时认
#: 带 actor（9 参）与不带 actor（8 参，citizenid 是 SQL 字面量 NULL）两种 SQL。
MIRROR_PROBE = r"""
__mirrors = {}
__failEconomyLedger = false
local __baseInsert = MySQL.insert.await
MySQL.insert.await = function(sql, values)
    if not sql:find('INSERT IGNORE INTO economy_ledger', 1, true) then
        return __baseInsert(sql, values)
    end
    if __failEconomyLedger then return 'probe: forced economy_ledger failure' end
    local hasActor = #values == 9
    local offset = hasActor and 1 or 0
    local row = {
        layer = values[1],
        citizenid = hasActor and values[2] or nil,
        org_id = values[2 + offset],
        amount = tonumber(values[3 + offset]),
        direction = values[4 + offset],
        balance_after = tonumber(values[5 + offset]),
        reason = values[6 + offset],
        source_resource = values[7 + offset],
        ref = values[8 + offset],
    }
    for _, existing in ipairs(__mirrors) do
        if existing.ref == row.ref then return { affectedRows = 0 } end
    end
    __mirrors[#__mirrors + 1] = row
    return { insertId = #__mirrors }
end
"""


def run_with_mirror(body: str) -> dict[str, str]:
    return _run(
        body,
        stubs=read_text(PROBE_COMMON, TREASURY_PROBE) + "\n" + MIRROR_PROBE,
        modules=TREASURY_MODULES,
    )


def mirror_text(row: dict) -> str:
    return "|".join([
        str(row.get("layer")), str(row.get("direction")), str(row.get("amount")),
        str(row.get("reason")), str(row.get("ref")), str(row.get("org_id")),
        str(row.get("citizenid")), str(row.get("balance_after")),
    ])


# ══════════════════════════════════════════════════════════════════
# 1. 离线：economy_ledger 双写
# ══════════════════════════════════════════════════════════════════


def test_treasury_mirrors_movements_to_economy_ledger():
    """成功的入账/出账各追加一条 org 层；被拒绝与重复 ref 不追加。"""
    row = r"""
        local m = __mirrors[%d] or {}
        __emit('%s', table.concat({
            tostring(m.layer), tostring(m.direction), tostring(m.amount),
            tostring(m.reason), tostring(m.ref), tostring(m.org_id),
            tostring(m.citizenid), tostring(m.balance_after),
        }, '|'))
    """
    out = run_with_mirror(r"""
        __reset()
        __seed('mining_co', 1000)
        local ok1 = Treasury.Deposit('mining_co', 500, 'sale', { actor = 'cid-1', ref = 'sale:9' })
        local ok2 = Treasury.Withdraw('mining_co', 200, 'facility-build', { actor = 'cid-1', ref = 'build:9' })
        local ok3, err3 = Treasury.Withdraw('mining_co', 999999, 'withdraw', { ref = 'w:bad' })
        local ok4, err4 = Treasury.Deposit('mining_co', 500, 'sale', { ref = 'sale:9' })
        __emit('OKS', table.concat({ tostring(ok1), tostring(ok2), tostring(ok3), tostring(ok4) }, ','))
        __emit('ERR3', tostring(err3))
        __emit('ERR4', tostring(err4))
        __emit('MIRROR_COUNT', tostring(#__mirrors))
    """ + row % (1, "MIRROR1") + row % (2, "MIRROR2") + r"""
        __emit('BAL', tostring(__balance('mining_co')))
        __emit('LEDGER', tostring(__ledgerCount()))
    """)

    assert out["OKS"] == "true,true,false,false", f"资金动作结果异常：{out}"
    assert out["ERR3"] == "insufficient_funds", "余额不足没有被拒绝"
    assert out["ERR4"] == "duplicate_ref", "同一 ref 第二次入账没有被幂等拒绝"
    assert out["MIRROR_COUNT"] == "2", (
        f"成功动作 2 笔，economy_ledger 镜像了 {out['MIRROR_COUNT']} 条"
    )
    assert out["MIRROR1"] == "org|in|500|sale|org:mining_co:sale:9|mining_co|cid-1|1500", (
        f"入账镜像形状不对（ref 必须带 org:<orgId>: 命名空间）：{out['MIRROR1']}"
    )
    assert out["MIRROR2"] == "org|out|200|facility-build|org:mining_co:build:9|mining_co|cid-1|1300", (
        f"出账镜像形状不对：{out['MIRROR2']}"
    )
    assert out["BAL"] == "1300" and out["LEDGER"] == "2", "镜像影响了 org_ledger 的权威结果"


def test_treasury_mirror_failure_does_not_fail_the_movement():
    """economy_ledger 不可用时，org_ledger 与余额仍然成功（记账层不能反向卡资金）。"""
    out = run_with_mirror(r"""
        __reset()
        __failEconomyLedger = true
        __seed('mining_co', 1000)
        local ok, err = Treasury.Deposit('mining_co', 500, 'sale', { actor = 'cid-1', ref = 'sale:10' })
        __emit('OK', tostring(ok))
        __emit('ERR', tostring(err or 'nil'))
        __emit('BAL', tostring(__balance('mining_co')))
        __emit('LEDGER', tostring(__ledgerCount()))
        __emit('MIRRORS', tostring(#__mirrors))
    """)

    assert out["OK"] == "true", f"economy_ledger 失败把入账也判成了失败：{out}"
    assert out["ERR"] == "nil"
    assert out["BAL"] == "1500", "镜像失败后余额没有入账"
    assert out["LEDGER"] == "1", "镜像失败后 org_ledger 没有落地"
    assert out["MIRRORS"] == "0", "镜像失败时不应记下一条 economy_ledger"


def test_settlement_clear_is_mirrored_too():
    """结算清零也是余额变化：ApplySettlement 必须镜像 org:out（静态 + 调用点）。"""
    text = TREASURY_SRC.read_text(encoding="utf-8")
    assert "mirrorToEconomyLedger(orgId, -cleared, 0, 'settlement-clear', nil, ref)" in text, (
        "ApplySettlement 清零后没有镜像 economy_ledger"
    )


# ══════════════════════════════════════════════════════════════════
# 2. 真库：迁移守恒 / 清零 / converge 记录（可重复执行）
# ══════════════════════════════════════════════════════════════════


def _db_config() -> dict:
    pytest.importorskip("mysql.connector", reason="mysql-connector-python 未安装")
    host = os.environ.get("TCITY_DB_HOST", "127.0.0.1")
    port = int(os.environ.get("TCITY_DB_PORT", "3306"))
    user = os.environ.get("TCITY_DB_USER", "swk")
    password = os.environ.get("TCITY_DB_PASS", "")
    database = os.environ.get("TCITY_DB_NAME", "TCityLite")

    if not password:
        cfg_path = os.environ.get("TCITY_SERVER_CFG", "")
        if cfg_path and Path(cfg_path).is_file():
            match = DSN.search(Path(cfg_path).read_text(encoding="utf-8", errors="ignore"))
            if match:
                user, password, hostport, database = match.groups()
                host, _, port_text = hostport.partition(":")
                port = int(port_text or 3306)
    if not password:
        pytest.skip("没有 TCITY_DB_PASS / TCITY_SERVER_CFG，跳过真库迁移用例")
    return {
        "host": host, "port": port, "user": user, "password": password,
        "database": database, "charset": "utf8mb4", "autocommit": True,
    }


@pytest.fixture
def scratch_db():
    """独立的临时库；用例结束 DROP，不碰 TCityLite 活库。"""
    # 先过 _db_config()：没有 mysql-connector-python 或没有口令时**在导入前** skip，
    # 否则 fixture 里的裸 import 会在 CI（没装 mysql 包）直接 ModuleNotFoundError。
    cfg = _db_config()
    mysql_connector = pytest.importorskip(
        "mysql.connector", reason="mysql-connector-python 未安装")
    name = "tcity_s5_" + uuid.uuid4().hex[:10]
    conn = mysql_connector.connect(**cfg)
    cur = conn.cursor()
    cur.execute(f"CREATE DATABASE `{name}` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci")
    cur.execute(f"USE `{name}`")
    try:
        yield cur
    finally:
        try:
            cur.execute(f"DROP DATABASE IF EXISTS `{name}`")
        finally:
            cur.close()
            conn.close()


def _table_ddl(schema: str, table: str) -> str:
    match = re.search(r"CREATE TABLE (?:IF NOT EXISTS )?`?" + table + r"`?\s*\(", schema, re.I)
    assert match, f"fixture 里没有 {table}"
    end = schema.index(";", match.end())
    return schema[match.start():end + 1]


def _load_schema(cur) -> None:
    schema = SCHEMA.read_text(encoding="utf-8")
    for table in TABLES:
        cur.execute(_table_ddl(schema, table))


def _seed(cur, miner: int = 500, cartel: int = 300) -> None:
    cur.execute(
        "INSERT INTO bank_accounts (citizenid, account_name, account_balance, account_type, users) "
        "VALUES (NULL,'miner',%s,'job','[]'),(NULL,'cartel',%s,'gang','[]'),"
        "(NULL,'ambulance',2000,'job','[]'),(NULL,'police',0,'job','[]')",
        (miner, cartel))
    cur.execute(
        "INSERT INTO org_treasury (org_id, balance, prestige, cycle_no) "
        "VALUES ('mining_co',210000,1,39),('cartel',200000,0,39)")


def _statements(sql: str) -> list[str]:
    body = "\n".join(
        line for line in sql.splitlines() if not line.lstrip().startswith("--"))
    return [part.strip() for part in body.split(";") if part.strip()]


def _migration_path() -> Path:
    override = os.environ.get("TCITY_CONVERGE_MIGRATION")
    return Path(override) if override else MIGRATION


def _apply_migration(cur, path: Path) -> None:
    for index, statement in enumerate(_statements(path.read_text(encoding="utf-8")), 1):
        try:
            cur.execute(statement)
        except Exception as exc:   # pragma: no cover - 失败时给出可定位的语句
            raise AssertionError(
                f"迁移 {path.name} 第 {index} 条失败：{statement[:160]}…\n{exc}") from exc
        if cur.with_rows:
            cur.fetchall()


def _scalar(cur, sql: str) -> int:
    cur.execute(sql)
    row = cur.fetchone()
    return int(row[0] or 0)


def _totals(cur) -> tuple[int, int, int]:
    bank = _scalar(
        cur, "SELECT COALESCE(SUM(account_balance),0) FROM bank_accounts "
             "WHERE account_type IN ('job','gang')")
    org = _scalar(cur, "SELECT COALESCE(SUM(balance),0) FROM org_treasury")
    return bank, org, bank + org


def _bank_balance(cur, name: str) -> int:
    cur.execute("SELECT account_balance FROM bank_accounts WHERE account_name = %s", (name,))
    return int(cur.fetchone()[0])


def _treasury_balance(cur, org: str) -> int:
    cur.execute("SELECT balance FROM org_treasury WHERE org_id = %s", (org,))
    return int(cur.fetchone()[0])


def test_converge_migration_is_conserved_and_idempotent(scratch_db):
    cur = scratch_db
    _load_schema(cur)
    _seed(cur)

    before = _totals(cur)
    assert before == (2800, 410000, 412800), f"种子余额不对：{before}"

    path = _migration_path()
    _apply_migration(cur, path)
    after_first = _totals(cur)

    # 守恒的是**总额**：bank 减少的 800 必须等于 org_treasury 增加的 800。
    # 先断言守恒，反向注入（覆盖余额）时失败信息才直接指向"不守恒"。
    assert after_first[2] == before[2], f"第一次迁移不守恒：{before} → {after_first}"
    assert before[0] - after_first[0] == after_first[1] - before[1], (
        f"两处之间的转移额不相等：{before} → {after_first}")

    # 第一次：旧账户清零、金库累加、三处各留一条 converge。
    assert _bank_balance(cur, "miner") == 0, "miner job 账户没有清零"
    assert _bank_balance(cur, "cartel") == 0, "cartel gang 账户没有清零"
    assert _bank_balance(cur, "ambulance") == 2000, "服务机构账户被误动"
    assert _treasury_balance(cur, "mining_co") == 210500, "mining_co 没有并入 500（或覆盖了旧余额）"
    assert _treasury_balance(cur, "cartel") == 200300, "cartel 没有并入 300"

    cur.execute("SELECT ref, delta, balance_after FROM org_ledger ORDER BY ref")
    ledger = {row[0]: (int(row[1]), int(row[2])) for row in cur.fetchall()}
    assert ledger == {
        "converge:cartel:cartel:v4.9": (300, 200300),
        "converge:mining_co:miner:v4.9": (500, 210500),
    }, f"org_ledger 的 converge 流水不对：{ledger}"

    cur.execute(
        "SELECT ref, layer, amount, direction, balance_after, source_resource "
        "FROM economy_ledger ORDER BY ref")
    economy = {
        row[0]: (row[1], int(row[2]), row[3], int(row[4]), row[5])
        for row in cur.fetchall()
    }
    assert economy == {
        "converge:cartel:cartel:v4.9":
            ("org", 300, "in", 200300, "migration:v4.9"),
        "converge:mining_co:miner:v4.9":
            ("org", 500, "in", 210500, "migration:v4.9"),
    }, f"economy_ledger 的 org 层流水不对：{economy}"

    cur.execute("SELECT COUNT(*) FROM industry_audit WHERE action = 'treasury.converge'")
    assert int(cur.fetchone()[0]) == 2, "industry_audit 没有逐账户记 converge"

    # 第二次：全部 no-op（余额、流水、审计都不增长）。
    _apply_migration(cur, path)
    after_second = _totals(cur)
    assert after_second[2] == before[2], (
        f"第二次迁移改变了总额：{after_second} != {before}")
    assert after_second == after_first, "第二次迁移不是 no-op（余额又变了）"
    cur.execute("SELECT COUNT(*) FROM org_ledger")
    assert int(cur.fetchone()[0]) == 2, "第二次迁移重复写了 org_ledger"
    cur.execute("SELECT COUNT(*) FROM economy_ledger")
    assert int(cur.fetchone()[0]) == 2, "第二次迁移重复写了 economy_ledger"
    cur.execute("SELECT COUNT(*) FROM industry_audit")
    assert int(cur.fetchone()[0]) == 2, "第二次迁移重复写了 industry_audit"


def test_converge_zero_balance_overlap_is_recorded_once(scratch_db):
    """活库的 miner 目前就是 0：迁移仍要留下 delta=0 的 converge 证据（且只一次）。"""
    cur = scratch_db
    _load_schema(cur)
    _seed(cur, miner=0, cartel=0)

    path = _migration_path()
    _apply_migration(cur, path)
    _apply_migration(cur, path)

    cur.execute("SELECT ref, delta, balance_after FROM org_ledger ORDER BY ref")
    rows = {row[0]: (int(row[1]), int(row[2])) for row in cur.fetchall()}
    assert rows == {
        "converge:cartel:cartel:v4.9": (0, 200000),
        "converge:mining_co:miner:v4.9": (0, 210000),
    }, f"0 余额重叠账户没有留下（且仅一次）converge 记录：{rows}"


def test_live_org_whitelist_accounts_have_no_nonzero_balance():
    """活库不变量：OrgWhitelist 映射的 job/gang 账户不得再持有余额。

    注意断言的是**余额**而不是行不存在：qb-banking 启动会为 Shared.Jobs 的每个
    job 重建 0 余额账户（server.lua 的 CreateJobAccount(job, 0)），删行不持久。
    """
    cfg = _db_config()
    import mysql.connector

    conn = mysql.connector.connect(**cfg)
    cur = conn.cursor()
    try:
        cur.execute(
            "SELECT account_name, account_balance FROM bank_accounts "
            "WHERE account_type IN ('job','gang') AND account_name IN ('miner','cartel')")
        bad = [(name, int(balance)) for name, balance in cur.fetchall() if int(balance) != 0]
        assert not bad, (
            "这些产业组织的旧 bank 账户仍有余额（一个实体两处余额）："
            f"{bad}。跑 v4.9_org_treasury_converge.sql。")
    finally:
        cur.close()
        conn.close()
