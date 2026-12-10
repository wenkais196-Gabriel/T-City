"""OPS — `db_backup.py` 的对象计数口径（#688）。

背景：manifest 写 `tables: 84`，恢复演练打印 89，两个数都对但口径不同
（84 基表 + 5 视图）。没有断言时，这份"不一致"会被读成"恢复缺 5 张表"，
反过来也可能把真丢表当成正常。

这里只测**纯函数**（不碰 docker / 数据库），判据是反向形状：
* 只数 `CREATE TABLE` 必须算不出视图；
* `CREATE TABLESPACE` 不能被当成表；
* 备份侧少一个视图 → `compare_counts` 必须报差异（注入）；
* 旧 manifest 没有 `views` 字段 → 不误报（兼容），但有值时必须比对。
"""
from __future__ import annotations

import importlib.util
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[4]
TOOL = REPO / "tools" / "dev" / "db_backup.py"


def _load():
    assert TOOL.is_file(), f"缺少工具: {TOOL}"
    spec = importlib.util.spec_from_file_location("dev_db_backup", TOOL)
    assert spec is not None
    assert spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules.setdefault("dev_db_backup", module)
    spec.loader.exec_module(module)
    return module


DUMP = b"""\
CREATE TABLE `players` (
  `citizenid` varchar(50) NOT NULL
);
CREATE TABLE `vehicles` (
  `plate` varchar(8) NOT NULL
);
/*!50001 CREATE VIEW `agent_economy_metrics` AS SELECT 1*/
"""


def test_parse_dump_counts_separates_tables_and_views():
    tool = _load()
    counts = tool.parse_dump_counts(DUMP)
    assert counts["tables"] == 2
    assert counts["views"] == 1


def test_tablespace_is_not_a_table():
    tool = _load()
    sql = b"CREATE TABLESPACE ts1 ADD DATAFILE 'x';\nCREATE TABLE `t1` (`a` int);\n"
    assert tool.parse_dump_counts(sql)["tables"] == 1


def test_compare_counts_equal_is_empty():
    tool = _load()
    assert tool.compare_counts({"tables": 84, "views": 5}, {"tables": 84, "views": 5}) == []


def test_compare_counts_reports_table_delta():
    tool = _load()
    problems = tool.compare_counts({"tables": 84, "views": 5}, {"tables": 83, "views": 5})
    assert problems, "少一张基表必须报差异"
    assert "84" in problems[0]
    assert "83" in problems[0]


def test_reverse_injection_dropped_view_is_caught():
    """注入：把 dump 里的 CREATE VIEW 删掉一个 —— 只比 tables 会放过，比 views 才抓得到。"""
    tool = _load()
    manifest_side = tool.parse_dump_counts(DUMP)                       # 2 表 + 1 视图
    truncated = DUMP.replace(b"/*!50001 CREATE VIEW `agent_economy_metrics` AS SELECT 1*/\n", b"")
    restored_side = tool.parse_dump_counts(truncated)                  # 2 表 + 0 视图

    problems = tool.compare_counts(manifest_side, restored_side)
    assert problems == ["views: 备份=1 恢复后=0"], problems
    # 反向控制：如果只比 tables，这条注入会静默通过 —— 说明这个键必须存在
    assert tool.compare_counts({"tables": manifest_side["tables"]},
                               {"tables": restored_side["tables"]}) == []


def test_legacy_manifest_without_views_does_not_false_alarm():
    tool = _load()
    legacy = {"tables": 84}                                            # 旧 manifest 没有 views
    assert tool.compare_counts(legacy, {"tables": 84, "views": 5}) == []
    assert tool.compare_counts(legacy, {"tables": 83, "views": 5})


def test_safe_ident_rejects_sql_metacharacters():
    tool = _load()
    with pytest.raises(SystemExit):
        tool.safe_ident("tcity; DROP DATABASE tcity", "库名")
    with pytest.raises(SystemExit):
        tool.safe_ident("tcity`x", "库名")
    assert tool.safe_ident("TCityLite_restore_probe", "库名") == "TCityLite_restore_probe"


def test_is_backup_path_blocks_traversal(tmp_path, monkeypatch):
    tool = _load()
    backups = tmp_path / "backups"
    backups.mkdir()
    monkeypatch.setattr(tool, "BACKUP_DIR", backups)
    inside = backups / "tcity-x.sql"
    inside.write_bytes(b"")
    assert tool.is_backup_path(inside)
    assert not tool.is_backup_path(tmp_path / "outside.sql")
