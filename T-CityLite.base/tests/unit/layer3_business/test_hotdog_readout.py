# -*- coding: utf-8 -*-
"""#510 — 热狗状态板读数不实：租金语义 + 顾客提示优先级。

真机两张截图相隔约 10 分钟：

* 「租金」从 `10:36` 走到 `00:00`，但没人知道 0 代表到期还是没数据；
* 顾客已经站在摊前，状态条还在报「顾客正在走来（约 15 米）」。

修复把两条读数抽成纯函数（源码里的 `-- [quest-hotdog-readout]` 标记块），
由 `PushStatus` 真实调用；本文件用 Lua 探针真跑源码，不复制实现。

覆盖：
  * FormatRentRemaining：正数 → mm:ss；0 / 负数 → 已到期；不足 1 s 不提前归零；
  * CustomerHint：有报价 → 顾客在等您；在途 → 距离；无顾客 / >60 s / ped 被删 → 清空；
  * 接线：PushStatus 真的用了这两个函数并把 remainingText 送进 NUI。

反向控制：把「有报价」分支删掉，探针必须红 —— 否则“到店优先”只是一句注释。

    python -m pytest -q tests/unit/layer3_business/test_hotdog_readout.py
"""
from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
CLIENT = BASE / "resources/[custom]/custom-quest/client/quest_hotdog_vendor_client.lua"
PROBE = Path(__file__).with_name("fixtures") / "hotdog_readout_probe.lua"

#: 优先 .exe：Windows PATH 里裸名 lua5.4 会被当成 .4 文档弹「选择一个应用」。
LUA = shutil.which("lua5.4.exe") or shutil.which("lua5.4")


def run_probe(source: Path) -> subprocess.CompletedProcess[str]:
    assert LUA, "需要 lua5.4 / lua5.4.exe"
    return subprocess.run(
        [LUA, str(PROBE), str(source)],
        capture_output=True, encoding="utf-8", errors="replace",
        timeout=60, stdin=subprocess.DEVNULL,
    )


def assert_case(name: str) -> str:
    """真实仓库必须全绿，且指定用例真的跑到了。"""
    proc = run_probe(CLIENT)
    assert proc.returncode == 0, f"{proc.stdout}\n{proc.stderr}"
    assert "SUMMARY" in proc.stdout
    line = next((row for row in proc.stdout.splitlines()
                 if row.startswith(name + " ")), None)
    assert line is not None, f"探针没有跑到 {name}：\n{proc.stdout}"
    assert " OK " in line, line
    return line


# ---------------------------------------------------------------------------
# 正向：租金三条 + 顾客提示三条（另加过期 / ped 被删）
# ---------------------------------------------------------------------------


def test_rent_remaining_is_mm_ss_never_negative():
    assert_case("rent_positive_mm_ss")
    assert_case("rent_zero_is_expired")
    assert_case("rent_negative_is_expired")
    assert_case("rent_subsecond_never_zero")


def test_customer_hint_prioritizes_arrived_offer():
    assert_case("hint_offer_wins")
    assert_case("hint_inbound_distance")
    assert_case("hint_no_customer_is_empty")
    assert_case("hint_distance_expires_after_60s")
    assert_case("hint_deleted_ped_is_empty")


def test_readout_helpers_are_wired_into_push_status():
    for name in (
        "push_status_uses_format_rent",
        "push_status_sends_remaining_text",
        "push_status_uses_customer_hint",
        "push_status_hint_falls_back_after_nil",
        "old_inbound_hint_removed",
    ):
        assert_case(name)


# ---------------------------------------------------------------------------
# 反向：删掉「有报价」分支必须红
# ---------------------------------------------------------------------------


def test_reverse_removing_offer_branch_is_rejected(tmp_path: Path):
    """删掉 CustomerHint 的 hasOffer 分支，探针必须红。

    没有这一条，顾客到店后状态条会继续报走位距离 —— 正是真机截图里的形状。
    """
    source = CLIENT.read_text(encoding="utf-8")
    branch = "    if state.hasOffer == true then return '顾客在等您' end\n"
    assert source.count(branch) == 1, "变异点不唯一，先更新反向用例"
    target = tmp_path / "quest_hotdog_vendor_client_no_offer_priority.lua"
    target.write_text(source.replace(branch, "", 1), encoding="utf-8")

    proc = run_probe(target)
    assert proc.returncode != 0, (
        "删掉「有报价」分支后探针仍然通过 —— 到店优先没有咬住\n" + proc.stdout)
    assert "hint_offer_wins" in proc.stdout and "FAIL" in proc.stdout
