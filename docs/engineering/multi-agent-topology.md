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
| 本文 §8 | 会话规程：八步切阶段、卫生规则、四种必须请示的情况 |

## 8. 会话规程（在**已有会话**里怎么切阶段）

§3 是仓库级的节拍（谁在几点干什么）；这一节是**会话级**的规矩——同一个对话已经开了两小时，
怎么保证它还按规范走，而不是变成"我记得改过"。

一句话：**会话 = 角色边界，交接物是文件，不是记忆。**

### 8.1 一个切片走完的八步

| # | 谁 | 动作 | 判据 / 产物 |
|---|---|---|---|
| 1 | 人 → Lead | 说一句"起片：<计划> <切片>，级别 L2/L3，<时间要求>" | Lead 先取 `docs/plan/BOARD.md` 的 `plan-status`，确认级别与依赖 |
| 2 | Lead | 用 `docs/engineering/templates/multi-agent-task.md` 写任务书：范围 / 文件集 / 契约 / 验收命令 / 禁止 | `.hermes/tasks/` 下一份，一页以内 |
| 3 | Lead | 冲突检查：`git status`、`git branch --no-merged master`、`git worktree list` | 文件集未被其他在途会话占用才允许起 |
| 4 | Lead | 起 Writer（见 §8.4 命令） | 分支 wt/<片>、`.hermes/runs/` 下 stream.jsonl 与 result.txt |
| 5 | Lead | 读 result.txt，再数 stream 里的 tool_use 直方图 | 有 `result` 事件才算跑完；100+ 轮且只有 Read/Grep = 在循环，杀掉重写任务书 |
| 6 | **新会话** | 只给 diff，按 `.claude/agents/reviewer.md` 审 | ≤15 行：能合 / 退回 + findings(path:line) |
| 7 | Lead | 不信自述：自己跑验收命令 + 一次**反向注入** | 短路实现后测试必须变红，否则该测试作废 |
| 8 | Lead | 回填 `plan-status` → `docs_lifecycle.py --index/--board` → `release_check.py` → PR → CI → merge → 清理 worktree | 合并后分支与 worktree 清零 |

第 6 步是**不能省**的一步：冷审必须是新会话。写作的那个 CC 会话不许审自己，Lead 也不许"顺手审一下"——
顺手审等于自审。

### 8.2 会话卫生（这几条就是防"越聊越糊"）

| 规则 | 为什么 |
|---|---|
| 一个会话只推**一个**切片；第二个切片就重开 | 上下文越长判断越钝（Chroma 实测非均匀下降），越改越像自我辩护 |
| 新会话开场只读：`AGENTS.md` → 该分区 AGENTS.md → 本次任务书 | 不"凭记忆继续"；记忆里的状态早在几小时前就过期了 |
| 任何"我记得改过"必须用 `git log -1 -- <path>` 或 `path:line` 复核 | 2026-12-09 实测：另一会话 reset 一次，未提交的成果整片消失 |
| 并行上限：2 Writer + 1 Reviewer | 第 3 个不会加速，只会排队到真机窗口 |
| Lead 会话不写业务代码 | 写了就会倾向"这是我对的"，验收视角失效 |

开场白可以照抄：**"起片：身份 S6，L3，文件集 core-identity 与对应测试，今晚要看到 PR。"**

### 8.3 必须停下来问人的四种情况

| 触发 | 原因 |
|---|---|
| 契约要改（net event 参数、表 schema、NUI 消息） | 停并行；跨平面的影响面不是 agent 能自己拍的 |
| 要放宽闸门 / 白名单 / 预算 | 宪法：不许为了让测试变绿而改闸门 |
| 需要真机（NUI、输入、实体、时序） | 唯一运行树，只能进 20:00–22:00 窗口 |
| 范围超出圣诞 Must 12 条 | 死线只能靠砍范围保住 |

其余由 Lead 自行决定并留证据，不需要逐条请示——**但每一条决定都要能在 git 里查到**。

### 8.4 命令（本仓库实跑过的形状）

```bash
# 1) 写任务书（Lead）→ .hermes/tasks/<片>.md
# 2) 冲突检查
git -C E:/T-City status --short
git -C E:/T-City branch --no-merged master
git -C E:/T-City worktree list

# 3) 起 Writer（修 env、pin 模型、worktree、stream-json 落盘）
bash tools/dev/agent_run.sh <片> .hermes/tasks/<片>.md

# 4) 冷审：新会话，只给 diff
git -C E:/T-City diff master...wt/<片> > .hermes/runs/<片>/review.diff
claude -p "按 .claude/agents/reviewer.md 审查，验收命令见任务书 §5" \
  --allowedTools "Read,Grep,Bash" --max-turns 20

# 5) 独立复跑 + 反向注入（Lead，不许抄 Writer 的输出）
cd T-CityLite.base && python3 -m pytest tests/unit/<层>/<test>.py -q
#    注入：把实现短路 → 必须变红 → 还原

# 6) 交付
python tools/docs_lifecycle.py --index && python tools/docs_lifecycle.py --board
python tools/dev/release_check.py
#    PR → CI 全绿 → merge → git worktree remove + 删分支
```

### 8.5 与 §3 的分工

- §3 管**时间**：几点跑审计、几点出任务书、几点真机。
- §8 管**会话**：这一轮对话怎么开、怎么收、什么情况下必须换人。
- 两者冲突时以 §8 为准——节拍可以推迟，冷审和独立复跑不能省。
