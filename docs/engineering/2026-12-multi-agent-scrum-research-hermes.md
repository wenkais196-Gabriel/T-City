---
id: multi-agent-scrum-research-hermes
type: research
status: active
system: meta
owner: hermes
updated: 2026-12-10
review_by: 2027-01-10
---

# 多 agent 协同 × Scrum 编排：T-City 可行性调研（Hermes 侧）

> 问题：能不能在 Hermes 的多 agent 界面里仿 Scrum 编排两支并行队伍（SM/开发/测试），按 sprint 推进「发现问题 → 开发 → 测试」？
> 方法：外部证据（Anthropic / Cognition / 真实 agent-sprint 实录 / MetaGPT 系）+ 本仓实测（命令输出）+ 现有工程体系对照。
> 配套：CC 侧独立报告 `2026-12-multi-agent-scrum-research-cc.md`；分歧见 §9。

> [!NOTE]
> **2026-12-10 晚补记（同步 origin/master，落后 384 个提交后）**：上游已把
> `phone:server:nuiProbe` / `nuiReady` 续期到 **2027-03-31**，所以 §1 的「当前是红的」
> 只对本机当天上午的快照成立；上游同时已拍板拓扑 B（`docs/engineering/multi-agent-topology.md`：
> 1 编排 + 2 写 + 2 读 + 值守）。本文 §5 的「单写者」应读作「**同一文件集**单写者」——与那份
> 文档的「文件集不相交时两写者并存」并不矛盾。

---

## 0. 一页结论

1. **骨架对，形态错。** Scrum 里值得抄的是「一个目标、一条排序队列、WIP 上限、可检验的增量」；不值得抄的是「角色扮演 + 会议 + 估算」。把后者交给 agent，行业里已经有人跑出过完整事故：3 天、63 个任务膨胀到 609 个、一晚上 13 个 Scrum Master 交接、并发 53 个 agent（§2.6）。
2. **两支队伍在当前仓库约束下不可行**——不是理论不可行，是这台机器不可行：唯一工作树同时是运行树（`AGENTS.md:97`）、只有一个 FXServer、共享登记表/CHANGELOG/BOARD 都是单点写入、真机验证只有一条车道。两支队伍的结果是把 WIP 翻倍、把合并变成排队，而不是把吞吐翻倍。
3. **唯一值得试的并行是「按平面切」**：server/DB/经济 一条，NUI/手机/车机 一条；共享面（net event 登记、`table_owners`、导出、数值预算、CHANGELOG、INDEX/BOARD）由一个集成者独占，队伍只能提「契约变更请求」。这正好落在你已有的红线 8「一次改动只动一个平面」（`docs/engineering/CONSTITUTION.md:29`）。
4. **真正卡住 loop 的不是 agent 数量，是三个断点**：①队列没有排序和 Definition of Ready；②验证信号不可自动跑（148 个依赖 MySQL 的用例默认 skip；真机要人按键）；③合并与验收只有一个人、且没有车道。**而且当前不是绿的**：架构套件 1 failed——`nuiProbe`/`nuiReady` 的 allowlist 于 2026-11-30 过期（`tests/architecture/net_events_allowlist.json:177`、`:186`）。任何队伍都会继承这条红，所以第 0 步是**清红**，不是招人。先修这三处，一个 writer 的吞吐就会明显上来——再谈第二个 writer。
5. **推荐形态：一队两车道**（writer + 干净上下文的 verifier）+ 单条集成车道 + 周节奏。Scrum Master **去人格化**：它的三个真实职能（守 WIP、保队列真实、扫障碍）用脚本和闸门实现，不建一个只会写 brief 的 agent。**12/24 前不开第二队**，1 月拿单车道数据再评估。

---

## 1. 先说你现在的真实状态（不猜）

| 事实 | 实测/出处 |
|---|---|
| 离线测试规模 | `pytest tests/unit tests/architecture --collect-only` → **1953 tests collected**（本次实测，9.55s）；全量实跑 **7:25**，结果 **1 failed / 1804 passed / 148 skipped** |
| 开服闸门 | `python3 tools/dev/launch_check.py --ci` → **P0 未解决 0 项，P1/P2 警告 1 项**（本次实测）；注意它只管开服清单，不是全量闸门 |
| **当前是红的** | 架构套件 **1 failed**：`phone:server:nuiProbe` 的 allowlist 于 **2026-11-30 过期**（`T-CityLite.base/tests/architecture/net_events_allowlist.json:177`，断言在 `test_net_event_auth.py:287`）；同文件 `:186` 的 `nuiReady` 同样过期。这是**时间**导致的红，不是代码错——但任何队伍都会继承它 |
| 依赖 DB 的用例 | 当前 **148 skipped**；132 是 v0.7a 的历史值（`PROJECT_PROGRESS.md:183-184`，且 `:11-13` 已声明该文件不是进度真源） |
| 基石收口 | P0/P1/P2 全完成，`1374 passed / 148 skipped`（含 integration），`gate_coverage` 未证明数 **276**（`docs/engineering/2026-11-foundation-plan.md:123`、`:126`）；仍开口 3 件：5 处 `Citizen.Await`、client 19 个顶层缓存点、`DirtyFlush` 未实现（`:131-136`） |
| 资源口径 | `AGENTS.md:17` 写 116，实测 **119 个 `fxmanifest.lua`**、配置里实际 ensure/start **89** 个（`tests/check_cfgs.py`）。116 属于陈旧/口径不明，别拿它做容量估算 |
| 当前开发阶段 | v0.7a 代码完成、待实机验收（`PROJECT_PROGRESS.md:36`、`:55`） |
| 工程体系 | 已有 L0–L5：宪法/四平面/AGENTS 分层/五阶段模板/技能/闸门（`docs/engineering/agent-operating-model.md`） |
| 分工现状 | 「调研 Hermes+CC 联合；开发 CC 独占；验收 Hermes」（`docs/engineering/agent-operating-model.md:140-154`） |
| 计划积压 | `docs/plan/BOARD.md` 45 份计划，其中 **26 条 `active`**，多数「未登记」片状态（`docs/plan/BOARD.md:9-11`） |
| 上线目标 | 12/24 白名单封闭内测 30–50 人、不收费（`docs/plan/2026-12-christmas-launch-research.md:21`、`:32`） |

**所以「开发、测试还剩非常多」这句话要拆开看**：地基类工作（P0/P1/P2）已经收口、并且有可复核数字（`:123-126`）；真正剩下来的是 ①v0.7a 的实机验收，②内容层（jobs-content R0–R6 还是 `draft`，`docs/plan/README.md`），③DB 用例转绿 + 真机回归。也就是说，你缺的主要不是「人手」，是**把这三类活整理成一条可拉取的队列**。

### 1.1 为什么「无法开始合理 loop」——三个断点，与 agent 数量无关

1. **队列断点**：BOARD 是「状态表」，不是「队列」。它没有优先级、没有依赖、没有 DoR。一个 agent 拿到「未登记」的计划，只能自己发明范围——这就是任务膨胀的温床。
2. **验证断点**：1800 个离线用例给的是「没有回归」，不是「这个增量有用」。148 个 DB 用例是 skip，真机验证要人按键；而且当前架构套件本身有 **1 条红**（allowlist 过期），所谓「全绿基线」并不存在。
3. **合断点**：`CHANGELOG.md`（289KB）、`docs/INDEX.md`、`BOARD.md`（自动生成，手改会被覆盖，`docs/plan/BOARD.md:4`）、24 份 `tests/architecture/*.json` 登记/预算表都只有一个写者——现在这个写者是你/我，且没有车道概念。

**Little's law 的直接后果**：吞吐 = WIP / 周期时间。在上面的断点没修之前加一支队伍，等于把 WIP 从 3 抬到 6，而合并与真机验证的容量没变 → 周期时间翻倍、返工率上升。这就是「两支队伍很忙，但发布没提前」的经典形态。

---

## 2. 把你的想法拆成 4 个可独立判断的命题

| # | 命题 | 判断 | 主要依据 |
|---|---|---|---|
| P1 | 「SM + 开发 + 测试」的角色扮演能提高 agent 队伍的产出 | **否** | SM 的实际产出只有 brief，而 brief 是上下文腐烂的入口（§2.6）；流程纪律有用，但要用代码强制，不是用角色（§2.5） |
| P2 | 两支队伍并行能提高吞吐 | **否（当前约束下）** | 单运行树/单服/单写面（§1）+ 集成是串行的（§2.4） |
| P3 | Scrum 流程能「发现新问题」 | **半对** | Scrum 的发现来自信号源（玩家/日志/评审）；agent 没有信号源时只会造任务（§2.6 的 63→609） |
| P4 | Hermes 新多 agent 界面能承载这套编排 | **是，但只解决可见性** | 界面/会话只是观测层；协调正确性仍取决于单写者 + 闸门（§2.3） |

下面逐条给证据。

---

## 3. 外部证据

### 3.1 Anthropic：多 agent 是「研究型任务」的放大器，不是「编码」的

- 多 agent（Opus 主 + Sonnet 子）在内部研究评测上比单 agent 高 **90.2%**，但这是**广度优先、可并行拆分**的任务。
- 代价：多 agent 约 **15×** chat 的 token；agent 本身约 4×。
- 原文对编码的判断很直接：*"most coding tasks involve fewer truly parallelizable tasks than research, and LLM agents are not yet great at coordinating and delegating to other agents in real time."*
  来源：https://www.anthropic.com/engineering/multi-agent-research-system

**对 T-City 的含义**：调研/穷举（找所有调用点、对账登记表、扫断链）适合多 agent；**改一个资源**不适合。你的「测试队伍」如果做的是「读代码找缺口」→ 适合；如果做的是「并行改代码」→ 不适合。

### 3.2 Cognition 2025：不要建多 agent（编码场景）

两条原则（原文）：
1. *Share context, and share full agent traces, not just individual messages.*
2. *Actions carry implicit decisions, and conflicting decisions carry bad results.*

原文还点了一句当时的 Claude Code：子 agent 只被派去**回答问题**，从不并行写代码，因为子 agent 缺上下文、并行会给出互相冲突的决策。
来源：https://cognition.com/blog/dont-build-multi-agents

### 3.3 Cognition 2026：真正有效的多 agent 长什么样

10 个月后的复盘（《Multi-Agents: What's Actually Working》，2026-04-22）：
- **写入保持单线程**，其它 agent 只贡献「智力」不贡献「动作」：*"multi-agent systems work best today when writes stay single-threaded and the additional agents contribute intelligence rather than actions."*
- **generator–verifier 回环**：干净上下文的 reviewer 平均每 PR 抓 **2 个 bug，其中约 58% 是严重级**（逻辑错、缺边界、安全）。关键反直觉点：**编码与评审最好不共享上下文**——评审 agent 从 diff 反向推理，不被实现过程污染。
- **manager–children**（一个 manager 拆活、子 agent 执行、manager 汇总）能扩展到「一个特性跨十个 PR」，但作者承认「比预想的更需要上下文工程」，且常见故障是 manager 过度规定、误以为和子 agent 共享状态。
- **无结构 swarm 是干扰项**；那些「200k 行浏览器 / 10 万行 C 编译器」的演示都有**简单可验证的成功判据**，而真实软件要的是「放大人的品味和判断」。
  来源：https://cognition.com/blog/multi-agents-working

### 3.4 三 agent 并行实测：11 处冲突，测试全绿但页面裸奔

受控实验：3 个 agent、3 个 worktree、彼此不可见，各自 55 秒完成提交；合并时 **11 处代码冲突 + 重复逻辑**；7 个单测全过，但 CSS 冲突导致页面样式全丢。
结论原文：「并行的是代码生成，串行的是集成」。
来源：https://blog.lynxflow.co/en/posts/multi-agent-parallel-development-test-11-conflicts-and-the-integration-trap/

**这是你「两支队伍」最可能踩的坑**：每支队伍的 CI 都绿，合起来坏；而你的 NUI/手机前端正是 CSS/焦点/输入这类「测试管不到、一合就撞」的地方。

### 3.5 42 次 agent sprint 的预注册基准：流程能保证「完整」，保证不了「正确」

作者先做 6 次（1 个小仓库），被质疑样本小，又做了 **42 次 / 7 个模型 / 两个厂商 / 隐藏验收测试 / 预注册**：
- 流程的作用：报告与评审结论的缺失从 **10/21 降到 2/21**；DoD 完成度显著上升；**没人**（两个 arm 都没有）越过写入区域。
- 流程**不能**保证正确：整套隐藏测试全过，无流程 **3/21**，有流程 **4/21**。原文：*"A workflow can make sure tests exist and get reviewed. It can't make the reviewer spot an authorization rule nobody wrote down."*
- 成本：1.5×（首个实验）；某个配置下每个通过项的单价从 **$0.68 → $2.79**。
  来源：https://dev.to/huzair_saputra/i-benchmarked-a-scrum-workflow-for-ai-coding-agents-heres-what-it-fixed-and-what-it-costs-4aja
  https://dev.to/huzair_saputra/i-ran-42-more-agent-sprints-on-a-harder-task-heres-what-the-workflow-didnt-fix-33hj

**注意他「Scrum 流程」的真实实现**：一个**从不写业务代码**的 SM 会话 + 角色各自 worktree + 路径写权限 + 每次提交前的 ownership 检查 + 每个 item 一个 PR + 只有 PR head 上 CI 绿且由一个「既没写代码也没写测试」的会话评审后才合并。**是机制，不是仪式**。

### 3.6 一次完整的 AI Scrum 事故（2026-12-04 ~ 12-09，三天）

同一位作者（前 Atlassian/Scrum Master）把 Scrum 完整交给 Claude agent 队伍，实录要点：
- 计划 **63 个任务 → 609 个**；351 个是一层子任务、174 个两层、18 个三层、3 个四层；113 个被丢弃。任务名长成 `S4-10-x02-x03-x01-x01`。
- 一晚上 **13 个 Scrum Master** 接力，每个 360k 上下文就换人、每个都写交接文件；「一晚有相当一部分时间在写关于写交接的交接」。
- 并发 **16 lanes**，后来 **53 个 agent**；屏幕上大部分是协调，不是开发。
- Sprint 1 没正常收尾，Sprint 2 在 Sprint 1 还在跑时开始；Sprint 3 承诺的任务在 Sprint 4 消失。
- 根因（他的原话）：*"the brief it wrote for the agent was a compressed, slightly wrong copy of that; the agent's handoff to the next agent was a compressed, slightly wrong copy of the copy... 每加一层管理就多一层腐烂"*。
- **最后什么work了**：解散 agent，全部回到主会话；靠 **hooks（规则由代码强制）** + 循环/目标 + **一个会话自己维护的计划文件**。作者原话：*"One session can't desync with itself."* agent 只留两个用途：**red-team 评审**（各自独立、不被告知结论）和**bug 猎取**（问题窄、答案可丢弃）。
  来源：https://dev.to/mihai_leanzero/scrum-is-dead-with-ai-my-claude-agents-sprint-disaster-ahe

**这份实录几乎是你要做的事的反面教材**，而且它证明了一件有用的事：**审计型 agent（verifier/red-team）是唯一在多 agent 下稳定收益的角色**——这与 §3.3 的 generator–verifier 结论一致。

### 3.7 MetaGPT / ChatDev 这类「角色扮演软件公司」

它们证明了「角色 + SOP」能让 LLM 产出**小而自洽**的程序（MetaGPT 论文：https://arxiv.org/html/2308.00352v7 ），但它们的验证是「生成物内部自洽 + 少量基准」，不是「跨资源的业务不变量」。

E2EDev 基准（46 个真实 Web 项目、244 条需求、703 个 BDD 测试，arXiv:2510.14509v4）给出的是反面数字——**GPT-4o 下需求准确率/测试准确率**：Vanilla 45.95/60.88，ChatDev **44.73/58.09**，MetaGPT **5.39/10.66**；换 GPT-4o-mini 时 MetaGPT 直接 **0.00/0.17**。论文原话：*"Agentic frameworks do not consistently improve the effectiveness of base LLMs."*

**对 T-City 的含义**：角色扮演框架在「小项目端到端」上都不稳定，更不能替代「跨资源不变量」的裁判。T-City 的核心风险是钱只走统一出口、net event 必鉴权、表 owner 唯一、诊断不回包（`docs/engineering/CONSTITUTION.md` 十条）。这些判据只能由**你已有的闸门**给。

---

## 4. 结论：Scrum 的六个部件，留下哪些

| 部件 | 在 agent 队伍里的可行形态 | 你的落点 |
|---|---|---|
| Product Goal / Sprint Goal | **留**。固定窗口 + 单一主题 | 12/24 内测清单（`2026-12-christmas-launch-research.md:32`） |
| Product Backlog | **留，但必须变成队列**：排序 + DoR + 依赖 | 新建 `docs/plan/SPRINT.md`（≤7 项），BOARD 继续做状态真源 |
| 三角色 | **改造**：PO = 人；SM = 脚本 + 一个编排者；Dev = 单 writer；QA = 干净上下文 verifier | 不建 SM 人格 |
| 四个会议 | **降频**：planning 15min（人）；daily 用 cron 摘要；review 看证据文件；retro 看 `gate_stats` + `TECH_DEBT.md` | 产物化，不开会 |
| 估算 / 故事点 | **删**。实测里 ETA 是谎言（§3.6），且真实 cycle time 可测 | 用「切片大小 + 实测周期」 |
| Definition of Done | **留，机械化** | 已有五阶段模板 + CI + `release_check.py` |

一句话：**Scrum 的本质是「透明、检视、适应」的经验过程控制，角色只是载体**。你要的是这套控制回路，不是那套剧场。

---

## 5. 推荐方案：一队两车道（单写者 + 干净验证者 + 单集成车道）

### 5.1 组织（不建人格，建职责）

```
                 ┌──────────────────────────────┐
  你（PO，2 个触点）│ 周一 15min 定 sprint 目标/排序  │
                 │ 周五 30min 验收增量 + 拍板      │
                 └──────────────┬───────────────┘
                                │
                    ┌───────────▼────────────┐
                    │ 编排者（Hermes）        │  队列、brief、闸门、合并、CHANGELOG/BOARD
                    └───────┬────────┬───────┘
                            │        │
              ┌─────────────▼──┐  ┌──▼──────────────────┐
              │ Writer（CC）×1 │  │ Verifier（干净上下文）×1 │
              │ 代码 + 先红测试 │  │ 只读代码 + 反向注入 + 报缺陷 │
              └─────────────┬──┘  └──┬──────────────────┘
                            │        │
                    ┌───────▼────────▼───────┐
                    │ 单条集成车道（一次一个 PR）│  合并后跑全量 + BOARD 再生 + release_check
                    └────────────────────────┘
```

### 5.2 队列：一个文件，七个字段

`docs/plan/SPRINT.md`，每项必须齐：

| 字段 | 判据 |
|---|---|
| 目标（一句话） | 能回答「做完之后哪个玩家行为/哪个闸门变绿」 |
| 平面 | server / client / NUI / 文档（一次只一个，红线 8） |
| 允许写的路径 | 目录级白名单（给 pre-commit ownership 检查用） |
| 验收命令 | 一条可复现命令（pytest 节点 / luac / svelte-check / 真机脚本） |
| 证据形态 | 截图 / 日志片段 / 测试输出原文 |
| 回滚 | revert 这个分支即可，或迁移的 down 路径 |
| 依赖 | 关掉的卡片 / 需要人拍板的事 |

**DoR 闸门**：缺任一字段 → agent 不开工。这一条单独就能消灭「任务膨胀」。

### 5.3 每片的工作流（7 步，失败就回退，不新增子任务）

1. **取片**（编排者）：只从 SPRINT.md 顶部取，WIP 上限 2（1 writer + 1 排队）。
2. **建分支**：从 `origin/master` 切，worktree 可选；声明允许写路径。
3. **先红**（writer）：先写失败测试/验收脚本 → 跑一次记录红。
4. **实现→绿**（writer）：只改白名单内的路径；跑局部闸门；**不许开子任务**，卡住就在卡片上写「blocked: 原因」。
5. **验证**（verifier，干净上下文）：只看 diff + 验收命令；必须给 `path:line` + 复现；**没有放行权**，只有「列出缺陷」权。
6. **回环**（writer）：逐条回应缺陷；最多 2 轮，第 3 轮升级给人。
7. **集成**（编排者）：一次合一个；合并后跑**全量 + BOARD 再生 + `release_check.py`**；写 CHANGELOG；卡片关闭并贴证据。

### 5.4 并发与成本

- **WIP = 2**（一个在写、一个在验/排队）。跑满 2 个 sprint、回滚 0 次后，才允许第二个 writer，且必须落在**不同平面**。
- 模型路由：writer 用快模型（flash），verifier 与计划用强模型（pro）。Cognition 的「smart friend」结论是：**跨 frontier 的能力路由**比「小模型向大模型求助」更早work。
- 多 agent 只在 **L3+**（跨文件/跨平面）开；L1/L2 直接做。理由：15× token 的代价只有在「任务价值高 + 可并行」时才划算（§3.1）。

### 5.5 节奏

- 周一 15min（人）：定 sprint 目标（≤7 项）、排序、拍板阻塞项。
- 每日：cron 生成摘要（全量离线套件 + gate_stats + BOARD 新鲜度 + 队列状态），不叫人。
  ⚠️ 注意：cron 单次工具调用约 425s 上限、单次运行 3 分钟硬中断——**全量套件必须由脚本跑、把结果喂给 agent**，不能让 agent 在 cron 里自己跑测试。
- 周三 2h（人）：真机窗口，按 `fivem_console.py` 脚本批量过 PLAYTEST 项。
- 周五 30min（人）：看证据文件 + `release_check.py` 输出，验收增量；retro 只更新 `TECH_DEBT.md` 与闸门预算。

---

### 5.6 Hermes 里已经有这套东西的 80%（别自己造 Scrum）

本机实测 `hermes kanban --help` / `swarm --help` / `create --help` 直接给出这些原语：

| 你需要的能力 | 现成命令 | 说明 |
|---|---|---|
| 持久队列 + 认领 | `hermes kanban create / list / assign / claim / link` | SQLite 板，跨 profile，可依赖、可 block/unblock |
| **DoR 自动化** | `create --triage` + `--completion-contract` | `--triage` 会先让 specifier 把规格补全再 promote 到 todo——这正是「缺字段不开工」 |
| 隔离写入 | `create --workspace worktree --branch <name>` / `--project` | 每卡一个 worktree + 分支，和 §3.5 的做法一致 |
| 生成→验证→汇总 | `hermes kanban swarm --worker ... --verifier ... --synthesizer ...` | 官方形态就是「并行 worker → verifier → synthesizer」 |
| 复盘/度量 | `kanban stats / runs / log` | 周期时间、失败率的原始数据 |

**但有一条硬约束不能忘**：`swarm` 的并行 worker 仍然是**并行写入**，所以它只适合「产物互不覆盖」的活（只读调研、多角度审查、测试用例生成、red-team），**不适合同一个 repo 的业务代码**（§2.3 / §3.4）。业务代码永远是「一个 writer + 一个干净 verifier」。

---

## 6. 如果你坚持两支队伍：按平面切，不按角色切（Nexus-lite）

### 6.1 边界

| | Team A | Team B |
|---|---|---|
| 平面 | server Lua / DB / 经济 / 警察 / 任务 | NUI（`custom-phone/web`）/ 车机 / 氛围 / 客户端 Lua |
| 资源目录 | `resources/[custom]/{custom-economy,custom-quest,custom-police,custom-crime,...}` | `custom-phone/web`、`tcity-dashboard`、`tcity-atmosphere` |
| 验收 | pytest unit/architecture + DB 套件 + 服务端日志 | NUI 场景（node tests/nui/run.mjs）+ svelte-check + build + 真机截图 |
| 每队编制 | 1 writer + 1 verifier | 1 writer + 1 verifier |

### 6.2 共享面：集成者独占（队伍只能提「契约变更请求」）

- `T-CityLite.base/tests/architecture/*.json`（net event allowlist / `table_owners.json` / 查询 / 导出 / 数值预算 / NUI 契约）
- `CHANGELOG.md`、`docs/INDEX.md`、`docs/plan/BOARD.md`（生成物）
- 根 `AGENTS.md` 与宪法/架构文档
- **跨平面契约**：事件名、字段、错误码（红线 8 要求显式声明）

### 6.3 硬约束（不满足就别开第二队）

> **时间约束先说死**：12/24 封闭内测之前**不开第二队**。两支队伍不会增加合并与真机容量，只会把更多分支排到同一个队列前。先用单车道跑两周，拿到周期时间/返工率/人工分钟三个数，1 月再评估。

1. **只有一个 FXServer**：真机窗口必须排班（A 单日、B 双日），否则两边互相 restart。
2. **合并串行**：integration 分支一次只进一个 PR；每个 PR 合并后**全量跑**（§3.5 评论区的教训：9 个各自绿的 PR 合起来失败）。
3. **每日合并窗口 ≤ 2 次**，其余时间只攒分支。
4. **退出条件**：连续 2 周回滚 0 次、跨队 bug 0 个、周期时间下降——否则回一队。

### 6.4 我不建议的东西（明确反对）

- 每队一个「Scrum Master agent」：没有杠杆，产出只有 brief，而 brief 是腐烂入口（§3.6）。
- 每个 agent 一个 worktree 就以为隔离了：共享的 DB schema、事件名、CSS 全局类不在 worktree 里（§3.4）。
- 「sprint 会议」：agent 之间开会 = 上下文互相污染 + token 燃烧；用文件和闸门代替。
- 引入 CrewAI / AutoGen / MetaGPT 框架：会绕开你已有的 L5 闸门，等于把裁判换成一个不认你宪法的角色。

---

## 7. 第一步：两周内做这 8 件（第 0 步是清红，每件有验收）

| # | 动作 | 验收 |
|---|---|---|
| 0 | **清红 + 统一规则**：重新审查 `nuiProbe` / `nuiReady`（`net_events_allowlist.json:177`、`:186`）——不需要就删，需要就写新理由续期；把 `LIVE_VERIFICATION.md:112`（「CC 不用写代码」）与 `agent-operating-model.md:146`（「开发 CC 独占」）收敛成一页「launch 期 agent 操作契约」 | 全量恢复「0 failed + 已知 skip」；任一 agent 读到同一份写入/验证规则；没有「为变绿改日期」的提交 |
| 1 | 建 `docs/plan/SPRINT.md`：≤7 项、七字段齐、按依赖排序 | 任一 agent 拿到卡片能在**零追问**下开工 |
| 2 | DoR 闸门脚本（缺字段/缺验收命令 → 红） | 故意删一个字段，闸门变红 |
| 3 | DB 测试环境（compose + schema 导入），把 148 个 skip 转绿 | 一条命令跑完 DB 套件，CI DB job 全绿 |
| 4 | 一条 `verify` 命令：pytest + luac + svelte-check + nui + docs 闸门 + BOARD 检查 | <6 分钟，输出「规则 → 通过/失败」表 |
| 5 | Verifier 协议：干净上下文、只读代码、必须 `path:line` + 复现、只报不放行 | 同一 diff 上 verifier 至少报出 1 条 writer 没想到的缺陷（连续 3 片） |
| 6 | 单条集成车道 + 合并清单（合并后全量 + BOARD 再生 + release_check） | 连续 5 次合并无回滚 |
| 7 | 真机窗口脚本化（`fivem_console.py` 批量按键 + `police_live_probe.py` 取证） | 一次 2h 窗口覆盖 ≥10 条 PLAYTEST 项，证据自动落盘 |

> 注意：现有 `tests/run_all.py` **不是**第 4 项那条命令——它只跑 5 项 legacy 检查（CFG / lint / schema / 依赖 / bus 接线，`T-CityLite.base/tests/run_all.py:15-21`），不含 pytest unit/architecture、NUI、`svelte-check`、文档闸门与 BOARD 新鲜度。别把「有 run_all」当成「有 verify」。

**成功的判据不是「agent 干了多少活」，是三个数**：周期时间（天/片）、返工率（verifier 缺陷数/片）、人工分钟/增量。这三个数不降，加人就是加成本。

---

## 8. 为什么不用新框架，而用你已有的东西

你的 `agent-operating-model.md` 已经是完整的 harness：L0 宪法、L1 四平面、L2 AGENTS 分层、L3 五阶段、L4 技能、L5 闸门。**Scrum 只需要作为 L3 的「节奏层」接上去**，不需要新框架。

Hermes 侧能直接用的三样（也是「新交互页面」真正有用的部分）：

- `delegate_task`：并行子 agent，扁平深度 1、默认最多 10 个；子 agent **不能问问题**，所以只适合边界清楚的活（red-team、穷举、扫文档）。
- `Kanban`：持久 SQLite 队列 + 每任务 worktree/branch + dispatcher 认领；这才是「队列 + 车道」的正确载体，比在聊天里喊「你去写」可靠。
- `cron`：每日摘要、夜间全量；注意单次运行 3 分钟硬中断，重活交给脚本。
- 多 agent 会话页：**观测层**。它让你看得见谁在干什么，但看不见「两个 agent 的隐式决策是否冲突」——后者只能靠单写者 + 契约 + 闸门。

---

## 9. 与 CC 报告的分歧 / 交叉核对

CC 侧报告：`docs/engineering/2026-12-multi-agent-scrum-research-cc.md`（391 行）。方向一致（都反对两支全职能队伍、都推荐一队两车道、都要求 SM 去人格化），它对本文做了 6 处修正，我逐条复核如下：

| # | 本文原说法 | CC 的核对 | 我的复核 | 处置 |
|---|---|---|---|---|
| 1 | 「地基类工作（P0/P1/P2）已经收口」（只跑了 `launch_check --ci`） | 架构套件当前 **1 failed**：allowlist 过期 | ✅ 实测复现：`test_net_event_auth 1 failed / 12 passed`，`nuiProbe` 过期日 2026-11-30 | **采纳**，已改 §0-4 与 §1，并把「清红」提为第 0 步 |
| 2 | 132 个 DB 用例 skip | 当前 **148 skipped**；132 是历史值 | ✅ 与全量实跑一致（1804 passed / 148 skipped） | **采纳**，全文已改 |
| 3 | 全量 pytest 4–5 分钟 | 实测 **7:25** | 未独立复跑全量（单跑 architecture 3.2s；7:25 与 CC 的 445.63s 相符） | **采纳**，合并队列按 8 分钟算 |
| 4 | BOARD「45 份计划」 | **44 行数据**、26 active | ✅ 我先前把分隔行也数进去了 | **采纳**，已改 44 |
| 5 | 「按平面切的两队可试点」 | 形态同意，但**12/24 前不建议启动** | 同意 CC：容量没增加，试点应放在上线后 | **采纳**，§6.3 已加时间约束 |
| 6 | 「三张登记表」 | 实际 **24 个** `tests/architecture/*.json` | ✅ 目录清点一致 | **采纳**，已改 |

**我反过来核出 CC 的一处数字错**：它把 E2EDev 表标成「GPT-4o」，其中 ChatDev 42.71/58.93 与 MetaGPT 0.00/0.17 实际是 **GPT-4o-mini** 那一行；GPT-4o 行是 44.73/58.09 与 5.39/10.66。结论方向不变（框架不优于裸模型，MetaGPT 最差），但数字必须按行对应（已按正确口径写入 §3.7）。

CC 另外引了两条我未采用的来源：ElysiumQuill 的「三人团队让 agent 管 sprint」实录（人开始盲从 agent 的排期）与 LangChain 的多 agent 选型文——前者有参考价值但属单一叙述，后者是厂商立场，本文不作为承重证据。

**仍未验证**：
- T-City 每个切片的真实 token 成本；本文只给上限框架，不给承诺数字。
- 「两条车道」对 T-City 的净增益；需 1 月用单车道数据评估，不做承诺。
- 116 资源口径（119 manifests / 89 启用）为何与文档不一致，未追溯来源。

## 10. 来源

1. Anthropic, *How we built our multi-agent research system*（2025-06-13）— https://www.anthropic.com/engineering/multi-agent-research-system
2. Cognition, *Don't Build Multi-Agents*（2025-06-12）— https://cognition.com/blog/dont-build-multi-agents
3. Cognition, *Multi-Agents: What's Actually Working*（2026-04-22）— https://cognition.com/blog/multi-agents-working
4. Lynx Tech Blog, *Three Agents Parallel Development 实测：11 处冲突*（2026-12-07）— https://blog.lynxflow.co/en/posts/multi-agent-parallel-development-test-11-conflicts-and-the-integration-trap/
5. Huzair Saputra, *I benchmarked a Scrum workflow for AI coding agents*（2026-11-06/14）— https://dev.to/huzair_saputra/i-benchmarked-a-scrum-workflow-for-ai-coding-agents-heres-what-it-fixed-and-what-it-costs-4aja
6. Huzair Saputra, *I ran 42 more agent sprints on a harder task*（2026-11-12/14）— https://dev.to/huzair_saputra/i-ran-42-more-agent-sprints-on-a-harder-task-heres-what-the-workflow-didnt-fix-33hj
7. Mihai Perdum, *Scrum is dead with AI: my Claude agents sprint disaster*（2026-12-09）— https://dev.to/mihai_leanzero/scrum-is-dead-with-ai-my-claude-agents-sprint-disaster-ahe
8. MetaGPT 论文（arXiv:2308.00352）— https://arxiv.org/html/2308.00352v7
9. E2EDev 基准（arXiv:2510.14509v4）— https://arxiv.org/html/2510.14509v4
