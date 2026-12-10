#!/usr/bin/env python3
"""dor_check.py — 校验 docs/plan/SPRINT.md 的 Definition of Ready。

判据（缺一即红）：
  1. 表头必须是 10 列：ID/状态/目标/平面/允许写路径/验收命令/证据形态/回滚/依赖/来源
  2. 每个 ID 形如 S1-01 且唯一
  3. 七字段非空（依赖允许写 "-"，blocked 行必须有依赖）
  4. 状态 ∈ {todo, in-progress, blocked, done}
  5. in-progress 数 ≤ --wip（默认 2）
  6. done 行必须有证据形态

用法：
  python3 tools/dev/dor_check.py                 # 默认文件 docs/plan/SPRINT.md
  python3 tools/dev/dor_check.py --file <path>   # 指定文件
  python3 tools/dev/dor_check.py --json          # 机器可读
退出码：0 通过 / 1 有错 / 2 文件或结构读不到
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


def cells(line: str) -> list[str]:
    return [c.strip() for c in line.strip().strip("|").split("|")]


def parse_queue(text: str) -> tuple[list[dict], list[str]]:
    """返回 (rows, errors)。rows: {line, ID, 状态, ...}"""
    errors: list[str] = []
    lines = text.splitlines()
    start = None
    for i, line in enumerate(lines):
        if line.strip().lower().startswith("## 队列"):
            start = i + 1
            break
    if start is None:
        return [], ["找不到 `## 队列` 小节"]

    rows: list[dict] = []
    header: list[str] | None = None
    for i in range(start, len(lines)):
        raw = lines[i]
        s = raw.strip()
        if not s.startswith("|"):
            if header is not None and rows:
                break
            continue
        cs = cells(raw)
        if all(set(c) <= set("-: ") for c in cs):  # 分隔行
            continue
        if header is None:
            header = cs
            if header != CANON:
                errors.append(f"第 {i + 1} 行：表头不是 10 列规范。期望 {CANON}，实际 {header}")
            continue
        row = dict(zip(header, cs))
        row["_line"] = i + 1
        if len(cs) != len(header):
            errors.append(f"第 {i + 1} 行：列数 {len(cs)} ≠ 表头 {len(header)}（单元格里不要写 `|`）")
            continue
        rows.append(row)

    if header is None:
        errors.append("`## 队列` 下找不到表头（以 `| ID |` 开头的行）")
    return rows, errors


def check(rows: list[dict], wip_limit: int) -> tuple[list[str], dict]:
    errors: list[str] = []
    seen: set[str] = set()
    stats = {s: 0 for s in STATES}
    for r in rows:
        ln = r["_line"]
        rid = r.get("ID", "")
        if not ID_RE.fullmatch(rid or ""):
            errors.append(f"第 {ln} 行：ID=`{rid}` 不是 S<数字>-<数字> 形状")
        elif rid in seen:
            errors.append(f"第 {ln} 行：ID `{rid}` 重复")
        else:
            seen.add(rid)

        state = (r.get("状态") or "").strip()
        if state not in STATES:
            errors.append(f"第 {ln} 行：状态=`{state}` 不在 {sorted(STATES)}")
        else:
            stats[state] += 1

        for field in REQUIRED:
            v = (r.get(field) or "").strip()
            if v in ("", "-"):
                errors.append(f"第 {ln} 行（{rid}）：`{field}` 为空")

        dep = (r.get("依赖") or "").strip()
        if state == "blocked" and dep in ("", "-"):
            errors.append(f"第 {ln} 行（{rid}）：blocked 必须在 `依赖` 写出被什么卡住")
        if state == "done":
            ev = (r.get("证据形态") or "").strip()
            if ev in ("", "-"):
                errors.append(f"第 {ln} 行（{rid}）：done 必须有证据形态")

    if stats["in-progress"] > wip_limit:
        errors.append(f"in-progress={stats['in-progress']} > WIP 上限 {wip_limit}：先关一个再开新的")
    return errors, stats


def main() -> int:
    ap = argparse.ArgumentParser(description="校验 SPRINT 队列的 Definition of Ready")
    ap.add_argument("--file", default=str(DEFAULT_FILE))
    ap.add_argument("--wip", type=int, default=2)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    path = Path(args.file)
    if not path.is_absolute():
        path = (ROOT / path).resolve()
    if not path.exists():
        print(f"[dor] 文件不存在：{path}", file=sys.stderr)
        return 2
    text = path.read_text(encoding="utf-8")
    rows, errors = parse_queue(text)
    more, stats = check(rows, args.wip) if rows else ([], {s: 0 for s in STATES})
    errors += more

    rel = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
    if args.json:
        print(json.dumps({
            "file": str(rel), "rows": len(rows), "stats": stats,
            "wip_limit": args.wip, "errors": errors, "pass": not errors,
        }, ensure_ascii=False, indent=2))
    else:
        print(f"DoR check · {rel}")
        print(f"  rows: {len(rows)}  "
              f"(todo {stats['todo']} · in-progress {stats['in-progress']} · "
              f"blocked {stats['blocked']} · done {stats['done']})  "
              f"WIP {stats['in-progress']}/{args.wip}")
        if errors:
            print(f"  ❌ {len(errors)} 个问题：")
            for e in errors:
                print(f"   - {e}")
        else:
            print("  ✅ PASS")
    return 0 if not errors else 1


if __name__ == "__main__":
    raise SystemExit(main())
