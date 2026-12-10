---
id: plan-2026-12-christmas-sprint
type: plan
status: active
system: meta
owner: hermes
updated: 2026-12-10
review_by: 2026-12-26
plan_status: 1
---

# 2026 圣诞上线冲刺（v0.8-christmas）

> 目标：**2026-12-25 开 Open Beta**。本文是范围冻结与出口闸门，进度真源仍是各计划的 `plan-status`
> 与 `docs/plan/BOARD.md`。执行形态见 `docs/engineering/multi-agent-topology.md`。
> 与原策略的差别：`PROJECT_PROGRESS.md` 写的是「完成度优先、周期不限」，圣诞是**新加的死线**，
> 所以必须先砍范围——BOARD 上现有 **46 个 active 计划**，全推进等于不上线。

## 1. 上线定义（一句话）

新玩家进服 → 30 分钟内**能玩通一条完整职业线** → 赚到的钱只能走统一账本 → 服务器连开 2 小时不崩。

不满足任一条 = 不上线。

## 2. Must（12 条，圣诞只做这些）

**2026-12-10 修订**：按 MVP 门槛调研补入 6 项缺口（存档取证、对外可见性、玩家侧合规件、bans 表、抗容量、备份新鲜度），
同时按 §7「超过 12 条就砍」做等价交换——原件中的 v0.7b 车载面板下沉 Nice、产业两时钟下沉 After、
v0.7a 载具验收并入 #1、账本验收并入 #2。条数仍是 12，理由见 §2.1。

| # | 事项 | 现状（证据） | 负责人 | 验收 |
|---|---|---|---|---|
| 1 | **首小时链路彩排 + 载具/物流实机验收记录**（原 #1 + #7）（#679） | 无单一计划；v0.7a 缺验收记录（`PROJECT_PROGRESS.md`） | Lead 出任务书 + 人 | 5 人彩排走完 0–30 分钟无断点；载具/物流记录落 `docs/`（含失败项） |
| 2 | **存档与账本一致性取证**（原 #9 扩口）（#680） | 存档链代码齐全（`T-CityLite.base/resources/[qb]/qb-core/server/services/persistence_manager.lua`，900s 定时 + 掉线强存），**真机从未验过**；`economy/03-delivery.md` S1–S6 done | 人 + Lead | 记录钱/物/车/进度 → 重启 → 再进四项一致；账本抽 3 条路径对账 + 1 次重启对账 |
| 3 | 热狗摊 **C / D1 / D2**（#681） | `jobs-content/13-hotdog-remaining-plan.md`：C、D1、D2 todo | Writer B | 新手可玩到的第一条完整职业线 |
| 4 | 职业完整度 **S4 + X** | **S4 已满足**：真机一班跑通（`docs/plan/jobs-content/17-taxi-live-evidence.md`），遗留 #548–#551 全部 CLOSED；X 已降级为可选 spike（`15-career-completeness-plan.md` §6），不再阻塞任何片 | Writer B | 只剩「X 是否重开」这一个可选决定 |
| 5 | 身份/资质：**只保首线要用的证**（原 #3 收窄） | **已满足**：S1–S9 全 done（`identity-authority/01-plan.md` plan-status，S6=#648、S7=#651） | Writer A | 首线依赖的证可签发、被服务端校验（真机抽验一张即可） |
| 6 | `world_trace` **读侧接 CityFeed** | **已满足**：结案 → `service_world_trace_Record`（`custom-police/server/p0_incidents.lua:282`）→ `exports['custom-phone']:PostCityBulletin`（`:297`）→ `author_kind='city'` 展示（`CityFeed.svelte:94`）；蓝图 T1–T6 全 ✅（`2026-11-01-world-traces-blueprint.md` §5.5） | Writer A | 真机看一条「📣 城市」动态即可关单 |
| 7 | **抗容量三件**：queue 接线 + 取消未授权 `explosionEvent` + 事件预算（新）（#682） | `[standalone]/connectqueue` 未 ensure；`explosionEvent` 仅被 monitor 记录不取消；`RateLimitTokenBucket` 外部调用点 0 | Writer A | 满员进队列而非被拒；循环爆炸不拖垮服务器；单人事件速率超限被拒并有审计 |
| 8 | 安全七项审计 **P0 清零 + bans 表验证**（#683） | 本冲刺首次做；2026-12-10 实测本机库 **已有 `bans` 表（0 行）**，故「缺表拒连全员」的风险在本机不成立（生产库仍需开服前再核一次）；审计报告待出 | Auditor | P0 = 0 且报告入库；生产库建表 + 封禁→重连被拒一次 |
| 9 | 开服就绪：`launch_check` P0=0 + **备份新鲜 ≤24h** + 恢复演练（#684） | 2026-12-10 实跑：repo 半区 **P0 0 / P1 1**；local 半区 **P0 2**（`sv_maxclients 8`、DB 用 root —— 开发机配置，生产 cfg 需替换）；新备份 2.58 MB / 84 表 + 恢复演练 **4.9 s**，probe 89 表 = live 89 表。**口径缺陷**：manifest 的 `tables: 84` 与实测 89 不一致（备份统计漏了 5 个对象），`tables` 字段不能当完整性证据（缺陷另开 #688） | Lead + 人 | `--json` 存证；生产 cfg 跑一遍把 local 的 2 个 P0 清掉 |
| 10 | **对外可见性 + 首进分发**：列表文案 + 端口/防火墙 + 外部 `info.json` + 静态资源分发（新）（#685） | 生产模板 `sv_hostname`/`sv_projectName`/`sv_projectDesc` 仍是占位符；端口 **30130**（非社区默认 30120）；resources **662MB**（`[qb]` 373M + `[defaultmaps]` 220M），无 nginx `/files/` 缓存与 `adhesive_cdnKey`（`2026-12-christmas-launch-research.md` §2/§3） | 人 + Lead | 外部网络能拿到 `info.json`、列表可见；**外部全新客户端首进成功且耗时有记录**；分发方案（nginx 缓存或明确接受）写进公告 |
| 11 | **玩家侧合规件**：规则页 + 申诉/客服入口 + 封禁文案（新）（#686） | `/report` 有（`qb-adminmenu`）；玩家协议/工单/对外 Discord 缺（`T-CityLite.base/resources/[qb]/qb-core/config.lua` Discord 为空串） | Lead + 人 | 规则可访问；申诉有入口且 48h 内有响应人；封禁消息里写明申诉方式 |
| 12 | 20 人压测 + **满员策略演练** + 日志错误聚类清零（#687） | 无记录 | 人 + Auditor | 30 分钟无红错，Top10 每条有 owner；满员/排队行为记录在案 |

### 2.1 为什么补了 6 项却仍是 12 条

MVP 判据是「缺了就开不了门」，不是「功能列表好看」。原 12 条里有 4 条不满足这个判据（车载面板是增强件、
产业两时钟与首小时无关、载具验收与账本验收可以并入更靠前的项），所以**补 6 砍 4、合并 2**，条数不变。
逐条对照与证据见 2026-12-10 调研（结论已并入本表；调研原文不入库）。

**Issue 挂接**：未满足项各自对应一个 issue（#679–#687），号写在表格的事项列；已满足的 #4/#5/#6 不建 issue，
证据即本表、`docs/plan/identity-authority/01-plan.md` 的 plan-status 与 `docs/engineering/2026-11-01-world-traces-blueprint.md` §5.5。

## 3. Nice / After

- **Nice（有余力才做）**：**v0.7b 车载面板实机验收**（原 Must #2 下沉）、**产业两时钟 P0 收尾**（原 Must #8 下沉；
  Beta 公告里写「产业暂不开放」）、产业货币化重设计（`industry-ops/13`）、产业×犯罪双轨（`14`）、警察 P6 优化、UX 语义（`docs/plan/ux-semantics/`）。
- **After（上线后）**：多语言 v1.4、硬核原位登录 v1.3、其余 30+ 个 active 计划、`dynamic workflows` 全仓审计。
- 判据不变：**进 Must 的唯一理由 = 不满足那 12 条就上不了线。**

## 4. 排期与出口闸门

| 阶段 | 日期 | 主线 | 出口闸门（缺一不可） |
|---|---|---|---|
| P0 冻结取证 | 12/9–12/10 | 本文件定稿；`launch_check` 基线；安全审计启动 | Must 清单定稿；基线报告落盘 |
| P1 主施工 | 12/11–12/17 | Writer A/B 并行（文件集不相交）+ Auditor 出清单 | 每日 ≥1 切片合入且过冷审 |
| P2 联调压测 | 12/18–12/20 | 真机联调、20 人压测、审计复跑 | 30 分钟无红错；备份恢复演练通过 |
| P3 冻结演练 | 12/21–12/22 | 只收 hotfix；文档/CHANGELOG/BOARD 同步 | `launch_check` 全绿；回滚 tag + 演练 |
| P4 彩排 | 12/23 | 5 人走新手 30 分钟 | 无断点；客服/申诉流程就位 |
| P5 缓冲 | 12/24 | 只修彩排 P0 | 无未解决 P0 |
| 上线 | 12/25 | 开服 + 48h 值守 | 值守探针 + 每日晨报 |

## 5. 调研交叉核对（Hermes × CC，2026-12-09）

两条独立路线各抓原文，只采信一致项；分歧收窄后再用。

| 结论 | Hermes | CC | 采信方式 |
|---|---|---|---|
| 写操作必须单线程 | ✅ Cognition 原文 | ✅ 原文 "writes stay single-threaded" | 直接采信 |
| 冷上下文审查收益最大 | ✅ context rot 机制 | ✅ 平均 2 bugs/PR、58% severe | 直接采信 |
| agent teams 不隔离 worktree | ✅ | ✅ 官方要求按文件集分区 | 直接采信 → 不上 teams |
| worktree 能免掉写冲突 | 机制成立 | ⚠️ 只隔离文件编辑，合流仍靠 git；端口无官方方案 | **打折**：只做离线切片 |
| SDD 对成熟仓库的价值 | 借 converge | ⚠️ 无 retrofit 指导；只有 analyze/converge 只读 | **收窄**：只移植这两个 |
| 多 agent 成本 | 15× token | 随人数线性增长 | 并发上限 3 |

## 6. 拍板记录

| # | 日期 | 决定 | 结果 |
|---|---|---|---|
| 1 | 2026-12-09 | 拓扑 | **B：1 编排 + 2 写 + 2 读 + 值守**（`docs/engineering/multi-agent-topology.md`） |
| 2 | 2026-12-09 | 圣诞范围 | **档 ②：新手 30 分钟链路 + 一条完整职业线**（热狗摊，Must #3） |
| 3 | 2026-12-09 | 真机窗口 | 每天 **20:00–22:00**；压测需 ≥3 人（协调人：本人） |
| 4 | 2026-12-10 | **公开 Beta** | 不启用白名单（`QBConfig.Server.Whitelist=false`）；`Closed`/`Whitelist` 只作应急闸，不写进对外流程。代价：破坏者零成本进入 → 由 Must #8（封禁链路）与 #11（申诉入口）兜底。**与 `2026-12-christmas-launch-research.md` §0 的 A 档（白名单 30–50 内测）冲突**，回退条件见 §7 |
| 5 | 2026-12-10 | Must 补 6 项 | 存档取证 / 对外可见性 / 玩家侧合规件 / bans 表 / 抗容量三件 / 备份新鲜度；等价交换见 §2.1 |

## 7. 风险与回滚

| 风险 | 触发信号 | 处置 |
|---|---|---|
| 范围反弹 | Must 清单超过 12 条 | 按「不满足就上不了线」逐条砍回 |
| 公开 Beta 无门槛 | 出现刷金/挂机/破坏者，且封了还能开小号 | 封禁链路（Must #8）+ 事件预算（#7）+ 值守 + 日志留存 30 天；严重时临时打开 `Closed`/`Whitelist` 应急闸 |
| 公开 Beta 与分发/合规前提冲突 | 12/20 前「外部全新客户端首进」不通过（662MB 无缓存分发），或对外推广进入「公开拉新+规模」区间（`2026-12-christmas-launch-research.md` §1.1 法律口径） | **回退 A 档**：改为白名单 30–50 人内测（`Whitelist=true`，`2026-12-christmas-launch-research.md` §0），公告口径同步改；不收费、不公开推广 |
| 并行冲突 | 两个 Writer 改到同一文件 | 立即停一个，降为串行 |
| 假绿 | 闸门绿但反向注入不红 | 该测试作废重写，不计入验收 |
| 压测人凑不齐 | 12/20 前 <3 人 | 降到 10 人并发 + 延长观察，并接受更高风险 |
| 上线后炸 | 值守探针连续 2 次异常 | 回滚到 `v0.8-christmas` 之前的 tag，公告后修 |
| 并发改仓 | 未提交成果被另一会话清掉（2026-12-09 已发生一次） | 每批立刻 commit；长任务在 worktree 里做 |

```plan-status
P0 | done | #675 | 2026-12-10
P1 | todo | - | -
P2 | todo | - | -
P3 | todo | - | -
P4 | todo | - | -
P5 | todo | - | -
```
