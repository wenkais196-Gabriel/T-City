"""#511 — 已结算账单：GetQuestReceipts 必须同时接受 source(number) 与 citizenid(string)。

真机症状：手机「已结算」列表空、红字「账单加载失败：bad_id」。根因是手机侧沿用了
`questExport('GetQuestReceipts', source)`（与 GetActiveQuests / GetQuestProgress 同族），
而导出只认 citizenid(string) —— source 是数字，永远走 bad_id。

这里真跑 `custom-quest/server/main.lua`（FiveM 全局打桩），钉住四条：
* number → 经 qb-core GetPlayer 解析出 PlayerData.citizenid，并**把这个值**传给 QuestSettle.Recent；
* string 口径与改造前完全一致（同样拿到 rows，金额文本照旧生成）；
* nil / 0 / 空串 / 解析失败 / GetPlayer 抛错 → 仍然 bad_id，且没有碰账本；
* 反向控制：把 number 分支短路，number 用例必须回 bad_id。
"""
from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
MAIN = BASE / "resources/[custom]/custom-quest/server/main.lua"
PROBE = Path(__file__).with_name("fixtures") / "receipts_export_probe.lua"
LUA = shutil.which("lua5.4")  # NOSONAR


def run_probe(main_path: Path = MAIN) -> dict[str, dict[str, str]]:
    assert PROBE.is_file(), f"缺少探针: {PROBE}"
    proc = subprocess.run(
        [LUA, str(PROBE), str(main_path)],  # NOSONAR
        capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=30,
    )
    assert proc.returncode == 0, f"探针失败：\n{proc.stdout}\n{proc.stderr}"
    fields = ("has_rows", "count", "error", "recent_calls",
              "recent_cid", "recent_questid", "net_text", "amount_text")
    out: dict[str, dict[str, str]] = {}
    for line in proc.stdout.strip().splitlines():
        parts = (line.split("|") + [""] * 9)[:9]
        out[parts[0]] = dict(zip(fields, parts[1:9]))
    return out


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_source_number_is_resolved_to_citizenid_before_reading_ledger():
    """手机传 source 时必须能读到账，而且账本拿到的是解析后的 citizenid。"""
    row = run_probe()["num_source"]
    assert row["error"] == "", f"source(number) 仍然被判成坏 id：{row}"
    assert row["has_rows"] == "true" and row["count"] == "1", (
        f"source(number) 没有返回账单行：{row}"
    )
    assert row["recent_calls"] == "1", "解析成功后必须调用一次 QuestSettle.Recent"
    assert row["recent_cid"] == "DXI50064", (
        f"传给 QuestSettle.Recent 的不是解析出的 citizenid：{row}"
    )
    assert row["net_text"] == "10" and row["amount_text"] == "10", (
        "number 口径下服务端金额文本也必须照旧生成（前端只加 $/正负号）"
    )


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_string_citizenid_keeps_the_existing_contract():
    """字符串口径完全不变：内部调用方（以及既有测试）不感知这次改动。"""
    row = run_probe()["str_cid"]
    assert row["error"] == "", f"citizenid(string) 被改坏了：{row}"
    assert row["has_rows"] == "true" and row["count"] == "1"
    assert row["recent_calls"] == "1"
    assert row["recent_cid"] == "DXI50064"
    assert row["recent_questid"] == "", "opts 为 nil 时 questId 必须保持 nil"
    assert row["net_text"] == "10" and row["amount_text"] == "10"


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_invalid_ids_still_return_bad_id_without_touching_the_ledger():
    """数字分支不能把守卫放松成"任何 number 都放行"。"""
    got = run_probe()
    cases = (
        "nil_id",           # 没传
        "zero_source",      # 控制台 source == 0
        "empty_cid",        # 空字符串
        "unknown_source",   # GetPlayer 返回 nil
        "player_no_citizenid",  # PlayerData 没有 citizenid
        "empty_player_cid",     # citizenid 是空串
        "player_throws",        # GetPlayer 抛异常（必须 pcall 住）
        "non_string",           # table 之类的其他类型
    )
    for case in cases:
        row = got[case]
        assert row["error"] == "bad_id", f"{case} 应仍返回 bad_id：{row}"
        assert row["has_rows"] == "false" and row["count"] == "0"
        assert row["recent_calls"] == "0", (
            f"{case} 在参数守卫之前碰了账本 —— 守卫必须写在取账之前"
        )


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_number_input_forwards_quest_id_filter():
    row = run_probe()["num_quest_filter"]
    assert row["error"] == "" and row["has_rows"] == "true"
    assert row["recent_cid"] == "DXI50064"
    assert row["recent_questid"] == "hotdog_vendor", (
        f"number 口径下 opts.quest_id 没有透传到 QuestSettle.Recent：{row}"
    )


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_short_circuiting_number_branch_turns_the_source_case_red(tmp_path):
    """反向控制：删掉 number 分支，source 用例必须回到 bad_id。

    这条守的是"测试真的在测 number 分支"：如果探针只断言 Recent 被调用过，
    而这份调用在 string 分支里也存在，把 number 分支删掉仍然可能全绿。
    """
    source = MAIN.read_text(encoding="utf-8")
    anchor = "if type(citizenid) == 'number' then"
    assert anchor in source, "反向控制的注入锚点失效（number 分支被改动）"
    broken = source.replace(anchor, "if false then", 1)
    assert broken != source
    target = tmp_path / "main_without_source_branch.lua"
    target.write_text(broken, encoding="utf-8")

    row = run_probe(target)["num_source"]
    assert row["error"] == "bad_id", (
        f"number 分支被短路后 source 用例仍然返回 rows —— 反向控制失效：{row}"
    )
    assert row["has_rows"] == "false"
    assert row["recent_calls"] == "0"
