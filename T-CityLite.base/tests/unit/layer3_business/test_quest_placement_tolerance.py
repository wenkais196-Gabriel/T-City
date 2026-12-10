"""卸货判定的两个真机坑（2026-12-08，集装箱单卡在交付步）。

日志证据：

```
DropZone generated: (2115.0, 4800.0, 41.0) radius=15m
Position check: trailer=(2099.3,4797.6,43.3) zone=(2115,4800,41) dist=16.1 radius=15.0
```

1. **判的是挂车中心点，却拿区半径直接比**：半挂车长 12–13 m，拖头倒进圈里时中心天然
   还在圈外 —— 16.1 m vs 15 m，「还差 1 米」，玩家在区内怎么倒都过不了。
2. **客户端发完请求就把节点关了**：服务端随后拒绝，玩家再倒回去也不会重新判定 → 卡死。

反向控制：把容差改成 0、或把 `PlacementNode.active = false` 塞回发送之后，对应断言必须红。
"""

from __future__ import annotations

import re
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
QUEST = BASE / "resources/[custom]/custom-quest"
SERVER = QUEST / "server/quest_entity_placement.lua"
CLIENT = QUEST / "client/quest_entity_placement.lua"


def _read(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace")


def placement_problems(
    server_text: str | None = None, client_text: str | None = None
) -> list[str]:
    problems: list[str] = []
    server = server_text if server_text is not None else _read(SERVER)
    client = client_text if client_text is not None else _read(CLIENT)

    # 1. 容差：必须存在「挂车自身长度」余量，且真的加到判定上
    margin = re.search(r"local TRAILER_HALF_LENGTH_M = ([\d.]+)", server)
    if not margin:
        problems.append("服务端没有挂车长度余量常量 —— 16.1 m vs 15 m 会永远判失败")
    else:
        if float(margin.group(1)) <= 0:
            problems.append("挂车长度余量被写成 0，等于没有")
        if "zone.radius + TRAILER_HALF_LENGTH_M" not in server:
            problems.append("余量算了但没加到判定条件上")

    # 2. 客户端不能在发完请求后立刻关节点（服务端可能拒绝并要求重倒）
    for match in re.finditer(
        r"TriggerServerEvent\('quest:server:placementComplete'.{0,400}?\)\s*\n",
        client,
        re.S,
    ):
        tail = client[match.end():match.end() + 200]
        if "PlacementNode.active = false" in tail.split("end")[0]:
            problems.append(
                "客户端发完 placementComplete 就关节点 —— 服务端拒绝后玩家无法重新判定"
            )
            break

    return problems


def test_placement_tolerance_and_retry_are_intact():
    problems = placement_problems()
    assert not problems, "\n".join(problems)


def test_zero_tolerance_is_rejected():
    mutated = _read(SERVER).replace("local TRAILER_HALF_LENGTH_M = 8.0",
                                    "local TRAILER_HALF_LENGTH_M = 0")
    problems = placement_problems(server_text=mutated)
    assert any("等于没有" in item for item in problems), problems


def test_closing_node_after_send_is_rejected():
    text = _read(CLIENT)
    broken = text.replace(
        "            -- 同上：节点留给服务端清（服务端可能按挂车位置拒绝、要求重新倒入）。",
        "            PlacementNode.active = false\n            ClearDropZoneVisuals()",
        1,
    )
    assert broken != text, "反向控制没生效"
    problems = placement_problems(client_text=broken)
    assert any("关节点" in item for item in problems), problems


# ── 重连后状态自愈：客户端持有的节点必须重挂，但不能重放服务端推进的节点 ──────


def _rearm_block() -> str:
    source = (QUEST / "server" / "main.lua").read_text(encoding="utf-8")
    match = re.search(
        r"local function rearmCurrentNode\(source\).*?\nend\n", source, re.S
    )
    assert match, "custom-quest 没有 rearmCurrentNode（重连后节点不会自愈）"
    return match.group(0)


def test_reconnect_rearms_client_side_nodes_only():
    block = _rearm_block()
    for node_type in ("placement", "interact", "reach"):
        assert f"{node_type} = true" in block, f"重挂白名单缺 {node_type}"
    for server_type in ("validator", "script_trigger", "auto"):
        assert f"{server_type} = true" not in block, (
            f"重挂白名单里出现了服务端推进的节点 {server_type} —— 会重复推进/重复发奖"
        )
    assert "QuestNodes.ExecuteNode" in block


def test_rearm_is_wired_to_player_loaded():
    source = (QUEST / "server" / "main.lua").read_text(encoding="utf-8")
    assert "QBCore:Server:PlayerLoaded" in source
    assert "rearmCurrentNode(source)" in source
