---
id: agents
type: meta
status: active
system: meta
owner: hermes
updated: 2026-12-05
review_by: 2027-04-30
---

# AGENTS.md — T-City 入口索引

> 给新开对话/新 agent 的**唯一入口**。本页只做三件事：去哪读、红线是什么、命令怎么跑。详细内容在分区文件里，本页压在 100 行内。

## 0. 这是什么

**QBCore / FiveM RP 服务器**（T-City Lite）+ 一套 LLM agent 接管栈：116 个资源、MariaDB、OneSync、自研 Svelte 手机（`custom-phone`）、`custom-director` 动作代理（L1–L4 风险分级）。

## 1. 去哪读（按任务选一份，不要全读）

| 我要做的事 | 先读 | 再读 |
|---|---|---|
| **任何改动之前** | `docs/engineering/CONSTITUTION.md`（十条红线） | `docs/engineering/ARCHITECTURE.md`（四平面 + 依赖方向）；**新文件放哪**看 `docs/engineering/TREE.md` §2 |
| 判断该走多重的流程 | 本文件 §3 分级表 | `docs/engineering/templates/` 对应模板 |
| 改 `[custom]` 资源（手机 / 警务 / 剧情 / agent） | `T-CityLite.base/resources/[custom]/AGENTS.md` | `docs/client/PHONE_ARCHITECTURE.md`（手机） |
| 改 `[qb]` 上游框架 | `T-CityLite.base/resources/[qb]/AGENTS.md` | 对应资源自身的 README |
| 写/改测试 | `T-CityLite.base/tests/AGENTS.md` | 现有同类测试就是一个模板 |
| 改手机前端（Svelte/Vite） | `resources/[custom]/custom-phone/web/AGENTS.md` | `docs/client/research/nui-debug-playbook.md` |
| 新增 net event / 表 / 跨资源调用 | `ARCHITECTURE.md §4` | `tests/architecture/*.json` 三份登记表 |
| 想复用 / 合并重复实现 | `docs/engineering/REUSE.md` | `python3 tools/dev/reuse_scan.py --min 3` |
| 交付 / 发版 / **建 issue** | `docs/engineering/templates/delivery.md`、`docs/engineering/ISSUE_STANDARD.md` | `tools/dev/release_check.py`、`tools/dev/issue_lint.py` |
| **要上真机验证**（NUI / 输入 / 实体 / 时序） | `docs/engineering/LIVE_VERIFICATION.md` | `tools/dev/police_live_probe.py` + `tools/dev/fivem_console.py` |
| 找某份文档在哪、什么状态 | `docs/INDEX.md`（自动生成的全量清单） | `docs/README.md`（人工导航） |

## 2. 十条红线（违反 = 打回，全文见 CONSTITUTION）

1. 服务端权威：客户端数据一律复验；NUI 隐藏 ≠ 权限。
2. 钱/物品只走 `Player.Functions.*` / `core_economy:TriggerReward`，不直接 SQL。
3. SQL 参数化 + 列白名单 + `LIMIT`；禁止 `SELECT *`。
4. 新 net event 要么鉴权，要么登记 `diagnostic` 并给投影/限流/预算。
5. 幂等：动作可重试、迁移可重复执行。
6. 表有唯一 owner（`table_owners.json`），跨资源写走 owner。
7. 诊断/遥测永不回包、永不落 PII。
8. 一次改动只动一个平面；跨平面必须声明契约变化。
9. 没有测试的修复不算完成（先红后绿）。
10. 交付三件套：代码 + 文档 + `CHANGELOG.md`；push 前跑 `release_check.py`。

## 3. 流程分级（CC 开发 / Hermes 验收整理，见 `docs/engineering/agent-operating-model.md` 的「L3 落地分工」）

| 级别 | 判据 | 要做什么 |
|---|---|---|
| **L1 微改** | 注释、文案、单行 bug、资源重命名 | 直接改 + 跑相关测试 |
| **L2 常规** | 一个函数/一个回调/一个 app 页面 | 计划写在 commit message；测试必带 |
| **L3 结构** | 跨文件、跨平面、新增资源/事件/表 | 走完整五阶段（R/P/D/V/S），产物入库 |
| **L4 架构** | 鉴权模型、表结构、协议、依赖方向 | 五阶段 + 宪法对照 + 人审 |

模板：`docs/engineering/templates/{research,plan,tasks,verification,delivery}.md`。判不准时按高一级走，并在计划里说明为什么。

## 4. 常用命令（照抄即可）

```bash
# 测试（仓库根，全部离线，不需要服务器/DB）
cd T-CityLite.base && /usr/bin/python3 -m pytest tests/unit tests/architecture -q
cd T-CityLite.base/resources/[custom]/custom-phone/web && node tests/nui/run.mjs
npx svelte-check --tsconfig ./tsconfig.app.json     # 前端类型
npm run build                                      # 改 web/src 后必做，产物进 ../../html
luac5.4 -p <file.lua>                              # Lua 语法（qb-core 用 CfxLua `+=`，luac 解析不了）
lua5.4 T-CityLite.base/tests/agent/lua/runner.lua  # Lua golden（13 suites / 253 checks）
# ↑ PowerShell 里必须带 .exe（裸名会弹「打开方式」并卡住命令，见 §5 环境事实）

# 服务器：一键起（Docker 引擎 → MariaDB → 等 3307 → FXServer → 自检）
.\start.cmd            # Windows 日常只用这条；-Status / -Restart / -Stop
# 下面是手工等价的旧路径（screen 会话 tcity；无 RCON，控制台走 tcity-cmd 注入）
screen -dmS tcity bash -c 'cd <repo> && ./start.sh > /tmp/tcity_console.log 2>&1'
tcity-cmd -w 8 "restart custom-phone"   # tcity-cmd --page 看当前页；tail -40 /tmp/tcity_console.log 看日志

# 真机（起栈顺序：Docker → FXServer → 客户端）
docker start tcity-mariadb
python3 tools/dev/police_live_probe.py --audit 5               # phone 状态 + 资源数 + 审计尾巴
python3 tools/dev/fivem_console.py "restart custom-police"     # 控制台命令（MCP→RCON）
python3 tools/dev/fivem_console.py --key Down                  # 真机按键（唯一能进游戏的路径）
python3 tools/dev/fivem_console.py "adc 1 phoneui police_mdt"  # devcmd 直达 App（需 setr phone_ui_nav 1）
python3 tools/dev/release_check.py                             # 交付前
```

## 5. 环境事实（会变，但 agent 必须知道）

- 运行中的服务器 = **本仓库的 `T-CityLite.base`**，`start-tcity.ps1` 拉起，端口 **`30130`/tcp+udp**
  （`server.cfg` 的 `endpoint_add_tcp/udp`；**不是 30120** —— 宿主的 30120 被 VMware NAT 的端口转发规则
  `30120 = 172.20.101.94:30120` 长期占用（这很可能就是本服当年改用 30130 的直接原因，未取证）。改端口前先 `Get-NetTCPConnection -LocalPort 30120` 看占用）。
- 控制台**没有 RCON**：走 `screen` 注入（`tcity-cmd`）。控制台是裸 stdin，无行编辑；发送残留会和新命令拼成 `randomitemsrestart x`，工具会先发 80 个 DEL 清行。
- `server.cfg`、`alpine/`、`cache/`、`txData/` 均 gitignored；`server.cfg` 含 DB 密码、license、token，**永不提交**。凭据只放在 `~/.hermes/.tcity.env`（600）。
- 玩家重连后 server id 会变，按 id 操作前先查 `http://127.0.0.1:30130/players.json`。
- 改 `fxmanifest` **新增**脚本文件时必须 `refresh`（不是 `restart`），否则清单不重读。
- **POSIX 工具名在 PowerShell 里要带 `.exe`**：`luac5.4` / `lua5.4` 的扩展名被 Windows 读成 `.4`，该扩展名无关联程序，PowerShell 会把文件当“文档”交给 ShellExecute → 弹「选择一个应用以打开此 .4 文件」并**阻塞命令**（每个改过的 Lua 文件弹一次，看起来像“改一个文件弹一个框”）。bash/MSYS 与 Python `subprocess` 用裸名正常；`cmd` 则根本解析不到裸名。想根治可在 `PATHEXT` 追加 `.4`，但改机器环境前先确认；加 `lua5.4.cmd` 包装**无效**（`where` 顺序：字面文件 → `.cmd` → `.exe`）。

## 6. 工作树与分支

- **本克隆根即唯一工作树 + 运行树**（FXServer 的 cwd 是它的 `T-CityLite.base`），永远从 `origin/master` 切分支。路径只写"仓库根"、不写盘符：换机器只改 `docs/engineering/WORKTREE.md` §0 的环境表。
- 新克隆不能直接起服：oxmysql 的 node_modules 是 gitignored，缺了每个资源都会报 `No such export query`，复制一份即可。
- 禁止在 master 上直接改；切分支/合并前先停服；**绝不在工作树里 `git clean -fdx`**（`server.cfg`、`alpine/`、`cache/`、`txData/` 都在 ignore 里）。
- 完整流程与历史见 `docs/engineering/WORKTREE.md`；2026-11-01 那批 39 项本地改动已提取入库，原始快照打成 tag `archive/salvage-20261101`（分支已删）。

## 7. 不要做

- 不要 `git add -A`（先 `git status`）；不要提交 `server.cfg` / token / `alpine/` / `cache/` / `txData/`。
- 不要在 `[qb]` 里做无关重排（会吞掉上游 diff，后续无法合并）。
- 不要把"应该做"写成"已经做"：文档里的状态要以代码和测试为准。
- 凭据只从 gitignored 的 server.cfg / 环境变量读：脚本里**不许**有默认口令（`${X:-口令}` 这种形状 2026-11 真泄过），命令行也不许内联。
- 不要为了过闸门而改闸门：先判断是代码错还是规则错，改规则要写明理由与到期日。

**反引号里的路径必须能解析**：凡是写成 `xxx/yyy.ext` 的反引号 token，断链闸门都会当路径解析；写不出来（SQL 列名、资源内相对路径、manifest 的 `@resource/...` 写法）就不要用反引号，改成叙述。
