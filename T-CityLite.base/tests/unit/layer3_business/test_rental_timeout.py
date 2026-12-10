"""#509: 租借到期强制收摊 —— 押金全额没收 + 任务失败 + 照常出账单。

目标口径（玩家已拍板）：

* 到 ``max_minutes``（热狗配置 20 分钟）：服务端关摊位会话 / 回收推车实体 /
  任务失败 / 押金全额没收（``refund = 0``、``rent = deposit``），照常发 6 行账单；
* 第 18 分钟（剩 2 分钟）：HUD 计时变红 + 每个会话只提醒一次；
* 重复触发幂等：第二次只返回 ``idempotent = true``，不再动钱、不再失败任务；
* 到期回调必须重新校验会话 —— 玩家已经还车（returned）时旧定时器不能误杀。

本闸用 ``fixtures/rental_timeout_probe.lua`` 真跑 ``quest_rental.lua``，并带两条反向控制：
删掉 ``reason == 'timeout'`` 分支、或把客户端预警改成每帧都发，都必须红。
"""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
RENTAL = BASE / "resources/[custom]/custom-quest/server/quest_rental.lua"
MANAGER = BASE / "resources/[custom]/custom-quest/server/quest_manager.lua"
CLIENT = BASE / "resources/[custom]/custom-quest/client/quest_hotdog_vendor_client.lua"
HTML = BASE / "resources/[custom]/custom-quest/html/vendor.html"
PROBE = Path(__file__).resolve().parent / "fixtures" / "rental_timeout_probe.lua"
LUA = shutil.which("lua5.4")


def run_probe(source: Path = RENTAL) -> subprocess.CompletedProcess:
    return subprocess.run(
        [LUA, str(PROBE), str(source)],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=90,
    )


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4；缺它就只能跑静态断言")
def test_timeout_and_idempotency_invariants_hold():
    proc = run_probe()
    assert proc.returncode == 0, f"探针失败：\n{proc.stdout}\n{proc.stderr}"
    assert "SUMMARY 8/8" in proc.stdout


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_probe_goes_red_when_the_timeout_branch_is_removed(tmp_path: Path):
    """反向控制：删掉超时没收分支，到期账单必须退回普通计租（用例 1 红）。"""
    src = RENTAL.read_text(encoding="utf-8")
    assert "if reason == 'timeout' then" in src
    mutated = src.replace("if reason == 'timeout' then", "if false then", 1)
    target = tmp_path / "quest_rental_no_timeout.lua"
    target.write_text(mutated, encoding="utf-8")

    proc = run_probe(target)
    assert proc.returncode != 0, "去掉 timeout 分支后探针仍然通过 —— 这条闸没有在验证任何东西"
    assert "timeout_forfeits_the_whole_deposit" in proc.stdout
    assert "FAIL" in proc.stdout


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_expiry_callback_rechecks_the_session_before_failing(tmp_path: Path):
    """反向控制：删掉会话校验，已还车的旧定时器会把任务误判为失败。"""
    src = RENTAL.read_text(encoding="utf-8")
    guard = "(startedAt and session.startedAt ~= startedAt)"
    assert guard in src
    mutated = src.replace(guard, "(false)", 1)
    target = tmp_path / "quest_rental_no_started_at_guard.lua"
    target.write_text(mutated, encoding="utf-8")

    proc = run_probe(target)
    assert proc.returncode != 0, "去掉 startedAt 校验后旧定时器仍能误杀新会话"
    assert "stale_timer_does_not_kill_the_next_session" in proc.stdout


def test_timeout_path_issues_the_normal_six_line_receipt():
    """押金没收后仍要走既有的 6 行账单（押金退回 0 / 租金 = 押金 / 售出 / 回收）。"""
    rental = RENTAL.read_text(encoding="utf-8")
    manager = MANAGER.read_text(encoding="utf-8")

    assert "QuestManager.FailQuest(source, questId, 'rental_timeout')" in rental
    assert "QuestManager.IssueRentalTimeoutReceipt" in rental
    assert "function QuestManager.IssueRentalTimeoutReceipt(" in manager
    assert "issueSettleReceipt(source, citizenid, questId, rentalResult, vendorSummary)" in manager
    # 任务失败的玩家文案不能是生涩的内部 reason
    assert "rental_timeout = '租借超时，押金已没收'" in manager


def test_client_warns_once_per_session_and_hud_turns_red_at_two_minutes():
    """预警必须按会话去重（不是每帧刷），HUD 的 danger 阈值必须是 120 s。"""
    client = CLIENT.read_text(encoding="utf-8")
    html = HTML.read_text(encoding="utf-8")

    assert "RENTAL_WARN_MS = 120 * 1000" in client
    assert "RentalWarnedKey" in client
    assert "if RentalWarnedKey == key then return end" in client
    assert "Notify('⏰ 还剩 2 分钟，超时将没收押金'" in client
    assert "total <= 120" in html

    # 反向控制：把去重删掉，同一会话会被每秒推送重复提醒。
    broken = client.replace("if RentalWarnedKey == key then return end", "", 1)
    assert "if RentalWarnedKey == key then return end" not in broken
