---
id: ux-taxi
type: manual
status: draft
system: ux
owner: hermes
updated: 2026-11-17
review_by: 2027-02-28
---

# 出租车 · UX 设计

> 试点模块：第一个按「玩家体验驱动」工作流做的设计（§0 体验目标 + 原有四阶段）。
> 范围：只做**单趟载客闭环**的垂直切片（S1），不做真人乘客、等级、调度、评价。
> 依据：CC 代码勘察（`.hermes/plans/taxi-code-survey-cc.md`）+ Hermes 复核（2026-11-17）；未启服实测。

## 0. 体验目标

**旅程节点**：J2 日常经济「接活 → 过程 → 结算」；同时服务 J1 首小时「第一笔钱」。

**一句话目标**：玩家在 10 分钟内独立完成「入职 → 取车 → 接客 → 送达 → 收钱 → 还车」，并且随时知道下一步做什么、这一单值多少钱。

**体验假设（可证伪）**：
- H1：闭环完整 + 全中文提示 + 回执，新玩家能不看文档完成首单。
- H2：车费在派单时锁定、按距离定价，玩家会认为收入与付出匹配（而不是「跑远跑近一个价」）。
- H3：每个失败都有中文原因和下一步，玩家不会把失败当成服务器 bug。

**体验断言（≤3 条，玩家行为）**：
| # | 断言 | 判定 |
|---|---|---|
| A1 | 从市政厅选 Taxi 到第一笔车费入账 ≤10 分钟，全程提问 ≤2 次 | 观察计时 + 记录提问 |
| A2 | 载客中任意时刻，玩家 2 秒内能说出「这单多少钱 / 还有多远」 | 途中随口问一次 |
| A3 | 任一失败（车毁/下车/超时/车不对）3 秒内有中文原因 + 下一步，无静默 | 逐个制造失败 |

**对应原则**：没有死路（1）、结果可预期（2）、拒绝要解释（3）、等待有事做（5）。

---

## 1. 调研（现状）

### 1.1 玩家从入职到收钱，实际链路

| 环节 | 现在发生什么 | 玩家看到什么 | 证据 | 判定 |
|---|---|---|---|---|
| 玩法资源 | 没有 ensure 任何出租车资源；旧实现 `qb-taxijob` 只躺在归档里 | 无 | `T-CityLite.base/configs/modules/jobs.cfg`:1-10；`custom.cfg`:52；`archive/qb/qb-taxijob/` | 死资源 |
| 入职 | 市政厅 Job 列表可转 taxi，免费 | 英文 `Taxi` / 「Apply for this job」 | `resources/[qb]/qb-cityhall/config.lua`:7；`resources/[qb]/qb-cityhall/client/main.lua`:166-196；`resources/[qb]/qb-cityhall/server/main.lua`:321 | 可用，文案未中文化 |
| 公司 | `taxi_co` 只写 `career_identity` / 组织仓库权限 | 无地点、无 NPC、无金库 | `resources/[custom]/custom-career/configs.lua`:50-54；`resources/[custom]/custom-career/server/main.lua`:224-256；`resources/[custom]/custom-storage/config.lua`:65-70 | 半成品 |
| 取车 | 无出租车库/车行/租车；taxi 车 `shop='none'`；唯一 job 车库是警察 | 玩家得开自己的车 | `resources/[qb]/qb-garages/config.lua`:325-336；`resources/[qb]/qb-core/shared/vehicles.lua`:687；`resources/[qb]/qb-vehicleshop/config.lua`:15,89,151,198,245 | 缺失 |
| 发现任务 | 只能打开手机 → 任务 App | 三个页签 + 列表 | `resources/[custom]/custom-phone/server/apps/quests.lua`:33-43；`Quests.svelte`:337-339,353-376 | 可用，但无任务板/地图入口 |
| 接单 | 点「接取」 | 成功弹英文 `Quest started` | `Quests.svelte`:226-249；`resources/[custom]/custom-quest/client/main.lua`:194 | 中英混排 |
| 接单门槛 | 只要 `role=civilian`；不查职业/车型/执照 | 无提示 | `quest_public_services.lua`:23-28；`quest_manager.lua`:486-493 | 职业空转 |
| 接客 | `reach` 到固定点 `(200,-1000)`，10 m 进圈自动完成；**步行也算** | blip + 黄圈，**没有乘客实体** | `quest_public_services.lua`:33-43；`resources/[custom]/custom-quest/client/quest_checkpoint.lua`:218-241 | 半成品 |
| 载客 | `interact` 3 秒；提示「Press E to 等待乘客上车...」 | 原生黑条 + 进度条 | `resources/[custom]/custom-quest/client/main.lua`:446-471、456 | 通道违规 |
| 送达 | `reach` 到固定点 `(-300,-900)` | blip + 黄圈 | `quest_public_services.lua`:57-66 | 半成品 |
| 收费 | `interact` 2 秒；提示「Press E to 等待付款...」；**没有车费数字** | 进度条 | `quest_public_services.lua`:67-79；`resources/[custom]/custom-quest/client/main.lua`:418-541 | 半成品 |
| 结算 | 固定 `$35–55` 银行 + `rep` +30；每日 20 次、冷却 0 | `✅ 任务完成：出租车载客` | `quest_public_services.lua`:24-32；`quest_manager.lua`:1113-1115；`quest_rewards.lua`:27-34 | 可用但固定 |
| 账单 | 热狗线有六行账单与手机「已结算」页 | 回执行 + 净额 | `resources/[custom]/custom-quest/server/quest_settle.lua`:1-20；`Quests.svelte`:88-95,337-339 | 可复用 |
| 职业工资 | 每 10 分钟 +$30（grade 0），与是否跑单无关 | 银行入账 | `resources/[qb]/qb-core/config.lua`:12；`resources/[qb]/qb-core/server/functions.lua`:421-467 | 挂机也计薪 |
| 计价器 | 中控屏注册 `taxi_meter_placeholder`，`nui_event` 无接收方；NUI 无 `registerApp` 分支 | 点了没反应的按钮 | `dashboard_api.lua`:374-381；`resources/[system]/tcity-dashboard/client/main.lua`:537-541；`App.vue`:52-87 | 死代码 |
| 真人乘客 | 全仓无招手/上车/付费事件 | — | 扫描 | 缺失 |

### 1.2 玩家会卡住的场景（含 CC 复核出的 P0）

| # | 场景 | 现在会发生什么 | 级别 |
|---|---|---|---|
| 1 | 入职后想上班 | 没有出租车库/车行/租车入口，城市里找不到「上班的地方」 | PX-0 |
| 2 | 平民直接接单 | 不要求 taxi 职业、不要求出租车、步行也能做完 510 m 全程 | PX-0 |
| 3 | **断线重连** | 只恢复第一个任务和 blip，不重发 `nodeInteract` → 任务在，按 E 没反应（软锁） | PX-0 |
| 4 | 站在车外进圈 | 先弹「你必须坐在载具中」，下一帧按 E 仍能开始；`in_vehicle` 只查进圈那一帧，服务端不查 | PX-1 |
| 5 | 车毁了 / 中途下车 | 不失败、不取消，任务一直挂着；只能去手机手动放弃 | PX-1 |
| 6 | 到了接客点 | 没有乘客、没有站位、没有「等多久」；任务描述说「按喇叭」，实际是 E | PX-1 |
| 7 | 每日 20 次用完 | 手机列表仍显示「可接」，点接取才收到英文拒绝 | PX-1 |
| 8 | 点中控屏「出租车计价器」 | 无反应（无接收方、NUI 无分支） | PX-1 |
| 9 | 查看成长 | `rep` +30 没有任何消费方/UI，玩家看不到 | PX-2 |
| 10 | 死亡 | 任务失败发两条（「❌ 任务失败：你死亡了」+「💀 任务失败：你已死亡」） | PX-2 |
| 11 | 跑远途 | 车费仍 `$35–55`，与距离无关 | PX-1 |
| 12 | 挂机 | `defaultDuty=true` + 10 分钟工资：grade 2 挂机约 `$450/h`，与跑单收入接近 | PX-1（经济 owner） |

**CC 复核的通用任务缺陷**（不只影响 taxi）：`deliver` 步骤依赖跨资源 `PolyZone` 全局，实际取不到且无轮询兜底（`resources/[custom]/custom-quest/client/main.lua`:546-582，关键 `:555`）→ 新设计**不用 `deliver`**；`level` 只在列表展示、接取不校验（`quest_availability.lua`:297）。

### 1.3 归档的旧实现：可当素材，不可照抄

`archive/qb/qb-taxijob`（GPL-3.0，未加载）有完整模型：16 个接客点 / 23 个下车点（`config.lua`:48-95）、计价器 HTML（`archive/qb/qb-taxijob/html/meter.html`）、NPC 上车/下车、空车损伤/碰撞上限、10% 完好小费（`config.lua`:24-40）。

**不能直接启用/照抄**：
1. 付款是**客户端权威**：客户端算好 `meterData.currentFare` 直接 `TriggerServerEvent` 上报 `NpcPay`（见 `archive/qb/qb-taxijob/client/main.lua`:180），服务端只查「在终点 20 m 内 + 职业对」就发钱（`archive/qb/qb-taxijob/server/main.lua`:14-47）→ 违反宪法第 1 条。
2. 计价用客户端 `GetGpsBlipRouteLength()`（`archive/qb/qb-taxijob/client/main.lua`:266-277），同样不可信。
3. 计价器前端从 CDN 拉 jQuery（`archive/qb/qb-taxijob/html/meter.html`:7-9），CEF 离线环境不可用；且轮询式客户端不符合 `custom-quest` 的零轮询方向。
4. GPL-3.0：抄代码有传染性义务；**只借数据与交互模型，重写实现**。

### 1.4 一句话

现在的出租车是「一个职业标签 + 一个通用送货任务换了名字」，不是玩法：**没有车、没有乘客、没有计价、没有失败、没有循环**；归档里有旧模型，但它把定价权交给了客户端。

---

## 2. 设计（目标）

### 2.1 范围（S1 垂直切片）

**做**：入职 → 取车 → 接单 → 接客 → 送达 → 收费 → 还车，一条闭环；NPC 乘客；16/23 点位池；**派单时锁价**；失败解释；账单回执。
**不做**：真人乘客、等级/长途/VIP、调度台、乘客评价、常驻 HUD、动态按里程计价（留给 S2/S3）。

### 2.2 流程

```
市政厅选 Taxi（job=taxi，免费）
  → feed「去出租车公司取车」+ 公司 blip（参考归档 909.5,-177.35，待踩点）
  → 公司停车点  [E] 开始班次（押金 $100，租车）
  → 服务端 spawn 出租车 + 临时钥匙，绑定车牌
  → 派单：随机接客点（16 选 1）+ 预估价 $A–$B + 90 秒时限
  → 开到接客点：乘客 NPC 站在路边（有名字/图标）
  → 3 m 内  [E] 请乘客上车（2 秒，上车动画）
  → 乘客坐后座 → 行程单出现（报价 + 等待费）
  → 导航到目的地（23 选 1）→ 停稳  [E] 收费
  → 回执：车费 $X + 等待 $Y + 小费 $Z · 银行 +$W · 余额 $B
  → 回公司  [E] 还车 → 押金退还 + 班次总结（单数/收入/用时）
  → 提示「再来一班 / 收工」
```

### 2.3 触点表

| 事件 | 通道 | 文案 | 参数 |
|---|---|---|---|
| 入职成功 | feed | 已入职出租车公司 · 去公司取车（地图已标记） | — |
| 班次开始 | prompt | 「[E] 开始班次（押金 $100）」 | 公司停车点 3 m |
| 派单 | toast | 新乘客：<地点> · 预估 $A–$B · 90 秒内到达 | 4 s |
| 路线 | blip | 接客点 / 目的地 | 半径 10 |
| 接到人 | prompt | 「[E] 请乘客上车」 | 3 m |
| 上车成功 | feed | 乘客已上车 · 行程开始 | — |
| 行程单 | dashboard | 报价 $X · 等待 $Y · 里程 Z km | I 键查看（S2 常驻） |
| 送达 | prompt | 「[E] 收费」 | 停稳且 5 m 内 |
| 收费 | feed | 车费 $X + 等待 $Y + 小费 $Z · 银行 +$W · 余额 $B | — |
| 等待超时 | toast | 乘客等不及走了 · 本单取消（不扣钱） | 90 s |
| 车毁/死亡 | toast | 车辆报废，本单失败 · 回公司可重新开始 | — |
| 不在车上 | error | 请回到出租车上 | — |
| 车辆不对 | error | 这不是班次车辆（应为 <车牌>） | — |
| 押金不足 | error | 押金需要 $100，你有 $X | — |
| 还车 | feed | 班次结束 · N 单 · 收入 $X · 押金已退 | — |

**铁律沿用**：一个交互物件只有一个入口；`error` 不 toast；IC 内容不上屏；交互提示一律 `custom-prompt`，不再出现原生 「Press E」。

### 2.4 计价（S1：派单锁价，服务端算）

| 项 | 规则 | 理由 |
|---|---|---|
| 起步 | $25（含前 500 m） | 短途也有最低收入 |
| 距离 | $6/km，按**起终点直线距离 × 1.3** 估算路线长度，派单时锁定 | 服务端可独立复算，客户端无法注水 |
| 等待 | $0.5/s，停车且乘客在车上、超过 30 s 起算，单趟上限 $20 | 堵车不吃亏，也有上限 |
| 小费 | 固定 10%；S2 接「无碰撞/不超速」浮动 0–20% | 先保证可预期 |
| 报价 | 派单时给 `$A–$B`（由锁定距离算出，无随机） | 结果可预期；A2 靠它 |
| 反作弊 | 服务端按起终点重算，客户端只报「到达/收费」；费用上限 = 直线 × 3 | 宪法第 1 条 |

单趟 5–8 分钟约 `$55–95`（含等待/小费），高于当前 `$35–55`，与其他职业单位时间收入持平。

**S1 不做动态按里程计价**：客户端里程不可信；等 S2 有服务端可验证的路线长度（预计算路网或 GPS 路线 + 上限）再上。

### 2.5 结算回执（复用现有账单，不新造 UI）

- 复用 `QuestSettle` 的账单结构（净额 + 明细行）与手机「已结算」页（`Quests.svelte`:337-339）。
- taxi 行类型：`base` 起步价 / `distance` 里程 / `wait` 等待 / `tip` 小费；合计 = 四行之和。
- `Quests.svelte`:88-95 的 `RECEIPT_ROW_LABELS` 增加四个中文标签；其余渲染不动。
- 幂等键 = citizenid + questId + 班次内单号，重复上报返回同一张（`replayed=true`）。
- 钱仍走 `QuestRewards` / `Player.Functions.AddMoney`；账单只是展示，不落库、不二次发钱（`quest_settle.lua`:19-22）。
- 还车总结复用同一张回执的班次汇总（N 单 / 总收入 / 押金退还），不另造页面。

### 2.6 失败与空态

| 情形 | 表现 | 通道 | 下一步 |
|---|---|---|---|
| 90 秒没到接客点 | 本单取消，不扣钱 | toast | 留在班次里，重新派单 |
| 中途下车 >30 秒 | 提示回车上；超时取消 | error → toast | 回车上或重新派单 |
| 车毁 / 死亡 | 本单失败，无奖励；押金照退 | toast | 回公司重新开始 |
| 非班次车辆 | 拒绝接客/收费 | error | 换回班次车 |
| 押金不足 | 拒绝开班次 | error | 显示差额 |
| 没有可接单 | 「暂时没有乘客，回公司等」 | feed | 公司等候点 |
| 断线重连 | 恢复到当前步骤，重发交互节点，不重复扣押金 | toast | 继续 |

### 2.7 入职与准入

- 任务 `required_tags` 改为 `job='taxi'`；市政厅转职免费（`resources/[qb]/qb-cityhall/server/main.lua`:321），转职成功给一条「去公司取车」的 feed。
- 班次车辆绑定车牌；接客/收费只认这辆车，防止开私家车刷单。
- 同一玩家同时只能有一个 taxi 班次（与 `MaxActiveQuests=3` 解耦），避免三单并存。
- 押金走 `QuestRental`（已有：押金/费率/宽限/重连补退），不新造一套。

### 2.8 循环与下一步

还车后两条路：`再来一班`（立即派单）或 `收工`（保留职业，随时回公司）。等客时显示「公司等候点 · 第 N 位」（S2）。

---

## 3. 计划（任务）

| # | 任务 | 文件 / 资源 | 风险 | 验收方式 |
|---|---|---|---|---|
| T0 | 先修三个通用 P0：重连重发交互节点、服务端校验 `in_vehicle`/车型、`daily_limit` 在列表可见 | `resources/[custom]/custom-quest/server/main.lua`:367-390；`resources/[custom]/custom-quest/client/main.lua`:335-360、446-471；`quest_availability.lua`:220-315 | 公共任务系统，影响 bus/tow，必须回归 | 现有 quest 测试 + 真机断线重连 |
| T1 | 任务模板：`job=taxi`、16/23 点位池、班次租赁（押金）、车牌绑定、避开 `deliver` | `resources/[custom]/custom-quest/config/quests/quest_public_services.lua`；`resources/[custom]/custom-quest/server/quest_rental.lua` | 改公共模板影响手机列表/冷却 | 配置校验单测 + `/listquests` |
| T2 | 客户端：班次车辆 spawn/删除 + 临时钥匙、NPC 乘客生成/上车/下车、提示改 `custom-prompt` | `custom-quest/client/` 新 taxi client；`custom-vehicles` 临时钥匙 | 无现成 spawn export；NPC 动画/座位 | 真机逐步走查 |
| T3 | 计费与结算：锁价、等待计时、小费、`QuestSettle` 四行、手机标签 | `server/` 新 taxi 模块；`quest_settle.lua`；`Quests.svelte`:88-95 | 防刷与上限；钱只走 `Player.Functions.*` | 计费纯函数单测 + 真机回执 |
| T4 | 行程单：实现中控屏 `nui_event` 或改 `[E]` 查看；S2 再上常驻 HUD | `resources/[custom]/custom-vehicles/server/dashboard_api.lua`、dashboard NUI | 死代码复活范围失控 | I 键能看到报价/等待 |
| T5 | 验收：PLAYTEST 新增 X1–X8 + 第一场真人探针 | `docs/client/ux/PLAYTEST.md`、`observations/` | 样本只有 PO | 记录 6 个时间点 + 提问数 |

**顺序**：T0（先红后绿）→ T1（离线可验）→ T3（纯函数单测）→ T2（真机）→ T4 → T5。每步可单独回滚。

---

## 4. 验收（步骤）

### 4.1 探针脚本（25 分钟，1 名没看过清单的玩家）

| # | 操作 | 期望 | 记录 |
|---|---|---|---|
| 1 | 市政厅选 Taxi | 转职成功 + feed「去公司取车」 | 是否知道下一步 |
| 2 | 到公司停车点 | 只有一条 「[E] 开始班次（押金 $100）」 | 是否按对 |
| 3 | 开班次 | 扣押金回执 + 派单 toast（地点/预估价/时限） | 能否复述去哪、多少钱 |
| 4 | 开到接客点 | 看到乘客 NPC；3 m 内 「[E] 请乘客上车」 | 找不找得到人 |
| 5 | 乘客上车 | feed「行程开始」；I 键看得到报价/等待 | 是否知道在计费 |
| 6 | 开到目的地 | 停稳后 「[E] 收费」；回执含车费/等待/小费/余额 | 能否说出赚了多少 |
| 7 | 回公司还车 | 押金退还 + 班次总结 | 是否知道可以再来一班 |
| 8 | 再来一班 | 30 秒内派到新单 | 循环是否成立 |

### 4.2 反例（必须不成立）

- 非 `taxi` 职业能接单。
- 开私家车 / 步行能完成接客或收费。
- 不接客直接开到终点能结算。
- 车毁/死亡后还能收费。
- 同一玩家两个班次并存。
- 等待超时后仍扣钱或仍占任务槽。
- 断线重连后按 E 无反应（T0 回归）。
- 每日上限用完后列表仍显示「可接」。

### 4.3 回归

`PLAYTEST.md` 新增 X1–X8（编号接在 B102 后），并在「反馈记录」里按 PX 分诊。

---

## 5. 已知未决

1. **工资与劳动脱节**：`defaultDuty=true` + 10 分钟工资（`resources/[qb]/qb-core/config.lua`:12），grade 2 挂机约 `$450/h`，与跑单收入接近。属于经济 owner 的决策；本设计只保证「跑单不比挂机差」。
2. **NPC 乘客**：任务系统没有生成乘客 ped 的现成支持（`quest_entity_placement.lua` 只处理拖车），需要新客户端脚本；模型/动画/座位/下车点要踩点。
3. **班次车辆**：没有现成载具 spawn export（`custom-vehicles` 导出只有钥匙/巡航/安全带），需要新增「spawn 出租车 + 临时钥匙 + 还车删除」。
4. **真人乘客（S3）**：需要跨玩家付款、工单、评价；先留事件契约（`taxi:server:requestRide`），不实现。
5. **常驻行程单 HUD**：S1 用中控屏（I 键），S2 再评估独立 HUD；4K/字号未验证。
6. **点位池**：16/23 坐标来自归档（`archive/qb/qb-taxijob/config.lua`:48-95），需实地踩点，避免工地/山上/禁区。
7. **GPL-3.0**：归档只借数据与交互模型，不复制代码；若未来决定复用其代码，需要单独做许可证评估。
8. **公共模板**：bus/tow 共用 `quest_public_services.lua`，改结构必须做它们的回归，不能只验 taxi。
