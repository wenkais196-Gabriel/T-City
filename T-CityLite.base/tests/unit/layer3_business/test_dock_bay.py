"""方案 B：卸货泊位「矩形 + 朝向」判定（服务端 / 客户端同一套数学）。

真机背景（2026-12-08，集装箱单卡交付步）：旧判定只比「挂车中心到区心距离」，
半挂车长 12–13 m，中心天然在圈外 → 玩家怎么倒都过不了。方案 B 换成实测泊位
（`config/quests/cargo_docks.json`，12 个点带 heading/length/width）：

  1. 选泊位：manifest.cargo → 泊位 cargo 分类 → 该分类里最近的一个；
     匹配不到取 3 km 内最近泊位；再不行退回旧的圆判定；
  2. 判定：挂车中心进旋转矩形（长 +1.0 m / 宽 +0.75 m 余量）且朝向差 ≤ 20°；
  3. 视觉：矩形外红 / 矩形内未摆正琥珀 / 矩形内且对齐绿（三段式，少一段就分不清）。

本文件用 `lua5.4` **真加载**两端的源码（桩掉 FiveM 全局），断言：

* 正对 / 侧移 3 m / 转角 30° / 远离 20 m 四种形状的 inside/aligned 组合；
* 服务端与客户端的公式逐例一致（只改一边会「客户端绿 / 服务端拒」）；
* 货种映射 `hazmat_chemicals → hazmat`、`steel_coil → general`（用真实泊位表 +
  合成表证明「映射优先于距离」）；
* 反向控制（必须红）：aligned 恒 true / 选泊位无视 cargo / 客户端只有两色。
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_probe import parse_output, run_probe_process  # noqa: E402

BASE = Path(__file__).resolve().parents[3]
QUEST = BASE / "resources/[custom]/custom-quest"
SERVER = QUEST / "server/quest_entity_placement.lua"
CLIENT = QUEST / "client/quest_entity_placement.lua"
DOCKS = QUEST / "config/quests/cargo_docks.json"

#: 四种形状输入 → (inside, aligned)。泊位取 heading=0 / 14×4（长轴 = +x）。
# 约定：GTA 朝向 0° = 北(+y)、90° = 东(+x)，泊位长轴 = (sin h, cos h)。
# 所以 h=0 时「沿长轴」是 +y 方向，「横移」是 +x 方向 —— 把这两个方向写死，
# 谁再改回数学约定（0°=东）都会立刻红（真机症状：HUD 一直显示「对齐 90°」）。
MATH_CASES = {
    "FRONT": (True, True),      # 正对：中心在原点、朝向一致
    "SIDEWAYS": (False, True),  # 沿 +x 侧移 3 m > 4/2+0.75（横向出界）
    "ALONG": (True, True),      # 沿 +y 走 3 m 仍在矩形内（长轴方向）
    "TURNED": (True, False),    # 原地转角 30° > 20°
    "FAR": (False, True),       # 沿 +y 远离 20 m > 14/2+1.0
}

SERVER_PROBE = r"""
local RES = arg[1] or error('need resource dir')
local DOCKS = __DOCKS__
local OUT = {}
local function emit(k, v) OUT[#OUT + 1] = tostring(k) .. '|' .. tostring(v) end

-- ── FiveM 服务端桩（只定义被测文件顶层会碰到的全局）──────────────
local QBCore = { Functions = { GetPlayer = function() return nil end, Notify = function() end } }
exports = setmetatable({}, {
    __index = function(_, name)
        if name == 'qb-core' then
            return { GetCoreObject = function() return QBCore end }
        end
        if name == 'custom-quest' then
            return { GetCargoDocks = function() return DOCKS end }
        end
        return {}
    end,
})
RegisterNetEvent = function() end
AddEventHandler = function() end
TriggerClientEvent = function() end
FreezeEntityPosition = function() end
NetworkGetEntityFromNetworkId = function() return 0 end
DoesEntityExist = function() return false end
GetEntityCoords = function() return { x = 0.0, y = 0.0, z = 0.0 } end
GetEntityHeading = function() return 0.0 end
vector3 = function(x, y, z) return { x = x, y = y, z = z } end
print = function() end
-- FiveM（CfxLua）带 math.atan2，裸 lua5.4 已移除；补回旧数学偏移要用的别名
math.atan2 = math.atan2 or function(y, x) return math.atan(y, x) end

loadfile(RES .. '/server/quest_entity_placement.lua')()

local DOCK = { x = 0.0, y = 0.0, z = 0.0, heading = 0.0, length = 14.0, width = 4.0 }

local function case(name, x, y, heading)
    local inside, aligned, delta, shortfall = QuestEntityPlacement.CheckDockBay(
        { x = x, y = y }, heading, DOCK)
    emit(name .. '_INSIDE', tostring(inside))
    emit(name .. '_ALIGNED', tostring(aligned))
    emit(name .. '_DELTA', ('%.1f'):format(delta))
    emit(name .. '_SHORTFALL', ('%.1f'):format(shortfall))
end

case('FRONT', 0.0, 0.0, 0.0)
case('SIDEWAYS', 3.0, 0.0, 0.0)
case('ALONG', 0.0, 3.0, 0.0)
case('TURNED', 0.0, 0.0, 30.0)
case('FAR', 0.0, 20.0, 0.0)

-- ── 货种映射（真实泊位表：目的地取 La Mesa 配送中心）────────────
local dock, dist, reason = QuestEntityPlacement.SelectDock(
    'hazmat_chemicals', 878.36, -2183.84, DOCKS)
emit('DOCK_HAZMAT', dock and dock.id or 'nil')
emit('DOCK_HAZMAT_REASON', reason)
dock, dist, reason = QuestEntityPlacement.SelectDock(
    'steel_coil', 878.36, -2183.84, DOCKS)
emit('DOCK_STEEL', dock and dock.id or 'nil')
emit('DOCK_STEEL_REASON', reason)

-- 合成表 A：hazmat 在 1000 m 外、general 就在脚下 —— 距离优先（1 km 外不算本次卸货点）
local SYNTH = {
    { id = 'near_general', cargo = 'general', x = 0.0, y = 0.0 },
    { id = 'far_hazmat', cargo = 'hazmat', x = 1000.0, y = 0.0 },
}
dock = QuestEntityPlacement.SelectDock('hazmat_chemicals', 0.0, 0.0, SYNTH)
emit('SYNTH_HAZMAT', dock and dock.id or 'nil')
dock = QuestEntityPlacement.SelectDock('steel_coil', 0.0, 0.0, SYNTH)
emit('SYNTH_STEEL', dock and dock.id or 'nil')

-- 合成表 B：两个泊位都在 300 m 内，货种匹配的那个稍远 —— 货种优先于「谁更近」
local SYNTH2 = {
    { id = 'near_general', cargo = 'general', x = 0.0, y = 0.0 },
    { id = 'near_hazmat', cargo = 'hazmat', x = 60.0, y = 0.0 },
}
dock, _, reason = QuestEntityPlacement.SelectDock('hazmat_chemicals', 0.0, 0.0, SYNTH2)
emit('SYNTH2_HAZMAT', dock and dock.id or 'nil')
emit('SYNTH2_HAZMAT_REASON', reason or 'nil')
dock, _, reason = QuestEntityPlacement.SelectDock('steel_coil', 0.0, 0.0, SYNTH2)
emit('SYNTH2_STEEL', dock and dock.id or 'nil')

-- ── GenerateDropZone：货种命中 → 带 dockId/heading/length/width，radius 保留 ──
local zone = QuestEntityPlacement.GenerateDropZone(
    { x = 878.36, y = -2183.84, z = 30.58 }, 15, 40, 15.0, 'hazmat_chemicals')
emit('GEN_HAZMAT_DOCK', zone and zone.dockId or 'nil')
emit('GEN_HAZMAT_HEADING', zone and zone.heading ~= nil and 'yes' or 'no')
emit('GEN_HAZMAT_LENGTH', zone and ('%.1f'):format(zone.length) or 'nil')
emit('GEN_HAZMAT_WIDTH', zone and ('%.1f'):format(zone.width) or 'nil')
emit('GEN_HAZMAT_RADIUS', zone and ('%.1f'):format(zone.radius) or 'nil')
emit('GEN_HAZMAT_CENTER', zone and ('%.2f,%.2f'):format(zone.x, zone.y) or 'nil')

-- 无货种（旧任务没有 manifest）→ 3 km 内最近泊位
zone = QuestEntityPlacement.GenerateDropZone(
    { x = 878.36, y = -2183.84, z = 30.58 }, 15, 40, 15.0, nil)
emit('GEN_NEAREST_DOCK', zone and zone.dockId or 'nil')

-- 泊位表为空 → 旧的数学偏移 + 圆判定（fallback=circle），radius 必须保留
DOCKS = {}
zone = QuestEntityPlacement.GenerateDropZone(
    { x = 878.36, y = -2183.84, z = 30.58 }, 15, 40, 15.0, 'hazmat_chemicals')
emit('GEN_FALLBACK_DOCK', zone and zone.dockId or 'nil')
emit('GEN_FALLBACK_RADIUS', zone and ('%.1f'):format(zone.radius) or 'nil')
local fdx = zone and (zone.x - 878.36) or 0.0
local fdy = zone and (zone.y + 2183.84) or 0.0
emit('GEN_FALLBACK_DIST', ('%.1f'):format(math.sqrt(fdx * fdx + fdy * fdy)))

io.write(table.concat(OUT, '\n'), '\n')
"""

CLIENT_PROBE = r"""
local RES = arg[1] or error('need resource dir')
local OUT = {}
local function emit(k, v) OUT[#OUT + 1] = tostring(k) .. '|' .. tostring(v) end

-- ── FiveM 客户端桩（顶层只执行 QBCore 赋值 / 函数定义 / 事件注册）──
local QBCore = { Functions = { Notify = function() end } }
exports = setmetatable({}, {
    __index = function(_, name)
        if name == 'qb-core' then
            return { GetCoreObject = function() return QBCore end }
        end
        return {}
    end,
})
RegisterNetEvent = function() end
AddEventHandler = function() end
RegisterCommand = function() end
Citizen = { CreateThread = function() end, Wait = function() end }
PlayerPedId = function() return 0 end
GetVehiclePedIsIn = function() return 0 end
GetVehicleTrailerVehicle = function() return 0 end
DoesEntityExist = function() return false end
GetEntityCoords = function() return { x = 0.0, y = 0.0, z = 0.0 } end
GetEntityHeading = function() return 0.0 end
SetNewWaypoint = function() end
AddBlipForCoord = function() return 0 end
SetBlipSprite = function() end
SetBlipColour = function() end
SetBlipDisplay = function() end
SetBlipAsShortRange = function() end
SetBlipRoute = function() end
SetBlipRouteColour = function() end
BeginTextCommandSetBlipName = function() end
AddTextComponentString = function() end
EndTextCommandSetBlipName = function() end
DrawMarker = function() end
DrawLine = function() end
print = function() end

loadfile(RES .. '/client/quest_entity_placement.lua')()

local DOCK = { x = 0.0, y = 0.0, z = 0.0, heading = 0.0, length = 14.0, width = 4.0, radius = 15.0 }

local function case(name, x, y, heading)
    local inside, aligned, delta, shortfall = QuestPlacementDockState(
        { x = x, y = y, z = 0.0 }, heading, DOCK)
    emit('C_' .. name .. '_INSIDE', tostring(inside))
    emit('C_' .. name .. '_ALIGNED', tostring(aligned))
    emit('C_' .. name .. '_DELTA', ('%.1f'):format(delta))
    emit('C_' .. name .. '_SHORTFALL', ('%.1f'):format(shortfall))
end

case('FRONT', 0.0, 0.0, 0.0)
case('SIDEWAYS', 3.0, 0.0, 0.0)
case('ALONG', 0.0, 3.0, 0.0)
case('TURNED', 0.0, 0.0, 30.0)
case('FAR', 0.0, 20.0, 0.0)

-- 三色状态：矩形外红 / 矩形内未摆正琥珀 / 矩形内且对齐绿
local state, r, g, b = QuestPlacementDockColor(DOCK, { x = 0.0, y = 20.0, z = 0.0 }, 0.0)
emit('COLOR_OUTSIDE', state)
emit('COLOR_OUTSIDE_RGB', ('%d,%d,%d'):format(r, g, b))
state, r, g, b = QuestPlacementDockColor(DOCK, { x = 0.0, y = 0.0, z = 0.0 }, 30.0)
emit('COLOR_MISALIGNED', state)
emit('COLOR_MISALIGNED_RGB', ('%d,%d,%d'):format(r, g, b))
state, r, g, b = QuestPlacementDockColor(DOCK, { x = 0.0, y = 0.0, z = 0.0 }, 0.0)
emit('COLOR_ALIGNED', state)
emit('COLOR_ALIGNED_RGB', ('%d,%d,%d'):format(r, g, b))

io.write(table.concat(OUT, '\n'), '\n')
"""


def _lua_literal(value) -> str:
    """把 JSON 值转成 Lua 表字面量（测试只注入 cargo_docks.json，字段是字符串/数字/布尔）。"""
    if isinstance(value, bool):
        return "true" if value else "false"
    if value is None:
        return "nil"
    if isinstance(value, (int, float)):
        return repr(value)
    if isinstance(value, str):
        escaped = value.replace("\\", "\\\\").replace('"', '\\"')
        return f'"{escaped}"'
    if isinstance(value, list):
        return "{" + ", ".join(_lua_literal(item) for item in value) + "}"
    if isinstance(value, dict):
        return "{" + ", ".join(
            f"[{_lua_literal(key)}] = {_lua_literal(val)}" for key, val in value.items()
        ) + "}"
    raise TypeError(f"无法转成 Lua 字面量：{value!r}")


def _run_probe(tmp_path: Path, name: str, probe_text: str, resource_dir: Path) -> dict[str, str]:
    probe = tmp_path / name
    probe.write_text(probe_text, encoding="utf-8")
    proc = run_probe_process(probe, resource_dir)
    assert proc.returncode == 0, f"Lua 探针失败：\n{proc.stdout}\n{proc.stderr}"
    return parse_output(proc.stdout)


def _server_probe_text() -> str:
    docks = json.loads(DOCKS.read_text(encoding="utf-8"))["docks"]
    return SERVER_PROBE.replace("__DOCKS__", _lua_literal(docks))


def _server_results(tmp_path: Path, resource_dir: Path | None = None) -> dict[str, str]:
    return _run_probe(tmp_path, "server_probe.lua", _server_probe_text(),
                      resource_dir or QUEST)


def _client_results(tmp_path: Path, resource_dir: Path | None = None) -> dict[str, str]:
    return _run_probe(tmp_path, "client_probe.lua", CLIENT_PROBE,
                      resource_dir or QUEST)


def _mutant(tmp_path: Path, relative: str, old: str, new: str) -> Path:
    """把真实源码改出一处坏形状，铺到临时资源根下（探针只加载这一个文件）。"""
    source = QUEST / relative
    text = source.read_text(encoding="utf-8")
    assert old in text, f"反向注入目标不存在（代码形状变了）：{old!r}"
    root = tmp_path / ("mutant_" + relative.replace("/", "_"))
    target = root / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(text.replace(old, new, 1), encoding="utf-8")
    return root


# ── 判定形状 ────────────────────────────────────────────────────────


def _math_problems(results: dict[str, str]) -> list[str]:
    problems: list[str] = []
    for name, (inside, aligned) in MATH_CASES.items():
        got_inside = results.get(f"{name}_INSIDE")
        got_aligned = results.get(f"{name}_ALIGNED")
        if (got_inside, got_aligned) != (str(inside).lower(), str(aligned).lower()):
            problems.append(
                f"{name}: 期望 inside={inside} aligned={aligned}，"
                f"实际 inside={got_inside} aligned={got_aligned}")
    return problems


def test_server_obb_supports_the_four_shapes(tmp_path: Path) -> None:
    problems = _math_problems(_server_results(tmp_path))
    assert not problems, "服务端矩形判定形状不对：\n" + "\n".join(problems)


def test_client_obb_matches_server_for_the_four_shapes(tmp_path: Path) -> None:
    results = _client_results(tmp_path)
    renamed = {key.replace("C_", "", 1): value for key, value in results.items()}
    problems = _math_problems(renamed)
    assert not problems, (
        "客户端与服务端的矩形公式漂移了（会出现客户端亮绿灯 / 服务端拒绝）：\n"
        + "\n".join(problems))


# ── 泊位选择 ────────────────────────────────────────────────────────


def _cargo_problems(results: dict[str, str]) -> list[str]:
    expected = {
        "DOCK_HAZMAT": "dock_la_mesa_dc",       # 目的地是 La Mesa：300 m 内只有它（化工厂在 620 m 外）
        "DOCK_HAZMAT_REASON": "nearest",        # 附近没有 hazmat 泊位 → 退最近
        "DOCK_STEEL": "dock_la_mesa_dc",        # steel_coil → general，命中货种
        "DOCK_STEEL_REASON": "cargo",
        "SYNTH_HAZMAT": "near_general",         # 距离优先：1000 m 外的 hazmat 不算本次卸货点
        "SYNTH_STEEL": "near_general",
        "SYNTH2_HAZMAT": "near_hazmat",         # 都在 300 m 内 → 货种优先（化工厂别和普货混停）
        "SYNTH2_HAZMAT_REASON": "cargo",
        "SYNTH2_STEEL": "near_general",
        "GEN_HAZMAT_DOCK": "dock_la_mesa_dc",    # GenerateDropZone 真的用了选出的泊位
        "GEN_HAZMAT_HEADING": "yes",
        "GEN_HAZMAT_LENGTH": "14.0",
        "GEN_HAZMAT_WIDTH": "4.0",
        "GEN_HAZMAT_RADIUS": "15.0",
        "GEN_HAZMAT_CENTER": "878.36,-2183.84",
        "GEN_NEAREST_DOCK": "dock_la_mesa_dc",  # 无货种 → 最近泊位（≤300 m）
        "GEN_FALLBACK_DOCK": "nil",               # 无泊位 → 旧圆判定
        "GEN_FALLBACK_RADIUS": "15.0",
        "GEN_FALLBACK_DIST": "15.0",
    }
    problems: list[str] = []
    for key, want in expected.items():
        got = results.get(key)
        if got != want:
            problems.append(f"{key}: 期望 {want!r}，实际 {got!r}")
    return problems


def test_cargo_selects_the_matching_dock(tmp_path: Path) -> None:
    problems = _cargo_problems(_server_results(tmp_path))
    assert not problems, "货种 → 泊位映射不对：\n" + "\n".join(problems)


# ── 客户端三色 ──────────────────────────────────────────────────────


def _color_problems(results: dict[str, str]) -> list[str]:
    expected = {
        "COLOR_OUTSIDE": "red",
        "COLOR_MISALIGNED": "amber",
        "COLOR_ALIGNED": "green",
    }
    problems: list[str] = []
    for key, want in expected.items():
        got = results.get(key)
        if got != want:
            problems.append(f"{key}: 期望 {want}，实际 {got}")
    states = {results.get(key) for key in expected}
    if len(states) < 3:
        problems.append(
            f"标记只有 {len(states)} 种状态（{sorted(str(s) for s in states)}）——"
            "玩家分不清「在矩形外 / 进了矩形没摆正 / 已对齐」")
    return problems


def test_client_marker_has_three_color_states(tmp_path: Path) -> None:
    problems = _color_problems(_client_results(tmp_path))
    assert not problems, "客户端标记三色状态不对：\n" + "\n".join(problems)


# ── 反向控制：这些形状必须红 ────────────────────────────────────────


def test_alignment_cannot_degrade_to_distance_only(tmp_path: Path) -> None:
    mutant = _mutant(
        tmp_path, "server/quest_entity_placement.lua",
        "local aligned = delta <= DOCK_ALIGN_TOLERANCE_DEG\n"
        "        or delta >= (180.0 - DOCK_ALIGN_TOLERANCE_DEG)",
        "local aligned = true")
    problems = _math_problems(_server_results(tmp_path, mutant))
    assert any("TURNED" in item for item in problems), (
        "把 aligned 恒 true 后，转角 30° 仍被判为对齐 —— 朝向闸门没有生效：\n"
        + "\n".join(problems))


def test_dock_selection_cannot_ignore_cargo(tmp_path: Path) -> None:
    mutant = _mutant(
        tmp_path, "server/quest_entity_placement.lua",
        "local bucket = cargoKey and CARGO_TO_DOCK[cargoKey] or nil",
        "local bucket = nil")
    problems = _cargo_problems(_server_results(tmp_path, mutant))
    assert any("SYNTH2_HAZMAT" in item for item in problems), (
        "选泊位无视 cargo 后，300 m 内的化工厂泊位被普货泊位顶掉 ——"
        "映射没有在保护任何东西：\n" + "\n".join(problems))


def test_client_two_color_state_is_rejected(tmp_path: Path) -> None:
    mutant = _mutant(
        tmp_path, "client/quest_entity_placement.lua",
        "    if not aligned then return 'amber', 242, 180, 45 end\n", "")
    problems = _color_problems(_client_results(tmp_path, mutant))
    assert any("只有 2 种状态" in item for item in problems), (
        "客户端只保留两色（琥珀分支被删）却没被测试抓到：\n" + "\n".join(problems))


# ── 泊位必须画得出来：type 1 是圆，不能拿来画矩形 ──────────────────────────


def _marker_problems(text: str) -> list[str]:
    problems: list[str] = []
    # 单个 DrawMarker 传 (length, width) 只会画出圆盘（真机：一坨直径 14 m 的绿）
    if "zone.length, zone.width, 1.0" in text:
        problems.append("仍然用一个 DrawMarker 传 (length, width) —— type 1 是圆，画不出矩形")
    # 必须有点阵：DockLocalToWorld + 多处 DrawMarker
    if "DockLocalToWorld" not in text:
        problems.append("没有局部坐标→世界坐标的转换（点阵拼不出旋转矩形）")
    # 点阵：必须有一个 dot() 助手 + 按行列循环布点（不是手写十几个 DrawMarker）
    if "local function dot(" not in text:
        problems.append("没有 dot() 布点助手")
    if "for i = 0, cols" not in text or "for j = 0, rows" not in text:
        problems.append("没有按长度/宽度行列布点（点阵会随泊位加长变稀疏）")
    # 角柱让长轴可读
    if "0.55, 2.6" not in text:
        problems.append("没有四角立柱（远处看不出长轴朝向）")
    # 车头方向指引（玩家要求：方向也得做标识）
    if "chevron(" not in text:
        problems.append("没有车头方向指示（V 形箭头）")
    return problems


def test_dock_marker_is_built_from_marker_grid():
    text = (QUEST / "client/quest_entity_placement.lua").read_text(encoding="utf-8")
    problems = _marker_problems(text)
    assert not problems, "\n".join(problems)


def test_single_big_marker_is_rejected():
    text = (QUEST / "client/quest_entity_placement.lua").read_text(encoding="utf-8")
    broken = text.replace(
        "    local halfLength = zone.length / 2\n    local halfWidth = zone.width / 2",
        "    DrawMarker(1, zone.x, zone.y, z, 0,0,0, 0,0,zone.heading,"
        " zone.length, zone.width, 1.0, r,g,b,110,false,false,0,false,nil,nil,false)\n"
        "    local halfLength = zone.length / 2\n    local halfWidth = zone.width / 2",
        1,
    )
    assert broken != text, "反向控制没生效"
    assert _marker_problems(broken), "塞回单个大 marker 却没被抓住"


# ── 朝向约定：GTA 的 0°=北，别再写回数学约定 ────────────────────────────


def test_heading_convention_is_gta_not_math():
    """真机症状：HUD 一直显示「对齐 90°」，车明明顺着泊位停。"""
    for relative in ("server/quest_entity_placement.lua",
                     "client/quest_entity_placement.lua"):
        text = (QUEST / relative).read_text(encoding="utf-8")
        assert "dx * sinH + dy * cosH" in text, (
            f"{relative} 的矩形判定没在用 GTA 朝向约定（长轴 = (sin h, cos h)）——"
            "写成数学约定会差 90°，所有车都被判成没摆正"
        )
        assert "dx * math.cos(rad) - dy * math.sin(rad)" not in text, (
            f"{relative} 里还留着旧的数学约定旋转"
        )


# ── 朝向只是建议，不能拦交付 ──────────────────────────────────────────


def test_alignment_is_advisory_not_a_gate():
    """2026-12-08 玩家要求：落在区内就算卸好，车头方向只作提示。

    真机症状（改之前）：半挂在新手手里 20° 容差根本对不齐，一直弹「车没摆正」。
    """
    server = (QUEST / "server/quest_entity_placement.lua").read_text(encoding="utf-8")
    client = (QUEST / "client/quest_entity_placement.lua").read_text(encoding="utf-8")
    assert "if inside and not aligned then" not in server, (
        "服务端又把「没摆正」当成了拒绝条件"
    )
    assert "if not inside or not aligned then" not in client, (
        "客户端又把「没摆正」当成不推进的条件"
    )
    # 只保留 inside 作为门槛
    assert "if not inside then" in server
    assert "if not inside then" in client
