---
id: euro-completeness
type: plan
status: draft
system: quest
owner: hermes
updated: 2026-12-08
review_by: 2027-06-30
---

# 欧卡物流完整化（epic #473 下一片 · 三方综合）

> 三方独立设计：Hermes / Claude Code / Antigravity（三份草稿在 `~/.hermes/cache/scratch/cc-eurodesign`、
> `anti-eurodesign2`、`20-euro-completeness-hermes.md`）。本文件是**综合稿**，冲突点按 2/3 多数拍板。

## 0. 一句话定位

**欧卡 = B2B 承运职业**：玩家持牌替城市企业运货，赚「运费 + 信誉」；货有件数/品质/温控/危险等级，
中途有货损、超时、超载的代价；交付后货物进入城市供给，反向影响市场价格。
和出租车（载人）/ 公交（线路）/ 热狗（零售）的分工是：**欧卡卖的是「按时、完好送达」这件事本身**。

## 1. 三方一致的部分（无争议，直接采用）

| 项 | 结论 |
|---|---|
| 不新增数据库表 | 货单挂 quest 记录（内存 + `quest_event_log` 审计），与 S5b/S5c 的押金做法一致 |
| 不新增 net event | 装卸/货损/到点/账单复用 `quest:server:nodeComplete`、`quest:server:placementComplete`、`quest:client:nodeValidator` |
| 不动现有 9 条模板的 `id` 与 step ID | 存档/手机进行中任务直接兼容；新能力走顶层扩展字段或新 `euro_v2_*` |
| 货单必须是服务端事实源 | 客户端只渲染，不参与件数/品质/时限判定 |
| 交付验收 = 件数 + 品质 + 时限 | 三项都要进结算账单，玩家能看到为什么少钱 |

## 2. 三方差异与表决结果

| # | 议题 | Hermes | CC | Anti | 表决 | 采纳 |
|---|---|---|---|---|---|---|
| V1 | 货要不要变成玩家背包里的实物 | 进市场（经仓储上架） | **A：不进包，只进城市供给指数** | B/C 混合：70% 现金 + 30% 实物进包 | **2:1 → A** | 不进包；供给指数 + 交付去向（市场/仓储/罚没）三分支 |
| V2 | 市场出口怎么实现 | 复用 market 供需钩子 | **A：新增 `InjectSupply` export** | 精确对接 market/storage 接口清单 | **2:1 → A** | 新增 1 个写入 export + 1 个只读 export，登记到 service contracts |
| V3 | 时效从哪一刻算 | 交付 `deadline` | **A：交付步记 `deliveredAt`，归还步不计** | 同 Hermes | **3:0 → A** | 交付步结算时效；`par_min` 目标 + `hard_limit_min` 硬上限分离 |
| V4 | 成本模型：押金还是保险 | 可选保险 + 复用租车押金 | **A：结算扣保险费 + 失败罚金封顶** | 装货扣押金、完成退（新会话） | **2:1 → A** | 结算扣保险；**不新建押金会话**（`QuestRental` 一个玩家只能有一个会话，会和租车冲突） |
| V5 | rep 读哪个键 | `trucking` 四档 | A：custom-career 加 `tracks.trucking` | **先修键错位**：quest 写 `trucking`、career 用 `trucker` | **折中（3 票并集）** | 写入键统一为 `trucker`（与 career `rep_gain`/jobs 一致），读取端 `trucker → trucking` 回退兼容历史数据 |
| V6 | 现有 9 条加不加档位门槛 | 档位解锁 | **C：不锁存量，新 quest 表达档位** | C：分级入口（Lv1-2 平民可接） | **3:0 → C** | 现有 9 条不锁；新增 3 条 `euro_v2_*` 分档 |

## 3. 两个必须先修的存量 bug（三方各自独立发现，已核实）

| # | 现象 | 证据 | 影响 |
|---|---|---|---|
| B1 | rep 键错位 | `quest_logistics.lua:57` 写 `rep = { trucking = 50 }`；`custom-career/configs.lua:166` 的 `rep_gain` 键是 `trucker`；`GetProfessionalProfile` 按当前 job 名读 rep | 玩家跑完欧卡，职业档案里**看不到 trucking/ trucker 档位**（判据 5 不成立） |
| B2 | 租赁押金只记录不收取 | `quest_logistics_validators.lua:191` 注释明确「押金由租赁行在租车时收取，任务这边只记录」 | 判据 6「有风险/成本」在配置上写了 $300–2000，实际玩家没被扣 |

## 4. 产出物设计（采纳版）

接单时服务端生成货单，写在 quest 记录的 `data.manifest`：

```lua
manifest = {
    cargo      = 'steel_coil',   -- 货种（优先复用市场商品 id）
    units      = 12,             -- 件数
    weight_kg  = 24000,          -- 总重（超载判定用）
    hazard     = 0,              -- 0 普通 / 1 冷链 / 2 危险品
    temp_c     = -18,            -- 冷链目标温度
    quality    = 100,            -- 初始品质，按碰撞 damage 递减
    par_min    = 12,             -- 目标时长
    hard_limit_min = 20,         -- 硬上限（超过拒收）
    consignee  = 'market',       -- market / storage / police_seized
}
```

三层验收（交付步）：

| 层 | 判据 | 失败后果 |
|---|---|---|
| 件数 | 挂车实体仍在 + `units` 与货单一致（`quest_entity_registry` 察觉丢柜/换柜） | 按缺失比例扣运费 |
| 品质 | 碰撞累计 damage → `quality = 100 - damage%`（独立累计，不用车辆 health，避免修车重置） | <60 按比例扣，<30 拒收 |
| 时限 | 交付步 `deliveredAt` 对比 `par_min` / `hard_limit_min` | 超 `par_min` 每分钟扣 2%；超 `hard_limit_min` 拒收（押金照退） |

## 5. 市场出口（采纳版）

```
交付(consignee=market) → storage 货场仓单(owner=trucking_co) → market 供给指数 +3% (上限 ±5%)
交付(consignee=storage) → 只入仓，不入指数（玩家自用/待价而沽）
交付(consignee=police_seized) → 入警局证物，玩家拿黑市价，触发路检关注
```

新增两个 export（登记到 service contracts，不进 net event 预算）：

- `custom-market:GetSupply(cargo)` → 只读当前供给系数；
- `custom-market:InjectSupply(cargo, deltaPercent)` → 写入供给变化（服务端内部调用，参数校验 + 日上限）。

## 6. 风险与成本（采纳版）

| 风险 | 机制 | 数值初稿 |
|---|---|---|
| 货损 | 独立 damage 累计（碰撞每 10% → 品质 -5） | 品质 <60 起扣 |
| 超时 | `par_min` / `hard_limit_min` | 每分钟 -2%，硬上限拒收 |
| 超载 | `weight_kg` > 车型上限 | 每超 1,000 kg/公里 $3，结算扣除 |
| 危险品 | 需 `hazmat` 许可（既有 license） | 无证被查：罚款 + rep -50 |
| 保险 | 接单可勾选（运费 -8% 保费） | 货损扣减减半 |
| 租赁 | 复用既有 `rental_deposit`（B2 修完后真的扣） | 不动数值 |

## 7. 身份读取（采纳版）

写入键统一 `trucker`（career 的 `rep_gain.trucker = 0.6`，与 jobs 表一致），读取端回退 `trucking`。

| 档位 | rep（原始） | 解锁 | 运费系数 |
|---|---|---|---|
| 学徒 | 0–416 | 现有 9 条（含短途） | ×1.00 |
| 熟练 | 417–1,666 | 冷链、重载 | ×1.05 |
| 专家 | 1,667–4,166 | 危险品（需证）、超大件 | ×1.10 |
| 资深 | 4,167+ | 黑市货源、跨城长线 | ×1.15 |

> 阈值 = 已拍板的 `0/250/1000/2500` ÷ `rep_gain.trucker 0.6`，避免另造一套数字。

手机「职业档案」加一行「可接合同」，JobBoard 未达档位的合同**灰显 + 差额 rep**。

## 8. 与城市的关系（采纳版）

| 关系 | 机制 | 复用 |
|---|---|---|
| 警力 | 超载/危险品无证/罚没货源 → 路检事件 | `custom-police` 既有事件 |
| 玩家 | 「代运」转移货单（押金随单）；劫货仅对 `police_seized` 与新增黑市单开放 | `custom-crime` |
| 市场 | 供给指数 ±5% 上限，冷链缺货涨价 | 新增 export（§5） |

## 9. 实施记录（S6a–S6f）

> 本片（S6f，issue #589）把 S6a–S6e 的代码、数值与文档收口。PR 编号来自 git 历史；
> S6f 的 PR 号由 Hermes 合并时回填。

### 9.1 切片与事实源

| 片 | issue | PR | 事实源文件 | 状态 |
|---|---|---|---|---|
| **S6a** | #584 | #590 | `resources/[custom]/custom-quest/server/quest_logistics_validators.lua`（BuildManifest / ComputeAcceptance / ComputeSettlement）、`resources/[custom]/custom-quest/server/quest_manager.lua`（押金终结路径）、`resources/[custom]/custom-quest/server/quest_settle.lua`（账单行） | ✅ |
| **S6b** | #585 | #591 | `resources/[custom]/custom-quest/server/quest_logistics_cargo.lua`、`resources/[custom]/custom-market/server/main.lua`（GetSupply / InjectSupply）、`resources/[custom]/custom-quest/server/quest_logistics_validators.lua`（OutletBaseAmount） | ✅ |
| **S6c** | #586 | #592 | `resources/[custom]/custom-quest/server/quest_logistics_validators.lua`（超载罚款 / 保险）、`resources/[custom]/custom-quest/server/quest_manager.lua`（hazmat 接单校验）、`resources/[custom]/custom-quest/server/quest_logistics_city.lua`（路检） | ✅ |
| **S6d** | #587 | #593（+ NUI 产物 #594） | `resources/[custom]/custom-quest/server/quest_logistics_tiers.lua`、`resources/[custom]/custom-quest/config/quests/quest_logistics.lua`（3 条 `euro_v2_*`）、手机 JobBoard / 职业档案 | ✅ |
| **S6e** | #588 | #595 | `resources/[custom]/custom-quest/server/quest_logistics_city.lua`（路检 / heat / 代运 / 劫货）、`resources/[custom]/custom-quest/client/quest_logistics_client.lua`（PVE 挂车隔离）、`custom-police` 既有 `police:server:autoAlert` | ✅ |
| **S6f** | #589 | 本 PR（编号待回填） | `resources/[custom]/custom-quest/config/quests/quest_logistics.lua`（travelMin / par / hard / money）、`tools/dev/quest_econ.py`（口径注释）、`tests/architecture/test_euro_manifest_guard.py`、`tests/architecture/test_quest_economy.py` | ✅（真机首跑待回填） |

### 9.2 S6f 标定口径

**设计速度 50 km/h × 实测折算 0.60 = 有效 30 km/h（8.333 m/s）。**

- 路线：地址池模板取候选地址的**期望单程**（各候选直线距离均值）× 1.4 绕路系数；
  固定目的地模板取 `destCoords` 直线距离 × 1.4。地址池的 `destCoords` 只是兜底占位，
  运行时会被 `address_pools.lua` 的随机地址替换，不能按它标定。
- 整趟 `travelMin` = 路线 ÷ 30 km/h + 各步 `duration` + 25 s 接单/结算开销。
  带返程步骤的模板（冷链、多站快递）把返程计入 `travelMin`（玩家要跑完才算结束）。
- `par_min` 只算「绑定完成 → 最后一个交付校验」的交付段（不含返程），向上取整；
  `hard_limit_min` = par × 5/3（`BuildManifest` 的既有默认比例）。

| 模板 | 路线 | travelMin | par / hard | money（中位） | 目标 $/h |
|---|---|---|---|---|---|
| `euro_trucking_steel` | sandy_shores_rural 期望单程 9.72 km | 20.1 | 20 / 34 | $670–738 | 低技能 2,100 |
| `euro_trucking_heavy_trailer` | paleto_bay_north 期望单程 11.03 km | 22.7 | 23 / 39 | $1,350–1,488 | 中技能 3,750 |
| `euro_fuel_tanker` | paleto_bay_north 期望单程 10.68 km | 22.1 | 22 / 37 | $1,310–1,452 | 中技能 3,750 |
| `euro_container_haul` | sandy_shores_rural 期望单程 9.73 km | 20.1 | 20 / 34 | $1,195–1,317 | 中技能 3,750 |
| `euro_car_transport` | paleto_bay_north 期望单程 9.44 km | 19.6 | 20 / 34 | $1,165–1,285 | 中技能 3,750 |
| `euro_refrigerated` | 去程 11.03 km + 返程 11.10 km | 45.0 | 23 / 39 | $2,670–2,956 | 中技能 3,750 |
| `euro_oversized_construction` | sandy_shores_rural 期望单程 6.04 km（≥3 km 的 6 个候选） | 12.8 | 13 / 22 | $985–1,085 | 毛 4,850；扣中位超载罚款 ≈$360 后净 ≈3,170 |
| `euro_timber_haul` | port_logistics 期望单程 10.88 km | 22.4 | 22 / 37 | $1,330–1,470 | 中技能 3,750 |
| `euro_multi_stop_courier` | 去程 0.64 km + 返程 0.59 km | 3.3 | 2 / 4 | $110–122 | 低技能 2,100 |
| `euro_v2_reefer` | 码头冷库 → 佩立托湾 12.89 km | 26.4 | 26 / 44 | $1,570–1,730 | 中技能 3,750 |
| `euro_v2_hazmat` | 港口油库 → 桑迪海岸 8.71 km | 18.1 | 18 / 30 | $1,075–1,187 | 中技能 3,750 |
| `euro_v2_blackmarket` | 港口货场 → 城外仓库 11.34 km | 23.4 | 23 / 39 | $1,390–1,536 | 中技能 3,750 |

三条 `euro_v2_*` 的受闸口径是**基础运费**；S6d 档位系数（×1.05/1.10/1.15）与
`police_seized` 的 1.5× 黑市价在结算时另计，不进 `quest_econ` 的 $/h 判定。

### 9.3 回归护栏

- `tests/architecture/test_euro_manifest_guard.py`：12 条欧卡模板的
  `par_min < hard_limit_min`、`units > 0`、`weight_kg` 不超过 `class_limits` 的车型上限
  （唯一豁免是显式 `overload_allowed = true`，目前只有超大件）。
- 反向校验：把真实模板改成 `hard_limit_min < par_min`、`units = 0`、超重且删掉
  `overload_allowed`，护栏必须报错（用例名带 `rejects`，计入 gate_coverage 的自证）。
- `tests/architecture/test_quest_economy.py` 增加 12 条欧卡 `travelMin` 标定快照；
  反向注入 `travelMin = 1` 或删掉字段，$/h 必须越带。

### 9.4 遗留项

| # | 项 | 现状 | 下一步 |
|---|---|---|---|
| 1 | 真机首跑回填 | 本轮是「设计速度 × 0.60」的标定，不是逐条真机计时 | 首跑后取结算日志 `用时=x.x 分钟` 的 3 次中位数，回填 `travelMin` / par / hard |
| 2 | 劫货接 `custom-crime` | S6e 只有 `/hijackcargo` + `HijackLogisticsCargo` export；PVE / 黑市隔离已生效 | 接撬锁/持械等实体交互与通缉联动（新 net event 需登记预算） |
| 3 | 玩家乘客 / 跟车 | 欧卡货单没有玩家搭车席位（载人玩法仍属 taxi / bus） | 另开切片，不在 S6 范围 |
| 4 | 黑市价格表 | `BLACK_MARKET_MULTIPLIER = 1.5` 是过渡常量 | 有独立行情后再拆价格表；当前不进 $/h 受闸口径 |
| 5 | class 11 小车超载 | steel / refrigerated 允许 class 11，但 `class_limits[11] = 8000`，24 t / 12 t 货必然超载 | 本轮中位口径按 class 10 主车型（无超载）；是否保留「小车高罚款」选择需真机确认 |
| 6 | 超大件毛利率贴上沿 | 毛 4,850 $/h 在 4,500+400 容差内，是为了覆盖中位超载罚款 | 若后续下调罚款或改载重上限，同步下调 money |

## 10. 切片计划

| 片 | 内容 | 判据 | 依赖 | 规模 |
|---|---|---|---|---|
| **S6a** | 修 B1/B2 + 货单 manifest + 三层验收 + 时效口径改交付步 + 账单三行 | 3、4、6 | 无 | 1 PR |
| **S6b** | 市场出口：`GetSupply` / `InjectSupply` + 交付去向三分支 + 供给影响价格 | 7 | S6a | 1 PR |
| **S6c** | 风险：超载罚款 + 危险品许可 + 保险勾选 | 6 | S6a | 1 PR |
| **S6d** | 身份：`trucker` 键统一 + 四档解锁 + 手机 JobBoard/档案展示 + 3 条 `euro_v2_*` | 5 | S6a | 1 PR |
| **S6e** | 城市关系：路检/罚没/代运 + 劫货接入 | 7 | S6b、S6c | 1–2 PR |
| **S6f** | 标定与收口：按地址池期望路线 ×（50 km/h × 0.60）填 12 条 `travelMin` + 数值重平衡 + 文档收口 | 全部 | S6a–S6e | 1 PR |

每片验收：`quest_econ --check` 在带内 + 探针正反用例 + 真机一条线 + 反向注入。

## 11. 不做

- 不做真实油耗/轮胎磨损；不做挂车物理改装；
- 不做「雇 AI 司机车队挂机印钞」；
- 不把现有 9 条改成新结构（只加字段/加账单行）；
- 不做跨城地图扩展。

## 12. 三方草稿自查差异（留档）

| 主题 | Hermes | CC | Anti |
|---|---|---|---|
| 货权 | 经仓储上架 | 纯供给指数，无实物 | 70% 现金 + 30% 实物 |
| 押金 | 复用租车押金 | 不押金，只保险 | 新建押金会话 |
| 时效 | deadline | 交付步记时（更准） | 同 Hermes |
| 身份键 | `trucking` | career 加 `tracks.trucking` | 先修 `trucking→trucker` 错位（本轮采纳） |

## 13. 坐标审计（2026-12-08）

真机反馈：「验证点在沙滩上，不太合理」→ 定下规矩：**每个欧卡坐标都要能回答「这里为什么能停一辆半挂」**。

证据来源：GTA V 车辆节点图（`gtav-coordinate-lookup` 的 `data/nodes.zip`，21.2 万节点，
含 `StreetName` / `IsOnWater` / `IsGravelRoad` / `Position`）。工具 `tools/dev/audit_euro_coords.py`
对每个点取最近节点，按三条硬规则判定：

| 规则 | 阈值 | 拦的是什么 |
|---|---|---|
| 最近道路节点距离 | ≤ 60 m | 山坡、沙滩、空地 —— 没有进场路 |
| 最近节点 `IsOnWater` | 必须 false | 坐标在海里/滩涂 |
| 与最近节点高差 | ≤ 18 m | 屋顶、峡谷底部、悬空点 |

审计范围 68 点：3 个地址池（sandy 5 / paleto 5 / port 7）+ 25 个泊位 + 12 条装货点 + 5 条固定 `destCoords`。
结果入库审计夹具（tests/architecture/fixtures/euro_coord_audit.json），**全部 ✅**。

本轮修掉的 3 个无支撑目的地：

| 地址 | 问题（节点图证据） | 处理 |
|---|---|---|
| `Chumash 海滨仓库` (-3100, 2800) | 最近节点 z=0（海面），距离 198 m | 删除 |
| `Zancudo River 仓库` (-1500, 3800) | 最近道路节点在 358 m 外 | 删除 |
| `Tongva Hills 水坝工地` (1600, 100, 80) | 最近路 75 m 外、高出 91 m（在峡谷底） | 换成 `Paleto 消防站后场` (-380, 6045, 30.5) |

另补 3 个漏建泊位的卸货点（Harmony 内陆物流园 / Harmony 加油站 / Tongva 水坝旧址一带），
泊位总数 22 → 25，池内每个目的地 300 m 内都有泊位，不再退回圆形兜底。

护栏 `tests/architecture/test_euro_coord_audit.py`：
① 审计表里有 `problems` 必红；② 新增目的地没进审计表必红；
③ 泊位坐标与审计表漂移必红；④ 海里的坐标被加回地址池必红。

新增点流程：先跑

```
python3 tools/dev/audit_euro_coords.py --nodes <nodes.zip> \
    --out T-CityLite.base/tests/architecture/fixtures/euro_coord_audit.json
```

`problems` 为空才提交。

## 14. 总站化：接单/验车集中 + 大车车库（2026-12-08）

真机反馈：欧卡的接单验车点散在 7 个码头角落，没有「公司」的实体感 ——
对标「出租车从出租车公司出发 / 公交从总站出发」，欧卡也应该从一个货运公司院子出发。

### 口径

| 任务 | 起点 | 理由 |
|---|---|---|
| 钢材 / 重载 / 油罐 / 集装箱 / 冷藏 / 冷链 v2 / 危化 / 黑市（8 条） | **港口货运总站** `TRUCK_DEPOT = (900, -3150, 5.0)` | 货主都在港口同一片区，装货最远 400 m |
| 运车 `euro_car_transport` | 车行 (500, -2000) | 车行自己的场站 |
| 原木 `euro_timber_haul` | 伐木场 (-600, 5600) | 搬到港口会让玩家空驶 9 km 去装木头 |
| 超大件 `euro_oversized_construction` | 市区工场 (600, -200) | 工地自己的场站 |
| 快递 `euro_multi_stop_courier` | GO Postal 总部 (69, 127) | 按玩家要求不动 |

代码上只有一个常量 `TRUCK_DEPOT`（quest_logistics.lua 顶部），8 条港口任务的
**绑定步**写成 `coords = { x = TRUCK_DEPOT.x, ... }`；装货步仍是各货主的货场坐标
（`step_load_*` / `step_hook_*` 不动），因此不存在「接完单还要开 9 公里去装货」。

### 总站车库 `porttruckdepot`

按 `qb-garages` 既有的 `rigdepot` / `dumborigparking` 规范落表：

| 字段 | 值 | 依据 |
|---|---|---|
| `type` | `public` | **不能用 `depot`** —— qb-garages 的 `depot` 是扣押场（`GetGarageVehicles` 对 `type=='depot'` 只查 `depotprice > 0`），玩家自己停的车不会列出来；对齐同港口的 `dumborigparking` |
| `category` | `Config.VehicleClass['rig']` | 车位只放大车车头 |
| `requiredLicense` | `heavy` | 与欧卡任务 `min_license = 'heavy'` 一致 |
| `takeVehicle` | `(894.0, -3146.0, 5.0)` | 距签到场 12.5 m，走两步就取车 |
| `spawnPoint` | 3 个车位沿 Buccaneer Way 西侧路肩 | 车头朝北（0°）与道路切向一致，出场直接并线 |

坐标证据（GTA 车辆节点图）：取车点最近节点 12.5 m、3 个车位 8.1 / 3.0 / 5.5 m，
高差 ≤ 0.03 m，节点非水面 —— 与签到场同一块铺装地。

### 护栏

`tests/architecture/test_euro_depot.py`：

1. 8 条港口任务的首步必须是 `TRUCK_DEPOT` 引用（写死坐标会红）；
2. 车行 / 伐木场 / 工场 / GO Postal 的首步必须保持自己的场站（被一起搬走会红）；
3. 车库必须满足 `type=public` / `category=rig` / `requiredLicense=heavy` / ≥2 车位 /
   朝向合法 / 取车点离签到场 ≤60 m（写成 `depot` 会被判成扣押场，直接红）；
4. 车位被移到 1 km 外、或把 `requiredLicense` 删掉 → 反向用例必红；
5. 车库坐标必须在审计夹具（tests/architecture/fixtures/euro_coord_audit.json）里有记录且三条规则全过。

`quest_econ --check`：受闸 23 条仍在带内（起点改动不影响运费口径）。
