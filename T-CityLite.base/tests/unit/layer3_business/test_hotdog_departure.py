"""#507 — 热狗顾客成交 / 拒绝 / 超时 / 收摊后的离场生命周期。

真机 2026-12-05：成交后 NPC 留在原地，后续顾客继续刷，最后十几个人挤在摊前。
修复把「顾客记录 + 事件 → 动作」抽成纯状态机（源码里的
`-- [quest-hotdog-departure]` 标记块），由既有主循环增量推进；本文件真跑源码，
不复制实现。

四条业务路径各一条用例：成交 / 拒绝 / 报价超时 / 收摊。
反向控制：删掉到达清理分支或收摊清场分支，探针必须红。

    python -m pytest -q tests/unit/layer3_business/test_hotdog_departure.py
"""
from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
CLIENT = BASE / "resources/[custom]/custom-quest/client/quest_hotdog_vendor_client.lua"
PROBE = Path(__file__).with_name("fixtures") / "hotdog_departure_probe.lua"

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
# 正向：四条业务路径各一条用例
# ---------------------------------------------------------------------------


def test_deal_customer_poses_then_leaves():
    assert_case("deal_pose_then_leave")
    assert_case("deal_pose_within_1_5s")


def test_reject_customer_poses_then_leaves():
    assert_case("reject_pose_then_leave")
    assert_case("reject_pose_within_1s")


def test_timeout_customer_leaves_without_pose():
    assert_case("timeout_leaves_without_pose")


def test_closing_the_booth_clears_every_customer():
    assert_case("session_end_clears_all")


def test_departure_is_wired_into_the_existing_main_loop():
    for name in (
        "registry_exists",
        "main_loop_updates_departures",
        "state_machine_is_wired",
        "resolve_starts_departure",
        "clear_offer_hands_ped_to_departure",
        "booth_closed_clears_customers",
        "cleanup_quest_clears_customers",
        "update_has_no_while_true",
        "update_has_no_teleport",
        "apply_has_no_teleport",
        "begin_does_not_touch_active_offer",
    ):
        assert_case(name)


# ---------------------------------------------------------------------------
# 反向：清理分支被删掉必须红
# ---------------------------------------------------------------------------


def test_reverse_removing_arrival_cleanup_is_rejected(tmp_path: Path):
    """从状态机里删掉「到达 → 删除」分支，探针必须红。

    没有这一条，走位结束的 ped 永远不会被删，又会回到「摊前越挤越多」。
    """
    source = CLIENT.read_text(encoding="utf-8")
    branch = "        if event == 'arrived' then return { kind = 'delete' } end\n"
    assert source.count(branch) == 1, "变异点不唯一，先更新反向用例"
    target = tmp_path / "quest_hotdog_vendor_client_no_arrival_cleanup.lua"
    target.write_text(source.replace(branch, "", 1), encoding="utf-8")

    proc = run_probe(target)
    assert proc.returncode != 0, (
        "删掉到达清理分支后探针仍然通过 —— 离场收尾没有咬住\n" + proc.stdout)
    assert "walk_arrived_deletes" in proc.stdout and "FAIL" in proc.stdout


def test_reverse_removing_session_end_cleanup_is_rejected(tmp_path: Path):
    """从状态机里删掉「会话结束 → 清场」分支，探针必须红。

    收摊 / 失败 / 断线后还留着顾客，下一轮开卖就会和旧 ped 叠在一起。
    """
    source = CLIENT.read_text(encoding="utf-8")
    branch = "    if event == 'session_end' then return { kind = 'clear_all' } end\n"
    assert source.count(branch) == 1, "变异点不唯一，先更新反向用例"
    target = tmp_path / "quest_hotdog_vendor_client_no_session_end_cleanup.lua"
    target.write_text(source.replace(branch, "", 1), encoding="utf-8")

    proc = run_probe(target)
    assert proc.returncode != 0, (
        "删掉收摊清场分支后探针仍然通过 —— 会话结束清理没有咬住\n" + proc.stdout)
    assert "session_end_clears_all" in proc.stdout and "FAIL" in proc.stdout
