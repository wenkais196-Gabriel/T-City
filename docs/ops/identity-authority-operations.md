---
id: ops-identity-authority
type: runbook
status: active
system: identity
owner: hermes
updated: 2026-12-09
review_by: 2027-06-30
---

# 身份 / 公职 / 资质 — 运维手册

> 适用：`core-identity`、`custom-certificates`、`custom-career`、`qb-cityhall`、`qb-garages`、
> `qb-shops`、`qb-vehicleshop`、`custom-industry`。设计见
> [`../server-design/14-identity-authority.md`](../server-design/14-identity-authority.md)，
> 路线见 [`../plan/identity-authority/01-plan.md`](../plan/identity-authority/01-plan.md)。

## 1. 一句话状态

```bash
cd T-CityLite.base
python ../tools/dev/fivem_console.py "identity_status"
python ../tools/dev/db_query.py "SELECT verb,COUNT(*) c FROM authority_audit GROUP BY verb"
```

期望：`Bus identity (23 methods)`、`identity_qualification` 行数稳定、`authority_audit` 有 backfill/reconcile 记录。

## 2. 数据模型

| 表 | 作用 | 唯一键 |
|---|---|---|
| `identity_office` | 公职任职（S6 才写；S1 保持 0 行） | `ref`；`(citizenid, active_branch)` |
| `identity_qualification` | 资质/许可唯一真相 | `ref`；`(citizenid, qual_id)` |
| `identity_org` | 组织实体（S3） | `org_id`；`job_name`/`gang_name` |
| `identity_org_member` | 多归属成员行 | `ref`；`(org_id, citizenid)`；`(citizenid, active_primary)` |
| `authority_audit` | 审计（context 只放计数/枚举） | `ref` |
| `identity_skill_usage` | S5 日配额（按产出单位） | `(citizenid, skill_id, day)` |

**投影**：`metadata.identity = { version, class, office, orgs, quals, licences, cert_status, updated_at }`。
`licences` / `cert_status` 是 legacy 兼容派生，**唯一写者**是 `core-identity`；其他资源不得直接写。

## 3. 状态机（qualification）

| 当前 \ 动作 | grant | suspend | revoke | reinstate | expire |
|---|---|---|---|---|---|
| 无行 | insert active | reject | reject | reject | noop |
| active | noop | suspended | revoked | noop | expired |
| suspended | reject（use_reinstate） | noop | revoked | active（新 ref+evidence） | expired |
| revoked | reject（use_reinstate） | reject | noop | active（新 ref+evidence） | noop |
| expired | reject（use_reinstate） | reject | reject | active（新 ref+evidence） | noop |

- `ref` 幂等：同 ref 同目标 → `duplicate`；同 ref 不同目标 → `ref_conflict`。
- 过期：读时用 DB `NOW()` 判定；每日 reconcile 落 `expired`；`suspended + 过期` 一律按 `expired`。
- 审计：`authority_audit.context_json` 只放 `from/to/qual_id`，不放 citizenid/姓名/车牌。

## 4. 控制台命令（RCON / `fivem_console.py`）

| 命令 | 用途 |
|---|---|
| `identity_backfill` | 重跑 legacy → qualification 回填（幂等） |
| `identity_status [cid]` | 汇总/单角色状态 |
| `identity_qual_list <cid>` | 列出资质（时间/issuer/ref） |
| `identity_qual_grant <cid> <qual> <issuer> [ref] [expires]` | 授予；`expires` 用 `"YYYY-MM-DD HH:MM:SS"` |
| `identity_qual_suspend/revoke <cid> <qual> <issuer> [reason]` | 暂停/吊销 |
| `identity_qual_reinstate <cid> <qual> <issuer> [reason]` | 恢复（自动生成新 ref） |
| `identity_org_list <cid>` | 组织成员 |
| `identity_org_add/remove <cid> <org> ...` | 成员维护（S3） |
| `identity_skill_backfill` | S5：给现有 `miner` job 补 `mining` 资质（幂等） |
| `identity_office_list <cid>` | S6：列出公职（agency/rank/status/jurisdiction/ref） |
| `identity_office_appoint <cid> <agency> <rank> [jurisdiction] [expires] [ref]` | S6：任命；agency=lspd/lssd/fib，rank 必须在该机关 ladder |
| `identity_office_suspend <office_id> <reason>` | S6：停职 |
| `identity_office_reinstate <office_id> <ref> <reason>` | S6：恢复，必须新 ref |
| `identity_office_remove <office_id> <reason>` | S6：免职（不可逆；再任必须新 ref） |
| `setoffice <cid\|playerId> <agency> <rank>` | S6：任命的简写（rank 支持大小写/下划线归一） |
| `/flighttest` / `/flighttest cancel` | S9：航校报名/中止（玩家命令，服务端校验距离与资质） |

S7 的 S7 agency（court/da/city/treasury）也用上面两条命令任命：

```text
identity_office_appoint <cid> court Judge            # 法官；Magistrate=rank 2
identity_office_appoint <cid> da ADA                  # 检察官（agency org）
identity_office_appoint <cid> city Mayor              # 市长（cityhall job）
identity_office_appoint <cid> treasury Director       # 财政 Director=rank 2
identity_qual_grant <cid> bar <issuer>                # 律师资格（S7 不做发证 UI）
```

游戏内命令（注册为 `user`，服务端 `Can()` 判定，不靠 UI 隐藏）：

| 命令 | 用途 |
|---|---|
| `/citybudget spend <amount> <reason>` | 市长支出；单笔 >$50k / 当日累计 >$200k 拒绝 |
| `/citybudget balance` | city office 或 admin 只读市政余额 |
| `/treasury audit` | treasury office 只读余额 + 近 30 天流水摘要 |
| `/treasury rate <pct>` | Director+ 写 `world_state`（`region_id='state'`、`state_key='treasury_rate'`）；0–100，不改利息/余额 |

示例：

```bash
python tools/dev/fivem_console.py "identity_qual_list DXI50064"
python tools/dev/fivem_console.py "identity_qual_grant DXI50064 mining hermes-test"
python tools/dev/fivem_console.py "identity_qual_revoke DXI50064 drive.light hermes-test"
python tools/dev/fivem_console.py "setoffice DXI50064 lspd Sergeant"
python tools/dev/fivem_console.py "identity_office_list DXI50064"
```

> 控制台 `identity_qual_revoke` **不会**移除背包里的实体驾照卡（它直连 identity 服务）；
> 游戏内警察吊销走 `custom-certificates.RevokeLicense`，会同时收卡。测试时别把两者混为一谈。

## 5. 各资源读什么（门禁矩阵）

| 资源 | 读法 | 行为 |
|---|---|---|
| `qb-garages` | `metadata.identity.quals`（无投影回退 legacy） | 地面 unclaimed 放行；suspended/revoked/expired 拒绝；航空 `air.fixed/air.rotary` active |
| `qb-vehicleshop` | 同上 | 购车/分期同 garage；unclaimed 地面放行 |
| `qb-shops` | 同上 | 武器必须 `weapon=active`；unclaimed 拒绝 |
| `qb-inventory`（attemptPurchase） | 同上 | 购买回包复验 requiredLicense（关掉吊销后仍可买） |
| `custom-certificates` | 投影优先，无投影回退 legacy | 只做适配器；写走 identity |
| `custom-career` | `ListQualifications` | `certs` 由 identity 派生，不再写 `players.certs` |
| `custom-documents` | 投影 | 证件查验；`business` 已删除 |
| `custom-storage` / `custom-industry` | `GetOrgMembership` | 先 identity，未命中/出错回退 legacy（S5 起 mining_co 严格 org） |
| `custom-justice`（trial） | `service_identity_Can('justice.sentence')` | court office rank>=Magistrate；state 辖区；不打卡 |
| `custom-justice`（律师接案） | `service_identity_Can('legal.defend')` | `bar=active` + `lawfirm` active 成员；job='lawyer' 只做显示 |
| `core-identity`（市长预算） | `Can('city.budget.spend')` | city office rank>=Mayor；cap + `CityTreasurySpend` + 审计 |
| `core-identity`（财政） | `Can('treasury.audit' / 'treasury.rate.set')` | audit 只读；rate 只写 world_state + 审计 |

## 5.1 手机「市政厅」App

- 入口：手机桌面 **市政厅 🏛️**（服务端 `PhoneApps` 下发，所有玩家可见）。
- 数据：`snapshot` 只认 source；身份/组织来自 `custom-career`，类别/资质来自 `metadata.identity`，
  明细来自 `identity_qualification`；`ref` 只显示后 6 位。
- 页面：身份卡 / 执照与许可 / 签发记录；状态 chip：有效/暂停/吊销/过期。
- 只读：没有申领、支付、写库；申领仍走市政厅实体交互。
- 排查：手机打不开 → 看 `custom-phone` 三条自检（`[nui-ready]`、`[probe] code=ok`、`[diag] break=none`）；
  App 显示 `identity_unavailable` → 检查 `core-identity` 是否启动/投影是否为空（§8.1）。

## 5.2 航校飞行考试（S9）

- 入口：LSIA 3 号机库航校 `/flighttest`（距报名点 10m 内）；`/flighttest cancel` 中止。
- 前置：pilot 必须 `unclaimed`；报名费 $1000 cash；held/revoked/suspended/expired 不走考试，分别补卡/恢复。
- 流程：系统生成 `mammatus` + 独立 routing bucket → 3 个检查点 → Sandy 降落；服务端 1s 采样判定，客户端只画 HUD。
- 通过：`GrantLicense('pilot','exam:flight','exam:<id>',nil,'exam:<id>:<cid尾6>')`；失败/断线/取消自动删车、清 bucket。
- 开关：`pilot_exam_required` 默认 0；真机飞通后再切 1。切 1 后首次市政厅买 pilot 会被拒并提示去航校；held 补卡不受影响。
- 排查：`too_far` 去 LSIA；`vehicle_lost` 必须全程在教练机驾驶位；`exam_active` 先 cancel；`grant_failed` 看 core-identity 资质/证据。

## 6. 迁移与回滚

| 版本 | 内容 |
|---|---|
| `v4.10` | identity_office / identity_qualification / authority_audit + 回填 |
| `v4.11` | identity_org / identity_org_member + 种子/成员回填 |
| `v4.12` | `(status, expires_at)` 索引 |
| `v4.13` | `identity_skill_usage`（S5） |

- 全部只 `CREATE TABLE/INDEX IF NOT EXISTS`；可连跑两次。
- 回滚行为：`set identity_authority_mode "off"`（重启 `core-identity`）；数据表保留，不删。
- **不要**手工删 `identity_qualification` 行来“重置”；先停服，或走 `identity_qual_*` 状态机。

## 7. 启动与真机检查

```bash
# 仓库根
.\start.cmd                 # Docker → MariaDB → FXServer
python tools/dev/fivem_console.py "identity_status"
```

起服日志应有：

```text
[bus] 📦 Service registered: identity (23 methods)
[core-identity] 组织种子：写入 25，失败 0
[core-identity] 成员回填：角色 N，写入 M，失败 0
[core-identity] agency 种子：写入 4，失败 0
[core-identity] office 回填：角色 N，police N，新任命 N，跳过 0，失败 0
[core-identity] 法律/行政 office 回填：角色 N，候选 N，新任命 N，跳过 0，失败 0
[core-identity] 回填完成：角色 N，资质 M，新写入 0，失败 0
```

> `agency 种子` 的 4 = lssd / fib / da / treasury；court 与 city 是 job 组织，
> 不在 agency 种子里（复用 S3 的 courthouse / cityhall）。

`0 SCRIPT ERROR`；玩家在线时 `metadata.identity` 必须非空（见 §8.1）。

## 8. 故障排查

### 8.1 在线玩家 `metadata.identity` 为空

**症状**：手机/门禁走 legacy；`GetMetaData('identity')` 返回 `{}`。
**根因**：qb-core 跨资源的 `SetMetaData` 是 callable table；旧守卫判 `function` → `no_setmetadata`；
或 `ApplyOrgProjection` 用本地 `PlayerData` 快照二次写，把 quals 覆盖成只剩 orgs。
**已修**：PR #628；`core-identity` 重启后 3 秒会补跑 `EnsurePlayer`。若仍空，检查是否还有别的资源在写 `metadata.identity`（只允许 projection.lua）。

### 8.2 组织种子首启 `失败 1`

并发启动时 `Db.Update` 可能瞬时失败；第二次起服恢复 25/0，行已在则无损失。不要改迁移。

### 8.3 车库取不出飞机/车辆

- `player_vehicles.mods` 为 NULL → `json.decode` 报错，回调中断。补 `mods='{}'`。
- 车库类型/资质：航空只认 `air.fixed/air.rotary`；`Air Depot` 是**扣押场**（图标 68），不是机库。
- 载具交易目前把成交车写进 `pillboxgarage`（所有类型）；飞机需手工/后续修复改到 `intairport`。

### 8.4 市政厅买证失败

- `suspended/revoked` 在扣费前拒绝（`license_*_use_reinstate`）。
- 授权失败会退物 + 退款；看控制台 `[qb-cityhall] requestId failed item=... reason=...`。
- 已持有实体卡时只补办，不再调 grant。

### 8.5 武器店吊销后还能买

购买回包必须复验 `requiredLicense`（S4b 已修 `qb-inventory`）；若复现，检查 `SetupShopItems` 是否仍丢 `requiredLicense`。

### 8.6 采矿/冶炼配额到顶后仍能产出

**已修**（PR #638）：`ON DUPLICATE KEY UPDATE` 在 no-op 时驱动可能返回 affectedRows=1，
旧实现把超限误判成功。现在必须看到 `identity_skill_usage.units` 停在上限且反馈
`daily_limit`；若仍能产出，检查 `SkillConsume` 是否被改回单条 UPSERT。

### 8.7 市政厅 App 与 career 证书不一致

- App 的 `quals` 以 `metadata.identity` 为准，`records` 以 `identity_qualification` 为准；
  career `certs` 只是 identity 的映射（不再写 `players.certs`）。
- 若 App 有记录但 career 没有，检查 `ListQualifications` 的 status 是否 active；
  career 只展示 active。

### 8.8 警察动作被拒（office/jurisdiction/duty）

按 reason 查：

| reason | 含义 | 检查 |
|---|---|---|
| `no_office` | 没有 active office，或投影缺失/removed/expired | `identity_office_list <cid>`；重启后登录一次补投影 |
| `office_suspended` | 停职 | `identity_office_reinstate <office_id> <new_ref> <reason>` |
| `out_of_jurisdiction` | 目标地点不在 office 辖区 | LSPD=city、LSSD=county；FIB 需 federal |
| `unknown_region` | 服务端拿不到目标/角色坐标 | 目标离线或坐标异常；检查 `PolicePolicy.RegionFor` |
| `off_duty` | `police_units` 是 `off_duty` 且 job.onduty=false | 先打卡；LSSD/FIB 也走 `police_units` |
| `rank_too_low` / `unknown_rank` | rank 低于 verb 下限 / rank_name 不在 ladder | 用 `identity_office_appoint` 重新任命正确 rank |
| `no_affiliation` | actor 不在规则要求的组织（`legal.defend` 的 `lawfirm`） | 查 `identity_org_list <cid>`；律师需要 lawfirm active 成员 |
| `qual_missing` / `qual_suspended` | 缺 `bar` 资质 / 资质被停 | `identity_qual_grant <cid> bar <issuer>`；停职后走 `identity_qual_reinstate` |
| `no_legal_basis` | FIB 没有 `ctx.legal_basis='federal'` | S6 预期；S7 仍未建联邦罪名表 |

> S6 起五个 police verb（arrest/cite/search/impound/evidence）由 `Can()` enforce；
> S7 起 `justice.sentence` / `legal.defend` / `city.budget.spend` / `treasury.*`
> 也由 `Can()` enforce，不再受 `identity_authority_mode=shadow` 控制；
> `not_policy` 也是拒绝。

## 9. 测试

```bash
cd T-CityLite.base
uv run --with pytest python -m pytest tests/unit/layer3_business/test_identity_*.py tests/unit/layer3_business/test_cert_grant_paths.py tests/unit/layer3_business/test_inventory_guards.py -q
uv run --with pytest python -m pytest tests/architecture -q
```

真机清单：`D:\桌面\T-City-实机测试清单.md`（S1–S5 + S8a）。手机 App：issue #629；S5：issue #543。

## 10. 已知限制 / 后续

- 手机「市政厅」App（#629，已合并）：身份卡、执照、签发记录；只读。
- S5 平民技能门禁（#543，已合并）：`mining` 技能 + 日配额；现有 miner 已在启动时一次性回填。
- `players.certs` 列保留到 P3；手机/quest 不再以它为权威。
- `identity_office` 由 S6 任命服务写入；回填给 `job=police` 建 LSPD office，
  S7 起还给 `job=judge` 建 court、`job=mayor` 建 city（ref `s7:backfill:<cid>`）。
- S7 律师只做门禁：没有发证 UI，`bar` 先走控制台 `identity_qual_grant`。
- S7 市长预算 cap 是 `Config.Budget`（单笔 $50k / 日 $200k）；admin `/cityfund`
  是旁路，只写 `city_treasury_audit`，**不占**市长日额度、也不写 `authority_audit`。
- S7 的 `treasury_rate` 只是政策值：不自动改利息、不改任何账户余额；消费方接
  利息/贷款模型时再扩语义。
- S7 法官任命会自动 suspend `bar`；免职/卸任后**不会自动恢复**，由发证机关手工
  `identity_qual_reinstate`。
