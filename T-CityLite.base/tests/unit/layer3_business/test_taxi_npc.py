"""出租车 NPC 乘客（#518）—— 单人可玩的系统付钱订单。

判据（issue #518）：
1. 接客校验：7 m 停稳通过 / 9 m 拒绝 / 3 m/s 拒绝；到达 15 m 内停稳；
2. 6 行账单自洽：起步 + 里程 + 等待 + 小费 − 抽成 = 净额；
3. 单趟 $/h 落在 1,200–1,600 —— 用 tools/dev/quest_econ.py 的口径
   （直线距离 × 1.4 绕路 / 15 m/s + 25 s 固定开销）算，不另抄公式；
4. 一单未结束不派下一单；3 分钟未到接客点 → cancelled、不扣钱、taxi rep −5；
5. 反向控制：把 8 m 接客半径改成 80 m、或删掉小费行，探针都必须红。

探针 fixtures/taxi_npc_probe.lua **真加载** server/taxi_trip.lua，只桩 FiveM 原生与钱接口；
骨架（读源码 / 断言 / JSON / 桩）统一用 fixtures/probe_lib.lua（#515 抽的共享实现）。
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from lua_probe import BASE

REPO = BASE.parent
QUEST = BASE / "resources" / "[custom]" / "custom-quest"
SERVER = QUEST / "server" / "taxi_trip.lua"
COMMON = QUEST / "server" / "quest_shift_common.lua"
CLIENT = QUEST / "client" / "quest_taxi_client.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "taxi_npc_probe.lua"
LUA = shutil.which("lua5.4")

sys.path.insert(0, str(REPO / "tools" / "dev"))
import quest_econ  # noqa: E402  # type: ignore[reportMissingImports]


def run_probe(resource_dir: Path = QUEST) -> subprocess.CompletedProcess[str]:
    assert LUA is not None, "需要 lua5.4"
    return subprocess.run(
        [LUA, str(PROBE), str(resource_dir)],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=90,
    )


def parse_probe(proc: subprocess.CompletedProcess[str]) -> dict:
    lines = [line for line in proc.stdout.splitlines() if line.strip().startswith("{")]
    assert lines, f"探针没有输出 JSON：\nstdout={proc.stdout}\nstderr={proc.stderr}"
    return json.loads(lines[-1])


def result_detail(data: dict, name: str) -> str:
    for row in data["results"]:
        if row["name"] == name:
            return row["detail"]
    raise AssertionError(f"探针缺少断言 {name}；实际有：{[r['name'] for r in data['results']]}")


def write_mutant(tmp_path: Path, old: str, new: str) -> Path:
    """把 taxi_trip.lua 的某个形状替换掉，放进临时资源目录重跑探针。"""
    source = SERVER.read_text(encoding="utf-8")
    assert old in source, f"反向注入的目标不存在（代码形状变了）：{old!r}"
    resource = tmp_path / "mutant-resource"
    (resource / "server").mkdir(parents=True)
    shutil.copyfile(COMMON, resource / "server" / COMMON.name)
    (resource / "server" / "taxi_trip.lua").write_text(
        source.replace(old, new, 1), encoding="utf-8"
    )
    return resource


def net_from(detail: str) -> float:
    match = re.search(r"net=([\d.]+)", detail)
    assert match, f"探针 detail 里没有 net：{detail!r}"
    return float(match.group(1))


def per_hour(net: float, distance_m: float) -> float:
    """quest_econ 口径：直线距离 × 1.4 / 15 m/s + 25 s 固定开销。"""
    seconds = distance_m * quest_econ.ROAD_FACTOR / quest_econ.SPEED_MPS + quest_econ.OVERHEAD_S
    return net * 3600.0 / seconds


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4；缺它就只能跑静态断言")
def test_taxi_npc_probe_invariants_hold():
    proc = run_probe()
    assert proc.returncode == 0, f"探针失败：\n{proc.stdout}\n{proc.stderr}"
    data = parse_probe(proc)
    assert data["ok"] is True and data["failed"] == 0, (
        "有用例失败：\n"
        + "\n".join(f"  {row['name']}: {row['detail']}" for row in data["results"] if not row["ok"])
    )
    # 防止断言名改名后套件静默变空。
    names = {row["name"] for row in data["results"]}
    assert {
        "NPC_PICKUP_7M_STOPPED_ACCEPTED",
        "NPC_PICKUP_9M_STOPPED_REJECTED",
        "NPC_PICKUP_7M_MOVING_3MPS_REJECTED",
        "NPC_PICKUP_TOO_FAR_NOT_BILLED",
        "NPC_PICKUP_TOO_FAR_LOG",
        "NPC_PICKUP_NO_PASSENGER_NOT_BILLED",
        "NPC_PICKUP_NO_PASSENGER_LOG",
        "NPC_PICKUP_WITH_PASSENGER_STARTS",
        "NPC_GATE_ORDER_CANCELLED_NO_PAY",
        "NPC_FARE_SIX_ROWS",
        "NPC_SINGLE_ACTIVE_ORDER",
        "NPC_TIMEOUT_CANCELLED",
        "NPC_TIMEOUT_NO_MONEY",
        "NPC_TIMEOUT_REP_MINUS_5",
        "NPC_LOG_COMPLETE_4_EVENTS",
        "NPC_LOG_FIELDS",
        "NPC_LOG_TIMEOUT_ONE_LINE",
        "NPC_LOG_TIMEOUT_REASON",
        # #534 第 4 条：等待来源要在日志里可区分（接客前 boarding / 接客后 traffic）
        "NPC_WAIT_SOURCE_TRAFFIC_LOG",
        "NPC_WAIT_SOURCE_BOARDING_LOG",
        # #549：接客半径由服务端推送（too_far / boarding 两条等待日志都带来源）
        "NPC_HUD_PICKUP_RADIUS",
        # #551：结算字段 / 账单映射 / 160 字符折行
        "NPC_SETTLEMENT_LOG_WITHIN_160",
        "NPC_SETTLEMENT_FIELDS_MAP_TO_RECEIPT",
    } <= names


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_taxi_npc_single_trip_dollars_per_hour_is_in_band():
    """设计 $/h：单趟净额 ÷ quest_econ 估时必须落在 1,200–1,600。

    6 分钟一单的行程按 quest_econ 口径约 3.6 km（3600 × 1.4 / 15 + 25 ≈ 361 s），
    4 km 是目的地中值附近的代表值；两者都必须进带，否则改小费/里程时闸门先说话。
    """
    data = parse_probe(run_probe())
    assert data["ok"] is True, "探针未全绿，先修实现再看 $/h"

    for name, distance in (("NPC_FARE_3600M", 3600.0), ("NPC_FARE_4000M", 4000.0)):
        rate = per_hour(net_from(result_detail(data, name)), distance)
        assert 1200.0 <= rate <= 1600.0, (
            f"{name}: 净额 {net_from(result_detail(data, name)):.2f} / "
            f"quest_econ 估时 = {rate:.0f} $/h，越出 1,200–1,600 带"
        )


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_pickup_radius_80m_makes_the_probe_red(tmp_path: Path):
    """反向控制：把 8 m 改成 80 m 后，9 m 的接客点会被误放行，探针必须红。"""
    resource = write_mutant(tmp_path, "pickupRadiusM = 8.0", "pickupRadiusM = 80.0")
    proc = run_probe(resource)
    assert proc.returncode != 0, "80 m 接客半径下探针仍然通过 —— 8 m 判据没有被验证"
    data = parse_probe(proc)
    failed = {row["name"] for row in data["results"] if not row["ok"]}
    assert "NPC_PICKUP_9M_STOPPED_REJECTED" in failed, failed
    assert "NPC_CONFIG_DEFAULTS" in failed, "配置闸门也应该同时报 pickupRadiusM 不是 8"


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_removing_tip_row_breaks_the_bill(tmp_path: Path):
    """反向控制：删掉小费行后 6 行账单对不上，探针必须红。"""
    tip_row = (
        "        rows[#rows + 1] = {\n"
        "            id = 'tip',\n"
        "            label = fare.tipBonus and '小费（准时奖励 ×1.25）' or '小费',\n"
        "            amount = fare.tip, kind = 'in',\n"
        "        }\n"
    )
    resource = write_mutant(tmp_path, tip_row, "        -- tip row removed by reverse control\n")
    proc = run_probe(resource)
    assert proc.returncode != 0, "删掉小费行后探针仍然通过 —— 账单自洽没有被验证"
    data = parse_probe(proc)
    failed = {row["name"] for row in data["results"] if not row["ok"]}
    assert "NPC_FARE_SIX_ROWS" in failed, failed
    assert "NPC_FARE_ROWS_SUM_TO_NET" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_allowing_billing_without_npc_passenger_makes_probe_red(tmp_path: Path):
    """反向控制（#531）：拆掉「车内有非玩家乘客才计费」后，反例必须红。"""
    resource = write_mutant(
        tmp_path,
        "local hasPassenger = passengers > 0 or TaxiTrip.Config.npc.requireNpcPassenger ~= true",
        "local hasPassenger = true",
    )
    proc = run_probe(resource)
    assert proc.returncode != 0, "拆掉乘客门闩后探针仍然通过 —— 「NPC 没上车也照算」没有被验证"
    failed = {row["name"] for row in parse_probe(proc)["results"] if not row["ok"]}
    assert "NPC_PICKUP_NO_PASSENGER_NOT_BILLED" in failed, failed
    assert "NPC_PICKUP_NO_PASSENGER_LOG" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_removing_settlement_log_makes_the_probe_red(tmp_path: Path):
    """反向控制：删掉结算日志后，完整一单只剩 3 行，日志用例必须红。"""
    settlement_log = (
        "    logSettlement(kind, logCid, orderId, fare.base, fare.distance, fare.wait,\n"
        "        isNpc and fare.tip or 0, fare.commission, receipt.net,\n"
        "        paid and fare.commission or 0, table.concat(logExtras, ' '))\n"
    )
    resource = write_mutant(
        tmp_path, settlement_log, "    -- settlement log removed by reverse control\n"
    )
    proc = run_probe(resource)
    assert proc.returncode != 0, "删掉结算日志后探针仍然通过 —— 日志用例没有在计数"
    data = parse_probe(proc)
    failed = {row["name"] for row in data["results"] if not row["ok"]}
    assert "NPC_LOG_COMPLETE_4_EVENTS" in failed, failed
    assert "NPC_LOG_FIELDS" in failed, failed


# ---------------------------------------------------------------------------
# 静态契约：net event 数量封顶 / 不新开忙等循环 / 客户端生命周期接线
#
# #526 只允许新增**一条**服务端事件 taxi:server:shiftSpawnResult（客户端生成结果回报，
# 已登记 allowlist 并在 handler 里按 source 自作用域 + pending request 复验）；
# 下行的生成请求复用既有 taxi:client:state，客户端事件数仍为 2。
# ---------------------------------------------------------------------------

def server_surface_problems(server_src: str, client_src: str) -> list[str]:
    problems: list[str] = []
    for event in ("taxi:server:request", "taxi:server:accept", "taxi:server:cancel",
                  "taxi:server:shiftSpawnResult"):
        if f"RegisterNetEvent('{event}'" not in server_src:
            problems.append(f"服务端缺 {event}")
    if server_src.count("RegisterNetEvent(") != 4:
        problems.append("服务端 net event 数量变了（#526 起封顶 4 条）")
    for event in ("taxi:client:state", "taxi:client:offer"):
        if f"RegisterNetEvent('{event}'" not in client_src:
            problems.append(f"客户端缺 {event}")
    if client_src.count("RegisterNetEvent(") != 2:
        problems.append("客户端 net event 数量变了（下行生成请求复用 taxi:client:state，不得新增）")
    for label, text in (("server", server_src), ("client", client_src)):
        code = "\n".join(line.split("--", 1)[0] for line in text.splitlines())
        if "while true" in code:
            problems.append(f"{label} 新增了 while true 循环")
    return problems


def client_lifecycle_problems(client_src: str) -> list[str]:
    required = (
        "data.mode == 'npc'",
        "CreatePed(",
        "SetEntityAsMissionEntity(ped, true, true)",
        "TaskGoToCoordAnyMeans(",
        "TaskEnterVehicle(ped, vehicle, -1, NPC_SEAT_REAR_LEFT, 1.0, 1, 0)",
        "TaskLeaveVehicle(",
        "DeleteEntity(",
        "clear_npc",
    )
    return [token for token in required if token not in client_src]


def test_taxi_npc_does_not_add_net_events_or_busy_loops():
    server_src = SERVER.read_text(encoding="utf-8")
    client_src = CLIENT.read_text(encoding="utf-8")
    assert not server_surface_problems(server_src, client_src)

    # 反向：把服务端事件改名后，同一判定必须报错（防止断言只认字符串存在）。
    broken = server_src.replace(
        "RegisterNetEvent('taxi:server:request'", "RegisterNetEvent('taxi:server:request_removed'", 1
    )
    assert server_surface_problems(broken, client_src), "事件改名后静态判定仍然通过"


def test_taxi_npc_client_lifecycle_is_wired():
    client_src = CLIENT.read_text(encoding="utf-8")
    problems = client_lifecycle_problems(client_src)
    assert not problems, "客户端 NPC 生命周期缺少：" + ", ".join(problems)
    assert "local NPC_SEAT_REAR_LEFT = 1" in client_src, (
        "后座用 seat=1；issue 示例里的 seat=0 是前排乘客位（真实机验收要求后排）"
    )

    # 反向：删掉 CreatePed 后，同一判定必须报错。
    broken = client_src.replace("CreatePed(", "CreatePedRemoved(", 1)
    assert "CreatePed(" in client_lifecycle_problems(broken), "CreatePed 删除后判定仍然通过"


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_settlement_log_field_rename_makes_probe_red(tmp_path: Path):
    """#551 反向：把日志里的 `绕路系数` 改名 → 账单/日志映射必须红。"""
    resource = write_mutant(tmp_path, "绕路系数=%s", "绕路比率=%s")
    proc = run_probe(resource)
    assert proc.returncode != 0, "改掉绕路系数字段名后探针仍然通过 —— 映射没有被验证"
    data = parse_probe(proc)
    failed = {row["name"] for row in data["results"] if not row["ok"]}
    assert "NPC_SETTLEMENT_FIELDS_MAP_TO_RECEIPT" in failed, failed
