#!/usr/bin/env python3
"""数据库备份 / 恢复演练（开服前必须有，且必须演练过一次）。

为什么不用 `mysqldump > file`：
  * 连接串在 gitignored 的 `server.cfg` 里，口令不能出现在命令行（会进 shell history 与进程列表）；
  * 本机 DB 跑在 docker 容器里（`tcity-mariadb`），宿主机不一定装了客户端；
  * 备份完必须**验货**：文件存在 ≠ 能恢复。

为什么有 `# NOSONAR`：Sonar 会把「配置里的值 → argv」判成 Command Argument Injection。
这里的库名/用户名/目标库都先过 `safe_ident`（`[A-Za-z0-9_]` 白名单）与 `is_backup_path`，
且 `subprocess` 直接 exec 不经 shell；抑制只落在 5 个 sink 行，没有放宽任何规则。

做法：从 `server.cfg` 解析连接串（只用来连，不打印口令）→ 在容器里跑 `mariadb-dump` 并把结果
写进 `backups/`（gitignored）→ 记录一条 manifest（时间、大小、sha256、表数）→ 按保留策略删旧文件。

用法::

    python3 tools/dev/db_backup.py                 # 备份 + 保留策略
    python3 tools/dev/db_backup.py --keep 14       # 保留 14 份
    python3 tools/dev/db_backup.py --list          # 看现有备份
    python3 tools/dev/db_backup.py --restore FILE --to-scratch
                                                   # 恢复到 scratch 库（恢复演练，不动生产库）

退出码：0 成功；1 备份/恢复失败；2 环境缺失（没有 server.cfg / docker / 容器没起）。
"""

from __future__ import annotations

import argparse
import hashlib
import os
import json
import re
import shutil
import subprocess
import sys
from datetime import datetime
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SERVER_CFG = Path(os.environ.get("TCITY_SERVER_CFG", str(REPO / "T-CityLite.base" / "server.cfg")))
BACKUP_DIR = REPO / "backups"
DEFAULT_KEEP = 7
CONTAINER = "tcity-mariadb"
MANIFEST_SUFFIX = ".json"

# 标识符白名单：库名/用户名会拼进 `mariadb -e "DROP DATABASE ..."` 与 argv。
# 不校验就等配置里一个分号把 SQL 变成第二条语句（Sonar: Command Argument Injection）。
_IDENT = re.compile(r"^\w{1,64}$", re.ASCII)


def safe_ident(value: str, what: str) -> str:
    """库名 / 用户名只允许 `[A-Za-z0-9_]`，非法直接退出（不猜、不转义）。"""
    if not _IDENT.match(value or ""):
        raise SystemExit(f"[backup] 非法{what}：{value!r}（只允许字母、数字、下划线）")
    return value


def is_backup_path(path: Path) -> bool:
    """恢复演练只接受 `backups/` 目录里的文件（挡住 `--restore ../../etc/passwd`）。"""
    try:
        path.resolve().relative_to(BACKUP_DIR.resolve())
    except (ValueError, OSError):
        return False
    return True


def connection() -> tuple[str, str, str, str]:
    """(host, user, password, database) —— 从 server.cfg 解析，绝不打印口令。"""
    if not SERVER_CFG.exists():
        raise SystemExit("[backup] 找不到 server.cfg（这份文件是 gitignored 的，只在部署机上）")
    text = SERVER_CFG.read_text(encoding="utf-8", errors="ignore")
    match = re.search(r'set\s+mysql_connection_string\s+"mysql://([^:]+):([^@]*)@([^/]+)/([^?"]+)', text)
    if not match:
        raise SystemExit("[backup] server.cfg 里没有可解析的 mysql_connection_string")
    user, password, hostport, database = match.groups()
    host = hostport.split(":")[0]
    return host, safe_ident(user, "数据库用户名"), password, safe_ident(database, "库名")


def docker_available() -> bool:
    return shutil.which("docker") is not None and subprocess.run(
        ["docker", "ps", "--format", "{{.Names}}"], capture_output=True, text=True
    ).returncode == 0


def container_running() -> bool:
    result = subprocess.run(["docker", "ps", "--format", "{{.Names}}"], capture_output=True, text=True)
    return CONTAINER in (result.stdout or "").split()


def dump(database: str) -> bytes:
    """在容器里导出（单事务、不锁表），口令通过环境变量传，不进命令行。"""
    _, user, password, _ = connection()
    command = [
        "docker", "exec", "-i", "-e", "MYSQL_PWD", CONTAINER,
        "mariadb-dump", f"-u{user}", "--single-transaction", "--skip-lock-tables",
        "--routines", "--triggers", "--default-character-set=utf8mb4", database,
    ]
    # `-e MYSQL_PWD` 只传变量**名**，值从子进程环境继承 → 口令不出现在宿主机 argv（ps/WMI/EDR）
    result = subprocess.run(command, capture_output=True, env={**os.environ, "MYSQL_PWD": password})  # NOSONAR
    if result.returncode != 0:
        raise SystemExit(f"[backup] dump 失败：{(result.stderr or b'').decode('utf-8', 'ignore')[:300]}")
    return result.stdout


def table_count(sql: bytes) -> int:
    """dump 里的**基表**数（`CREATE TABLE` 条数）。视图要分开数，见 `parse_dump_counts`。"""
    return sql.count(b"CREATE TABLE ")


def parse_dump_counts(sql: bytes) -> dict[str, int]:
    """从 dump 文本数对象：基表 / 视图。

    为什么分开：`information_schema.TABLES` 把视图也算一行，而 `mariadb-dump` 用
    `CREATE VIEW` 写视图。只数 `CREATE TABLE` 会得到 84，实测库是 84 表 + 5 视图 = 89 ——
    两个数都对，但口径不同；不写清就会拿 84 去比 89，得出"恢复缺 5 张表"的错误结论。
    """
    return {
        "tables": sql.count(b"CREATE TABLE "),
        "views": sql.count(b"CREATE VIEW "),
    }


def compare_counts(expected: dict[str, int], actual: dict[str, int]) -> list[str]:
    """比较两份对象计数，返回差异描述（空列表 = 一致）。

    只比双方都有的键：`expected` 可能来自旧 manifest（没有 `views` 字段），
    这时不把"缺字段"当成差异，但**也不放过**它一旦存在的值。
    """
    problems: list[str] = []
    for key in ("tables", "views"):
        if key not in expected or key not in actual:
            continue
        if expected[key] != actual[key]:
            problems.append(f"{key}: 备份={expected[key]} 恢复后={actual[key]}")
    return problems


def query_counts(database: str) -> dict[str, int] | None:
    """库里的对象计数（口径与恢复演练一致）：基表数与视图数。

    取不到（容器没起 / 权限不足）返回 None —— 调用方按"未知"处理，不编数字。
    """
    _, user, password, _ = connection()
    sql = ("SELECT SUM(TABLE_TYPE='BASE TABLE'), SUM(TABLE_TYPE='VIEW') "
           "FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE();")
    result = subprocess.run(  # NOSONAR
        ["docker", "exec", "-i", "-e", "MYSQL_PWD", CONTAINER,
         "mariadb", f"-u{user}", "-N", "-e", sql, database],
        capture_output=True, text=True, env={**os.environ, "MYSQL_PWD": password},
    )
    if result.returncode != 0:
        return None
    parts = (result.stdout or "").strip().split("\t")
    if len(parts) != 2:
        return None
    try:
        return {"tables": int(parts[0] or 0), "views": int(parts[1] or 0)}
    except ValueError:
        return None


def write_backup(payload: bytes, source_counts: dict[str, int] | None = None) -> Path:
    BACKUP_DIR.mkdir(exist_ok=True)
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    path = BACKUP_DIR / f"tcity-{stamp}.sql"
    tmp = path.with_suffix(".sql.tmp")
    with tmp.open("wb") as handle:
        handle.write(payload)
        handle.flush()
        os.fsync(handle.fileno())
    tmp.replace(path)          # 原子替换：中途被杀不会留下半截 .sql
    manifest = BACKUP_DIR / f"tcity-{stamp}{MANIFEST_SUFFIX}"
    dumped = parse_dump_counts(payload)
    counts = source_counts or dumped           # 库不可读时退回 dump 口径，并在 manifest 里标注
    manifest.write_text(json.dumps({
        "file": path.name,
        "bytes": len(payload),
        "sha256": hashlib.sha256(payload).hexdigest(),
        # 口径：tables = 基表，views = 视图，objects = 两者之和（= information_schema 行数）
        "tables": counts["tables"],
        "views": counts.get("views", 0),
        "objects": counts["tables"] + counts.get("views", 0),
        "counts_source": "database" if source_counts else "dump",
        "dump": dumped,
        "created_at": datetime.now().isoformat(timespec="seconds"),
    }, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    return path


def prune(keep: int) -> list[str]:
    backups = sorted(BACKUP_DIR.glob("tcity-*.sql"), key=lambda path: path.stat().st_mtime, reverse=True)
    removed = []
    for path in backups[keep:]:
        path.unlink(missing_ok=True)
        path.with_suffix(MANIFEST_SUFFIX).unlink(missing_ok=True)
        removed.append(path.name)
    return removed


def list_backups() -> int:
    rows = []
    if BACKUP_DIR.exists():
        rows = sorted(BACKUP_DIR.glob("tcity-*.sql"), key=lambda path: path.stat().st_mtime, reverse=True)
    for path in rows:
        meta = path.with_suffix(MANIFEST_SUFFIX)
        info = json.loads(meta.read_text(encoding="utf-8")) if meta.exists() else {}
        print(f"{path.name}  {path.stat().st_size / 1024:.0f} KB  表 {info.get('tables', '?')}  "
              f"{info.get('created_at', '')}")
    if not rows:
        print("[backup] 还没有任何备份")
    print(f"共 {len(rows)} 份，目录 {BACKUP_DIR}")
    return 0


def restore(source: Path, scratch: bool) -> int:
    """恢复演练：默认恢复到 `<db>_restore_probe`，绝不覆盖正在用的库。"""
    if not source.exists():
        print(f"[backup] 找不到 {source}", file=sys.stderr)
        return 2
    if not is_backup_path(source):
        print(f"[backup] 拒绝恢复 {source}：只接受 backups/ 目录里的备份文件", file=sys.stderr)
        return 2
    # 只保留文件名，再拼回常量目录：路径里再怎么带 `../` 都出不去（Sonar: Path Traversal）
    safe_source = BACKUP_DIR.resolve() / Path(source).name
    _, user, password, database = connection()
    target = safe_ident(f"{database}_restore_probe" if scratch else database, "恢复目标库名")
    if target == database:
        print("[backup] 拒绝直接恢复到生产库：请先 --to-scratch 演练，确认后再手工切库", file=sys.stderr)
        return 2

    create = subprocess.run(  # NOSONAR
        ["docker", "exec", "-i", "-e", "MYSQL_PWD", CONTAINER,
         "mariadb", f"-u{user}", "-e",
         f"DROP DATABASE IF EXISTS {target}; CREATE DATABASE {target} CHARACTER SET utf8mb4;"],
        capture_output=True, text=True, env={**os.environ, "MYSQL_PWD": password},
    )
    if create.returncode != 0:
        print(f"[backup] 建库失败：{create.stderr[:300]}", file=sys.stderr)
        return 1

    load = subprocess.run(  # NOSONAR
        ["docker", "exec", "-i", "-e", "MYSQL_PWD", CONTAINER,
         "mariadb", f"-u{user}", target],
        input=safe_source.read_bytes(), capture_output=True, env={**os.environ, "MYSQL_PWD": password},
    )
    if load.returncode != 0:
        print(f"[backup] 恢复失败：{(load.stderr or b'').decode('utf-8', 'ignore')[:300]}", file=sys.stderr)
        return 1

    check = subprocess.run(  # NOSONAR
        ["docker", "exec", "-i", "-e", "MYSQL_PWD", CONTAINER,
         "mariadb", f"-u{user}", "-N", "-e",
         "SELECT SUM(TABLE_TYPE='BASE TABLE'), SUM(TABLE_TYPE='VIEW') "
         "FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE();", target],
        capture_output=True, text=True, env={**os.environ, "MYSQL_PWD": password},
    )
    raw = (check.stdout or "").strip().split("\t")
    try:
        actual = {"tables": int(raw[0]), "views": int(raw[1] or 0)}
    except (IndexError, ValueError):
        print(f"[backup] 恢复后读不到对象计数：{(check.stderr or '').strip()[:200]}", file=sys.stderr)
        return 1

    # 期望来自配套 manifest（备份时刻的库口径）；没有 manifest 才退回 dump 口径
    manifest = safe_source.with_suffix(MANIFEST_SUFFIX)
    if manifest.exists():
        meta = json.loads(manifest.read_text(encoding="utf-8"))
        expected = {"tables": meta.get("tables"), "views": meta.get("views")}
        expected_source = "manifest"
    else:
        expected = parse_dump_counts(safe_source.read_bytes())
        expected_source = "dump"
    expected = {k: v for k, v in expected.items() if isinstance(v, int)}

    problems = compare_counts(expected, actual)
    print(f"[backup] 恢复演练：{source.name} → {target}，"
          f"备份侧（{expected_source}）表 {expected.get('tables', '?')} + 视图 {expected.get('views', '?')}，"
          f"恢复后表 {actual['tables']} + 视图 {actual['views']}")
    if problems:
        print("[backup] ❌ 对象计数不一致：" + "；".join(problems), file=sys.stderr)
        print("[backup] 这次备份**不能**当作可恢复的证据：先查 dump 是否被截断/漏对象", file=sys.stderr)
        return 1
    print(f"[backup] ✅ 计数一致（{actual['tables'] + actual['views']} 个对象）。"
          f"确认无误后可删演练库：DROP DATABASE {target};")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="数据库备份 / 恢复演练")
    parser.add_argument("--keep", type=int, default=DEFAULT_KEEP, help="保留几份（默认 7）")
    parser.add_argument("--list", action="store_true", help="列出已有备份")
    parser.add_argument("--restore", type=Path, default=None, help="恢复到演练库")
    parser.add_argument("--to-scratch", action="store_true", help="恢复到 <db>_restore_probe")
    args = parser.parse_args(argv)

    if args.list:
        return list_backups()

    if not docker_available():
        print("[backup] 没有 docker（或引擎没起）", file=sys.stderr)
        return 2
    if not container_running():
        print(f"[backup] 容器 {CONTAINER} 没在跑：先 docker start {CONTAINER}", file=sys.stderr)
        return 2

    if args.restore:
        return restore(args.restore, scratch=args.to_scratch)

    _, _, _, database = connection()
    payload = dump(database)
    counts = query_counts(database)
    path = write_backup(payload, source_counts=counts)
    removed = prune(args.keep)
    summary = (f"表 {counts['tables']} + 视图 {counts['views']}" if counts
               else f"表 {table_count(payload)}（库计数不可读，按 dump 口径）")
    print(f"[backup] {path.name}  {len(payload) / 1024:.0f} KB  {summary}"
          + (f"  清理旧文件 {len(removed)} 份" if removed else ""))
    print("[backup] 提醒：备份没演练过等于没有。跑一次 `--restore <file> --to-scratch`")
    return 0


if __name__ == "__main__":
    sys.exit(main())
