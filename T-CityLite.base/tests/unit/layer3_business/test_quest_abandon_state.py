"""#491 — 任务完成后手机仍显示进行中 / 放弃报 "Quest is not active"。

真机事实（2026-12-05，DXI50064 / hotdog_shift）：DB 行已经是 `status=completed`
（`completed_at=2026-12-05 11:55:33`），手机 Quests 页却仍显示进行中，点放弃被拒。

根因在读路径，不在写路径：
`QuestManager.GetActiveQuests` / `IsQuestActive` 把 `MySQL.Async.fetchAll` 的回调
当成同步 fallback 用 —— 而 oxmysql 的回调永远在查询函数返回之后才执行，于是
* 活跃列表只能来自进程内存缓存：资源重启/缓存过期后看不到进行中的任务；
* 一条没被失效的旧缓存永远不会被 DB 纠正；放弃判定也会在缓存冷时说 "not active"。

本文件用 `fixtures/abandon_state_probe.lua` 真加载 quest_cache / quest_db /
quest_manager，断言：
1. `AbandonQuest` 四态（active / completed / abandoned / 不存在）返回
   `(false, '<可读原因>')`，**不抛异常**，并带机器可读 code 给手机侧；
2. 完成后再查 `GetActiveQuests`，该任务必须不在列表里；
3. 反向控制：把 status 写入关掉（等价于删掉 UPDATE 的 `SET status`）后，
   第 2 条必须变红 —— 否则这条契约没在保护任何东西。
"""
from __future__ import annotations

import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_probe import run_probe  # noqa: E402


def _run() -> dict[str, str]:
    return run_probe("abandon_state_probe.lua", "[custom]/custom-quest")


def test_abandon_rejects_ended_and_missing_quests_with_readable_reason() -> None:
    """四态都必须返回结构化 `(false, 可读原因)`，而不是把 Lua 异常抛给手机。"""
    got = _run()

    for state in ("ACTIVE", "COMPLETED", "ABANDONED", "MISSING"):
        assert got[f"{state}_THREW"] == "false", (
            f"{state}: AbandonQuest 抛了异常 —— 手机侧只能显示空白。输出：{got}"
        )

    # active：DB 行 in_progress → 真正执行放弃
    assert got["ACTIVE_ACTION"] == "true"
    assert got["ACTIVE_DB_STATUS"] == "abandoned", "放弃必须把 DB 行写成 abandoned"

    # completed / abandoned：已结束，原因可读，code 让 UI 显示「任务已结束」
    assert got["COMPLETED_ACTION"] == "false"
    assert got["COMPLETED_MSG"] == "Quest already completed"
    assert got["COMPLETED_CODE"] == "not_active"
    assert got["COMPLETED_DB_STATUS"] == "completed", "已结束的行不能被第二次放弃改写"

    assert got["ABANDONED_ACTION"] == "false"
    assert got["ABANDONED_MSG"] == "Quest already abandoned"
    assert got["ABANDONED_CODE"] == "not_active"

    # 不存在：必须区别于「已结束」，否则玩家会以为自己刚做完
    assert got["MISSING_ACTION"] == "false"
    assert got["MISSING_MSG"] == "Quest not found"
    assert got["MISSING_CODE"] == "not_found"


def test_completed_quest_leaves_active_list_and_detects_missing_status_write() -> None:
    """完成契约：DB 行一变成 completed，GetActiveQuests 就必须不再列出它。

    反向控制（BROKEN_*）：把 status 写入关掉后，同一个流程必须仍能列出任务。
    若把 quest_db 的 `SET status = ?` 删掉，正向断言会退回 BROKEN 的形状 → 必红。
    """
    got = _run()

    # 陈旧缓存不能赢过 DB 真相
    assert got["STALE_CACHE_SEED_COUNT"] == "1", "探针的陈旧缓存没种进去，测试是假的"
    assert got["STALE_CACHE_LIST_COUNT"] == "0", (
        "DB 说 completed，GetActiveQuests 却仍从缓存返回进行中（#491 的读路径根因）"
    )
    assert got["STALE_CACHE_IS_ACTIVE"] == "false"

    # 正常完成：最后一步推进 → 写 completed → 活跃列表为空
    assert got["COMPLETE_ADVANCED"] == "true"
    assert got["COMPLETE_DB_STATUS"] == "completed", "完成路径必须把 status 落成 completed"
    assert got["COMPLETE_LIST_COUNT"] == "0"
    assert got["COMPLETE_STILL_LISTED"] == "false"

    # 反向控制：写入不生效时，同一条断言必须变成「仍被列出」
    assert got["BROKEN_COMPLETE_DB_STATUS"] == "in_progress"
    assert got["BROKEN_COMPLETE_LIST_COUNT"] == "1", (
        "status 写入被关掉后列表仍为空 —— 这条契约没有在保护 status 写入"
    )
    assert got["BROKEN_COMPLETE_STILL_LISTED"] == "true"
