"""出租车班次（#522）—— 报到发车、职业锁放开、失败可见。

判据（issue #522）：
1. 报到推进 → 服务端生成 1 辆班次出租车 + 临时钥匙 + entity-registry 登记 1 次；
   再推进一次仍然是 1 辆（幂等）；
2. ``IsDriverOnShift``：活跃 taxi_shift + 已发车（或人在车里）→ true；任务不在 → false；
   **职业是 miner 也必须 true**（本次 bug 的回归用例 ``SHIFT_MINER_JOB_STILL_ON_SHIFT``）；
3. ``StartNpcShift`` 重试 5 次耗尽 → 一行 ``[taxi] 班次未启动 cid=**xxxx 原因=…``
   + 一条 ``QBCore:Notify``；删掉这行日志探针必须红。

探针 fixtures/taxi_shift_probe.lua **真加载** server/taxi_trip.lua，只桩 FiveM 原生与
entity-registry；骨架（读源码 / 断言 / JSON / 桩）统一走 fixtures/probe_lib.lua（#515）。
"""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

import pytest

from lua_probe import BASE

QUEST = BASE / "resources" / "[custom]" / "custom-quest"
SOURCE = QUEST / "server" / "taxi_trip.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "taxi_shift_probe.lua"
LUA = shutil.which("lua5.4")  # NOSONAR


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


def failed_names(data: dict) -> set[str]:
    return {row["name"] for row in data["results"] if not row["ok"]}


def write_mutant(tmp_path: Path, old: str, new: str) -> Path:
    """把 taxi_trip.lua 的某个形状替换掉，放进临时资源目录重跑探针。"""
    source = SOURCE.read_text(encoding="utf-8")
    assert old in source, f"反向注入的目标不存在（代码形状变了）：{old!r}"
    resource = tmp_path / "mutant-resource"
    (resource / "server").mkdir(parents=True)
    (resource / "server" / "taxi_trip.lua").write_text(
        source.replace(old, new, 1), encoding="utf-8"
    )
    return resource


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4；缺它就只能跑静态断言")
def test_taxi_shift_probe_invariants_hold():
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
        "SHIFT_REPORT_SPAWNS_ONE_TAXI",
        "SHIFT_SPAWN_ENTITY_REGISTERED_ONCE",
        "SHIFT_SPAWN_REGISTRY_POLICY_ON_QUEST_END",
        "SHIFT_SPAWN_KEYS_GIVEN",
        "SHIFT_SPAWN_LOG_LINE",
        "SHIFT_REPORT_IDEMPOTENT_NO_SECOND_TAXI",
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
    } <= names


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_removing_shift_start_failure_log_makes_probe_red(tmp_path: Path):
    """删掉 `班次未启动` 这行日志后，失败可见用例必须红（issue #522 第 3 条）。"""
    resource = write_mutant(
        tmp_path,
        "        print(('[taxi] 班次未启动 cid=%s 原因=%s'):format(\n"
        "            maskCitizenid(citizenid), lastReason))",
        "        -- 班次未启动日志已删除（反向控制）",
    )
    proc = run_probe(resource)
    assert proc.returncode != 0, "删掉失败日志后探针仍然通过 —— 「失败可见」没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "SHIFT_START_FAILURE_LOG" in failed, failed
    assert "SHIFT_START_FAILURE_NO_VEHICLE_LOG" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_readding_job_lock_breaks_the_miner_regression(tmp_path: Path):
    """把旧的 `job.name == 'taxi'` 锁加回 IsDriverOnShift，miner 回归用例必须红。"""
    resource = write_mutant(
        tmp_path,
        "    local citizenid = Player.PlayerData.citizenid\n"
        "    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'no_citizenid' end",
        "    local citizenid = Player.PlayerData.citizenid\n"
        "    if type(citizenid) ~= 'string' or citizenid == '' then return false, 'no_citizenid' end\n"
        "    local job = Player.PlayerData.job\n"
        "    if type(job) ~= 'table' or job.name ~= 'taxi' then return false, 'not_taxi' end",
    )
    proc = run_probe(resource)
    assert proc.returncode != 0, "重新加回职业锁后探针仍然通过 —— miner 回归用例没有在验证任何东西"
    failed = failed_names(parse_probe(proc))
    assert "SHIFT_MINER_JOB_STILL_ON_SHIFT" in failed, failed


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_reverse_removing_spawn_idempotency_guard_makes_probe_red(tmp_path: Path):
    """拆掉「已发车」判断后，重复推进会生成第二辆，幂等用例必须红。"""
    resource = write_mutant(
        tmp_path,
        "    if type(existing) == 'table' and (existing.pending == true or shiftVehicleAlive(existing)) then",
        "    if false then",
    )
    proc = run_probe(resource)
    assert proc.returncode != 0, "拆掉幂等判断后探针仍然通过 —— 重复推进没有被验证"
    failed = failed_names(parse_probe(proc))
    assert "SHIFT_REPORT_IDEMPOTENT_NO_SECOND_TAXI" in failed, failed
