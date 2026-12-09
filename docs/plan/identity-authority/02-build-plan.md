---
id: identity-authority-build-plan
type: plan
status: draft
system: identity
owner: hermes
updated: 2026-12-09
review_by: 2027-06-30
stage: D
---

# 施工 brief：身份 / 公职 / 资质（S1–S8）

> 这是 [`docs/plan/identity-authority/01-plan.md`](01-plan.md) 的逐片施工说明。
> 每片一个 worktree、一个 PR、一组验收；**不要跨片合 PR**。
> 目标模型见 [`docs/server-design/14-identity-authority.md`](../../server-design/14-identity-authority.md)。
> 行号会漂，动手前先 `grep` 符号名确认。

---

## S1 — 统一身份真相 + authority_audit

### 目标

建一个 `core-identity` 资源，拥有 office / qualification / audit 三张表与 `Bus.Identity` 服务；
从现有 `job/gang/licences/cert_status` 回填；把身份投影写回 `PlayerData`。
**行为不变**：所有旧判定继续跑，新逻辑只写不判。

### 依赖 / 并行

- 无前置；唯一链头。
- S2/S3/S4 都等 S1 合并。

### 现有文件

- `T-CityLite.base/resources/[qb]/qb-core/server/player.lua`（玩家加载/卸载钩子；`SetJob`/`SetGang` 适配点）
- `T-CityLite.base/resources/[qb]/qb-core/config.lua`（`PlayerDefaults` 的 licences/cert_status）
- `T-CityLite.base/resources/[custom]/custom-career/server/main.lua`（现有 `rank_tier/department/certs` 写入，S1 只读不删）
- `T-CityLite.base/resources/[custom]/custom-certificates/server/main.lua`（现有 cert 状态，S1 只读）
- `T-CityLite.base/tests/fixtures/tcity_schema.sql`
- `T-CityLite.base/tests/architecture/table_owners.json`
- `T-CityLite.base/tests/architecture/test_cross_resource_writes.py`
- `T-CityLite.base/configs/boot.json`
- `T-CityLite.base/configs/modules/core.cfg`

### 新增

- 资源目录 `T-CityLite.base/resources/[system]/core-identity/`：fxmanifest、config、server main/identity/office/qualification/audit/projection/commands。
- 迁移 `v4.10_identity_core.sql`：`identity_office`、`identity_qualification`、`authority_audit`。
- 模块配置 T-CityLite.base/configs/modules/identity.cfg。
- 测试 T-CityLite.base/tests/unit/layer3_business/test_identity_core.py 与 Lua harness。

### 任务

1. **迁移 + 六处登记**：迁移、fixture、`table_owners`（owner 块 + scan 加 `core-identity`）、
   `test_cross_resource_writes.py` 的 `RESOURCE_DIRS`、`identity.cfg`、`boot.json`（放在 `core.cfg` 之后）。
2. **资源骨架**：`core-identity` 依赖 qb-core / core-framework；`Bus.Identity` 注册；
   `identity_authority_mode` convar 默认 `off`。
3. **回填**：`identity_office` 建表但 **0 行**（D8：S1 没有 org/agency/jurisdiction，
   回填会造孤儿权力；office 行由 S6 任命服务写入）；`identity_org` 暂不建（S3）；
   从 `metadata.cert_status` / `metadata.licences` 生成 `identity_qualification`（D9）。
4. **投影**：只写 `PlayerData.metadata.identity`；`metadata.licences`、`cert_status`、
   `PlayerData.job/gang` 仍由 qb-core / custom-certificates 写，S1 **不接管**。
5. **对账**：登录时只比较 qualification（D10；job/gang → office 的对账留给 S6），
   差异写 `authority_audit` 的 `reconcile` 行；只记录，不修正；S1 不跑定时任务。
6. **测试**：迁移幂等、回填行数、投影等价、表 owner、启动 wiring、`off` 模式无行为变化。

### 验收

```bash
cd T-CityLite.base
uv run --with pytest python -m pytest tests/unit/layer3_business/test_identity_core.py -q
uv run --with pytest python -m pytest tests/architecture/test_cross_resource_writes.py tests/architecture/test_fixture_schema.py tests/architecture/test_migration_versions.py -q
python tools/dev/boot_cfg.py --check
```

真机：`ensure core-identity` → 资源列表有它、0 个 SCRIPT ERROR；随机抽 3 个在线角色，
`metadata.identity` 与 `job/licences/cert_status` 一致；`identity_authority_mode=off` 时旧功能不变。

### 反向注入

| 注入 | 期望 |
|---|---|
| 删掉 `ref` 唯一键 | 迁移幂等/重复回填用例红 |
| 回填时把 `held` 写成 `active` 但不映射 | 投影等价用例红 |
| 把 `scan` 里的 `core-identity` 删掉 | 表 owner 覆盖用例红（不是绿） |
| 让投影覆盖 `PlayerData.job` | 旧功能行为变化用例红（S1 不允许） |

### 不做

- 不接管 `SetJob`/`SetGang`。
- 不改 police/justice/certificates 的判定。
- 不删任何旧列。

---

## S2 — `Can()` + 策略表 + 影子模式

### 目标

建 `Can(actor, verb, target, ctx)` 与策略表；先接 5 个代表动词：
`police.arrest`、`police.cite`、`justice.sentence`、`cert.issue`、`document.verify`。
新旧判定并行跑，差异写 DB；行为不变。

### 依赖 / 并行

- 依赖 S1。
- 可与 S3/S4 并行；但 S2 只改 `core-identity` 与 4 个业务资源的 shadow 探针，不要改 S3/S4 的文件。

### 现有文件

- `T-CityLite.base/resources/[custom]/custom-police/server/commands.lua`
- `T-CityLite.base/resources/[custom]/custom-police/server/interactions.lua`
- `T-CityLite.base/resources/[custom]/custom-justice/server/trial.lua`
- `T-CityLite.base/resources/[custom]/custom-certificates/server/main.lua`
- `T-CityLite.base/resources/[custom]/custom-documents/server/main.lua`
- `T-CityLite.base/resources/[qb]/qb-core/server/services/qualification_service.lua`（参考语义，不直接采用 AND 门）

### 新增

- core-identity 的 can.lua、config/policy.lua（verb → requirement）、shadow.lua
- 测试 `test_identity_can.py`、`policy_matrix.lua`

### 任务

1. 定义 `Can()` 返回值 `allow / deny / not_policy` 与错误码（设计稿 §10.3）。
2. 策略表先写 5 个 verb；每条 requirement 用声明式表，不写 if 链。
3. 在 5 个调用点加 shadow 探针：旧判定 + `Can()` 同时算；差异写 `authority_audit`（`kind='shadow'`），
   **不写 PII**，只写 verb/结果/reason/agency/rank。
4. `identity_authority_mode=off|shadow|enforce`；S2 只允许 `off|shadow`。
5. 矩阵测试：每个 verb 的 allow/deny 各至少 2 条；未登记 verb 返回 `not_policy`。
6. 场景脚本：逮捕、开单、判决、发证、查证五条；跑 24h 或 100 次，mismatch 0。

### 验收

```bash
cd T-CityLite.base
uv run --with pytest python -m pytest tests/unit/layer3_business/test_identity_can.py -q
uv run --with pytest python -m pytest tests/architecture/test_net_event_auth.py -q
```

真机：`identity_authority_mode=shadow`；执行 5 条动作 → `authority_audit` 有 shadow 行、mismatch=0；
旧功能结果与 shadow 前一致。

### 反向注入

| 注入 | 期望 |
|---|---|
| 删掉 `office.status='active'` 判断 | 停职警员逮捕用例红 |
| 删掉 `agency` 判断 | FIB 在市区逮捕用例红 |
| 未登记 verb 返回 `allow` | `not_policy` 用例红 |
| shadow 只算新不算旧 | mismatch 用例红 |

### 不做

- 不切换任何 verb 到 `enforce`。
- 不改 client UI；不新增 net event。
- 不接 S6 的全部警种。

---

### S2 落地记录（2026-12-08）

S2 只做影子，不切换任何判定。落地口径：

- 判定入口 `IdentityCore.Can(actor, verb, target, ctx, policy)`，实现在
  `T-CityLite.base/resources/[system]/core-identity/server/can.lua`；策略表在
  `T-CityLite.base/resources/[system]/core-identity/config/policy.lua`，只登记五个 verb，
  未登记 verb 返回 `not_policy`。
- 影子探针 `IdentityShadow.Check` 在
  `T-CityLite.base/resources/[system]/core-identity/server/shadow.lua`：
  `identity_authority_mode=shadow` 时并行计算，差异写 `authority_audit` 的
  `shadow.<verb>` / `info` / `shadow_mismatch` 行（`INSERT IGNORE`，context 不含 PII），
  不改旧结果、失败只打一行日志。
- `identity.cfg` 默认 `shadow`；`off` 一键回退；`enforce` 在 S2 只打 warning 并按
  `shadow` 运行，不改变任何判定。
- 五个 verb 的调用点：`police.arrest`、`police.cite`、`justice.sentence`、`cert.issue`、
  `document.verify`；`/plea` 不接（独立动词 `justice.plea`，S7 处理）。
- 测试：`T-CityLite.base/tests/unit/layer3_business/test_identity_can.py` 与
  `T-CityLite.base/tests/unit/layer3_business/fixtures/identity_can_probe.lua`；
  反向注入覆盖 duty / agency / not_policy / ShadowCompare 四类形状。

---

## S3 — 组织实体 + 多归属

### 目标

把「组织」从 config 映射变成 `identity_org` / `identity_org_member` 实体；支持 1 主 + N 兼职；
资产按 `org_id`；`PlayerData.job/gang` 变成主职投影。

口径修正（D12–D15）：2026-12-08 实测
`T-CityLite.base/resources/[custom]/custom-career/configs.lua` 是
**19 个 job 组织（覆盖 21 个 job 名，lscustoms 有 mechanic / mechanic2 / mechanic3）
+ 6 个帮派组织 = 25 条组织实体**；设计稿里的「25」指组织条数，「21」指 job 名数。
不改 qb-management；成员行由 qb-core 的 `OnJobUpdate` / `OnGangUpdate` 事件镜像。

### 依赖 / 并行

- 依赖 S1；可与 S2/S4 并行。
- 迁移版本预先分配 `v4.11_identity_org.sql`。

### 现有文件

- `T-CityLite.base/resources/[custom]/custom-storage/config.lua`
- `T-CityLite.base/resources/[custom]/custom-storage/server/main.lua`
- `T-CityLite.base/resources/[custom]/custom-industry/server/access.lua`
- `T-CityLite.base/resources/[custom]/custom-industry/config.lua`
- `T-CityLite.base/resources/[qb]/qb-management/server/sv_org.lua`
- `T-CityLite.base/resources/[custom]/custom-career/configs.lua`

### 新增

- 迁移 `v4.11_identity_org.sql`：`identity_org`、`identity_org_member`。
- core-identity 的 org.lua、org_commands.lua。
- 测试 `test_identity_org.py`、`org_membership.lua`。

### 任务

1. 迁移 + fixture + table_owners + cross-resource 登记。
2. 把 19 个 job 组织（覆盖 21 个 job 名）+ 6 个帮派组织 = 25 条 config 组织 1:1 迁入
   `identity_org`；`job_name` / `gang_name` 各自 UNIQUE，多 job 组织（lscustoms）只存规范
   job（jobs[1]），其余 job 由种子里的 `jobs` 列表参与匹配。
3. 回填每个玩家的 `job` → 一条 job 成员；`gang != none` → 一条 gang 成员；`is_primary` 取 job。
   启动时先 upsert 组织种子，再分页扫 `players` 回填成员行。
4. `Identity.GetOrgMembership(src, orgId)` 导出；custom-storage / custom-industry 的访问判定改调它。
   **未命中 / member=false / 服务未就绪一律回退 legacy**，identity 的 deny 不是硬拒绝。
5. **不改 qb-management**：qb-core 仍是 job/gang 唯一写者；identity 只监听
   `QBCore:Server:OnJobUpdate` / `OnGangUpdate` 把变化镜像成成员行（D13）。
6. 投影：`metadata.identity.orgs` = `{ org_id, post, rank, is_primary }`（主职在前）；
   `PlayerData.job` 仍由 qb-core 写，S3 不接管。
7. 测试：多组织、主职唯一、种子不漂移、读者命中/回退、退组织写 left 不删行。

### 验收

```bash
cd T-CityLite.base
uv run --with pytest python -m pytest tests/unit/layer3_business/test_identity_org.py \
    tests/unit/layer3_business/test_identity_core.py -q
uv run --with pytest python -m pytest tests/architecture/test_cross_resource_writes.py \
    tests/architecture/test_fixture_schema.py -q
```

真机：给测试角色加两条组织成员（主职 + 兼职）→ `job` 显示主职、两个组织仓库都能开、
组织金库/产业白名单按 `org_id` 生效；退出兼职后资产仍归组织。

### 反向注入

| 注入 | 期望 |
|---|---|
| 删掉 `active_primary` 唯一键 | 主职唯一用例红（`test_reverse_migration_checker_detects_missing_active_primary_unique`） |
| 删一个 org 种子 | 种子一致性用例红（`test_probe_reverse_injection_missing_seed`） |
| storage 把 identity deny 直接拒绝 | legacy 回退用例红（`test_storage_reverse_injection_identity_deny_breaks_legacy`） |
| industry 把 identity deny 直接拒绝 | legacy 回退用例红（`test_industry_reverse_injection_identity_deny_breaks_legacy`） |

### 不做

- 不做组织创建/解散 UI。
- 不做产业数值/金库逻辑改动。
- 不改 qb-management（hire/fire/rank/transfer 留到后续切片）。
- 不改银行账户模型（只把 owner 从 job 名换成 org_id 的适配留到 S7）。

---

## S4 — 资质/许可统一 + 授予路径修复

> **S4 已拆成两半（2026-12-08）**
>
> - **S4a（#542 前半，wip）**：只修「授予路径」——`custom-certificates` 的 `GrantLicense`
>   拒绝 `suspended/revoked`，`qb-cityhall` 的 `requestId` 改成 状态校验 → 扣费 → 发物 → 授权
>   （任一步失败回滚），`IssueCertificate` 不再忽略状态写入结果。不改存储模型、不建
>   identity qualification 服务。测试：
>   `T-CityLite.base/tests/unit/layer3_business/test_cert_grant_paths.py`。
> - **S4b（#542 剩余，todo）**：本片任务 1、3–7 —— 资质收敛到 `identity_qualification`、
>   skill/permit 目录、`driver` 迁移、执行点接投影。

### 目标

把 `licences` / `cert_status` / `players.certs` / `metadata.qualifications` 收敛为
`identity_qualification`；拆 `skill` / `permit`；修复「先授权后扣费」「吊销可买回」；
`metadata` 只做投影。

### 依赖 / 并行

- 依赖 S1；可与 S2/S3 并行。
- 迁移版本 `v4.12_identity_qualification.sql`（如果 S1 已建表，这里只加 issuer/expiry 索引/约束）。

### 现有文件

- `T-CityLite.base/resources/[custom]/custom-certificates/config.lua`
- `T-CityLite.base/resources/[custom]/custom-certificates/server/main.lua`
- `T-CityLite.base/resources/[custom]/custom-certificates/client/main.lua`
- `T-CityLite.base/resources/[qb]/qb-cityhall/server/main.lua`
- `T-CityLite.base/resources/[custom]/custom-career/server/main.lua`
- `T-CityLite.base/resources/[custom]/custom-documents/server/main.lua`
- `T-CityLite.base/resources/[qb]/qb-garages/server/main.lua`
- `T-CityLite.base/resources/[qb]/qb-shops/server/main.lua`

### 新增

- core-identity 的 qualification.lua、qualification_commands.lua
- 测试 `test_identity_qualification.py`、`qualification_lifecycle.lua`

### 任务

1. 统一写入：`Grant/Revoke/Suspend/Reinstate` 只走 identity service；custom-certificates 变成适配器。
2. **（S4a）** 修 `qb-cityhall`：状态校验 → 先扣费 → 发物 → 授权，任一步失败回滚；
   `GrantLicense` 拒绝 `suspended/revoked`；已 `revoked` 只能走 `reinstate`（带操作者/理由）。
3. 修 `custom-career.AddPlayerCert`：不再直接写 `players.certs`/`licences`；转调 identity。
4. `skill`/`permit` 目录落地（先 `drive.light`、`drive.heavy`、`air.fixed`、`air.rotary`、`weapon`、
   `mining`、`fish`）；`business` 幽灵键删除或登记为未使用。
5. `driver` 迁移：现有玩家 `grandfathered=true`；新角色 `unclaimed`；软执法配置。
6. 执行点：qb-garages / qb-shops / custom-documents 继续读投影；新增 `Can()` 调用只在服务端动作点。
7. 测试：免费证、吊销买回、幂等 ref、过期、补办、投影一致。

### 验收

```bash
cd T-CityLite.base
uv run --with pytest python -m pytest tests/unit/layer3_business/test_identity_qualification.py -q
uv run --with pytest python -m pytest tests/architecture/test_cross_resource_writes.py -q
```

真机：无现金买飞行执照 → 失败且无权限；警察吊销驾照 → 市政厅再买 → 失败；
同 `ref` 发两次 → 只扣一次；过期后 `cert_status` 变 `expired`。

### 反向注入

| 注入 | 期望 |
|---|---|
| `GrantLicense` 允许 `revoked → active` | 吊销买回用例红 |
| 先 grant 后扣费 | 免费证用例红 |
| 幂等键去掉唯一约束 | 重复扣费用例红 |
| 投影仍读 `players.certs` | 投影一致用例红 |

### 不做

- 不做考试系统；v1 复用驾校/任务。
- 不做全部技能；只做 §5.2 的首批。
- 不删 `players.certs` 列（P3 单独 PR）。

### S4b 落地记录（2026-12-09）

S4b 只收资质写路径与执行点，不改公职/司法逻辑：

- 新增 `T-CityLite.base/resources/[system]/core-identity/server/qualification.lua`：
  上半部分纯函数（`NormalizeRef` / `PlanTransition` / `EffectiveStatus` /
  `ProjectLegacyMetadata`），下半部分 DB 服务（`Get` / `List` / `Grant` /
  `Suspend` / `Revoke` / `Reinstate` / `ExpireDue`）。状态机是显式
  `TRANSITIONS` 表；`revoked → active` 只能走 reinstate（新 ref + issuer +
  evidence）；grant 的 `ON DUPLICATE KEY UPDATE` 不修改 ref。
- 过期读时判定：SELECT 用 `IF(expires_at <= NOW(), 'expired', status)`；
  每日 reconcile 调 `ExpireDue()` 把 `active/suspended` 到期行落库，并写一条
  只含计数的 `authority_audit` 汇总。`suspended + 过期` 按 `expired` 处理。
- `Bus.Identity` 增加 `GetQualification` / `ListQualifications` /
  `GrantQualification` / `SuspendQualification` / `RevokeQualification` /
  `ReinstateQualification`；控制台 `identity_qual_list/grant/suspend/revoke/
  reinstate`。
- `metadata.identity` 投影派生 `licences` / `cert_status`；`projection.lua` 是
  唯一写这两个 legacy 键的文件。`custom-certificates` / `custom-career` /
  `custom-quest` / `qb-cityhall` 改为适配器；`players.certs` 停止写入。
- 默认值：新角色 `driver=false` / `cert_status.driver='unclaimed'`；
  StarterItems 删 `driver_license`；`business` 幽灵键从 qb-core 默认值与
  custom-documents 删除。
- 执行点：qb-garages / qb-vehicleshop 地面软执法（unclaimed 放行，
  suspended/revoked/expired 拒绝），航空要求 `air.fixed` / `air.rotary`
  active；qb-shops 武器购买要求 `weapon=active`（unclaimed 拒绝）。
- 闸门：`T-CityLite.base/tests/unit/layer3_business/test_identity_qualification.py`
  + `T-CityLite.base/tests/unit/layer3_business/fixtures/identity_qualification_probe.lua`；
  迁移 `v4.12_identity_qualification.sql` 只加 `(status, expires_at)` 索引。

---

## S5 — 平民技能门禁替换

### 目标

把「只有 miner job 能采矿」这类硬门禁换成 `skill`/`permit` + 配额；
让平民在持证/有技能时能参与已有 loop，而不是先 `/setjob`。

### 依赖 / 并行

- 依赖 S3（org/配额）与 S4（skill/permit）。
- 可与 S6 并行；不要改 police/justice 文件。

### 现有文件

- `T-CityLite.base/resources/[custom]/custom-mining/server/main.lua`
- `T-CityLite.base/resources/[custom]/custom-mining/server/smelter.lua`
- `T-CityLite.base/resources/[custom]/custom-mining/config.lua`
- `T-CityLite.base/resources/[custom]/custom-industry/config.lua`（`mining_co` 白名单）
- `T-CityLite.base/resources/[custom]/custom-quest/server/quest_availability.lua`（标签/许可条件）

### 新增

- core-identity 的 skill_gate.lua（skill + 日配额）
- 测试 `test_identity_skill_gate.py`

### 任务

1. `custom-mining` 的三处 `job.name ~= 'miner'` 改为 `Can(src,'skill.mining')`；
   保留 `mining_co` 组织成员的存储/售价优势。
2. 日配额：每人每日采矿量/冶炼量上限；配额从 DB 派生，不用内存计数器。
3. `custom-industry` 的 `OrgWhitelist` 不再要求 `job.name='miner'`，改为 `org_member`；
   产业金库/设施仍按 `org_id`。
4. 已有 loop（vineyard/hotdog）如果只有标签门禁，改为 `qual` 标签；**不新建玩法**。
5. 新技能（fish/hunt/logging/farming/cooking）只落目录，不接玩法，等对应内容 issue。
6. 测试：无技能拒绝、有技能允许、配额到顶拒绝、org 成员存储/售价、非 org 也能卖但价低。

### 验收

```bash
cd T-CityLite.base
uv run --with pytest python -m pytest tests/unit/layer3_business/test_identity_skill_gate.py -q
```

真机：平民角色（非 miner）持 `skill.mining` → 可采矿；未持技能 → 拒绝；
采满日配额 → 拒绝且提示配额；mining_co 成员仍能用组织仓库/产业设施。

### 反向注入

| 注入 | 期望 |
|---|---|
| 删掉 skill 判断 | 无技能采矿用例红 |
| 配额只存内存 | 重启后配额恢复用例红 |
| 非 org 成员直接进产业仓库 | 资产 ACL 用例红 |

### 不做

- 不新建钓鱼/狩猎/伐木玩法。
- 不改产业数值/周期。
- 不打开「所有人无限采矿」；配额是硬要求。

### S5 落地记录（2026-12-09）

- core：`T-CityLite.base/resources/[system]/core-identity/server/skill_gate.lua`
  提供 `Check` / `Consume` / `Usage` / `BackfillMiners`；`Consume` 的并发不变式是
  `identity_skill_usage` 上一条 `INSERT ... ON DUPLICATE KEY UPDATE`，条件
  `units + VALUES(units) <= limit` 在 SQL 里（不先读后写），affectedRows=0 即超限。
- 配额：`Config.SkillDailyLimits = { ['mining.ore']=300, ['mining.bar']=150 }`，
  convar `mining_daily_ore` / `mining_daily_bar` 覆盖；迁移
  `v4.13_identity_skill_usage.sql`（主键 citizenid + skill_id + day）。
- 回填：`BackfillMiners` 只扫 `job.name='miner'` 且没有 mining 行的角色，
  issuer `migration:s5` / evidence `s5:backfill`；启动时跑一次，控制台
  `identity_skill_backfill` 可重跑；审计 context 只放计数。
- 门禁：`custom-mining` 的采矿/冶炼/配方回调改走 `service_identity_Can`
  （`skill.mining`），产出前 `SkillConsume`；`custom-industry` 的 `mining_co`
  改为 `kind='org'`，identity 明确 deny 不回退 job；cartel 保留 gang 回退。
  identity 服务不可用时保留 S3 的 outage 兼容（配置里显式登记的 legacy `name`）。
- 测试：`test_identity_skill_gate.py` + 两个探针；反向注入覆盖删门禁、
  配额绕过 DB、UPSERT 去掉上限条件、白名单回退 job 四种回归。
- 真机未验：采矿/冶炼产出的实际手感与配额跨重启（DB 派生逻辑已由假 Db 探针覆盖）。

---

## S6 — 公职 office + 安全分支

### 目标

落地 office 模型与 `security` 分支的第一批 agency（LSPD / LSSD / FIB）、rank、jurisdiction、duty；
把 `custom-police` 的服务端权威判定迁到 `Can()`；client 的 `type=='leo'` 只做显示。

### 依赖 / 并行

- 依赖 S2（`Can()`）与 S3（office 绑定 org）。
- 可与 S7 并行；不要改 justice 文件。

### 现有文件

- `T-CityLite.base/resources/[custom]/custom-police/server/commands.lua`
- `T-CityLite.base/resources/[custom]/custom-police/server/interactions.lua`
- `T-CityLite.base/resources/[custom]/custom-police/server/evidence.lua`
- `T-CityLite.base/resources/[custom]/custom-police/server/citations.lua`
- `T-CityLite.base/resources/[custom]/custom-police/server/p0_units.lua`
- `T-CityLite.base/resources/[custom]/custom-police/server/main.lua`
- `T-CityLite.base/resources/[custom]/custom-police/config.lua`
- `T-CityLite.base/resources/[custom]/custom-phone/server/apps/police_mdt.lua`（读投影）

### 新增

- core-identity 的 config/agencies.lua（branch/agency/rank/jurisdiction）
- core-identity 的 office.lua、office_commands.lua
- 测试 `test_identity_office.py`、`office_matrix.lua`

### 任务

1. agency 配置：LSPD（city）、LSSD（county）、FIB（federal）；每家有 rank ladder 与默认 jurisdiction。
2. office 生命周期：appoint/suspend/reinstate/remove/expire；office 必须绑定 agency org。
3. `Can()` 接 `police.arrest`、`police.search`、`police.cite`、`police.impound`、`police.evidence`；
   查 `status/agency/jurisdiction/duty/rank`。
4. 把 custom-police 服务端的 `type=='leo'`/`job.name=='police'` 判定改为 `Can()`；
   client 判定保留为 UI，不参与授权。
5. duty 复用 `police_units` / identity duty；`Can()` 读 duty 状态；法官类不需要 duty。
6. MDT 写操作带 `office_snapshot`（branch/agency/rank/office_id）。
7. 测试：错机关、越辖区、下班、低 rank、停职五类拒绝；法官不受 duty 限制；
   FIB 不能在市区巡逻；县警在 county 内可开单。

### 验收

```bash
cd T-CityLite.base
uv run --with pytest python -m pytest tests/unit/layer3_business/test_identity_office.py -q
uv run --with pytest python -m pytest tests/architecture/test_net_event_auth.py -q
```

真机：`/setoffice <id> <agency> <rank>` 给测试角色 LSPD office；
- 上班 → 可逮捕/开单；
- 下班 → 拒绝；
- 改成 LSSD 且目标在 city → 拒绝越辖区；
- 停职 → 拒绝；
- MDT 动作审计有 office 快照。

### 反向注入

| 注入 | 期望 |
|---|---|
| 删掉 status 判断 | 停职逮捕用例红 |
| 删掉 jurisdiction 判断 | 县警市区开单用例红 |
| 删掉 duty 判断 | 下班逮捕用例红 |
| office 不校验绑定 org | 孤儿权力用例红 |
| client 判定被当授权 | 服务端拒绝用例红 |

### 不做

- 不做 15 个 agency；只做 3 个。
- 不做选举/弹劾。
- 不改 justice；S7 再做。
- 不把 `type='leo'` 全仓删掉；client UI 还需要它。

---

## S7 — 法律 / 行政 / 财政分支

### 目标

让公职头衔有真实动词：法官/检察官/法警、市长预算、treasury 监管、律师 bar。
迁移 `custom-justice` 与市政支出的权限入口。

### 依赖 / 并行

- 依赖 S4（bar 资质）与 S6（office 模型）。
- 可与 S8 并行；不要改 S6 已改的 police 文件。

### 现有文件

- `T-CityLite.base/resources/[custom]/custom-justice/server/trial.lua`
- `T-CityLite.base/resources/[custom]/custom-justice/server/sentence.lua`
- `T-CityLite.base/resources/[custom]/custom-justice/server/prison.lua`
- `T-CityLite.base/resources/[custom]/custom-justice/server/main.lua`
- `T-CityLite.base/resources/[qb]/qb-core/server/services/city_treasury_service.lua`
- `T-CityLite.base/resources/[qb]/qb-management/server/sv_org.lua`
- `T-CityLite.base/resources/[custom]/custom-phone/server/jobboard.lua`

### 新增

- core-identity 的 config/legal.lua、config/administration.lua、config/treasury.lua
- core-identity 的 legal.lua、administration.lua、treasury.lua
- 测试 `test_identity_legal.py`、`test_identity_administration.py`

### 任务

1. 法院/检察院 org + office：judge、magistrate、prosecutor、bailiff；`Can()` 接
   `justice.sentence`、`justice.charge`、`justice.warrant.issue`、`justice.bail`。
2. 律师：`bar` 资质 + 律所 org；`legal.defend` 走 `Can()`，不再只看 `job.name=='lawyer'`。
3. 冲突矩阵：法官 × 检察官/律师禁止；法官任内 bar suspend；银行监管 × 银行雇员禁止。
4. 市长：`city.budget.spend` 走 office + cap + audit；控制台保留 admin 旁路但写审计；
   `city.permit.issue` / `city.appoint` 只做最小实现。
5. treasury：`treasury.audit` 只读；`treasury.rate.set` 只写政策/费率，不改余额；
   银行账户审计读 `bank_accounts`，不提供余额写入口。
6. 审计：所有法律/行政/财政动作写 `authority_audit`，带 office 快照与 reason。
7. 测试：法官判决、检察官起诉、律师辩护、市长超 cap 拒绝、treasury 不能改余额。

### 验收

```bash
cd T-CityLite.base
uv run --with pytest python -m pytest tests/unit/layer3_business/test_identity_legal.py tests/unit/layer3_business/test_identity_administration.py -q
```

真机：法官 office 判决 → 成功；律师无 bar → 不能辩护；市长 spend 超 cap → 拒绝；
treasury 审计只读；`/cityfund spend` 仍可由管理员执行但写审计。

### 反向注入

| 注入 | 期望 |
|---|---|
| 删掉 bar 资质判断 | 无证辩护用例红 |
| 法官 + 律师同时 active | 冲突矩阵用例红 |
| 市长绕过 cap | 预算上限用例红 |
| treasury 直接改余额 | 只读用例红 |
| 法律动作不写 office 快照 | 审计用例红 |

### 不做

- 不做选举/议会/弹劾。
- 不做自动利率调整；只做费率建议/记录。
- 不给公职直接改银行余额的能力。

### S7 落地记录（2026-12-09）

- 配置：`T-CityLite.base/resources/[system]/core-identity/config/legal.lua`
  （court 复用 courthouse job 组织、DA 新建 agency）、
  `T-CityLite.base/resources/[system]/core-identity/config/administration.lua`
  （city job 组织 + `Config.Budget` per_spend=50000 / per_day=200000）、
  `T-CityLite.base/resources/[system]/core-identity/config/treasury.lua`
  （treasury agency）；`Config.QuaidCatalog` 增加 `bar=permit`。
- `Can()`：`ResolveActor` 增加 `orgs`；新增 `affiliation={org_id}` 规则
  （缺 status 视为 active，因为投影只含 active 成员行）；登记 `justice.charge`、
  `justice.warrant.issue`、`justice.bail`、`legal.defend`、`city.budget.spend`、
  `treasury.audit`、`treasury.rate.set`，策略表从 9 → 16 个 verb。
- `T-CityLite.base/resources/[system]/core-identity/server/office.lua`：
  `BackfillCivilOffices()` 启动幂等回填 `job=judge → court`、`job=mayor → city`
  （ref `s7:backfill:<cid>`）；court 任命在 Insert 前自动 suspend `bar`
  （`office:conflict`），无行/已停用视为成功，active 但 suspend 失败返回
  `conflict` 拒绝任命（Q5=A）。
- 法律动作：`T-CityLite.base/resources/[custom]/custom-justice/server/identity_gate.lua`
  把 `Can`/审计收成窄接口；`/trial` 与 `justice:server:startTrial` 的授权改为
  `Can('justice.sentence', {region='state'})`，`lawyerAcceptCase` 改为
  `Can('legal.defend', {qual_id='bar'})`；动作审计经
  `Bus.Identity.RecordLegalAction` 回 core-identity 写 `authority_audit`
  （context 只有 from/to/agency/rank/jurisdiction/amount，citizenid 只进
  `actor_citizenid` 列）。`hasOnlineJudge()` 的 job 检查只保留给 `/plea` 路由。
- 行政：`T-CityLite.base/resources/[system]/core-identity/server/administration.lua`
  的 `Spend` 先 `Can`，再按 `authority_audit` 当日 allow 的 amount 求和做单笔/日
  cap；成功后走 `exports['qb-core']:CityTreasurySpend`（qb-core 只是 `City.Spend`
  的转发，没新增余额写路径），并写 amount + office 快照审计。命令
  `/citybudget spend`、`/citybudget balance`（city office 或 admin）。
  admin `/cityfund` 保持旁路，不写 `authority_audit`，因此不占市长日额度。
- 财政：`T-CityLite.base/resources/[system]/core-identity/server/treasury.lua`
  的 `Audit` 只读（`CityTreasuryBalance` + 近 30 天 `city_treasury_audit` SELECT）；
  `SetRate` 只写 `world_state(region_id='state', state_key='treasury_rate')`
  与审计，0–100 校验，永不写 `bank_accounts`；费率不自动改利息。命令
  `/treasury audit`、`/treasury rate <pct>`。
- 回填/种子：`BackfillAgencies` 的 agency 种子从 2 → 4（lssd/fib/da/treasury）；
  S6 探针同步为 `seeded==4`。
- 测试：`T-CityLite.base/tests/unit/layer3_business/test_identity_legal.py` +
  `T-CityLite.base/tests/unit/layer3_business/test_identity_administration.py`
  （含 `identity_legal_probe.lua` / `identity_administration_probe.lua`）；反向注入
  覆盖删 court×bar suspend、删 affiliation、绕过单笔 cap、treasury 写余额、把
  `/trial` 换回 job 判定、审计 context 塞 citizenid。S6 的
  `T-CityLite.base/tests/unit/layer3_business/test_identity_can.py` 策略 verb 清单
  同步为 16，`test_identity_office.py` 的 mutant 文件集补 S7 配置。

---

## S8 — 投影与客户端

### 目标

让手机/MDT/JobBoard 显示新的身份、公职、资质；显示层只读投影，不做授权。
`PhoneIdentity` 从 `JOB_ROLE` 迁到 `OFFICE_ROLE` + `ORG_ROLE` + `QUAL_ROLE`。

### 依赖 / 并行

- 依赖 S3/S4/S6 的投影字段。
- 可与 S7 并行；只改 phone 与 web。

### 现有文件

- `T-CityLite.base/resources/[custom]/custom-phone/server/core/identity.lua`
- `T-CityLite.base/resources/[custom]/custom-phone/server/faction.lua`
- `T-CityLite.base/resources/[custom]/custom-phone/server/jobboard.lua`
- `T-CityLite.base/resources/[custom]/custom-phone/server/apps/police_mdt.lua`
- `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/PoliceMDT.svelte`
- `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/JobBoard.svelte`
- `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/FactionChannel.svelte`
- `T-CityLite.base/resources/[custom]/custom-phone/web/AGENTS.md`

### 新增

- phone 侧身份卡组件/字段（v1 复用现有页面，不新开 App）。
- 测试 `T-CityLite.base/resources/[custom]/custom-phone/web/tests/nui/` 下的身份投影用例。

### 任务

1. `PhoneIdentity.From` 读 `identity.class / office / orgs / quals`；保留 legacy `job_name` 回退。
2. `JOB_ROLE` 改为 `OFFICE_ROLE` + `ORG_ROLE`；`primary_role` 仍返回一个显示角色。
3. JobBoard 的 `mayor` 判定改为 office 投影（`branch=administration` + `agency=city`）。
4. MDT 显示 `office_snapshot`（branch/agency/rank/office_id）；写操作仍由服务端 `Can()` 判。
5. 身份卡显示：class、主职、office（如有）、资质摘要（只读）。
6. `npm run build` 更新 `html/` 产物；跑 NUI 测试。
7. 测试：无 office 的平民、单 office、法官 + bar、离职 org、legacy 回退、nil 安全。

### 验收

```bash
cd T-CityLite.base/resources/[custom]/custom-phone/web
node tests/nui/run.mjs
npx svelte-check --tsconfig ./tsconfig.app.json
npm run build
```

真机：手机身份卡显示 class/office/qual；JobBoard 只有 administration office 能发招聘；
MDT 显示 office 快照；把 office suspend 后刷新，显示即时变化；无 SCRIPT ERROR。

### 反向注入

| 注入 | 期望 |
|---|---|
| 删除 legacy 回退 | 老角色 nil 用例红 |
| 把手机 role 当授权 | 服务端拒绝用例红 |
| office 投影缺字段 | 渲染 nil 用例红 |
| JobBoard 只看 `job_name` | 市长 office 用例红 |

### 不做

- 不做新 App / 大改版。
- 不在 NUI 里做权限判定。
- 不改服务端权威逻辑。

---

## 并行与收口

| 阶段 | 可并行 | 必须串行 |
|---|---|---|
| S1 合并后 | S2、S3、S4 | 迁移版本号预先分配 |
| S2/S3/S4 合并后 | S5、S6 | S5 等 S3+S4；S6 等 S2+S3 |
| S6 合并后 | S7、S8 | S7 等 S4+S6；S8 等 S3+S4+S6 |

收口顺序：先合「改公共件多」的片（S1/S2），再合业务片（S3/S4），最后 S5–S8。
每片合并前跑 01-plan §5 的 12 条验收；全量 `tests/architecture` 由 Hermes 在合并前跑一次，
不要让每个切片都反复跑六分钟套件。
