---
id: identity-authority-pilot-license-exam
type: plan
status: draft
system: identity
owner: hermes
updated: 2026-12-09
review_by: 2027-06-30
stage: D
---

# 设计稿：飞行员执照首次发照考试（S9）

> 计划状态：0（设计稿，未开工）。仓库的文档闸门只接受 `plan_status: 1` + `plan-status` 块；
> 本文按“未登记”处理，不写该字段，避免把设计稿伪装成施工计划。S9 立项时再在
> [01-plan.md](01-plan.md) 的 plan-status 块里登记。
>
> 上游：[`docs/server-design/14-identity-authority.md`](../../server-design/14-identity-authority.md) 的 S4 资质生命周期。
> 相邻切片：[`02-build-plan.md`](02-build-plan.md) 的 S4a/S4b（已落地）、S6（已落地）、S7/S8（进行中）。
> 本文只做设计，不改代码；所有“改哪个文件”都是施工建议，不是已实现。

---

## 1. 结论摘要

1. **只对首次 `unclaimed → active` 的 `air.fixed` 加考试**。`held` 补卡、`suspended/revoked/expired`
   恢复都不走考试：恢复只能走 reinstate（执法/发证机关），不能让考试成为绕过吊销的自助通道。
2. **现有 `pilot_license_exam` 不能作为基线**。它的最后一步 `script_trigger` 调用的
   `custom-certificates:GrantLicense` 不在 quest 的 export 白名单里，会被直接拦掉；即使加进白名单，
   `script_trigger` 也不会自动推进，任务会永远停在最后一步，奖励/冷却都不会发生。
   S9 应新建服务端权威的考试会话，而不是给这条死路打补丁。
3. **推荐考试形态是“实操航线（B）+ 服务端采样判定”**：起飞 → 3 个空中检查点 → 降落，
   服务端按坐标/速度/高度/时间窗判定；客户端只画圈和 HUD。理论选择题（A）只作为可选的
   一次性规则简报；考官陪同（C）留到有飞行学校玩家公职之后。
4. **v1 数据模型不新增表**：考试会话放内存；`started/passed/failed/expired` 作为事件写
   `authority_audit`（事件溯源）；发照时把 `exam_id` 同时写进 `identity_qualification.ref`
   和 `evidence_ref`，用唯一键保证重放幂等。只有当需要“重启续考/考官排班/申诉”时才升级到
   `identity_exam` 表（本文给出 DDL 草案与迁移约束）。
5. **强制点在 identity 服务，不在 UI**：`GrantQualification` 对“首次 `air.fixed`”要求
   `evidence_ref` 带 `exam:` 前缀（或显式 admin 旁路）；市政厅只是把“可购买”改成“去考试”，
   补卡照旧。这样即使客户端伪造、或别的资源直接调发证接口，也拿不到首次执照。
6. **分片建议 S9，放在 S7/S8 之后，不要塞进 S7**。S9a 做服务端权威 + 市政厅/identity 闸门；
   S9b 做航校 UI + 手机文案 + 退役旧 quest。

---

## 2. 现状（2026-12-09，代码为准）

### 2.1 今天怎么拿到飞行执照

| 路径 | 入口 | 现状 |
|---|---|---|
| 市政厅直接买 | `T-CityLite.base/resources/[qb]/qb-cityhall/server/main.lua:133` 的 `requestId`；pilot 条目在 `T-CityLite.base/resources/[qb]/qb-cityhall/config.lua:41` | 扣 $150 → 发实体卡 → `GrantLicense('pilot')`；这是目前**唯一可靠**的首次发照路径 |
| 飞行考试 quest | `T-CityLite.base/resources/[custom]/custom-quest/config/quests/quest_pilot_exam.lua:9` | 死路，见 §2.3 |
| 管理员 | `/givemelicense pilot`（`custom-admin/server/commands.lua:295`） | 走 `GrantLicense`，受同一状态机约束 |
| career 适配器 | `custom-career/server/main.lua:513` 的 `AddPlayerCert('pilot_license')` | 走 identity `GrantQualification`；当前只有 `/careertest` 调试路径会调 |
| 警察/法官事件 | `custom-certificates/server/main.lua:456` | 走 `GrantLicense`；没有 exam 证据时 S9 会拒绝首次 pilot |

### 2.2 首次购买的映射与刷新链路（静态核对，无 bug）

- 市政厅配置 `pilot_license.metadata = 'pilot'`（`qb-cityhall/config.lua:41`）。
- `custom-certificates` 的映射 `pilot → air.fixed`（`custom-certificates/server/main.lua:15`）。
- `GrantLicense` 对 `unclaimed` 调 `service_identity_GrantQualification(cid, 'air.fixed', issuer, ref, expires, evidence)`
  （`custom-certificates/server/main.lua:148`）；identity 状态机对无行执行 insert active
  （`core-identity/server/qualification.lua:57`、`612`）。
- 写入成功后 `refreshCitizen` 重读 DB 并整表重写投影：`metadata.identity` / `licences` / `cert_status`
  （`core-identity/server/qualification.lua:478`、`core-identity/server/projection.lua:31`）。
- 客户端 `CanFly` 与 qb-garages 都读 `air.fixed` / `air.rotary` 的 active
  （`custom-certificates/client/main.lua:65`、`qb-garages/client/main.lua:55`、
  `qb-garages/server/main.lua:238`）。

结论：`pilot → air.fixed` 没有签名或映射 bug；首次购买在代码上确实会写 active 并刷新投影。
现有测试覆盖的是各段（cityhall 探针用 identity stub），不是跨资源集成测试；S9 不需要为此改购买链路。

### 2.3 现有飞行考试 quest 为什么不能用

1. **export 白名单漏了 GrantLicense**：`custom-quest/config.lua:55` 的
   `AllowedScriptExports` 只有 4 条，没有 `custom-certificates:GrantLicense`；
   `quest_security.lua:331` 的 `IsExportAllowed` 会返回 false；
   `quest_manager.lua:1444` 直接 `return false`，export 根本不会被调用。
2. **最后一步不会完成任务**：`script_trigger` 只触发 export，然后注释写“等待外部脚本回调
   CompleteStep”（`quest_manager.lua:1456`、`1463`）。全仓没有任何代码在
   `GrantLicense` 之后调 `CompleteStep`；而 `quest_pilot_exam` 的 `step_issue_pilot_license`
   就是最后一步（`quest_pilot_exam.lua:136`）。结果是任务永远 `in_progress`，
   奖励不发、完成冷却不写，玩家也无法重接。
3. **没有考试会话**：quest 的 `reach` 由客户端上报，服务端只校验步序、距离和粗糙速度异常
   （`custom-quest/server/main.lua:129`、`quest_security.lua:357`）；没有绑定考试车辆、
   没有检查点顺序 nonce、没有飞行高度/时间窗/降落质量判定。即使把白名单和 CompleteStep 补上，
   也不满足“服务端权威”的要求。
4. **它和市政厅是两条并行发照路**：只要市政厅还能直接卖，考试就不是“必须”。

### 2.4 这次用户现象的背景（只作设计输入）

- `DXI50064` 当前 `air.fixed = revoked`，issuer=`career`，ref 时间戳 `1796811181` =
  2026-12-09 10:13:01 UTC（`qual:air.fixed:1796811181:3` 的 ref 是**首授时**生成的；
  revoke 只改 issuer/status，不改 ref，见 `qualification.lua:581`、`687`）。
- 这与 `custom-career` 的 `/careertest` 路径一致：它先 `AddPlayerCert('pilot_license')`
  再 `RemovePlayerCert('pilot_license')`（`custom-career/server/main.lua:566`），
  最后必然留下 revoked。
- 该用户不是“首次发照缺考试”的样本，而是“已持有后被测试路径吊销”的样本；
  S9 的首次发照闸门不应影响 reinstate 恢复路径（见 §7.4）。
- 运维建议：`/careertest` 是**破坏性**测试命令——它在执行者自己的真实角色上先授
  `pilot_license` 再吊销；验收后应改成专用测试角色/`--dry-run` 或直接移除。这不在 S9
  的代码范围内，但应在开考前处理，否则任何管理员跑一次就会吊销自己的飞行执照。

---

## 3. 适用范围

### 3.1 做

| 项 | 规则 |
|---|---|
| `air.fixed` 首次发照 | `unclaimed → active` 必须先通过飞行考试；考试通过才允许 `GrantQualification` |
| `air.rotary`（可选） | 同一框架，配置里单独开关；v1 默认不开，因为当前没有旋翼实体证件/市政厅条目 |
| 已有持证者 | 不动；`active`/`held` 不追溯考试，保留 `grandfathered` 语义 |
| 补卡 | `held` 但背包没有实体卡：市政厅照旧收 $150 补卡，不考试、不重新授权 |
| 恢复 | `suspended/revoked/expired`：只能 reinstate；不能考试、不能市政厅买回、不能职业适配器发 |

### 3.2 不做

- 地面驾照（`drive.light` / `drive.heavy` / `boat` / `weapon` / `hazmat`）不在本片加考试。
  地面是软执法模型（`unclaimed` 允许开，suspended/revoked/expired 拒绝），
  且 `quest_driver_exam.lua` 有同样的 whitelist + 不完成缺陷；单独开一片处理，避免把
  新角色全部锁死。
- 不做考官玩家公职、排班、申诉、跨角色考试共享。
- 不做“考试失败自动扣声望/罚款”；只有报名费。
- 不改 `identity_qualification` 的状态机；考试只负责“第一次 insert active 的准入证据”。

---

## 4. 考试形态（候选 + 推荐）

### 4.1 候选

| 方案 | 内容 | 成本 | 风险 | 适合度 |
|---|---|---|---|---|
| **A. 理论选择题** | 市政厅/航校 NPC 出 10 题，服务端判分，题库 config；80% 通过 | 1–2 人日 | 低；可查 Wiki，不能证明会飞；容易变成形式 | 可做前置简报，不适合单独发照 |
| **B. 实操航线** | 起飞 → 3 个空中检查点 → 降落；服务端按坐标/高度/速度/时间窗判定 | 1.5–2.5 周（含会话、采样、UI、测试） | 中；lag/载具 desync 可能误判，机场可能被干扰 | **推荐作为首次发照闸门** |
| **C. 考官陪同** | 玩家 examiner（office）或 NPC 跟机；服务端记录 examiner/时长 | 2–3 周 | 高；考官不在线、串通刷证、排班成本 | 留到有飞行学校玩家公职后再做 |

### 4.2 推荐

**B 为主，A 作为一次性规则简报（可选）**：

- B 直接验证“能不能把飞机飞起来、按航线飞、落下来”，和用户要的“会开飞机”一致；
  现有 quest 的 5 环 + Sandy 跑道坐标可以作为路线参考（施工前需按
  `docs/plan/jobs-content/06-coord-audit.md` 重新校坐标）。
- A 只做 5 题安全规则（空域高度、跑道方向、不得在市区低空等），答错不给执照但可立即重答；
  不单独作为发照依据，避免“背题拿证”。
- C 不作为 v1：它需要 examiner 公职、在线率、反串通规则；等 S9 跑稳、飞行学校有玩家岗位后再评估。

### 4.3 B 的考试流程（建议）

```text
LSIA 报名/缴费 → 服务端分配教练机并绑定 → 起飞 → CP1 → CP2 → CP3 → Sandy 跑道降落
```

- 路线：LSIA 起飞点 → 3 个空中检查点（城市西侧/沙漠方向，避开市区低空）→ Sandy Shores 跑道。
- 判定：
  - 起飞：离开起飞区后高度持续上升，且没有被判定 teleport。
  - 每个检查点：水平半径 + 垂直容差内、按顺序、与上一检查点之间有最小间隔。
  - 降落：进入降落区后速度 ≤ 阈值并保持 N 秒、载具未损毁、发动机未熄火。
  - 时间窗：总时长在 `[min_total, max_total]`；单段太短判 teleport，太长判 timeout。
- 失败原因要能落到审计：`timeout` / `vehicle_destroyed` / `vehicle_lost` / `teleport` /
  `wrong_vehicle` / `disconnect` / `aborted` / `landing_hard`。

---

## 5. 服务端权威模型

### 5.1 会话与令牌

| 元素 | 设计 |
|---|---|
| 会话创建 | 只能由航校 NPC 交互触发；服务端校验 `GetPlayer(src)`、距离、状态、冷却、余额后才创建 |
| `exam_id` | 服务端生成，格式 `flt-<citizenid 尾 6>-<unix>-<rand4>`，≤ 48 字符；可公开给客户端 |
| `session_token` | 服务端生成 32 hex（16 字节随机）；只发给考生；所有客户端 RPC 必须带；不写日志 |
| 绑定 | `citizenid + source + exam_id + vehicle_net_id`；source 变化/重连即失效 |
| 检查点 nonce | 每个检查点激活时生成，单次使用、30 秒 TTL；客户端请求下一个检查点 HUD 时带上一个 nonce；**通过判定仍由服务端采样，不采信客户端上报** |
| 限流 | start 每玩家 ≥ 10 秒一次；checkpoint/abort RPC 1 秒一次；同时最多 N 场（建议 10），满了排队或拒绝 |

### 5.2 服务端采样（唯一判定源）

- 一个全局 `CreateThread`，固定 500ms 间隔遍历活跃会话（常量表达式，满足预算闸门）；
  不按玩家开线程。
- 每次采样从服务端读：考生 ped 坐标、绑定载具坐标/速度/血量、两者距离（判断是否在车上）、
  当前时间。速度用相邻采样坐标差/时间计算，不依赖仅客户端可用的 native。
- 纯函数模块 `ExamRules` 负责判定，输入 `(session, sample, now)`，输出
  `checkpoint_passed / fail / pass / none`；Lua 探针可直接加载测试，不碰 DB/FiveM。
- 判定规则全部在 config：半径、垂直容差、最小/最大段时长、总时间窗、最大合理速度、
  降落速度/保持时间/血量阈值。默认值要宽松（lag 友好），但 teleport 必须硬拒。

### 5.3 车辆与场景

- 服务端生成教练机（建议 `mammatus`，与现有 quest 文案一致），记录 netId；
  车辆上锁，只允许考生进入；服务端校验驾驶位是考生。
- 建议给考生单独 `SetPlayerRoutingBucket`（会话 id → bucket），载具同 bucket；
  考试结束/失败/断线恢复原 bucket。这样机场不会被其他玩家干扰。
- 失败/通过/断线/资源停止都必须：删除载具、清 bucket、清会话、写终止审计。
- 资源重启：内存会话丢失；启动时无活跃会话，考生重新报名（报名费不退）。
  这是 v1 接受的成本；如果运营不接受，再升级 `identity_exam` 表（§6.3）。

### 5.4 费用与冷却

- 报名费：现金 $1000/次（沿用现有 quest 的文案），通过 `Player.Functions.RemoveMoney('cash', ...)`。
  - 会话成功创建后**不退**；失败/超时/断线不退。
  - 如果服务端在生成载具/创建会话前失败，必须退款并写 `abort` 审计。
- 通过后不发实体卡；到市政厅按 `held` 补卡路径付 $150 领卡（见 §7.2）。
- 失败冷却：默认 60 分钟；每日最多 3 次 start；通过后不再有考试入口。
- 冷却/次数从审计事件派生（§6.2），跨重启有效；不用内存计数器做唯一真相。

### 5.5 客户端职责

- 只做：画检查点圈/箭头、HUD、通知、菜单、请求下一个检查点。
- 不做：判定通过、决定坐标、决定时间窗、直接调 `GrantLicense`。
- 不新增“客户端上报 passed”的 net event；架构闸门要能证明不存在这种事件。

---

## 6. 数据模型

### 6.1 推荐：不新增表（v1）

| 数据 | 存放 | 说明 |
|---|---|---|
| 活跃会话 | 内存（考试资源） | 重启即失效；字段见下表 |
| 考试事件 | `authority_audit` | 事件溯源；append-only；ref 唯一保证幂等 |
| 最终资质 | `identity_qualification` | `ref = exam:<exam_id>`、`evidence_ref = exam:<exam_id>` |
| 冷却/次数 | 从 `authority_audit` 派生 | 查最近 N 条考试事件，在 Lua 里过滤 qual |

会话字段（内存）：

| 字段 | 类型 | 说明 |
|---|---|---|
| `exam_id` | string | 公开 id |
| `token` | string | 客户端 RPC 令牌 |
| `citizenid` / `source` | string/number | 绑定 |
| `qual_id` | string | `air.fixed` |
| `phase` | enum | `takeoff/route/landing` |
| `checkpoint_index` | number | 0 = 起飞后 |
| `checkpoint_nonce` | string | 当前检查点 |
| `vehicle_net` | number | 教练机 netId |
| `bucket` | number | 路由桶 |
| `started_at` / `deadline_at` | number | 时间窗 |
| `last_sample` | table | 上次坐标/时间，用于速度判定 |
| `attempt_no` | number | 当日第几次 |

`authority_audit` 事件（建议 verb）：

| verb | decision | reason 示例 | context_json（不放姓名/PII） |
|---|---|---|---|
| `identity.exam.start` | info | `started` | `qual_id, exam_id, fee, vehicle_model, attempt_no` |
| `identity.exam.checkpoint` | info | `cp_passed` | `qual_id, index, leg_ms, speed, altitude` |
| `identity.exam.pass` | allow | `passed` | `qual_id, checkpoints, duration_s, max_speed, grant_ref` |
| `identity.exam.fail` | deny | `timeout / teleport / vehicle_lost / disconnect / landing_hard` | `qual_id, phase, index, duration_s` |
| `identity.exam.expire` | info | `server_restart / resource_stop` | `qual_id, phase, index` |

- `ref` 用 `exam:<exam_id>:<event>[:<index>]`（≤ 128），`INSERT IGNORE` 保证重复回调不新增行。
- 审计行写 `actor_citizenid` 列（这是既有列），`context_json` 只放枚举/计数/坐标级别的诊断值，
  不放姓名、电话、完整 citizenid。
- 冷却查询：按 `actor_citizenid` 取最近 50 条 `verb LIKE 'identity.exam.%'`，在 Lua 里按
  `context_json.qual_id` 过滤；`LIMIT` 必须有。现表只有 `(actor_citizenid)` 单列索引，
  数据量小可接受；如要更稳，v4.14 只加索引：

```sql
-- v4.14_identity_exam_audit_index.sql（可选，幂等；不建表）
CREATE INDEX IF NOT EXISTS `idx_audit_actor_verb_time`
    ON `authority_audit` (`actor_citizenid`, `verb`, `created_at`);
```

### 6.2 与 `identity_qualification.evidence_ref` 的关联

- 考试通过：`GrantLicense(source, 'pilot', 'exam:flight', 'exam:<exam_id>', nil, 'exam:<exam_id>')`。
  - `ref` 是资质行的唯一键（`uq_qual_ref`），同一考试重放只会得到 `duplicate`，
    适配器把 `duplicate` 当成功；`evidence_ref` 留下考试来源。
  - 若第一次 insert 成功但响应丢失，重放不会产生第二行。
- 审计的 `identity.exam.pass` 与 `identity.qualification.grant` 是两条独立行：
  前者证明考试，后者证明发照；通过 `exam:<exam_id>` 可以互相对上。

### 6.3 备选：新增 `identity_exam` 表（只在需要持久会话时）

如果运营要求“重启后 5 分钟内可续考”“考官排班/申诉”，再上表。草案：

```sql
CREATE TABLE IF NOT EXISTS `identity_exam` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `exam_id` varchar(48) NOT NULL,
  `citizenid` varchar(11) NOT NULL,
  `qual_id` varchar(48) NOT NULL,
  `kind` varchar(16) NOT NULL,              -- theory / practical
  `status` varchar(16) NOT NULL,            -- started / passed / failed / expired
  `issuer` varchar(64) DEFAULT NULL,        -- exam:flight / examiner office
  `examiner_citizenid` varchar(11) DEFAULT NULL,
  `started_at` datetime NOT NULL,
  `deadline_at` datetime DEFAULT NULL,
  `finished_at` datetime DEFAULT NULL,
  `score` decimal(5,2) DEFAULT NULL,
  `checkpoint_mask` int(11) NOT NULL DEFAULT 0,
  `evidence_ref` varchar(128) DEFAULT NULL,
  `context_json` json DEFAULT NULL,
  `created_at` datetime NOT NULL DEFAULT current_timestamp(),
  `updated_at` datetime NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  `active_flag` varchar(48) GENERATED ALWAYS AS
      (IF(`status` = 'started', `qual_id`, NULL)) STORED,
  PRIMARY KEY (`id`),
  UNIQUE KEY `uq_exam_id` (`exam_id`),
  UNIQUE KEY `uq_exam_active` (`citizenid`, `active_flag`),
  KEY `idx_exam_citizen` (`citizenid`, `qual_id`, `status`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
```

- 迁移：`v4.14_identity_exam.sql`，只 `CREATE TABLE IF NOT EXISTS`，不 DROP、不写数据；
  同一文件连跑两次是 no-op。
- 归属：core-identity（`table_owners.json` 增 owner + scan 登记）。
- Bus/契约：新增 `RecordExamEvent` / `GetExamHistory` 方法，补
  `T-CityLite.base/tests/architecture/service_contracts.json` 并 `reviewed: true`。
- 状态机：`started → passed | failed | expired`；`passed` 不允许回 `started`；
  `failed/expired` 重考必须新 `exam_id`；`active_flag` 生成列保证同一角色同一资质只有一场活跃考试。

---

## 7. 发照路径

### 7.1 唯一入口：identity 的首次发照证据策略

- 在 core-identity 配置增加（示意）：

```lua
Config.FirstIssueEvidence = {
    ['air.fixed'] = {
        required_prefix = 'exam:',
        allow_issuers = { admin = true, ['migration:v4.10'] = true },
    },
}
```

- `IdentityQualification.Grant` 在 `current == nil` 且该 qual 有策略时：
  - `issuer` 在 `allow_issuers`，或 `evidence_ref` 以 `required_prefix` 开头 → 允许 insert；
  - 否则返回 `false, 'evidence_required'`。
- 只对“无行”生效：`suspended/revoked/expired` 的 grant 在状态机里已经是 `use_reinstate`，
  reinstate 不受影响（§7.4）。
- `custom-certificates` 的 `mapFailure` 把 `evidence_required` 映射成 `exam_required`，
  市政厅/任务/职业适配器拿到的是人话，不是裸错误码。
- 管理旁路必须显式：`/givemelicense` 在 S9 里改为传 issuer `'admin'`；
  `/identity_qual_grant` 仍要求操作者传 `admin` 或 `migration:*`。
  普通 police/judge 的 `certificates:server:GrantLicense` 不能再 mint 首次 pilot；
  他们只能 reinstate。这是有意的权限收口。

### 7.2 市政厅

- 配置：pilot 条目加 `requiresExam = true`（或 `firstIssueExam = 'flight'`）。
- `getIdentityData`：
  - `unclaimed` + requiresExam → `canApply = false`，文案“需先通过飞行考试（LSIA 航校）”，
    另给 `examLocation`（只用于 UI 指路，不做授权）。
  - `held` 且背包无卡 → 照旧 `Re-issue — $150`。
  - `suspended` → `[SUSPENDED — Contact Police]`。
  - `revoked` → `[REVOKED — Contact Police]`（不能出现“可购买”）。
  - `expired` → `[EXPIRED — Contact Police]`，恢复走 reinstate，不走考试。
- `requestId` 服务端二次校验：`requiresExam` 且 `GetLicenseStatus ~= 'held'` → 扣费前拒绝
  `exam_required`。这是 UI 之外的防线，防客户端直接触发事件。
- 通过考试后：市政厅只做补卡（`held` 分支），不再 `GrantLicense`。

### 7.3 航校（新资源或 custom-quest 内模块）

- 推荐独立资源 `custom-flight-school`（类别 `[custom]`），理由：考试会话、载具、检查点、
  net event 都是玩法，不应塞进 `custom-certificates` 的证书状态机，也不应塞进
  `custom-quest` 的通用任务引擎。
- 依赖：qb-core、custom-certificates、core-identity、qb-inventory（如需租机押金）。
- 注册清单（施工时逐条）：`T-CityLite.base/configs/boot.json`、模块 cfg、
  `fxmanifest.lua`、`tests/architecture/net_events_baseline.json`（或 allowlist）、
  `service_contracts.json`（如新增 identity 方法）、`table_owners.json`（仅当新建表）。
- 与 custom-quest 的关系：退役 `pilot_license_exam`（§7.5），不再让 quest 直接发照。

### 7.4 恢复路径（revoked/suspended/expired）

- 考试开始前：`GetLicenseStatus` 是 `suspended/revoked/expired` → 直接拒绝，文案“需恢复，
  不能考试”；不扣费。
- 考试进行中如果资质被吊销：通过时 `GrantLicense` 返回 `license_*_use_reinstate`；
  考试记 fail（reason `qual_changed`），不发照。
- 恢复仍走：
  - 控制台 `identity_qual_reinstate <cid> air.fixed <issuer> [reason]`（只允许 source=0；
    ref/evidence 由命令生成，见 `core-identity/server/qualification_commands.lua:102`）。
  - 或在线 `/reinstatelicense <playerId> pilot`（`custom-admin/server/commands.lua:446`）。
- reinstate 后投影刷新，`air.fixed=active`；市政厅显示 `held`，无卡则可补卡。

### 7.5 退役旧考试

- 从 `custom-quest/fxmanifest.lua:40` 与 `custom-quest/server/quest_registry.lua:252`
  移除 `quest_pilot_exam.lua` 的加载；同步更新引用它的测试/文档
  （`custom-quest/tests/server/quest_flow_test.lua:39`、
  `tests/server/quest_flow_test.lua:39`、`tests/lua/validate_checkpoint_config.lua:58`）。
- 不在 S9 修 `quest_driver_exam.lua` 的同类缺陷；单独登记 issue，避免把地面驾照也拖进本片。
- 如果运营想保留 quest UI：把最后一步改成“调用航校的 `StartExam`”，并补
  `CompleteStep`，但**不能**再直接调 `GrantLicense`。

---

## 8. 失败与作弊矩阵

| 威胁 | 路径 | 控制 | 审计 |
|---|---|---|---|
| 换角色重考 | 同账号另一角色 | 冷却/次数按 citizenid；每角色独立；接受 | `identity.exam.start` 带 cid |
| 重复领证 | 考试通过回调重放 | 资质 `ref=exam:<id>` 唯一；状态已 held 视为成功 | grant `duplicate` 不新增行 |
| 检查点瞬移 | 客户端伪造位置 | 服务端 500ms 采样；相邻采样速度上限；单段最小间隔；路由桶隔离 | `fail reason=teleport` + 最后坐标摘要 |
| 客户端伪造 passed | 新增事件 | 不设计“passed”事件；通过只由服务端 `ExamRules` 产生 | 架构测试断言不存在 |
| 检查点乱序/重复 | 重放 nonce | 当前检查点 nonce 单次 + TTL；index 必须递增 | `checkpoint` 行 index |
| 换车/抢车 | 中途换载具 | 绑定 `vehicle_net`；驾驶位必须是考生；载具上锁 | `fail reason=wrong_vehicle` |
| 考试中下线 | 断线 | `playerDropped` → fail `disconnect`；删车/清桶 | `fail` 行 |
| 资源重启 | 会话丢失 | 启动无会话；报名费不退；文案说明 | 尽力写 `expire` 行 |
| 考官串通（C） | 玩家考官 | v1 不做；未来要求 examiner office + `Can('exam.proctor')` + 记录 examiner | 未来 `identity_exam` 表 |
| 管理员刷证 | 控制台/命令 | issuer allowlist；所有 grant 写 `authority_audit` | `identity.qualification.grant` |
| 机场干扰 | 其他玩家 | 路由桶 + 载具锁；考试空域避开市区 | 会话 bucket 字段 |

---

## 9. UI / 文案

### 9.1 市政厅

| 状态 | 菜单文案 | 可点 |
|---|---|---|
| `unclaimed`（需考试） | `Pilot License — 需先通过飞行考试（LSIA 航校）` | 否（S9 之前是直接购买） |
| `held` + 无实体卡 | `Pilot License (Re-issue — $150)` | 是 |
| `held` + 有卡 | `[ALREADY IN INVENTORY]` | 否 |
| `suspended` | `[SUSPENDED — Contact Police]` | 否 |
| `revoked` | `[REVOKED — Contact Police]` | 否 |
| `expired` | `[EXPIRED — Contact Police]` | 否 |

### 9.2 航校

- NPC 菜单按状态显示：可报名 / 冷却中还差 N 分钟 / 今日次数用完 / 已持有 / 需恢复 /
  服务不可用。
- 报名前显示费用、路线阶段数、预计时长、失败规则；避免“交了钱才知道”。
- 考试中 HUD：当前检查点编号、剩余时间、速度/高度提示；只显示下一个检查点。

### 9.3 手机市政厅 App（只读）

- `T-CityLite.base/resources/[custom]/custom-phone/server/apps/cityhall.lua` 已经是只读投影；
  S9 增加一个 `exam` 字段：
  `state = not_required | eligible | cooldown | active | passed | needs_reinstate`，
  `next_at` / `fee` / `location`。
- 手机 App 只展示，不提供“购买/报名”动作；报名仍走航校 NPC/服务端。
- `revoked` 显示“需恢复（联系警方/发证机关）”，不能显示“可购买”；`CityHall.svelte`
  的状态 chip 已有 revoked 样式，补文案即可。

### 9.4 通知

- 通过：`考试通过，飞行资质已登记；去市政厅领取实体执照（$150）`。
- 失败：明确原因 + 冷却剩余时间；不泄露检查点全程坐标。
- 考试中资质被吊销：`你的飞行资质状态已变更，本次考试无效`。

---

## 10. 测试清单

### 10.1 必测用例

| # | 用例 | 期望 |
|---|---|---|
| 1 | 首次 `unclaimed` 市政厅直接买 pilot | 扣费前拒绝 `exam_required`；无物品、无授权 |
| 2 | 首次 `air.fixed` 不走考试直接 `GrantLicense` | identity 返回 `evidence_required` |
| 3 | 带 `exam:<id>` 证据通过 | 写入 active；投影 `air.fixed=active`；`CanFly`/车库放行 |
| 4 | `held` 补卡 | 收 $150、发物品、不再授权 |
| 5 | `revoked` 市政厅买 | 拒绝；状态保持 revoked |
| 6 | `revoked` 报名考试 | 拒绝；不扣费 |
| 7 | 失败后冷却内重考 | 拒绝；冷却到期后可报名 |
| 8 | 考试通过回调重放 | 只有一行资质；无重复审计/扣费 |
| 9 | checkpoint 乱序/重放 nonce | 拒绝并审计 |
| 10 | 瞬移/换车/超时/断线 | fail 对应 reason，不发照 |
| 11 | 降落速度/高度/血量不达标 | fail `landing_hard`，不发照 |
| 12 | 考试中资质被吊销 | fail `qual_changed`，不发照 |
| 13 | 旧 quest `pilot_license_exam` | 不再出现在任务目录/不再发照 |
| 14 | 未注册的客户端事件 | 架构闸门拒绝 |

### 10.2 测试落点

- `T-CityLite.base/tests/unit/layer3_business/test_cert_grant_paths.py` +
  `T-CityLite.base/tests/unit/layer3_business/fixtures/cityhall_probe.lua`：用例 1、4、5；
  新增 `requiresExam` 场景。
- `T-CityLite.base/tests/unit/layer3_business/test_identity_qualification.py` +
  `T-CityLite.base/tests/unit/layer3_business/fixtures/identity_qualification_probe.lua`：
  用例 2、3、8；新增首次发照证据策略与 `exam:` ref 幂等。
- 新增 test_pilot_exam.py + fixtures/pilot_exam_probe.lua（施工时创建）：用例 6、7、9、10、11；
  真加载 `ExamRules` 纯函数。
- 新增 test_pilot_exam_contracts.py（施工时创建）：用例 13、14；net event 登记、
  无客户端 passed 事件、服务契约、迁移版本/表 owner（如新建表）。
- 手机端：`T-CityLite.base/resources/[custom]/custom-phone/web/tests/nui/` 增加状态文案用例；
  跑 `node tests/nui/run.mjs`。
- 迁移（如果启用 v4.14）：`test_migration_versions.py`、`test_fixture_schema.py`。

### 10.3 反向注入（必须实际红再还原）

| 注入 | 期望红 |
|---|---|
| 删掉市政厅 `requiresExam` 检查 | 用例 1 |
| 删掉 identity 的首次证据策略 | 用例 2 |
| 允许 `revoked` 走 grant | 用例 5/6 |
| 去掉 checkpoint 顺序/nonce | 用例 9 |
| 去掉速度/时间窗 | 用例 10 |
| 客户端新增 `passed` 事件 | 用例 14 |
| 冷却只放内存 | 用例 7 跨重启（如做持久化） |

### 10.4 真机验证

- `ensure custom-flight-school` → 0 个 SCRIPT ERROR；航校 NPC 可交互。
- 新角色：市政厅 pilot 项不可买、提示去航校；报名 → 起飞 → 3 圈 → 降落 → 通过。
- 通过后：`metadata.identity.quals['air.fixed'].status == 'active'`；市政厅显示补卡；
  在 `intairport` 取一架 class 16 飞机不再被切引擎。
- `revoked` 角色：报名被拒；`identity_qual_reinstate` 后可正常补卡/飞行。
- 旧 quest：任务列表不再出现 `pilot_license_exam`。

---

## 11. 分片建议

| 片 | 内容 | 依赖 | 不包含 |
|---|---|---|---|
| **S9a** | core-identity 首次发照证据策略；`custom-certificates` 错误码映射；市政厅 `requiresExam` + 服务端二次校验；审计事件；单测/反向注入 | S4b（已落地）；可与 S7/S8 并行，但不要改 S7/S8 的文件 | 航校 UI、客户端检查点、手机文案 |
| **S9b** | 航校资源/NPC、考试会话与采样、载具/路由桶、客户端圈/HUD、手机状态、退役旧 quest、真机 | S9a；S8（手机投影） | 不修地面驾照考试，不做考官公职 |

- 不要塞进 S7：S7 是法律/行政/财政，文件面完全不同；硬塞会让 S7 的验收无法收口。
- S9 完成后在 `01-plan.md` 的 plan-status 补 S9 行；本文不预登记。

---

## 12. 架构对照与回滚

### 12.1 平面与契约

- 涉及平面：P1 业务规则（identity/certificates/cityhall）、P2 玩法（航校/载具/检查点）、
  P4 展示（手机）。
- 新增 net event：`flt:server:start` / `flt:server:checkpoint` / `flt:server:abort`
  （名字施工时定；必须带 token、source 绑定、限流，并登记
  `T-CityLite.base/tests/architecture/net_events_baseline.json` 或 allowlist）。
- 新增 identity 服务方法（仅当用表方案）：`RecordExamEvent` / `GetExamHistory`，
  补 `service_contracts.json` 并复核。
- 数据：v1 不建表；可选 v4.14 只加索引，幂等。
- 宪法对照：服务端权威（§5）、钱只走 `Player.Functions.*`（§5.4）、SQL 参数化/无 `SELECT *`
  （§6）、幂等（ref 唯一）、无 PII 审计（§6）、新事件鉴权（§12.1）、测试先红后绿（§10）。

### 12.2 开关与回滚

- convar `pilot_exam_mode = off | shadow | enforce`（默认建议先 `shadow`，验收后 `enforce`）：
  - `off`：恢复市政厅直接购买与 identity 不要求证据；航校可停。
  - `shadow`：考试可跑、审计可写，但 grant 不强制证据（只记录 would-deny）；用于灰度。
  - `enforce`：市政厅闸门 + identity 证据策略同时生效。
- 回滚：`setr pilot_exam_mode off` → `restart core-identity`、`restart custom-certificates`、
  `restart qb-cityhall`；航校资源可 `stop`/从 boot 移除。
- 数据回滚：v1 无表、无数据迁移；审计行保留（append-only，不影响业务）。
  已发放的 active 资质不回滚（考试通过是有效事实）。
- 旧 quest 退役回滚：恢复 `fxmanifest`/registry 的两行即可；但 exam 闸门仍在，因此旧 quest
  即使恢复也无法直接发照（这正是期望）。

---

## 13. 风险

| 风险 | 概率 | 影响 | 缓解 |
|---|---|---|---|
| lag/desync 导致误判失败 | 中 | 玩家投诉、重复缴费 | 宽松半径/时间窗；服务端采样；失败原因可复核；客服补偿 |
| 机场被其他玩家干扰 | 中 | 考试无法完成 | 路由桶隔离 + 载具锁 + 避开市区航线 |
| 玩家绕过客户端限制 | 低 | 无照飞行 | 官方取车/购机仍服务端校验；客户端 loop 只是体验层 |
| 旧 quest 仍有别的引用 | 中 | 启动报错/任务列表残留 | 退役清单 + 架构测试 + 真机任务列表检查 |
| 管理命令被误伤 | 中 | 管理员无法发证 | issuer allowlist + `/givemelicense` 显式 admin；文档写清 |
| 冷却/次数查询变慢 | 低 | 报名卡顿 | LIMIT 50 + 可选复合索引；数据量小 |
| 重启丢会话 | 中 | 考生白交一次费 | 文案提前说明；后续可上 `identity_exam` 表 |
| 与 S7/S8 冲突 | 低 | 合并冲突 | 文件面隔离；S9 不碰 justice/administration/phone 大改 |

---

## 14. 开放问题 / 未验证

1. 航校资源放 `[custom]` 新资源，还是塞进现有 `custom-quest`？本文推荐独立资源；需要 Hermes 确认
   新资源的 boot/契约成本可以接受。
2. 路线坐标：现有 quest 的 5 环 + Sandy 跑道坐标需要按
   `docs/plan/jobs-content/06-coord-audit.md` 重新校；本文不复制坐标。
3. 报名费金额与退款政策（$1000 不退 vs 只收通过费）需要运营拍板；本文按“报名费不退”设计。
4. 路由桶对手机/车库/组队的影响未真机验证；S9b 前要用测试角色在 bucket 里跑一遍。
5. `GetEntityVelocity`/`GetVehiclePedIsIn` 等服务端 native 的可用性未逐项验证；本文已改为
   “相邻采样坐标差算速度、绑定 netId”的保守方案，施工时再确认。
6. 现有 `pilot_license_exam` 是否已在线上被玩家接过（残留 in_progress 行）需要查
   `player_quests`；退役时需要给这些行一个终止策略（本文建议标记 abandoned + 人工补偿），
   但本环境不操作真库，未验证。
7. 地面驾照考试（`quest_driver_exam.lua`）有同类的 whitelist/不完成缺陷；本文不修，
   建议单独 issue，避免 S9 范围膨胀。

---

## 附：文档闸门说明

- 本文是设计稿，`stage: D`、`status: draft`；不写 `plan_status: 1`，因为该开关要求正文有
  `plan-status` 块并与切片表 ID 对齐，设计稿还没有施工切片。
- 文中所有带反引号的仓内路径均为已存在路径；未来文件的目录结构写在代码块里，避免断链闸门
  把“计划路径”当成“现状路径”。
