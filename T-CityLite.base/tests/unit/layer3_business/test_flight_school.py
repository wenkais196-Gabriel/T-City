"""S9b（#653）—— 航校考试闭环：服务端权威 + 客户端只画。

分五层：

* Lua 探针（fixtures/flight_school_probe.lua）：真加载 core-identity 的考试规则、
  custom-flight-school 的 config 与 server/main.lua，覆盖报名距离/资质/收费、教练机
  与路由桶、服务端采样坐标、通过发照/证据形状、失败原因、取消/断线/资源停止清理。
* 静态契约：服务端没有 net event（没有“客户端上报 passed/坐标”的入口）、客户端
  不调用发照/identity、fxmanifest 从 core-identity 读规则、cfg 启动顺序正确。
* qb-cityhall：pilot 首次申领在 `pilot_exam_required=1` 时扣费前拒绝；
  默认 0 与 held 补卡保持现状（复用 cityhall_probe.lua，真加载 cityhall 源码）。
* service_contracts：identity 的 4 个 Exam 方法已登记且 reviewed。
* 反向注入（实际跑红）：删城市闸门、删距离闸门、删绑定载具检查、把采样坐标改成常量、
  把发照证据删掉。
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
REPO = BASE.parent
RESOURCE = BASE / "resources" / "[custom]" / "custom-flight-school"
IDENTITY = BASE / "resources" / "[system]" / "core-identity"
CITYHALL = BASE / "resources" / "[qb]" / "qb-cityhall"
CONFIG = RESOURCE / "config.lua"
SERVER = RESOURCE / "server" / "main.lua"
CLIENT = RESOURCE / "client" / "main.lua"
MANIFEST = RESOURCE / "fxmanifest.lua"
CUSTOM_CFG = BASE / "configs" / "modules" / "custom.cfg"
CONTRACTS = BASE / "tests" / "architecture" / "service_contracts.json"

FIXTURES = Path(__file__).resolve().parent / "fixtures"
PROBE = FIXTURES / "flight_school_probe.lua"
CITYHALL_PROBE = FIXTURES / "cityhall_probe.lua"

from lua_probe import (  # noqa: E402
    assert_probe_ok,
    failed_names,
    parse_output,
    parse_probe,
    prepare_mutant,
    run_probe_process,
)

REQUIRED_PROBE_CASES = {
    "config_school_values",
    "config_exam_read_from_identity",
    "start_near_unclaimed_ok",
    "start_charges_cash_once",
    "start_calls_identity_with_caller_identity",
    "start_spawns_training_plane",
    "start_isolates_session_bucket",
    "start_puts_player_in_driver_seat",
    "start_payload_is_visual_only",
    "start_rejects_outside_school",
    "start_requires_unclaimed_license",
    "start_refunds_when_exam_start_fails",
    "start_rejects_insufficient_money",
    "start_refunds_when_vehicle_spawn_fails",
    "sample_uses_server_coords",
    "sample_emits_hud",
    "sample_requires_bound_vehicle",
    "sample_cleans_up_on_disconnect",
    "sample_tracks_checkpoint_progress",
    "sample_rate_limited_keeps_session",
    "sample_passed_grants_with_exam_evidence",
    "sample_passed_notifies_success",
    "sample_grant_failure_is_visible",
    "sample_failed_reason_is_propagated",
    "sample_cleans_up_when_identity_session_lost",
    "sweep_samples_every_session",
    "cancel_aborts_and_cleans",
    "cancel_without_session_is_reported",
    "flighttest_command_start_and_cancel",
    "flighttest_command_respects_kill_switch",
    "resource_stop_cleans_every_session",
    "player_dropped_cleans_without_bucket_call",
    "server_registers_no_net_events",
}


@pytest.fixture(scope="module")
def probe_data() -> dict:
    proc = run_probe_process(PROBE, RESOURCE, IDENTITY)
    return assert_probe_ok(proc, "custom-flight-school 探针")


@pytest.fixture(scope="module")
def cityhall_data() -> dict[str, str]:
    proc = run_probe_process(CITYHALL_PROBE, CITYHALL)
    assert proc.returncode == 0, f"cityhall 探针失败：\n{proc.stdout}\n{proc.stderr}"
    data = parse_output(proc.stdout)
    assert "HANDLER_ERROR" not in data, f"cityhall handler 抛错：{data.get('HANDLER_ERROR')}"
    return data


def test_probe_cases_are_all_green(probe_data):
    assert probe_data["ok"] is True and probe_data["failed"] == 0
    names = {row["name"] for row in probe_data["results"]}
    assert REQUIRED_PROBE_CASES <= names, (
        f"探针缺少用例：{sorted(REQUIRED_PROBE_CASES - names)}"
    )


# ---------------------------------------------------------------------------
# core-identity：Bus 4 方法 + 契约登记
# ---------------------------------------------------------------------------

def test_identity_bus_exposes_exam_methods():
    text = (IDENTITY / "server" / "main.lua").read_text(encoding="utf-8")
    for assignment in (
        "ExamStart = IdentityExam.Start",
        "ExamCheckpoint = IdentityExam.Checkpoint",
        "ExamAbort = IdentityExam.Abort",
        "ExamGet = IdentityExam.Get",
    ):
        assert assignment in text, f"core-identity Bus 缺少 {assignment}"


def test_service_contracts_register_exam_methods():
    registry = json.loads(CONTRACTS.read_text(encoding="utf-8"))
    methods = registry["services"]["identity"]["methods"]
    expected_args = {
        "ExamStart": ["source", "citizenid"],
        "ExamCheckpoint": ["sessionId", "x", "y", "z"],
        "ExamAbort": ["sessionId", "reason"],
        "ExamGet": ["sessionId"],
    }
    for method, args in expected_args.items():
        assert method in methods, f"service_contracts.json 缺少 identity.{method}"
        assert methods[method]["args"] == args, (
            f"identity.{method} 形参登记错误：{methods[method]['args']}"
        )
        assert methods[method]["reviewed"] is True, (
            f"identity.{method} 是跨资源入口，必须 reviewed=true"
        )


# ---------------------------------------------------------------------------
# manifest / cfg：规则只有一份，启动顺序正确
# ---------------------------------------------------------------------------

def test_manifest_reads_exam_rules_from_identity():
    manifest = MANIFEST.read_text(encoding="utf-8")
    assert "'@core-identity/config/exam.lua'" in manifest
    assert manifest.index("'@core-identity/config/exam.lua'") < manifest.index("'config.lua'"), (
        "identity 的 exam.lua 必须先于本地 config.lua 加载"
    )
    assert "'server/main.lua'" in manifest and "'client/main.lua'" in manifest
    for dependency in ("'qb-core'", "'core-identity'", "'custom-certificates'"):
        assert dependency in manifest, f"fxmanifest 缺少依赖 {dependency}"


def test_boot_order_starts_identity_and_certificates_before_flight_school():
    sys.path.insert(0, (REPO / "tools" / "dev").as_posix())
    import boot_cfg  # noqa: E402

    sequence = [resource for resource, _module in boot_cfg.startup_sequence()]
    for resource in ("qb-core", "core-identity", "custom-certificates", "custom-flight-school"):
        assert resource in sequence, f"启动序列里没有 {resource}"
    positions = {resource: sequence.index(resource) for resource in sequence}
    assert positions["qb-core"] < positions["core-identity"]
    assert positions["core-identity"] < positions["custom-flight-school"]
    assert positions["custom-certificates"] < positions["custom-flight-school"]

    cfg = CUSTOM_CFG.read_text(encoding="utf-8")
    assert "ensure custom-flight-school" in cfg
    assert cfg.index("ensure custom-certificates") < cfg.index("ensure custom-flight-school")


def test_pilot_exam_required_stays_off_by_default():
    pattern = re.compile(
        r"^\s*setr?\s+pilot_exam_required\s+[\"']?1\b", re.MULTILINE | re.IGNORECASE
    )
    offenders = []
    for path in sorted((BASE / "configs").rglob("*")):
        if path.is_file() and path.suffix in {".cfg", ".example", ".template"}:
            if pattern.search(path.read_text(encoding="utf-8", errors="ignore")):
                offenders.append(path.relative_to(BASE).as_posix())
    template = BASE / "server.cfg.template"
    if template.is_file() and pattern.search(template.read_text(encoding="utf-8", errors="ignore")):
        offenders.append("server.cfg.template")
    assert not offenders, f"默认不允许打开 pilot_exam_required=1：{offenders}"


# ---------------------------------------------------------------------------
# 服务端权威：服务端没有客户端入口；客户端不判定、不发照
# ---------------------------------------------------------------------------

def strip_lua_noise(text: str) -> str:
    text = re.sub(r"--\[(=*)\[.*?\]\1\]", "", text, flags=re.DOTALL)
    return re.sub(r"--[^\n]*", "", text)


def server_net_event_problems(text: str) -> list[str]:
    code = strip_lua_noise(text)
    problems = []
    for match in re.finditer(
        r"\bRegister(?:Net|Server)Event\s*\(\s*['\"]([^'\"]+)['\"]", code
    ):
        problems.append(f"服务端注册了 net event：{match.group(1)}")
    return problems


def client_judgement_problems(text: str) -> list[str]:
    code = strip_lua_noise(text)
    problems = []
    for token in ("GrantLicense", "service_identity_", "ExamCheckpoint", "ExamAbort", "ExamStart"):
        if token in code:
            problems.append(f"客户端出现了判定/发照调用：{token}")
    for match in re.finditer(
        r"RegisterNetEvent\s*\(\s*['\"]([^'\"]+)['\"]", code
    ):
        name = match.group(1)
        if not name.startswith("flight_school:client:"):
            problems.append(f"客户端注册了非 client 事件：{name}")
    return problems


def test_server_has_no_client_input_entrypoint():
    text = SERVER.read_text(encoding="utf-8")
    assert not server_net_event_problems(text), "\n".join(server_net_event_problems(text))
    assert "GetEntityCoords(ped)" in text, "采样坐标必须来自服务端 ped"
    assert "service_identity_ExamCheckpoint(sessionId, x, y, z)" in text
    assert "examCheckpoint(session.exam_id, coords.x, coords.y, coords.z)" in text

    mutated = text + "\nRegisterNetEvent('flight_school:server:passed', function() end)\n"
    assert server_net_event_problems(mutated), "服务端客户端入口没有被静态规则识别"


def test_client_only_draws():
    text = CLIENT.read_text(encoding="utf-8")
    assert not client_judgement_problems(text), "\n".join(client_judgement_problems(text))
    assert "DrawMarker" in text
    assert "SetTextComponentFormat" in text
    for event in (
        "flight_school:client:started",
        "flight_school:client:hud",
        "flight_school:client:finished",
    ):
        assert event in text

    mutated = text + "\nexports['custom-certificates']:GrantLicense(1, 'pilot', 'exam:flight')\n"
    assert client_judgement_problems(mutated), "客户端发照调用没有被静态规则识别"


# ---------------------------------------------------------------------------
# qb-cityhall：pilot 首次申领的考试闸门（默认关闭）
# ---------------------------------------------------------------------------

def test_cityhall_blocks_pilot_first_issue_when_flag_on(cityhall_data):
    assert cityhall_data["CITYHALL_EXAM_FLAG_OFF_UNCLAIMED_ALLOWED"] == "true", (
        "pilot_exam_required=0 时市政厅购买路径被改坏了"
    )
    assert cityhall_data["CITYHALL_EXAM_FLAG_ON_UNCLAIMED_BLOCKED"] == "true", (
        "flag=1 时 pilot 首次申领没有在扣费前被拦"
    )
    assert cityhall_data["CITYHALL_EXAM_FLAG_ON_NOTIFY_HAS_FLIGHT_SCHOOL"] == "true", (
        "拒绝提示没有指向 LSIA 航校考试"
    )
    assert cityhall_data["CITYHALL_EXAM_FLAG_ON_HELD_REISSUE_ALLOWED"] == "true", (
        "held 补卡被考试闸门误拦"
    )
    assert cityhall_data["CITYHALL_EXAM_FLAG_ON_OTHER_CERT_ALLOWED"] == "true", (
        "非 pilot 证件被考试闸门误拦"
    )
    assert cityhall_data["CITYHALL_EXAM_FLAG_ON_REVOKED_STILL_REINSTATE"] == "true", (
        "revoked 仍应在扣费前按 reinstatement 拒绝"
    )


# ---------------------------------------------------------------------------
# 反向注入（实际跑红再还原）
# ---------------------------------------------------------------------------

CITYHALL_FILES = [
    (CITYHALL / "config.lua", "config.lua"),
    (CITYHALL / "server" / "main.lua", "server/main.lua"),
]
FLIGHT_FILES = [
    (CONFIG, "config.lua"),
    (SERVER, "server/main.lua"),
]


def _run_cityhall_mutant(tmp_path: Path, old: str, new: str) -> dict[str, str]:
    root = prepare_mutant(
        tmp_path,
        CITYHALL_FILES,
        mutate_src=CITYHALL / "server" / "main.lua",
        mutate_relative="server/main.lua",
        old=old,
        new=new,
    )
    proc = run_probe_process(CITYHALL_PROBE, root)
    assert proc.returncode == 0, f"变异探针失败：\n{proc.stdout}\n{proc.stderr}"
    data = parse_output(proc.stdout)
    assert "HANDLER_ERROR" not in data, data.get("HANDLER_ERROR")
    return data


def _run_flight_mutant(tmp_path: Path, old: str, new: str) -> dict:
    root = prepare_mutant(
        tmp_path,
        FLIGHT_FILES,
        mutate_src=SERVER,
        mutate_relative="server/main.lua",
        old=old,
        new=new,
    )
    return parse_probe(run_probe_process(PROBE, root, IDENTITY))


def test_reverse_cityhall_exam_gate_removed_is_red(tmp_path):
    data = _run_cityhall_mutant(
        tmp_path,
        old=(
            "        if certType == 'pilot' and licenseStatus == 'unclaimed'\n"
            "            and GetConvarInt('pilot_exam_required', 0) == 1 then"
        ),
        new="        if false then",
    )
    assert data["CITYHALL_EXAM_FLAG_ON_UNCLAIMED_BLOCKED"] == "false", (
        "删掉市政厅考试闸门后探针仍然放行"
    )


def test_reverse_distance_gate_removed_is_red(tmp_path):
    data = _run_flight_mutant(
        tmp_path,
        old=(
            "    if distance3d(GetEntityCoords(ped), school.coords) "
            "> (tonumber(school.radius) or 10.0) then"
        ),
        new="    if false then",
    )
    assert "start_rejects_outside_school" in failed_names(data), (
        "删掉距离闸门后，远处玩家仍能报名：" + str(sorted(failed_names(data)))
    )


def test_reverse_vehicle_binding_removed_is_red(tmp_path):
    data = _run_flight_mutant(
        tmp_path,
        old="    if vehicle ~= session.vehicle then",
        new="    if false then",
    )
    assert "sample_requires_bound_vehicle" in failed_names(data), (
        "去掉绑定载具检查后，换车仍然算通过采样：" + str(sorted(failed_names(data)))
    )


def test_reverse_server_sample_coords_replaced_is_red(tmp_path):
    data = _run_flight_mutant(
        tmp_path,
        old="    local coords = GetEntityCoords(ped)",
        new="    local coords = { x = 0.0, y = 0.0, z = 0.0 }",
    )
    assert "sample_uses_server_coords" in failed_names(data), (
        "采样不再使用服务端坐标后探针仍然全绿：" + str(sorted(failed_names(data)))
    )


def test_reverse_exam_evidence_removed_is_red(tmp_path):
    data = _run_flight_mutant(
        tmp_path,
        old=(
            "    local evidence = ('exam:%s:%s'):format("
            "session.exam_id, session.citizenid:sub(-6))"
        ),
        new="    local evidence = nil",
    )
    assert "sample_passed_grants_with_exam_evidence" in failed_names(data), (
        "删掉发照证据后探针仍然全绿：" + str(sorted(failed_names(data)))
    )
