# -*- coding: utf-8 -*-
"""#492 — RegisterFontFile 在本 build 不生效，启动时不该再打字体失败告警。

真机每次启动都会打 `⚠️ 中文字体加载失败，界面文字会显示成方块`（外加 FiveM 自己的
`unknown font file`），但代码注释早已写明本 build 不支持 RegisterFontFile、
中文一律走 NUI —— 这条 print 只是已知限制的噪音，排查时还得每次多看一眼。

修复：删掉两个热狗客户端里的这句 print，并在注册调用 / 预览渲染旁写清
「本 build 不支持，中文一律走 NUI，别指望 DrawText」；字体注册调用与字体文件都保留
（将来换 build 可以直接生效，NUI 渲染路径未改动）。

本文件是静态断言：真实仓库里不许再出现「print + 中文字体加载失败」；
反向校验把同一句 print 加回去必须红。
"""
from __future__ import annotations

from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
QUEST = BASE / "resources/[custom]/custom-quest"
VENDOR = QUEST / "client/quest_hotdog_vendor_client.lua"
BOOTH = QUEST / "client/quest_hotdog_client.lua"

WARNING_PHRASE = "中文字体加载失败"


def startup_warning_lines(source: str) -> list[str]:
    """仍然把字体失败当告警打印的行（注释里提到这个词不算）。"""
    return [
        line for line in source.splitlines()
        if "print(" in line and WARNING_PHRASE in line
    ]


def font_notice_problems(sources: dict[str, str]) -> list[str]:
    """两个客户端都不许再打印这条告警；注释要写清已知限制与 NUI 兜底。"""
    problems: list[str] = []
    for name, source in sources.items():
        for line in startup_warning_lines(source):
            problems.append(f"{name}: 仍在打印字体加载失败告警：{line.strip()}")
        if "本 build" not in source or "NUI" not in source:
            problems.append(f"{name}: 注释没有写清「本 build 不支持，中文走 NUI」")
    return problems


def real_sources() -> dict[str, str]:
    return {
        VENDOR.relative_to(QUEST).as_posix(): VENDOR.read_text(encoding="utf-8"),
        BOOTH.relative_to(QUEST).as_posix(): BOOTH.read_text(encoding="utf-8"),
    }


def test_startup_has_no_font_warning():
    problems = font_notice_problems(real_sources())
    assert not problems, "\n".join(problems)


def test_reverse_font_warning_print_is_rejected():
    """把同一句 print 加回去必须红：否则删告警只是碰巧，不是断言。"""
    sources = real_sources()
    vendor_name = VENDOR.relative_to(QUEST).as_posix()
    mutated = dict(sources)
    mutated[vendor_name] = sources[vendor_name].replace(
        "local UI_FONT = 4",
        "print('[quest-hotdog-vendor] ⚠️ 中文字体加载失败，界面文字会显示成方块')\n"
        "local UI_FONT = 4",
        1,
    )
    assert mutated[vendor_name] != sources[vendor_name], "变异点不唯一，先更新反向用例"
    problems = font_notice_problems(mutated)
    assert problems, "把告警 print 加回去后检查仍然通过 —— 静态断言没有咬住"
    assert any(WARNING_PHRASE in item for item in problems), problems
