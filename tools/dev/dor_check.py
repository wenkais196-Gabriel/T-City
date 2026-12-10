#!/usr/bin/env python3
"""dor_check.py — 校验 docs/plan/SPRINT.md 的 Definition of Ready。

判据（缺一即红）：
  1. 表头必须是 10 列：ID/状态/目标/平面/允许写路径/验收命令/证据形态/回滚/依赖/来源
  2. 每个 ID 形如 S1-01 且唯一
  3. 七字段非空（依赖允许写 "-"；blocked 行必须有依赖）
  4. 状态 ∈ {todo, in-progress, blocked, done}
  5. in-progress 数 ≤ --wip（默认 2）
  6. done 行必须有证据形态

用法：
  python3 tools/dev/dor_check.py                 # 读 docs/plan/SPRINT.md
  python3 tools/dev/dor_check.py --stdin < f.md  # 从 stdin 读（用于注入自检，不碰磁盘路径）
  python3 tools/dev/dor_check.py --json
退出码：0 通过 / 1 有错 / 2 结构读不到
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_FILE = ROOT / "docs" / "plan" / "SPRINT.md"

CANON = ["ID", "状态", "目标", "平面", "允许写路径", "验收命令", "证据形态", "回滚", "依赖", "来源"]
REQUIRED = ["目标", "平面", "允许写路径", "验收命令", "证据形态", "回滚"]
STATES = {"todo", "in-progress", "blocked", "done"}
ID_RE = re.compile(r"^S\d+-\d+$")


def split_cells(line: str) -> list[str]:
    return [c.strip() for c in line.strip().strip("|").split("|")]


def is_separator(cells: list[str]) -> bool:
    return bool(cells) and all(set(c) <= set("-: ") for c in cells)


def queue_start(lines: list[str]) -> int | None:
    for i, line in enumerate(lines):
        if line.strip().lower().startswith("## 队列"):
            return i + 1
    return None


def read_rows(lines: list[str], start: int) -> tuple[list[dict], list[str]]:
    """读 `## 队列` 下的表格。返回 (rows, header_errors)。"""
    rows: list[dict] = []
    header: list[str] | None = None
    errors: list[str] = []
    for i in range(start, len(lines)):
        raw = lines[i]
        text = raw.strip()
        if not text.startswith("|"):
            if header is not None and rows:
                break
            continue
        cells = split_cells(raw)
        if is_separator(cells):
            continue
        if header is None:
            header = cells
            if header != CANON:
                errors.append(f"第 {i + 1} 行：表头不是 10 列规范。期望 {CANON}，实际 {header}")
            continue
        if len(cells) != len(header):
            errors.append(f"第 {i + 1} 行：列数 {len(cells)} ≠ 表头 {len(header)}（单元格里不要写 `|`）")
            continue
        row = dict(zip(header, cells))
        row["_line"] = i + 1
        rows.append(row)
    if header is None:
        errors.append("`## 队列` 下找不到表头（以 `| ID |` 开头的行）")
    return rows, errors


def check_row(row: dict, seen: set[str]) -> list[str]:
    errors: list[str] = []
    line_no = row["_line"]
    rid = row.get("ID", "")
    if not ID_RE.fullmatch(rid or ""):
        errors.append(f"第 {line_no} 行：ID=`{rid}` 不是 S<数字>-<数字> 形状")
    elif rid in seen:
        errors.append(f"第 {line_no} 行：ID `{rid}` 重复")
    else:
        seen.add(rid)

    state = (row.get("状态") or "").strip()
    if state not in STATES:
        errors.append(f"第 {line_no} 行：状态=`{state}` 不在 {sorted(STATES)}")

    for field in REQUIRED:
        if (row.get(field) or "").strip() in ("", "-"):
            errors.append(f"第 {line_no} 行（{rid}）：`{field}` 为空")

    if state == "blocked" and (row.get("依赖") or "").strip() in ("", "-"):
        errors.append(f"第 {line_no} 行（{rid}）：blocked 必须在 `依赖` 写出被什么卡住")
    return errors


def check_rows(rows: list[dict], wip_limit: int) -> tuple[list[str], dict]:
    errors: list[str] = []
    stats = dict.fromkeys(STATES, 0)
    seen: set[str] = set()
    for row in rows:
        errors += check_row(row, seen)
        state = (row.get("状态") or "").strip()
        if state in STATES:
            stats[state] += 1
    if stats["in-progress"] > wip_limit:
        errors.append(f"in-progress={stats['in-progress']} > WIP 上限 {wip_limit}：先关一个再开新的")
    return errors, stats


def load_text(use_stdin: bool) -> str:
    if use_stdin:
        return sys.stdin.read()
    return DEFAULT_FILE.read_text(encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description="校验 SPRINT 队列的 Definition of Ready")
    ap.add_argument("--stdin", action="store_true", help="从标准输入读表格（注入自检用）")
    ap.add_argument("--wip", type=int, default=2)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    try:
        text = load_text(args.stdin)
    except OSError as e:
        print(f"[dor] 读不到 {DEFAULT_FILE}：{e}", file=sys.stderr)
        return 2

    start = queue_start(text.splitlines())
    if start is None:
        print("[dor] 找不到 `## 队列` 小节", file=sys.stderr)
        return 2
    rows, errors = read_rows(text.splitlines(), start)
    more, stats = check_rows(rows, args.wip)
    errors += more

    if args.json:
        print(json.dumps({
            "source": "stdin" if args.stdin else "docs/plan/SPRINT.md",
            "rows": len(rows), "stats": stats, "wip_limit": args.wip,
            "errors": errors, "pass": not errors,
        }, ensure_ascii=False, indent=2))
    else:
        print(f"DoR check · {'stdin' if args.stdin else 'docs/plan/SPRINT.md'}")
        print(f"  rows: {len(rows)}  "
              f"(todo {stats['todo']} · in-progress {stats['in-progress']} · "
              f"blocked {stats['blocked']} · done {stats['done']})  "
              f"WIP {stats['in-progress']}/{args.wip}")
        print(f"  {'PASS' if not errors else f'{len(errors)} 个问题'}")
        for e in errors:
            print(f"   - {e}")
    return 0 if not errors else 1


if __name__ == "__main__":
    raise SystemExit(main())
