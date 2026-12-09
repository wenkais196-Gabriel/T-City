---
id: ux-semantics-01-research
type: research
status: draft
system: ux
owner: gemini
updated: 2026-12-09
review_by: 2027-02-28
stage: R
---

# 调研（阶段 R）：custom-phone 语义与风格一致性

> 父 epic：[#632](https://github.com/wenkais196-Gabriel/T-City/issues/632)（`feat(ux): 内容与语义合理化 epic`）。
> R 阶段出口条件：影响面清楚 + 数字可复现 + 至少排除过一条假设。
> 本文件由 Anti（`gemini-4-neon-xhigh`、`--mode plan` 只读）产出答卷，由 gemini 复核、转抄，并按父 agent 口径修正分类；**未改动任何业务代码**。

## 0. 方法与复现

| 项 | 值 |
|---|---|
| 范围 | 仅 `custom-phone`（`client/`、`server/`、`web/src/`）；`html/` 为构建产物未读；其它资源未越界（两处仍标 `[未验证]`） |
| 执行 | `agy` **1.5.27** / `gemini-4-neon-xhigh` / `--mode plan`；**78 次工具调用、0 工具错误、520.8 s**；读 71 个文件 |
| 副作用 | phone 资源 `git status --short` **为空**；仓库内零写操作 |
| 规模 | 表A 触点 **29** 行 / 表B 不一致 **24** 行 |

复现命令（在 `T-CityLite.base/resources/[custom]/custom-phone/web/src` 下执行）：

```bash
grep -rE "font-size: *([0-9]|1[01])(\.[0-9]+)?px" --include=*.svelte --include=*.css . | wc -l      # 119
grep -rE "https?://" --include=*.svelte --include=*.css . | wc -l                                  # 2 命中 / 1 真实外链
grep -rc "backdrop-filter" --include=*.svelte --include=*.css . | awk -F: '{s+=$2} END {print s+0}' # 1 命中 = 注释
```

**口径修正（父 agent 复核后定，后续引用一律按此）**

| 指标 | 原始测得 | 应答口径 | 理由 |
|---|---|---|---|
| `backdrop-filter` | 1 命中 | **实际使用 0** | 唯一命中是 `T-CityLite.base/resources/[custom]/custom-phone/web/src/app.css:92` 的注释（「不用 backdrop-filter」）；把注释数进指标会让下一个人去删注释 |
| 外链 URL | 2 命中 | **真实外部请求 1 处** | 只有 `T-CityLite.base/resources/[custom]/custom-phone/web/src/app.css:1` 的 Google Fonts；`T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/leader/SheriffApp.svelte:202` 是 SVG `xmlns`，`T-CityLite.base/resources/[custom]/custom-phone/web/src/utils/nui.ts` 是 `https://` + 资源名的 NUI scheme（模板不算） |
| `font-size` < 12px | 119 | **119（一致）** | 双方独立复现，逐条可数 |

## 0.1 三个「玩家会卡住」的场景（R 出口硬条件）

> 本节由 gemini 复核后补写。每条：触发条件 → 玩家看到什么 → 为什么算卡住。

| # | 场景 | 玩家看到什么 | 为什么算卡住 |
|---|---|---|---|
| S1 | **帮派首领拿不到领袖入口**：`rank_tier` 为 `boss` 的首领打开手机。`T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:455` 只认 `=== 'leader'`，而服务端 `T-CityLite.base/resources/[custom]/custom-phone/server/core/identity.lua` 的 `PhoneIdentity.IsLeader` 明确接受 `'leader' or 'boss'` | 首页**没有** Syndicate / Underworld Command 图标，而同一角色在服务端被当作领袖 | 入口**永久消失且零提示**：既没有文案解释，也没有绕过路径；玩家会判定「当了首领也没用」而不是报 bug |
| S2 | **AI 拖车永远报余额不足**：在热线里点人工拖车。`T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Hotlines.svelte:153` 调 `bankWithdraw`，而 `T-CityLite.base/resources/[custom]/custom-phone/client/main.lua:707` 已把该回调注册成恒 `success=false`（手机禁提现） | `Transaction failed. Insufficient funds...` | 车拖不走、钱没扣、错误**指向错误的对象**（让玩家以为账户没钱）；无论余额多少都失败，玩家会反复充钱反复重试 |
| S3 | **键盘/手柄玩家看不到焦点**：任意方向键或手柄导航。`T-CityLite.base/resources/[custom]/custom-phone/web/src/app.css:186` 写 `outline: 2px solid var(--phone-accent, …)`，而 `--phone-accent` 是 HSL 三元组（全仓 29 处正确写法是 `hsl(var(--phone-accent))`，只有这 1 处裸用） | 焦点位置**没有任何视觉标识**：该声明在 computed-value 阶段整条作废，且 fallback 因变量已定义不会生效 | 手柄玩家只能盲按、键盘玩家同样；属于「按键有反应但看不见」，比无反应更难自查 |

## 1. 信息架构（首页可见 App 与双套入口）

| id | 首页显示名 | App 内标题 | 注册来源 | 证据 path:line |
|---|---|---|---|---|
| `phonecall` | Phone | 📞 Phone | `App.svelte` 硬编码（含 Dock 重复） | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:500-503、:580-582 |
| `contacts` | Contacts | 👤 Contacts | `App.svelte` 硬编码 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:505-508 |
| `messages` | Messages | 💬 Messages | `App.svelte` 硬编码（含 Dock 重复） | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:510-516、:583-588 |
| `banking` | Banking | 🏦 Maze Bank Mobile | `App.svelte` 硬编码（含 Dock 重复） | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:518-521、:589-591 |
| `garage` | Garage | 🚗 Smart Garage | `App.svelte` 硬编码 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:523-526 |
| `hotlines` | Hotlines | 📞 Service Hotlines | `App.svelte` 硬编码 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:528-531 |
| `notifications` | Notifs | 📢 Notifications | `App.svelte` 硬编码 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:533-539 |
| `jobboard` | Job Board | 📋 Job Board | `App.svelte` 硬编码（含 Dock 重复） | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:541-544、:592-594 |
| `faction` | Radio | 动态频道名（英文） | `App.svelte` 硬编码 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:546-549 |
| `cityfeed` | CityFeed | 🐦 CityFeed | `App.svelte` 硬编码 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:551-554 |
| `settings` | Settings | ⚙️ Settings | `App.svelte` 硬编码 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:556-559 |
| `leader_mayor` | Executive | 🏛️ Executive Terminal | `App.svelte` 条件硬编码（`mayor`+`leader`） | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:447、:570-575 |
| `leader_sheriff` | Command | 👮 Tactical Command | `App.svelte` 条件硬编码（`police`+`leader`） | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:448、:570-575 |
| `leader_gangboss` | Syndicate | 👁️ Underworld Command | `App.svelte` 条件硬编码（`gang`+`leader`） | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:449、:570-575 |
| `dyn:police_mdt` | MDT | 🛡️ Police MDT | `appRegistry` + `T-CityLite.base/resources/[custom]/custom-phone/server/apps/police_mdt.lua` | T-CityLite.base/resources/[custom]/custom-phone/web/src/core/appRegistry.ts:42-51、T-CityLite.base/resources/[custom]/custom-phone/server/apps/police_mdt.lua:70-74 |
| `dyn:quests` | 任务 | 📜 任务 | `appRegistry` + `T-CityLite.base/resources/[custom]/custom-phone/server/apps/quests.lua` | T-CityLite.base/resources/[custom]/custom-phone/web/src/core/appRegistry.ts:55-64、T-CityLite.base/resources/[custom]/custom-phone/server/apps/quests.lua:52-56 |
| `dyn:industry` | 产业 | `{orgLabel ?? '产业'}` | `appRegistry` + `T-CityLite.base/resources/[custom]/custom-phone/server/apps/industry.lua` | T-CityLite.base/resources/[custom]/custom-phone/web/src/core/appRegistry.ts:68-77、T-CityLite.base/resources/[custom]/custom-phone/server/apps/industry.lua:152-162 |

**双入口 / 两套 id 重叠**：
- **任务与职业档案双入口**：`jobboard` 与 `dyn:quests` 并存，且完整复制了「职业档案 + 货运合同」卡片（T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/JobBoard.svelte:143-205 vs T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Quests.svelte:522-559）；出租车叫车亦寄居 `Quests`（Quests.svelte:561-596）。
- **警务与帮派双入口**：警长同时有 `leader_sheriff` 与 `dyn:police_mdt`；帮派首领有 `leader_gangboss` 与 `dyn:industry`，且 `App.svelte:455` / `T-CityLite.base/resources/[custom]/custom-phone/client/main.lua:1021` 只认 `rank_tier === 'leader'`，与服务端帮派首领 `'boss'`（T-CityLite.base/resources/[custom]/custom-phone/server/core/identity.lua:66）错配。
- **911 同屏双入口 & Dock 重复**：`Hotlines` 内真报警表单（:189-205）与假 911 拨号卡片（:7,209-224）并列；Dock 4 图标与网格重复且 `aria-label` 不同；动态 id 存在裸名与 `dyn:` 两套写法（App.svelte:192-195、Notifications.svelte:23-24）。

---

## 2. 术语一致性

| 概念 | 各处叫法（path:line） | 建议统一词 |
|---|---|---|
| 身份 / 编号 | `CITIZEN ID`（Banking.svelte:186）、`Citizen ID`（PhoneCall.svelte:156）、`citizenid`（PoliceMDT.svelte:1124）、`身份`（PoliceMDT.svelte:1482、T-CityLite.base/resources/[custom]/custom-phone/server/apps/industry.lua:121）、`职业档案`（Quests.svelte:522） | 编号统一 **公民编号**；职业归属统一 **职业身份**；组织内角色统一 **岗位角色** |
| 资质 / 执照 / 许可 / 认证 | `license`（Garage.svelte:97）、`Licenses`（Hotlines.svelte:142,256）、`Gov Certificates`（T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:1000）、`certs`（T-CityLite.base/resources/[custom]/custom-phone/server/core/identity.lua:56）、`专业认证`（JobBoard.svelte:149） | 政府证件统一 **证照**（细项称驾照/持枪许可）；职业背书统一 **专业认证**；准入统称 **资质要求** |
| 声望 / 档位 | `声望` 与 `rep` 同卡混用（JobBoard.svelte:155,175、Quests.svelte:531,552,666）；`档位` vs `职级`（Industry.svelte:335、PoliceMDT.svelte:1479） | 统一 **声望**（禁裸 `rep`）；熟练度称 **职业档位**，单位等级称 **职级** |
| 产业 / 设施 | `产业`（appRegistry.ts:72）、同句混用 `设施` 与 `建厂`（Industry.svelte:383）、`工位`（Industry.svelte:387） | 模块 **产业**；生产建筑统一 **产业设施**；人力槽统一 **工位** |
| 组织 / 派系 | `组织`（Industry.svelte:334）、`Faction Channel` / `Radio`（App.svelte:546,548）、`Syndicate`（App.svelte:449）、`Boss`（Industry.svelte:316,403） | 实体统一 **组织**；频道统一 **组织频道**；`Boss` 统一 **负责人** |
| 任务 / 工单 / 工程 | `Job Board` / `Project` / `Public Works`（JobBoard.svelte:132,208,232、MayorApp.svelte:72,96）、`任务`（Quests.svelte:513）、`合同`（Quests.svelte:544）、`警情` / `这张单`（PoliceMDT.svelte:292,1058） | 玩法条目 **任务**；市政派发 **市政工程**；货运单 **货运合同**；警务 **警情** |
| 押金 / 费用 | `押金退还` / `租金` / `保险费` vs `货损保险`（Quests.svelte:235-241,642）、`取回费用`（Garage.svelte:130）、`Fee`（Hotlines.svelte:124） | 可退保证金 **押金**；不可退项按事由称 **租金 / 货损保险费 / 扣押取回费 / 拖车费** |
| 结算 / 净额 | `已结算` / `任务账单` / `本班账单` / `本班净额`（Quests.svelte:279,503,601,680）、`预计入账` / `税后到账`（Industry.svelte:371,433）、`Payout`（MayorApp.svelte:91） | 凭证统一 **结算单**；扣税费后统一 **净额**；明确去向 **入账（金库）/ 到账（银行）** |
| 在勤 / 在岗 | `10-8 在勤` / `请先上班` / `10-7 下班`（PoliceMDT.svelte:269,278）、`司机在班`（Quests.svelte:566）、`Agent(s) Active`（Hotlines.svelte:217） | 统一 **在岗 / 离岗**（警务附码 `10-8 在岗` / `10-7 离岗`） |

---

## 3. 各 App 文案缺口与英文残留

| App | ①空态 | ②加载态 | ③失败/无权限态 | 英文残留（标题/按钮/`aria-label`/单位） |
|---|---|---|---|---|
| Shell/Home | — | — | — | 11 静态+3 领袖图标名、Dock `aria-label`、写死 `72°F`/`Sunny`（App.svelte:493-594）；DeviceShell.svelte:47,92 |
| Contacts | 有（英） | 主列表**缺**；AirDrop 有 | 删除/扫描**静默**；分享用 `alert`（Contacts.svelte:57,82,103） | 全页英文 + 混拼 `Failed to transmit名片`（:103） |
| Messages | 有（中英混） | 主列表**缺**；翻页有 | 发送/翻页/标已读**全静默**且丢草稿（Messages.svelte:120-134） | 标题/空态/输入框/`aria-label="Back"/"Send message"` 全英（:168-254） |
| Banking | 罚单/扫码有 | 余额与转账提交**缺** | 扫码**静默**（:101-103）；转账/罚单有 | 标题/卡面/转账全英；罚单 `UNPAID` 与括号双语；`8 meter`（:172-310） |
| Notifications | 有（英） | **缺** | 标已读/清空/删除**全静默**（:6-19） | 标题/`Read All`/`Clear`/`SYSTEM`/`aria-label` 全英（:40-65） |
| JobBoard | 有（英） | 主列表**缺**；接单有 | 有（服务端回英文） | 标题/列表/状态 `OPEN`/按钮全英，仅职业卡中文+`rep`（:132-241） |
| FactionChannel | 有（英） | **缺** | 发送**静默**且丢输入（:13-23） | 全页纯英文含 `aria-label="Broadcast"`（:50-87） |
| CityFeed | 有（英） | 首屏拉取**缺**；发帖有 | 拉取/发帖/点赞**全静默**且丢稿（:17-53） | 标题/占位/按钮/`aria-label="Like Post"` 全英（:66-104） |
| Settings | 不适用 | 不适用 | 有局限说明（英） | 全页纯英文含 `aria-label`（:15-98） |
| PhoneCall | 通话记录有 | 通话记录**缺**；拨号有 | 拨号失败 2s 自动清；历史拉取**静默**（stores/call.ts:122-133） | 全页纯英文含按钮与 `aria-label`（:74-197） |
| Garage | 有（英） | 有（英） | 列表有中文+重试；标点**吞异常**（:18-20,44） | 标题/状态 `Stored/Impounded`/字段全英，扣押与标点中文（:79-167） |
| Hotlines | 不适用 | 坐席拉取**缺**（先显 0） | 911 有中文；坐席**静默**；拖车误报余额不足（:72,153-157） | 标题/目录/IVR 全英，仅 911 表单中文（:7-12,183-266） |
| DynamicApp | 有 | 有 | 有，但裸印英文错误码（:24,35） | 错误码 `query_failed`/`unknown` 及数据键裸露 |
| Industry | 有 | 有 | 有，但漏 6 个提现码裸露英文（:88-118,283） | `Boss`、`L{level}`、未映射提现错误码 |
| Quests | 有 | 有 | `active/taxi/trucker`**静默**；`error`/`feedback` 裸露英文（:358,412,448） | `rep`、`m`、`misc`/`active`、错误码 `receipt_unavailable` |
| PoliceMDT | 6 个子列表**缺** | 子页首载与多动作**缺** | 5 个读查询**静默**；8 个 fallback 码未进表（:395,713-869） | `Police MDT`、`Sergeant+`/`Lieutenant+`、`BOLO`、`citizenid`、`clamp`、`s`、裸英文字段/状态 |
| Leader×3 | 无历史区 | 提交按钮有 | 有（英文） | 3 个文件 100% 纯英文（MayorApp:61、SheriffApp:57、GangBossApp:58） |

---

## 4. 通道语义

- **状态型/连续量错放通知式 UI（应改常驻字段）**：
  - 巡逻目标与工程发布广播写进持久化托盘 `PhoneNotify`（T-CityLite.base/resources/[custom]/custom-phone/server/faction.lua:98-101、T-CityLite.base/resources/[custom]/custom-phone/server/jobboard.lua:139-144）；热线实时呼入也持久化进托盘（T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:968-971）。
  - MDT 把**证据保管链**、**盘查酒精/药检数值**、**已派支援单号**挤进顶部单行瞬时 `notice`（PoliceMDT.svelte:579,753-756,886-888），会被下次操作冲掉。
  - 任务 GPS 导航寄居 SMS 聊天气泡，靠 `QBCore.Functions.Notify` 播报状态（Messages.svelte:232-243、T-CityLite.base/resources/[custom]/custom-phone/client/main.lua:961,979,995）；911 报案单号仅瞬时显示且用错误红 `#fca5a5`（Hotlines.svelte:40,514）。
- **门槛/冷却/已用尽错写成错误提示（应前置置灰+常驻说明）**：
  - 银行转账冷却、单笔/日限额与次数用尽提交后弹红错 `.err-banner`（T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua:14-25,126-130、Banking.svelte:74,263）。
  - JobBoard 不显示已下发的 `target_tags`，点击后才报红错（T-CityLite.base/resources/[custom]/custom-phone/server/jobboard.lua:46-54、JobBoard.svelte:115,140）；Quests 把接单冷却拼成 `接取失败：...`（T-CityLite.base/resources/[custom]/custom-phone/server/apps/quests.lua:123-124、Quests.svelte:412），类型字段 `remaining_minutes` 未渲染（:123）。
  - MDT 对低职级开放 `Sergeant+` 表单点后报红错、支援上限 `2/2` 不展示计数点后报红错（PoliceMDT.svelte:282-284,1006,1383-1448）；Hotlines 911 限流报红字（:44,514）；Hotlines AI 拖车调已禁用接口 `bankWithdraw` 却误报余额不足（:153-157、T-CityLite.base/resources/[custom]/custom-phone/client/main.lua:707-709）。

---

## 5. 视觉一致性

**绕过 `:root` 写死问题 TOP 5**：
1. **底色/文字/边框硬编码（18/18 App）**：13 个老 App 写死 `#09090b`/`#1f1f23`，4 个新 App 不写底色却写死浅字 `#e8edf5`（PoliceMDT.svelte:1503、Quests.svelte:792、Industry.svelte:499、DynamicApp.svelte:82），切 `theme-light`（`#eef1f6`）时浅字叠浅底不可读；`:root` 9 个基础 HSL token（app.css:5-16）几乎零引用。
2. **主强调色紫/蓝分裂（100% 主按钮）**：老 App 用紫色 `--phone-accent` / 写死 `rgba(138,43,226,...)`，新 App 全写死蓝色 `#2563eb`（MDT 内又混用 `#7c3aed`/`#16a34a`）；且 app.css:186 漏写 `hsl()` 致焦点环无效，CityFeed.svelte:210 引用不存在的 `--accent`。
3. **状态色写死（15+ 文件，60+ 处）**：红/绿/黄散落 10+ 色值（`#ef4444`/`#dc2626`/`#fca5a5`、`#22c55e`/`#16a34a`/`#86efac` 等），`--system-*` 4 个 token 零使用。
4. **圆角无 token（20+ 文件，100+ 处）**：卡片混用 `10/12/14/16/20px`，按钮/输入框混用 `6/7/8/9/10/12/14/20/30px`。
5. **字号与顶栏分裂（21 文件）**：字号 `8px–18px` 含 16 个零碎档位；顶栏老 App `55px+18px`，Leader `14.5px`，新 App 无 `55px` 顶栏且 `h2` 为 `16px`；外链 Google Fonts 位于 app.css:1。

**`font-size < 12px` 全量 119 处分类统计**（实测 21 个 `.svelte`/`.css` 文件合计恰好 119 处）：

| 归类 | 细分项 | 数量 | 典型证据 path:line | 处理口径 |
|---|---|---:|---|---|
| 合理小字标签（47 处） | 状态徽章/角标/Chip/车牌 | 18 | JobBoard.svelte:435(8px)、Notifications.svelte:150(8.5px)、Quests.svelte:828(10px) | 保留 10–11px，7 处 `<10px` 抬至 ≥10px |
| 合理小字标签（47 处） | 时间戳/计数/状态栏/桌面名/微铭文（含 dev 1 处） | 17 | App.svelte:822(11px)、Banking.svelte:409(8px)、Messages.svelte:496(9.5px) | 保留 10–11.5px，4 处 `<10px` 抬至 ≥10px |
| 合理小字标签（47 处） | 分区眉标/表单大写眉标/统计下标 | 12 | Banking.svelte:639(11px)、PoliceMDT.svelte:1527(10px) | 保留 10.5–11.5px |
| 应统一抬至 ≥12px（72 处） | 可点击按钮 / Tab | 20 | PoliceMDT.svelte:1519,1522,1566-1568、Banking.svelte:574、DeviceShell.svelte:248 | 统一抬至 ≥12px |
| 应统一抬至 ≥12px（72 处） | 表单输入 / 下拉框 / 勾选说明 | 5 | PoliceMDT.svelte:1562,1572,1580,1583、Quests.svelte:835 | 统一抬至 ≥12px |
| 应统一抬至 ≥12px（72 处） | 错误 / 警示 / 操作反馈条 | 9 | PoliceMDT.svelte:1589-1590、Industry.svelte:511,525、Hotlines.svelte:514 | 统一抬至 ≥12px |
| 应统一抬至 ≥12px（72 处） | 正文描述 / 数据行 / 副标题与提示段落 | 38 | Quests.svelte:829,853,869、JobBoard.svelte:355,375、Settings.svelte:137,198、Garage.svelte:314 | 统一抬至 ≥12px |

---

## 6. 缺失能力：「身份 / 市政厅」App 字段映射与缺数据

| 所需字段与状态 | 当前 `server/` 可获取源（export / DTO） | 证据 path:line |
|---|---|---|
| 公民编号、姓名、主/副手机号 | `phone:server:getPhoneData` (`playerData.{citizenid,name,phone,phoneNumbers}`) | T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:176-245 |
| 现金 / 银行余额 | `phone:server:getPhoneData` (`playerData.money`) | T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:183,216 |
| 职业身份、组织、职级、专业认证与声望档位 | `PhoneIdentity.Resolve` → `exports'custom-career':GetPlayerIdentity`（含 `job_name/job_label/org_id/rank_tier/certs/professional_profile`） | T-CityLite.base/resources/[custom]/custom-phone/server/core/identity.lua:34-77、T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:191,217 |
| 货运副业档位与分档合同解锁状态 | `exports'custom-quest':GetTruckerTier`（已挂 `career.trucker_tier` 与 `quests:trucker`） | T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:199-208、T-CityLite.base/resources/[custom]/custom-phone/server/apps/quests.lua:70-74 |
| 持有证照（仅原始键名） | `phone:server:queryAutomatedIvr` (`licenses`) 读 `Player.PlayerData.metadata'licences'`，但仅拼英文串未结构化 | T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:993-1002 |
| 个人待缴/已缴罚单 | `phone:server:getMyCitations` / `payCitation` → `exports'custom-police':GetMyCitations/PayCitation` | T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:1630-1653 |
| 工资倍率（经济参数） | `phone:server:queryAutomatedIvr` (`economy`) 读 `GetConvar('economy_wage_multiplier','1.0')` | T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:987-992 |
| 名下车辆概览（含扣押态） | `phone:server:getOwnedVehicles`（查 `player_vehicles`） | T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:860-915 |
| 所属产业组织概览 | `industry:snapshot` → `exports'custom-industry':GetIndustrySnapshot` | T-CityLite.base/resources/[custom]/custom-phone/server/apps/industry.lua:64-70,164-174 |

**缺数据（`custom-phone/server/` 当前无 DTO/export 可拿）**：
1. 公民证件基础项：出生日期、性别、国籍、银行账号（IBAN）——`getPhoneData` 未投影 `charinfo` 其余字段（T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:212-218）。
2. 结构化证照清单及市政厅办理接口：证照中文名、状态/到期日、申请/补办身份证与驾照、市政厅求职/切换职业与在岗切换（`onduty` 仅警察 MDT `me` 读取，T-CityLite.base/resources/[custom]/custom-phone/server/apps/police_mdt.lua:88）。
3. 公民本人司法状态只读投影：在逃通缉、搜查令、开庭/案底、服刑状态（当前 `LookupCitizen` 锁在 `police_mdt`，T-CityLite.base/resources/[custom]/custom-phone/server/apps/police_mdt.lua:74,123-131）。
4. 实时市政经济参数：真实税率、市政预算、薪资表（IVR 利率为硬编码，Hotlines.svelte:128、T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:991）；且 `phoneDataCache` 命中 30s 内不刷新 `career`（T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:181-185）。

---

## 表 A：触点表

| App | 触点 | 通道 | 文案现状（≤20 字） | 问题类型 | path:line |
|---|---|---|---|---|---|
| Home | 天气日期挂件 | 常驻 | `Sunday · 72°F Sunny` | 英文残留/假数据 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:488-495 |
| Home | 桌面+Dock 图标 | 常驻 | `Banking` / `任务` 混排 | 双套注册/中英分裂 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:500-594 |
| DeviceShell | 底部手势/侧键 | 常驻 | `Go to Home Screen` | 中英混杂 `aria` | T-CityLite.base/resources/[custom]/custom-phone/web/src/components/DeviceShell.svelte:47,59,92 |
| Contacts | AirDrop 分享结果 | toast | `Failed to transmit名片` | 原生 alert/中英混拼 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Contacts.svelte:97-103 |
| Contacts | 删除联系人失败 | error | （无反馈，静默） | 缺失败文案 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Contacts.svelte:51-60 |
| Messages | 发送短信失败 | error | （静默且清空草稿） | 缺失败文案/丢草稿 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Messages.svelte:117-135 |
| Messages | 任务导航气泡 | phone | `📍 设置导航: 目的地` | 状态寄居短信/弹红错 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Messages.svelte:232-243 |
| Banking | 转账限额/冷却 | error | `Daily transfer limit` | 门槛冷却写成错误 | T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua:14-25 |
| Banking | 我的罚单列表 | 常驻 | `我的罚单 / UNPAID` | 中英拼接/越界寄居 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Banking.svelte:205,235 |
| Banking | 汇款入账通知 | phone | `🏦 Wire Inbound` | 英文/无账单常驻 | T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua:153-159 |
| Notifications | 通知卡片跳转 | phone | `SYSTEM` / `Read All` | 英文/非 banking 硬拼 dyn | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Notifications.svelte:22-25,60 |
| JobBoard | 职业档案+合同卡 | 常驻 | `声望 / 还差 X rep` | 重复组件/术语混用 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/JobBoard.svelte:143-205 |
| JobBoard | 抢单职业不符 | error | `Unauthorized: ...` | 门槛未前置/报红错 | T-CityLite.base/resources/[custom]/custom-phone/server/jobboard.lua:46-54 |
| JobBoard | 新工程发布广播 | phone | `📋 New Urban Project` | 列表态塞持久化通知 | T-CityLite.base/resources/[custom]/custom-phone/server/jobboard.lua:139-144 |
| FactionChannel | 发送广播失败 | error | （静默且清空输入） | 缺失败文案/纯英文 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/FactionChannel.svelte:10-24 |
| CityFeed | 首屏加载与发帖 | feed | `No feeds yet.` | 缺加载态/失败静默 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityFeed.svelte:11-38,87 |
| Settings | 音量与主题说明 | 常驻 | `does not change...` | 纯英文/浅色致错 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Settings.svelte:69-72,96-98 |
| PhoneCall | 拨号失败提示 | phone | `Call failed`（2s 消） | 纯英文/无持续反馈 | T-CityLite.base/resources/[custom]/custom-phone/web/src/stores/call.ts:122-133 |
| Garage | 车辆状态与地图 | 常驻 | `Status: Impounded` | 中英混杂/标点吞错 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Garage.svelte:18-20,120-136 |
| Hotlines | 911 报警反馈 | error | `调度中心已接单 #id` | 成功用红字/限流报红 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Hotlines.svelte:40,44,514 |
| Hotlines | IVR 召唤拖车 | error | `Insufficient funds` | 调禁用接口误报余额 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Hotlines.svelte:151-158 |
| Hotlines | 热线呼入通知 | phone | `📞 Inbound Hot Call` | 实时呼入写持久化 | T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:968-971 |
| DynamicApp | 兜底列表与警报 | error | `query_failed` | 错误码与字段名裸露 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/DynamicApp.svelte:24,35,65 |
| Industry | 提现/卖出受阻 | error | `提现失败：weekly_...` | 缺 6 码映射/配额报红 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Industry.svelte:283,443 |
| Quests | 接单冷却反馈 | error | `接取失败：cooldown...` | 冷却写成错误/英文 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Quests.svelte:411-412 |
| Quests | 出租车状态卡 | 常驻 | `司机在班 / 等待派单` | 非任务功能寄居 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Quests.svelte:562-596 |
| PoliceMDT | 证据保管链/盘查 | toast | `#ex 保管链：...` | 连续状态挤进单行条 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/PoliceMDT.svelte:753-756,886-888 |
| PoliceMDT | 支援上限与职级 | error | `同时最多 2 个单位` | 上限/职级未前置置灰 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/PoliceMDT.svelte:282-284,1006,1383 |
| SheriffApp | 巡逻指令下发 | phone | `🚨 Tactical Waypoint` | 持续执勤塞进托盘 | T-CityLite.base/resources/[custom]/custom-phone/server/faction.lua:98-101 |

---

## 表 B：不一致清单

| 类别 | 条目 | 证据 path:line | 建议口径 |
|---|---|---|---|
| 术语 | 公民唯一编号混用 `CITIZEN ID` / `citizenid` / `身份` | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Banking.svelte:186、PoliceMDT.svelte:1124,1482 | 全端统一 **「公民编号」**，禁止裸露数据库列名 |
| 术语 | 证照与资质混用 `license`/`Licenses`/`Gov Certificates`/`专业认证` | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Hotlines.svelte:142,256、T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:1000、Quests.svelte:528 | 证件统称 **「证照」**，职业背书称 **「专业认证」** |
| 术语 | 同一卡片内 `声望` 与 `rep` 混写 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/JobBoard.svelte:155,175、Quests.svelte:531,552,666 | 统一中文 **「声望」**，移除英文单位 `rep` |
| 术语 | 组织实体混称 `组织`/`Faction`/`Radio`/`Syndicate`，角色混用 `Boss` | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Industry.svelte:316,334、App.svelte:449,546-548 | 实体统一 **「组织」**，频道统一 **「组织频道」**，`Boss` 统一 **「负责人」** |
| 术语 | 工作项混称 `Project`/`Public Works`/`任务`/`合同`/`这张单` | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/JobBoard.svelte:208,232、Quests.svelte:513,544、PoliceMDT.svelte:292 | 按域定名：**任务 / 市政工程 / 货运合同 / 警情** |
| 术语 | 在岗状态混称 `在勤`/`上班`/`在班`/`Agent Active` | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/PoliceMDT.svelte:269,278、Quests.svelte:566、Hotlines.svelte:217 | 全服统一 **「在岗 / 离岗」** |
| 术语 | 产业同句混用 `设施` 与 `建厂`，账单混用 `保险费`/`货损保险` | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Industry.svelte:383、Quests.svelte:241,642 | 统一 **「产业设施」**、**「货损保险费」** |
| 文案 | 首页与 14 个老/领袖 App 大量英文残留，与 3 个动态 App 中文割裂 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:447-594、appRegistry.ts:46-72 | 制定全端中文为主的 UI 文案基线并清扫 `aria-label` |
| 文案 | 首页挂件写死 `72°F / Sunny`，忽略 Lua 推送的中文天气 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:493-494、T-CityLite.base/resources/[custom]/custom-phone/client/main.lua:312-359 | 消费服务端/Lua 实时天气与中文日期，移除假华氏度 |
| 文案 | 多处错误码/枚举/数据库键裸露（MDT 8 码、Industry 6 提现码、Quests/DynamicApp） | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Industry.svelte:88-118,283、PoliceMDT.svelte:395,1129 | 统一集中错误码与枚举中文映射表，禁止裸露 snake_case |
| 文案 | Messages/CityFeed/Faction 发送失败静默且丢输入；Contacts 删除静默 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Messages.svelte:120-134、CityFeed.svelte:26-35、FactionChannel.svelte:13-23 | 确认成功再清草稿；全量补齐空态、加载态、失败重试态 |
| 文案 | MDT 6 个子列表缺空态，CityFeed/Notifications/Hotlines 坐席缺加载态 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/PoliceMDT.svelte:1128-1449、CityFeed.svelte:11-20、Hotlines.svelte:68-71 | 强制每个异步列表具备三态骨架（加载/空/错） |
| 视觉 | 4 个动态 App 不写底色却写死 `#e8edf5`，切 `theme-light` 不可读 | T-CityLite.base/resources/[custom]/custom-phone/web/src/app.css:43-44、PoliceMDT.svelte:1503、Quests.svelte:792 | 全部 App 改读语义表面/文本 token，或先关闭浅色主题 |
| 视觉 | `:root` 9 个基础色与 4 个状态色几乎零使用；主色紫/蓝分裂 | T-CityLite.base/resources/[custom]/custom-phone/web/src/app.css:5-16、Industry.svelte:519、PoliceMDT.svelte:1520,1541 | 补全表面/文字/状态/圆角/字号 token，统一主色体系 |
| 视觉（P 阶段一行修复） | `app.css:186` 焦点环漏 `hsl()` 致 CSS 无效；`CityFeed:210` 用未定义 `--accent` | T-CityLite.base/resources/[custom]/custom-phone/web/src/app.css:7,186、CityFeed.svelte:210 | 统一 token 格式（全用完整色值或全部 `hsl()`）并清理死变量 |
| 视觉 | `font-size < 12px` 共 119 处，其中 72 处为按钮/输入/正文/错误条 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/PoliceMDT.svelte:1515-1590、Quests.svelte:796-869 | 72 处交互/正文/反馈统一抬至 ≥12px，47 处微标保底 ≥10px |
| 视觉 | `app.css:1` 外链 Google Fonts，离线/CEF 受外网阻塞 | T-CityLite.base/resources/[custom]/custom-phone/web/src/app.css:1、T-CityLite.base/resources/[custom]/custom-phone/web/tests/nui/harness.mjs:505-510 | 改走本地字体栈或内嵌子集字体，移除外网 `@import` |
| 通道 | 持续性状态（巡逻目标/工程公告/热线呼入/保管链/盘查值）塞入通知或瞬时条 | T-CityLite.base/resources/[custom]/custom-phone/server/faction.lua:98-101、T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:968-971、PoliceMDT.svelte:886-888 | 通知托盘只放离散事件；持续目标与明细迁入常驻面板 |
| 通道 | 门槛/冷却/额度用尽（银行限额、JobBoard 标签、Quests 冷却、MDT 职级/支援上限）写成红错 | T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua:14-25、T-CityLite.base/resources/[custom]/custom-phone/server/jobboard.lua:46-54、PoliceMDT.svelte:282-284,1383 | 统一采用前置状态（禁用+倒计时/余量/条件说明），不冒充系统错误 |
| 通道 | 911 成功反馈与错误共用红色样式；AirDrop 用原生 `alert()` | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Hotlines.svelte:40,514、Contacts.svelte:97-103 | 区分成功/警示/错误三色语义；禁原生 `alert()` 改内联反馈 |
| 缺失 | 两套 App 注册并存，`JobBoard`/`Quests` 与 `Sheriff`/`MDT` 重叠，`boss` 与 `leader` 错配 | T-CityLite.base/resources/[custom]/custom-phone/web/src/App.svelte:455,541-575、T-CityLite.base/resources/[custom]/custom-phone/server/core/identity.lua:66 | 收敛到单一注册表与 id 规范，合并或清晰划界重叠入口 |
| 缺失 | 缺少「身份/市政厅」App，个人名片/职业档案/罚单/证照散落 5 个页面 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Banking.svelte:202、Hotlines.svelte:256、Contacts.svelte:140 | 规划独立公民档案/市政厅 App，收拢身份、证照、职业、罚单与市政参数 |
| 通道 / 缺失 | Hotlines AI 拖车调已禁用 `bankWithdraw` 必败；911 表单与假 911 目录冲突 | T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Hotlines.svelte:7,153,189、T-CityLite.base/resources/[custom]/custom-phone/client/main.lua:707-709 | 下线死分支或接入真实服务端拖车接口；移除重复假 911 项 |
| 缺失 | 手机端缺公民侧基础证件、结构化证照、司法状态与实时经济 DTO，`phoneDataCache` 不刷 `career` | T-CityLite.base/resources/[custom]/custom-phone/server/main.lua:181-185,212-218,993-1002 | 服务端新增结构化公民档案查询 DTO 并同步缓存失效策略 |

---

---

## 7. 与 epic 的关系、分类修正与下一步

- 父 epic [#632](https://github.com/wenkais196-Gabriel/T-City/issues/632)；四条「客户端拿不到的数据」已登记 [#633](https://github.com/wenkais196-Gabriel/T-City/issues/633)，**不 block D 阶段**（D 按「字段可能缺失」的降级形态设计，字段到位后不改结构）。
- 分类修正（进入 D 之前已改）：`Hotlines.svelte:153` 从「文案」改归**通道语义**——拖车费走哪条通道（现金 / 银行直扣 / 不允许）进决策单；`app.css:186` 降级为 **P 阶段一行修复**，不是 token 体系问题。
- 下一步：D 阶段出决策单 `D-ux-1..3` + 3 版可点原型（同一份假数据、真实宽度 320px、每版头部一句中文写清「解决什么 / 代价是什么」），等 PO 拍板后才提 `impl(ux):` issue 交 CC 施工。
