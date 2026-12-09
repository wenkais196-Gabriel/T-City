"""S9 bugfix — 警医直升机客户端必须用单参数的 `HasLicense(certType)`。

`custom-certificates` 有两个同名 export，签名不同：

* 客户端 `exports('HasLicense', function(certType))`（client/main.lua）——
  客户端本来就只有自己的执照投影，不需要 server id；
* 服务端 `exports('HasLicense', function(source, certType))`（server/main.lua）。

`custom-police` 与 `qb-ambulancejob` 的客户端把 server id 也传了进去：

    exports['custom-certificates']:HasLicense(GetPlayerServerId(PlayerId()), 'pilot')

客户端收到的 `certType` 是数字 server id，`GetQualStatus(数字)` 必为 unclaimed，
于是**所有持证玩家都会被拒绝申领直升机**；`'pilot'` 作为多余参数被直接丢弃。

本测试静态钉住两个调用点的形状，并反向注入旧形状确认会红。
"""

from __future__ import annotations

import re
from pathlib import Path

from lua_probe import write_mutant_file

BASE = Path(__file__).resolve().parents[3]
RESOURCES = BASE / "resources"
POLICE_CLIENT = RESOURCES / "[custom]" / "custom-police" / "client" / "job.lua"
AMBULANCE_CLIENT = RESOURCES / "[qb]" / "qb-ambulancejob" / "client" / "job.lua"
CERT_CLIENT = RESOURCES / "[custom]" / "custom-certificates" / "client" / "main.lua"
CERT_SERVER = RESOURCES / "[custom]" / "custom-certificates" / "server" / "main.lua"

_PILOT_EXPORT = r"exports\[\s*['\"]custom-certificates['\"]\s*\]\s*:\s*HasLicense\s*\("
BAD_CALL = re.compile(_PILOT_EXPORT + r"\s*GetPlayerServerId\b")
GOOD_PILOT_CALL = re.compile(_PILOT_EXPORT + r"\s*['\"]pilot['\"]\s*\)")


def _client_call_problems(text: str) -> list[str]:
    """返回一个客户端源码里的签名问题；空列表 = 合规。"""
    problems: list[str] = []
    if BAD_CALL.search(text):
        problems.append("客户端 HasLicense 仍然多传了 server id（第二参数会被丢弃）")
    if not GOOD_PILOT_CALL.search(text):
        problems.append("找不到 HasLicense('pilot') 的单参数调用（守卫可能被删/改坏）")
    return problems


def test_police_and_ambulance_clients_use_single_arg_has_license():
    for path in (POLICE_CLIENT, AMBULANCE_CLIENT):
        problems = _client_call_problems(path.read_text(encoding="utf-8"))
        assert not problems, f"{path.relative_to(BASE).as_posix()}：" + "；".join(problems)


def test_no_resource_lua_still_passes_a_server_id_to_the_client_shape():
    """全 resources 扫描：`HasLicense(GetPlayerServerId(...)` 只应存在于历史文档，不应在代码里。"""
    offenders = []
    for path in RESOURCES.rglob("*.lua"):
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            text = path.read_text(encoding="utf-8", errors="replace")
        if BAD_CALL.search(text):
            offenders.append(path.relative_to(BASE).as_posix())
    assert not offenders, "客户端 HasLicense 仍多传 server id：" + "、".join(sorted(offenders))


def test_export_signatures_stay_split_between_client_and_server():
    """防止“修客户端”时把服务端 `(source, certType)` 一起改错。"""
    client = CERT_CLIENT.read_text(encoding="utf-8")
    server = CERT_SERVER.read_text(encoding="utf-8")
    assert re.search(
        r"exports\(\s*['\"]HasLicense['\"]\s*,\s*function\s*\(\s*certType\s*\)", client
    ), "客户端 HasLicense 不再是单参数 (certType)"
    assert re.search(
        r"exports\(\s*['\"]HasLicense['\"]\s*,\s*function\s*\(\s*source\s*,\s*certType\s*\)",
        server,
    ), "服务端 HasLicense 不再是 (source, certType)"


def test_reverse_injection_old_call_shape_is_red(tmp_path):
    """把单参数调用改回旧形状，校验函数必须报红（反向注入）。"""
    mutant = write_mutant_file(
        POLICE_CLIENT,
        tmp_path / "job.lua",
        "HasLicense('pilot')",
        "HasLicense(GetPlayerServerId(PlayerId()), 'pilot')",
    )
    problems = _client_call_problems(mutant.read_text(encoding="utf-8"))
    assert problems, "旧的双参数调用形状没有被校验函数拦下"

    # 反向再确认：合法形状不应产生问题。
    assert not _client_call_problems(POLICE_CLIENT.read_text(encoding="utf-8"))
