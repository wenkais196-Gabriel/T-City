"""欧卡货运左上角 HUD 的静态接线（本次）。

* #cargo 与热狗 #status / 出租车 #taxi / 公交 #bus 同锚点同宽度；
* 9 个卡片字段 id 齐全；
* 倒计时段落不再逐秒 Notify（连续量只进 HUD，屏幕只发跳变点）。

反向控制：改 #cargo 的左上角或把 Notify 塞回倒计时段落，对应断言必须红。
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]  # T-CityLite.base/
QUEST = BASE / "resources" / "[custom]" / "custom-quest"

CARGO_IDS = (
    "cargo-title",
    "cargo-state",
    "cargo-plate",
    "cargo-left",
    "cargo-dist",
    "cargo-dmg",
    "cargo-target",
    "cargo-bar",
    "cargo-hint",
)


def _html() -> str:
    return (QUEST / "html" / "vendor.html").read_text(encoding="utf-8")


def _anchor(html: str, selector: str) -> tuple[int, int, int]:
    match = re.search(
        re.escape(selector)
        + r"\{position:absolute;left:(\d+)px;top:(\d+)px;width:(\d+)px",
        html,
    )
    assert match, f"{selector} 找不到左上角锚点定义（left/top/width）"
    return tuple(int(group) for group in match.groups())  # type: ignore[return-value]


def _assert_four_cards_share_anchor(html: str) -> None:
    anchors = {
        selector: _anchor(html, selector)
        for selector in ("#status", "#taxi", "#bus", "#cargo")
    }
    assert len(set(anchors.values())) == 1, f"四张卡锚点必须一致：{anchors}"
    assert anchors["#cargo"] == (26, 26, 340), f"左上角约定是 26/26/340，实际 {anchors['#cargo']}"


def test_cargo_card_shares_hotdog_taxi_bus_anchor():
    _assert_four_cards_share_anchor(_html())


def test_cargo_card_has_all_nine_fields_and_is_wired():
    html = _html()
    assert 'id="cargo"' in html, "vendor.html 里没有货运 HUD 容器"
    for element in CARGO_IDS:
        assert f'id="{element}"' in html, f"货运卡片缺字段 {element}"
    assert "d.action === 'cargo'" in html, "vendor.html 没有 cargo NUI 分支"

    manifest = (QUEST / "fxmanifest.lua").read_text(encoding="utf-8")
    assert "'client/quest_logistics_hud.lua'" in manifest, "货运 HUD 脚本没有进 fxmanifest"

    client = (QUEST / "client" / "quest_logistics_hud.lua").read_text(encoding="utf-8")
    assert "action = 'cargo'" in client, "客户端没有发 SendNUIMessage({ action = 'cargo' })"


def _countdown_block(source: str) -> str:
    start = source.index("-- [cargo-countdown] begin")
    end = source.index("-- [cargo-countdown] end", start)
    return source[start:end]


def test_countdown_paragraph_has_no_per_tick_notify():
    source = (QUEST / "client" / "quest_logistics_client.lua").read_text(encoding="utf-8")
    block = _countdown_block(source)
    assert "QBCore.Functions.Notify" not in block, (
        "倒计时段落仍在直接 Notify：连续量只该进 HUD，屏幕只发跳变点"
    )
    assert "entityTrackerCountdownNotice(" in block, "倒计时段落没有改走跳变点 helper"
    # 跳变点仍在：首次 <=60 秒 + 归零。
    assert "⏰ 剩余 1 分钟" in source
    assert "❌ 超时" in source
    assert "剩余时间: %d:%02d" not in source, "旧的逐秒剩余时间文案还在"


def test_mutating_cargo_anchor_is_detected():
    html = _html()
    broken = html.replace(
        "#cargo{position:absolute;left:26px;top:26px;",
        "#cargo{position:absolute;left:30px;top:26px;",
        1,
    )
    assert broken != html, "反向控制没生效：#cargo 锚点没被改掉"
    with pytest.raises(AssertionError):
        _assert_four_cards_share_anchor(broken)


def test_injecting_notify_back_into_countdown_is_detected():
    source = (QUEST / "client" / "quest_logistics_client.lua").read_text(encoding="utf-8")
    block = _countdown_block(source)
    broken = block.replace(
        "local before = EntityTracker.countdownRemaining",
        "QBCore.Functions.Notify('⏰ 剩余时间', 'error', 4000)\n"
        "            local before = EntityTracker.countdownRemaining",
        1,
    )
    assert broken != block, "反向控制没生效：Notify 没被塞回倒计时段落"
    assert "QBCore.Functions.Notify" in broken


# ── 「剩余」列必须读交付时限，不是违规倒计时 ───────────────────────────────


def _hud_source() -> str:
    return (QUEST / "client" / "quest_logistics_hud.lua").read_text(encoding="utf-8")


def _countdown_fn(source: str) -> str:
    match = re.search(
        r"local function CargoHudCountdownSec\(\).*?\nend", source, re.S
    )
    assert match, "HUD 里找不到 CargoHudCountdownSec"
    body = match.group(0)
    # 注释里会提到被淘汰的那个导出（说明为什么换掉），判据只看代码行
    return "\n".join(
        line for line in body.splitlines() if not line.strip().startswith("--")
    )


def test_cargo_left_column_reads_delivery_timer_not_violation_timer():
    """真机：卡片停在 2:30 不动 —— 因为读的是「脱钩违规倒计时」（不违规就不走）。"""
    hud = _hud_source()
    fn = _countdown_fn(hud)
    assert "GetTransportTimer" in fn, "「剩余」列没有读交付时限（par_min 起算的那个）"
    assert "GetLogisticsCountdown" not in fn, (
        "「剩余」列又读回违规倒计时了 —— 不违规时它会一直停在初值，卡片看起来不走"
    )
    # 违规倒计时仍然要有地方用（胶囊告警），只是不能当主计时。
    assert "GetLogisticsCountdown" in hud, "违规倒计时被整体删了，胶囊没有告警来源"


def test_swapping_timer_source_back_is_detected():
    hud = _hud_source()
    fn = _countdown_fn(hud)
    broken = fn.replace("GetTransportTimer", "GetLogisticsCountdown")
    assert broken != fn, "反向控制没生效"
    assert "GetTransportTimer" not in broken
    assert "GetLogisticsCountdown" in broken


def test_transport_timer_is_exported_for_hud():
    source = (QUEST / "client" / "quest_logistics_client.lua").read_text(encoding="utf-8")
    assert "exports('GetTransportTimer'" in source, (
        "客户端没有导出 GetTransportTimer —— HUD 读不到交付时限"
    )
