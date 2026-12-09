"""OPS-01 — 夜间审计脚本的纯函数契约（报告渲染 / 尾部截取 / 解释器探测）。

为什么值得一条闸门：这个脚本是 cron 的**唯一**入口，它坏掉的表现是"每天早上什么都没收到"，
与"一切正常"长得一模一样（`--quiet` 的静默成功）。所以把它的判定与渲染钉成可测函数。

含反向校验：报告必须能表达"红"，否则红项在报告里会退化成绿。
"""

from __future__ import annotations

import datetime as dt
import importlib.util
import sys
from pathlib import Path

BASE = Path(__file__).resolve().parents[2]
REPO = BASE.parent
TOOL = REPO / "tools" / "dev" / "nightly_audit.py"


def _mod():
    spec = importlib.util.spec_from_file_location("nightly_audit", TOOL)
    assert spec and spec.loader, f"找不到夜间审计脚本：{TOOL}"
    module = importlib.util.module_from_spec(spec)
    sys.modules["nightly_audit"] = module
    spec.loader.exec_module(module)
    return module


def _result(name: str, rc: int, out: str = "", secs: float = 1.0) -> dict:
    return {"name": name, "cmd": f"pytest {name}", "rc": rc, "secs": secs, "out": out, "err": ""}


NOW = dt.datetime(2026, 12, 9, 2, 0)


def test_tail_keeps_last_non_empty_lines():
    m = _mod()
    text = "a\n\n b \n c \n"
    # 只丢空行，不改写内容（日志里的尾随空格可能是对齐信息）
    assert m.tail(text, 2) == " b \n c "
    assert m.tail("", 5) == ""


def test_report_all_green():
    m = _mod()
    md = m.render_report([_result("架构闸门", 0), _result("交付检查", 0)],
                         head="abc1234", dirty=[], now=NOW)
    assert "**全绿**" in md
    assert md.count("✅") == 2
    assert "❌" not in md


def test_render_report_detects_red_and_keeps_output():
    """反向校验：rc!=0 必须在报告里变成 ❌ 并带上尾部输出。"""
    m = _mod()
    md = m.render_report([_result("架构闸门", 0), _result("交付检查", 1, out="E   assert 1 == 2\nE   boom")],
                         head="abc1234", dirty=["a.md"], now=NOW)
    assert "**红 1 项**" in md
    assert "## ❌ 交付检查" in md
    assert "E   boom" in md
    assert "工作区改动: 1 个文件" in md


def test_resolve_python_has_pytest():
    """本机踩过的坑：Hermes 自带的 3.14 没有 pytest，脚本必须自己找到能跑测试的解释器。"""
    m = _mod()
    py = m.resolve_python()
    if not py:
        import pytest
        pytest.skip("本机没有装了 pytest 的解释器")
    import subprocess
    assert subprocess.run([py, "-c", "import pytest"], capture_output=True).returncode == 0
