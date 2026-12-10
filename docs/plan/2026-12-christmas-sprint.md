---
id: plan-2026-12-christmas-sprint
type: plan
status: active
system: meta
owner: hermes
updated: 2026-12-09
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

| # | 事项 | 现状（证据） | 负责人 | 验收 |
|---|---|---|---|---|
| 1 | v0.7a 载具与物流**实机验收记录** | tag 已打，缺验收记录（`PROJECT_PROGRESS.md` 表） | Lead + 人 | 真机记录落 `docs/`，含失败项 |
| 2 | v0.7b 车载面板实机验收 | `PROJECT_PROGRESS.md`：待实机验收 | 人 | 同上 |
| 3 | 身份/资质 **S6–S7** | S5 已合（#635/#638）；`identity-authority/01-plan.md` S6/S7 todo | Writer A | `plan-status` 取证 + 闸门绿 |
| 4 | 职业完整度 **S4 + X** | `jobs-content/15-career-completeness-plan.md`：S4/X todo | Writer B | 同上 |
| 5 | 热狗摊 **C / D1 / D2** | `jobs-content/13-hotdog-remaining-plan.md`：C、D1、D2 todo | Writer B | 新手可玩到的第一条完整职业线 |
| 6 | `world_trace` **读侧接 CityFeed** | `PROJECT_PROGRESS.md`：写侧已落地、读侧 0 消费者 | Writer A | 手机 CityFeed 能读到城市事件 |
| 7 | 新手 30 分钟链路 | 无单一计划，分散在 story-engine / quest | Lead 出任务书 | 5 人彩排无断点 |
| 8 | 产业两时钟 **P0 收尾** | #424–#428 五条已收口（`industry-ops/15-plan.md`，12/10 五个 PR）；`12-plan.md` 的 P0（跨阶段卖单）真机取数**仍缺** | Writer A | P0 done + 真机 |
| 9 | 统一账本验收记录 | `economy/03-delivery.md`：S1–S6 全 done | Lead | 验收记录 + 一致性审计 |
| 10 | 安全七项审计 **P0 清零** | 本冲刺首次做 | Auditor | P0 = 0，报告入库 |
| 11 | 开服就绪 **P0 清零 + 备份恢复演练** | `tools/dev/launch_check.py` 可跑 | Lead + 人 | `--json` 存证 + 恢复耗时记录 |
| 12 | 20 人压测 + 日志错误聚类清零 | 无记录 | 人 + Auditor | 30 分钟无红错，Top10 每条有 owner |

## 3. Nice / After

- **Nice（有余力才做）**：产业货币化重设计（`industry-ops/13`）、产业×犯罪双轨（`14`）、警察 P6 优化、UX 语义（`docs/plan/ux-semantics/`）。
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

## 6. 拍板记录（2026-12-09）

| # | 决定 | 结果 |
|---|---|---|
| 1 | 拓扑 | **B：1 编排 + 2 写 + 2 读 + 值守**（`docs/engineering/multi-agent-topology.md`） |
| 2 | 圣诞范围 | **档 ②：新手 30 分钟链路 + 一条完整职业线**（热狗摊，Must #5） |
| 3 | 真机窗口 | 每天 **20:00–22:00**；压测需 ≥3 人（协调人：本人） |

## 7. 风险与回滚

| 风险 | 触发信号 | 处置 |
|---|---|---|
| 范围反弹 | Must 清单超过 12 条 | 按「不满足就上不了线」逐条砍回 |
| 并行冲突 | 两个 Writer 改到同一文件 | 立即停一个，降为串行 |
| 假绿 | 闸门绿但反向注入不红 | 该测试作废重写，不计入验收 |
| 压测人凑不齐 | 12/20 前 <3 人 | 降到 10 人并发 + 延长观察，并接受更高风险 |
| 上线后炸 | 值守探针连续 2 次异常 | 回滚到 `v0.8-christmas` 之前的 tag，公告后修 |
| 并发改仓 | 未提交成果被另一会话清掉（2026-12-09 已发生一次） | 每批立刻 commit；长任务在 worktree 里做 |

```plan-status
P0 | wip | - | 2026-12-09
P1 | todo | - | -
P2 | todo | - | -
P3 | todo | - | -
P4 | todo | - | -
P5 | todo | - | -
```
