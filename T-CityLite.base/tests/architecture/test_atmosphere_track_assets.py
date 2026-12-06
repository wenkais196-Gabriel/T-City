"""ARCH — tcity-atmosphere 的曲目池必须指向真实存在的音频文件。

为什么需要这条规则：`config/scenes.lua` 里的曲目只是纯字符串（`'dusk_prelude'`），
客户端把它拼成 `../assets/audio/<track>.mp3` 交给 Howler，**没有任何编译期检查**。
名字写错、换季时删了旧文件、加曲时忘了放文件，表现都是「BGM 不放」+ 控制台一条
`load error`（不刷屏、不阻塞），真机上很容易被当成「玩家没触发场景」。

判定口径（五条，任一红即失败）：

* 红：某场景引用的曲目在 assets/audio 下没有同名 `.mp3`（大小写敏感）；
* 红：assets/audio 下的 `.mp3` 没有任何场景引用（孤儿素材，白占客户端下载量）；
* 红：同一场景里出现重复曲目名（随机池会因此偏概率）；
* 红：非 `silent` 的场景一首都没配（等于静音，但日志看不出来）；
* 红：fxmanifest 的 files 里没有 `assets/audio/*.mp3` 通配（新文件不会进客户端）。

这里刻意只放**一个**测试函数：它同时做两件事 —— 把五种错误形状逐个喂进
`problems()` 断言全部被拦住（自证会红），再断言当前仓库的真配置是绿的。
两条腿放在一起，是因为只做第二条的话（纯静态断言）改个变量名就能让它永久变绿；
`gate_coverage.py` 也只把「自己构造坏形状」的用例算作这条规则的证明。

    python -m pytest -q tests/architecture/test_atmosphere_track_assets.py
"""
from __future__ import annotations

import re
from pathlib import Path

BASE = Path(__file__).resolve().parents[2]
RES = BASE / "resources" / "[system]" / "tcity-atmosphere"
CONFIG = RES / "config" / "scenes.lua"
AUDIO = RES / "assets" / "audio"
MANIFEST = RES / "fxmanifest.lua"

SCENE_HEAD_RE = re.compile(r"\[(['\"])(\w+)\1\]\s*=\s*\{")
TRACK_RE = re.compile(r"\btrack\s*=\s*'([^']+)'")
POOL_RE = re.compile(r"\btrackPool\s*=\s*\{([^}]*)\}")
QUOTED_RE = re.compile(r"'([^']+)'")
MANIFEST_GLOB = "assets/audio/*.mp3"


def parse_scenes(text: str) -> dict[str, list[str]]:
    """把 scenes.lua 解析成 {场景名: [曲目名...]}。

    刻意不跑 Lua：闸门要能在没有解释器的 CI 里跑。花括号匹配足够用 ——
    配置里没有一个花括号出现在字符串里。
    """
    scenes: dict[str, list[str]] = {}
    for m in SCENE_HEAD_RE.finditer(text):
        name = m.group(2)
        start = m.end() - 1
        depth = 0
        body = ""
        for i in range(start, len(text)):
            ch = text[i]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    body = text[start + 1 : i]
                    break
        tracks: list[str] = []
        single = TRACK_RE.search(body)
        if single:
            tracks.append(single.group(1))
        pool = POOL_RE.search(body)
        if pool:
            tracks.extend(QUOTED_RE.findall(pool.group(1)))
        scenes[name] = tracks
    return scenes


def problems(
    scenes: dict[str, list[str]],
    audio_names: set[str],
    manifest_text: str,
) -> list[str]:
    errs: list[str] = []

    for scene, tracks in scenes.items():
        if scene == "silent":
            continue
        if not tracks:
            errs.append(f"场景 {scene} 一首曲目都没配（非 silent 场景不能为空）")
        seen: set[str] = set()
        for t in tracks:
            if t in seen:
                errs.append(f"场景 {scene} 里曲目 {t} 重复，随机池会偏概率")
            seen.add(t)
            if f"{t}.mp3" not in audio_names:
                errs.append(
                    f"场景 {scene} 引用的曲目 {t} 在 assets/audio 下没有 {t}.mp3 "
                    f"（客户端会 load error 并静音）"
                )

    referenced = {t for tracks in scenes.values() for t in tracks}
    for f in sorted(audio_names):
        if f.rsplit(".", 1)[0] not in referenced:
            errs.append(f"assets/audio 下的 {f} 没有任何场景引用（孤儿素材）")

    if MANIFEST_GLOB not in manifest_text:
        errs.append(
            f"fxmanifest 的 files 里缺少 {MANIFEST_GLOB}，新增音频不会进客户端"
        )

    return errs


def test_atmosphere_pool_on_bad_shapes():
    """五种错误形状必须各自被拦住，然后当前仓库的真配置必须全绿。"""
    glob_line = f"'{MANIFEST_GLOB}'"

    cases = {
        # 引用了一个不存在的曲目
        "missing_asset": ({"default": ["ghost_track"]}, {"ok_track.mp3"}, glob_line, "ghost_track"),
        # 文件在，但没有任何场景引用
        "orphan_audio": ({"default": ["ok_track"]}, {"ok_track.mp3", "orphan.mp3"}, glob_line, "orphan.mp3"),
        # 同场景里重复，随机池会偏概率
        "duplicate_track": ({"default": ["a_track", "a_track"]}, {"a_track.mp3"}, glob_line, "重复"),
        # 非 silent 场景空池（等于静音，日志看不出来）
        "empty_scene": ({"chase": []}, set(), glob_line, "chase"),
        # fxmanifest 少了音频通配，新增文件不会进客户端
        "manifest_glob": ({"default": ["a_track"]}, {"a_track.mp3"}, "'html/index.html',", MANIFEST_GLOB),
    }
    for label, (scenes, audio, manifest, needle) in cases.items():
        errs = problems(scenes, audio, manifest)
        assert any(needle in e for e in errs), f"{label} 没有被拦住：{errs}"

    # 上面五条都红过之后，真配置必须是绿的
    scenes = parse_scenes(CONFIG.read_text(encoding="utf-8"))
    audio = {p.name for p in AUDIO.glob("*.mp3")}

    assert scenes, "scenes.lua 里一个场景都没解析出来 —— 解析器或缩进变了"
    assert "default" in scenes, "default 场景必须存在（玩家加载后自动起播）"
    assert len(scenes["default"]) >= 3, (
        f"default 池只有 {len(scenes['default'])} 首，随机播放会反复撞同一首"
    )

    errs = problems(scenes, audio, MANIFEST.read_text(encoding="utf-8"))
    assert not errs, "氛围乐配置与素材不一致：\n- " + "\n- ".join(errs)
