"""S9a（#653）—— 飞行员执照首次发照考试（服务端权威基础）。

分四层：

* 规则/闸门探针（fixtures/pilot_exam_probe.lua）：真加载 `config/exam.lua`、
  `server/exam.lua`、`server/qualification.lua`。覆盖顺序检查点、半径外、超时、
  teleport 速度、降落失败，以及首次 `air.fixed` 的证据闸门。
* 开关语义：`pilot_exam_required=0` 完全保持现状；`=1` 首次发照必须带已通过的
  `exam:<id>:<cid 尾 6>` 证据；`held` 补卡与 `revoked` reinstate 不受影响；
  `admin:*` issuer 旁路且写审计，普通 `certificates/career/police` issuer 没有旁路。
* 静态契约：manifest 先加载 exam 纯函数再加载 qualification；没有 net event，
  也不存在“客户端上报 passed”的入口。
* 反向注入（必须实际跑红）：删顺序、删时间窗、删 flag、给普通 issuer 旁路、
  加客户端 passed 入口。

探针的假 Db 只验证 qualification/exam 的**决策与参数**，不是 MariaDB 行为。
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
RESOURCE = BASE / "resources" / "[system]" / "core-identity"
EXAM_CONFIG = RESOURCE / "config" / "exam.lua"
EXAM_SERVER = RESOURCE / "server" / "exam.lua"
QUALIFICATION = RESOURCE / "server" / "qualification.lua"
IDENTITY = RESOURCE / "server" / "identity.lua"
MANIFEST = RESOURCE / "fxmanifest.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "pilot_exam_probe.lua"

from lua_probe import (  # noqa: E402
    assert_probe_ok,
    failed_names,
    parse_probe,
    prepare_mutant,
    run_probe_process,
)

REQUIRED_PROBE_CASES = {
    # 纯规则
    "rules_valid",
    "rules_reject_empty_checkpoints",
    "rules_reject_zero_window",
    "rules_checkpoint_count_three",
    "checkpoint_requires_order",
    "checkpoint_outside_radius_no_pass",
    "checkpoint_passes_in_order",
    "checkpoint_min_leg_is_teleport",
    "checkpoint_total_timeout",
    "checkpoint_teleport_speed",
    "checkpoint_records_speed",
    "finish_route_incomplete_none",
    "finish_landing_hard",
    "finish_outside_landing_none",
    "finish_pass_after_hold",
    "finish_total_timeout",
    "evidence_shape_accepts",
    "evidence_shape_rejects_wrong_tail",
    "evidence_shape_rejects_bad_prefix",
    "evidence_shape_rejects_malformed",
    # 运行时
    "runtime_start_creates_session",
    "runtime_start_audit_no_citizenid",
    "runtime_start_rate_limited",
    "runtime_start_duplicate_active",
    "runtime_start_rejects_active_qual",
    "runtime_start_rejects_revoked_qual",
    "runtime_start_capacity",
    "runtime_checkpoint_rate_limited",
    "runtime_checkpoint_disconnect",
    "runtime_abort_writes_audit",
    "runtime_validate_requires_passed",
    "runtime_validate_owner_mismatch",
    "runtime_player_dropped_fails_session",
    "runtime_resource_stop_expires_session",
    # 首次发照闸门
    "gate_flag_off_allows_first",
    "gate_flag_on_missing_evidence_rejected",
    "gate_flag_on_unpassed_exam_rejected",
    "gate_flag_on_passed_exam_allowed",
    "gate_flag_on_admin_bypass_allows",
    "gate_admin_bypass_audit_has_no_citizenid",
    "gate_flag_on_held_reissue_not_exam_required",
    "gate_flag_on_revoked_grant_use_reinstate",
    "gate_flag_on_revoked_reinstate_allowed",
    "gate_flag_on_other_qual_ungated",
    "gate_flag_on_ordinary_issuer_gated",
    "gate_flag_on_passed_evidence_owner_mismatch",
}


@pytest.fixture(scope="module")
def probe_data() -> dict:
    proc = run_probe_process(PROBE, RESOURCE)
    return assert_probe_ok(proc, "core-identity pilot exam 探针")


def test_probe_cases_are_all_green(probe_data):
    assert probe_data["ok"] is True and probe_data["failed"] == 0
    names = {row["name"] for row in probe_data["results"]}
    assert REQUIRED_PROBE_CASES <= names, (
        f"探针缺少用例：{sorted(REQUIRED_PROBE_CASES - names)}"
    )


# ---------------------------------------------------------------------------
# 静态契约：manifest 顺序 / 没有客户端 passed 入口
# ---------------------------------------------------------------------------

def test_manifest_wires_exam_before_qualification():
    manifest = MANIFEST.read_text(encoding="utf-8")
    for script in ("'config/exam.lua'", "'server/exam.lua'"):
        assert script in manifest, f"fxmanifest 缺少 {script}"
    assert manifest.index("'config/exam.lua'") < manifest.index("'server/exam.lua'"), (
        "config/exam.lua 必须在 server/exam.lua 之前"
    )
    assert manifest.index("'server/exam.lua'") < manifest.index(
        "'server/qualification.lua'"
    ), "server/exam.lua 必须在 server/qualification.lua 之前，Grant 闸门才拿得到 IdentityExam"


def client_passed_problems(text: str) -> list[str]:
    """考试源码里允许出现的客户端入口：没有。

    规则刻意不看 `--` 注释：注释里写示例事件名不算注册。
    """
    code = re.sub(r"--[^\n]*", "", text)
    problems: list[str] = []
    if "RegisterNetEvent" in code or "RegisterServerEvent" in code:
        problems.append("exam.lua 注册了 net event；考试通过只能由服务端判定")
    if "TriggerClientEvent" in code:
        problems.append("exam.lua 向客户端推送事件；S9a 不接客户端")
    for match in re.finditer(r"AddEventHandler\s*\(\s*['\"]([^'\"]+)['\"]", code):
        name = match.group(1).lower()
        if "passed" in name or "exam" in name or "flight" in name or name.startswith("flt"):
            problems.append(f"可疑事件名：{match.group(1)}")
    return problems


def test_exam_has_no_client_passed_entrypoint():
    text = EXAM_SERVER.read_text(encoding="utf-8")
    problems = client_passed_problems(text)
    assert not problems, "\n".join(problems)

    # 反向校验：真加一个客户端 passed 事件，规则必须红。
    mutated = text + "\nRegisterNetEvent('pilot_exam:clientPassed', function() end)\n"
    assert client_passed_problems(mutated), "客户端 passed 入口没有被静态规则识别"


def test_qualification_gate_does_not_touch_reinstate_path():
    text = QUALIFICATION.read_text(encoding="utf-8")
    reinstate = text.split("function IdentityQualification.Reinstate", 1)[1]
    assert "examRequired" not in reinstate, "Reinstate 不应经过 exam 闸门"
    assert "ValidateEvidence" not in reinstate, "Reinstate 不应要求 exam 证据"


# ---------------------------------------------------------------------------
# 反向注入（实际跑红再还原）
# ---------------------------------------------------------------------------

EXAM_FILES = [
    (RESOURCE / "config.lua", "config.lua"),
    (EXAM_CONFIG, "config/exam.lua"),
    (IDENTITY, "server/identity.lua"),
    (EXAM_SERVER, "server/exam.lua"),
    (QUALIFICATION, "server/qualification.lua"),
]


def _run_mutant(
    tmp_path: Path,
    mutate_src: Path,
    mutate_relative: str,
    old: str,
    new: str,
) -> dict:
    root = prepare_mutant(
        tmp_path,
        EXAM_FILES,
        mutate_src=mutate_src,
        mutate_relative=mutate_relative,
        old=old,
        new=new,
    )
    return parse_probe(run_probe_process(PROBE, root))


def test_reverse_injection_checkpoint_order_removed_is_red(tmp_path):
    data = _run_mutant(
        tmp_path,
        EXAM_SERVER,
        "server/exam.lua",
        old="    local checkpoint = checkpoints[index + 1]",
        new="    local checkpoint = checkpoints[2]",
    )
    assert data["ok"] is False, "去掉顺序选择后探针仍然全绿"
    assert "checkpoint_requires_order" in failed_names(data), (
        "先飞后面的检查点没有被拦住：" + str(sorted(failed_names(data)))
    )


def test_reverse_injection_time_window_removed_is_red(tmp_path):
    data = _run_mutant(
        tmp_path,
        EXAM_SERVER,
        "server/exam.lua",
        old="    if at - startedAt > rules.total_time_seconds then",
        new="    if false then",
    )
    assert data["ok"] is False, "删掉总时间窗后探针仍然全绿"
    assert "checkpoint_total_timeout" in failed_names(data), (
        "超时用例没有拦住：" + str(sorted(failed_names(data)))
    )


def test_reverse_injection_flag_removed_is_red(tmp_path):
    """把 `not examRequired()` 从闸门条件里删掉 = 永远按 flag=1 执行。

    对应红的是 flag=0 的回归用例：默认关闭时必须完全保持现状。
    """
    data = _run_mutant(
        tmp_path,
        QUALIFICATION,
        "server/qualification.lua",
        old="    if current ~= nil or qualId ~= examQualId() or not examRequired() then",
        new="    if current ~= nil or qualId ~= examQualId() then",
    )
    assert data["ok"] is False, "删掉 pilot_exam_required 开关后探针仍然全绿"
    assert "gate_flag_off_allows_first" in failed_names(data), (
        "flag=0 回归用例没有拦住：" + str(sorted(failed_names(data)))
    )


def test_reverse_injection_ordinary_issuer_bypass_is_red(tmp_path):
    data = _run_mutant(
        tmp_path,
        QUALIFICATION,
        "server/qualification.lua",
        old=(
            "    return type(issuer) == 'string'\n"
            "        and issuer:lower():sub(1, 5) == 'admin'"
        ),
        new="    return true",
    )
    assert data["ok"] is False, "给普通 issuer 旁路后探针仍然全绿"
    assert "gate_flag_on_ordinary_issuer_gated" in failed_names(data), (
        "普通 issuer 没有被挡住：" + str(sorted(failed_names(data)))
    )
