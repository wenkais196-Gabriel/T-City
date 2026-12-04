"""职业任务接线基线：配置加载链路 + 受闸模板 id + 校验器注册表。

本仓反复出现的缺陷形状是「离线全绿、真机为空」：
  1. `config/quests/quest_*.lua` 写好了但漏进 `fxmanifest.lua` 的 `files {}` 或
     `server/quest_registry.lua` 的 `knownFiles` —— 资源照样 Started，列表里却没有；
  2. `tools/dev/quest_econ.py` 的 `GATED_TIERS` 里写了旧 id，配置改名后闸门静默失效；
  3. `server/quest_validators.lua` 注册表缺了关键校验器（`validate_route_stop` /
     `validate_rental_open` / `validate_booth_place`），步骤推进静默跳过或报未找到。

每条用例同时验证「真实仓库干净」与「喂入坏形状必红」（函数名带 rejects / detects，
作为 gate_coverage 的自带反向校验）。
"""

from __future__ import annotations

import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[2]
REPO = BASE.parent
QUEST = BASE / "resources" / "[custom]" / "custom-quest"
QUESTS_DIR = QUEST / "config" / "quests"
MANIFEST = QUEST / "fxmanifest.lua"
REGISTRY = QUEST / "server" / "quest_registry.lua"
VALIDATORS = QUEST / "server" / "quest_validators.lua"
ROUTE_VALIDATORS = QUEST / "server" / "quest_route_validators.lua"
RENTAL = QUEST / "server" / "quest_rental.lua"
BOOTH = QUEST / "server" / "quest_booth.lua"

sys.path.insert(0, str(REPO / "tools" / "dev"))
import quest_econ  # noqa: E402  # type: ignore[reportMissingImports]

LUA = shutil.which("lua5.4")  # NOSONAR

REQUIRED_VALIDATORS = (
    "validate_route_stop",
    "validate_rental_open",
    "validate_booth_place",
)

_FILES_BLOCK_RE = re.compile(r"\bfiles\s*\{(.*?)\}", re.S)
_KNOWN_FILES_RE = re.compile(r"\blocal\s+knownFiles\s*=\s*\{(.*?)\}", re.S)
_ENTRY_STR_RE = re.compile(r"^\s*['\"]([^'\"]+)['\"]", re.M)

_VALIDATOR_PROBE_LUA = r"""
local validators_path, route_path, rental_path, booth_path = arg[1], arg[2], arg[3], arg[4]

AddEventHandler = function() end
CreateThread = function() end
Wait = function() end
print = function() end

local qb_core_stub = {
    Functions = {
        GetPlayer = function() return nil end,
    },
}
exports = setmetatable({}, {
    __index = function(_, res)
        if res == 'qb-core' then
            return {
                GetCoreObject = function() return qb_core_stub end,
                GetPlayer = function() return nil end,
            }
        end
        return setmetatable({}, {
            __index = function()
                return function() return nil end
            end,
        })
    end,
})

local function run_file(path)
    assert(loadfile(path))()
end

run_file(validators_path)
run_file(route_path)
run_file(rental_path)
run_file(booth_path)

local required = {
    'validate_route_stop',
    'validate_rental_open',
    'validate_booth_place',
}

for _, id in ipairs(required) do
    local fn = QuestValidators and QuestValidators._validators and QuestValidators._validators[id]
    assert(type(fn) == 'function', 'missing registered validator: ' .. id)

    local ok, msg = QuestValidators.Run(id, 1, {}, {})
    assert(ok == false, 'expected QuestValidators.Run to return false without player for ' .. id)
    assert(msg ~= ('Validator not found: ' .. id), 'validator not registered in Run: ' .. id)
    assert(not tostring(msg):find('Validator error:', 1, true),
        'validator threw error on invocation (' .. id .. '): ' .. tostring(msg))
    assert(msg == 'no_player',
        'expected no_player from real validator (' .. id .. '), got: ' .. tostring(msg))
end
"""


def _parse_files_block(manifest_text: str) -> set[str]:
    match = _FILES_BLOCK_RE.search(manifest_text)
    if not match:
        return set()
    return set(_ENTRY_STR_RE.findall(match.group(1)))


def _parse_known_files(registry_text: str) -> set[str]:
    match = _KNOWN_FILES_RE.search(registry_text)
    if not match:
        return set()
    return set(_ENTRY_STR_RE.findall(match.group(1)))


def _quest_config_ids(quests_dir: Path) -> set[str]:
    ids: set[str] = set()
    for cfg in sorted(quests_dir.rglob("*.lua")):
        text = cfg.read_text(encoding="utf-8", errors="replace")
        ids.update(quest_econ.template_blocks(text).keys())
    return ids


def find_unwired_quest_files(
    quest_files: list[str],
    manifest_text: str,
    registry_text: str,
) -> tuple[list[str], list[str]]:
    """返回分别漏出 fxmanifest.files{} 与 quest_registry.knownFiles 的配置文件列表。"""
    manifest_entries = _parse_files_block(manifest_text)
    registry_entries = _parse_known_files(registry_text)
    missing_manifest = [f for f in quest_files if f not in manifest_entries]
    missing_registry = [f for f in quest_files if f not in registry_entries]
    return missing_manifest, missing_registry


def find_missing_gated_ids(
    gated_tiers: dict[str, str],
    config_ids: set[str],
) -> list[str]:
    """返回在 GATED_TIERS 里声明但配置目录里找不到的模板 id。"""
    return sorted(qid for qid in gated_tiers if qid not in config_ids)


def check_validators_in_sandbox(
    validators_path: Path,
    route_path: Path,
    rental_path: Path,
    booth_path: Path,
    probe_dir: Path,
) -> subprocess.CompletedProcess[str]:
    """在 lua5.4 沙箱中加载校验器注册表与三个业务模块，断言已注册且可调用。"""
    assert LUA is not None
    probe_script = probe_dir / "validator_probe.lua"
    probe_script.write_text(_VALIDATOR_PROBE_LUA, encoding="utf-8")
    return subprocess.run(
        [
            LUA,
            str(probe_script),
            str(validators_path),
            str(route_path),
            str(rental_path),
            str(booth_path),
        ],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=30,
    )


def test_quest_configs_and_gated_tiers_wiring_rejects_unregistered_files(tmp_path: Path):
    """正向：所有 quest_*.lua 都已双处登记、受闸 id 都能找到；反向：漏登记/改名必红。"""
    quest_files = [f"config/quests/{p.name}" for p in sorted(QUESTS_DIR.glob("quest_*.lua"))]
    assert quest_files, f"在 {QUESTS_DIR} 下没有找到任何 quest_*.lua"

    manifest_src = MANIFEST.read_text(encoding="utf-8")
    registry_src = REGISTRY.read_text(encoding="utf-8")

    missing_manifest, missing_registry = find_unwired_quest_files(
        quest_files, manifest_src, registry_src
    )
    assert not missing_manifest, (
        f"以下任务配置未登记到 fxmanifest.lua files{{}}：{missing_manifest}"
    )
    assert not missing_registry, (
        f"以下任务配置未登记到 quest_registry.lua knownFiles：{missing_registry}"
    )

    config_ids = _quest_config_ids(QUESTS_DIR)
    missing_ids = find_missing_gated_ids(quest_econ.GATED_TIERS, config_ids)
    assert not missing_ids, (
        f"GATED_TIERS 里的模板 id 在配置目录里找不到（可能已改名）：{missing_ids}"
    )

    # ---- 反向自证 1：从 fxmanifest.files{} 漏掉一条 ----
    broken_manifest = manifest_src.replace("'config/quests/quest_hotdog.lua',", "", 1)
    assert broken_manifest != manifest_src
    bad_m, bad_r = find_unwired_quest_files(quest_files, broken_manifest, registry_src)
    assert bad_m == ["config/quests/quest_hotdog.lua"], f"fxmanifest 漏登记未被抓出：{bad_m}"
    assert bad_r == []

    # ---- 反向自证 2：从 quest_registry.knownFiles 漏掉一条 ----
    broken_registry = registry_src.replace("'config/quests/quest_hotdog.lua',", "", 1)
    assert broken_registry != registry_src
    bad_m, bad_r = find_unwired_quest_files(quest_files, manifest_src, broken_registry)
    assert bad_m == []
    assert bad_r == ["config/quests/quest_hotdog.lua"], f"knownFiles 漏登记未被抓出：{bad_r}"

    # ---- 反向自证 3：新增临时 quest_*.lua 未登记 ----
    orphan = tmp_path / "quest_unwired_probe.lua"
    orphan.write_text("return { id = 'unwired_probe', steps = {} }", encoding="utf-8")
    bad_m, bad_r = find_unwired_quest_files(
        [*quest_files, f"config/quests/{orphan.name}"], manifest_src, registry_src
    )
    assert f"config/quests/{orphan.name}" in bad_m
    assert f"config/quests/{orphan.name}" in bad_r

    # ---- 反向自证 4：GATED_TIERS 中的 id 改名 ----
    renamed_tiers = {**quest_econ.GATED_TIERS, "hotdog_vendor_renamed": "low"}
    assert find_missing_gated_ids(renamed_tiers, config_ids) == ["hotdog_vendor_renamed"]


@pytest.mark.skipif(LUA is None, reason="需要 lua5.4 沙箱执行校验器注册表")
def test_quest_validators_registry_detects_missing_validator_id(tmp_path: Path):
    """正向：三个核心校验器均已注册且可通过 Run 真调用；反向：删掉任意注册必红。"""
    proc = check_validators_in_sandbox(
        VALIDATORS, ROUTE_VALIDATORS, RENTAL, BOOTH, tmp_path
    )
    assert proc.returncode == 0, (
        f"校验器沙箱验证失败：\nstdout={proc.stdout}\nstderr={proc.stderr}"
    )

    # ---- 反向自证：从合成文本中删掉其中一个 id 的 Register 调用，判定必须红 ----
    route_src = ROUTE_VALIDATORS.read_text(encoding="utf-8")
    target_call = "QuestValidators.Register('validate_route_stop', QuestRouteValidators.ValidateStop)"
    assert target_call in route_src
    broken_route = tmp_path / "quest_route_validators_broken.lua"
    broken_route.write_text(route_src.replace(target_call, "", 1), encoding="utf-8")

    bad_proc = check_validators_in_sandbox(
        VALIDATORS, broken_route, RENTAL, BOOTH, tmp_path
    )
    assert bad_proc.returncode != 0, (
        "删掉 validate_route_stop 注册后沙箱仍然通过 —— 校验器检查无效"
    )
    assert "validate_route_stop" in (bad_proc.stderr + bad_proc.stdout)
