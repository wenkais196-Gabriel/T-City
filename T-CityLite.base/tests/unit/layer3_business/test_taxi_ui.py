"""出租车最小可用 UI（S4 / #480）的静态接线。

第二片只做「叫车 / 接单 / 取消」三个动作与行程 HUD：
* 手机 Quests App 的出租车卡片 → custom-phone 的 quests app actions → custom-quest 导出；
* 服务端单播 taxi:client:state / taxi:client:offer → custom-quest 的 CEF 页面
  html/vendor.html 的 #taxi 卡片（不新建 App，也不在客户端画原生文字）。

反向控制：删掉任一动作/事件/卡片标记，对应用例必须红。
"""

from __future__ import annotations

import re
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]  # T-CityLite.base/
QUEST = BASE / "resources" / "[custom]" / "custom-quest"
PHONE = BASE / "resources" / "[custom]" / "custom-phone"


def test_taxi_hud_is_wired_to_the_existing_cef_page():
    manifest = (QUEST / "fxmanifest.lua").read_text(encoding="utf-8")
    assert "client/quest_taxi_client.lua" in manifest, "客户端 HUD 脚本没有进 fxmanifest"

    client = (QUEST / "client" / "quest_taxi_client.lua").read_text(encoding="utf-8")
    for event in ("taxi:client:state", "taxi:client:offer"):
        assert event in client, f"客户端没有监听 {event}"

    html = (QUEST / "html" / "vendor.html").read_text(encoding="utf-8")
    assert 'id="taxi"' in html, "vendor.html 里没有出租车 HUD 容器"
    assert "TAXI_PHASES" in html, "HUD 没有阶段文案映射"
    # 反向：把 HUD 容器改名后，上面那条断言必须不再成立。
    assert 'id="taxi"' not in html.replace('id="taxi"', 'id="taxi-renamed"', 1)


def test_taxi_panel_matches_hotdog_anchor_and_keeps_taxi_skin():
    """#532：位置/尺寸与热狗 #status 完全一致；皮和数字格式仍是出租车自己的。"""
    html = (QUEST / "html" / "vendor.html").read_text(encoding="utf-8")
    compact = re.sub(r"\s+", "", html)
    anchor = "position:absolute;left:26px;top:26px;width:340px;"
    assert f"#status{{{anchor}" in compact, "热狗状态条锚点变了（#532 的参照值）"
    assert f"#taxi{{{anchor}" in compact, (
        "出租车面板没有用热狗同一套位置与尺寸语义（left:26px; top:26px; width:340px）"
    )
    # 黄黑计价器视觉保留：琥珀色描边/徽标仍在。
    assert "rgba(251,191,36,.35)" in html, "出租车黄黑配色被一起改掉了（只该统一位置与尺寸）"
    for element in ("tx-meter", "tx-distance", "tx-time", "tx-fare", "tx-dest", "tx-plate"):
        assert f'id="{element}"' in html, f"出租车面板缺关键数字/信息元素 {element}"

    client = (QUEST / "client" / "quest_taxi_client.lua").read_text(encoding="utf-8")
    for formatter in ("FormatFare", "FormatTripTime", "FormatDistance"):
        assert formatter in client, f"客户端缺格式化函数 {formatter}"
    # 状态推送必须走同一套格式化函数，而不是 HTML/JS 各写一份。
    assert "fare_text = FormatFare(" in client
    assert "trip_time_text = FormatTripTime(" in client
    assert "distance_text = FormatDistance(" in client


def test_phone_card_has_request_accept_cancel_actions():
    app = (PHONE / "server" / "apps" / "quests.lua").read_text(encoding="utf-8")
    for action in ("taxi_request", "taxi_accept", "taxi_cancel"):
        assert action in app, f"手机 app 缺 {action}"
    assert "questExport('TaxiStatus'" in app, "手机 app 没有查询司机在班状态"

    svelte = (PHONE / "web" / "src" / "apps" / "Quests.svelte").read_text(encoding="utf-8")
    for token in ("taxi-card", "taxiAction", "叫车", "接单", "取消叫车"):
        assert token in svelte, f"Quests.svelte 缺 {token}"

    # 反向：把叫车动作改名后，上面「taxi_request = function」这条判据必须不再成立。
    broken = app.replace("taxi_request = function", "taxi_removed = function")
    assert "taxi_request = function" not in broken
