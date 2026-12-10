---
id: base-systems-atmosphere
type: manual
status: active
system: world
owner: hermes
updated: 2026-12-06
review_by: 2027-01-30
---

# T-City Atmosphere — 游戏内氛围音乐系统

> v1.1 | 2026-12-06（冬季季：default 池换成 WINTER SUITE 六首）
> v1.0 | 2026-06-19

---

## 架构

```
加载画面 (qb-loading)              游戏内 (tcity-atmosphere)
────────────────────              ──────────────────────────
曲1→曲2→曲3 顺序, 5s 交叉淡入       Bus Service + NUI + Howler.js
加载完成自动销毁                    场景驱动 + 沉默间隙
                                   事件驱动, 零 Tick
```

---

## 曲目

### default 池（2026-12 冬季季 · WINTER SUITE）

六首纯器乐，同一母带口径（`volumedetect` 实测 mean −14.3 dB / max 0.0 dB，与旧 5 首一致），
44.1 kHz / 192 kbps 立体声。BPM 为自动估计值（`The Thaw` 的 163 疑为倍频，实际约 81）。

| # | 曲名 | 文件 | BPM≈ | 时长 |
|:---|:---|:---|:---|:---|
| 1 | Late Night Kitchen Light | `late_night_kitchen_light.mp3` | 89 | 112s |
| 2 | Snow Against the Glass | `snow_against_the_glass.mp3` | 66 | 117s |
| 3 | The Cold Perimeter | `the_cold_perimeter.mp3` | 101 | 110s |
| 4 | Midnight Window Light | `midnight_window_light.mp3` | 75 | 158s |
| 5 | Umbrella for One | `umbrella_for_one.mp3` | 74 | 117s |
| 6 | The Thaw | `the_thaw.mp3` | 81 | 107s |

### 常驻曲目（非 default 场景）

| 曲名 | 文件 | 场景 | BPM |
|:---|:---|:---|:---|
| Dusk Prelude | `dusk_prelude.mp3` | respawn | 72 |
| Last Call Reprise | `last_call_reprise.mp3` | complete | 78 |
| Concrete Shadows | `concrete_shadows.mp3` | chase | 105 |
| Glass and Bone | `glass_and_bone.mp3` | danger | 52 |

> `city_lights_pulse.mp3` 已从本资源删除（换季后无人引用）；载入画面那侧
> `[qb]/qb-loading/assets/audio/` 有自己的一份拷贝，仍会播放它。

---

## 场景

| 场景 | 曲目 | 音量 | 触发 |
|:---|:---|:---|:---|
| `default` | 曲池随机（冬季 6 首） | 0.08 | 进服 / 重生 / chase超时 |
| `silent` | 无 | — | `/atmos silent` |
| `chase` | 曲4 | 0.15 | 抢劫 / 追逃 → 5min 超时回落 |
| `danger` | 曲5 | 0.12 | 制毒 raid → 5min 超时回落 |
| `respawn` | 曲1 | 0.10 | 玩家死亡 |
| `complete` | 曲3 | 0.10 | 服刑完成 |

---

## 沉默间隙（default 场景）

曲终后随机等待 8-15 分钟沉默，然后从曲池随机挑一首播放。

```lua
-- config/scenes.lua
['default'] = {
    trackPool   = { 'late_night_kitchen_light', 'midnight_window_light', 'snow_against_the_glass',
                    'the_cold_perimeter', 'the_thaw', 'umbrella_for_one' },
    volume      = 0.08,
    silenceMin  = 480,   -- 秒
    silenceMax  = 900,
    trackDuration = 165, -- ≥ 池内最长曲目（midnight_window_light 158s）
}
```

`trackDuration` 是「一首 + 一段静默」的计时基准，**必须 ≥ 池内最长曲目**：
小于实际长度时，静默间隔一旦调短就会在上一条还没播完时推下一条（客户端会淡出旧曲，
听起来是歌被砍断）。当前池最长 158s，所以给 165。

---

## 安全链

| 层 | 检查 | 规则 |
|:---|:---|:---|
| Source | `src > 0` + `GetPlayerName` | 拒绝离线/伪造 |
| Sanitize | 场景白名单 + 音量 0.0-1.0 | 拒绝非法输入 |
| Cooldown | 仅同场景重复时检查 | chase 60s / danger 30s |
| Priority | 不打断高优先级 | respawn(20) > chase(10) > complete(5) > default(0) |
| RateLimit | 10s 窗口 ≤ 3 次 | 防刷屏 |

---

## 触发点

| 事件 | 资源 | 场景 |
|:---|:---|:---|
| 进服 | `PlayerLoaded` | default |
| 重生 | `qb-ambulancejob/server/main.lua:40` | default |
| 死亡 | `qb-ambulancejob/server/main.lua:157` | respawn |
| 抢劫开始 | `qb-storerobbery/server/main.lua:469` | chase |
| 追逃触发 | `qb-policejob/server/vehicle.lua:95` | chase |
| 制毒 raid | `custom-cartel/server/drug_lab.lua:226` | danger |
| 服刑完成 | `custom-justice/server/prison.lua:126` | complete |

---

## 命令

```
/atmos chase      曲四 (追逃)
/atmos danger     曲五 (危险)
/atmos respawn    曲一 (死亡)
/atmos complete   曲三 (完成)
/atmos default    沉默间隙模式
/atmos silent     静音
/atmos reset      强制回到 default
/atmos stop       停止
/atmos info       当前状态
/atmos vol 0.15   音量 (0-1)
```

---

## 文件

```
[system]/tcity-atmosphere/
├── fxmanifest.lua
├── config/scenes.lua
├── server/atmosphere_service.lua
├── client/atmosphere_nui.lua
├── html/index.html
├── html/atmosphere.js
└── assets/audio/*.mp3 (10)

[qb]/qb-loading/html/
├── app.js          (Playlist 引擎)
└── index.html

configs/modules/atmosphere.cfg

[custom]/custom-testing/suites/
└── 09_atmosphere_test.lua
```

---

## 扩展

新增场景：`resources/[system]/tcity-atmosphere/config/scenes.lua` 加一行 + `Bus.SafeCall('atmosphere', 'PlayScene', src, '新场景')`

新增 / 换季曲目：

1. 转成 44.1 kHz / 192 kbps 立体声 mp3，**文件名小写下划线**（客户端按
   `../assets/audio/<track>.mp3` 拼路径，名字必须和 config 里完全一致）；
2. 母带对齐现有口径（实测 mean −14.3 dB / max 0.0 dB），否则换曲时音量会跳；
3. 放进 `assets/audio/`，在 `resources/[system]/tcity-atmosphere/config/scenes.lua` 的
   trackPool / track 字段里引用；
4. 若新曲比 `trackDuration` 还长，把 `trackDuration` 提到它的时长 + 5s；
5. 换季时被摘掉的曲目如果再无场景引用，**顺手删文件**（否则闸门会报孤儿素材，
   也会白占客户端下载量）；
6. 新增音频文件后 `refresh tcity-atmosphere`（不是 `restart`），清单里的
   `assets/audio/*.mp3` 通配才会重新展开。

闸门：`T-CityLite.base/tests/architecture/test_atmosphere_track_assets.py` 会检查
「池里的名字都有文件 / 没有孤儿素材 / 同场景不重复 / manifest 有音频通配 / 非 silent 场景不为空」，
五条规则都带反向校验。

音频约束（写曲子/生成曲子时就要遵守）：纯器乐无人声（与 pma-voice 抢频段）、
开头 8 秒内必须出现主题音型（客户端 3s 淡入 + 音量只有 0.08）、结尾自然衰减不硬切、
`loop = true` 的场景（chase / danger）必须首尾同小节无缝。
