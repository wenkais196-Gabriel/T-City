#!/usr/bin/env python3
"""夜间只读审计（multi-agent kit · 原型）。

用途：在没人看着的时候把"能机器判定的东西"跑一遍，早上只读 5 行结论。
原则：只读 —— 唯一写操作是本脚本自己的报告文件。

用法：
    python nightly_audit.py --repo E:/T-City            # 全套
    python nightly_audit.py --repo E:/T-City --fast     # 只跑架构闸门（约 1 分钟）

退出码：0 全绿；1 有红项；2 环境错误。
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import subprocess
import sys
from pathlib import Path

TIMEOUT = 900


def run(name: str, argv: list[str], cwd: Path) -> dict:
    started = dt.datetime.now()
    try:
        p = subprocess.run(argv, cwd=str(cwd), capture_output=True, text=True,
                           timeout=TIMEOUT, encoding="utf-8", errors="replace")
        rc, out, err = p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        rc, out, err = 124, "", f"timeout after {TIMEOUT}s"
    except FileNotFoundError as e:
        rc, out, err = 127, "", str(e)
    return {
        "name": name,
        "cmd": " ".join(argv),
        "rc": rc,
        "secs": round((dt.datetime.now() - started).total_seconds(), 1),
        "out": out,
        "err": err,
    }


def tail(text: str, n: int = 30) -> str:
    lines = [ln for ln in text.splitlines() if ln.strip()]
    return "\n".join(lines[-n:])


def render_report(results: list[dict], head: str, dirty: list[str],
                  now: dt.datetime | None = None) -> str:
    """生成 md 报告。纯函数：同样的输入永远同样的输出（除时间戳），便于单测。"""
    red = [r for r in results if r["rc"] != 0]
    md = [f"# 夜间审计 {(now or dt.datetime.now()):%Y-%m-%d %H:%M}", "",
          f"- HEAD: `{head}`",
          f"- 工作区改动: {len(dirty)} 个文件",
          f"- 结论: {'**红 ' + str(len(red)) + ' 项**' if red else '**全绿**'}", "",
          "| 步骤 | 结果 | 耗时 |", "|---|---|---|"]
    for r in results:
        md.append(f"| {r['name']} | {'✅' if r['rc'] == 0 else '❌ rc=' + str(r['rc'])} | {r['secs']}s |")
    for r in red:
        md += ["", f"## ❌ {r['name']}", "```", f"$ {r['cmd']}", tail(r["out"] or r["err"]), "```"]
    return "\n".join(md) + "\n"


def resolve_python() -> str:
    """找一个装了 pytest 的解释器：本机 Hermes 自带的 3.14 没有 pytest，
    而仓库测试需要它。按 TCITY_PYTHON → PATH → 常见安装位顺序探测。"""
    import os
    import shutil

    cands: list[str] = []
    if os.environ.get("TCITY_PYTHON"):
        cands.append(os.environ["TCITY_PYTHON"])
    for name in ("python3", "python"):
        p = shutil.which(name)
        if p:
            cands.append(p)
    cands += [
        r"C:/Users/swkgb/AppData/Local/Programs/Python/Python312/python.exe",
        r"C:/Users/swkgb/AppData/Local/Programs/Python/Python313/python.exe",
    ]
    cands.append(sys.executable)
    for c in cands:
        try:
            p = subprocess.run([c, "-c", "import pytest"], capture_output=True, timeout=30)
            if p.returncode == 0:
                return c
        except Exception:
            continue
    print("nightly_audit: 找不到装了 pytest 的 python；用 TCITY_PYTHON 指一个", file=sys.stderr)
    return ""


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", default=str(Path(__file__).resolve().parents[2]))
    ap.add_argument("--out", default=None, help="报告目录，默认 <repo>/.hermes/reports")
    ap.add_argument("--fast", action="store_true", help="只跑架构闸门")
    ap.add_argument("--quiet", action="store_true",
                    help="全绿时不输出（cron watchdog：静默成功、失败啰嗦）")
    a = ap.parse_args()

    repo = Path(a.repo).resolve()
    base = repo / "T-CityLite.base"
    if not base.is_dir():
        print(f"nightly_audit: {base} 不存在", file=sys.stderr)
        return 2
    outdir = Path(a.out) if a.out else repo / ".hermes" / "reports"
    outdir.mkdir(parents=True, exist_ok=True)

    py = resolve_python()
    if not py:
        return 2
    if not a.quiet:
        print(f"nightly_audit: python = {py}")
    steps = [
        ("架构闸门", [py, "-m", "pytest", "tests/architecture", "-q"], base),
        ("交付检查", [py, "tools/dev/release_check.py"], repo),
        ("开服就绪(CI 半区)", [py, "tools/dev/launch_check.py", "--ci", "--json"], repo),
    ]
    if a.fast:
        steps = steps[:1]

    results = [run(n, argv, cwd) for n, argv, cwd in steps]

    head = subprocess.run(["git", "log", "-1", "--format=%h %s"], cwd=str(repo),
                          capture_output=True, text=True).stdout.strip()
    dirty = subprocess.run(["git", "status", "--short"], cwd=str(repo),
                           capture_output=True, text=True).stdout.strip().splitlines()

    red = [r for r in results if r["rc"] != 0]
    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M")
    path = outdir / f"nightly-{stamp}.md"

    path.write_text(render_report(results, head, dirty), encoding="utf-8")

    if a.quiet and not red:
        return 0
    print(f"nightly_audit: {'RED ' + str(len(red)) if red else 'GREEN'} -> {path}")
    for r in results:
        print(f"  {'OK ' if r['rc'] == 0 else 'FAIL'} {r['name']} ({r['secs']}s)")
    for r in red:
        print(f"\n--- {r['name']} ---")
        print(tail(r["out"] or r["err"], 12))
    return 0 if not red else 1


if __name__ == "__main__":
    raise SystemExit(main())
