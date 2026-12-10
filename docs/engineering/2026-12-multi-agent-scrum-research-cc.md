---
id: multi-agent-scrum-research-cc
type: research
status: active
system: meta
owner: cc
updated: 2026-12-10
review_by: 2027-01-10
---

# 多 agent 协同 × Scrum 编排：T-City 可行性独立调研（CC 侧）

> 问题：能否在 Hermes 的多 agent 界面里仿 Scrum 编排两支并行队伍（每支含 Scrum Master / 开发 / 测试），按「发现问题 → 开发 → 完备测试」推进？
> 方法：外部证据（Anthropic / Cognition / MetaGPT & ChatDev 基准 / 真实 agent-sprint 实录）+ 本仓实测。本文独立于 Hermes 侧报告；分歧见 §8。
> 结论先行：**「两支各配 SM/开发/测试的队伍」在当前仓库约束下不可行；「一队两车道（单写者 + 干净验证者 + 单集成/真机车道）」可行。** 不是 agent 不够多，而是写入、验证、合并、真机四条容量都没有随队伍数增加。

> [!NOTE]
> **2026-12-10 晚补记**：同步 origin/master 后发现上游已把两条 allowlist 续期到 **2027-03-31**，
> 并已拍板拓扑 B（`docs/engineering/multi-agent-topology.md`：1 编排 + 2 写 + 2 读 + 值守，
> 两写者只在文件集不相交时并存）。本文 §1.1 的「基线不是绿的」只对当天上午的本地快照成立；
> §5 的「单写者」与拓扑 B 的差别仅是「同一文件集」这一限定。

---

## 0. 一页结论

1. **不可行的是「两支全职能 Scrum 队伍」，不是「多 agent」。** T-City 的唯一工作树同时是运行树（`AGENTS.md:97`、`docs/engineering/WORKTREE.md:33`），共享登记表/CHANGELOG/BOARD 都是单点写入，FXServer 只有一台，真机验证只有一条车道。加第二队只会把 WIP 翻倍，把合并和真机变成排队，不会把吞吐翻倍。
2. **Scrum 值得抄的是控制回路，不是角色剧场。** 一个目标、一条排序队列、WIP 上限、可检验增量、回顾改闸门——这五项保留；SM 人格、每日站会、故事点、sprint 评审会——删除或改成脚本。真实事故里，SM agent 的主要产出是 brief，而 brief 正是上下文腐烂的入口（§3.5）。
3. **并行应发生在「读/审/测设计」，不应发生在「写」。** Anthropic 明确说编码的可并行工作少于研究；Cognition 的结论是「写入保持单线程，其它 agent 只贡献智力」；42 次 agent sprint 的实测说明流程能保证「测试存在且被评审」，不能保证「正确」（§3）。
4. **若坚持两队，唯一安全的切法是按平面/资源所有权切，不按角色切。** 每队 1 writer + 1 verifier；共享面由集成者独占；一次只合一个 PR；真机窗口排班。即便这样，我也不建议在 12/24 前开第二队——先让单车道跑出数据（§5.8）。
5. **第一步不是招更多 agent，而是清红 + 建队列。** 当前架构套件并非全绿：`phone:server:nuiProbe` 的 allowlist 已在 2026-11-30 过期，`nuiReady` 同样过期，2026-12-10 实跑为 **1 failed / 1804 passed / 148 skipped**。在这个基线上开两队，只会把「红信号」并行复制两份（§1、§6）。

---

## 1. 事实核对：底稿大部分成立，但有 4 处必须修正

| 底稿 | 本次核对（2026-12-10） | 判断 |
|---|---|---|
| 离线测试 1953 collected | `pytest tests/unit tests/architecture --collect-only` → 1953，1.93s | ✅ 成立 |
| `launch_check.py --ci` → P0 0、P1/P2 1 | 同上，输出「P0 未解决 0 项，P1/P2 警告 1 项」 | ✅ 成立，但它不是全量闸门 |
| 116 个资源 | `find … -name fxmanifest.lua` → **119**；`tests/check_cfgs.py` 实际启动 **89**（18 个 cfg） | ❌ 116 既不是 manifest 总数，也不是启用数；`AGENTS.md:17`、`ARCHITECTURE.md:80` 两处都写 116，属于陈旧/口径不明 |
| 132 个 DB 用例默认 skip | 全量实跑 → **148 skipped**；132 来自 v0.7a 的历史记录（`PROJECT_PROGRESS.md:183-184`） | ❌ 数字过时；且 `PROJECT_PROGRESS.md:11-13` 已声明自己不是进度真源 |
| 看板由 `plan-status` 自动生成 | 生成标记成立（`docs/plan/BOARD.md:1`、`:6`），但全仓只有 **3 份计划正文**真正带 `plan-status` 块；BOARD 44 行、26 条 active，多数显示「未登记」 | ⚠️ 自动化成立，但「看板」目前是状态表，不是可开工的队列 |
| 唯一工作树 = 运行树 | `WORKTREE.md:33`「唯一工作树 + 运行树」；`AGENTS.md:97` 同义 | ✅ 成立，这是最硬的约束 |
| 共享写面 | 24 个 `tests/architecture/*.json` 登记/预算文件；`CHANGELOG.md` 289,142 bytes；`docs/INDEX.md:5` 显示 327 份文档；BOARD 自动生成 | ✅ 成立，且比底稿列的更多 |
| 真机验证工具存在 | `tools/dev/fivem_console.py`、`police_live_probe.py` 存在（`AGENTS.md:80-82`；`LIVE_VERIFICATION.md:45-52`） | ✅ 成立，但「有工具」≠「验证可自动判定」 |

### 1.1 最重要的新事实：基线不是绿的

本次全量离线套件（`pytest tests/unit tests/architecture -q`）用时 **445.63s（7:25）**，结果是：

```
1 failed, 1804 passed, 148 skipped, 51 subtests passed
FAILED tests/architecture/test_net_event_auth.py::test_allowlist_entries_carry_a_reason_owner_and_expiry
```

失败原因不是代码，而是**时间**：`T-CityLite.base/tests/architecture/net_events_allowlist.json:177` 的 `phone:server:nuiProbe` 于 `2026-11-30` 过期；同文件 `:186` 的 `nuiReady` 也写着 `2026-11-30`（测试在第一个过期项就停了）。测试自己的报错说得很清楚：要么重新审查 handler，要么用新理由续期，**不能为了让测试变绿而放宽闸门**（`AGENTS.md:108`）。

这对「开两队」是致命的：任何队伍都会继承这个红信号。更糟的是，多 agent 环境下最容易被采用的「修复」是直接改日期续期——那正是 `AGENTS.md:108` 禁止的「为了过闸门而改闸门」。**第一步必须先诚实地清红**（§6 第 1 项）。

### 1.2 第二个新事实：全量套件不是 4–5 分钟

`docs/engineering/agent-operating-model.md:156` 写「全量 pytest 正常 4–5 分钟」；本次实测 **7:25**。这意味着「每个 PR 合并后跑全量」的合并队列，单次合并的固定成本至少 7 分钟；两队并行时，合并窗口会更早成为瓶颈。节奏设计必须按实测值，不按文档值。

### 1.3 第三个新事实：规则文件自己打架

- `docs/engineering/agent-operating-model.md:146`：**开发 CC 独占**。
- `docs/engineering/LIVE_VERIFICATION.md:112`：**写代码/改仓库「不用」**，理由是「它看不到本仓的红线，改出来的东西还要逐行复核，收益为负」。

这两句都还在 `active` 文档里。人读到哪份，行为就会分叉；多 agent 队伍各自加载不同文件时，**隐式决策冲突**会先于代码冲突发生（Cognition 的第二条原则，§3.2）。在开任何队伍之前，必须把这份规则收敛成一份「launch 期 agent 操作契约」。

---

## 2. 可行性分场景

| 场景 | 判断 | 可行形态 | 硬前提 |
|---|---|---|---|
| **单人 + agent 团队**（你现在的实际形态） | ✅ **可行，推荐** | 1 个人类 PO/发布 owner + 1 个编排者（脚本/单会话）+ 1 writer + 1 干净上下文 verifier | 先清红；队列有 DoR；一条 verify 命令；一个真机窗口 |
| **小团队 + agent**（2–4 个真人） | ⚠️ **有条件可行** | 两条车道按平面/资源所有权切；每队 1 writer + 1 verifier；共享面由集成者独占；合并/真机串行 | 至少 2 个真人（或 1 个全职集成者）；路径白名单；退出条件；两条车道不共享写面 |
| **纯 agent 自组织**（两个自治 Scrum 队伍，SM 也是 agent） | ❌ **不可行** | 不应做 | 没有可执行的写入仲裁、验证裁判和成本上限；UI 只能看见，不能仲裁 |

**判定规则（一句话）**：如果你不能立刻回答「每个共享文件唯一写者是谁」和「谁持有唯一的真机窗口」，那它就不是两支队伍，而是两组写入冲突。

### 2.1 为什么单人 + agent 反而更适合

单人场景没有「人类团队沟通」要模拟，Scrum 的角色可以全部退化成**职责**：PO 是你，SM 是队列脚本，Dev 是 writer，QA 是 verifier。这样既保留了「透明、检视、适应」，又不需要为角色扮演支付上下文和 token。外部证据也支持这个方向：Cognition 的 generator–verifier 之所以有效，恰恰因为评审者**不共享**写者的上下文（§3.3）；Anthropic 的 orchestrator-worker 之所以有效，是因为研究任务可广度并行，而编码不行（§3.1）。

---

## 3. 外部证据：哪些多 agent 真的工作，哪些不

### 3.1 Anthropic：多 agent 是研究任务的放大器，不是编码的

Anthropic 的 Research 系统是 orchestrator-worker：主 agent 规划，3–5 个子 agent 并行搜索，各自有独立上下文，最后主 agent 汇总。它在内部研究评测上比单 agent Opus 4 高 **90.2%**，但原文对编码的判断非常直接：

> “most coding tasks involve fewer truly parallelizable tasks than research, and LLM agents are not yet great at coordinating and delegating to other agents in real time.”

代价也写得明确：

> “agents typically use about 4× more tokens than chat interactions, and multi-agent systems use about 15× more tokens than chats.”

来源：https://www.anthropic.com/engineering/multi-agent-research-system

**对 T-City 的含义**：适合多 agent 的是「读」——穷举所有 net event 调用点、对账 `table_owners.json`、扫文档断链、找未登记导出、审计 NUI 契约。**不适合**的是「两个 agent 同时改 `custom-phone` 和 `custom-police` 的写路径」。你的「测试队伍」如果做的是读代码找缺口，适合；如果做的是并行改代码，不适合。

### 3.2 Cognition 2025：不要建多 agent（编码场景）

《Don't Build Multi-Agents》给出两条 context engineering 原则：

> “Share context, and share full agent traces, not just individual messages.”
> “Actions carry implicit decisions, and conflicting decisions carry bad results.”

原文还举了当时 Claude Code 的例子：子 agent 只被派去**回答问题**，从不与主 agent 并行写代码，因为子 agent 缺上下文，并行会给出互相冲突的决策。作者的结论是：默认排除不满足这两条原则的架构，最简单的合规形态是**单线程线性 agent**。

来源：https://cognition.com/blog/dont-build-multi-agents

**对 T-City 的含义**：两个 SM 各自写 brief、两个 writer 各自改代码，天然违反这两条。你以为你在并行开发，实际上你在并行制造隐式决策，然后在合并时一次性付账。

### 3.3 Cognition 2026：真正工作的是「写入单线程 + 智力并行」

10 个月后的《Multi-Agents: What's Actually Working》修正了语气，但结论更具体：

> “multi-agent systems work best today when writes stay single-threaded and the additional agents contribute intelligence rather than actions.”

三个可复用的模式：

1. **read-only 子 agent**：web search、code search 这类只读子 agent 是主流；它们更像 tool call，不是真正的协作。
2. **generator–verifier**：Devin Review 平均每个 PR 抓 **2 个 bug，约 58% 是严重级**（逻辑错、缺边界、安全）。反直觉的关键是：**编码与评审最好不共享上下文**——评审从 diff 反向推理，不被实现过程污染，也避开 context rot。
3. **manager–children**：manager 拆大任务、spawn 子 Devin、用内部 MCP 协调。作者承认「比预想的更需要 context engineering」；常见故障是 manager 过度规定、**误以为和子 agent 共享状态**、跨 agent 通信默认不会发生。无结构 swarm 是干扰项，实际形态是 **map-reduce-and-manage**。

来源：https://cognition.com/blog/multi-agents-working

**对 T-City 的含义**：可以有一个「manager」做队列和拆分，但写代码的子 agent 必须串行；评审 agent 必须干净上下文、只读、没有合并权。不要建「SM agent 给 writer 写 brief」——那正好是 manager 过度规定 + 上下文丢失的组合。

### 3.4 MetaGPT / ChatDev：角色扮演软件公司的已知局限

它们的主张值得了解：MetaGPT 把 SOP 编码进 prompt 序列，用「装配线」把任务拆给不同角色，声称在协作软件基准上更连贯（https://arxiv.org/abs/2308.00352）；ChatDev 用「chat chain」让设计、编码、测试角色多轮对话，用自然语言沟通（https://arxiv.org/abs/2307.07924）。

但**不要只抄它们的组织图**。E2EDev 基准（46 个真实 Web 项目、244 条细粒度需求、703 个可执行 BDD 测试）实测：

| 框架（GPT-4o） | 需求准确率 | 测试准确率 | 交互轮次 | Prompt tokens |
|---|---:|---:|---:|---:|
| Vanilla LLM | 45.95 | 60.88 | — | — |
| ChatDev | 42.71 | 58.93 | 15.72 | 53,912 |
| MetaGPT | **0.00** | **0.17** | 10.46 | 20,501 |

原文结论包括：“Agentic frameworks do not consistently improve the effectiveness of base LLMs.” 以及「即使是静态框架，MetaGPT/MapCoder 也要求每任务 >10 轮交互」，动态框架 ChatDev 平均 15.72 轮、最少 9 轮。来源：https://arxiv.org/html/2510.14509v4

**对 T-City 的含义**：MetaGPT/ChatDev 优化的是「小而自洽的程序」和内部一致性；T-City 的核心风险是**跨资源业务不变量**——钱只走 `Player.Functions.*`、net event 必鉴权、表 owner 唯一、诊断不回包（`docs/engineering/CONSTITUTION.md:22-31`）。这些判据只能由你已有的 L5 闸门给，角色扮演给不了。把「软件公司」搬进来，等于把裁判换成一个不认你宪法的角色。

### 3.5 真实 AI Scrum 实录：失败比成功更有信息量

**（a）Huzair Saputra 的 42 次 agent sprint 基准**（预注册、7 个模型、两厂商、隐藏验收测试）：

- 流程确实让「完整」变好：没有 skill 时 21 次里 10 次缺评审结论/sprint 报告；有 skill 时降到 2 次和 1 次。
- 但流程**不保证正确**：整套隐藏测试全过，无流程 **3/21**，有流程 **4/21**。原文：

> “A workflow can make sure tests exist and get reviewed. It can't make the reviewer spot an authorization rule nobody wrote down.”

- 成本会失控：某个配置下每个通过项的单价从 **$0.68 → $2.79**；有一次尝试单独读了 **1790 万 input tokens**。
- 他的「Scrum」真实机制不是角色扮演：**一个从不写业务代码的 SM 会话 + 每个角色独立 worktree + 路径写权限 + 每次提交前的 ownership 检查 + 每个 item 一个 PR + 只有 PR head 上 CI 绿、且由一个「既没写代码也没写测试」的会话评审后才合并**。第一轮实测 6/6 完成 vs 3/6，成本约 **1.5×**、时间约 **1.4×**。

来源：https://dev.to/huzair_saputra/i-benchmarked-a-scrum-workflow-for-ai-coding-agents-heres-what-it-fixed-and-what-it-costs-4aja ｜ https://dev.to/huzair_saputra/i-ran-42-more-agent-sprints-on-a-harder-task-heres-what-the-workflow-didnt-fix-33hj

**（b）一次完整的 AI Scrum 事故**（2026-12-04 至 12-09，前 Atlassian/Scrum Master 把 Scrum 交给 Claude agents）：

- 计划 **63 个任务 → 609 个**；351 个一层子任务、174 个两层、18 个三层、3 个四层；113 个被丢弃。任务名长成 `S4-10-x02-x03-x01-x01`。
- 一晚上 **13 个 Scrum Master** 接力，每个约 360k 上下文就换人，每个都写交接文件；「一晚有相当一部分时间在写关于写交接的交接」。
- 并发 **16 lanes**，后来 **53 个 agent**；屏幕上大部分是协调，不是开发。
- 根因原话：brief 是主会话的「compressed, slightly wrong copy」，下一个 agent 的 handoff 又是 copy 的 copy；每加一层管理就多一层腐烂。
- 最后什么起了作用：解散 agent，回到**一个主会话**；靠 hooks 把规则变成代码、一个会话自己维护计划文件。原话：“One session can't desync with itself.”

来源：https://dev.to/mihai_leanzero/scrum-is-dead-with-ai-my-claude-agents-sprint-disaster-ahe

**（c）六人团队让三个 agent 管 sprint**：规划时间 2 小时 → 30 秒、阻塞发现 4.2 小时 → 11 分钟；但第二周开始用过期负载数据、把 8 点票派给 on-call 的人；第三周发现 junior 更少质疑 agent 的分配。结论是「agent 建议带有一种会压制人类判断的权威」，验证开销约为节省时间的 **0.3 倍**，最终定位是「junior colleague，绝对没准备好管人」。

来源：https://dev.to/elysiumquill/we-tried-letting-ai-agents-manage-our-sprint-heres-what-actually-happened-3c1l

**（d）3 agent / 3 worktree 的受控实验**：各自 55 秒完成提交，合并时 **11 处代码冲突 + 重复逻辑**；7 个单测全过，但 CSS 冲突导致页面样式全丢。结论一句话：「并行的是代码生成，串行的是集成。」

来源：https://blog.lynxflow.co/en/posts/multi-agent-parallel-development-test-11-conflicts-and-the-integration-trap/

---

## 4. 机制判断：五个断点，与 agent 数量无关

| 机制 | 在 T-City 的具体形态 | 结果 | 闸门/对策 |
|---|---|---|---|
| **上下文** | SM brief / handoff；两份 active 文档对「CC 能不能写代码」互相矛盾（`agent-operating-model.md:146` vs `LIVE_VERIFICATION.md:112`）；上下文超限截断 | 每层转述丢决策；两队各自加载不同规则，隐式决策冲突 | 不建 SM 人格；一份 plan 文件；每片最多 1 次 handoff；上下文预算；禁止 agent 自行 spawn 子任务 |
| **写入** | 唯一工作树 = 运行树（`WORKTREE.md:33`）；24 个登记 JSON；`CHANGELOG.md` 289KB；BOARD/INDEX 生成物；一次只能有一个 active 分支 | 两队在同一棵树里改 = 未提交改动混在一起；worktree 隔离不了 DB schema/事件名/CSS 全局类 | 每个共享文件唯一写者；生成物只由工具写；合并队列一次一个 PR；切分支/合并前停服（`AGENTS.md:99`） |
| **验证** | 1804 passed 只证明「没回归」；148 skipped（DB）；真机要起服、注入按键、读焦点（`LIVE_VERIFICATION.md:54-68`）；当前还有 1 个红闸门 | 两队各自 CI 绿，合起来坏；写测试的人=写代码的人 → 测试剧场 | 干净上下文 verifier；mutation smoke；独立复跑（`agent-operating-model.md:154`）；真机证据带时间戳；verifier 无合并权 |
| **成本** | Anthropic 15× chat；Huzair 1.5× 成本、$0.68→$2.79/通过项（§3.1、§3.5）；两队=双份 | 12/24 前预算和 license 先耗尽；53 agent 的事故就是成本失控 | WIP=2；单车道 ≤3 个会话；每片 token 上限；模型路由；超预算 kill switch |
| **队列** | BOARD 是状态表不是队列；只有 3 份计划有 `plan-status`；44 行/26 active，多数「未登记」 | agent 拿到「未登记」只能自己发明范围 → 任务膨胀（63→609，§3.5b） | DoR 七字段；WIP 上限；禁止子任务；阻塞就停；每周清理过期项 |

**Little's law 的直接后果**：吞吐 = WIP / 周期时间。在合并、真机、验证的容量没变之前，把 WIP 从 3 抬到 6，周期时间只会翻倍。两支队伍「很忙」和「发布提前」是两件事。

---

## 5. 如果要做：可执行的编排设计

### 5.1 角色：保留职责，删除人格

| 角色 | 谁 | 写权限 | 产出 | 明确不做 |
|---|---|---|---|---|
| **PO / 发布 owner** | 你 | 无代码写权限 | 目标、排序、范围、契约变更拍板、发布签收 | 不写 brief，不逐行 review |
| **编排者 / 集成者** | 一个脚本 + 一个主会话（Hermes） | 只写队列/CHANGELOG/BOARD 等整理物 | 队列、锁、合并、全量复跑、看板再生 | 不写业务代码；不替 writer 拆任务 |
| **Writer** | 每车道 1 个 | 仅限本片路径白名单 | 先红测试 + 实现 + 证据 | 不碰共享登记表/CHANGELOG/BOARD；不 spawn 子任务 |
| **Verifier** | 每车道 1 个，干净上下文 | 只读 | 缺陷清单（`path:line` + 复现） | 不写代码、不改测试、不合并 |
| **Live operator** | 你 / 指定的人 | 无代码 | 起服、注入按键、贴时间戳证据 | 不在验证中途 exec 核心模块（`LIVE_VERIFICATION.md:41`） |

**SM 不是一个角色。** 它的三个真实职能——守 WIP、保队列真实、扫障碍——分别由队列脚本、DoR 闸门、人工升级实现。你可以在看板上叫它「SM」，但不要给它一个会写 brief 的 LLM 会话。

### 5.2 队列：一个文件，七个字段

建议新建 `docs/plan/SPRINT.md`（或 Hermes 的 Kanban），每项必须齐：

| 字段 | 判据 |
|---|---|
| 目标 | 一句话回答「做完之后哪个玩家行为/哪个闸门变绿」 |
| 平面/owner | server / client / NUI / 文档；一次只一个（`CONSTITUTION.md:29`） |
| 允许写的路径 | 目录级白名单，给 pre-commit ownership 检查用 |
| 验收命令 | 一条可复现命令（pytest 节点 / luac / svelte-check / 真机脚本） |
| 证据形态 | 测试输出原文 / 截图 / 带时间戳的探针读数 |
| 回滚 | revert 分支，或迁移的 down 路径 |
| 依赖 | 关掉的卡片 / 需要人拍板的事 |

**DoR 闸门**：缺任一字段 → agent 不开工。**WIP=2**：一个在写，一个在验/排队。**每片 ≤1 天**；卡住就在卡片上写 `blocked: 原因`，**不许开子任务**。这一条单独就能消灭大部分任务膨胀。

### 5.3 分支与合并：一次一个 PR，合并后跑全量

1. 从 `origin/master` 切分支；命名 `<type>/<scope>-<slug>`（`WORKTREE.md:51`）。
2. 唯一运行树同时只承载一个进行中的分支（`WORKTREE.md:33`）；切分支/合并前停服（`AGENTS.md:99`）。第二车道若只是只读/离线，才用独立 worktree；不要在两个 worktree 里同时起服。
3. 一个切片一个 PR；合并前 CI 在该 PR **head** 上绿；DB 改动还要 `.github/workflows/ci.yml:166` 的 MariaDB job 绿。
4. 评审者必须是**既没写代码也没写测试**的会话（Huzair 的机制）；作者自评不算。
5. 合并后：全量套件 + `tools/docs_lifecycle.py --board` 再生 + `tools/dev/release_check.py`；CHANGELOG 由集成者写。
6. 跨平面契约变更（事件名/字段/错误码）必须由人拍板，并在 PR 里点名所有调用方（`ARCHITECTURE.md:60-61`）。
7. **生成物不手改**：`docs/plan/BOARD.md` 手改会被覆盖（`docs/plan/BOARD.md:6`）；`docs/INDEX.md` 由 `--index` 生成（`docs/INDEX.md:1`）。

### 5.4 验证：三层信号，缺一不可

| 层 | 做什么 | 谁 | 证据 |
|---|---|---|---|
| **L1 离线** | 目标 pytest + `luac5.4 -p` + svelte-check + NUI 场景（node tests/nui/run.mjs）；合并后全量 | Writer + 集成者 | 命令输出原文 |
| **L2 对抗评审** | 干净上下文 verifier 只看 diff + 验收命令；最多 2 轮；第 3 轮升级给人 | Verifier | `path:line` + 复现步骤 + 缺陷分级 |
| **L3 真机** | NUI/输入/实体/时序改动必须起服；`fivem_console.py --key` + `police_live_probe.py`；每按一次键读一次 `phone.focus` | Live operator | 带时间戳的状态/审计读数（`LIVE_VERIFICATION.md:84-93`） |

另外两条**反自欺**闸门必须保留：`tools/dev/gate_mutation_smoke.py`（注入该被拦的形状，确认变红）和 `tools/dev/gate_stats.py --record`（找出长期 0 命中的规则）。`agent-operating-model.md:154` 的教训是真实的：CC 写的接线断言只检查字符串出现过，把实现短路掉仍然绿；只有独立复跑/反向注入才知道测试是不是摆设。

### 5.5 节奏：1–3 天或「切片就绪」触发，不按两周

- **Sprint 长度**：1–3 天，或「一个切片可验证」触发；12 月上线窗口内不要用两周 sprint。
- **Planning**：15 分钟，人定目标/排序/契约；产出 `SPRINT.md` 的 ≤7 项。
- **Daily**：不叫人，cron 生成摘要（全量/定向套件、gate_stats、BOARD 新鲜度、队列状态）。
- **Review**：不开发布会，看证据文件 + `release_check.py` 输出。
- **Retro**：每周一次，只改 `TECH_DEBT.md`、闸门预算、AGENTS 规则；不改代码。
- **12/24 前**：按 `docs/plan/2026-12-christmas-launch-research.md:160-162` 的三周表走；建议 12/20 后代码冻结，只留 P0 修复。内测目标是 48h 不崩、掉档 0、新手 30 分钟进城（`:154`），不是「功能全」。

### 5.6 成本与并发上限

| 项 | 单车道（推荐） | 双车道（满足退出条件后） |
|---|---|---|
| Writer | 1 | 2（不同平面/资源所有权） |
| Verifier | 1（干净上下文） | 2 |
| 编排/集成 | 1 | 1 |
| 活跃 agent 会话上限 | **3** | **5** |
| 同时起服的 FXServer | 1 | 1（真机窗口排班，不并行） |
| WIP | 2 | 4（2 写 + 2 验/排队） |
| 每片 token | 先实测 3 片，再设上限；超限即停 | 同上，按车道分账 |

外部成本只能作方向：Anthropic 多 agent 约 15× chat；Huzair 的 Scrum 流程约 1.5× 成本、1.4× 时间，且某些配置下每通过项 $0.68→$2.79（§3.1、§3.5）。**T-City 的单价必须自己测一轮**，不能拿别人的数字做承诺。

### 5.7 人在哪两个点介入

1. **计划/排序/契约变更**：sprint planning（≤15 分钟）——定目标、砍范围、拍板跨平面契约、决定阻塞项是否拆片。
2. **合并/发布/真机签收**：每个增量合并前看证据；每个真机窗口签字；发布前跑 `release_check.py`。你是唯一能说「这个可以上」的人。

例外升级：verifier 与 writer 连续 2 轮无法收敛、或涉及宪法条款（钱/权限/表 owner）时，升级给你；这不是第三个常规触点，而是异常处理。

### 5.8 如果你坚持两支队伍：按平面切，不按角色切

| | Team A | Team B |
|---|---|---|
| 所有权 | server Lua / DB / 经济 / 警察 / 任务 | NUI（`custom-phone/web`）/ 车机 / 氛围 / 客户端 Lua |
| 编制 | 1 writer + 1 verifier | 1 writer + 1 verifier |
| 验收 | pytest unit/architecture + DB 套件 + 服务端日志 | NUI 场景（node tests/nui/run.mjs） + svelte-check + build + 真机截图 |
| 共享面 | 集成者独占：24 个登记 JSON、CHANGELOG、INDEX、BOARD、AGENTS、跨平面契约 | 同左；只能提「契约变更请求」 |

硬约束（不满足就别开第二队）：

1. 只有一个 FXServer：真机窗口排班（A 单日、B 双日），否则两边互相 restart。
2. 合并串行：一次只进一个 PR；合并后全量跑。Huzair 评论区有人用 9 个各自绿的 PR 合出 5 个失败——「每个 PR 绿」不等于「组合绿」。
3. 每日合并窗口 ≤2 次；其余时间只攒分支。
4. 退出条件：连续 2 周回滚 0、跨队 bug 0、周期时间下降；否则回一队。

**我的保留意见**：这套「两支队伍」在纸面上可行，但在 12/24 前我不建议启动。原因不是理论，而是**集成和真机容量没有增加**：两支队伍只会把更多分支排到同一个合并队列和同一个真机窗口前。先让单车道跑两周，有数据再谈。

---

## 6. 对 T-City 的落地建议：7 步，按顺序

| # | 动作 | 成功判据 |
|---|---|---|
| **1** | **清红 + 统一规则**：重新审查 `phone:server:nuiProbe` / `nuiReady`（`net_events_allowlist.json:177`、`:186`），该修就修、该删就删、续期必须写新理由；把 `LIVE_VERIFICATION.md:112` 与 `agent-operating-model.md:146` 的冲突收敛成一页「launch 期 agent 操作契约」 | 全量套件恢复到「只有已知 skip、0 failed」；任一 agent 读到的是同一份写入/验证规则；没有「为了变绿改日期」的提交 |
| **2** | **把 BOARD 变成队列**：新建 `docs/plan/SPRINT.md`，≤7 项、七字段齐、按依赖排序；DoR 脚本缺字段就红 | 任一 agent 拿到卡片能在**零追问**下开工；故意删一个字段，闸门变红 |
| **3** | **一条 verify 命令**：定向 pytest + luac + svelte-check + nui + docs/BOARD 新鲜度 + `release_check.py`；全量单独一条；目标 <8 分钟（当前全量 7:25） | 一条命令输出「规则 → 通过/失败」表；writer 和 verifier 跑的是同一条 |
| **4** | **DB 与真机证据**：DB 改动必须带 CI 的 MariaDB job 证据（`.github/workflows/ci.yml:166`）；真机窗口脚本化，每条 PLAYTEST 用 `fivem_console.py` + `police_live_probe.py` 取证 | 每个 DB 改动有 CI DB 绿；每个真机增量有带时间戳的证据，不靠「我试过了」 |
| **5** | **单车道试点 3 天/2 片**：1 writer + 1 干净 verifier + 编排者；只从 `SPRINT.md` 顶部取片，WIP=2 | 5 个数：周期时间 ≤1.5 天/片、返工 ≤1 轮/片、合并冲突 0、人工 ≤30 分钟/片、token/片在预算内；任一不达标就不加第二队 |
| **6** | **合并队列 + 真机窗口**：一次一个 PR；合并前停服；合并后全量 + BOARD 再生 + release_check；真机窗口排班 | 连续 5 次合并无回滚；每次合并都有全量输出和看板再生记录 |
| **7** | **只有前 6 步稳定两周，才考虑第二车道**：按平面/资源所有权切；共享面集成者独占；带退出条件 | 连续 2 周 0 回滚、0 跨队 bug、周期时间下降；否则回一队，不解释为「agent 不行」 |

**注意**：第 1 步不是「跑一下测试看看」，而是**先决定过期 allowlist 条目该不该存在**。如果 `nuiProbe` 仍然需要，续期理由必须写清「为什么这个诊断事件仍然不回包、不落 PII、每 source 限频」；如果不再需要，删掉比续期好。这个动作本身就是一次「人拍板」，不能交给 agent 自动续期。

---

## 7. 风险清单：最可能让这套东西两周内烂掉的 5 条

| # | 风险 | 两周内的症状 | 对应闸门 |
|---|---|---|---|
| **1** | **共享写面撞车** | 两个分支都改 `CHANGELOG.md`/`docs/INDEX.md`/`BOARD.md`/登记 JSON/`AGENTS.md`；合并时冲突或一方被覆盖 | 每个共享文件唯一写者；生成物只由工具写；合并队列一次一个 PR；pre-commit ownership 检查 |
| **2** | **上下文交接腐烂** | SM/manager 的 brief 越写越短、越写越错；一个晚上换多个 SM（§3.5b）；规则在 handoff 中丢失；两队加载互相矛盾的文档 | 不建 SM 人格；一份 plan 文件；每片最多 1 次 handoff；禁止 agent 自行 spawn；上下文预算；先统一规则 |
| **3** | **验证自欺** | 写代码的人顺手写测试；断言只查字符串；两队各自 CI 绿、合并后坏；过期闸门被直接改日期续期 | 干净上下文 verifier；mutation smoke；独立复跑；真机证据；verifier 无合并权；过期项必须重新审查 |
| **4** | **运行树/真机车道争用** | 一个队 restart 服务器，另一个队的验证中断；半套文件被 FXServer 读到；核心模块 exec 把 12 个依赖资源停掉 | 写入锁；切分支/合并前停服；一个真机窗口；验证中途不 exec 核心模块（`LIVE_VERIFICATION.md:41`、`:103`） |
| **5** | **队列/任务/成本爆炸** | 任务从 63 变 609；每个卡住都 spawn 子任务；16 lanes/53 agents（§3.5b）；token 和 license 在两天内烧完 | DoR；WIP=2；禁止子任务；每片 token 上限；会话上限 3/5；超预算 kill switch；每周清理过期项 |

**两条额外提醒**：

- **闸门会随时间变红**。本次的 `nuiProbe`/`nuiReady` 过期就是例子；每周固定跑一次 `gate_stats` + 过期扫描，别等到合并当天才发现。
- **文档会自己分叉**。`LIVE_VERIFICATION.md:112` 与 `agent-operating-model.md:146` 的冲突不是笔误，是两套工作流叠加的残留；多 agent 会把这种分叉放大成行为分叉。

---

## 8. 与 Hermes 侧报告的分歧 / 未验证

我在写完后读了 `docs/engineering/2026-12-multi-agent-scrum-research-hermes.md`（292 行）。方向一致：都反对「两支全职能队伍」、都推荐「一队两车道」、都把 SM 去人格化。分歧与修正如下：

| # | Hermes 侧 | 我的核对 | 影响 |
|---|---|---|---|
| 1 | 「地基类工作（P0 闸门）其实是干净的」 | 架构套件当前 **1 failed**：`nuiProbe`/`nuiReady` 于 2026-11-30 过期 | 这是开队前必须先清的红；否则两队继承同一个红基线 |
| 2 | 「132 个依赖 DB 的用例默认 skip」 | 当前全量 **148 skipped**；132 是 v0.7a 历史值 | 容量估算要用 148，不是 132 |
| 3 | 「全量 pytest 正常 4–5 分钟」 | 实测 **7:25** | 合并队列的固定成本被低估；每日合并窗口要按 8 分钟算 |
| 4 | 「BOARD 45 份计划，26 条 active」 | 我数到 **44 行数据、26 条 active**；且只有 3 份计划真有 `plan-status` | 差 1 行不影响结论，但「多数未登记」这一点被低估了 |
| 5 | 「按平面切的两队可试点」 | 同意形态，但**不建议在 12/24 前试点**；先跑单车道两周 | 这是实质分歧：Hermes 给的是「可试点」，我给的是「先别试」 |
| 6 | 「三张登记表」 | 实际 24 个 `tests/architecture/*.json`；核心三张之外还有预算/查询/导出/NUI 契约 | 共享面比「三张」更大，集成者负担更重 |

**未验证 / 读不到**：

- T-City 每个切片的真实 token 成本：未测；本文只给上限框架，不给承诺数字。
- 两条车道对 T-City 的净增益：未试点；这是【未验证】，不是结论。
- KGMACG（ACM TOSEM，https://dl.acm.org/doi/full/10.1145/3842390）关于 ChatDev 多模块能力的数字：页面被 Cloudflare 拦截，未能直接核对；本文因此只采用可访问的 E2EDev 数据。
- Scrum.org 的「1 人 + 8 agent、12 个月」案例（https://www.scrum.org/resources/empiricism-machine-speed-part-3-agentic-case-study-relentless-raptors）：页面返回 403，未采用其数字。
- 116 这个资源数的来源：`AGENTS.md:17` 与 `ARCHITECTURE.md:80` 都写 116，但实测 119 个 manifest、89 个启用；不排除是历史快照或特定口径，本文按「口径不明」处理。

---

## 9. 来源

**仓库内**

- `AGENTS.md:17`（116 资源）、`:45`（无测试不算完成）、`:63`（测试命令）、`:80-82`（真机工具）、`:88`（运行树）、`:97-99`（唯一工作树/停服）、`:108`（不改闸门）
- `docs/engineering/CONSTITUTION.md:22-31`（十条红线，尤其 1/4/6/8/9）
- `docs/engineering/ARCHITECTURE.md:19-43`（四平面）、`:60-61`（跨资源契约）、`:80`（116 资源）
- `docs/engineering/agent-operating-model.md:140-147`（四步分工）、`:154`（独立复跑教训）、`:156`（全量 4–5 分钟）、`:225-234`（mutation smoke / gate_stats）
- `docs/engineering/WORKTREE.md:33`（唯一工作树+运行树）、`:40`（双树的价值不值得故障模式）、`:51`（分支命名）
- `docs/engineering/LIVE_VERIFICATION.md:19-25`（何时必须真机）、`:41`（别 exec 核心模块）、`:45-52`（工具）、`:54-68`（确定性回路）、`:84-93`（三种断言）、`:103`（restart 连坐）、`:112`（CC 不写仓库）
- `docs/plan/BOARD.md:1`、`:6`、`:9-11`（自动生成/手改覆盖/计划行）
- `docs/INDEX.md:1`、`:5`（自动生成/327 份文档）
- `PROJECT_PROGRESS.md:11-13`（不是进度真源）、`:183-184`（286 passed/132 skipped 的历史记录）
- `docs/plan/2026-12-christmas-launch-research.md:21`（12/24 白名单内测 30–50 人）、`:32`（A 档）、`:136`（662MB 资源）、`:154`（48h 目标）、`:160-162`（三周表）
- `T-CityLite.base/tests/architecture/net_events_allowlist.json:177`、`:186`（过期条目）
- `T-CityLite.base/tests/architecture/test_net_event_auth.py:287`（过期断言）
- `T-CityLite.base/tests/architecture/table_owners.json:1`、`net_events_allowlist.json:1`（登记表示例；目录下共 24 个 JSON）
- `T-CityLite.base/tests/check_cfgs.py:1`（89 个 ensure/start 的实测来源）
- `.github/workflows/ci.yml:166`（MariaDB service）、`:194`（DB 依赖安装）
- `CHANGELOG.md:20`（Unreleased 段；文件 289,142 bytes）
- `tools/dev/{release_check,gate_stats,gate_mutation_smoke,reuse_scan,fivem_console,police_live_probe}.py`（工具存在性）

**外部**

1. Anthropic, *How we built our multi-agent research system*（2025-06-13）— https://www.anthropic.com/engineering/multi-agent-research-system
2. Cognition, *Don't Build Multi-Agents*（2025-06-12）— https://cognition.com/blog/dont-build-multi-agents
3. Cognition, *Multi-Agents: What's Actually Working*（2026-04-22）— https://cognition.com/blog/multi-agents-working
4. MetaGPT, arXiv:2308.00352 — https://arxiv.org/abs/2308.00352
5. ChatDev, arXiv:2307.07924 — https://arxiv.org/abs/2307.07924
6. E2EDev, arXiv:2510.14509v4（2026-04-16）— https://arxiv.org/html/2510.14509v4
7. Huzair Saputra, *I benchmarked a Scrum workflow for AI coding agents*（2026-11-06/14）— https://dev.to/huzair_saputra/i-benchmarked-a-scrum-workflow-for-ai-coding-agents-heres-what-it-fixed-and-what-it-costs-4aja
8. Huzair Saputra, *I ran 42 more agent sprints on a harder task*（2026-11-12/14）— https://dev.to/huzair_saputra/i-ran-42-more-agent-sprints-on-a-harder-task-heres-what-the-workflow-didnt-fix-33hj
9. Mihai Perdum, *Scrum is dead with AI: my Claude agents sprint disaster*（2026-12-09）— https://dev.to/mihai_leanzero/scrum-is-dead-with-ai-my-claude-agents-sprint-disaster-ahe
10. ElysiumQuill, *We Tried Letting AI Agents Manage Our Sprint*（2026-05-18）— https://dev.to/elysiumquill/we-tried-letting-ai-agents-manage-our-sprint-heres-what-actually-happened-3c1l
11. Lynx Tech Blog, *Three Agents Parallel Development 实测：11 处冲突*（2026-12-07）— https://blog.lynxflow.co/en/posts/multi-agent-parallel-development-test-11-conflicts-and-the-integration-trap/
12. LangChain, *How and when to build multi-agent systems*（2025-06-16）— https://www.langchain.com/blog/how-and-when-to-build-multi-agent-systems
13. KGMACG, ACM TOSEM — https://dl.acm.org/doi/full/10.1145/3842390（访问被 Cloudflare 拦截，【未验证】）
14. Scrum.org, *Empiricism at Machine Speed Part 3* — https://www.scrum.org/resources/empiricism-machine-speed-part-3-agentic-case-study-relentless-raptors（访问 403，【未验证】）

---

## 10. 一句话收束

**把「两支 Scrum 队伍」改成「一条写入车道 + 一条验证车道 + 一条集成/真机车道」，把 Scrum 从角色剧场改成队列、WIP 和证据；先清掉 2026-11-30 过期的红闸门，再用 3 天试点跑出周期时间、返工率、人工分钟和 token/片四个数。四个数不降，加第二队只是把同样的混乱复制一份。**
