---
id: server-design-14-identity-authority
type: spec
status: draft
system: identity
owner: hermes
updated: 2026-12-09
review_by: 2027-06-30
tracks: [qb-core, custom-career, custom-certificates, custom-storage, custom-police, custom-justice]
source_of_truth: true
topic: identity-authority-qualification
---

# 14 — 身份、公职与资质（Identity / Office / Qualification）

> **一句话**：把「我是谁」从「我能做什么」里拆出来。身份只提供事实，权限由**动词**决定；
> 职业降级为「雇佣关系 / 岗位」，公职用 `branch / agency / rank / jurisdiction` 表达，
> 资质拆成 `skill`（会不会）与 `permit`（允不允许），实体证件只是投影。
>
> 本文只定结构、契约与顺序，不写玩法细节；施工切片见
> [`docs/plan/identity-authority/01-plan.md`](../plan/identity-authority/01-plan.md) 与
> [`docs/plan/identity-authority/02-build-plan.md`](../plan/identity-authority/02-build-plan.md)。
> 选型证据见 [`docs/research/2026-12-identity-refactor-vs-projection.md`](../research/2026-12-identity-refactor-vs-projection.md)。

---

## 0. 结论先讲

| # | 结论 | 依据 |
|---|---|---|
| 1 | **权限的粒度是动词，不是身份。** 身份只提供事实；`Can(actor, verb, target, context)` 才是判定入口 | 今天 83 处 `type == 'leo'`、约 95 处按 `job.name` 判断、219 处 `onduty` 引用；同一「执法权」有四种写法 |
| 2 | **职业不删，降级为 `affiliation.post`。** 工资、老板菜单、仓库、车库、银行账户继续用 `job`，但新权限不读它 | 284 处 `PlayerData.job` 引用分布在 35 个资源；删它是重写，不是简化 |
| 3 | **公职用四维表达，不要一个机关一个 job。** `branch / agency / rank / jurisdiction` | 一个 agency 一个 job 会把配置同步从 3 份涨到 7–8 份 |
| 4 | **资质拆成 `skill` 与 `permit`，实体卡只是投影。** 权威在 DB，不在 item 的 `info` 里 | 今天 `licences` 布尔 + `cert_status` 枚举双写，且没有 issuer / expiry / 审计 |
| 5 | **先统一真相，再加维度。** 同一概念现在有 5 套存储、1 个死列、1 个显示投影 | 见 §1；不先收敛，新模型只会变成第六套 |
| 6 | **投影先行、逐步重构。** 不是大爆炸重写，也不是只做只读投影 | 选型报告加权得分：大爆炸 2.75、纯投影 3.55、渐进重构 4.08（满分 5） |

---

## 1. 现状事实（2026-12-06 实测）

> 基线：`origin/master` @ `7afa2f19`。数字会随代码漂移，引用前先跑 §1.5 的命令复核。

### 1.1 一个概念，多份存储

| 概念 | 位置 | 写入方 | 消费方 | 状态 |
|---|---|---|---|---|
| 岗位 / 组织 / 工资 | `players.job` JSON | qb-core `SetJob`、qb-management、qb-cityhall | 35 个资源、284 处引用 | 真在用，同时被当权限令牌 |
| 帮派 | `players.gang` JSON | `SetGang`、帮派菜单 | cartel / crime / storage / phone | 真在用，与 job 不互斥 |
| career 派生 | `players.rank_tier/department/district/certs` | custom-career 直接 UPDATE | career / phone / quests | 在用，但直写 SQL、无审计 |
| permit 布尔 | `metadata.licences` | custom-certificates、custom-career | garages / shops / quest / aircraft | 在用，legacy 投影 |
| permit 状态 | `metadata.cert_status` | custom-certificates、cityhall、police | documents / cityhall / ambulance | 在用，与布尔双写 |
| qualifications | `metadata.qualifications` + qb-core `QualificationService` | **无写入方** | **无调用方** | 休眠 |
| 死列 | `players.qualifications` | 无 | 无 | 死存储 |
| 手机 role | `PhoneIdentity.JOB_ROLE` | 派生 | NUI / faction / jobboard | 仅显示投影 |

关键代码位置（行号会漂，符号名更稳）：

- `T-CityLite.base/resources/[qb]/qb-core/server/player.lua`：`SetJob` 在第 198 行，`SetGang` 在第 245 行。
- `T-CityLite.base/resources/[qb]/qb-core/config.lua`：`licences` 在第 87 行，`cert_status` 在第 95 行，`qualifications` 在第 104 行左右。
- `T-CityLite.base/resources/[custom]/custom-career/server/main.lua`：`rank_tier` 直写在第 54 行，`department` 在第 436 行，`district` 在第 447 行，`certs` 在第 466 行。
- `T-CityLite.base/tests/fixtures/tcity_schema.sql`：`players.qualifications` 列在第 638 行，`players.certs` 列在第 646 行。
- `T-CityLite.base/tests/architecture/table_owners.json`：第 142–145 行已把「职业系统直接 UPDATE players」登记为技术债。

### 1.2 判定写法与规模

| 指标 | 实测 | 命令 |
|---|---|---|
| `PlayerData.job` 引用 | 284 处 / 35 个资源 | `grep -rn --include=*.lua "PlayerData\.job" resources \| wc -l` |
| `type == 'leo'` / `type ~= 'leo'` | 83 处 | `grep -rn --include=*.lua "type == 'leo'\|type ~= 'leo'" resources \| wc -l` |
| 按 `job.name` 判断 | 约 95 处 | 按资源汇总后求和 |
| `onduty` 引用 | 219 处 | `grep -rn --include=*.lua "onduty" resources \| wc -l` |
| `CheckTrinityAccess` 调用点 | **0** | `grep -rn "CheckTrinityAccess" resources \| wc -l` |
| `AddPlayerCert` / `RemovePlayerCert` 调用点 | **0** | 同上 |
| 职业数 | 22 | `grep -cP "^\t[a-z_0-9]+ = \{" .../jobs.lua` |
| 帮派数 | 7（含 `none`） | `grep -cP "^    [a-z_0-9]+ = \{" .../gangs.lua` |
| 组织数 | 25（19 职业 + 6 帮派） | `grep -cP "^    [a-z_0-9]+ = \{" .../custom-storage/config.lua` |
| 证书类型 | 5 | `driver / pilot / boat / heavy / weapon` |

`QualificationService` 已经实现了 `HasQual`、`HasAnyQual`、`HasAllQuals`、`EvaluateTrinityAccess`，
但全仓没有任何调用方；它的语义是 `job + rank + qualifications` 的 **AND** 门，不认动词、目标、辖区。

### 1.3 公职权力实际落在哪里

| 角色 | 今天能做什么 | 不能做什么 | 证据 |
|---|---|---|---|
| 警察 `police` | 逮捕、搜查、开单、扣车、取证、发证（grade ≥ 2）、分部门/辖区（grade ≥ 3） | 没有机关隔离、没有辖区校验、没有县/联邦/军队 | `T-CityLite.base/resources/[custom]/custom-police/server/commands.lua` 第 32 / 109 / 135 行 |
| 法官 `judge` | 庭审判决；也能发/吊销证书 | 没有检察官、法警、法庭书记；判罚与执行链不完整 | `T-CityLite.base/resources/[custom]/custom-justice/server/trial.lua` 第 216 / 308 行 |
| 律师 `lawyer` | 只在庭审里做辩护，减刑 | 没有 `lawyerpass` 发放方；没有律所归属；没有 bar 资质 | `T-CityLite.base/resources/[custom]/custom-documents/config.lua` 第 65 行；物品无发放方 |
| 市长 `mayor` | 手机 JobBoard 发帖 | `/cityfund spend` 仅管理员；没有预算、许可、任命权 | `T-CityLite.base/resources/[custom]/custom-phone/server/jobboard.lua` 第 106 行；`T-CityLite.base/resources/[qb]/qb-core/server/services/city_treasury_service.lua` 第 428 行 |
| 银行 | 银行账户按 job/gang 开；市政账户有 Deposit/Spend | 没有银行职员身份、没有审计/利率/审批动词 | `qb-banking`、`city_treasury_service.lua` |
| 其他机关 | 不存在 | FIB / IAA / 军队 / 海岸警备 / 县警 / 检察官 / 法警 | 无 job、无 org、无 office |

`district` 字段只存储、只做任务标签匹配；警察的 `Config.Districts` 只有展示用途，不参与任何动词判定。
`job` 与 `gang` 可以并存；`custom-career.RoleOf` 先判 gang，所以「警察 + 帮派」在标签系统里会变成
`gang_member`，而 `mayor` 在标签系统里算 `civilian`。

### 1.4 证书：5 类、4 态、三个可利用缺口

- 类型：`driver`、`pilot`、`boat`、`heavy`、`weapon`；状态：`unclaimed / held / suspended / revoked`。
- `driver` 默认 `true`（`PlayerDefaults.licences` 与 `cert_status`），所以「人人有驾照」。
- `business` 键存在于默认 `licences` / `cert_status`，但没有证书类型、没有物品、没有消费方——幽灵键。
- `CanDriveVehicleClass` 只对航空器（class 15/16）真校验；其他需要执照的载具类别直接 `return true`。
- 服务端执行点只有三处：qb-garages 取车校验 `metadata.licences`、qb-shops 买枪校验 `weapon`、
  quest 的 `min_license` 走 `HasLicense`。客户端 export 只用于 UI/便利。
- **缺口 1**：市政厅先 `GrantLicense` 再 `RemoveMoney`；扣费失败不回滚，没钱也能拿到飞行执照。
- **缺口 2**：`GrantLicense` 只拒绝 `held`，不拒绝 `suspended/revoked`；吊销后可以现金买回。
- **缺口 3**：`driver = true` 默认值让「驾照」从一开始就没有门槛；且 `players.certs` 与
  `metadata.qualifications` 都没有有效写入方。

### 1.5 复核命令

```bash
cd T-CityLite.base

grep -rn --include=*.lua "PlayerData\.job" resources | wc -l
grep -rn --include=*.lua "type == 'leo'\|type ~= 'leo'" resources | wc -l
grep -rn --include=*.lua "onduty" resources | wc -l

for s in CheckTrinityAccess HasQual AddPlayerCert PlayerMatchesTags; do
  printf '%-22s %s\n' "$s" "$(grep -rn --include=*.lua "$s" resources | wc -l)"
done

grep -rn "HasLicense\|CanDriveVehicleClass\|requiredLicense\|GrantLicense" resources | head -60

cd ..
python tools/dev/db_query.py "SELECT COUNT(*), SUM(rank_tier IS NOT NULL), SUM(certs IS NOT NULL), SUM(qualifications IS NOT NULL), SUM(JSON_EXTRACT(metadata,'\$.qualifications') IS NOT NULL) FROM players"
```

---

## 2. 设计原则（不可协商）

1. **单一权威**：每个事实只有一个写入方；授予/吊销/过期/发证人是**记录**，不是布尔。
2. **动词粒度**：权限判断只在 `Can(actor, verb, target, context)` 里；资源不自己解释身份。
3. **公职白名单，平民黑名单**：公职默认拒绝、逐项授权；平民默认允许、显式禁止。
4. **服务端执行**：NUI / 手机 role / 客户端 export 只是投影；门禁在动作发生点重新判。
5. **头衔必须带动词**：先定义这个 office 能做什么（预算/许可/任命/审计/判决），再发头衔。
6. **office 必须绑定 org**：组织成员资格被撤销时，office 自动 suspend；不能留孤儿权力。
7. **每分支最多一个 active office**：法官不能同时当检察官/辩护律师；银行监管不能同时是银行雇员。
8. **审计快照**：公职动作写 `actor_citizenid` 的同时，快照当时的 `office_id / branch / agency / rank`。
9. **兼容投影单向**：`PlayerData.job`、`metadata.licences` 由新服务派生；上游只能读，不能反向写。
10. **先红后绿**：每个门禁都要有一条「删掉判断 → 用例必须红」的反向注入。

---

## 3. 模型总览

```
角色
├─ class: civilian | public_office
├─ affiliation[]: org_id + post + rank + status      ← 原 job，可多个
├─ office: branch + agency + rank + jurisdiction + status
├─ qualification[]: kind(skill|permit) + level + status + issuer + expires_at
└─ duty: on/off shift                                ← 短时状态，不进资质表
```

四个轴各回答一个问题，不要互相兼职：

| 问题 | 归属层 | 例子 |
|---|---|---|
| 我能进这栋楼、拿这把枪、用这个仓库吗？ | **affiliation**（资产 ACL） | LSPD 成员进警局军械库；律所成员进律所仓库 |
| 我能对别人行使强制力/法律权力吗？ | **office** | 逮捕、搜查、起诉、判决、查账、预算 |
| 我会这门手艺/能操作这类载具吗？ | **qualification** | 开飞机、开重卡、采矿、钓鱼、辩护、急救 |
| 我拿多少工资、谁是我老板？ | **affiliation.post** | 警员/警佐/警监；矿工/司机/技师 |
| 我现在上不上班？ | **duty** | 警察执勤才能逮捕；法官不需要打卡 |

### 3.1 三个概念的定义

| 概念 | 定义 | 不是什么 |
|---|---|---|
| **affiliation** | 玩家与一个组织的成员关系；决定资产、工资、人事、门禁 | 不是公权力，不是技能 |
| **office** | 玩家在一套公权力体系里的职位；决定能对别人做什么 | 不是雇佣合同，不是技能证书 |
| **qualification** | 玩家具备的能力（skill）或被允许的操作（permit） | 不是职位，不是组织成员 |
| **duty** | 当前是否在岗的短时状态 | 不是任命，不是资质 |

---

## 4. 公职模型

### 4.1 分支（branch）

| branch | 权力大类 | 典型动词 | 典型 agency |
|---|---|---|---|
| `security` | 强制力 / 侦查 / 羁押 | 逮捕、搜查、开单、扣车、取证、使用武力 | LSPD、LSSD、BCSO、SAHP、FIB、IAA、军队、海岸警备 |
| `legal` | 起诉 / 审判 / 执行 | 起诉、判决、签发令状、法警执行 | 法院、检察院、法警局 |
| `administration` | 预算 / 许可 / 任命 / 条例 | 预算支出、执照审批、人事任命、条例发布 | 市长办公室、州长办公室、县委员会、市府 |
| `treasury` | 财政 / 监管 / 审计 | 查账、定费率、发牌照、审计银行 | 财政局、银行监管局 |

**归类修正**：

- **律师不是公职**：`bar` 资质 + 律所组织；检察官才是 office。
- **银行职员不是公职**：商业组织雇员 + `banking` 资质；公职分支是 `treasury` 监管。
- **CIA / 军队 / 海岸警备不是「更大的警察」**：同一 `security` 分支，不同 agency + jurisdiction + legal basis。

### 4.2 机关（agency）与衔级（rank）

`agency` 是权力的具体载体，也是资产归属（军械库、车库、办公室、仓库）。每个 agency 有自己的衔级阶梯，
**不要把 LSPD 的 Sergeant 和 FIB 的 Special Agent 压成同一个 0–4 数字**。

| agency | 示例衔级（低 → 高） | 默认辖区 |
|---|---|---|
| `lspd` | Recruit → Officer → Sergeant → Lieutenant → Chief | city |
| `lssd` | Deputy → Senior Deputy → Sergeant → Lieutenant → Sheriff | county |
| `bcso` | Deputy → Corporal → Sergeant → Captain → Sheriff | county |
| `sahp` | Trooper → Senior Trooper → Sergeant → Captain → Commander | state-highway |
| `fib` | Special Agent → Senior Agent → Supervisory Agent → ASAC → SAC | federal |
| `iaa` | Analyst → Officer → Senior Officer → Deputy Director → Director | federal |
| `military` | Private → Corporal → Sergeant → Lieutenant → Commander | base |
| `coastguard` | Seaman → Petty Officer → Chief → Lieutenant → Captain | water |
| `court` | Clerk → Magistrate → Judge → Chief Justice | state |
| `da` | ADA → Prosecutor → Senior Prosecutor → District Attorney | county/state |
| `treasury` | Auditor → Senior Auditor → Director → Commissioner | state |

`rank` 是 agency 内的层级，不是全局 0–4。兼容投影时可以把 rank 映射到 qb-core 的 grade 数字，
但**权威判定读 rank 名，不读数字**。

### 4.3 辖区（jurisdiction）

`jurisdiction` 是动词的执行范围，不是展示字段。建议固定五档：

| 值 | 含义 | 例子 |
|---|---|---|
| `city` | 市区 | LSPD 在 Los Santos 市区 |
| `county` | 县 | LSSD / BCSO 在 Los Santos County / Blaine County |
| `state` | 州 | SAHP 在州际公路 |
| `federal` | 联邦 | FIB / IAA 对联邦犯罪 |
| `water` | 水域 | 海岸警备 |
| `base` | 军事基地 | 军队 |

实现上复用 `world_state` 的 `region_id` 作为区域键，但**不要把全局周期塞进 `world_state`**；
辖区只回答「这个地点属于哪个区域」，不回答「全服现在第几季」。

### 4.4 office 状态机

```
none ──appoint──► active ──suspend──► suspended ──reinstate──► active
                    │                     │
                    ├──expire──► expired  └──remove──► removed
                    └──remove──► removed
```

| 转移 | 触发者 | 必填 | 备注 |
|---|---|---|---|
| `none → active` | 任命机关 / 控制台 | `issued_by`、`ref`、`expires_at`（可空） | 必须绑定 org |
| `active → suspended` | 任命机关 / 自动级联 | 理由、操作者 | 组织成员被停职/开除时自动 suspend |
| `suspended → active` | 任命机关 | 理由、操作者 | 不能自助恢复 |
| `active/suspended → removed` | 任命机关 / 弹劾 | 理由、操作者 | 不可逆；再上任必须新 `ref` |
| `active → expired` | 系统 | 到期时间 | 到期前 7 天公告 |

**非法转移**：`removed → active`、`expired → active`、同一 `(citizenid, branch)` 两个 active、
office 没有绑定 org、office 的 agency 与 org 不匹配。

### 4.5 冲突矩阵

| 组合 | 规则 | 处理 |
|---|---|---|
| 法官 × 检察官 | 禁止同时 active | 同一 `legal` 分支最多一个 office |
| 法官 × 律师 | 禁止同时 active | 法官任内 `bar` 资质 suspend |
| 银行监管 × 银行雇员 | 禁止同时 active | `treasury` office 与银行 org 成员互斥 |
| 警察 × 帮派 | 允许，但必须显式声明 | `conflict_declared=true`；被起诉时 office 自动 `suspended` |
| 市长 × 承包公司 | 允许，但必须显式声明 | 采购类动词要求 recuse，写审计 |
| 军队 × 国内执法 | 默认禁止 | 只有 `legal_basis='federal_emergency'` 时可临时授权，且带到期 |

冲突不是「反正不会发生」；**允许或禁止都要写进矩阵**，允许的要有声明字段与停职条件。

### 4.6 任命生命周期

- **公职任命不是市政厅自助**：任命/停职/免职必须有 issuing authority、理由、审计与到期。
- 商业柜员才走组织招聘；公职走任命服务。
- 任期：`term_ends_at` 可空；到期自动 `expired`，续任生成新 `ref`。
- 弹劾/罢免：v1 只做控制台/任命机关命令，不做选举系统。
- 任何 office 变更都写 `authority_audit`，并更新 `PlayerData.metadata.identity` 投影。

### 4.7 头衔必须带动词

| office | 必须有的动词 | 没有这些动词就不要发头衔 |
|---|---|---|
| 警察 | `police.arrest`、`police.search`、`police.cite`、`police.impound`、`police.evidence` | 只能看面板的「警察」是纸面官 |
| 法官 | `justice.sentence`、`justice.warrant.issue`、`justice.bail` | 不能判决的法官是纸面官 |
| 检察官 | `justice.charge`、`justice.plea` | 不能起诉的检察官是纸面官 |
| 市长 | `city.budget.spend`、`city.permit.issue`、`city.appoint` | 动不了预算的市长是纸面官 |
| 财政监管 | `treasury.audit`、`treasury.rate.set`、`treasury.license.issue` | 只能看余额的监管是纸面官 |
| 银行柜员 | `bank.teller.deposit`、`bank.teller.withdraw`、`bank.account.open` | 这是 org 岗位 + 资质，不是 office |

---

## 5. 资质模型

### 5.1 skill 与 permit

| 类型 | 回答 | 例子 | 执行 | 默认有效期 |
|---|---|---|---|---|
| **skill** | 会不会 | 辩护、外科、采矿、烹饪、修理、伐木、冶金 | 动作本身校验；不会就做不了/成功率低 | 长期，可按等级 |
| **permit** | 允不允许 | 开车、开船、开飞机、持枪、钓鱼、狩猎 | 执法/系统校验；无证被罚/被扣/被拒 | 有期限，可续期 |
| **office** | 能不能对人行使公权 | 逮捕、起诉、判决、查账 | 服务端 `Can()`；永远不靠 UI 隐藏 | 任期 |

「会开但没证」和「有证但不会」都是好 RP；今天两者被混成一个布尔，所以两个都表达不了。

### 5.2 v1 资质目录

| qual_id | kind | 执行方式 | 消费点 |
|---|---|---|---|
| `drive.light` | permit | 软执法 | 交警查证、租车/买车、保险 |
| `drive.heavy` | permit | 硬拦 + 软执法 | 重卡/工程车生成、货运任务 |
| `drive.bike` | permit | 软执法 | 摩托车店/租车 |
| `boat` | permit | 硬拦 | 船坞生成、水上任务 |
| `air.fixed` | permit | 硬拦 | 机场/机库生成 |
| `air.rotary` | permit | 硬拦 | 直升机生成、医疗/警用豁免 |
| `weapon` | permit | 硬拦 | 枪店购买、携枪检查 |
| `hazmat` | permit | 硬拦 | 危险品运输（危化货运合同） |
| `fish` | permit | 硬拦 + 配额 | 钓鱼点 |
| `hunt` | permit | 硬拦 + 配额 | 狩猎点 |
| `mining` | skill | 硬拦 + 配额 | 矿点、冶炼 |
| `logging` | skill | 硬拦 + 配额 | 伐木点 |
| `farming` | skill | 硬拦 + 配额 | 农田/酿酒 |
| `cooking` | skill | 硬拦 | 热狗/餐厅 |
| `metallurgy` | skill | 硬拦 | 冶炼/加工 |
| `first_aid` | skill | 硬拦 | 基础急救（止血/CPR） |
| `rescue` | skill | 硬拦 | 救援（破拆/担架） |
| `bar` | skill + permit | 硬拦 | 庭审辩护 |

**不要一次开放全部**：先做载具三类（light/heavy/air）+ 武器 + 采矿/钓鱼，其余按现有玩法逐个接入。

### 5.3 permit 状态机

```
none ──issue──► active ──suspend──► suspended ──reinstate──► active
                  │                     │
                  ├──expire──► expired  └──revoke──► revoked
                  └──revoke──► revoked
```

| 转移 | 触发者 | 必填 | 备注 |
|---|---|---|---|
| `none → active` | 发证机关 / 考试 | `issuer`、`ref`、`expires_at`、`evidence` | 先扣费或失败回滚 |
| `active → suspended` | 执法 / 法院 | 理由、操作者 | 扣分到阈值可自动 |
| `suspended → active` | 发证机关 | 理由、操作者 | 不能自助恢复 |
| `active/suspended → revoked` | 法院 / 发证机关 | 理由、操作者 | 不可逆；再考必须新 `ref` |
| `active → expired` | 系统 | 到期时间 | 到期前 30 天提醒 |

### 5.4 授予路径的四条硬规则

1. **已 revoked/suspended 的不能自助恢复**：市政厅、商店、任务奖励都算自助。
2. **先扣费再授权，或授权失败必须回滚**：不允许「先 grant 再扣钱」。
   回滚顺序固定为「校验状态 → 扣费 → 发物 → 授权」：发物失败退钱，授权失败先退物再退钱；
   补办（`held`）只发实体卡，不重复授权。
3. **幂等 `ref`**：同一 `ref` 第二次返回第一次结果，不重复扣费/发证。
4. **记录 issuer / evidence / expires_at**：没有发证人的证，等于没有审计。

### 5.5 实体卡是投影

- 权威在 `identity_qualification` 表；`metadata.cert_status` 只是投影。
- 实体卡 `driver_license` 等物品由服务端从 DB 打印；丢卡补办收费，但不改变权限状态。
- 吊销时删除实体卡并写 `revoked`；补办不能把 `revoked` 变回 `active`。
- 序列号 `cert-<type>-<citizenid>` 保留，但**不能只靠序列号鉴权**；必须回查 DB / 在线玩家状态。

### 5.6 默认驾照的迁移

- 现有玩家：`driver` 保持 `active`，标 `grandfathered=true`，不追溯考试。
- 新角色：`driver` 初始 `unclaimed`；可以开车（软执法），但被交警查到会罚款/扣车。
- 硬拦只对 `air.*`、`heavy`、`weapon`；汽车/摩托/船先软执法，避免把所有新玩家锁死。
- 这个决定写进 `CHANGELOG` 与配置注释，避免下一轮把「人人有驾照」当默认。

---

## 6. 权限判定 `Can()`

### 6.1 签名与返回值

```lua
---@param actor number source
---@param verb string 例如 'police.arrest'
---@param target table|nil { type='player'|'vehicle'|'property'|'account', id=..., owner=... }
---@param ctx table|nil { region='city', duty=true, warrant=..., ... }
---@return 'allow'|'deny'|'not_policy', string|nil reason, table|nil details
Can(actor, verb, target, ctx)
```

- `allow`：允许。
- `deny`：拒绝，必须带 reason（`no_office`、`wrong_agency`、`out_of_jurisdiction`、`off_duty`、
  `qual_suspended`、`conflict`、`no_warrant`…）。
- `not_policy`：这个动词没有登记策略，调用方按自己的默认处理。
  **平民的残余权利靠这个返回值**；公职动词不允许返回 `not_policy`。

### 6.2 策略表示例

| verb | 要求 | 备注 |
|---|---|---|
| `police.arrest` | `office.branch=security` + agency 有 domestic police 权 + `rank>=officer` + `status=active` + `duty=on` + target 在 jurisdiction | FIB/IAA 需要 `legal_basis=federal` |
| `police.search` | 同上 + `warrant.valid` 或 `exigent=true` | 无令状搜查写审计 |
| `police.cite` | 同上，rank 可低到 recruit | |
| `police.impound` | 同上 + rank>=officer | |
| `justice.sentence` | `office.branch=legal` + agency=`court` + `rank>=magistrate` + `status=active` | 不需要 duty |
| `justice.charge` | `office.branch=legal` + agency=`da` + `rank>=ada` | |
| `legal.defend` | `qualification.bar=active` + `affiliation.org_type=law_firm` | 不是 office |
| `treasury.audit` | `office.branch=treasury` + `rank>=auditor` | 只读 |
| `treasury.rate.set` | `office.branch=treasury` + `rank>=director` + `council.approval` | 写政策，不写余额 |
| `city.budget.spend` | `office.branch=administration` + agency=`city` + `rank>=mayor` + `cap` + `audit` | 不直接改余额 |
| `qualification.drive.light` | `permit.drive.light=active` | 软执法；`Can()` 只给交警/租车用 |
| `qualification.air.rotary` | `permit.air.rotary=active` | 硬拦；警/医执勤豁免走 `ctx.exempt` |
| `skill.mining` | `skill.mining=active` + `org/quota` | 硬拦 + 配额 |
| `org.armory` | `org_member.active` + `post` 在 allowlist | 资产 ACL，不是 office |

### 6.3 默认规则

- **公职**：默认拒绝；每个动词必须在策略表里显式登记。
- **平民**：默认允许；只有公职动词、受管制技能、他人财产三类显式禁止。
- **未登记动词**：返回 `not_policy`，不返回 `allow`/`deny`。这样不会因为漏登记把全服玩法锁死，
  也不会把未登记的公职动词悄悄放行。

### 6.4 影子模式

P1 阶段不直接切换行为：

1. 每个迁移的调用点同时算 `legacy` 与 `new`。
2. 不一致时写 `authority_shadow_mismatch`（只写 verb、旧/新结果、reason、agency/rank，不写 PII）。
3. 达到「连续 N 小时 0 不一致 + 场景测试全绿」后，逐动词切换为 `enforce`。
4. 切换开关：`identity_authority_mode=off|shadow|enforce`，可按 verb 覆盖。

### 6.5 审计

- `authority_audit` 记录：`actor_citizenid`、`actor_office_id`、`verb`、`target_type/id`、
  `decision`、`reason`、`context_json`、`ref`、`created_at`。
- 公职动作必须快照 `branch / agency / rank`；只记 citizenid 的话，调职后查不清。
- 高频读取类动词（例如查 MDT）只记 deny 或采样，避免审计表爆量；写动作全记。
- 不落 PII：姓名、电话、车牌明文不进审计 payload；需要时存引用 id。

---

## 7. 组织与归属

### 7.1 org 是实体，不是配置映射

今天同一套映射有三份副本：custom-career 的 `Organizations`、custom-storage 的 `Organizations`、
custom-industry 的 `OrgWhitelist`（只列 2 个组织）。新增一个机关要改七到八处。

目标：

- `identity_org`：组织实体（id、label、type、parent、status）。
- `identity_org_member`：成员关系（org_id、citizenid、post、rank、status、joined_at、left_at）。
- 资产（仓库/金库/车库/军械/办公室）按 `org_id` 归属，不按 `job.name`。
- `job` / `gang` 变成 `identity_org_member` 的单向兼容投影。

### 7.2 多归属

- 一个玩家可以同时属于多个 org：主职（`is_primary=1`）+ 兼职/预备役/顾问。
- 主职决定工资、老板菜单、手机默认身份；兼职只决定对应组织的资产 ACL。
- 同一 org 只能有一个 active 成员关系；同一玩家只能有一个 primary。
- 公职 office 必须绑定一个 org；org 成员被停职/开除时，office 自动 suspend。

### 7.3 迁移

- 每个玩家的 `job` 生成一条 `identity_org_member`（type=job，post=job.name，rank=grade.name）。
- `gang` 非 `none` 时生成第二条（type=gang）。
- `is_primary` 取 job。
- 2026-12-08 实测：**19 个 job 组织（覆盖 21 个 job 名，lscustoms 有 mechanic /
  mechanic2 / mechanic3）+ 6 个帮派组织 = 25 条** config 组织 1:1 迁入 `identity_org`；
  agency 作为 type=`agency` 的 org 加入（S6）。
- `job_name` / `gang_name` 是 job/gang → org 的唯一映射（各自 UNIQUE）；多 job 组织只存
  规范 job（jobs[1]），其余 job 由种子配置的 `jobs` 列表参与匹配。
- 迁移脚本幂等：`INSERT ... ON DUPLICATE KEY UPDATE` + `ref`；重复执行不翻倍。

---

## 8. 数据模型

### 8.1 新表

| 表 | 主键 / 唯一 | 关键字段 | 写入方 |
|---|---|---|---|
| `identity_office` | `office_id` PK；`ref` UNIQUE；`(citizenid, active_branch)` UNIQUE | branch、agency、rank、jurisdiction、status、issued_by、issued_at、expires_at、removed_reason | identity service |
| `identity_qualification` | `id` PK；`ref` UNIQUE；`(citizenid, qual_id)` UNIQUE | kind、level、status、issuer、issued_at、expires_at、evidence_ref | identity service / issuer |
| `identity_org` | `org_id` PK；`job_name` / `gang_name` 各自 UNIQUE | label、type、parent_org_id、status | admin / migration |
| `identity_org_member` | `ref` UNIQUE；`(org_id, citizenid)` UNIQUE；`(citizenid, active_primary)` 生成列 UNIQUE | post、rank_name、status、joined_at、left_at、is_primary | org boss / identity service / event mirror |
| `authority_audit` | `id` PK；`ref` UNIQUE | actor_citizenid、actor_office_id、verb、target_type、target_id、decision、reason、context_json、created_at | identity service |

S1 只建 `identity_office` 表、不写任何行（决策 D8）：S1 还没有 org/agency/jurisdiction，
回填会造出「无 org 绑定的孤儿权力」；office 行由 S6 的任命服务写入。

`active_branch` 用生成列：`IF(status='active', branch, NULL)`，再建 `UNIQUE(citizenid, active_branch)`；
MariaDB 允许多个 NULL，于是「每分支最多一个 active office」由 DB 兜底，不靠 Lua 先读后写。

### 8.2 投影字段

| 位置 | 内容 | 写入方 | 读法 |
|---|---|---|---|
| `PlayerData.metadata.identity` | class、office 摘要、orgs、quals 摘要 | identity service | 热读，避免游戏线程 Await DB |
| `metadata.licences` | 由 qualification 派生的布尔 | identity service | qb-garages / qb-shops 继续读 |
| `metadata.cert_status` | 由 qualification 派生的状态字符串 | identity service | documents / cityhall 继续读 |
| `metadata.qualifications` | active skill/permit 的集合 | identity service | `QualificationService` 继续读 |
| `PlayerData.job` | 主职投影（name/label/grade/onduty/type） | identity service | 35 个资源继续读 |
| `PlayerData.gang` | 帮派投影 | identity service | cartel / crime 继续读 |

**单向**：上游只能读投影；写操作走 identity service。`SetJob`/`SetGang` 在迁移期保留为适配器，
内部转调 identity service；P2 后再决定是否废弃。

### 8.3 死存储的处置

| 存储 | 处置 | 时机 |
|---|---|---|
| `players.qualifications` 列 | 停止读取；P3 迁移删除（L4，单独 PR） | P3 |
| `players.certs` 列 | 停止写入；P3 删除 | P3 |
| `players.rank_tier/department/district` | 由 office/org 投影替代；P3 删除 | P3 |
| `metadata.qualifications` | 保留为投影，不删 | 长期 |
| `PhoneIdentity.JOB_ROLE` | 改为 `OFFICE_ROLE` / `ORG_ROLE`，只显示 | P2 |

删除列是 L4 变更，必须单独迁移、备份、并在 PR 里写回滚脚本；不要和功能片混在一起。

---

## 9. 状态机与非法转移

### 9.1 office

- 唯一写者：identity service。
- 非法转移：`removed → active`、`expired → active`、同分支双 active、无 org、agency/org 不匹配。
- 级联：org_member 变 `suspended/left` → office 自动 `suspended`；org_member 恢复 → office 不自动恢复，
  需要任命机关显式 reinstate（防止「被开除又偷偷恢复」）。

### 9.2 qualification

- 唯一写者：identity service；issuer 只能调用自己有权发的 qual。
- 非法转移：`revoked → active`（必须新 ref）、`suspended → active` 无操作者、过期后继续使用。
- 到期：定时任务把 `active` 且 `expires_at < now` 的行改为 `expired`，并写审计。

### 9.3 org membership

- 唯一写者：identity service。S3 不让 qb-management 改调；qb-core 仍是 job/gang 的写者，
  identity 只监听 `QBCore:Server:OnJobUpdate` / `OnGangUpdate` 镜像成员行（D13）。
- 非法转移：同一 org 双 active、同一玩家双 primary、owner 转让给自己、非 boss 改他人 rank。
  `active_primary` 生成列 + `UNIQUE(citizenid, active_primary)` 由 DB 兜底双 primary。
- 退出：`active → left`，写 `left_at`；资产仍归 org，不归个人。
- 重新加入：`left → active` 必须换新 `ref`（旧 ref 重放会被拒绝），
  防止离职期间的历史事件把成员关系“复活”。
- 读取回退：DB 无 active 行时，`GetOrgMembership` 用 `job.name` / `gang.name` 与
  `identity_org.job_name` / `gang_name`（及多 job 组织的 `jobs` 列表）匹配，返回
  `source='legacy'`；读者不把 identity 的 deny 当硬拒绝（D15）。

---

## 10. 对外契约

### 10.1 导出（server-only）

| 导出 | 作用 | 备注 |
|---|---|---|
| `Identity.Get(src)` | 返回身份投影 | 只读 |
| `Identity.Can(src, verb, target, ctx)` | 权限判定 | 返回 allow/deny/not_policy + reason |
| `Identity.GrantOffice(params)` | 任命 | 幂等 `ref`，写审计 |
| `Identity.SetOfficeStatus(officeId, status, reason, actor)` |  suspend/reinstate/remove | 非法转移拒绝 |
| `Identity.GrantQual(params)` | 发资质 | issuer 校验，先扣费后授权 |
| `Identity.RevokeQual(citizenid, qualId, reason, actor)` | 吊销 | 不可自助恢复 |
| `Identity.GetOrgMembership(src, orgId)` | 组织成员与职级 | 资产 ACL 用 |
| `Identity.ListActiveOffices(filter)` | 管理/看板 | 带 LIMIT |

### 10.2 事件

- 不新增 net event；跨资源只走导出 + 现有 `career_identity` state bag。
- 内部事件（server-only）：`identity:office_changed`、`identity:qual_changed`、`identity:org_changed`。
- 手机/MDT 通过现有 `PhoneBridge.Request` 或服务端导出读取；不直接读表。

### 10.3 错误码

| 错误码 | 含义 |
|---|---|
| `no_office` | 没有对应公职 |
| `wrong_agency` | 机关不对 |
| `out_of_jurisdiction` | 不在辖区 |
| `off_duty` | 未执勤 |
| `qual_missing` | 没有资质 |
| `qual_suspended` | 资质暂停 |
| `conflict` | 身份冲突 |
| `no_warrant` | 缺少令状 |
| `not_boss` | 不是组织 boss |
| `duplicate_ref` | 幂等 ref 重复 |
| `invalid_transition` | 状态机非法转移 |

---

## 11. 分阶段

> 详细施工见 [`docs/plan/identity-authority/01-plan.md`](../plan/identity-authority/01-plan.md)
> 与 [`docs/plan/identity-authority/02-build-plan.md`](../plan/identity-authority/02-build-plan.md)。

| 片 | 内容 | 依赖 | Issue | 目标 |
|---|---|---|---|---|
| **S1** | 统一身份真相：identity service + 五套存储收敛 + `authority_audit` | 无 | #539 | 不改行为，先有单一权威 |
| **S2** | 权限动词化：`Can()` + 策略表 + 影子模式 | S1 | #540 | 把 83 处 leo 判断收进一个入口 |
| **S3** | 组织实体 + 多归属：`identity_org` / `org_member` | S1 | #541 | 一人多组织、资产按 org |
| **S4** | 资质/许可统一 + 授予路径修复 | S1 | #542 | skill/permit 生命周期；堵住免费/吊销买回 |
| **S5** | 平民技能门禁替换（采矿/钓鱼/伐木/种植/烹饪/救援/辩护） | S3、S4 | #543 | 自由度的第一波收益 |
| **S6** | 公职 office 模型 + 安全分支（LSPD/LSSD/FIB + 辖区 + 执勤） | S2、S3 | #544 | 第一个公职纵向切片 |
| **S7** | 法律/行政/财政分支（检察官/法警、市长预算、treasury 监管、律师 bar） | S4、S6 | #545 | 让公职头衔有真实动词 |
| **S8** | 投影与客户端：手机身份卡、JobBoard 标签、MDT office 快照 | S3、S4、S6 | #546 | 显示层与权限层对齐 |

**顺序选择**：采用「平民自由优先」——S1 → S2 → S3/S4 → S5 → S6 → S7 → S8。
如果公职权责优先，可把 S6 提到 S5 之前，但 S6 仍依赖 S3 的 org 实体与 S2 的 `Can()`。

---

## 12. 迁移与回滚

### 12.1 迁移策略

1. **建表 + 回填**：新表只增不改；从 `job`/`gang`/`licences`/`cert_status` 生成初始行。
2. **双向对账**：每 resource 启动/定时比较「投影 vs legacy」，差异写 `authority_audit` 的 `reconcile` 记录。
3. **影子模式**：先 `off`，再 `shadow`，最后按 verb `enforce`。
4. **兼容投影**：`PlayerData.job`、`metadata.licences`、`metadata.cert_status` 由新服务派生；
   上游资源不改也能跑。
5. **删除旧存储**：P3 之后单独 PR 删除 `players.qualifications` / `players.certs` / `rank_tier` 等；
   删除前备份并写回滚脚本。

### 12.2 回滚

| 层 | 回滚方式 |
|---|---|
| 运行时 | `identity_authority_mode=off`；恢复旧判定 |
| 资源 | `git revert` 单个切片 PR；新表保留但不再读 |
| 数据 | 迁移只增不删；旧列在 P3 前保留 |
| 客户端 | 投影字段回退到 legacy；NUI 不做破坏性改动 |

**默认值**：P0 上线时 `identity_authority_mode=off`，所有新逻辑只写不判；P1 默认 `shadow`；
P2 起逐 verb `enforce`。任何时候都能一键回到旧行为。

---

## 13. 明确不做

| 不做 | 理由 |
|---|---|
| 删除职业 / 工资 / 老板菜单 | 284 处引用、35 个资源；删它是重写，不是简化 |
| 一个机关一个 job | 配置同步会从 3 份涨到 7–8 份 |
| 把公职做成 15 个新 job | 用 branch/agency/rank/jurisdiction 表达 |
| 让市政厅自助任命公职 | 公职任命必须有 issuing authority + 审计 |
| 在 NUI/手机 role 里做权限 | 显示投影不是权限；服务端必须重判 |
| 直接把银行余额交给公职 | 钱只走 `CityTreasuryService` / `Player.Functions`；公职只能改政策/审批 |
| 一次开放全部技能 | 先做载具/武器/采矿/钓鱼，其余按玩法逐个接入 |
| 在 P0 改行为 | P0 只统一真相；行为切换在 P1/P2 |
| 把全局周期塞进 `world_state` | 它按 `(region_id, state_key)` 存，全局周期不属于任何 region |
| 用 metadata JSON 当唯一权威 | 没有唯一键/过期/逐笔审计，多系统并发写会互相覆盖 |

---

## 14. 反例测试（必须红）

| 注入的错误形状 | 期望变红 |
|---|---|
| 删掉 `office.status == 'active'` 判断 | 停职警员仍能逮捕的用例红 |
| 删掉 `agency` 校验 | FIB 在市区巡逻/逮捕的用例红 |
| 删掉 `jurisdiction` 校验 | 县警在市区开单的用例红 |
| 删掉 `duty` 校验 | 下班警员逮捕的用例红 |
| 允许 `revoked` 直接 `active` | 吊销后买回的用例红 |
| 先授权后扣费 | 没钱拿到飞行执照的用例红 |
| office 不绑定 org | 孤儿权力用例红 |
| 同分支双 active | 唯一索引/服务层用例红 |
| 法官 + 律师同时 active | 冲突矩阵用例红 |
| 多组织资产串仓 | 组织 ACL 用例红 |
| 影子模式漏掉一个 verb | `authority_shadow_mismatch` 用例红 |
| 客户端绕过（直接发事件） | 服务端拒绝用例红 |

---

## 15. 与其他系统的关系

| 系统 | 关系 | 约束 |
|---|---|---|
| **产业 / 组织金库** | 组织实体是产业的 owner；金库按 `org_id` | 钱仍走 `org_treasury` + `org_ledger`；公职不直接改余额 |
| **警察 / MDT** | 警察动词是 `Can()` 的第一批消费者 | MDT 写操作必须带 `office_snapshot` |
| **司法** | 法官/检察官/律师分别走 office / office / qual | 判决、起诉、辩护三条动词分开 |
| **手机** | 身份卡、JobBoard、FactionChannel 读投影 | `PhoneIdentity` 只显示；服务端重判 |
| **任务** | `PlayerMatchesTags` 继续做需求语言 | 扩 `office`/`qual` 词汇；最终过 `Can()` |
| **经济** | 工资、罚款、市政预算 | 工资按 `affiliation.post`；预算按 office + cap + audit |
| **Agent 导演** | 动作风险分级需要 actor 的公职/资质 | 高风险动作要求 office 快照；审批人也要有对应动词 |

---

## 16. 决策记录

> 本轮按推荐值代拍；每条都留了回退旋钮。实现时不再重议，除非触发「改判条件」。

| # | 决策 | 选择 | 理由 | 回退旋钮 |
|---|---|---|---|---|
| D1 | 先做公职权责还是平民自由 | **平民自由优先**（S1→S2→S3/S4→S5→S6） | 公职分类本身不产生自由；自由来自职业不再唯一 + 资质可跨职业 | 把 S6 提前到 S5 前 |
| D2 | 公职分层 | **branch + agency + rank + jurisdiction** | 避免一个机关一个 job 的配置爆炸 | agency 可先只做 3 个 |
| D3 | 律师/银行归类 | **律师 = bar + 律所；银行职员 = org + banking；监管 = treasury office** | 公权力与服务分离 | 把银行职员改 office 需重写冲突矩阵 |
| D4 | 职业去留 | **保留为 affiliation.post** | 284 处引用，删它是重写 | P2 后再评估是否删 job |
| D5 | 资质存储 | **表 + metadata 投影** | 需要唯一键、过期、issuer、审计 | 先只做主表，投影后续补 |
| D6 | 辖区 | **city/county/state/federal/water/base** | 县警/FIB/军队要分权 | 先只做 city/county |
| D7 | 迁移方式 | **投影先行 + 影子模式 + 逐 verb enforce** | 可回滚、可测试 | `identity_authority_mode=off` |
| D11 | S2 影子 actor 视图 | **瞬态派生**：`police` → `security/lspd/city`、`judge` → `legal/court/state`；rank 取 `job.grade.level`，status 固定 `active`；quals 优先 `metadata.identity.quals`，缺失才回退 legacy 映射 | S2 还没有 office 行（D8）与 org（S3），写库会造出孤儿权力 | S6 换成 `identity_office` 查询 |
| D16 | 新角色默认驾照 | **新角色 `licences.driver=false`、`cert_status.driver='unclaimed'`**；存量玩家保持 `grandfathered=1` 回填。地面载具（car/boat/bike）软执法：unclaimed 放行/提示，suspended/revoked 硬拦；航空硬拦 | 「人人有驾照」让软执法没有意义，也让新玩家一进服就“有卡无证”。地面不锁死新手，航空/武器才硬拦（D18） | 把 `driver` 初始值改回 true 并删 `grandfathered` 测试 |
| D17 | 资质唯一写者 | **`core-identity` 是 `identity_qualification` 唯一写者**；`custom-certificates` / `custom-career` / `custom-quest` / `qb-cityhall` 全部改成适配器；`metadata.licences` / `cert_status` 由投影派生；`players.certs` 停止写入（列保留到 P3） | 双写会让 state machine、审计、过期判定全部失效；先收写路径，读路径保留 legacy 回退 | 适配器改回直接写 metadata（会立刻丢失审计与幂等） |
| D18 | S4b 执行点 | **只硬拦航空（air.fixed/air.rotary）与武器购买**；地面（driver/heavy/boat/bike）走投影 + 软执法，不给新角色上锁；武器要求 `weapon=active`，unclaimed 拒绝 | 新角色默认没证，全硬拦会把取车/买车锁死；航空与武器是当前玩法里最需要资格的入口 | 把地面也改硬拦（需同时调整新角色默认值） |
| D19 | 过期判定 | **读时用 DB 时间 `NOW()`**；每日 reconcile 把 `active/suspended` 且 `expires_at <= NOW()` 的行落 `expired`；`suspended + 过期` 一律按 `expired` 处理；reinstate 必须新 ref，不能把过期证“救活”成同一张 | 客户端/服务端时钟不可信；过期是状态迁移而不是纯展示 | 把读时判定改回 Lua 时钟（会被客户端时区/时钟漂移影响） |
| D20 | `business` 幽灵键 | **删除**：`qb-core` 默认 `licences` / `cert_status` 不再有 `business`；`custom-documents` 的查验与标签一并删除；`Config.QualMap` 不回填 | 该键没有证书类型、没有物品、没有消费方；保留只会让投影和查验多一条永远 unclaimed 的假数据 | 重新登记 `business` 资质目录并接玩法后再加 |
| D21 | LSSD/FIB 的 agency org | **建 `type='agency'` 的独立 `identity_org`（无 job）**；office 任命时写 `identity_org_member`（`is_primary=0`），remove/expire 走 `left`；LSPD 仍由 job 镜像。agency 种子放 `T-CityLite.base/resources/[system]/core-identity/config/agencies.lua`，不塞 `Config.Orgs` | 复用 `lspd` org 会让“office 绑定 org”退化成同 org，LSSD/FIB 的资产/仓库无法分账；塞进 `Config.Orgs` 会撞 S3 的 25 条契约 | 把 LSSD/FIB 改成 job 组织（需同时补 job 与 org 种子） |
| D22 | FIB 的联邦法律依据 | **`Can()` 要求 FIB field verb 的 `ctx.legal_basis='federal'`**；S6 没有联邦罪名目录，市区普通逮捕 fail-closed；S7 接联邦罪名后再开放 | 客户端/手机传 `legal_basis` 等于让调用方自证；没有目录时先拒绝比放行安全 | S7 建联邦罪名表，由服务端按 charge 设置 basis |
| D23 | 现有 `police` job → office | **启动幂等回填** `job=police` → active LSPD office，`ref=s6:backfill:<cid>`，rank 按 0–4 映射；按 ref 是否存在跳过，不按“无 active office”判断 | 不迁移会让现有警察在 S6 enforce 后集体失去逮捕权；按 ref 判可防 remove 后重启复活 | 只保留 `/setoffice` 手工任命（上线会断权，不推荐） |
| D24 | duty 真相 | **优先 `police_units.status ~= 'off_duty'`，查不到回退 `job.onduty`**；`can.lua` 保持纯函数，由服务端缓存注入；安全分支统一保留 `job='police'`，LSSD/FIB 也走 `police_units` | 新建 `identity_duty` 会多一份真相；只读 `job.onduty` 会与单位状态漂移 | 把 duty 并入 identity 表（需同时改 p0_units 写者） |
| D25 | S7 法院/检察院的 org 形态 | **court 复用 S3 的 `courthouse` job 组织**（job=judge，`org_type='job'`）；**DA 新建 `type='agency'` 的 `da` org**；magistrate/bailiff 仍挂在 judge job 下，用 court rank ladder 区分（grade 2=Magistrate）；`justice.sentence` 保留 min_rank=2 | 把 court 改成 agency 再 Upsert courthouse 会翻掉 S3 的 job 种子；DA 没有 job，只能走 agency 成员桥 | 给 DA 补 job 并改成 job 组织（需同时补工资/UI 投影） |
| D26 | S7 律师门禁 | **`legal.defend` = `bar` 资质 active + `lawfirm` 组织 active 成员**；`bar` 进 `Config.QuaidCatalog`（kind=permit）；S7 不做发证 UI，先走控制台 `identity_qual_grant` | 律师不是公职，不能用 office；只看 job='lawyer' 会让律所归属与吊销失去意义 | 接市政厅/律师协会的发证玩法，再替换控制台授予 |
| D27 | S7 市长预算 | **`city.budget.spend` = city office（rank>=Mayor）+ 单笔 $50k / 每日 $200k cap + authority_audit**；余额仍只由 qb-core `City.Spend` 写，新增 `CityTreasurySpend` 转发；admin `/cityfund` 保持旁路，不占市长日额度 | 公职直接改余额会绕开账本；cap 按 authority_audit 当日 allow 求和派生，跨重启不清零 | 调大 `Config.Budget` 或接议会审批（需先有议会模型） |
| D28 | S7 treasury | **`treasury.audit` 只读**（余额走 `CityTreasuryBalance`，流水只 SELECT `city_treasury_audit`）；**`treasury.rate.set` 只写 `world_state`（`region_id='state'`、`state_key='treasury_rate'`）+ authority_audit**，永不写 `bank_accounts`；费率不自动改利息 | 监管权必须能查账但不能印钱；自动利率需要存款/贷款模型，S7 没有 | 接利息消费方时再扩 rate 语义（仍需审计） |
| D29 | S7 法官 × 律师冲突 | **任命 court office 时自动 suspend `bar`**；无 bar 行视为成功；active 但 suspend 失败（DB 错误/并发冲突）则 fail-closed 拒绝任命；免职后由发证机关手工 reinstate，不自动恢复 | 法官同时持 bar 等于既当裁判又当辩护人；自动恢复会在下一次任命失败时偷偷放回冲突资质 | 改成任命前人工确认 bar 冲突（审计里留 evidence） |


---

## 17. 开放问题

1. 是否允许「警察 + 帮派」长期并存？v1 建议允许但声明 + 被起诉自动停职；需要运营拍板。
2. 市长预算的 cap 与审批链（市议会？州长？控制台？）v1 只做 cap + 审计，不做议会。
3. 资质考试的内容与时长：v1 先复用现有任务/驾校，不新建考试系统。
4. 银行监管的费率/牌照范围：v1 只做只读审计 + 费率建议，不做自动改利率。
5. 多组织的上限（主职 + 几个兼职）：v1 建议 1 主 + 2 兼职，防止资产串用。
