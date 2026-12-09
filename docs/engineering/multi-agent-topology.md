---
id: engineering-multi-agent-topology
type: meta
status: active
system: meta
owner: hermes
updated: 2026-12-09
review_by: 2027-04-30
---

# 多 agent 拓扑（B 方案：1 编排 + 2 写 + 2 读 + 值守）

> 本文是 `agent-operating-model.md` 的**下一层**：那份讲"人 + agent 怎么在仓库里持续产出"，
> 这份讲"多个 agent 之间怎么分工才不互相踩"。L0–L5 不变，只补 L3 的执行形态。

## 0. 一页结论

| 角色 | 谁 | 能写 | 产出 |
|---|---|---|---|
| **Lead** | Hermes | 全 | 任务书、合并、`CHANGELOG.md`、独立复跑 |
| **Writer ×2** | CC（print mode + worktree） | 只写「文件集」 | 分支 + commit + 红→绿证据 |
| **Reviewer** | 新开的只读会话 | 不写 | 「能否合 + 反例」≤15 行 |
| **Auditor ×2** | 只读扇出 | 不写 | P0/P1/P2 清单（安全/性能/文档） |
| **Ops Watcher / Scribe** | cron | 只写报告/文档 | 夜间审计、晨报、看板同步 |

一句话规则：**写单线程，读并行，审查换上下文，裁判交给 CI。**

## 1. 为什么是这条线（证据）

| 结论 | 来源 |
|---|---|
| 并行写者会做出互相冲突的隐含决策，写必须串行 | Cognition《Don't Build Multi-Agents》/《Multi-Agents: What's Actually Working》 |
| 干净上下文的 code review 有效：平均 2 bugs/PR、约 58% 严重 | 同上 |
| 长上下文本身降智（18 个模型，非均匀下降） | Chroma《Context Rot》 |
| orchestrator-worker 适合广度任务，但约 15× token | Anthropic 多 agent 研究系统 |
| agent teams 不隔离 worktree，必须按文件集分区；实验特性默认关闭 | Claude Code 官方文档 |
| 只读/只追加的 analyze + converge 能直接套在成熟仓库上 | GitHub Spec Kit |

调研双路（Hermes × CC）交叉核对记录见 `docs/plan/2026-12-christmas-sprint.md` §5。

## 2. 五条硬规则（违反即退回）

1. **契约先行**：并行前冻结 net event 名/参数、表 schema、NUI 消息、事务边界，写进任务书 `## 契约`。改契约 = 停并行。
2. **写者互斥**：同一时刻一个 Writer 在写；两个 Writer 只在**文件集不相交**时并存（例：`custom-quest/**` vs `custom-phone/**`）。
3. **审查换上下文**：写者不审自己；reviewer 只拿 diff，不拿作者解释。reviewer 只出清单，写者有权驳回，但每次驳回要给证据。
4. **证据即完成**：结论带命令原文或 `path:line`；"看起来对"按未完成处理。
5. **真机单窗口**：唯一运行树，每天固定一个窗口（默认 20:00–22:00）；窗口外只做离线可测的活。

## 3. 每日节拍

| 时间 | 谁 | 动作 | 产物 |
|---|---|---|---|
| 02:00 | cron | `tools/dev/nightly_audit.py` | `.hermes/reports/nightly-*.md` |
| 08:00 | cron | 晨报：昨夜红项 + 日志 Top10 + 待拍板 | 5 行简报 |
| 09:00 | Lead | 出 1–3 份任务书 | `docs/plan/**` 或 `.hermes/tasks/*.md` |
| 09:30–18:00 | Writer ×2 | 并行施工（文件集不相交） | 分支 + 证据 |
| 12:00 / 18:00 | Reviewer | 冷审每个分支 | 「可合 / 退回 + findings」 |
| 20:00–22:00 | 人 + Lead | 真机验证（唯一窗口） | 真机记录 |
| 22:30 | Scribe | `CHANGELOG` / `docs/INDEX` / `BOARD` | 文档同步 |

## 4. 四条业务线怎么跑

| 线 | 形态 | 关键点 |
|---|---|---|
| **开发** | 2 Writer 并行，切片 ≤1 天 | 任务书模板 `docs/engineering/templates/multi-agent-task.md`；先红后绿 + 反向注入 |
| **优化** | 只读先测基线，再单写者改 | 一次只改一个热点；改完复测同一指标；数字预算棘轮不许放宽 |
| **运维** | `ops-auditor` 只读复核 + cron 值守 | `launch_check.py` P0 清零、备份**真的恢复一次**、回滚演练 |
| **安全** | `security-auditor` 七项清单，只修 P0 | 审计只读；P1/P2 进 backlog，不阻塞上线 |

## 5. 成本与失效模式

| 项 | 量级 | 应对 |
|---|---|---|
| token | 全量多 agent ≈ 15× chat；本方案（2 写 2 读）实测更接近 3–4× | 读道用便宜模型；深模型只给 Lead 与 Reviewer |
| 假绿 | 已发生过（断言只检查字符串出现） | 每个合入做一次反向注入 |
| 并行冲突 | 文件集分区失败 | 任务书第一段就是文件集；冲突立即降为串行 |
| worktree 残留 | print mode 不清理，留 lock / 孤儿分支 | 收尾 `git worktree list` → `unlock` → `remove` |
| 审计疲劳 | 清单太长没人看 | 只报 P0/P1，且每条必须能落到 `path:line` |
| 编排瓶颈 | 加 agent ≠ 加速：卡在拍板与真机窗口 | 并发上限 3；任务书必须"不解释就看懂" |
| 并发改仓 | 2026-12-09 实测：另一会话 `git reset` + 清理，把未提交成果整片抹掉 | 每完成一批立刻 commit；长任务在 worktree 里做 |

## 6. 度量（只留四个）

1. **首次通过率**：分支第一次跑闸门就绿的比例。
2. **回归逃逸数**：上线后由人发现、闸门没拦住的缺陷数。
3. **冷审发现数**：每个 PR 被 reviewer 拦下的 P0/P1 条数（长期为 0 = 审查退化成盖章）。
4. **夜间红项数**：`nightly_audit` 的失败步数（长期 0 = 该加重闸门）。

## 7. 落地文件

| 文件 | 作用 |
|---|---|
| `.claude/agents/reviewer.md` | 冷启动审查者 |
| `.claude/agents/security-auditor.md` | 七项安全审计（只读） |
| `.claude/agents/ops-auditor.md` | 开服/备份/日志 只读复核 |
| `tools/dev/agent_run.sh` | 起 Writer（env 修复 + worktree + stream-json 落盘） |
| `tools/dev/nightly_audit.py` | 夜间只读审计，产出 md 报告 |
| `docs/engineering/templates/multi-agent-task.md` | Writer 任务书模板 |
