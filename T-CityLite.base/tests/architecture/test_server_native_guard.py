"""服务端脚本不许调客户端原生（调用即 nil，整条校验/结算静默失败）。

真机案例：`quest_logistics_validators.lua` 的交付校验里直接 `GetVehicleTrailerVehicle(veh)`
—— 这是客户端原生，服务端恒为 nil → `attempt to call a nil value` → 校验器返回失败，
玩家永远交不了货，日志里也只有一句「validator failed」。

反向校验：把原生调用塞回一个 server 文件，`server_native_calls` 必须报出来。
"""

from __future__ import annotations

import re
from pathlib import Path

BASE = Path(__file__).resolve().parents[2]

#: 只在客户端存在的原生（服务端调用会抛 'attempt to call a nil value'）。
#: 只收「已在真机日志里确认」的：GetVehiclePedIsIn / SetVehicleDoorsLocked 服务端可用
#: （仓库里 20+ 处在 server 侧调用且运行正常），别把它们塞进来。
CLIENT_ONLY_NATIVES = (
    "GetVehicleTrailerVehicle",
    "IsVehicleAttachedToTrailer",
    "SetEntityInvincible",
)

CALL_RE = re.compile(r"\b(" + "|".join(CLIENT_ONLY_NATIVES) + r")\s*\(")


def _server_files() -> list[Path]:
    roots = [
        BASE / "resources/[custom]",
        BASE / "resources/[qb]",
    ]
    files: list[Path] = []
    for root in roots:
        files.extend(root.glob("*/server/**/*.lua"))
    return sorted(files)


def server_native_calls(files: list[Path] | None = None) -> list[str]:
    """返回 `path:line 原生名` 形式的问题清单。"""
    problems: list[str] = []
    for path in files if files is not None else _server_files():
        for lineno, line in enumerate(
            path.read_text(encoding="utf-8", errors="replace").splitlines(), 1
        ):
            stripped = line.strip()
            if stripped.startswith("--"):
                continue
            for match in CALL_RE.finditer(line):
                try:
                    shown = path.relative_to(BASE).as_posix()
                except ValueError:
                    shown = str(path)
                problems.append(f"{shown}:{lineno} {match.group(1)}")
    return problems


def test_client_only_native_mutation_rejects(tmp_path: Path):
    """真实仓库必须干净；塞一个客户端原生调用必须被抓到。"""
    assert not server_native_calls(), "\n".join(server_native_calls())

    bad = tmp_path / "server" / "bad.lua"
    bad.parent.mkdir(parents=True)
    bad.write_text(
        "local trailer = GetVehicleTrailerVehicle(veh)\n"
        "local attached = IsVehicleAttachedToTrailer(veh)\n",
        encoding="utf-8",
    )
    problems = server_native_calls([bad])
    assert len(problems) == 2, problems
    assert any("GetVehicleTrailerVehicle" in item for item in problems)
