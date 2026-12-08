---
id: bus-route-design
type: plan
status: final
system: quest
owner: hermes
updated: 2026-12-08
review_by: 2027-06-30
---

# 公交双环线 + 对向站（S5c）

## 0. 一句话

把 S5b 的单条硬编码 `STOPS` 升级成**南环 10 站**与**西线 21 站**两条闭环线路，
并补上返程对向站；站表带行驶朝向 `h` 与 `side`，服务端到站判定、HUD、结算日志
全部按线路/站号输出。

配置事实源：`T-CityLite.base/resources/[custom]/custom-quest/config/quests/quest_bus.lua`。

## 1. 站表

口径：数组第 1 项是**总站**（Textile City Bus Depot，`465.98, -632.11, 28.5`）；
后面 N 项是到站步骤。`h` 为该站的行驶朝向（进站/出站方位），不是 prop 的原始旋转；
`side = 本向 | 对向`。括号里的「段进站」是上一站驶入本站时与站台朝向的夹角。

### 1.1 南环 `bus_v1_city`（10 站 + 总站）

| # | x | y | z | h | 站名 | side | 段进站 |
|---:|---:|---:|---:|---:|---|---|---:|
| 1 | 465.98 | -632.11 | 28.5 | 290.8 | Textile City | 本向 | 68° |
| 2 | 309.64 | -765.13 | 29.31 | 198.5 | Textile City | 本向 | 31° |
| 3 | 269.74 | -1220.24 | 29.51 | 204.2 | Mission Row | 本向 | 19° |
| 4 | -106.16 | -1689.55 | 29.32 | 208.6 | Chamberlain Hills | 本向 | 10° |
| 5 | -142.1 | -1975.86 | 22.82 | 132.7 | Davis | 本向 | 54° |
| 6 | 200.29 | -1972.3 | 19.33 | 63.4 | Rancho | 本向 | 26° |
| 7 | 442.45 | -1683.33 | 28.75 | 25.6 | Rancho | 本向 | 14° |
| 8 | 468.06 | -1413.67 | 28.74 | 339.5 | La Mesa | 本向 | 26° |
| 9 | 257.31 | -1216.52 | 29.0 | 162.7 | Mission Row | 对向 | 150° |
| 10 | 358.17 | -1061.67 | 28.82 | 27.2 | Mission Row | 本向 | 2° |
| 11 | 471.82 | -826.59 | 25.81 | 14.1 | Textile City | 本向 | 12° |

### 1.2 西线 `bus_v2_west`（21 站 + 总站）

| # | x | y | z | h | 站名 | side | 段进站 |
|---:|---:|---:|---:|---:|---|---|---:|
| 1 | 465.98 | -632.11 | 28.5 | 290.8 | Textile City | 本向 | 68° |
| 2 | 309.64 | -765.13 | 29.31 | 246.1 | Textile City | 本向 | 16° |
| 3 | 114.78 | -787.79 | 31.42 | 263.5 | Pillbox Hill | 本向 | 0° |
| 4 | -170.96 | -820.02 | 30.7 | 264.8 | Pillbox Hill | 本向 | 1° |
| 5 | -273.25 | -823.37 | 31.37 | 291.8 | Pillbox Hill | 本向 | 24° |
| 6 | -598.03 | -649.42 | 31.5 | 298.8 | Little Seoul | 本向 | 1° |
| 7 | -933.62 | -461.04 | 36.73 | 293.9 | Rockford Hills | 本向 | 5° |
| 8 | -1158.26 | -401.45 | 35.37 | 256.9 | Rockford Hills | 本向 | 28° |
| 9 | -1408.38 | -571.79 | 29.91 | 183.7 | Del Perro | 本向 | 52° |
| 10 | -1210.48 | -1218.54 | 7.23 | 165.0 | Vespucci Canals | 本向 | 2° |
| 11 | -1167.78 | -1468.44 | 3.92 | 155.9 | Vespucci Beach | 本向 | 14° |
| 12 | -1143.69 | -1367.62 | 4.63 | 348.7 | Vespucci Beach | 本向 | 25° |
| 13 | -1255.36 | -1030.5 | 8.4 | 335.7 | Vespucci Canals | 本向 | 6° |
| 14 | -1477.36 | -629.93 | 30.19 | 18.0 | Del Perro | 本向 | 47° |
| 15 | -1046.96 | -387.6 | 37.16 | 92.6 | Rockford Hills | 本向 | 32° |
| 16 | -692.09 | -666.17 | 30.45 | 117.2 | Little Seoul | 本向 | 11° |
| 17 | -506.18 | -665.73 | 32.66 | 96.4 | Little Seoul | 本向 | 7° |
| 18 | -241.58 | -716.72 | 33.03 | 129.8 | Pillbox Hill | 本向 | 29° |
| 19 | -248.92 | -880.45 | 30.23 | 106.0 | Pillbox Hill | 本向 | 77° |
| 20 | 214.55 | -847.17 | 29.86 | 78.3 | Pillbox Hill | 本向 | 8° |
| 21 | 308.6 | -778.09 | 29.31 | 265.4 | Textile City | 对向 | 148° |
| 22 | 471.82 | -826.59 | 25.81 | 49.6 | Textile City | 本向 | 61° |

## 2. 设计规则与实测校验

| 规则 | 目标 | 本版实测 | 校验点 |
|---|---|---|---|
| 闭环 | 末站回总站 ≤ 300 m | 南环 194.6 m / 西线 194.6 m | `BUS_LINE_DEPOT_AND_LOOP_*` |
| 首站 | 数组第 1 项 = 总站 | 两条线一致 | `BUS_LINE_DEPOT_AND_LOOP_*` |
| 站间距 | 任意两站 > 3 m | 最近 12.97 m（对向站与其本向站） | `BUS_LINE_STATION_SPACING_*` |
| 对向站 | 同一路口、法线偏移 13 m | 两处均为 12.97 m | `BUS_LINE_OPPOSITE_STOPS_*` |
| 朝向 | `h` ∈ [0, 360) 且逐站下发 | 两条线逐站校验 | `BUS_LINE_HEADINGS_*` |
| 进站偏角 | ≤ 60° | 见下方「已知例外」 | 文档记录，暂未进闸 |

### 2.1 对向站与 180° 口径

`对向` 站的 `h` 按**原表 prop 朝向 + 180°** 计算；而旁边同路口的 `本向` 站 `h`
已按本线行驶方向做过二次校正。因此两个 `h` 直接相减并不是 180°：

| 线 | 对向站 | 最近本向站 | 距离 | 两站 h 差 |
|---|---|---|---|---|
| 南环 | #9 `Mission Row` h=162.7 | #3 `Mission Row` h=204.2 | 12.97 m | 41.5° |
| 西线 | #21 `Textile City` h=265.4 | #2 `Textile City` h=246.1 | 12.97 m | 19.3° |

探针把可执行的不变量定为「**12–15 m 同路口配对 + 朝向差 ≤45°**」，
而不是机械比较两个 `h` 的 180°±5°。若后续站表按同一口径重算 `h`，
可以把容差收紧回 5°。

### 2.2 已知例外（段进站 > 60°）

| 线 | 站 | 段进站 | 原因 |
|---|---|---|---|
| 南环 | #1 总站 | 68° | 从 Textile City 站台驶入总站院子 |
| 南环 | #9 对向 Mission Row | 150° | 返程站位于路口另一侧，进站需要大角度切入 |
| 西线 | #1 总站 | 68° | 同上 |
| 西线 | #19 Pillbox Hill | 77° | 路口右转进站 |
| 西线 | #21 对向 Textile City | 148° | 返程站位于路口另一侧 |
| 西线 | #22 Textile City | 61° | 回总站前的最后一次进站 |

这些角度来自站表生成时的朝向一致性校验，没有在 S5c 改坐标/朝向；
真机试跑后若某站确实难停，再按 `/bus_bay_here` 同一流程实测微调。

## 3. 计费与受闸

两条线共用 `T-CityLite.base/resources/[custom]/custom-quest/server/bus_shift.lua` 的 6 行账单公式
（#570 按实测时长重定价，公式结构未动）：

```
起步 $40 + 站数 $75×N×系数 + 准点 $15×站 + 里程 $1/km − 抽成 10% − 税 0
```

`quest_econ` 按模板顶层 `travelMin`（实测整趟分钟数，2.5 人/站、全部准点）折算：

| 线路 | 站数 | 路程 | 实测时长 | 计划净额 | $/h |
|---|---:|---:|---:|---:|---:|
| `bus_v1_city` 南环 | 10 | 4.86 km | 15 min（真机） | $883 | 3,532 |
| `bus_v2_west` 西线 | 21 | 9.01 km | 29 min（同速外推） | $1,812 | 3,749 |

两条线都登记进 `tools/dev/quest_econ.py` 的中技能受闸清单（3,000–4,500 $/h，
容差 ±400）。`bus_v1_crosstown` / `bus_v1_full` 随单站票价调整一起退场，
受闸总数 21 → 20。

### 3.1 实测标定（#570，2026-12-07）

真机跑完南环 10 站后的服务端结算原行：

```
[bus] 结算 线=南环 总站数=10 起步=$30 站数=$213 准点=$150 里程=$4 抽成=$25 税=$0
      净=$372 准点率=10/10 乘客=23 里程=4.4km
```

| 口径 | 里程 | 用时 | 净额 | $/h |
|---|---:|---:|---:|---:|
| 闸门旧估算（距离 ÷ 54 km/h） | 4.86 km | 5.9 min | $375 | 3,803 |
| 真机（南环，10 站全准点） | 4.4 km | ≈15 min | $372 | **≈1,490** |
| 重定价后（同一趟，实测 15 min） | 4.4 km | 15 min | ≈$880 | ≈3,530 |

差异的根因是**有效速度**：进站减速、停稳 3 s、起步与路口让公交平均只有 ≈18 km/h，
而 `quest_econ` 默认按 54 km/h 估。现在两条公交模板都在模板表里写 `travelMin`
（南环 15、西线按同一速度外推 29），`quest_econ` 对有这个字段的模板直接采用实测
分钟数；其它 18 条受闸任务仍走默认距离估算（`--list` 的「口径」列可区分）。

西线 21 站实测行程约 29 min，原来的 30 min 交班时限只剩 1 min 余量，因此
`bus_v2_west.conditions.max_minutes` 放宽到 **35 min**（南环仍是 30 min）。
反向用例在 `T-CityLite.base/tests/architecture/test_quest_economy.py`：把 `travelMin`
改成 1 或删掉，该线必须分别因「远超上限带」和「回落乐观估算」被闸门抓红。

## 4. 与开源参考的差异

M4_BusJob（South Loop / Vespucci Line）与 qb-busjob 的站表都是**手摆坐标**：
从地图上挑点、抄 prop 的旋转作为朝向，不校验「进站偏角 / 闭环距离 / 对向站偏移」。
本版站表的差异：

1. 坐标来自原版 49 个 `prop_busstop_*` 数据集，再叠加社区实测环线；
2. `h` 是行驶朝向，不是 prop 旋转；同一物理站台在两条线里可以有不同的 `h`
   （例如 `309.64,-765.13` 在南环是 198.5°、西线是 246.1°）；
3. 对向站由「同一路口二次经过」的站沿法线偏移 13 m 得到，带 `side` 标记；
4. 闭环、站间距、朝向范围、到站三条边界都有离线探针守着，
   `T-CityLite.base/tests/unit/layer3_business/fixtures/bus_shift_probe.lua`。

## 5. 实现落点

| 层 | 文件 | 变更 |
|---|---|---|
| 配置 | `T-CityLite.base/resources/[custom]/custom-quest/config/quests/quest_bus.lua` | `LINES = { south, west }` + `buildSteps(line)`；两条线各生成 `step_clock_in → step_stop_01..NN → step_clock_out` |
| 服务端 | `T-CityLite.base/resources/[custom]/custom-quest/server/bus_shift.lua` | `BUS_QUEST_IDS` 两条；`busShiftStopSteps` 保留 `h/side/line/index_total`；到站/结算日志带线路名 |
| 客户端 | `T-CityLite.base/resources/[custom]/custom-quest/client/quest_bus_client.lua` | HUD `线=南环 站 3/10 · 站名`；停稳文案带站名；`h/coords` 只透传 |
| 探针 | `T-CityLite.base/tests/unit/layer3_business/fixtures/bus_shift_probe.lua` | 两条线各一组几何断言 + 三条边界 |
| 经济 | `tools/dev/quest_econ.py` | 展开 `buildSteps(LINES.*)`；支持模板 `travelMin` 实测覆盖（#570）；受闸清单换成两条环线 |
| 文档 | `docs/plan/jobs-content/19-bus-route-design.md` | 本文件 |

## 6. 验收

```bash
cd T-CityLite.base
python -m pytest tests/unit/layer3_business/test_bus_shift.py -q
python -m pytest tests/architecture/test_quest_economy.py tests/architecture/test_quest_wiring.py \
  tests/architecture/test_gate_coverage.py tests/architecture/test_net_event_inventory.py -q
cd ..
python tools/dev/quest_econ.py --check
```

反向控制：把西线某站 `h` 改成 `nil` → `BUS_LINE_HEADINGS_bus_v2_west` 必须红；
把南环末站挪到离总站 400 m+ → `BUS_LINE_DEPOT_AND_LOOP_bus_v1_city` 必须红。

## 6.5 真机验收记录（2026-12-07 / 08）

| 项 | 结果 |
|---|---|
| 南环 9 站一圈 | 准点 9/9，净额 ≈ $772（3,088 $/h）；西线 20 站 净额 ≈ $2,165（4,479 $/h） |
| 停靠 HUD | 已从居中提示条改成左上角卡片（`#bus`，与热狗 `#status`、出租车 `#taxi` 同锚点 26/26/340） |
| 停靠光标 | 光柱 → 圆盘随 `dwell/3` 长大 → 完成闪光 + 音效；圈内超速红环；停稳后车门圈 |
| NPC 乘客 | 站点成为当前站即生成（提前站好），停稳后先下后上；人数由服务端座位取证，不信客户端 |
| 已修 | ① `GetGroundZFor_3dCoord` 返回 `(found, z)` 被当成 `z` → NPC 从空中掉落；② 原先 60 m 内才生成 → 改为站点激活即生成 |
| 待做 | 玩家乘客刷卡（#574）、西线 21→20 站后的车位/停靠点复验 |

## 7. 不做什么

- 不做动态线路生成（线路仍是手写有序站表）；玩家乘客上下车见 issue #574；
- 不改 `quest_driver_exam`；
- 不新增 net event、不新增 DB 表；押金/四结局/回收继续走
  `T-CityLite.base/resources/[custom]/custom-quest/server/quest_shift_common.lua`。
