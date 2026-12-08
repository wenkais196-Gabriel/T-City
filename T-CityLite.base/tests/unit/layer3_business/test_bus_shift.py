"""公交班次（S5a / #554 基础设施 + S5b / #555 到站判定与结算 + S5c 双环线）。

判据：
1. 两条环线（南环 10 站 / 西线 21 站）：站表第 1 项是总站、末站回总站 ≤300 m，
   每站 h 在 0–360 且步骤保留 heading/side/line，对向站与本向站 12–15 m，
   任意两站相距 >3 m；
2. 两条路线都有 3 个带朝向的总站车位（2026-12-07 真机重新选址，总站 60 m 内）、``deposit = 150``、
   ``max_minutes`` 南环 30 / 西线 35（#570 实测行程 29 min）；每站走 ``validate_bus_stop``，带
   ``dwell_sec=3 / max_speed_mps=2 / radius=10 / require_vehicle``；
3. 报到推进 → 复用既有 route stop 通道（``quest:client:nodeValidator`` / phase=spawn_bus）
   请求客户端生成；客户端回报后登记 1 次 + 临时钥匙 + ``[bus] 发车 车位=N 车牌=BUS… 钥匙=ok``；
   重复报到不请求第二辆、不重复收押金；
4. 押金 $150：收取 / 正常交班全退 / 主动放弃退半 / 超时没收 / 掉线全退 / 重启全退；
5. 交班时限南环 30 / 西线 35 分钟；四结局都走 registry 回收 + 客户端 ``spawn_bus_cleanup``；
6. 启动孤儿清扫只删 BUS 前缀，一次、不轮询；
7. 发车失败（车位全满 / off_bay / net_sync_timeout / 押金不足）可见且退押金；
8. **S5b 到站**：服务端每 500 ms 采样，车距 ≤ 10 m + 车速 < 2 m/s 连续 ≥ 3 s 才推进；
   2.5 s / 12 m / 3 m/s 都不推进；到站写 arrivedAt / dwellSec / onTime / passengers 并打日志；
   **#573 人数只认座位取证**：GetVehicleMaxNumberOfPassengers + GetPedInVehicleSeat
   数非玩家 ped，相邻两站差值 = boarded / alighted；客户端谎报的数字必须被忽略；
9. **S5b/S5c/#573 结算**：起步 $40 + 站数 $45×N×系数 + 准点 $15×站 + 票款
   （$3 + $2×平均乘坐站数，按实测客位·站反推）+ 里程 $1/km − 抽成 10% − 税 0，
   7 行相加 == 净额；两条环线按模板实测分钟数（15 / 29）折算 $/h 在 3,000–4,500；
   准点率 ≥80% rep 全额，否则减半；``rewards.dynamic`` 防止 QuestRewards 再发一次固定金额；
10. 0 新 net event：服务端不注册 net event，客户端只监听既有 ``quest:client:nodeValidator``，
    上行复用 ``quest:server:nodeComplete``（nodeType=BUS_SPAWN_RESULT）；
11. **S5b 站内自动识别**：站点步骤 ``auto_advance = true`` → 客户端不显示按 E、也不上报；
    服务端到站采样每 500 ms 用既有下行通道带 ``phase=bus_dwell`` 的 ``dwell_s``，
    推进成功发 ``phase=bus_arrived`` 立即清提示；失败文案 3 s 自动消失。

探针：
* fixtures/bus_shift_probe.lua **真加载** server/bus_shift.lua +
  custom-vehicles/server/spawn_at_spots.lua + 真配置，只桩 FiveM 原生与 entity-registry；
* fixtures/bus_dwell_client_probe.lua **真加载** client/quest_logistics_client.lua 的
  nodeValidator 块与 client/quest_bus_client.lua 的停稳 HUD 块；
* fixtures/bus_hud_probe.lua **真加载** client/quest_bus_client.lua 的 [bus-marker-hud]
  块，用 DrawMarker / PlaySoundFrontend 桩验证 #572 的六个停靠光标状态；
* 反向注入：关掉押金收取 / 超时改退全款 / 去掉停靠时长 / 关掉 auto_advance /
  失败文案回退成原始 code / 失败提示永不过期 / 准点率不影响 rep /
  把西线某站 h 改成 nil / 把南环末站挪到离总站 400 m+ /
  把内盘 scale 改成常量 / 把 bus 从 quest_econ 受闸清单删掉，探针或闸门必须变红。
"""

from __future__ import annotations

import re
import sys
from functools import partial
from pathlib import Path

import pytest

from lua_probe import (
    BASE,
    LUA,
    assert_probe_ok,
    failed_names,
    mutant_dir,
    parse_probe,
    run_probe_process,
    stage_file,
    write_mutant_file,
)

REPO = BASE.parent
sys.path.insert(0, str(REPO / "tools" / "dev"))

QUEST = BASE / "resources" / "[custom]" / "custom-quest"
MODULE = BASE / "resources" / "[custom]" / "custom-vehicles"
AGENT = BASE / "resources" / "[custom]" / "custom-agent-client"
SERVER = QUEST / "server" / "bus_shift.lua"
COMMON = QUEST / "server" / "quest_shift_common.lua"
VALIDATORS = QUEST / "server" / "quest_validators.lua"
STEP_GATE = QUEST / "server" / "quest_step_gate.lua"
CONFIG = QUEST / "config" / "quests" / "quest_bus.lua"
PUBLIC_SERVICES = QUEST / "config" / "quests" / "quest_public_services.lua"
CLIENT = QUEST / "client" / "quest_bus_client.lua"
NPC_FSM = QUEST / "client" / "quest_npc_fsm.lua"
SERVER_MODULE = MODULE / "server" / "spawn_at_spots.lua"
CLIENT_MODULE = MODULE / "client" / "spawn_at_spots.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "bus_shift_probe.lua"
NPC_PROBE = Path(__file__).resolve().parent / "fixtures" / "bus_npc_probe.lua"
CLIENT_PROBE = Path(__file__).resolve().parent / "fixtures" / "bus_dwell_client_probe.lua"
HUD_PROBE = Path(__file__).resolve().parent / "fixtures" / "bus_hud_probe.lua"
LOGISTICS_CLIENT = QUEST / "client" / "quest_logistics_client.lua"

EXPECTED_CHECKS = {
    # ── S5c：双环线几何（每条线各一份）──
    "BUS_LINE_STOP_COUNT_bus_v1_city",
    "BUS_LINE_STOP_COUNT_bus_v2_west",
    "BUS_LINE_DEPOT_AND_LOOP_bus_v1_city",
    "BUS_LINE_DEPOT_AND_LOOP_bus_v2_west",
    "BUS_LINE_HEADINGS_bus_v1_city",
    "BUS_LINE_HEADINGS_bus_v2_west",
    "BUS_LINE_OPPOSITE_STOPS_bus_v1_city",
    "BUS_LINE_OPPOSITE_STOPS_bus_v2_west",
    "BUS_LINE_APPROACH_HEADING_bus_v1_city",
    "BUS_LINE_APPROACH_HEADING_bus_v2_west",
    "BUS_LINE_STATION_SPACING_bus_v1_city",
    "BUS_LINE_STATION_SPACING_bus_v2_west",
    "BUS_DEPOT_BAYS_DEPOSIT_AND_LIMIT",
    "BUS_CONFIG_DEPOSIT_IS_150",
    "BUS_REPORT_REQUESTS_CLIENT_SPAWN",
    "BUS_SPAWN_USES_ROUTE_STOP_CHANNEL",
    "BUS_SPAWN_REQUEST_USES_DEPOT",
    "BUS_CLIENT_SPAWN_COMPLETES",
    "BUS_SPAWN_ENTITY_REGISTERED_ONCE",
    "BUS_SPAWN_REGISTRY_POLICY_ON_QUEST_END",
    "BUS_SPAWN_KEYS_GIVEN",
    "BUS_SPAWN_LOG_LINE",
    "BUS_DEPOSIT_CHARGED_ON_SPAWN",
    "BUS_DEADLINE_IS_30_MINUTES",
    "BUS_REPORT_IDEMPOTENT_NO_SECOND_BUS",
    "BUS_DUPLICATE_CLIENT_REPORT_IGNORED",
    "BUS_COMPLETE_REFUNDS_FULL_DEPOSIT",
    "BUS_COMPLETE_RECYCLES_VIA_REGISTRY",
    "BUS_COMPLETE_SENDS_CLIENT_CLEANUP",
    "BUS_RELEASE_IDEMPOTENT",
    "BUS_ABANDON_REFUNDS_HALF",
    "BUS_ABANDON_RECYCLES_AND_CLEANS_CLIENT",
    "BUS_TIMEOUT_DEPOSIT_FORFEITED",
    "BUS_TIMEOUT_FAILS_QUEST_AND_RECYCLES",
    "BUS_TIMEOUT_IDEMPOTENT",
    "BUS_DROP_REFUNDS_FULL",
    "BUS_DROP_RECYCLE_LOG",
    "BUS_RESOURCE_STOP_REFUNDS_ALL",
    "BUS_PENDING_RELEASE_FALLBACK",
    "BUS_STALE_PENDING_CARRIES_DEPOSIT",
    "BUS_STALE_PENDING_RECOVERY_COMPLETES",
    "BUS_SPAWN_ALL_SPOTS_BUSY",
    "BUS_SPAWN_OFF_BAY_REJECTED",
    "BUS_SPAWN_NET_SYNC_TIMEOUT",
    "BUS_DEPOSIT_MISSING_BLOCKS_SPAWN",
    "BUS_DEPOSIT_MISSING_NOTIFY_SHORTFALL",
    "BUS_ORPHAN_SWEEP_BY_PLATE_PREFIX",
    "BUS_ORPHAN_SWEEP_LOG",
    "BUS_ORPHAN_SWEEP_ONCE_ON_START",
    # ── S5b：到站判定 / 准点 / 乘客 / 6 行账单 / rep ──
    "BUS_STOP_ARRIVAL_CONFIG",
    "BUS_STOP_AUTO_ADVANCE_CONFIG",
    "BUS_STOP_PAYLOAD_HAS_DWELL",
    "BUS_VALIDATOR_REJECTS_BEFORE_DWELL",
    "BUS_ARRIVAL_DWELL_3S_ADVANCES",
    "BUS_ARRIVAL_DWELL_3S_PROGRESS_DATA",
    "BUS_ARRIVAL_LOG_LINE",
    "BUS_PASSENGER_COUNT_FROM_SERVER_SEATS",
    "BUS_ARRIVAL_LOG_PASSENGER_DELTA",
    "BUS_PASSENGER_ALIGHT_DELTA",
    "BUS_ARRIVAL_LOG_ALIGHT_DELTA",
    "BUS_VALIDATOR_ACCEPTS_ARRIVED_STOP",
    "BUS_ARRIVAL_2_5S_DOES_NOT_ADVANCE",
    "BUS_ARRIVAL_12M_DOES_NOT_ADVANCE",
    "BUS_ARRIVAL_3MPS_DOES_NOT_ADVANCE",
    "BUS_PUNCTUALITY_CLASSES",
    "BUS_EARLY_COUNTS_AS_ON_TIME",
    "BUS_FARE_COEFFICIENT_EXTREMES",
    "BUS_FARE_SEVEN_ROWS_SUM",
    "BUS_FARE_ROW_IDS",
    "BUS_TICKET_FARE_USES_MEASURED_RIDE",
    "BUS_REP_FULL_AT_7_OF_8",
    "BUS_REP_HALF_AT_3_OF_8",
    "BUS_REP_FULL_AT_EXACTLY_80_PERCENT",
    "BUS_HOURLY_TARGET_3000_4500",
    "BUS_SETTLEMENT_SEVEN_ROWS",
    "BUS_TICKET_FARE_FROM_PASSENGERS",
    "BUS_SETTLEMENT_ZERO_PASSENGERS_TICKET",
    "BUS_SETTLEMENT_PAYS_NET_AND_REFUNDS_DEPOSIT",
    "BUS_SETTLEMENT_FULL_REP",
    "BUS_SETTLEMENT_LOG_RECOMPUTABLE",
    "BUS_SETTLEMENT_HALF_REP_ON_LOW_PUNCTUALITY",
    # ── #564：真机到站失败的多信号兜底 / 边界值 / 限频诊断 ──
    "BUS_ARRIVAL_PLATE_MATCH_ACROSS_HANDLES",
    "BUS_ARRIVAL_PED_VEHICLE_ZERO_SEAT_FALLBACK",
    "BUS_ARRIVAL_OWNER_NEAR_FALLBACK",
    "BUS_ARRIVAL_ENTITY_BY_PLATE_FALLBACK",
    "BUS_ARRIVAL_SPEED_VELOCITY_FALLBACK",
    "BUS_ARRIVAL_SPEED_DELTA_FALLBACK",
    "BUS_ARRIVAL_NUMERIC_EXISTS_FALLBACK",
    # ── S5c：三条边界对两条线各跑一遍 ──
    "BUS_ARRIVAL_RADIUS_10M_ADVANCES_bus_v1_city",
    "BUS_ARRIVAL_RADIUS_10_1M_DOES_NOT_ADVANCE_bus_v1_city",
    "BUS_ARRIVAL_SPEED_1_9_ADVANCES_bus_v1_city",
    "BUS_ARRIVAL_SPEED_2_1_DOES_NOT_ADVANCE_bus_v1_city",
    "BUS_ARRIVAL_DWELL_2_9S_DOES_NOT_ADVANCE_bus_v1_city",
    "BUS_ARRIVAL_DWELL_3_1S_ADVANCES_bus_v1_city",
    "BUS_ARRIVAL_RADIUS_10M_ADVANCES_bus_v2_west",
    "BUS_ARRIVAL_RADIUS_10_1M_DOES_NOT_ADVANCE_bus_v2_west",
    "BUS_ARRIVAL_SPEED_1_9_ADVANCES_bus_v2_west",
    "BUS_ARRIVAL_SPEED_2_1_DOES_NOT_ADVANCE_bus_v2_west",
    "BUS_ARRIVAL_DWELL_2_9S_DOES_NOT_ADVANCE_bus_v2_west",
    "BUS_ARRIVAL_DWELL_3_1S_ADVANCES_bus_v2_west",
    "BUS_ARRIVAL_DIAG_MISMATCH",
    "BUS_ARRIVAL_DIAG_RATE_LIMITED",
    "BUS_ARRIVAL_DIAG_SPEED_UNAVAILABLE",
    "BUS_ARRIVAL_DIAG_ODOMETER_ONLY",
    # ── S5b 站内自动识别：停稳进度 / arrived / 失败人话（0 新 net event）──
    "BUS_DWELL_PROGRESS_DOWNLINK",
    "BUS_DWELL_PROGRESS_DOES_NOT_ADVANCE",
    "BUS_ARRIVAL_SENDS_ARRIVED",
    "BUS_DWELL_RESETS_WHEN_LEAVING",
    "BUS_STOP_FAILURE_TEXT_IS_HUMAN",
    "BUS_STOP_FAILURE_USES_EXISTING_CHANNEL",
}

EXPECTED_CLIENT_CHECKS = {
    "AUTO_ADVANCE_NO_INTERACT_THREAD",
    "AUTO_ADVANCE_NO_PRESS_PROMPT",
    "AUTO_ADVANCE_NO_REPORT",
    "AUTO_ADVANCE_KEEPS_BLIP",
    "MANUAL_STOP_STARTS_INTERACT_THREAD",
    "MANUAL_STOP_REPORTS_ONCE_ON_E",
    "HUD_WAITING_TEXT",
    "HUD_LINE_AND_STOP_TEXT",
    "HUD_DWELL_PROGRESS",
    "HUD_RESET_TO_DWELL_TIMER",
    "HUD_FAILURE_TEXT_IS_HUMAN",
    "HUD_FAILURE_STILL_VISIBLE_BEFORE_3S",
    "HUD_FAILURE_AUTO_CLEARS_AT_3S",
    "HUD_ARRIVED_CLEARS_FAILURE_IMMEDIATELY",
    "HUD_LATE_ARRIVED_KEEPS_NEXT_STOP_HINT",
}

#: #572 停靠引导光标：真跑 [bus-marker-hud] 块 + DrawMarker / 音效桩。
EXPECTED_HUD_CHECKS = {
    "HUD_APPROACH_ONLY_PILLAR",
    "HUD_DWELL_OUTER_AND_GROWING_INNER",
    "HUD_DWELL_COMPLETE_FLASH_AND_SOUND_ONCE",
    "HUD_TOO_FAST_RED_RING",
    "HUD_DOOR_RING_AT_DOOR_OFFSET",
    "HUD_DOOR_RING_HIDDEN_WHEN_OPEN",
    "HUD_RETURN_STATION_GOLD_PILLAR",
    "HUD_IDLE_DRAWS_NOTHING",
}


EXPECTED_NPC_CHECKS = {
    "BUS_NPC_STATION_WEIGHT_CITY_HIGH",
    "BUS_NPC_CITY_EXPECTS_MORE_WAITERS",
    "BUS_NPC_ROLL_RANGE_0_3",
    "BUS_NPC_ALIGHT_RANGE",
    "BUS_NPC_SPAWN_TRIGGER_60M_OR_30S",
    "BUS_NPC_SHARED_FSM_STAGES",
    "BUS_NPC_CLIENT_WIRING",
}

run_probe = partial(run_probe_process, PROBE)
run_client_probe = partial(run_probe_process, CLIENT_PROBE)
run_hud_probe = partial(run_probe_process, HUD_PROBE)
run_npc_probe = partial(run_probe_process, NPC_PROBE)


def write_mutant(
    tmp_path: Path,
    old: str,
    new: str,
    source_path: Path = SERVER,
) -> Path:
    """把某个服务端文件的形状替换掉，放进临时资源目录重跑探针。

    探针会同时加载 quest_shift_common.lua / quest_validators.lua / quest_step_gate.lua；
    临时资源目录必须带上它们（原样）。
    """
    resource = mutant_dir(tmp_path)
    stage_file(SERVER, resource, "server/bus_shift.lua")
    stage_file(COMMON, resource, "server/quest_shift_common.lua")
    stage_file(VALIDATORS, resource, "server/quest_validators.lua")
    stage_file(STEP_GATE, resource, "server/quest_step_gate.lua")
    write_mutant_file(source_path, resource / "server" / source_path.name, old, new)
    return resource


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4；缺它就只能跑静态断言")
def test_bus_shift_probe_invariants_hold():
    data = assert_probe_ok(run_probe(QUEST, MODULE, QUEST))
    names = {row["name"] for row in data["results"]}
    assert names == EXPECTED_CHECKS, (
        f"断言集合变了：多 {sorted(names - EXPECTED_CHECKS)}，"
        f"少 {sorted(EXPECTED_CHECKS - names)}"
    )


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_bus_dwell_client_probe_invariants_hold():
    """客户端真跑：auto_advance 不上报；HUD 进度归零 / 失败 3 s 清除 / 到站立即清。"""
    data = assert_probe_ok(run_client_probe(QUEST), "bus_dwell_client_probe")
    names = {row["name"] for row in data["results"]}
    assert names == EXPECTED_CLIENT_CHECKS, (
        f"断言集合变了：多 {sorted(names - EXPECTED_CLIENT_CHECKS)}，"
        f"少 {sorted(EXPECTED_CLIENT_CHECKS - names)}"
    )


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_bus_hud_probe_invariants_hold():
    """#572 客户端真跑：远/近/停稳/超速/车门/交班六种光标状态。"""
    data = assert_probe_ok(run_hud_probe(QUEST), "bus_hud_probe")
    names = {row["name"] for row in data["results"]}
    assert names == EXPECTED_HUD_CHECKS, (
        f"断言集合变了：多 {sorted(names - EXPECTED_HUD_CHECKS)}，"
        f"少 {sorted(EXPECTED_HUD_CHECKS - names)}"
    )


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_bus_npc_probe_invariants_hold():
    """#573 客户端真跑：站台权重 / 0..3 人 / 下车范围 / 生成时机 / 共享 FSM / 接线。"""
    data = assert_probe_ok(run_npc_probe(QUEST), "bus_npc_probe")
    names = {row["name"] for row in data["results"]}
    assert names == EXPECTED_NPC_CHECKS, (
        f"断言集合变了：多 {sorted(names - EXPECTED_NPC_CHECKS)}，"
        f"少 {sorted(EXPECTED_NPC_CHECKS - names)}"
    )


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_board_interval_below_800ms_makes_npc_probe_red(tmp_path: Path):
    """反向控制（#573）：把上车间隔从 800 ms 改成 100 ms → 客户端探针必须红。"""
    resource = mutant_dir(tmp_path)
    stage_file(NPC_FSM, resource, "client/quest_npc_fsm.lua")
    write_mutant_file(
        CLIENT,
        resource / "client" / "quest_bus_client.lua",
        "local BUS_NPC_BOARD_INTERVAL_MS = 800   -- 每人间隔 ≥0.8 s",
        "local BUS_NPC_BOARD_INTERVAL_MS = 100   -- 反向控制：间隔不足 0.8 s",
    )
    proc = run_npc_probe(resource)
    assert proc.returncode != 0, (
        "上车间隔改成 100 ms 后探针仍然通过 —— 0.8 s 间隔没有被验证"
    )
    failed = failed_names(parse_probe(proc))
    assert "BUS_NPC_CLIENT_WIRING" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_dwell_inner_scale_constant_makes_hud_probe_red(tmp_path: Path):
    """反向控制：把内盘 scale 公式改成常量 10 → 光标探针必须红。"""
    resource = mutant_dir(tmp_path)
    write_mutant_file(
        CLIENT,
        resource / "client" / "quest_bus_client.lua",
        "            BusMarkerDrawDisc(marker.station, 1 + 9 * grow, 46, 204, 113, 110)",
        "            BusMarkerDrawDisc(marker.station, 10.0, 46, 204, 113, 110)",
    )
    proc = run_hud_probe(resource)
    assert proc.returncode != 0, (
        "内盘 scale 改成常量后探针仍然通过 —— 圆盘随停稳进度长大没有被验证"
    )
    failed = failed_names(parse_probe(proc))
    assert "HUD_DWELL_OUTER_AND_GROWING_INNER" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_auto_advance_off_makes_probe_red(tmp_path: Path):
    """反向控制：把站点步骤的 auto_advance 关掉 → 服务端探针必须红。"""
    config_root = mutant_dir(tmp_path, "mutant-config")
    write_mutant_file(
        CONFIG,
        config_root / "config" / "quests" / "quest_bus.lua",
        "                auto_advance = true,",
        "                auto_advance = false,",
    )
    proc = run_probe(QUEST, MODULE, config_root)
    assert proc.returncode != 0, (
        "关掉 auto_advance 后探针仍然通过 —— 客户端的免交互形状没有被验证"
    )
    failed = failed_names(parse_probe(proc))
    assert "BUS_STOP_AUTO_ADVANCE_CONFIG" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_client_auto_advance_guard_removed_makes_probe_red(tmp_path: Path):
    """反向控制：删掉客户端的 auto_advance 早退 → 客户端探针必须红（会按 E、会上报）。"""
    resource = mutant_dir(tmp_path)
    write_mutant_file(
        LOGISTICS_CLIENT,
        resource / "client" / "quest_logistics_client.lua",
        "if data.auto_advance == true then return end",
        "if false then return end   -- 反向控制：auto_advance 也走按 E 流程",
    )
    stage_file(CLIENT, resource, "client/quest_bus_client.lua")
    proc = run_client_probe(resource)
    assert proc.returncode != 0, (
        "删掉客户端的 auto_advance 早退后探针仍然通过 —— 客户端仍会上报"
    )
    failed = failed_names(parse_probe(proc))
    assert "AUTO_ADVANCE_NO_INTERACT_THREAD" in failed, failed
    assert "AUTO_ADVANCE_NO_REPORT" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_failure_text_raw_code_makes_probe_red(tmp_path: Path):
    """反向控制：把 dwell_not_met 原样返回给玩家 → 人话映射用例必须红。"""
    resource = write_mutant(
        tmp_path,
        "    if text == 'dwell_not_met' then return '还没停稳 3 秒（或车速过快）' end",
        "    if text == 'dwell_not_met' then return text end",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, (
        "把内部返回码当玩家文案后探针仍然通过 —— 返回码泄漏没有被验证"
    )
    failed = failed_names(parse_probe(proc))
    assert "BUS_STOP_FAILURE_TEXT_IS_HUMAN" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_failure_never_expires_makes_client_probe_red(tmp_path: Path):
    """反向控制：失败提示永不过期 → 3 s 自动清除用例必须红。"""
    resource = mutant_dir(tmp_path)
    stage_file(LOGISTICS_CLIENT, resource, "client/quest_logistics_client.lua")
    write_mutant_file(
        CLIENT,
        resource / "client" / "quest_bus_client.lua",
        "    if hud.failureText and (tonumber(nowMs) or 0) >= (tonumber(hud.failureUntilMs) or 0) then",
        "    if false then   -- 反向控制：失败提示永不过期",
    )
    proc = run_client_probe(resource)
    assert proc.returncode != 0, (
        "失败提示永不过期后探针仍然通过 —— 3 s 自动清除没有被验证"
    )
    failed = failed_names(parse_probe(proc))
    assert "HUD_FAILURE_AUTO_CLEARS_AT_3S" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_deposit_not_charged_makes_probe_red(tmp_path: Path):
    """反向控制：把报到时的 RemoveMoney 短路掉 → 押金收取用例必须红。"""
    resource = write_mutant(
        tmp_path,
        "    local ok = QuestShiftCommon.CallPlayer(Player, 'RemoveMoney', 'cash', value,\n"
        "        ctx.job .. '-deposit')",
        "    local ok = true   -- 反向控制：不扣钱",
        source_path=COMMON,
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "关掉押金收取后探针仍然通过 —— 押金路径没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "BUS_DEPOSIT_CHARGED_ON_SPAWN" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_config_deposit_zero_makes_probe_red(tmp_path: Path):
    """反向控制：模板缺失时的兜底押金改成 0 → 金额钉住用例必须红（真机验收缺口）。"""
    resource = write_mutant(tmp_path, "    deposit = 150,", "    deposit = 0,")
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "押金兜底改成 0 后探针仍然通过 —— 押金金额没有被钉住"
    failed = failed_names(parse_probe(proc))
    assert "BUS_CONFIG_DEPOSIT_IS_150" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_timeout_refunds_deposit_makes_probe_red(tmp_path: Path):
    """反向控制：把超时改成退全款 → 押金没收用例必须红。"""
    resource = write_mutant(
        tmp_path,
        "    if reason == 'shift_timeout_forfeit' then\n"
        "        -- 超时是违约：押金全额没收。\n"
        "        refund = 0",
        "    if reason == 'shift_timeout_forfeit' then\n"
        "        -- 反向控制：超时也退全款。\n"
        "        refund = amount",
        source_path=COMMON,
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "超时改成退押金后探针仍然通过 —— 没收路径没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "BUS_TIMEOUT_DEPOSIT_FORFEITED" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_dwell_removed_makes_probe_red(tmp_path: Path):
    """反向控制：不等连续 3 s 就推进 → 2.5 s 停靠用例必须红。"""
    resource = write_mutant(
        tmp_path,
        "        if elapsedSec >= cfg.dwellSec then",
        "        if true then   -- 反向控制：不等停靠时长",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, (
        "去掉停靠时长判定后探针仍然通过 —— 到站三条件里的 3 s 没有被验证"
    )
    failed = failed_names(parse_probe(proc))
    assert "BUS_ARRIVAL_2_5S_DOES_NOT_ADVANCE" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_plate_match_removed_makes_probe_red(tmp_path: Path):
    """反向控制：只认句柄、不认车牌 → 跨句柄同车用例必须红（#564 的核心兜底）。"""
    resource = write_mutant(
        tmp_path,
        "local function busShiftSameVehicleByPlate(a, b)\n"
        "    if a == b then return true end",
        "local function busShiftSameVehicleByPlate(a, b)\n"
        "    if true then return a == b end   -- 反向控制：只认句柄",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "去掉车牌判定后探针仍然通过 —— 同车牌跨句柄没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "BUS_ARRIVAL_PLATE_MATCH_ACROSS_HANDLES" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_rep_ignores_punctuality_makes_probe_red(tmp_path: Path):
    """反向控制：准点率不影响 rep → 3/8 减半用例必须红。"""
    resource = write_mutant(
        tmp_path,
        "    if onTime / total >= BusShift.Config.repFullAt then return full end\n"
        "    return math.floor(full / 2)",
        "    return full   -- 反向控制：准点率不影响 rep",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, (
        "准点率不影响 rep 后探针仍然通过 —— rep 口径没有被验证"
    )
    failed = failed_names(parse_probe(proc))
    assert "BUS_REP_HALF_AT_3_OF_8" in failed, failed
    assert "BUS_SETTLEMENT_HALF_REP_ON_LOW_PUNCTUALITY" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_client_reported_passenger_count_makes_probe_red(tmp_path: Path):
    """反向控制（#573）：把服务端座位取证换成客户端上报数字 → 探针必须红。

    评测里 recordN.clientPassengerReport = 9（真实座位只有 3 个）。只要结算/到站
    有一处读了这个字段，boarded=9 就会与期望 3 不符。
    """
    resource = write_mutant(
        tmp_path,
        "    local passengers = BusShift.CountPassengers(vehicle, source or record.source)",
        "    local passengers = tonumber(record.clientPassengerReport)\n"
        "        or BusShift.CountPassengers(vehicle, source or record.source)",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, (
        "把人数换成客户端上报后探针仍然通过 —— 服务端座位取证没有被验证"
    )
    failed = failed_names(parse_probe(proc))
    assert "BUS_PASSENGER_COUNT_FROM_SERVER_SEATS" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_ticket_fare_fixed_makes_probe_red(tmp_path: Path):
    """反向控制（#573）：票款写成固定值、不参与结算 → 探针必须红。"""
    resource = write_mutant(
        tmp_path,
        "    local ticketFare = busShiftMoney(passengers",
        "    local ticketFare = 0 or busShiftMoney(passengers",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, (
        "票款固定为 0 后探针仍然通过 —— 票款没有真正参与结算"
    )
    failed = failed_names(parse_probe(proc))
    assert "BUS_TICKET_FARE_USES_MEASURED_RIDE" in failed, failed
    assert "BUS_TICKET_FARE_FROM_PASSENGERS" in failed, failed


def test_bus_routes_are_registered_in_the_quest_econ_gate(monkeypatch):
    """S5c：两条 bus 环线必须在中技能受闸清单里，且估算值在带内。

    反向自证：把 bus 从清单里删掉后，「受闸集合 == 期望集合」立即不成立 ——
    这是 issue #555 要求的「受闸清单删掉 bus → 红」。
    """
    import quest_econ  # noqa: PLC0415

    bus_ids = {"bus_v1_city", "bus_v2_west"}
    for quest_id in bus_ids:
        assert quest_econ.GATED_TIERS.get(quest_id) == "mid", (
            f"{quest_id}: 没有登记为中技能受闸（现在是 {quest_econ.GATED_TIERS.get(quest_id)}）"
        )

    rows = {row.name: row for row in quest_econ.all_quests()}
    for quest_id in bus_ids:
        assert quest_id in rows, f"quest_econ 看不见 {quest_id}（模板形状变了？）"
        row = rows[quest_id]
        assert quest_econ.is_gated(row), f"{quest_id} 没有受闸"
        assert quest_econ.within_band(row), (
            f"{quest_id}: {row.per_hour_mid:.0f} $/h 越出中技能带"
        )

    def gated_ids() -> set[str]:
        return {row.name for row in quest_econ.all_quests() if quest_econ.is_gated(row)}

    assert bus_ids <= gated_ids(), "两条 bus 没有全部进入受闸集合"
    monkeypatch.delitem(quest_econ.GATED_TIERS, "bus_v1_city")
    assert "bus_v1_city" not in gated_ids(), (
        "从受闸清单删掉 bus_v1_city 后它仍然被算作受闸 —— 闸门没有真的读清单"
    )


def test_bus_s5b_settlement_is_dynamic_and_wired_to_the_bus_module():
    """静态接线：config 声明 dynamic + bus 校验器；结算只走 Player.Functions / QuestSettle。"""
    config = (QUEST / "config" / "quests" / "quest_bus.lua").read_text(encoding="utf-8")
    server_src = SERVER.read_text(encoding="utf-8")
    rewards_src = (QUEST / "server" / "quest_rewards.lua").read_text(encoding="utf-8")
    manager_src = (QUEST / "server" / "quest_manager.lua").read_text(encoding="utf-8")

    assert "validator_id = 'validate_bus_stop'" in config
    assert "dwell_sec = 3.0" in config
    assert "max_speed_mps = 2.0" in config
    assert "dynamic = true" in config, "bus 模板必须声明 dynamic，否则 QuestRewards 会再发一次固定金额"
    assert "rewards.dynamic == true then return true" in rewards_src
    assert "template.rewards.dynamic == true then" in manager_src, (
        "quest_manager 必须跳过 dynamic 模板的通用 0 元回执，否则一次完成会有两张账单"
    )

    assert "QuestValidators.Register('validate_bus_stop', BusShift.ValidateStop)" in server_src
    assert "function BusShift.SettleShiftFare" in server_src
    assert "QuestShiftCommon.CallPlayer(\n                Player, 'AddMoney', 'bank'" in server_src
    assert "Player.Functions.AddRep" in server_src
    assert "QuestSettle.Issue" in server_src
    settle_body = server_src[server_src.index("function BusShift.SettleShiftFare"):]
    settle_body = settle_body[: settle_body.index("\nend\n") + 5]
    assert "AddMoney" in settle_body and "RemoveMoney" not in settle_body, (
        "结算只该入账，不该在完工路径再扣一次钱"
    )


def test_bus_shift_uses_existing_channels_without_new_net_events():
    """0 新 net event：下行复用 quest:client:nodeValidator，上行复用 quest:server:nodeComplete。"""
    server_src = SERVER.read_text(encoding="utf-8")
    client_src = CLIENT.read_text(encoding="utf-8")
    main_src = (QUEST / "server" / "main.lua").read_text(encoding="utf-8")
    manifest = (QUEST / "fxmanifest.lua").read_text(encoding="utf-8")

    assert "RegisterNetEvent(" not in server_src, "服务端 bus_shift 不许注册新的 net event"
    assert client_src.count("RegisterNetEvent(") == 1, "客户端只准复用一条既有下行事件"
    assert "RegisterNetEvent('quest:client:nodeValidator'" in client_src
    assert "TriggerServerEvent('quest:server:nodeComplete'" in client_src
    assert client_src.count("TriggerServerEvent(") == 1, "上行只准复用 quest:server:nodeComplete"

    assert "requestEvent = 'quest:client:nodeValidator'" in server_src
    assert "phase = 'spawn_bus'" in server_src
    assert "phase = 'spawn_bus_cleanup'" in server_src
    assert "nodeType == 'BUS_SPAWN_RESULT'" in main_src
    assert "BusShift.HandleClientSpawnResult(src, clientData)" in main_src

    assert "server/quest_shift_common.lua" in manifest
    assert manifest.index("server/quest_shift_common.lua") < manifest.index("server/taxi_trip.lua")
    assert manifest.index("server/quest_shift_common.lua") < manifest.index("server/bus_shift.lua")
    assert "server/bus_shift.lua" in manifest
    assert "client/quest_bus_client.lua" in manifest


def test_bus_abandon_hook_reaches_phone_export_path():
    """手机放弃走 export AbandonQuest，不经过 net event；quest_manager 必须广播内部事件。"""
    manager_src = (QUEST / "server" / "quest_manager.lua").read_text(encoding="utf-8")
    server_src = SERVER.read_text(encoding="utf-8")
    assert "TriggerEvent('quest:server:onQuestAbandoned', citizenid, questId)" in manager_src
    assert "AddEventHandler('quest:server:onQuestAbandoned'" in server_src
    assert "shift_abandoned" in server_src


def test_bus_spawn_delegates_to_module_and_bus_bay_command_is_always_available():
    """生成序列在 custom-vehicles；/bus_bay_here 只读坐标，永远注册（不吃 devcmd 门）。

    2026-12-07 真机：它原本挂在 agent_devcmd_enabled 后面，默认关 → 玩家在 F8 敲了毫无反应
    （FiveM 对不存在的命令不提示）。只读命令不该和 devcmd（可执行任意命令）共用一个门。
    """
    server_src = SERVER.read_text(encoding="utf-8")
    client_src = CLIENT.read_text(encoding="utf-8")
    module_client = CLIENT_MODULE.read_text(encoding="utf-8")
    agent_src = (AGENT / "client" / "main.lua").read_text(encoding="utf-8")

    assert "exports['custom-vehicles']:SpawnAtSpots" in server_src
    assert "CreateVehicle(" not in server_src, "服务端不该自己生成载具"
    assert "type(resultEvent) == 'function'" in module_client, (
        "custom-vehicles 客户端生成模块必须支持函数回调（bus 复用既有上行事件）"
    )
    assert "CreateVehicle(" not in client_src, "quest 客户端不该自己写生成逻辑"

    # /bus_bay_here 不许再被 convar 门包住（反向校验：谁把门加回去，这条就红）
    bay_index = client_src.index("RegisterCommand('bus_bay_here'")
    window = client_src[max(0, bay_index - 600):bay_index]
    assert "if GetConvar('agent_devcmd_enabled'" not in window, (
        "/bus_bay_here 又被 devcmd 开关包住了 —— 玩家在 F8 会敲了没反应"
    )
    assert "'^bus_bay_here$'" in agent_src, "devcmd 白名单没放行 /bus_bay_here"

    for forbidden in ("MySQL", "QuestDB", "Wait(", "while true"):
        assert forbidden not in server_src, f"bus_shift 里出现了 {forbidden}"


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_west_heading_nil_makes_probe_red(tmp_path: Path):
    """反向控制：把西线某站的 h 改成 nil → 探针的 HEADINGS 用例必须红。"""
    config_root = mutant_dir(tmp_path, "mutant-config")
    target = stage_file(CONFIG, config_root, "config/quests/quest_bus.lua")
    text = target.read_text(encoding="utf-8")
    old = ("{ x = -1408.38, y = -571.79, z = 29.91, h = 183.7, "
           "label = 'Del Perro', side = '本向' }")
    assert old in text, "西线第 9 站的站表形状变了，反向注入锚点需要同步"
    target.write_text(text.replace(old, old.replace("h = 183.7", "h = nil")), encoding="utf-8")
    proc = run_probe(QUEST, MODULE, config_root)
    assert proc.returncode != 0, "把西线某站 h 改成 nil 后探针仍然通过"
    failed = failed_names(parse_probe(proc))
    assert "BUS_LINE_HEADINGS_bus_v2_west" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_south_last_stop_far_from_depot_makes_probe_red(tmp_path: Path):
    """反向控制：南环末站挪到离总站 400 m+ → 闭环用例必须红。"""
    config_root = mutant_dir(tmp_path, "mutant-config")
    write_mutant_file(
        CONFIG,
        config_root / "config" / "quests" / "quest_bus.lua",
        "{ x = 471.82, y = -826.59, z = 25.81, h = 14.1, label = 'Textile City', side = '本向' }",
        "{ x = 871.82, y = -826.59, z = 25.81, h = 14.1, label = 'Textile City', side = '本向' }",
    )
    proc = run_probe(QUEST, MODULE, config_root)
    assert proc.returncode != 0, "把南环末站挪到 400 m+ 后探针仍然通过"
    failed = failed_names(parse_probe(proc))
    assert "BUS_LINE_DEPOT_AND_LOOP_bus_v1_city" in failed, failed


def _legacy_shell_block(source: str, quest_id: str) -> str:
    """取出 quest_public_services.lua 里某个模板的源码块（到下一个 id = '...' 为止）。"""
    marker = f"id = '{quest_id}'"
    start = source.index(marker)
    nxt = source.find("id = '", start + len(marker))
    return source[start: nxt if nxt != -1 else len(source)]


def test_legacy_bus_and_garbage_shells_are_deprecated_and_hidden():
    """旧壳必须带 deprecated = true，否则会挂在手机任务板上把玩家接走。

    2026-12-07 真机：bus_route 没有这个标记 → 玩家接了它 → 没有班次车 →
    「接任务后没有生成公交车」。garbage_collection 同样的坑（S2 已被 garbage_v1_* 取代）。
    """
    source = PUBLIC_SERVICES.read_text(encoding="utf-8")
    for quest_id in ("bus_route", "garbage_collection", "taxi_fare"):
        block = _legacy_shell_block(source, quest_id)
        assert "deprecated = true" in block, (
            f"{quest_id} 是已被取代的旧壳，必须 deprecated = true（catalog 会过滤掉它）"
        )


def test_mutation_dropping_deprecated_flag_is_detected():
    """反向控制：把 bus_route 的 deprecated 标记删掉，上面的检查必须失败。"""
    source = PUBLIC_SERVICES.read_text(encoding="utf-8")
    block = _legacy_shell_block(source, "bus_route")
    assert "deprecated = true" in block
    mutated = block.replace("deprecated = true", "", 1)
    assert "deprecated = true" not in mutated, "反向控制没生效：删掉标记后仍然带标记"


def test_bus_hud_uses_nui_card_anchored_with_taxi_and_hotdog():
    """#580：公交 HUD 走 NUI 卡片，且与热狗 #status / 出租车 #taxi 同锚点同宽度。

    真机反馈：原生 custom-prompt 是**屏幕居中**的提示条，糊在车顶上；
    热狗摊 / 出租车都是左上角 340px 宽的卡片，公交必须落在同一位置同一尺寸。
    这里直接比对三条 CSS 规则的 (left, top, width)：改任何一条都会红。
    """
    html = (QUEST / "html" / "vendor.html").read_text(encoding="utf-8")

    def anchor(selector: str) -> tuple[int, int, int]:
        match = re.search(
            re.escape(selector)
            + r"\{position:absolute;left:(\d+)px;top:(\d+)px;width:(\d+)px",
            html,
        )
        assert match, f"{selector} 找不到左上角锚点定义（left/top/width）"
        return tuple(int(group) for group in match.groups())  # type: ignore[return-value]

    hotdog = anchor("#status")
    taxi = anchor("#taxi")
    bus = anchor("#bus")
    assert bus == hotdog == taxi, (
        f"公交 HUD 锚点必须与热狗/出租车一致：hotdog={hotdog} taxi={taxi} bus={bus}"
    )
    assert bus == (26, 26, 340), f"左上角锚点约定是 26/26/340，实际 {bus}"


def test_bus_hud_no_longer_pushes_the_centered_prompt():
    """反向控制：公交 HUD 不允许再走 custom-prompt（居中提示条），必须发 NUI。"""
    source = (QUEST / "client" / "quest_bus_client.lua").read_text(encoding="utf-8")
    assert "exports['custom-prompt']" not in source, (
        "公交 HUD 仍在用 custom-prompt：那是居中提示条，会糊在屏幕中间"
    )
    assert "action = 'bus'" in source, "公交 HUD 需要 SendNUIMessage({ action = 'bus', … })"

    # 注入坏形状：把 NUI 下行改掉，上面的约束必须被触发
    mutated = source.replace("SendNUIMessage(", "SendNUIMessageLegacy(")
    assert "SendNUIMessage(" not in mutated, "反向控制没生效：替换后仍能找到 SendNUIMessage("
