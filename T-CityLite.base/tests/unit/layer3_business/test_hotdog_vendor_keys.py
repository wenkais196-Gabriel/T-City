"""#490 — 热狗报价 / 购买菜单的原始按键映射（纯函数 + 反向控制）。

真机 2026-12-05：报价面板一出现，Y/N/G 全部失灵。两条按键路径互斥：
`SetNuiFocus(true,true)` 后 RegisterKeyMapping 不派发，CEF 的 keydown 又可能落在
custom-ui 的全局输入层上。修复把「vk + 面板状态 → action」抽成纯函数，由既有主循环
的 IsRawKeyDown 边沿轮询驱动，再汇入 250 ms 去重。

本文件真跑源码里的 `-- [quest-hotdog-vendor-keys]` 块（不复制实现），并做两条反向
控制：Y 的 VK 改错必须红；报价重新抢焦点也必须红。

    python -m pytest -q tests/unit/layer3_business/test_hotdog_vendor_keys.py
"""
from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
CLIENT = BASE / "resources/[custom]/custom-quest/client/quest_hotdog_vendor_client.lua"
PROBE = Path(__file__).with_name("fixtures") / "hotdog_vendor_keys_probe.lua"

#: 优先 .exe：Windows PATH 里裸名 lua5.4 会被当成 .4 文档弹「选择一个应用」。
LUA = shutil.which("lua5.4.exe") or shutil.which("lua5.4")


def run_probe(source: Path) -> subprocess.CompletedProcess[str]:
    assert LUA, "需要 lua5.4 / lua5.4.exe"
    return subprocess.run(
        [LUA, str(PROBE), str(source)],
        capture_output=True, encoding="utf-8", errors="replace",
        timeout=60, stdin=subprocess.DEVNULL,
    )


def assert_green(source: Path) -> str:
    proc = run_probe(source)
    assert proc.returncode == 0, f"{proc.stdout}\n{proc.stderr}"
    assert "SUMMARY" in proc.stdout
    assert "FAIL" not in proc.stdout
    return proc.stdout


# ---------------------------------------------------------------------------
# 正向：真实仓库必须绿
# ---------------------------------------------------------------------------


def test_vendor_key_map_detects_panel_state_matrix():
    stdout = assert_green(CLIENT)
    # 映射表本身必须真的跑了，不能是「0 个用例也算过」。
    for name in ("offer_y_accepts", "offer_n_rejects", "menu_enter_buys", "near_g_cooks"):
        assert name in stdout, f"探针没有跑到 {name}：\n{stdout}"


def test_vendor_key_poll_wiring_detects_missing_raw_path():
    stdout = assert_green(CLIENT)
    for name in (
        "raw_key_native_used",
        "poll_called_from_main_loop",
        "poll_dispatches_through_dedupe",
        "offer_does_not_acquire_focus",
        "resolve_sends_vendor_action",
    ):
        assert name in stdout, f"探针没有跑到 {name}：\n{stdout}"


# ---------------------------------------------------------------------------
# 反向：错误形状必须红
# ---------------------------------------------------------------------------


def test_reverse_wrong_y_vk_is_rejected(tmp_path: Path):
    source = CLIENT.read_text(encoding="utf-8")
    assert "local VK_Y = 0x59" in source, "变异点不唯一，先更新反向用例"
    mutated = source.replace("local VK_Y = 0x59", "local VK_Y = 0x58", 1)
    target = tmp_path / "quest_hotdog_vendor_client_wrong_y.lua"
    target.write_text(mutated, encoding="utf-8")

    proc = run_probe(target)
    assert proc.returncode != 0, (
        "把 Y 的 VK 改错后探针仍然通过 —— 映射断言没有咬住\n" + proc.stdout)
    assert "offer_y_accepts" in proc.stdout and "FAIL" in proc.stdout


def test_reverse_offer_focus_regrab_is_rejected(tmp_path: Path):
    source = CLIENT.read_text(encoding="utf-8")
    marker = "local function PushOffer()\n"
    assert marker in source, "变异点不唯一，先更新反向用例"
    mutated = source.replace(marker, marker + "    Focus.Acquire('offer')\n", 1)
    target = tmp_path / "quest_hotdog_vendor_client_focus_regrab.lua"
    target.write_text(mutated, encoding="utf-8")

    proc = run_probe(target)
    assert proc.returncode != 0, (
        "报价重新抢焦点后探针仍然通过 —— #490 的焦点修复没有咬住\n" + proc.stdout)
    assert "offer_does_not_acquire_focus" in proc.stdout and "FAIL" in proc.stdout
