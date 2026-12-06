"""公交班次基础设施（S5a / #554）—— 站点贴路网、总站车位、押金/时限/四结局回收。

判据：
1. 站点全部来自 ``config/quests/address_pools.lua``：每站 label 非空、坐标/站名与该池条目
   逐字段一致；6 / 8 站路线必须是 10 站线的前缀（低阶取前 N 个）；
2. 三条路线都有 4 个带朝向的总站车位（DEPOT 30 m 内）、``deposit = 150``、
   ``conditions.max_minutes = 30``；
3. 报到推进 → 复用既有 route stop 通道（``quest:client:nodeValidator`` / phase=spawn_bus）
   请求客户端生成；客户端回报后登记 1 次 + 临时钥匙 + ``[bus] 发车 车位=N 车牌=BUS… 钥匙=ok``；
   重复报到不请求第二辆、不重复收押金；
4. 押金 $150：收取 / 正常交班全退 / 主动放弃退半 / 超时没收 / 掉线全退 / 重启全退；
5. 30 分钟交班时限；四结局都走 registry 回收 + 客户端 ``spawn_bus_cleanup``；
6. 启动孤儿清扫只删 BUS 前缀，一次、不轮询；
7. 发车失败（车位全满 / off_bay / net_sync_timeout / 押金不足）可见且退押金；
8. 0 新 net event：服务端不注册 net event，客户端只监听既有 ``quest:client:nodeValidator``，
   上行复用 ``quest:server:nodeComplete``（nodeType=BUS_SPAWN_RESULT）。

探针：
* fixtures/bus_shift_probe.lua **真加载** server/bus_shift.lua +
  custom-vehicles/server/spawn_at_spots.lua + 真配置，只桩 FiveM 原生与 entity-registry；
* 反向注入两条：关掉押金收取 / 超时改成退全款，探针必须变红。
"""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

import pytest

from lua_probe import BASE

QUEST = BASE / "resources" / "[custom]" / "custom-quest"
MODULE = BASE / "resources" / "[custom]" / "custom-vehicles"
AGENT = BASE / "resources" / "[custom]" / "custom-agent-client"
SERVER = QUEST / "server" / "bus_shift.lua"
COMMON = QUEST / "server" / "quest_shift_common.lua"
CLIENT = QUEST / "client" / "quest_bus_client.lua"
SERVER_MODULE = MODULE / "server" / "spawn_at_spots.lua"
CLIENT_MODULE = MODULE / "client" / "spawn_at_spots.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "bus_shift_probe.lua"
LUA = shutil.which("lua5.4")  # NOSONAR

EXPECTED_CHECKS = {
    "BUS_STOPS_FROM_ADDRESS_POOLS_bus_v1_city",
    "BUS_STOPS_FROM_ADDRESS_POOLS_bus_v1_crosstown",
    "BUS_STOPS_FROM_ADDRESS_POOLS_bus_v1_full",
    "BUS_ROUTES_EXTEND_BY_PREFIX",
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
}


def run_probe(
    resource_dir: Path = QUEST,
    module_dir: Path = MODULE,
    config_dir: Path = QUEST,
) -> subprocess.CompletedProcess[str]:
    assert LUA is not None, "需要 lua5.4"
    return subprocess.run(
        [LUA, str(PROBE), str(resource_dir), str(module_dir), str(config_dir)],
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


def failed_names(data: dict) -> set[str]:
    return {row["name"] for row in data["results"] if not row["ok"]}


def write_mutant(
    tmp_path: Path,
    old: str,
    new: str,
    source_path: Path = SERVER,
) -> Path:
    """把某个服务端文件的形状替换掉，放进临时资源目录重跑探针。

    探针会同时加载 quest_shift_common.lua；临时资源目录必须带上它（原样）。
    """
    source = source_path.read_text(encoding="utf-8")
    assert old in source, f"反向注入的目标不存在（代码形状变了）：{old!r}"
    resource = tmp_path / "mutant-resource"
    (resource / "server").mkdir(parents=True)
    shutil.copyfile(SERVER, resource / "server" / SERVER.name)
    shutil.copyfile(COMMON, resource / "server" / COMMON.name)
    (resource / "server" / source_path.name).write_text(
        source.replace(old, new, 1), encoding="utf-8"
    )
    return resource


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4；缺它就只能跑静态断言")
def test_bus_shift_probe_invariants_hold():
    proc = run_probe()
    assert proc.returncode == 0, f"探针失败：\n{proc.stdout}\n{proc.stderr}"
    data = parse_probe(proc)
    assert data["ok"] is True and data["failed"] == 0, (
        "有用例失败：\n"
        + "\n".join(f"  {row['name']}: {row['detail']}"
                    for row in data["results"] if not row["ok"])
    )
    names = {row["name"] for row in data["results"]}
    assert names == EXPECTED_CHECKS, (
        f"断言集合变了：多 {sorted(names - EXPECTED_CHECKS)}，"
        f"少 {sorted(EXPECTED_CHECKS - names)}"
    )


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
    proc = run_probe(resource)
    assert proc.returncode != 0, "关掉押金收取后探针仍然通过 —— 押金路径没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "BUS_DEPOSIT_CHARGED_ON_SPAWN" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_config_deposit_zero_makes_probe_red(tmp_path: Path):
    """反向控制：模板缺失时的兜底押金改成 0 → 金额钉住用例必须红（真机验收缺口）。"""
    resource = write_mutant(tmp_path, "    deposit = 150,", "    deposit = 0,")
    proc = run_probe(resource)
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
    proc = run_probe(resource)
    assert proc.returncode != 0, "超时改成退押金后探针仍然通过 —— 没收路径没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "BUS_TIMEOUT_DEPOSIT_FORFEITED" in failed, failed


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


def test_bus_spawn_delegates_to_module_and_bus_bay_command_is_gated():
    """生成序列在 custom-vehicles；/bus_bay_here 只在 agent_devcmd_enabled=1 时注册。"""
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

    gate = "if GetConvar('agent_devcmd_enabled', '0') == '1' then"
    assert gate in client_src
    assert client_src.index(gate) < client_src.index("RegisterCommand('bus_bay_here'")
    assert "'^bus_bay_here$'" in agent_src, "devcmd 白名单没放行 /bus_bay_here"

    for forbidden in ("MySQL", "QuestDB", "Wait(", "while true"):
        assert forbidden not in server_src, f"bus_shift 里出现了 {forbidden}"
