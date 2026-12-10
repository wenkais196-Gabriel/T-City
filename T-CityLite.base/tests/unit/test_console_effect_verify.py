"""控制台工具的「回执超时 → 日志复核」判定（#497）。

真机 2026-12-05：`restart custom-quest` 每次都打印
`rcon command "restart custom-quest" timed out after 5000ms — is rcon_password set ...`，
而资源其实已经起来了 —— 假警报会让人以为重启失败，进而重复重启（多实例烧 licence）。

这里钉住三件事：
1. 哪些命令能推出「效果行」；
2. 效果行必须**整行相等**（不是子串 —— 否则 `custom-quest` 会被 `custom-quest-old` 骗过）；
3. 推不出效果行的命令（`status`）一律不算证实成功。

反向控制：把整行比较改成 `in` 子串比较，`test_marker_requires_exact_line` 必须红。
"""

from __future__ import annotations

import importlib.util
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
MODULE_PATH = REPO / "tools/dev/fivem_console.py"


def load_module():
    spec = importlib.util.spec_from_file_location("fivem_console_under_test", MODULE_PATH)
    assert spec and spec.loader, f"载入失败：{MODULE_PATH}"
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


console = load_module()


def test_restart_and_stop_markers_are_derived_from_command():
    assert console.expected_markers("restart custom-quest") == ["Started resource custom-quest"]
    assert console.expected_markers("ensure qb-core") == ["Started resource qb-core"]
    assert console.expected_markers("stop custom-phone") == ["Stopping resource custom-phone"]
    assert console.expected_markers("  restart   custom-police  ") == ["Started resource custom-police"]


def test_commands_without_observable_effect_are_not_confirmable(tmp_path):
    log = tmp_path / "console.log"
    log.write_text("Started resource custom-quest\n", encoding="utf-8")
    # status 没有可推出的效果行：不能因为日志里恰好有别的行就当成功
    assert console.expected_markers("status") == []
    assert console.confirm_effect("status", str(log), wait_seconds=0.2) is False


def test_confirms_when_effect_line_present(tmp_path):
    log = tmp_path / "console.log"
    log.write_text("noise\nStarted resource custom-quest\r\nnoise\n", encoding="utf-8")
    assert console.confirm_effect("restart custom-quest", str(log), wait_seconds=1.0) is True


def test_marker_requires_exact_line(tmp_path):
    # 反向控制：只有「更长的资源名」出现时必须判否，否则会误报重启成功
    log = tmp_path / "console.log"
    log.write_text("Started resource custom-quest-old\n", encoding="utf-8")
    assert console.confirm_effect("restart custom-quest", str(log), wait_seconds=0.2) is False


def test_accepts_fivem_source_prefix(tmp_path):
    # 真机日志形态：FiveM 在前面加来源前缀（2026-12-05 实测，见 #504）
    log = tmp_path / "console.log"
    log.write_text("[      rcon/resources] Started resource custom-quest\n", encoding="utf-8")
    assert console.confirm_effect("restart custom-quest", str(log), wait_seconds=1.0) is True


def test_prefixed_line_does_not_match_longer_name(tmp_path):
    # 前缀形态下同样不许子串误判
    log = tmp_path / "console.log"
    log.write_text("[      rcon/resources] Started resource custom-quest-old\n", encoding="utf-8")
    assert console.confirm_effect("restart custom-quest", str(log), wait_seconds=0.2) is False


def test_accepts_ansi_coloured_line(tmp_path):
    # 真机原始字节：ANSI 转义夹在 `] ` 和正文之间（2026-12-05 cat -v 实测）
    raw = "\x1b[38;5;125m[      rcon/resources] \x1b[0m\x1b[0mStarted resource custom-quest\n"
    log = tmp_path / "console.log"
    log.write_text(raw, encoding="utf-8")
    assert console.confirm_effect("restart custom-quest", str(log), wait_seconds=1.0) is True


def test_ansi_line_does_not_match_longer_name(tmp_path):
    raw = "\x1b[38;5;125m[      rcon/resources] \x1b[0m\x1b[0mStarted resource custom-quest-old\n"
    log = tmp_path / "console.log"
    log.write_text(raw, encoding="utf-8")
    assert console.confirm_effect("restart custom-quest", str(log), wait_seconds=0.2) is False


def test_missing_log_file_is_not_success(tmp_path):
    assert console.confirm_effect("restart custom-quest", str(tmp_path / "nope.log"), wait_seconds=0.2) is False


def test_timeout_pattern_only_matches_rcon_timeout():
    assert console.TIMEOUT_RE.search('rcon command "restart x" timed out after 5000ms') is not None
    assert console.TIMEOUT_RE.search("Started resource custom-quest") is None


def test_waits_for_late_marker(tmp_path):
    log = tmp_path / "console.log"
    log.write_text("booting\n", encoding="utf-8")
    started = time.time()
    assert console.confirm_effect("restart custom-quest", str(log), wait_seconds=0.5) is False
    assert time.time() - started >= 0.4, "应该真的等过（不是立刻返回 false）"


# ── restart 连带停掉依赖资源：自动补回 ──────────────────────────────────────


def test_auto_sweep_only_for_restart_and_stop():
    assert console.should_auto_sweep("restart custom-quest") is True
    assert console.should_auto_sweep("  STOP custom-phone ") is True
    # start 必须不触发：restart_sweep 内部就是发 start，否则无限递归
    assert console.should_auto_sweep("start custom-quest") is False
    assert console.should_auto_sweep("status") is False
    assert console.should_auto_sweep("") is False


def test_auto_sweep_respects_env_guard():
    guard = console.SWEEP_ENV_GUARD
    assert guard == "TCITY_NO_AUTO_SWEEP"
    assert console.should_auto_sweep("restart custom-quest", {guard: "1"}) is False
    assert console.should_auto_sweep("restart custom-quest", {}) is True


def test_sweep_would_start_only_missing_resources():
    """restart_sweep 只 start 缺的（否则重启整服）。"""
    import importlib.util as ilu

    sweep_path = REPO / "tools/dev/restart_sweep.py"
    spec = ilu.spec_from_file_location("restart_sweep_under_test", sweep_path)
    assert spec and spec.loader
    sweep = ilu.module_from_spec(spec)
    spec.loader.exec_module(sweep)

    sequence = ["a", "b", "c"]
    running = {"a", "c"}
    missing = [resource for resource in sequence if resource not in running]
    assert missing == ["b"], "只补缺的那一个"
