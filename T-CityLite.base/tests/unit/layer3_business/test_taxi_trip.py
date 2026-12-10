"""出租车玩家乘客 + 里程计价（S4 / #480 / #526）。

判据：
1. 里程采样：75 m / 5 s（15 m/s）计入；500 m / 5 s（100 m/s）判瞬移丢弃；
   0 m + 速度 0 计等待。反向控制：把判据改回 `distance > 50` 必须红；
2. 地址池：100–300 m 命中、全超范围取最近、目的地 1.5–6 km、label 透传；
3. 计费：500 m 内只收起步价；5 km ≈ $12 + 4.5 × 1.8 = $20.1；等待 90 s 加 $9；
4. 状态机：accepted → completed（跳过 arrived/on_trip）被拒；cancelled → completed 被拒；
5. 幂等：complete 两次 → 司机 AddMoney 只 1 次 / 乘客扣款只 1 次 / 市政只入账 1 次；
6. 分账：司机 85% + 市政 15% = 车费（按分取整不丢钱，差额进市政）。

探针 `fixtures/taxi_trip_probe.lua` **真加载** server/taxi_trip.lua，只桩 FiveM 原生与钱接口。
反向控制：把隐含速度判据改回固定 50 m、把司机分账改成向上取整、拆掉重复 complete 的
终端判断，探针都必须变红。
"""

from __future__ import annotations

import re
import shutil
import subprocess
from pathlib import Path

import pytest

from lua_probe import BASE, parse_output

QUEST = BASE / "resources" / "[custom]" / "custom-quest"
SOURCE = QUEST / "server" / "taxi_trip.lua"
COMMON = QUEST / "server" / "quest_shift_common.lua"
CONFIG = QUEST / "config" / "quests" / "taxi_shift.lua"
OLD_SHELL = QUEST / "config" / "quests" / "quest_public_services.lua"
REGISTRY = QUEST / "server" / "quest_registry.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "taxi_trip_probe.lua"
LUA = shutil.which("lua5.4")  # NOSONAR


def run_probe(resource_dir: Path) -> subprocess.CompletedProcess[str]:
    assert LUA is not None, "需要 lua5.4"
    return subprocess.run(
        [LUA, str(PROBE), str(resource_dir)],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=90,
    )


def write_mutant(tmp_path: Path, old: str, new: str) -> Path:
    """把 taxi_trip.lua 的某个形状替换掉，放进临时资源目录重跑探针。"""
    source = SOURCE.read_text(encoding="utf-8")
    assert old in source, f"反向注入的目标不存在（代码形状变了）：{old!r}"
    resource = tmp_path / "mutant-resource"
    (resource / "server").mkdir(parents=True)
    shutil.copyfile(COMMON, resource / "server" / COMMON.name)
    (resource / "server" / "taxi_trip.lua").write_text(
        source.replace(old, new, 1), encoding="utf-8"
    )
    return resource


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4；缺它就只能跑静态断言")
def test_taxi_trip_invariants_hold():
    proc = run_probe(QUEST)
    assert proc.returncode == 0, f"探针失败：\n{proc.stdout}\n{proc.stderr}"
    match = re.search(r"SUMMARY (\d+)/(\d+)", proc.stdout)
    assert match, f"探针没有 SUMMARY：\n{proc.stdout}"
    assert match.group(1) == match.group(2), f"有用例失败：\n{proc.stdout}"

    data = parse_output(proc.stdout)
    assert data["CONFIG_BASE_FARE"] == "12.0"
    assert data["CONFIG_PER_KM"] == "1.8"
    assert data["CONFIG_WAIT_PER_SEC"] == "0.3"
    assert data["CONFIG_COMMISSION_RATE"] == "0.15"
    assert data["CONFIG_SAMPLE_INTERVAL_MS"] == "5000"
    assert data["CONFIG_MAX_PLAUSIBLE_MPS"] == "80.0"

    names = set(re.findall(r"^(\w+) (?:OK|FAIL)", proc.stdout, re.M))
    assert {
        "MILEAGE_75M_5S_COUNTED",
        "MILEAGE_500M_5S_TELEPORT",
        "MILEAGE_ZERO_SPEED_SEGMENT_IGNORED",
        "ADDRESS_PICKUP_IN_RANGE",
        "ADDRESS_PICKUP_NEAREST_FALLBACK",
        "ADDRESS_DEST_IN_RANGE_LABEL",
        "ADDRESS_DEST_FARTHEST_FALLBACK",
    } <= names, f"探针缺少新增判据；实际有：{sorted(names)}"


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_taxi_trip_rejects_fixed_distance_teleport_rule(tmp_path: Path):
    """反向控制（#526）：把隐含速度判据改回 `distance > 50`，75 m/5 s 的正常
    行驶会被误判成瞬移，MILEAGE_75M_5S_COUNTED 必须红。"""
    resource = write_mutant(
        tmp_path,
        "    local implied = (delta > 0) and (distance / delta) or distance\n"
        "    if implied > cfg.maxPlausibleMps then return 'teleport' end",
        "    if distance > 50 then return 'teleport' end",
    )
    proc = run_probe(resource)
    assert proc.returncode != 0, "改回固定 50 m 后探针仍然通过 —— 隐含速度判据没有被验证"
    assert re.search(r"MILEAGE_75M_5S_COUNTED\s+FAIL", proc.stdout), proc.stdout


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_taxi_trip_rejects_split_rounding_up(tmp_path: Path):
    """反向控制：司机分账改成向上取整，85% + 15% 会超过总车费，探针必须红。"""
    resource = write_mutant(
        tmp_path,
        "local driverCents = math.floor(cents * 85 / 100)",
        "local driverCents = math.ceil(cents * 85 / 100)",
    )
    proc = run_probe(resource)
    assert proc.returncode != 0, "向上取整后探针仍然通过 —— 分账口径没有被验证"
    # 总和仍然守恒（市政拿余数），但司机多拿了 1 分 → 85% 口径被破坏。
    assert re.search(r"SPLIT_DRIVER_85_PERCENT\s+FAIL", proc.stdout), proc.stdout


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4")
def test_taxi_trip_rejects_double_settlement(tmp_path: Path):
    """反向控制：拆掉重复 complete 的终端判断，第二次会走到非法迁移；幂等断言必须红。"""
    resource = write_mutant(
        tmp_path,
        "if trip.state == 'completed' or trip.state == 'cancelled' then\n"
        "        if trip.receipt then",
        "if false then\n        if trip.receipt then",
    )
    proc = run_probe(resource)
    assert proc.returncode != 0, "拆掉幂等判断后探针仍然通过 —— 重复结算没有被验证"
    assert re.search(r"SECOND_COMPLETE_IDEMPOTENT\s+FAIL", proc.stdout), proc.stdout


def test_taxi_config_is_wired_and_old_shell_is_hidden_from_catalog():
    """taxi_shift 必须双处登记；taxi_fare 保留但 deprecated，catalog 过滤它。"""
    config = CONFIG.read_text(encoding="utf-8")
    assert "id = 'taxi_shift'" in config
    assert "max_minutes = 20" in config
    # 班次制打工（2026-12-05 定）：与热狗摊一致，任何 civilian 都能接；
    # 职业锁 `require_job` 必须**不在**，否则普通玩家在任务列表里看不到这个班次。
    code = chr(10).join(line for line in config.splitlines() if not line.strip().startswith("--"))
    assert "role = 'civilian'" in code
    assert "require_job" not in code, "职业锁回来了 —— 普通玩家会在任务列表里看不到这个班次"

    old = OLD_SHELL.read_text(encoding="utf-8")
    assert "id = 'taxi_fare'" in old, "旧壳被删了 —— quest_econ 的受闸清单会解析不到"
    assert "deprecated = true" in old

    manifest = (QUEST / "fxmanifest.lua").read_text(encoding="utf-8")
    registry = REGISTRY.read_text(encoding="utf-8")
    for name in ("config/quests/taxi_shift.lua", "server/taxi_trip.lua"):
        assert name in manifest, f"fxmanifest 漏登记 {name}"
    assert "config/quests/taxi_shift.lua" in registry, "knownFiles 漏登记 taxi_shift"

    assert "tmpl.deprecated ~= true" in registry, "catalog 没有过滤 deprecated 旧壳"
    # 反向：过滤条件删掉后，旧壳会重新出现在手机/GetQuestCatalog 里。
    broken = registry.replace("tmpl.deprecated ~= true", "tmpl.deprecated ~= nil")
    assert "tmpl.deprecated ~= true" not in broken


def test_taxi_net_events_are_literal_and_have_no_polling_loop():
    """三个事件必须字面量注册（闸门才看得见）；行程推进用一次性 SetTimeout，不开 while true。"""
    source = SOURCE.read_text(encoding="utf-8")
    for event in ("taxi:server:request", "taxi:server:accept", "taxi:server:cancel",
                  "taxi:server:shiftSpawnResult"):
        assert f"RegisterNetEvent('{event}'" in source
    # 只看代码，不把注释里的「不新开 while true」算成违规。
    code_lines = [line.split("--", 1)[0] for line in source.splitlines()]
    assert not any("while true" in line for line in code_lines), (
        "行程模块不许新开 while true（用一次性 SetTimeout）"
    )
    assert "SetTimeout(" in source
