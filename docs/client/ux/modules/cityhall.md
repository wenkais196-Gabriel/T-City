---
id: ux-cityhall
type: manual
status: active
system: ux
owner: gemini
updated: 2026-12-09
review_by: 2027-02-28
---

# 市政厅 App（CityHall）· UX 设计

> 覆盖 `custom-phone` 的单个 App：前端 `CityHall.svelte` 与服务端只读查询（全仓相对路径见 §1.1）。
> **状态：active（2026-12-09 定稿）** —— R 已交付；D 定为 **CH-B 档案优先**（PO 拍板）；P 拆两条 issue；V 含 5 条反例。
> 上游：epic **#632**（`feat(ux): 内容与语义合理化`）；本 App 的实现 issue 为 **#629**（已合并 PR #634）；数据缺口登记 **#633**。
> 注：本文件**不并入** `phone.md`。`phone.md` 承载手机外壳与 18 个 App 的横向触点审计；单 App 的设计定稿单独成文，否则两种粒度的结论会互相污染。

## 1. 调研（现状）

### 1.1 已上线的实现事实（PR #634，`master`）

| 项 | 现状 | 证据 |
|---|---|---|
| 定位 | 只读身份卡 + 执照/许可 + 签发记录 | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:2` |
| 分页 | 三个 tab：身份卡 / 执照 / 签发记录 | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:46-49` |
| 抬头 | 英文抬头 + 中文名（`DEPARTMENT OF RECORDS · 市政厅`） | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:131` |
| 印章 | 纯 CSS `LS` 印章（大/小两处） | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:133`、`:169` |
| 身份卡 | 姓名、编号、签发语（「本卡由洛圣都民政局签发」） | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:161-184` |
| 执照条目 | 签发机关 / 签发日 / 状态 chip / 文号后 6 位 | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:192-203`、`:229` |
| 空态 | 「尚无执照记录，请前往市政厅申领」 | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:188`、`:215` |
| 服务端 | 只读、只认 `source`、不新增 net event、失败回 `error='identity_unavailable'` + 空数组 | `T-CityLite.base/resources/[custom]/custom-phone/server/apps/cityhall.lua:7-10` |
| 数据来源 | 身份投影来自 `core-identity`；资质明细来自 `service_identity_ListQualifications`；status 以 `metadata.identity.quals` 投影为准 | `T-CityLite.base/resources/[custom]/custom-phone/server/apps/cityhall.lua:52`、`:62`、`:122-129` |
| 身份字段 | `name / cid / phone / job_name / org_id / org_label / class` | `T-CityLite.base/resources/[custom]/custom-phone/server/apps/cityhall.lua:96-116` |

### 1.2 现状的问题（R 出口）

| # | 问题 | 为什么算问题 |
|---|---|---|
| R1 | 三 tab 把「我的证」与「我的记录」并列，玩家打开 App 第一屏看不到**哪张证要到期** | 市政厅的真实诉求是「我还剩几件能办的事」，不是「读档案」 |
| R2 | 执照状态只有 chip，没有「下一步该去哪」 | 状态是**动作前置**，只写状态等于把玩家卡在原地 |
| R3 | 空态只有一句「请前往市政厅申领」，没给窗口号与所需材料 | 空态是唯一的引导位，浪费掉就等于让玩家满城找 |
| R4 | 错误文案有完整中文映射，但**未知码原样输出**且缺「下一步做什么」 | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:63-72`（映射表）、`:100`（`?? code` 原样回落）、`:148`（「加载失败：{码}」前缀） |
| R5 | 无「仅本人可查阅」的受限表达 | 第三方查验入口一旦出现而没有边界，等同于隐私缺口 |

### 1.3 实现层缺陷（定稿落地时必须一并修）

| # | 缺陷 | 证据 | 后果 |
|---|---|---|---|
| B1 | 状态 chip **渲染的是原始英文码**，中文只写在 `title` 悬停属性里 | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:196-198`（`>{qual.status ?? 'unknown'}</span>`），中文表在 `:57-61` | 手机上直接看到 `active` / `suspended` / `revoked` / `expired` / `unknown` |
| B2 | 中文状态是简写而非公务用语（「暂停」「吊销」「过期」） | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:57-61` | 缺「由谁作出」「能不能恢复」「下一步去哪」 |
| B3 | ~~到期日未渲染~~ **【2026-12-09 勘误：此条为误判】** 到期日**已渲染**在 `:204`（`expires_at` 空时显示「长期有效」）。真正的缺口是**状态不随到期滚动**：`status` 由服务端投影下发，`expires_at` 已过时 chip 仍显示「有效」 | 到期日渲染 `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:204`；状态来源见 `T-CityLite.base/resources/[custom]/custom-phone/server/apps/cityhall.lua:122-129` | 属**服务端权威口径**问题（前端不许自己算过期），已转 #633，本批不改 |
| B4 | 未知状态回落成原始码 | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:89` | 新状态一上线就漏出英文 |

## 2. 设计（D）

### 2.1 三版候选（仓库外原型，待 PO 拍板）

三版是**三套信息结构**，不是换皮；共用同一份数据（`#629` 验收数据：`DXI50064`、`bus_co`、5 条执照 `drive.light / drive.heavy / hazmat / weapon / air.fixed`）。

| 版 | 信息架构 | 解决什么 | 代价 |
|---|---|---|---|
| **CH-A 证件优先** | 市民身份证卡（水印 + 印章 + 编号）+ 执照卡堆叠，每张带状态 chip 与到期进度 | 一眼看到「我有几张证、哪张要到期」 | 屏长；签发记录落在卡片二级 |
| **CH-B 档案优先** | 卷宗封面 + 目录 01/02/03；执照用表格行（状态 / 机关 / 到期 / 文号） | 扫读效率最高，管理视角 | 缺证件感，偏政务后台 |
| **CH-C 窗口优先** | 四个市政窗口（查看证件 / 查有效期 / 查签发记录 / 受限窗口），进入是一页式公文 | 沉浸感最强，像真的在市政厅办事 | 多一层点击，信息密度低 |

原型归档（仓库外，不入库）：E:/tcity-ux-demo-phone/out/，含 index.html 对比页与量测表。

### 2.2 三版共同遵守的规则（无论挑哪版）

| 规则 | 内容 |
|---|---|
| 状态文案用公务中文 | `valid` 有效 · 至 到期日；`suspended` 暂停使用 · 由作出机关复核；`revoked` 已吊销 · 不可恢复；`expired` 已过期 · 须前往市政厅续期 |
| 状态必须带下一步 | 每条状态后面写「去哪、带什么」，不写系统错误 |
| 四屏齐备 | 正常 / 空态（含窗口号与材料）/ `identity_unavailable`（中文兜底，不出错误码）/ 仅本人可查阅 |
| 只读边界 | 零写操作按钮；「申领 / 补办」只能作为说明文字出现在空态与状态旁 |
| 文号 | 只展示后 6 位（`ref_tail`），不得渲染完整 `ref` |
| 术语 | 证照（总称）/ 执照 / 许可 / 签发机关 / 到期日 / 文号；禁止 `license` `licences` `cert` `qual` 出现在正文 |

### 2.3 文案表（契约；CC 施工按此逐条替换，验收按此逐条反例）

| 场景 | 现状（`全仓路径:行号`） | 定稿文案 |
|---|---|---|
| 状态·有效 | `active` 原文直出 `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:198`；中文「有效」在 `:58` | **有效** |
| 状态·暂停 | 简写「暂停」`…/CityHall.svelte:59` | **暂停使用** |
| 状态·吊销 | 简写「吊销」`…/CityHall.svelte:60` | **已吊销** |
| 状态·过期 | 简写「过期」`…/CityHall.svelte:61` | **已过期** |
| 状态·未知 | 回落成 `unknown` `…/CityHall.svelte:89`、`:198` | **状态待核** |
| 到期日 | **已渲染**（`expires_at` 空时显示「长期有效」）`T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte:204` | **至 2029-03-14**（保持；语义不变，仅纳入 CH-B 表格行的列） |
| 状态说明（新增） | 无 | 有效：可用于日常驾驶与常规核验。／暂停使用：由**签发机关**作出，请联系作出机关复核。／已吊销：不可恢复，如需重新取得须全套重新申领。／已过期：原到期日 **2026-01-15**，须前往市政厅续期。 |
| 空态 | 「尚无执照记录，请前往市政厅申领」`…/CityHall.svelte:188`、`:215` | **尚无执照记录。请携带身份证明与公民编号前往市政厅一楼 3 号窗口申领。** |
| 加载中 | 「加载中…」`…/CityHall.svelte:157` | **正在调取市政档案…** |
| 无身份登记 | 「暂时没有身份信息」`…/CityHall.svelte:159` | **暂未查到本人身份登记，请前往市政厅 1 号窗口核对。**（**仅查询成功时出现**；`no_response`/`timeout` 等失败态只出上面的错误条，不给窗口号——否则把服务宕机说成未登记） |
| 错误 | 「加载失败：{原文码}」`…/CityHall.svelte:99`、`:148` | **档案暂时无法调取 · 民政系统未响应，请稍后在市政厅终端重试。**（不出错误码） |
| 受限（新增） | 无 | **仅本人可查阅 · 需本人在场并出示身份证明。** |
| 身份卡脚注 | 「本卡由洛圣都民政局签发」`…/CityHall.svelte:184` | **本卡由洛圣都民政局签发 · 编号 {cid}** |
| 文号 | 已只显示后 6 位 `…/CityHall.svelte:229` | **文号 ···A3F902**（保持，加「仅显示后 6 位」说明） |

## 3. 计划（P）

定稿版 = **CH-B 档案优先**（卷宗封面 + 目录 01/02/03；执照用表格行：状态 / 签发机关 / 到期日 / 文号后 6 位）。

拆两条 issue，界线固定，**不得互相越界**：

| # | issue | 范围 | 允许改的文件 | 禁止 |
|---|---|---|---|---|
| P1 | `impl(ux): phone · 市政厅 CityHall 定稿落地` | B 版信息结构 + 五执照四状态 + 四屏 + §2.3 文案表逐条替换 + 修 §1.3 的 **B1 / B2 / B4**（B3 已勘误并转 #633） | `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte`、`T-CityLite.base/resources/[custom]/custom-phone/web/src/core/appRegistry.ts`、`T-CityLite.base/resources/[custom]/custom-phone/web/tests/nui/cityhall.spec.mjs` | **禁止动** `…/custom-phone/client/main.lua`、**禁止动** `…/custom-phone/server/**` |
| P2 | `fix(phone): 拖车费走独立银行直扣出口（D-ux-4）` | 服务端扣款通道：幂等 + 审计 + 失败回滚 | `…/custom-phone/server/**`、`…/custom-phone/client/main.lua` | 不碰任何 `.svelte`、不动 CityHall |

**P1 必须写清「既有 vs 新增」**：#629 已在 `master`（PR #634）——既有 = 三 tab 骨架、印章抬头、身份卡、执业明细查询、`ref_tail` 只取后 6 位、`identity_unavailable` 服务端语义；新增 = B 版目录结构、状态说明行、受限表达、§2.3 的文案替换。**不是重写，是改造。**

回滚方式（两条 issue 通用）：单 commit 落地；回滚 = `git revert <commit>`，无数据迁移、无 DB 变更、无 `server.cfg` 改动。

## 4. 验收（V）

自动闸门（P1）：

```bash
cd T-CityLite.base/resources/[custom]/custom-phone/web
npx svelte-check --tsconfig ./tsconfig.app.json   # 必须 0 error
node tests/nui/run.mjs                            # 必须全绿，含新增 cityhall.spec.mjs
npm run build                                     # 产物落 ../../html，必须一起提交
```

静态断言（P1，任一条不满足即不通过）：

```bash
# 1) 状态码不许直出到 chip 文本里
grep -n ">{qual.status" T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte   # 必须 0 命中
# 2) 到期日必须真的渲染
grep -nE "new Date\(" T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte     # 前端不得自行按时间判过期（状态以服务端投影为准）
# 3) 正文英文残留（抬头白名单除外）
grep -nE "active|suspended|revoked|expired|unknown|load_failed" T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityHall.svelte  # 只许出现在映射表键名里
```

反例（每条「出现即不通过」）：

1. 界面上出现任何写操作按钮（申领 / 补办 / 支付）→ 不通过。
2. 任一执照状态渲染成英文或错误码（`revoked` / `identity_unavailable` / `undefined` / `unknown`）→ 不通过。
3. 文号渲染完整 `ref` 或超过 6 位 → 不通过。
4. `identity_unavailable` 时出现白屏或空 `<div>`，没有中文兜底 → 不通过。
5. **只做样式不做文案**：状态 chip 改了颜色但文案仍是「暂停」简写，或 chip 显示「有效」而该执照 `expires_at` 已过（状态未跟随服务端投影）→ 不通过（这是本次最容易漏的一条）。

反向注入（必须真跑一次证明会红）：把 chip 改回 `{qual.status}` → 断言 1 必须红；在 `statusText` 里改用 `new Date(expires_at)` 自行判过期 → 断言 2 必须红。

## 5. 未决与作废记录

- **作废**：2026-12-09 曾按「手机外壳」出过三版首页结构原型（A 分区平铺 / B 分组Tab / C 身份摘要优先），**PO 判定对象错误**（原话「是让你做个 app，不是让你重构手机」），已封存不再使用；归档在仓库外 E:/tcity-ux-demo-phone/out/（文件名 A-分区平铺.html 等）。留此一行是为了避免下一个接手的人重做一遍。
- **保留**：那次调研的结论仍然有效，已入库到 [ux-semantics 01-research](../../../plan/ux-semantics/01-research.md)（两套 App 注册表、8 组术语冲突、119 处 `<12px` 小字、3 个玩家会卡住的场景），是 #632 的待开工背景，**不要删**。
- **定稿**：2026-12-09 PO 拍板 **CH-B 档案优先**，§3 / §4 已补齐，本文件转 `active`。原型在仓库外：E:/tcity-ux-demo-phone/out/CH-B-档案优先.html。
- **勘误（2026-12-09，父 agent 复核）**：首版 §1.3 的 B3「到期日未渲染」是**误判**——取证时用 `grep … | head -30` 截断，把紧邻的 `:204`（到期日渲染）截掉了。已改为「状态不随到期滚动」并转 #633；§4 那条恒真的 `grep expires_at` 断言也一并换成 `new Date(` 断言。**教训：取证 grep 不许 `head` 截断，行号结论必须回到原文确认上下文。**
- 待定：全局术语表（由 D-ux-2 拆出的那一半）与 `theme-light` 下线，单列一条 issue 排在 CityHall 之后。
