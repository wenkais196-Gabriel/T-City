"""卸货泊位采集工具（/dockhere）的接线与安全边界。

方案 B（矩形泊位 + 朝向）需要**朝向**，而开源坐标池（ls_trucking 190 个点等）只给圆点和半径，
所以朝向只能实地采。这个工具是人肉采点的唯一入口，两条底线：

1. **判权**：写文件 + 定判定几何，不能是 any player；
2. **只写草稿**：`cargo_docks.json` 是入库文件（走 PR），工具只能写 `cargo_docks.draft.json`，
   否则服务器一按就把仓库文件改了、还没法 review。

反向校验（名字带 rejects）：删掉判权、或把写入目标改成入库文件，必须红。
"""

from __future__ import annotations

import json
import re
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
QUEST = BASE / "resources/[custom]/custom-quest"
TOOL = QUEST / "server/quest_cargo_docks.lua"
DOCKS = QUEST / "config/quests/cargo_docks.json"
MANIFEST = QUEST / "fxmanifest.lua"


def _read(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace")


def dock_tool_problems(
    tool_text: str | None = None, manifest_text: str | None = None
) -> list[str]:
    problems: list[str] = []
    tool = tool_text if tool_text is not None else _read(TOOL)
    manifest = manifest_text if manifest_text is not None else _read(MANIFEST)

    if "RegisterCommand('dockhere'" not in tool:
        problems.append("没有 /dockhere 命令")
    if "HasPermission" not in tool:
        problems.append("/dockhere 没有判权 —— 任何玩家都能改泊位")
    # 命令块里必须真的调用判权（helper 定义了但没人调，等于没判）
    block = re.search(r"RegisterCommand\('dockhere'.*?\nend, false\)", tool, re.S)
    if not block:
        problems.append("找不到 /dockhere 命令块（无法判定判权是否接上）")
    elif "canUse(source)" not in block.group(0):
        problems.append("/dockhere 命令块里没有调用判权 canUse(source)")

    # 写入目标必须是 draft；入库文件只能出现在读取路径里
    if "SaveResourceFile(GetCurrentResourceName(), DOCK_DRAFT" not in tool:
        problems.append("没有把结果写进 DOCK_DRAFT 草稿")
    if re.search(r"SaveResourceFile\([^\n]*DOCK_FILE\s*,", tool):
        problems.append("把草稿直接写进了入库文件 cargo_docks.json —— 无法 review")
    if "LoadResourceFile(GetCurrentResourceName(), DOCK_FILE)" not in tool:
        problems.append("没有从 cargo_docks.json 读取泊位")

    if "server/quest_cargo_docks.lua" not in manifest:
        problems.append("fxmanifest 没有加载 quest_cargo_docks.lua")
    return problems


def test_dock_tool_wiring_and_guardrails():
    problems = dock_tool_problems()
    assert not problems, "\n".join(problems)


def test_dock_seed_file_shape():
    data = json.loads(_read(DOCKS))
    docks = data.get("docks")
    assert isinstance(docks, list) and len(docks) >= 8, "泊位候选太少（目标 8–12 个起步）"
    ids = set()
    for dock in docks:
        for key in ("id", "label", "x", "y", "z", "length", "width"):
            assert key in dock, f"泊位缺字段 {key}: {dock.get('id')}"
        assert dock["id"] not in ids, f"泊位 id 重复：{dock['id']}"
        ids.add(dock["id"])
        assert float(dock["length"]) >= 8 and float(dock["width"]) >= 3, (
            f"{dock['id']} 泊位比半挂还小，永远停不进去"
        )
        # heading 允许为 null（未标定），但一旦有值必须在 0-360
        if dock.get("heading") is not None:
            assert 0 <= float(dock["heading"]) <= 360, f"{dock['id']} heading 越界"


def test_removing_permission_check_is_detected():
    text = _read(TOOL)
    stripped = text.replace("if not canUse(source) then", "if false then", 1)
    assert stripped != text, "反向控制没生效"
    problems = dock_tool_problems(tool_text=stripped)
    assert any("canUse" in item for item in problems), problems


def test_writing_into_tracked_file_is_detected():
    text = _read(TOOL)
    broken = text.replace(
        "SaveResourceFile(GetCurrentResourceName(), DOCK_DRAFT",
        "SaveResourceFile(GetCurrentResourceName(), DOCK_FILE",
        1,
    )
    assert broken != text, "反向控制没生效"
    problems = dock_tool_problems(tool_text=broken)
    assert any("无法 review" in item for item in problems), problems


def test_generated_ids_do_not_collide():
    """自增 id 的前缀判定必须真的生效（真机撞过：两个地点共用一个 id）。"""
    tool = _read(TOOL)
    assert "string.find(tostring(existing.id), '^dock_measured_')" in tool, (
        "自增 id 的计数又用回 sub(1,15) 之类的写法 —— 'dock_measured_' 是 14 字符，"
        "多带一位数字会让判断恒假，结果每次都是 dock_measured_01"
    )
    assert ":sub(1, 15)" not in tool.split("dock_measured")[0][-200:], "旧的 sub 判定还在"
