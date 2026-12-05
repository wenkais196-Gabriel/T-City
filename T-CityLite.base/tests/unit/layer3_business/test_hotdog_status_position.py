"""#508 — 热狗状态板固定在左上角，不再压住左下系统通知区。

真机 2026-12-05：状态板（热狗摊 / 摊位 / 原料 / 成品 / 押金 / 租金 / 收入 /
顾客正在走来）原来 `left:26px;bottom:210px`，正好盖住左下角的系统通知；
现在改成 `left:26px;top:26px`，距上/左都 ≥24px。

custom-quest 的 NUI 是静态页，没有构建步骤；本文件直接读 `html/vendor.html`：
  * 正向：`#status` 必须用 top/left 锚定，不许再出现 bottom；
  * 几何：1280×720 与 2560×1440 下都不出屏，也不碰到居中的顶部通知条；
  * 反向：把 top 改回 bottom（或把左边距压到 8px）必须判红。
"""
from __future__ import annotations

import re
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
HTML = BASE / "resources/[custom]/custom-quest/html/vendor.html"

#: #status 的 CSS 规则体（只匹配选择器恰好是 #status 的那条，不含 .top/.grid 等）。
STATUS_RULE_RE = re.compile(r"#status\{([^}]*)\}", re.S)

MIN_MARGIN_PX = 24.0
VIEWPORTS = ((1280, 720), (2560, 1440))
#: custom-notify 的顶部 toast 居中、max-width 480px：1280 宽时左边缘 ≥400px。
#: 状态板右边缘必须停在它左边，才算“不与顶部通知条重叠”。
TOP_TOAST_LEFT_EDGE_1280 = 1280 / 2 - 480 / 2


def status_rule(html: str) -> str:
    match = STATUS_RULE_RE.search(html)
    assert match, "vendor.html 里找不到 #status{...} 规则"
    return match.group(1)


def px(rule: str, prop: str) -> float | None:
    match = re.search(
        rf"(?:^|;)\s*{re.escape(prop)}\s*:\s*(-?\d+(?:\.\d+)?)px", rule)
    return float(match.group(1)) if match else None


def layout_errors(rule: str) -> list[str]:
    """把 #status 规则体翻译成可读的错误列表；空列表 = 位置合格。"""
    errors: list[str] = []
    top = px(rule, "top")
    left = px(rule, "left")

    if top is None:
        errors.append("状态板缺少 top 锚定（没有移到左上角）")
    if left is None:
        errors.append("状态板缺少 left 锚定")
    if re.search(r"(?:^|;)\s*bottom\s*:", rule):
        errors.append("状态板仍用 bottom 锚定，会压住左下系统通知区/小地图")
    if top is not None and top < MIN_MARGIN_PX:
        errors.append(f"top={top:g}px < {MIN_MARGIN_PX:g}px 安全边距")
    if left is not None and left < MIN_MARGIN_PX:
        errors.append(f"left={left:g}px < {MIN_MARGIN_PX:g}px 安全边距")
    if top is not None and top >= min(height for _, height in VIEWPORTS):
        errors.append(f"top={top:g}px 在 720p 下已经出屏")

    width = px(rule, "width")
    if width is None:
        width = px(rule, "min-width")
    if width is None:
        errors.append("状态板没有宽度，无法证明 1280/2560 下不出屏")
    elif left is not None:
        for viewport_width, _ in VIEWPORTS:
            if left + width > viewport_width:
                errors.append(
                    f"{viewport_width}px 宽下右边缘 {left + width:g}px 出屏")
        if left + width > TOP_TOAST_LEFT_EDGE_1280:
            errors.append(
                f"状态板右边缘 {left + width:g}px 会碰到居中的顶部通知条"
                f"（1280 宽时其左边缘 {TOP_TOAST_LEFT_EDGE_1280:g}px）")

    # 视口再窄/再矮也不出屏：CSS 自己夹住宽高。
    if "calc(100vw - 52px)" not in rule:
        errors.append("缺少 max-width:calc(100vw - 52px) 的水平安全边距")
    if "calc(100vh - 52px)" not in rule:
        errors.append("缺少 max-height:calc(100vh - 52px) 的垂直安全边距")

    return errors


def test_status_board_is_anchored_top_left():
    rule = status_rule(HTML.read_text(encoding="utf-8"))
    assert layout_errors(rule) == []


def test_reverse_bottom_anchor_is_rejected():
    """把 top 改回 bottom 必须红：这正是 #508 要修的原始形状。"""
    html = HTML.read_text(encoding="utf-8")
    assert "top:26px" in html, "变异点不唯一，先更新反向用例"
    broken_rule = status_rule(html.replace("top:26px", "bottom:210px", 1))

    errors = layout_errors(broken_rule)
    assert errors, "改回 bottom 锚定后检查仍然通过 —— top 断言没有咬住"
    assert any("top" in error for error in errors), errors


def test_reverse_tight_left_margin_is_rejected():
    """左边距压到 8px 也必须红，否则“≥24px”只是一句注释。"""
    html = HTML.read_text(encoding="utf-8")
    assert "left:26px" in html, "变异点不唯一，先更新反向用例"
    broken_rule = status_rule(html.replace("left:26px", "left:8px", 1))

    errors = layout_errors(broken_rule)
    assert errors, "左边距改成 8px 后检查仍然通过 —— 安全边距断言没有咬住"
    assert any("left" in error for error in errors), errors
