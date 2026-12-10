"""出租车班次（#522 / #526 跟进）—— 报到发车、固定车位、职业锁放开、失败可见。

判据（最终实现：生成逻辑收进 custom-vehicles 的 SpawnAtSpots 模块）：
1. 报到推进 → 服务端选固定车位并单播 ``taxi:client:state``（phase=spawn_taxi）；
   客户端回报后登记 1 次 + 临时钥匙 + ``[taxi] 发车 车位=<n>``；重复报到不请求第二辆（幂等）；
2. 客户端回报失败 / 20 s 无回报 / 15 s 内服务端看不到实体 →
   ``[taxi] 发车失败 原因=…`` + 玩家通知；删掉这行日志探针必须红；
   等待期间每轮都打「第 N 轮 / netId 解析 / 车牌命中」，超时按车牌清理并给客户端发 cleanup；
3. 固定车位：服务端按顺序挑第一个空的（服务端可见载具 + 3.5 m），全占 → ``all_spots_busy``；
   服务端复验实体距所选车位 ≤ 8 m（12 m 必须拒绝）；
4. netId 解析不到时按车牌（去尾空格）兜底；
5. ``IsDriverOnShift``：活跃 taxi_shift + 已发车（或人在车里）→ true；任务不在 → false；
   **职业是 miner 也必须 true**（``SHIFT_MINER_JOB_STILL_ON_SHIFT``）；
6. ``StartNpcShift`` 重试 5 次耗尽 → 一行 ``[taxi] 班次未启动 cid=**xxxx 原因=…``
   + 一条 ``QBCore:Notify``；删掉这行日志探针必须红。

探针：
* fixtures/taxi_shift_probe.lua **真加载** server/taxi_trip.lua +
  custom-vehicles/server/spawn_at_spots.lua，只桩 FiveM 原生与 entity-registry；
* fixtures/taxi_cab_bay_probe.lua 用标记块真跑服务端车位选择；
* fixtures/vehicle_spawn_client_probe.lua 真加载客户端生成序列（SetNetworkIdCanMigrate）。
骨架（读源码 / 断言 / JSON / 桩）统一走 fixtures/probe_lib.lua（#515）。
"""

from __future__ import annotations

from functools import partial
from pathlib import Path

import pytest

from lua_probe import BASE, LUA, assert_probe_ok, failed_names, parse_probe, prepare_mutant, run_probe_process  # noqa: E501

QUEST = BASE / "resources" / "[custom]" / "custom-quest"
MODULE = BASE / "resources" / "[custom]" / "custom-vehicles"
SOURCE = QUEST / "server" / "taxi_trip.lua"
COMMON = QUEST / "server" / "quest_shift_common.lua"
CLIENT = QUEST / "client" / "quest_taxi_client.lua"
FSM = QUEST / "client" / "quest_npc_fsm.lua"
SERVER_MODULE = MODULE / "server" / "spawn_at_spots.lua"
CLIENT_MODULE = MODULE / "client" / "spawn_at_spots.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "taxi_shift_probe.lua"
SPOT_PROBE = Path(__file__).resolve().parent / "fixtures" / "taxi_cab_bay_probe.lua"
CLIENT_PROBE = Path(__file__).resolve().parent / "fixtures" / "vehicle_spawn_client_probe.lua"


#: 探针同时读 server 与 client 的纯函数块（#531/#532），临时资源目录必须原样带齐。
TAXI_RESOURCE_FILES = (
    (COMMON, "server/quest_shift_common.lua"),
    (SOURCE, "server/taxi_trip.lua"),
    (CLIENT, "client/quest_taxi_client.lua"),
    # #573：NPC 状态机已抽到共享文件，探针从那里抽块真跑。
    (FSM, "client/quest_npc_fsm.lua"),
)

run_probe = partial(run_probe_process, PROBE)
run_spot_probe = partial(run_probe_process, SPOT_PROBE)
run_client_probe = partial(run_probe_process, CLIENT_PROBE)


def write_mutant(tmp_path: Path, old: str, new: str) -> Path:
    """把 taxi_trip.lua 的某个形状替换掉，放进临时资源目录重跑探针。"""
    return prepare_mutant(
        tmp_path, TAXI_RESOURCE_FILES, SOURCE, "server/taxi_trip.lua", old, new
    )


def write_client_mutant(tmp_path: Path, old: str, new: str) -> Path:
    """把 quest_taxi_client.lua 的某个形状替换掉，服务端文件保持原样。"""
    return prepare_mutant(
        tmp_path, TAXI_RESOURCE_FILES, CLIENT, "client/quest_taxi_client.lua", old, new
    )


def write_fsm_mutant(tmp_path: Path, old: str, new: str) -> Path:
    """把共享 NPC 状态机（#573 抽出）的某个形状替换掉。"""
    return prepare_mutant(
        tmp_path, TAXI_RESOURCE_FILES, FSM, "client/quest_npc_fsm.lua", old, new
    )


def write_module_mutant(tmp_path: Path, relative: str, old: str, new: str) -> Path:
    """把 custom-vehicles 的某个文件替换掉，放进临时模块目录重跑探针。"""
    return prepare_mutant(
        tmp_path, (), MODULE / relative, relative, old, new, name="mutant-module"
    )


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4；缺它就只能跑静态断言")
def test_taxi_shift_probe_invariants_hold():
    data = assert_probe_ok(run_probe(QUEST, MODULE, QUEST))
    # 防止断言名改名后套件静默变空。
    names = {row["name"] for row in data["results"]}
    assert {
        "SHIFT_REPORT_REQUESTS_CLIENT_SPAWN",
        "SHIFT_SPAWN_REQUEST_USES_DEPOT",
        "SHIFT_SPAWN_REQUEST_HAS_CAB_BAYS",
        "SHIFT_CLIENT_SPAWN_COMPLETES",
        "SHIFT_SPAWN_ENTITY_REGISTERED_ONCE",
        "SHIFT_SPAWN_REGISTRY_POLICY_ON_QUEST_END",
        "SHIFT_SPAWN_KEYS_GIVEN",
        "SHIFT_SPAWN_LOG_LINE",
        "SHIFT_SPAWN_WAIT_LOG_ROUNDS",
        "SHIFT_SPAWN_NEAR_BAY_ACCEPTED",
        "SHIFT_SPAWN_SERVER_PICKS_FIRST_FREE",
        "SHIFT_SPAWN_FAR_BAY_REJECTED",
        "SHIFT_SPAWN_ALL_SPOTS_BUSY",
        "SHIFT_SPAWN_NET_SYNC_TIMEOUT",
        "SHIFT_SPAWN_TIMEOUT_CLEANUP_REQUEST",
        "SHIFT_SPAWN_PLATE_FALLBACK",
        "SHIFT_REPORT_IDEMPOTENT_NO_SECOND_TAXI",
        "SHIFT_DUPLICATE_CLIENT_REPORT_IGNORED",
        "SHIFT_MINER_JOB_STILL_ON_SHIFT",
        "SHIFT_NO_ACTIVE_QUEST_IS_OFF_SHIFT",
        "SHIFT_IN_VEHICLE_WITHOUT_SPAWN_IS_ON_SHIFT",
        "SHIFT_ACTIVE_NO_VEHICLE_REASON",
        "SHIFT_START_FAILURE_LOG",
        "SHIFT_START_FAILURE_NOTIFY",
        "SHIFT_START_FAILURE_NO_VEHICLE_LOG",
        "SHIFT_START_FAILURE_NO_PLAYER_LOG",
        "SHIFT_RELEASE_RECYCLES_REGISTERED_ENTITY",
        "SHIFT_SPAWN_FAILURE_LOG",
        "SHIFT_SPAWN_FAILURE_NOTIFY",
        "SHIFT_CLIENT_TIMEOUT_LOG",
        "SHIFT_CLIENT_TIMEOUT_NOTIFY",
        # #531：NPC 四段状态机 + 下车（真跑客户端纯函数块）
        "NPC_FSM_SPAWN_WALK_BOARD_SEATED",
        "NPC_FSM_WALK_TIMEOUT_RETRY_ONCE",
        "NPC_FSM_RETRY_THEN_CANCEL",
        "NPC_FSM_BOARD_TIMEOUT_RETRY_ONCE",
        "NPC_FSM_VEHICLE_GONE_BACK_TO_WAIT",
        "NPC_ALIGHT_OK_WITHIN_2S",
        "NPC_ALIGHT_TIMEOUT_DELETES",
        # S5a：模板缺失时的押金兜底必须钉住
        "SHIFT_CONFIG_DEPOSIT_IS_200",
        # #548：重复报到保留 netId / 重建记录合并写 / 回收日志对得上发车 netId
        "SHIFT_REPEAT_REPORT_PRESERVES_NETID",
        "SHIFT_RESPAWN_MERGES_NETID",
        "SHIFT_REPEAT_REPORT_RECYCLE_NETID",
        # #549：too_far 等待不计时；接客半径服务端下发
        "NPC_PICKUP_RADIUS_PINNED",
        "NPC_FSM_TOO_FAR_WAITS_THEN_BOARDS",
        # #550：常量钉住 + 行为边界
        "NPC_FSM_CONSTANTS_PINNED",
        "TAXI_CONFIG_CONSTANTS_PINNED",
        "NPC_FSM_WALK_TIMEOUT_BOUNDARY",
        "NPC_FSM_BOARD_TIMEOUT_BOUNDARY",
        "NPC_ALIGHT_TIMEOUT_BOUNDARY",
        "NPC_MAX_PLAUSIBLE_MPS_BOUNDARY",
        "NPC_DETOUR_FACTOR_BOUNDARY",
        "NPC_EARLY_BONUS_MULTIPLIER",
        "NPC_FARE_CAP_400_BEHAVIOR",
        "SHIFT_MAX_MINUTES_BEHAVIOR",
        # #551：结算字段 / 账单映射 / 160 字符折行
        "NPC_SETTLEMENT_LOG_NORMAL_NONE",
        "NPC_SETTLEMENT_LOG_MAPS_TO_BILL_ROWS",
        "NPC_SETTLEMENT_LOG_WRAPS_160",
        # #532：HUD 数字格式（与热狗 FormatRentRemaining 同一套 Lua 格式化）
        "TAXI_FORMAT_FARE",
        "TAXI_FORMAT_TRIP_TIME",
        "TAXI_FORMAT_DISTANCE",
    } <= names


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_removing_timeout_retry_makes_probe_red(tmp_path: Path):
    """反向控制（#531）：关掉「超时退回上一段重试一次」后，重试用例必须红。"""
    resource = write_fsm_mutant(
        tmp_path,
        "    if fsm.retryUsed == true then\n"
        "        fsm.state = 'cancelled'\n"
        "        fsm.walkDeadline = nil\n"
        "        fsm.boardDeadline = nil\n"
        "        return 'cancel'\n"
        "    end",
        "    if true then\n"
        "        fsm.state = 'cancelled'\n"
        "        fsm.walkDeadline = nil\n"
        "        fsm.boardDeadline = nil\n"
        "        return 'cancel'\n"
        "    end",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "关掉超时重试后探针仍然通过 —— 重试一次没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "NPC_FSM_WALK_TIMEOUT_RETRY_ONCE" in failed, failed
    assert "NPC_FSM_BOARD_TIMEOUT_RETRY_ONCE" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_removing_shift_start_failure_log_makes_probe_red(tmp_path: Path):
    """删掉 `班次未启动` 这行日志后，失败可见用例必须红（issue #522 第 3 条）。"""
    resource = write_mutant(
        tmp_path,
        "        print(('[taxi] 班次未启动 cid=%s 原因=%s'):format(\n"
        "            maskCitizenid(citizenid), lastReason))",
        "        -- 班次未启动日志已删除（反向控制）",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "删掉失败日志后探针仍然通过 —— 「失败可见」没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "SHIFT_START_FAILURE_LOG" in failed, failed
    assert "SHIFT_START_FAILURE_NO_VEHICLE_LOG" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_readding_job_lock_breaks_the_miner_regression(tmp_path: Path):
    """把旧的 `job.name == 'taxi'` 锁加回 IsDriverOnShift，miner 回归用例必须红。"""
    resource = write_mutant(
        tmp_path,
        "function TaxiTrip.IsDriverOnShift(source)\n"
        "    local Player = getPlayer(source)\n"
        "    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end\n"
        "    local citizenid = Player.PlayerData.citizenid\n"
        "    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'no_citizenid' end",
        "function TaxiTrip.IsDriverOnShift(source)\n"
        "    local Player = getPlayer(source)\n"
        "    if not Player or type(Player.PlayerData) ~= 'table' then return false, 'no_player' end\n"
        "    local citizenid = Player.PlayerData.citizenid\n"
        "    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'no_citizenid' end\n"
        "    local job = Player.PlayerData.job\n"
        "    if type(job) ~= 'table' or job.name ~= 'taxi' then return false, 'not_taxi' end",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "重新加回职业锁后探针仍然通过 —— miner 回归用例没有在验证任何东西"
    failed = failed_names(parse_probe(proc))
    assert "SHIFT_MINER_JOB_STILL_ON_SHIFT" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_removing_spawn_idempotency_guard_makes_probe_red(tmp_path: Path):
    """拆掉「已发车」判断后，重复推进会请求第二辆，幂等用例必须红。"""
    resource = write_mutant(
        tmp_path,
        "    if type(existing) == 'table' and (existing.pending == true or shiftVehicleAlive(existing)) then",
        "    if false then",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "拆掉幂等判断后探针仍然通过 —— 重复推进没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "SHIFT_REPORT_IDEMPOTENT_NO_SECOND_TAXI" in failed, failed


def shift_spawn_problems(quest_client_src: str, module_client_src: str) -> list[str]:
    """班次发车的必需接线：quest 只做委托，生成序列在 custom-vehicles。"""
    quest_required = (
        "exports['custom-vehicles']:SpawnAtSpots",
        "taxi:server:shiftSpawnResult",
        "spawn_taxi",
    )
    module_required = (
        "CreateVehicle(model",   # 用带参数的形状，避免注释里的 CreateVehicle(...) 蒙混过关
        "NetworkGetNetworkIdFromEntity",
        "SetNetworkIdCanMigrate",
        "SetVehicleHasBeenOwnedByPlayer",
        "SetVehicleNeedsToBeHotwired",
        "SetVehicleFuelLevel",
        "TriggerServerEvent",
        "DespawnSpawned",
    )
    problems = [token for token in quest_required if token not in quest_client_src]
    problems += [f"module:{token}" for token in module_required if token not in module_client_src]
    # 反向：quest 客户端如果再自己写一套生成，必须被抓出来。
    if "CreateVehicle(" in quest_client_src:
        problems.append("quest client 又自己写生成逻辑（CreateVehicle）")
    return problems


def test_shift_spawn_delegates_to_module_and_reuses_state_channel():
    """下行复用 taxi:client:state，生成序列在 custom-vehicles（不新增 net event）。"""
    client_src = CLIENT.read_text(encoding="utf-8")
    module_src = CLIENT_MODULE.read_text(encoding="utf-8")
    problems = shift_spawn_problems(client_src, module_src)
    assert not problems, "班次发车接线缺少：" + ", ".join(problems)
    assert "RegisterNetEvent('taxi:client:state'" in client_src
    assert "quest:client:taxiSpawn" not in client_src, (
        "新增了下行 net event —— #526 要求复用 taxi:client:state，省掉 allowlist/鉴权面")
    assert client_src.count("RegisterNetEvent(") == 2, "客户端 net event 数变了"
    # #526 跟进：不再在车行附近随机找路口节点，也不再自己挑车位。
    assert "GetNthClosestVehicleNode" not in client_src, (
        "又出现随机路口节点生成了 —— 真机上就是「随机出现在附近」")
    assert "FindShiftRoadSpot" not in client_src, "旧的随机找点函数还在"
    assert "pickClearCabBay" not in client_src, "quest 客户端还在自己挑车位"
    # 反向：删掉模块客户端的 CreateVehicle 后，同一判定必须报错。
    broken = module_src.replace("CreateVehicle(model", "CreateVehicleRemoved(model", 1)
    assert "module:CreateVehicle(model" in shift_spawn_problems(client_src, broken), (
        "CreateVehicle 删除后判定仍然通过 —— 客户端生成没有被验证")


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_vehicle_spawn_client_probe_invariants_hold():
    data = assert_probe_ok(run_client_probe(MODULE), "客户端生成探针")
    names = {row["name"] for row in data["results"]}
    assert {
        "VEHICLE_SPAWN_CREATE_ARGS",
        "VEHICLE_SPAWN_CAN_MIGRATE",
        "VEHICLE_SPAWN_OWNS_VEHICLE",
        "VEHICLE_SPAWN_NOT_HOTWIRE",
        "VEHICLE_SPAWN_FUEL_FULL",
        "VEHICLE_SPAWN_PLATE_WRITTEN",
        "VEHICLE_SPAWN_REPORTS_RESULT",
        "VEHICLE_SPAWN_MODEL_UNLOADED",
        "VEHICLE_SPAWN_DESPAWN_BY_PLATE",
        "VEHICLE_SPAWN_TIMEOUT_DELETES",
        "VEHICLE_SPAWN_TIMEOUT_REPORTS",
        "VEHICLE_SPAWN_MODEL_TIMEOUT",
    } <= names


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_removing_set_network_id_can_migrate_makes_probe_red(tmp_path: Path):
    """去掉 SetNetworkIdCanMigrate 后，客户端生成探针必须红（真机 entity_missing 的教训）。"""
    module = write_module_mutant(
        tmp_path,
        "client/spawn_at_spots.lua",
        "            pcall(SetNetworkIdCanMigrate, netId, true)",
        "            -- SetNetworkIdCanMigrate 已删除（反向控制）",
    )
    proc = run_client_probe(module)
    assert proc.returncode != 0, "去掉 SetNetworkIdCanMigrate 后探针仍然通过 —— 迁移登记没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "VEHICLE_SPAWN_CAN_MIGRATE" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_plate_trim_removed_makes_probe_red(tmp_path: Path):
    """车牌比对不去尾空格后，netId 解析不到的兜底用例必须红。"""
    module = write_module_mutant(
        tmp_path,
        "server/spawn_at_spots.lua",
        "    local trimmed = text:match('^%s*(.-)%s*$')",
        "    local trimmed = text",
    )
    proc = run_probe(QUEST, module, QUEST)
    assert proc.returncode != 0, "去掉车牌去空格后探针仍然通过 —— 车牌兜底没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "SHIFT_SPAWN_PLATE_FALLBACK" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_cab_bay_picker_prefers_first_clear():
    """固定车位：4 个车位、第 1 个被占 → 选第 2 个；全占 → all_spots_busy。"""
    proc = run_spot_probe(MODULE)
    assert proc.returncode == 0, f"车位探针失败：\n{proc.stdout}\n{proc.stderr}"
    data = parse_probe(proc)
    names = {row["name"] for row in data["results"]}
    assert {
        "CAB_BAY_NO_CONFIG_REASON",
        "CAB_BAY_FIRST_CLEAR",
        "CAB_BAY_SKIPS_OCCUPIED",
        "CAB_BAY_POINT_CLEAR_RESPECTED",
        "CAB_BAY_ALL_OCCUPIED",
        "CAB_BAY_MALFORMED_ENTRY_SKIPPED",
    } <= names


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_occupied_bay_is_not_skipped(tmp_path: Path):
    """把服务端占用判断改成恒假后，第 1 个车位被占仍会选它 —— 用例必须红。"""
    module = write_module_mutant(
        tmp_path,
        "server/spawn_at_spots.lua",
        "        if okCoords and coords and spawnPointDistance(coords, spot) < limit then",
        "        if false then",
    )
    proc = run_spot_probe(module)
    assert proc.returncode != 0, "拆掉占用判断后车位探针仍然通过 —— 占用检测没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "CAB_BAY_SKIPS_OCCUPIED" in failed, failed
    assert "CAB_BAY_ALL_OCCUPIED" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_all_occupied_reason_is_all_spots_busy(tmp_path: Path):
    """全占满的原因被改名后，调用方就拿不到 all_spots_busy —— 用例必须红。"""
    module = write_module_mutant(
        tmp_path,
        "server/spawn_at_spots.lua",
        "    return nil, 'all_spots_busy'",
        "    return nil, 'blocked'",
    )
    proc = run_spot_probe(module)
    assert proc.returncode != 0, "改掉 all_spots_busy 后车位探针仍然通过 —— 失败原因没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "CAB_BAY_ALL_OCCUPIED" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_bay_radius_back_to_40m_makes_probe_red(tmp_path: Path):
    """把「距车位 ≤ 8 m」放宽回 40 m 后，12 m 外的实体也能过 —— 复验用例必须红。"""
    resource = write_mutant(tmp_path, "cabBayRadiusM = 8.0,", "cabBayRadiusM = 40.0,")
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "放宽到 40 m 后探针仍然通过 —— 车位复验没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "SHIFT_SPAWN_FAR_BAY_REJECTED" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_removing_bay_index_from_spawn_log_makes_probe_red(tmp_path: Path):
    """把成功日志里的 `车位=<n>` 改名后，日志用例必须红（#526 跟进）。"""
    resource = write_mutant(tmp_path, "车位=%d ", "位置=%d ")
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "改掉车位序号后探针仍然通过 —— 日志字段没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "SHIFT_SPAWN_LOG_LINE" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_removing_spawn_failure_log_makes_probe_red(tmp_path: Path):
    """删掉 `[taxi] 发车失败` 这行日志后，客户端回报失败 / 超时用例必须红（#526）。"""
    resource = write_mutant(
        tmp_path,
        "[taxi] 发车失败",
        "[taxi-disabled] 发车失败",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "删掉发车失败日志后探针仍然通过 —— 「失败可见」没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "SHIFT_SPAWN_FAILURE_LOG" in failed, failed
    assert "SHIFT_CLIENT_TIMEOUT_LOG" in failed, failed


# ---------------------------------------------------------------------------
# #550 反向控制：常量被改掉时探针必须红（只改临时副本，不动真文件）。
# 这几个变异对应 issue 原文的验收：「20000 → 1 必须红」「detour 1.6 → 2.0 必须红」。
# ---------------------------------------------------------------------------

@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_fsm_walk_timeout_constant_makes_probe_red(tmp_path: Path):
    """把 NPC_FSM_WALK_TIMEOUT_MS 从 20000 改成 1 → 常量钉住/边界用例必须红。"""
    resource = write_fsm_mutant(
        tmp_path,
        "local NPC_FSM_WALK_TIMEOUT_MS = 20000",
        "local NPC_FSM_WALK_TIMEOUT_MS = 1",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "常量改成 1 后探针仍然通过 —— #550 的覆盖漏洞回来了"
    failed = failed_names(parse_probe(proc))
    assert "NPC_FSM_CONSTANTS_PINNED" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_detour_factor_constant_makes_probe_red(tmp_path: Path):
    """detourFactorMax 1.6 → 2.0 → 绕路边界/常量钉住必须红。"""
    resource = write_mutant(tmp_path, "detourFactorMax = 1.6,", "detourFactorMax = 2.0,")
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "detourFactorMax 改成 2.0 后探针仍然通过"
    failed = failed_names(parse_probe(proc))
    assert "TAXI_CONFIG_CONSTANTS_PINNED" in failed, failed
    assert "NPC_DETOUR_FACTOR_BOUNDARY" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_max_plausible_mps_constant_makes_probe_red(tmp_path: Path):
    """maxPlausibleMps 80 → 100 → 80/+1 m/s 边界必须红。"""
    resource = write_mutant(tmp_path, "maxPlausibleMps = 80.0,", "maxPlausibleMps = 100.0,")
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "maxPlausibleMps 改成 100 后探针仍然通过"
    failed = failed_names(parse_probe(proc))
    assert "TAXI_CONFIG_CONSTANTS_PINNED" in failed, failed
    assert "NPC_MAX_PLAUSIBLE_MPS_BOUNDARY" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_early_bonus_multiplier_makes_probe_red(tmp_path: Path):
    """earlyTipMultiplier 1.25 → 1.0 → 提前奖励行为用例必须红。"""
    resource = write_mutant(
        tmp_path, "earlyTipMultiplier = 1.25,", "earlyTipMultiplier = 1.0,"
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "earlyTipMultiplier 改成 1.0 后探针仍然通过"
    failed = failed_names(parse_probe(proc))
    assert "TAXI_CONFIG_CONSTANTS_PINNED" in failed, failed
    assert "NPC_EARLY_BONUS_MULTIPLIER" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_fare_cap_constant_makes_probe_red(tmp_path: Path):
    """maxTripTotal 400 → 500 → 单趟上限行为用例必须红。"""
    resource = write_mutant(tmp_path, "maxTripTotal = 400.0,", "maxTripTotal = 500.0,")
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "maxTripTotal 改成 500 后探针仍然通过"
    failed = failed_names(parse_probe(proc))
    assert "TAXI_CONFIG_CONSTANTS_PINNED" in failed, failed
    assert "NPC_FARE_CAP_400_BEHAVIOR" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_too_far_wait_timing_makes_probe_red(tmp_path: Path):
    """#549 反向：忽略 driverArrived（too_far 也走位）→ 30 s 等待用例必须红。"""
    resource = write_fsm_mutant(
        tmp_path,
        "        if flags.driverArrived == true then",
        "        if true then",
    )
    proc = run_probe(resource, MODULE, QUEST)
    assert proc.returncode != 0, "too_far 也启动走位后探针仍然通过 —— 等待语义没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "NPC_FSM_TOO_FAR_WAITS_THEN_BOARDS" in failed, failed
