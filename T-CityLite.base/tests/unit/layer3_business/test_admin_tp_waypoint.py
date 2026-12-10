"""管理员传送 `/tpwp` 的两条底线：判权在服务端、落地必须真的找地面。

为什么单独钉：
  * qb-core 自带 `/tpm` 注册成 restricted 命令 —— 本机没配 ACE principal 时**静默不存在**，
    玩家只看到「命令没反应」；我们这条注册成 user + 自己判权，所以**判权绝不能漏**，
    漏了就是任何玩家都能瞬移。
  * 传送落点不能直接 `SetEntityCoords(x, y, 850)` 了事：必须逐 25 m 下降找地面，
    否则人会卡在屋顶 / 落进虚空。

反向校验（名字带 rejects）：把服务端的 HasPermission 判权删掉、或把客户端的
GetGroundZFor_3dCoord 换成直接落地，对应断言必须红。
"""

from __future__ import annotations

import re
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
SERVER = BASE / "resources/[custom]/custom-admin/server/commands.lua"
CLIENT = BASE / "resources/[custom]/custom-admin/client/tp_waypoint.lua"
MANIFEST = BASE / "resources/[custom]/custom-admin/fxmanifest.lua"


def _read(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace")


def tpwp_problems(
    server_text: str | None = None,
    client_text: str | None = None,
    manifest_text: str | None = None,
) -> list[str]:
    problems: list[str] = []
    server = server_text if server_text is not None else _read(SERVER)
    client = client_text if client_text is not None else _read(CLIENT)
    manifest = manifest_text if manifest_text is not None else _read(MANIFEST)

    if "Commands.Add('tpwp'" not in server:
        problems.append("服务端没有注册 /tpwp")
    block = re.search(r"Commands\.Add\('tpwp'.*?\nend, '\w+'\)", server, re.S)
    if not block:
        problems.append("找不到 /tpwp 的命令块（无法判定判权）")
    else:
        body = block.group(0)
        # 判权写成 helper（canTeleport），所以这里既认内联 HasPermission，也认对 helper 的调用；
        # 但 helper 自己必须在文件里真的查了 HasPermission，否则等于没判。
        if "HasPermission" not in body and "canTeleport(src)" not in body:
            problems.append("/tpwp 没有判权 —— 任何玩家都能瞬移")
        if "canTeleport(src)" in body and "HasPermission" not in server:
            problems.append("canTeleport 没有查 HasPermission —— 判权是空壳")
        if "TriggerClientEvent('custom-admin:client:tpToWaypoint', src)" not in body:
            problems.append("/tpwp 没有把目标玩家带回客户端")

    if "RegisterNetEvent('custom-admin:client:tpToWaypoint'" not in client:
        problems.append("客户端没有处理 custom-admin:client:tpToWaypoint")
    if "GetGroundZFor_3dCoord" not in client:
        problems.append("客户端没有找地面高度（会卡屋顶/落虚空）")
    if "GetFirstBlipInfoId(8)" not in client:
        problems.append("客户端没有读地图标点")
    # 找地面必须先把 ped 挪到目标列再探（第一版只在原地探 → 任何标点都报「找不到地面」）
    if "SetPedCoordsKeepVehicle(ped, x, y, Z_START)" not in client:
        problems.append("找地面时没有把 ped 挪到目标列 —— 目标区域没加载，永远找不到地面")
    # 找不到地面时必须回原处（否则 ped 停在 950 m 高空，解冻就是自由落体）
    if "from.x, from.y, from.z" not in client:
        problems.append("失败路径没有把人放回原处 —— 会从高空坠落")

    if "client/tp_waypoint.lua" not in manifest:
        problems.append("fxmanifest 没有加载 client/tp_waypoint.lua")
    return problems


def test_admin_tp_waypoint_guards_reject_missing_permission():
    assert not tpwp_problems(), "\n".join(tpwp_problems())

    stripped = re.sub(
        r"if not canTeleport\(src\) then.*?return\r?\n    end",
        "",
        _read(SERVER),
        flags=re.S,
    )
    problems = tpwp_problems(server_text=stripped)
    assert any("判权" in item for item in problems), problems


def test_admin_tp_waypoint_rejects_ungrounded_teleport():
    assert not tpwp_problems(), "\n".join(tpwp_problems())

    mutated = _read(CLIENT).replace("GetGroundZFor_3dCoord", "NoGroundLookup")
    problems = tpwp_problems(client_text=mutated)
    assert any("地面" in item for item in problems), problems


def test_admin_tp_waypoint_rejects_unregistered_client_file():
    assert not tpwp_problems(), "\n".join(tpwp_problems())

    mutated = _read(MANIFEST).replace("'client/tp_waypoint.lua',", "")
    problems = tpwp_problems(manifest_text=mutated)
    assert any("fxmanifest" in item for item in problems), problems
