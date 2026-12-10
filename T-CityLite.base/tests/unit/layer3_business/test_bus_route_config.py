"""R1 · P3 / S5b / S5c：bus 的双环线配置与到站校验器接线。

与 garbage 同构（报到 → N 站 → 交回），所以这里钉的是 bus 自己的几件事：

1. **两条环线的站数与计划净额**：南环 9 站 / $772，西线 20 站 / $2,165
   （2.5 人/站上车、全部准点时 7 行账单的净额，按 #573 加票款后的实测时长口径
   重落带；真实发放由 server/bus_shift.lua 动态结算，`rewards.dynamic = true`
   保证 QuestRewards 不会按这个静态值再发一次）；
2. **职业与声望键是 bus**：写错会让校验器判 `wrong_job`，或声望记到别的职业上；
3. **到站校验器**：每站 `validator_id = validate_bus_stop`，并且 10 m / 2 m/s / 3 s
   三条件真的写进 validator_data（配置 → ValidatorPayload → 校验器整条链接得上）。

S5b/S5c 的到站推进 / 结算 / rep 由 test_bus_shift.py 的 bus_shift_probe 覆盖。
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from lua_probe import BASE, assert_probe_ok, run_probe, run_probe_process  # noqa: E402

RES = "[custom]/custom-quest"
CONFIG = "quest_bus.lua"
QUEST = BASE / "resources" / "[custom]" / "custom-quest"
MODULE = BASE / "resources" / "[custom]" / "custom-vehicles"
BUS_PROBE = Path(__file__).resolve().parent / "fixtures" / "bus_shift_probe.lua"

#: 站数 / 计划净额（#573 实测口径下 7 行账单在 2.5 人/站、全部准点时的净额）
EXPECTED = {
    "bus_v1_city": (9, 772),     # 南环 · 15 min → 3,088 $/h（含票款；perStop $45）
    "bus_v2_west": (20, 2165),   # 西线 · 29 min → 4,479 $/h（含票款；perStop $45）
}


def _tasks() -> dict[str, list[str]]:
    data = run_probe(
        "route_config_probe.lua", RES, extra_args=[CONFIG, "validate_bus_stop"]
    )
    assert data["LOAD_OK"] == "true", f"{CONFIG} 加载失败"
    assert data["TASK_COUNT"] == str(len(EXPECTED)), f"任务数不对：{data['TASK_COUNT']}"
    return {f"TASK_{i}": data[f"TASK_{i}"].split("|")
            for i in range(1, len(EXPECTED) + 1)}


def test_two_lines_with_expected_stops_and_planned_net():
    seen = set()
    for key, row in _tasks().items():
        quest_id, stations = row[0], int(row[1])
        money_min, money_max = int(row[2]), int(row[3])
        assert quest_id in EXPECTED, f"{key} 的 id 不在预期里：{quest_id}"
        want_stops, want_money = EXPECTED[quest_id]
        assert stations == want_stops, f"{quest_id}: 站点 {stations} 个，期望 {want_stops}"
        assert (money_min, money_max) == (want_money, want_money), (
            f"{quest_id}: 计划净额 {money_min}-{money_max}，期望 {want_money}"
        )
        assert row[4] == "bus", f"{quest_id}: 声望键是 {row[4]}，期望 bus"
        assert row[11] == "bus", f"{quest_id}: validator_data.job 是 {row[11]}，期望 bus（否则判 wrong_job）"
        assert row[12] == "bus", f"{quest_id}: required_tags.job 是 {row[12]}（手机列表不会过滤）"
        assert row[13] == "bus", f"{quest_id}: conditions.require_job 是 {row[13]}（接单不会拦）"
        assert row[14] == "true", f"{quest_id}: rewards.dynamic 不是 true（会与动态结算重复发钱）"
        seen.add(quest_id)
    assert seen == set(EXPECTED), f"缺少任务：{set(EXPECTED) - seen}"


def test_step_shape_is_sane():
    for key, row in _tasks().items():
        quest_id = row[0]
        assert row[7] == "true", f"{quest_id}: 站号不连续（跳号 → 玩家卡站）"
        assert row[8] == "true", f"{quest_id}: 站点缺 validator_id/require_duty/coords/radius，或坐标重复"
        assert row[9] == "interact", f"{quest_id}: 第一步不是签到"
        assert row[10] == "interact", f"{quest_id}: 最后一步不是交班（任务不会结算）"


def test_stop_payload_reaches_the_bus_validator_and_requires_dwell():
    """配置 → ValidatorPayload → validate_bus_stop 整条链：三条件必须在载荷里，
    且在服务端到站记录之前，客户端按 E 上报会被 dwell_not_met 拦下。"""
    proc = run_probe_process(BUS_PROBE, QUEST, MODULE, QUEST)
    data = assert_probe_ok(proc, "bus_shift_probe")
    results = {row["name"]: row for row in data["results"]}
    for name in (
        "BUS_STOP_PAYLOAD_HAS_DWELL",
        "BUS_VALIDATOR_REJECTS_BEFORE_DWELL",
        "BUS_ARRIVAL_DWELL_3S_ADVANCES",
    ):
        assert results[name]["ok"] is True, f"{name} 失败：{results[name]['detail']}"
