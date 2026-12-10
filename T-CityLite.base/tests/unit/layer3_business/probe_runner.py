"""三个热狗探针共享的启动器：跑 fixtures/*.lua 并解析一行 JSON。

探针的公共骨架在 `fixtures/probe_lib.lua`；Python 侧原本每个测试文件各抄一份
`run_probe` + 文本行解析，现已收在这里（SonarCloud 新代码重复率闸门）。
断言语义不变：`assert_green` 对应原来的“全绿”，`assert_failed` 对应反向控制。
"""
from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

#: 优先 .exe：Windows PATH 里裸名 lua5.4 会被当成 .4 文档弹「选择一个应用」。
LUA = shutil.which("lua5.4.exe") or shutil.which("lua5.4")


def run_probe(probe: Path, source: Path) -> subprocess.CompletedProcess[str]:
    assert LUA, "需要 lua5.4 / lua5.4.exe"
    return subprocess.run(
        [LUA, str(probe), str(source)],
        capture_output=True, encoding="utf-8", errors="replace",
        timeout=60, stdin=subprocess.DEVNULL,
    )


def payload(proc: subprocess.CompletedProcess[str]) -> dict:
    """探针 stdout 是一行 JSON；解析失败时把 stdout/stderr 一起抛出来。"""
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise AssertionError(f"探针没有输出 JSON：\n{proc.stdout}\n{proc.stderr}") from exc


def result_of(data: dict, name: str) -> dict | None:
    return next((row for row in data.get("results", []) if row.get("name") == name), None)


def assert_green(proc: subprocess.CompletedProcess[str], data: dict) -> None:
    assert proc.returncode == 0, f"{proc.stdout}\n{proc.stderr}"
    assert data.get("ok") is True and data.get("failed") == 0, data


def assert_failed(proc: subprocess.CompletedProcess[str], data: dict, name: str) -> dict:
    """反向控制：探针必须退出非 0，且指定用例必须 ok=false。"""
    assert proc.returncode != 0, f"探针仍然通过：\n{proc.stdout}"
    row = result_of(data, name)
    assert row is not None and row.get("ok") is False, f"{name} 没有红：\n{proc.stdout}"
    return row
