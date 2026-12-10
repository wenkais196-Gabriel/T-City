#!/usr/bin/env python3
"""verify.py — T-City 的一条验证命令（合并前的统一裁判）。

设计：**默认跑全量离线套件**（约 8 分钟），`--fast` 只跑秒级闸门。
内层循环用每个切片的 `验收命令`（SPRINT.md），本命令是**合并/交付前**的车道。

步骤：
  1. legacy  tests/run_all.py（CFG / Lua lint / schema / 依赖 / bus 接线）
  2. pytest  tests/unit + tests/architecture（--fast 跳过）
  3. docs    tools/docs_lifecycle.py --check（frontmatter/命名/断链/索引/BOARD 新鲜度）
  4. launch  tools/dev/launch_check.py --ci（开服 P0/P1）
  5. queue   tools/dev/dor_check.py（SPRINT 队列 DoR）
  6. web     npm run check + node tests/nui/run.mjs（--web，缺 node_modules 时报 SKIP）

退出码：0 全过 / 1 有 FAIL（SKIP 不算失败）。

用法：
  python3 tools/dev/verify.py --fast     # 秒级：legacy+docs+launch+dor
  python3 tools/dev/verify.py            # 全量：再加 pytest
  python3 tools/dev/verify.py --web      # 再加前端类型与 NUI 场景
  python3 tools/dev/verify.py --only pytest --only docs
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
import unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASE = ROOT / "T-CityLite.base"
WEB = BASE / "resources" / "[custom]" / "custom-phone" / "web"
PY = sys.executable

GREEN, RED, YELLOW, DIM, RESET = "\033[32m", "\033[31m", "\033[33m", "\033[2m", "\033[0m"


def wide(s: str) -> int:
    return sum(2 if unicodedata.east_asian_width(ch) in "WF" else 1 for ch in s)


def pad(s: str, n: int) -> str:
    return s + " " * max(0, n - wide(s))


def tail(text: str, n: int = 5, width: int = 160) -> list[str]:
    lines = [ln.rstrip() for ln in text.splitlines() if ln.strip()]
    return [ln[:width] for ln in lines[-n:]]


def build_steps(args) -> list[dict]:
    steps = [
        {"name": "legacy", "cwd": BASE, "cmd": [PY, "tests/run_all.py"], "timeout": 600},
        {"name": "links", "cwd": BASE, "timeout": 300,
         "cmd": [PY, "-m", "pytest", "tests/architecture/test_docs_links.py",
                 "-q", "--tb=line", "-p", "no:cacheprovider"]},
    ]
    if not args.fast:
        steps.append({
            "name": "pytest", "cwd": BASE, "timeout": 1800,
            "cmd": [PY, "-m", "pytest", "tests/unit", "tests/architecture", "tests/agent",
                    "../tests/tools", "-q", "--tb=line", "-p", "no:cacheprovider"],
        })
    steps += [
        {"name": "docs", "cwd": ROOT, "cmd": [PY, "tools/docs_lifecycle.py", "--check"], "timeout": 300},
        {"name": "launch", "cwd": ROOT, "cmd": [PY, "tools/dev/launch_check.py", "--ci"], "timeout": 300},
        {"name": "queue", "cwd": ROOT, "cmd": [PY, "tools/dev/dor_check.py"], "timeout": 120},
    ]
    if args.web:
        steps += [
            {"name": "web:check", "cwd": WEB, "cmd": ["npm", "run", "check"], "timeout": 900,
             "skip_if": not (WEB / "node_modules").exists(),
             "skip_reason": "web/node_modules 缺失（先 `npm ci`）"},
            {"name": "web:nui", "cwd": WEB, "cmd": ["node", "tests/nui/run.mjs"], "timeout": 900,
             "skip_if": not (WEB / "node_modules").exists(),
             "skip_reason": "web/node_modules 缺失（先 `npm ci`）"},
        ]
    if args.only:
        wanted = set(args.only)
        steps = [s for s in steps if s["name"] in wanted or s["name"].split(":")[0] in wanted]
    return steps


def run_step(step: dict) -> dict:
    if step.get("skip_if"):
        return {**step, "result": "SKIP", "secs": 0.0, "out": "", "note": step.get("skip_reason", "")}
    t0 = time.time()
    try:
        p = subprocess.run(
            step["cmd"], cwd=str(step["cwd"]), capture_output=True, text=True,
            errors="replace", timeout=step["timeout"],
        )
        out = (p.stdout or "") + (p.stderr or "")
        result = "PASS" if p.returncode == 0 else "FAIL"
        note = "" if p.returncode == 0 else f"exit {p.returncode}"
    except FileNotFoundError as e:
        out, result, note = str(e), "FAIL", "命令不存在"
    except subprocess.TimeoutExpired:
        out, result, note = "", "FAIL", f"超时 >{step['timeout']}s"
    return {**step, "result": result, "secs": time.time() - t0, "out": out, "note": note}


def main() -> int:
    ap = argparse.ArgumentParser(description="T-City 合并前统一验证")
    ap.add_argument("--fast", action="store_true", help="跳过 pytest 全量（秒级）")
    ap.add_argument("--web", action="store_true", help="加上前端类型检查与 NUI 场景")
    ap.add_argument("--only", action="append", help="只跑指定步骤（可重复）")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--tail", type=int, default=5, help="失败时展示的最后几行")
    args = ap.parse_args()

    steps = build_steps(args)
    if not steps:
        print("没有匹配的步骤", file=sys.stderr)
        return 2

    results = []
    print(f"verify · {ROOT}  ({'fast' if args.fast else 'full'}{' + web' if args.web else ''})\n")
    for s in steps:
        r = run_step(s)
        results.append(r)
        color = {"PASS": GREEN, "FAIL": RED, "SKIP": YELLOW}[r["result"]]
        print(f"  {pad(r['name'], 12)} {color}{r['result']}{RESET}  "
              f"{r['secs']:6.1f}s  {DIM}{r['note']}{RESET}")
        if r["result"] == "FAIL":
            for ln in tail(r["out"], args.tail):
                print(f"      {DIM}{ln}{RESET}")

    failed = [r for r in results if r["result"] == "FAIL"]
    skipped = [r for r in results if r["result"] == "SKIP"]
    print(f"\n  {len(results)} 步 · {len(results) - len(failed) - len(skipped)} 通过 · "
          f"{len(failed)} 失败 · {len(skipped)} 跳过")
    if failed:
        print(f"  {RED}FAIL{RESET}：{', '.join(r['name'] for r in failed)}")
    else:
        print(f"  {GREEN}PASS{RESET}")

    if args.json:
        print(json.dumps([{k: v for k, v in r.items() if k != "out"} for r in results],
                         ensure_ascii=False, indent=2))
    return 0 if not failed else 1


if __name__ == "__main__":
    raise SystemExit(main())
