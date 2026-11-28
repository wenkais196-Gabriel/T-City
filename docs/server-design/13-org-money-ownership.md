---
id: server-design-13-org-money-ownership
type: spec
status: draft
system: economy
owner: hermes
updated: 2026-11-28
review_by: 2027-04-30
---

# 13 — 组织资金归属：一个经济实体只有一处余额

> **一句话**：产业组织的钱住 `org_treasury`，服务机构（police / ambulance / mechanic /
> bennys …）的钱住 `bank_accounts` 的 `job` 账户。同一个**经济实体**不许两边都有余额。
> 历史上已经重叠的余额由 `v4.9_org_treasury_converge.sql` 并入 `org_treasury` 并把旧账户
> 清零，迁移在一个事务里完成、可重复执行、余额守恒。

---

## 1. 归属表（唯一事实源）

| 实体类型 | 识别方式 | 唯一余额源 | 写入口 |
|---|---|---|---|
| **产业组织** | `Config.Industry.OrgWhitelist` 的 id：`mining_co`（job `miner`）、`cartel`（gang `cartel`） | `org_treasury` | `custom-industry` 的 `Treasury.*` |
| **服务机构** | `police` / `ambulance` / `mechanic` / `mechanic2` / `mechanic3` / `bennys` / `beeker` / `realestate` / `cardealer` / `taxi` / `bus` / `trucker` / `tow` / `garbage` / `vineyard` / `hotdog` / `reporter` / `lawyer` / `judge` / `mayor` | `bank_accounts.account_type='job'` | `qb-banking` 的 `AddMoney` / `RemoveMoney` |
| **市政** | `account_name='city_treasury'` | `bank_accounts.account_type='city'`（S3） | `qb-core` 的 `CityTreasuryService` |
| **个人 / 共享账户** | `checking` / `shared` | `players.money.bank` / `bank_accounts` | `qb-core` / `qb-banking` |

`OrgWhitelist` 之外的组织（`custom-storage` 里的 `lspd` / `pillbox` / `lscustoms` /
`bennys` …）都是**服务机构**，继续用 `bank_accounts` 的 `job` 账户；不要因为它们在
`custom-storage` 里也叫「组织」就给它们建 `org_treasury`。

例外：帮派型产业组织 `cartel` 走 `org_treasury`，它的 `bank_accounts` gang 账户必须为 0。
普通帮派（`ballas` / `vagos` / `lostmc` …）仍用 `bank_accounts` 的 gang 账户。

---

## 2. 为什么是两套存储，而不是合并成一套

| | `org_treasury` | `bank_accounts` 的 `job` 账户 |
|---|---|---|
| 金额列 | `bigint` | `int(11)` |
| 幂等键 | `org_ledger(org_id, ref)` | 无 ref |
| 负数保护 | `UPDATE … WHERE balance + ? >= 0` | `WHERE account_balance >= ?`（S1 已补） |
| 周额度 / 税 | 有（产业经营的收入闸） | 无（服务费归集，不是经营主体） |
| 流水 | `org_ledger` + `economy_ledger` 的 org 层 | `bank_statements`（UI 历史视图） |

合并的代价是**降级**：`bank_accounts` 是 int 余额、无 ref、无审计语义，把产业金库并进去
会丢掉当前最完整的一套账。反过来把服务机构账户升级成 `org_treasury` 语义，则要把
「服务费」也套上周额度与 20% 税——那是玩法改动，不是收敛。所以边界按**经济实体**划：
产业组织 = `org_treasury`；服务机构 = `job` 账户；两者不重叠。

---

## 3. 五项规则（`org_treasury`）

规则只实现一份：`T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`。

| 规则 | `org_treasury` 的实现 | 服务机构（`job` 账户）对照 |
|---|---|---|
| **谁能提** | 该组织成员且达到 `BossGrade`（默认 4）：`IndustryAccess.IsOrgBoss`；非 Boss 返回 `not_boss` | 同职业且 `job.isboss`（qb-banking 的 `CanUseAccount`，S1） |
| **额度** | 自然周 `$25,000`（`Config.Industry.WeeklyWithdrawQuota`），从 `org_ledger` 的 `withdraw` / `withdraw-rollback` 净额派生；超额整笔拒绝 | 无周额度（只有 S4 的转账上限 / 冷却） |
| **税** | 提现销毁 `20%`（`Config.Industry.WithdrawTaxRate`）：金库扣全额、个人银行只进净值；发放失败退回全额（税不烧） | 无 |
| **负数保护** | 余额判断与扣减是同一条 `UPDATE` 的 `WHERE balance + ? >= 0`，`affectedRows` 是唯一裁决 | `UPDATE … WHERE account_balance >= ?` |
| **流水** | `org_ledger`（业务幂等键 `(org_id, ref)`）+ `economy_ledger` 的 org 层（S2 对账层，见 §5） | `bank_statements`（历史视图；账户侧尚未接入 `economy_ledger` 采集） |

---

## 4. 迁移：`v4.9_org_treasury_converge.sql`

迁移把**历史重叠**收敛到 `org_treasury`。映射写死在迁移里，并与 `OrgWhitelist` 双向一致
（静态闸门会解析两边并比对）：

| 旧 `bank_accounts.account_name` | `account_type` | 并入 `org_treasury.org_id` |
|---|---|---|
| `miner` | `job` | `mining_co` |
| `cartel` | `gang` | `cartel` |

行为：

1. 只挑 `org_ledger` 里还没有 `converge:<org_id>:<account>:v4.9` 的重叠账户；
2. 在一个事务里写 `industry_audit`（`treasury.converge`）、`org_ledger`、`economy_ledger`，
   把余额**累加**进 `org_treasury`，最后把旧账户清零；
3. 余额为 0 的重叠账户也会留下一条 `delta=0` 的 converge 记录（只一次），证明该账户被
   收敛检查过；
4. 第二遍执行时临时表为空，所有语句 0 行——可重复执行。

守恒口径：

```
SUM(bank_accounts 的 job/gang 余额) + SUM(org_treasury.balance)
迁移前 == 迁移后
```

旧 `bank_accounts` 行**保留为 0 余额**而不是删除：qb-banking 启动时会对
`QBCore.Shared.Jobs` 的每个 job 重建 0 余额账户（`CreateJobAccount(job, 0)`），删行不持久。
因此不变量写成「产业组织的 job/gang 账户**余额为 0**」，而不是「行不存在」。

---

## 5. 两套流水与对账

| 层 | 表 | 键 | 用途 |
|---|---|---|---|
| 业务流水 | `org_ledger` | `UNIQUE(org_id, ref)`，带 `cycle_no` / `balance_after` | 周额度派生、提现 / 结算审计 |
| 全服对账 | `economy_ledger` | `UNIQUE(ref)`（单列全局唯一），`layer='org'` | Σin / Σout、宏观快照 |

`Treasury` 在 `org_ledger` 落库成功后，用本资源的 `Db` 适配器追加一条 `economy_ledger`
的 org 层流水（`INSERT IGNORE` + 唯一 ref，S2 双写）。为什么不是调用 qb-core 的
`Ledger.RecordEntry`：FiveM 不跨资源共享 Lua 全局，custom-industry 看不到 qb-core 的
`_G.Bus`；S2 的约定就是「org / city 层由 S3 / S5 直接写入」。两个细节：

1. **ref 命名空间**：`org_ledger.ref` 只在组织内唯一（例如 `quarter-distribute:<周期>`
   两个组织会撞），而 `economy_ledger.ref` 全局唯一，所以镜像 ref 统一写成
   `org:<orgId>:<ref>`。
2. **税销毁没有对手方层**：提现的 `org:out` 记全额；个人银行由 `OnMoneyChange` 采集
   净值的 `bank:in`。两者差额就是销毁税，不再造一个不存在的层。

对账查询示例：

```sql
-- 某个组织在统一流水里的净变动（应与 org_treasury.balance 的增量一致）
SELECT SUM(CASE direction WHEN 'in' THEN amount ELSE -amount END) AS net
FROM economy_ledger WHERE layer = 'org' AND org_id = 'mining_co';

-- converge 迁移是否完整（每个重叠账户一条）
SELECT org_id, ref, delta, balance_after
FROM org_ledger WHERE reason = 'converge' ORDER BY org_id, ref;
```

---

## 6. 验证

- 静态闸门：`T-CityLite.base/tests/architecture/test_org_treasury_ownership.py`
  （白名单 ↔ 迁移映射、累加而非覆盖、三处流水、treasury 镜像、归属文档）；
- 真库守恒 / 幂等 / 反向注入：`T-CityLite.base/tests/unit/layer3_business/test_org_treasury_converge.py`
  （设 `TCITY_SERVER_CFG` 指向运行树的 `server.cfg` 即可连真库；反向注入用
  `TCITY_CONVERGE_MIGRATION` 指向覆盖版副本）；
- 活库读数：迁移前后 `SUM(两处余额)` 相等；旧 `miner` / `cartel` 账户余额为 0；
  `org_ledger` / `economy_ledger` / `industry_audit` 各有一条 converge 记录。

---

## 7. 本片不做

- 不改 `qb-banking` 的账户授权 / 原子性（S1 已做）与柜台 UI；
- 不把服务机构的 `bank_accounts` 余额迁进 `org_treasury`（那是降级，见 §2）；
- 不扫动态的 `AddMoney(player.PlayerData.job.name, …)`（例如 qb-vehicleshop 的卖车入账）：
  静态闸门只能拦住字面量账户名。当前 `PayCheckSociety=false`，`miner` 也没有服务费写点；
  若未来有脚本给产业组织的 job 账户打钱，应改走 `Treasury.Deposit`，而不是在 qb-banking
  上再开一条写路径。
