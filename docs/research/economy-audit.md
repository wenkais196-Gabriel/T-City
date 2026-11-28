---
id: research-economy-audit
type: research
status: draft
system: economy
owner: hermes
updated: 2026-11-28
review_by: 2027-02-28
---

# T-City 经济系统摸底调研（只调研，不改代码）

> **范围**：本 worktree（分支 `docs/econ-audit`，基线 `origin/master` 901771e7），只读代码 + 只读 SQL + 定向测试；本轮只新增本文档，不改任何 `.lua` / `.py` / 测试 / 配置 / 迁移。
>
> **证据等级**：代码结论都带路径与行号；数据库数字来自容器内 `mariadb` 客户端对 `TCityLite` 的实测（连接串取自运行实例的 server.cfg，口令不回显、不入文档）；测试数字来自本机 Python 3.12 + pytest 的实际输出。**没有跑真机并发复现，也没有跑压测**，涉及利用链的地方只证明代码路径与 SQL 行为，不声称已在线上打穿。
>
> **快照时间**：2026-11-28 16:16 +01:00。`industry_audit` 在本次调研期间从 115 行涨到 117 行，说明运行实例仍在每 2 分钟推进产业周期；本文所有行数都是这一刻的快照，不是稳定值。
>
> **一句话结论**：玩家侧 `players.money` 的写路径已经收敛得不错（唯一 SQL owner + 统一金额校验），但**“钱”并不止 `players.money` 一处**：`bank_accounts`（qb-banking 的 job/gang/shared 账户）与 `org_treasury`（custom-industry 的组织金库）是两套并行的组织资金账本；前者缺金额校验、资金回调没有账户级授权、且多处忽略扣款返回值，存在可被非成员清空、可复制资金的代码路径；后者的不变量做得最完整。全服没有一份跨资源的可对账流水，`bank_statements` 只有 2 行、`economy_snapshots` 是 0 行（根本没人写），税全部直接销毁且只留在内存统计里。

---

## 1. 原则：一个优秀游戏内经济系统应满足什么

以下 10 条不是教科书清单，而是按这个仓库的钱怎么流、账怎么记、谁能花来写的；每一条都在第 3 节对应到具体现状。

1. **唯一写入口 + 唯一校验**：所有货币变动最终经过同一层可审计 API，任何资源不得直接改 `players.money`，也不得自建第二套余额表并绕过金额校验。  
   *为什么*：多一个写入口就多一份校验、多一份审计、多一种丢更新方式；本仓已经有 132 个玩家侧调用点，如果校验再分叉，排查成本会指数上升。

2. **每笔资金变动都有可对账的复式流水**：至少记录“谁、从哪个账户、到哪个账户、金额、余额后、业务 ref”，并且流水与余额来自同一事实源。  
   *为什么*：没有流水就只能事后猜；文件日志能看不能查，内存统计重启即失忆，2 行 `bank_statements` 无法支撑退款、仲裁和通胀分析。

3. **货币分层，层与层之间只能通过显式动作跨越**：现金、个人银行、组织金库、公共财政、加密资产各有唯一所有者和读写规则；跨层只能是存取、税、分配、兑换这类有名字的动作。  
   *为什么*：本仓同一句“组织金库”目前对应 `org_treasury` 和 `bank_accounts` 两个存储，规则（周额度、税、负数保护、流水）完全不同，玩家和运营都会误判。

4. **税与费有明确归宿，而且归宿可查询**：每一类税要么进公共账户，要么明确销毁并留下可汇总的记录；不能“配置里写了、代码里没人调用”或“扣了但没记账”。  
   *为什么*：税是回收货币的主要手段；如果税的去处不可观测，就无法判断经济是在通缩还是在漏水。

5. **金额校验统一且是拒绝语义**：NaN / inf / 非数字 / 负数 / 超单笔阈值 / 非法小数在同一处被拒绝，服务端复验所有客户端输入，包括账户余额表操作。  
   *为什么*：夹取（clamp）会让上游以为成功；本仓玩家侧已经做到拒绝语义，但 `bank_accounts` 账户侧没有接进来。

6. **扣款与入账原子，可重试动作幂等**：要么两边都成、要么回滚；每个可重试动作有服务端生成或校验的 ref，并有数据库唯一键兜底。  
   *为什么*：行业金库已经用 `org_ledger.uniq_org_ref` 证明这条路可行；银行/手机转账仍是无 ref 的“先扣再加”，失败方向没有任何保证。

7. **产出与回收形成闭环，而且可观测**：每个 faucet（工资、任务、销售）有对应的 sink（税、服务费、维护费）或可调税率；仪表盘能看见净流入，并能自动或人工调节。  
   *为什么*：工资是纯 faucet，SinkService 只有 5 个静态调用点，而“自适应调节 Loop”在当前代码里不存在（`custom-economy` 的服务端脚本已删除，全仓也没有任何 `SetConvar` 回写 `economy_reward_scale`）；目前没有任何闭环。

8. **观测与审计离开交易热路径**：逐笔资金动作不应该同步写库、同步发 HTTP 或全表聚合；审计应批量、异步、可分页，索引要支撑“最近 N 条”。  
   *为什么*：qb-banking 每次存取都 `await` 插流水，启动时又把全表读进内存；手机离线转账按手机号全表扫描。玩家数一上来，这些都会变成卡顿和内存增长。

9. **权限最小化，限额与冷却由服务端执行**：组织金库只有 Boss 能提，周额度/税率/单笔上限/冷却都在服务端判定；手机端与线下柜台遵守同一套规则。  
   *为什么*：NUI 隐藏按钮不是权限；`qb-banking` 的 `dailyLimit` 配置目前没有任何服务端读者，手机转账也没有冷却。

10. **关键路径有会失败的测试，闸门覆盖真实写点**：经济测试必须能因为错误实现而变红，静态闸门要扫到 qb-banking / 手机 / 金库，而不是只扫 qb-core 和四个目录。  
    *为什么*：现有 `custom-testing` 的 07 套件把断言写成 `local hasAddScaledMoney = true`，这类测试不会失败，也不会保护任何东西。

---

## 2. 现状盘点

### 2.1 货币点全景：132 个玩家侧调用点，但“钱”有三套账本

**结论**

- 对 `T-CityLite.base/resources/**/*.lua` 做正则聚合（排除注释行、函数定义行、`tests`/`suites` 目录、`custom-testing` 与 `tcity-e2e` 测试资源）后，生产代码共有 **69 处 `Player.Functions.AddMoney` + 63 处 `Player.Functions.RemoveMoney` = 132 个玩家侧调用点**，另有 1 处 `SetMoney`、3 处 `core_economy:TriggerReward`、5 处 `SinkWithdraw`、3 处 `EconomyAddMoneyOffline`。
- 按当前启动配置，`qb-crypto`、`qb-houses`、`qb-streetraces` 不在 ensure 列表里；它们贡献 8 个 Add + 7 个 Remove 调用点，属于**静态存在、运行实例未加载**的路径。启动集内的玩家侧调用点约 61 Add + 56 Remove。
- `players.money` 没有第二条 SQL 写路径：唯一的 `UPDATE players SET money = JSON_SET(...)` 在 owner `T-CityLite.base/resources/[qb]/qb-core/server/services/economy_service.lua`:314，另有 6 处 `PlayerData.money[...] =` 全在 `T-CityLite.base/resources/[qb]/qb-core/server/player.lua`（381、390、414、422、438、446），是离线/回退分支，且前面都过了 `ValidateAmount`。
- 但资金账本不止一套：`bank_accounts`（qb-banking）有 5 条直接改余额的 SQL（3 条建户 INSERT + 2 条 `UPDATE ... account_balance`），`org_treasury`（custom-industry）有 3 条直接改余额的 SQL（正常扣加、补偿、结算清零）。这两层都不经过 `Player.Functions` 的 500 万单笔校验。

**证据**

按资源的生产调用点统计（`Add` = `.Functions.AddMoney(`，`Remove` = `.Functions.RemoveMoney(`；同一行多次调用按匹配数计）：

| 资源 | Add | Remove | 当前启动集 |
|---|---:|---:|---|
| qb-banking | 9 | 7 | 是 |
| qb-vehicleshop | 6 | 9 | 是 |
| qb-drugs | 6 | 1 | 是 |
| custom-quest | 6 | 3 | 是 |
| custom-police | 5 | 6 | 是 |
| qb-crypto | 5 | 3 | **否** |
| core-framework | 4 | 1 | 是 |
| custom-phone | 4 | 2 | 是 |
| qb-core | 3 | 0 | 是 |
| qb-streetraces | 3 | 2 | **否** |
| custom-industry | 3 | 1 | 是 |
| custom-crime | 3 | 2 | 是 |
| qb-shops | 3 | 2 | 是 |
| core_economy | 2 | 0 | 是 |
| custom-market | 2 | 1 | 是 |
| custom-taxes | 0 | 4 | 是 |
| qb-ambulancejob | 0 | 6 | 是 |
| custom-cartel | 1 | 2 | 是 |
| qb-fuel | 0 | 3 | 是 |
| qb-houses | 0 | 2 | **否** |
| qb-garages | 0 | 2 | 是 |
| qb-cityhall | 1 | 1 | 是 |
| custom-certificates | 1 | 1 | 是 |
| qb-weapons | 0 | 1 | 是 |
| qb-inventory | 0 | 1 | 是 |
| qb-prison | 1 | 0 | 是 |
| qb-pawnshop | 1 | 0 | 是 |
| **合计** | **69** | **63** | — |

直接写 `players.money` 的形态（全仓 grep）：

| 形态 | 数量 | 位置 / 说明 |
|---|---:|---|
| `UPDATE players SET money = JSON_SET(...)` | 1 | `T-CityLite.base/resources/[qb]/qb-core/server/services/economy_service.lua`:314，owner 的离线入账，白名单 + `ROUND(...,2)` |
| `PlayerData.money[...] =` | 6 | `T-CityLite.base/resources/[qb]/qb-core/server/player.lua`:381、390、414、422、438、446；只在 offline / Bus 缺失的回退分支 |
| `SET money = ?` 整块覆盖 | 0 | 由 `T-CityLite.base/tests/architecture/test_economy_single_owner.py`:117-121 守住 |
| `INSERT ... ON DUPLICATE KEY UPDATE money = :money` | 2 | `T-CityLite.base/resources/[qb]/qb-core/server/services/persistence_manager.lua`:31 与 `T-CityLite.base/resources/[qb]/qb-core/server/player.lua`:654，属于整行持久化，不是定点改钱 |

`bank_accounts` 的直接余额 SQL（`T-CityLite.base/resources/[qb]/qb-banking/server.lua`）：

| SQL 形态 | 数量 | 行号 |
|---|---:|---|
| `INSERT INTO bank_accounts` | 3 | 74、85、96（shared / job / gang 建户） |
| `UPDATE bank_accounts SET account_balance = account_balance ± ?` | 2 | 143、165 |
| `UPDATE bank_accounts SET users/account_name` | 3 | 558（改名）、624（加用户）、663（删用户） |

`org_treasury` 的直接余额 SQL（`T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`）：正常扣加在 360-363，补偿在 338-340，结算清零在 464-466；全部在 `Treasury` 内部，且有自己的 `validAmount` / 余额守卫。

**绕过统一接口的清单（按资金载体）**：

| 资金载体 | 绕过方式 | 数量 | 是否有统一校验 |
|---|---|---:|---|
| `players.money` | owner 的 `JSON_SET` + qb-core 内部 6 处赋值 | 1 + 6 | 有：`ValidateAmount` |
| `bank_accounts` | qb-banking 的 `AddMoney`/`RemoveMoney` + 5 条余额 SQL | 5 条 SQL + 内存加减 | **没有**（S0/S1/S2） |
| `bank_statements` | qb-banking 的 3 条 INSERT | 3 | 不适用（流水，不是余额） |
| `org_treasury` | `Treasury` 的 3 条余额 SQL | 3 | 有 `validAmount` + 余额守卫，无 500 万上限 |
| `crypto_transactions` | 无写入者 | 0 | — |
| `economy_snapshots` | 无写入者 | 0 | — |

**风险**

- 132 个调用点本身不是问题，问题是它们分属三套账本：`players.money`、`bank_accounts`、`org_treasury`。前者的金额校验与 500 万阈值不会自动作用于后两者。
- `bank_accounts` 的账户侧没有接入 `SecurityService.ValidateAmount`；`AddMoney` / `RemoveMoney` 也没有负数守卫（见 2.6 S2）。
- `qb-crypto` / `qb-houses` / `qb-streetraces` 的调用点当前是“死代码”，但一旦重新加入 ensure 列表，里面的缺陷会直接变成线上路径；本报告会单独标注“未加载”。

---

### 2.2 流水覆盖：数据库级流水只覆盖银行账户和行业金库，玩家侧主要靠文件日志

**结论**

- 全仓只有 `T-CityLite.base/resources/[qb]/qb-banking/server.lua` 写 `bank_statements`（3 条 INSERT：123、142、164）；`custom-testing` 的银行套件只在注释里提到要查这张表，没有实际写入。
- `org_ledger` 只有 `custom-industry` 的 `Treasury` 写；`industry_audit` 也只有该资源写。行业组织动作是唯一“余额 + 流水 + 业务审计”三件套齐全的部分。
- 玩家侧其余绝大多数资金动作只经过 `EconomyService.fireAuditLog` → `qb-log:server:CreateLog` → `custom-logs` 的本地文件队列（5 秒批量落盘）和可选 Discord webhook；这不是可查询的账本，也没有业务 ref。
- 手机银行转账、工资、税、商店、加油、车库、市政厅证件、罚单缴纳、管理员 `givemoney` / `setmoney` 都不写 `bank_statements`。

**证据**

| 资金动作 | 落库？ | 落哪张表 | 证据 |
|---|---|---|---|
| 手机银行转账（在线/离线） | 否 | 无 | `T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua`:6-111 只有 `RemoveMoney` / `AddMoney` / `EconomyAddMoneyOffline`；全文件无 `bank_statements` / `INSERT` |
| 线下柜台存取、checking↔账户划拨、外部汇款 | 是（部分重复） | `bank_statements` | `T-CityLite.base/resources/[qb]/qb-banking/server.lua`:123、142、164；取款还额外在 363/380 再插一条，账户路径的 `RemoveMoney` 本身已在 164 插过一条 |
| 工资（paycheck） | 否 | 无 | `T-CityLite.base/resources/[qb]/qb-core/server/functions.lua`:437、453 调 `AddMoney('bank','paycheck')`；`PayCheckSociety=false` 见 `T-CityLite.base/resources/[qb]/qb-core/config.lua`:13 |
| 税（大额交易 / 跨组织 / 房产 / 武器 / 组织提现） | 否 | 无（组织提现写 `industry_audit`） | `T-CityLite.base/resources/[custom]/custom-taxes/server/transaction_monitor.lua`:58、106；`T-CityLite.base/resources/[custom]/custom-taxes/server/property_tax.lua`:258；`T-CityLite.base/resources/[custom]/custom-taxes/server/item_durability.lua`:150；`T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`:168-171、254-281 |
| 组织提现 / 季度分配 | 是 | `org_ledger` + `industry_audit` | `T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`:298-334、360-382；`T-CityLite.base/resources/[custom]/custom-industry/server/settlement.lua`:234-256 |
| 组织销售入账 | 是 | `org_ledger` + `industry_sales` + `industry_audit` | `T-CityLite.base/resources/[custom]/custom-industry/server/sale.lua`:441-450；卖单行与 `sale:<id>` ref 一一对应 |
| 商店购买（qb-inventory） | 否 | 无 | `T-CityLite.base/resources/[qb]/qb-inventory/server/main.lua`:470-472：`RemoveMoney('cash', price, 'shop-purchase')` 后直接 `AddItem` |
| 医疗账单（救护车） | 部分 | `bank_statements`（收款方账户） | `T-CityLite.base/resources/[qb]/qb-ambulancejob/server/main.lua`:106-108：付款方 `RemoveMoney('bank')`，`qb-banking:AddMoney('ambulance', ...)` 会写一条 account 流水 |
| 武器维修 | 否 | 无 | `T-CityLite.base/resources/[qb]/qb-weapons/server/main.lua`:114 直接 `RemoveMoney('cash', cost)`；`T-CityLite.base/resources/[custom]/custom-taxes/server/item_durability.lua`:150 走 `SinkWithdraw`，同样不落库 |
| 修车（qb-mechanicjob） | 未找到 | 无 | `T-CityLite.base/resources/[qb]/qb-mechanicjob/server/main.lua` 全文没有 `AddMoney` / `RemoveMoney` / `money` 命中；当前代码里没有修车扣费路径 |
| 加油 / 车库取车 / 复活 / 市政厅证件 / 罚单缴纳 | 否 | 无 | `T-CityLite.base/resources/[qb]/qb-fuel/server/main.lua`:48、61、77；`T-CityLite.base/resources/[qb]/qb-garages/server/main.lua`:401、406；`T-CityLite.base/resources/[qb]/qb-ambulancejob/server/main.lua`:397；`T-CityLite.base/resources/[qb]/qb-cityhall/server/main.lua`:176；`T-CityLite.base/resources/[custom]/custom-police/server/p1.lua`:195 |
| 车辆购买 / 玩家间车辆过户 | 部分 | `bank_statements`（车行 job 账户入账） | `T-CityLite.base/resources/[qb]/qb-vehicleshop/server/purchases.lua`:54、67、204：买家侧只有 qb-log，车行账户侧由 `qb-banking:AddMoney` 写流水 |
| 房产购买 | 部分 | `bank_statements`（realestate 账户入账） | `T-CityLite.base/resources/[qb]/qb-houses/server/main.lua`:328-330；但 `qb-houses` 当前不在启动集，实际不会发生 |
| 加密币兑换 / 买卖 / 转账 | 否 | 无 | `T-CityLite.base/resources/[qb]/qb-crypto/server/main.lua`:400、457、474、477、509；全文件没有写 `crypto_transactions`；`qb-crypto` 当前未加载 |
| 管理员 `givemoney` / `setmoney` | 否 | 无 | `T-CityLite.base/resources/[qb]/qb-core/server/commands.lua`:228-244 |
| 市场买卖（custom-market） | 否 | 无（只有 >5 万的 `custom-logs` 文本） | `T-CityLite.base/resources/[custom]/custom-market/server/main.lua`:216-220、264-276、285-289 |
| 罚单/发票（`phone_invoices`） | 表存在，0 行 | `phone_invoices` | 写入点在 `T-CityLite.base/resources/[custom]/custom-police/server/commands.lua`:259；`tests/architecture/table_owners.json`:109-112 明确记录“自研手机不读该表” |
| 加密交易历史（`crypto_transactions`） | 表存在，0 行 | 无写入者 | 全仓只有 `T-CityLite.base/resources/[qb]/qb-core/server/player.lua`:681 把它列入 `QBShared.PlayerTables`，没有任何 INSERT |
| 经济周快照（`economy_snapshots`） | 表存在，0 行 | 无写入者 | 全仓没有 `INSERT INTO economy_snapshots`；dashboard 把周报写到资源 JSON 文件，见 2.3 |

**风险**

- **没有一份“全服流水”**：`bank_statements` 是 qb-banking 的 UI 账本，字段绑定 `account_name`（checking/shared/job），不能承载手机转账、税、工资、商店等动作；`org_ledger` 只认 `org_id`。想做全局审计，必须新建一张业务无关的资金事件表，不能把这两张表硬拼起来。
- **文件日志不是对账依据**：`custom-logs` 按天分片、保留 30 天、失败时只打印一次警告；Discord webhook 默认还是空字符串（`T-CityLite.base/configs/modules/economy.cfg`:56），所以默认只有本地文件。重启、删日志、换机器之后就无法回放。
- **重复流水**：qb-banking 的账户取款会在 `RemoveMoney(accountName, ...)` 里写一条，再在 callback 里 `CreateBankStatement(...)` 写第二条；同一笔取款在 UI 里会出现两次。`openAccount` 也会分别给 shared 账户和 checking 各写一条。2 行 `bank_statements` 里暂时看不出来，是因为这些路径还没被真实玩家使用过。
- **日期字段会被 UPDATE 改写**：`bank_statements.date` 是 `timestamp ... ON UPDATE current_timestamp()`；`renameAccount` 执行 `UPDATE bank_statements SET account_name` 时会把该账户所有流水的 `date` 改成重命名时刻（`T-CityLite.base/resources/[qb]/qb-banking/server.lua`:555；表结构见附录 A.2），历史时间线会丢失。

---

### 2.3 税收去处：所有税最终都被销毁，没有市政账户，`economy_snapshots` 是“没人写”而不是“写失败”

**结论**

- 代码里接线了 5 类税：大额流入税 5%、跨组织/含 `transfer` 原因的 3%、房产购置印花税 2%、房产税（阶梯 0.3%–5%，按房产套数）、武器维修费；组织提现另有 20% 税。其中印花税依赖未加载的 `qb-houses`，武器维修的 `RepairItem` export 全仓没有调用方，所以运行实例里实际可能触发的是 4 类。**无论哪一类，钱都被 `EconomyService.RemoveMoney` 直接销毁**，没有任何账户收到它们。
- 没有“市政银行”：`bank_accounts` 的 22 行全是 `job` 类型，`mayor` 账户余额 0；税没有写入任何 job 账户。
- 车辆购置税 8% 是**空操作**：`qb-vehicleshop` 调 `custom-taxes:CollectVehiclePurchaseTax`，后者转到 `CollectPurchaseTax`，而它是 `_stub(...)` 返回 `true`；即使真调用 `SinkService.CalculateFee('vehicle_purchase_tax', ...)`，`CalculateFee` 也没有这个分支，会返回 0。
- `economy_snapshots` 0 行是因为**全仓没有任何 INSERT**；`economy-dashboard` 把同样的 KPI 写进资源目录下的 `telemetry_weekly.json`，不是写这张表。不是数据库写入失败。
- `SinkService` 的统计只在内存：`sinkStats` 由 `recordSink` 累加，`GetSinkStats` / `GetTotalSunk` / `TakeSnapshot` / `ResetStats` 没有任何资源调用；`custom-taxes` 的 `GetDailyTaxStats` 也没有调用方。重启即归零。

**证据**

| 税/费 | 触发点 | 税率/金额 | 扣款账户 | 去处 | 流水/统计 |
|---|---|---|---|---|---|
| 大额流入税 | `T-CityLite.base/resources/[custom]/custom-taxes/server/transaction_monitor.lua`:46-84 | 单笔 add ≥ $100k 扣 5% | 收款方 `bank` | **销毁** | `SinkService` 内存统计 + qb-log 文件 |
| 含 `transfer` 的玩家入账税 | `T-CityLite.base/resources/[custom]/custom-taxes/server/transaction_monitor.lua`:92-122 | add ≥ $50k 且 reason 含 `transfer` 扣 3% | 收款方 `bank` | **销毁** | 同上；与 5% 可叠加（≥$100k 的 transfer 实际 8%）。名字叫“跨组织”，实际不覆盖组织账户划拨 |
| 房产购置印花税 | `T-CityLite.base/resources/[custom]/custom-taxes/server/main.lua`:88-106 | 房价 2% | 买家 `bank` | **销毁** | 同上；hook 的是 `qb-houses:server:buyHouse`，但 `qb-houses` 未加载 |
| 房产税 | `T-CityLite.base/resources/[custom]/custom-taxes/server/property_tax.lua`:214-303 | 阶梯 0.3%–5% × 地段系数，每 72h | 玩家 `bank` | **销毁** | 同上；只在登录后 3 秒懒计算，在线跨周期不会再次触发 |
| 武器维修费 | `T-CityLite.base/resources/[custom]/custom-taxes/server/item_durability.lua`:145-164 | 配置的 `repairCost` | 玩家 `bank` | **销毁** | 同上；扣款失败也照样修复（返回值未检查）。注意：`RepairItem` export 全仓无调用方，实际武器维修走 `qb-weapons` 自己的 `cash` 扣款 |
| 组织提现税 | `T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`:238-281 | 20%（`industry_withdraw_tax_rate`，默认 0.20） | `org_treasury` 全额扣，个人银行只进净值 | **销毁** | `org_ledger` 记全额 `withdraw`；`industry_audit` 的 `treasury.withdraw` payload 里有 `tax_burned` |
| 车辆购置税 | `T-CityLite.base/resources/[qb]/qb-vehicleshop/server/purchases.lua`:69-74 | 注释写 8% | — | **0，未收** | `T-CityLite.base/resources/[custom]/custom-taxes/server/main.lua`:26-28、60-63 是 stub |
| ATM 手续费 | `T-CityLite.base/resources/[qb]/qb-core/config.lua`:326-330 | 2% | — | **0，无调用点** | `SinkService.CalculateFee` 有分支，但没有任何 `atm_fee` 调用 |
| 车辆维护 / 保释 / 扣押 / 保险 / 大修 | `T-CityLite.base/resources/[qb]/qb-core/config.lua`:331-390 | 各自配置 | — | **0，无调用点** | `CalculateFee` 只实现其中一部分（见下） |
| 市政厅证件费 | `T-CityLite.base/resources/[qb]/qb-cityhall/server/main.lua`:176 | 证件配置价 | 玩家 `cash` | **销毁** | 只有 qb-log；没有进 `mayor` |
| 医院账单 | `T-CityLite.base/resources/[qb]/qb-ambulancejob/server/main.lua`:106-108、132-134、146-147、161-162、176-177 | `Config.BillCost` | 玩家 `bank` | **进 ambulance job 账户** | `qb-banking:AddMoney` 写 `bank_statements` |
| 警局罚款 | `T-CityLite.base/resources/[custom]/custom-police/server/commands.lua`:250-257、`T-CityLite.base/resources/[custom]/custom-police/server/interactions.lua`:131-132 | 罚单金额 | 玩家 `bank`/`cash` | **进 police job 账户** | `bank_statements` |
| 罚单自助缴纳 | `T-CityLite.base/resources/[custom]/custom-police/server/p1.lua`:194-207 | `police_citations.amount` | 玩家 `bank` | **销毁** | 只有 qb-log；没有进 police 账户 |
| 车行售车 | `T-CityLite.base/resources/[qb]/qb-vehicleshop/server/purchases.lua`:204 | 车价 | 买家 `cash`/`bank` | **进 cardealer job 账户** | `bank_statements` |
| 房产购买 | `T-CityLite.base/resources/[qb]/qb-houses/server/main.lua`:328-330 | 房价 ×1.21，其中 18–25% 给 realestate | 买家 `bank` | **大部分销毁，小部分进 realestate 账户** | 收款侧 `bank_statements`；`qb-houses` 未加载 |

补充事实：

- `SinkService.CalculateFee` 实现的分支是 `transaction_tax`、`atm_fee`、`vehicle_maintenance`、`housing_tax`、`prison_bail`、`impound_fee`、`weapon_repair`；配置里还有 `vehicle_purchase_tax`、`vehicle_transfer_tax`、`vehicle_insurance`、`vehicle_overhaul`，这四类没有计算分支（`T-CityLite.base/resources/[qb]/qb-core/server/services/sink_service.lua`:124-163）。
- 5 个 `SinkWithdraw` 静态调用点里，`T-CityLite.base/resources/[custom]/custom-taxes/server/transaction_monitor.lua` 2 个、`T-CityLite.base/resources/[custom]/custom-taxes/server/property_tax.lua` 1 个是实际会跑的；`T-CityLite.base/resources/[custom]/custom-taxes/server/main.lua` 的印花税依赖 `qb-houses`，`T-CityLite.base/resources/[custom]/custom-taxes/server/item_durability.lua` 的维修 export 没有调用方。也就是说，`SinkService` 实际在线覆盖的税种比“5 个调用点”看起来更少。
- **离线入账绕过交易税**：离线收款走 `EconomyAddMoneyOffline`，它以 `src=-1` 触发 `QBCore:Server:OnMoneyChange`（`T-CityLite.base/resources/[qb]/qb-core/server/services/economy_service.lua`:324）；`transaction_monitor` 里 `SinkWithdraw(-1, ...)` 会因 `GetPlayer(-1)` 为 nil 返回 false，两个监听器的 fallback 也拿不到 Player，所以不会扣 5%/3%（`T-CityLite.base/resources/[custom]/custom-taxes/server/transaction_monitor.lua`:60-67、108-111）。手机离线转账因此是**免税通道**。
- **5% 并不只针对“交易”**：第一个监听器只检查 `action=add`、`moneytype=bank`、`amount>=100k`，没有 reason 过滤（`T-CityLite.base/resources/[custom]/custom-taxes/server/transaction_monitor.lua`:46-58）；任务奖励、季度分配等大额入账同样会被扣 5%，与 `transaction_tax` 的“玩家间大额交易印花税”描述不一致（`T-CityLite.base/resources/[qb]/qb-core/config.lua`:318-324）。3% 监听器会过滤 reason，但也只是 `reason:lower():match('transfer')` 的子串匹配，手机汇款的 `"Transfer from ..."` 会命中。
- **“跨组织转账税”并不覆盖组织账户划拨**：qb-banking 的账户侧 `AddMoney/RemoveMoney` 只改 `bank_accounts`，不触发 `QBCore:Server:OnMoneyChange`；3% 监听器收到的是玩家 `bank` 入账事件，所以真正的 job/gang 账户之间划拨不产生这条税。它实际税的是“reason 里带 transfer 的玩家入账”（手机汇款、外部汇款）。
- **季度结算还有一条隐藏销毁**：没有在线 Boss/成员时 `distributeQuarter` 不分配，随后 `Treasury.ApplySettlement` 把余额清零；这部分钱写一条 `settlement-clear` 流水后销毁（`T-CityLite.base/resources/[custom]/custom-industry/server/settlement.lua`:81-89、442-486）。它不是税，但同样会把组织资金从经济里拿走。
- `SinkService.ApplyTransactionTax` 没有任何调用方；`transaction_monitor` 自己硬编码 5% / 3% 和 100k / 50k 阈值，与 `QBConfig.Economy.Sinks.transaction_tax.rate=0.05`、`minAmount=10000` 并不一致（`T-CityLite.base/resources/[qb]/qb-core/config.lua`:319-324 对 `T-CityLite.base/resources/[custom]/custom-taxes/server/transaction_monitor.lua`:16-19）。
- `economy_snapshots` 的表结构（`week_start`、`total_inflow`、`total_outflow`、`total_sink`、`vehicle_count`、`house_count`、`global_multiplier`、`hot_activities`）与 dashboard 周报字段几乎一一对应，但 dashboard 在 `T-CityLite.base/resources/[system]/economy-dashboard/server/main.lua`:258 用 `SaveResourceFile` 写 JSON，没有 SQL INSERT。**这是“两条实现，一条没接上”，不是“写失败”。**

**风险**

- **税收不可对账**：所有税都是“扣掉就没了”，只有内存统计和文本日志。重启后无法回答“上周收了多少交易税、房产税、提现税”，也无法判断税负是否过重。
- **税率不是单一事实源**：同一语义同时存在于 qb-core 配置、custom-taxes 硬编码、custom-industry 配置三个地方，且有的配置根本没有读者（ATM、车辆维护、保释、扣押）。
- **产出口远多于回收口**：工资之外，qb-shops 送货（`T-CityLite.base/resources/[qb]/qb-shops/server/main.lua`:107、228）、police NPC callout（`T-CityLite.base/resources/[custom]/custom-police/server/p4_npc.lua`:273）、custom-market 卖单（`T-CityLite.base/resources/[custom]/custom-market/server/main.lua`:264-276）、core_economy 奖励（`T-CityLite.base/resources/[system]/core_economy/server/main.lua`:171、181）都直接加钱；对应的 sink 只有交易/房产/维修几类。
- **公开承诺与实现不符**：`qb-vehicleshop` 的注释与 `custom-taxes` 的“五大消耗口”都在描述 8% 购置税，但实际是 stub；如果按注释做经济推演，会高估回收能力。
- **市政/公共服务没有资金池**：医院、警局、车行、房产中介有 job 账户，但税不进这些账户；`mayor` 账户是 0。想做“市政预算/公共服务支出”时，没有可用的账户基础。

---

### 2.4 接口一致性：五个组件各管一段，存在两套奖励倍率、两套组织金库、四条转账实现

**结论**

- 五个被点名的组件并不是同一条链上的五个层，而是**五个不同年代的实现**：
  - `core_economy`：奖励网关（热度 × 全局倍率 × 玩家加成），只发钱，不记账、不持久化；
  - `custom-economy`：**空壳**。`fxmanifest` 明确写了 server/economy.lua removed，只剩 `T-CityLite.base/resources/[custom]/custom-economy/config.lua` 和一份过期的 `T-CityLite.base/resources/[custom]/custom-economy/data/economy_state.json`；
  - `SinkService`：销毁入口，但只有 5 个调用点；
  - `qb-banking`：个人 checking UI + job/gang/shared 账户账本 + `bank_statements`；
  - 手机银行：只做个人 bank → 手机号的转账，是**第二条转账实现**。
- 另外还有三个必须一起看的组件：`core-framework` 的 `Bus.economy`（AddScaled/Transfer 便利层）、`custom-industry` 的 `Treasury`（组织金库唯一写入口）、`custom-taxes`（税/费调用方）。
- **重复实现**：
  1. 玩家转账有 4 份代码：`T-CityLite.base/resources/[qb]/qb-core/server/services/economy_service.lua`:262 的 `TransferMoney`（无调用方）、`T-CityLite.base/resources/[standalone]/core-framework/services/economy_service.lua`:104 的 `Transfer`（只注册了 export，无调用方）、`qb-banking` 的 `internalTransfer` / `externalTransfer`、手机银行的 `bankTransfer`。实际在线的是后两份。
  2. 奖励倍率有 2 套：`core_economy` 用 `economy_global_multiplier` / `economy_reward_scale`（倍率，1.0 = 1x），`core-framework` 的 `AddScaled` 用 `economy_wage_multiplier`（百分数，默认 100 → 1.0）。两者单位不同，且 `custom-market` / `custom-cartel` 走后者，`custom-quest` / 手机 jobboard 走前者。
  3. 组织金库有 2 套：`org_treasury`（bigint、唯一 ref、周额度、20% 税、审计）与 `bank_accounts` 的 job/gang 账户（int、无 ref、无周额度、无税、可以有负数）。
  4. 审计有 3 套：`bank_statements`（银行 UI）、`custom-logs` 文件/Discord（全量但不可查）、`org_ledger` + `industry_audit`（行业）。
  5. 配置有 2 份：`T-CityLite.base/resources/[custom]/custom-economy/config.lua`:23-34 与 `T-CityLite.base/resources/[custom]/custom-main/config/config.lua`:43-54 定义了同一组 `QBConfig.Custom.Economy` 键；全仓没有任何读者。
  6. 税有 2 个监听器挂在同一个 `QBCore:Server:OnMoneyChange` 上：`T-CityLite.base/resources/[custom]/custom-taxes/server/transaction_monitor.lua`:46 和 :92，同一笔 ≥$100k 的 transfer 会被叠加扣 5% + 3%。

**证据**

| 组件 | 管什么 | 不管什么 | 现状 / 重复点 |
|---|---|---|---|
| `core_economy` | 奖励计算与发放：`TriggerReward`，热度衰减、全局乘数、玩家 bonus | 不持久化、不校验金额上限（最终交给 `AddMoney`）、不记账 | `T-CityLite.base/resources/[system]/core_economy/server/main.lua`:111-123、145-229；工资缩放另在 `T-CityLite.base/resources/[system]/core_economy/server/salary_scale.lua`:112-141 |
| `custom-economy` | 只加载 `T-CityLite.base/resources/[custom]/custom-economy/config.lua`；服务端逻辑已删除 | 不注册 export、不读写 `T-CityLite.base/resources/[custom]/custom-economy/data/economy_state.json`、不参与任何运行时 | `T-CityLite.base/resources/[custom]/custom-economy/fxmanifest.lua`:15-17；`T-CityLite.base/resources/[custom]/custom-economy/data/economy_state.json` 的 `SavedAt` 是 2026-06-05，`RewardScale=1.4` 与 `T-CityLite.base/configs/modules/economy.cfg` 的 1.0 不一致，且无人读取 |
| `SinkService` | `Withdraw` / `CalculateFee` / 内存 `sinkStats` | 不写 DB、不区分税种去向、统计无人消费 | `T-CityLite.base/resources/[qb]/qb-core/server/services/sink_service.lua`:70-112、180-215；只有 `custom-taxes` 的 5 个静态调用点，其中 2 个实际无消费者 |
| `qb-banking` | 个人 checking 的存取/转账、job/gang/shared 账户、`bank_statements` | 不做税、不做组织金库、不知道 office treasury；账户侧无金额校验，资金回调也没有账户级授权（S0） | `T-CityLite.base/resources/[qb]/qb-banking/server.lua`:58-171、348-511；`bank_accounts` / `bank_statements` 甚至没有登记在 `T-CityLite.base/tests/architecture/table_owners.json` |
| 手机银行 | 个人 `bank` → 手机号，在线/离线都可 | 不做存取、不做流水、不做冷却、限额只有 10 万 | `T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua`:6-111；UI 见 `T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Banking.svelte`:43-79 |
| `core-framework` `Bus.economy` | `AddScaled`（工资倍率）、`Transfer`（离线交给 owner） | 不校验 500 万（AddScaled 最终走 `AddMoney`）、不记账 | `T-CityLite.base/resources/[standalone]/core-framework/services/economy_service.lua`:13-22、39-73、104-154；`T-CityLite.base/resources/[standalone]/core-framework/bus.lua`:160-171 |
| `custom-industry` `Treasury` | 组织金库唯一写入口、余额守卫、唯一 ref、周额度、20% 税、`org_ledger`、结算 | 不管个人钱、不管 job/gang 账户 | `T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`:1-15、349-385、446-493；这是全仓最完整的一套资金不变量 |
| `custom-taxes` | 房产税、武器维修、交易监控、车辆/房产购置 hook | 车辆购置税是 stub；ATM/维护/保释/扣押没有调用 | `T-CityLite.base/resources/[custom]/custom-taxes/server/main.lua`:26-37、60-63；`T-CityLite.base/resources/[custom]/custom-taxes/fxmanifest.lua`:21-29 |
| `economy-dashboard` | 内存聚合 + 每小时快照 + 每周 JSON 报告 + `/econ` 命令 | 不写 `economy_snapshots`、不回写 convar、不做自适应 | `T-CityLite.base/resources/[system]/economy-dashboard/server/main.lua`:60-102、171-202、206-268 |

**风险**

- 同一个“奖励”语义，走 `core_economy:TriggerReward` 和走 `core-framework:service_economy_AddScaled` 会得到不同的倍率与审计；`custom-quest` 的配置键还叫 `UseAddScaledMoney`，但实际调用的是 `TriggerReward`（`T-CityLite.base/resources/[custom]/custom-quest/server/quest_rewards.lua`:90-113），名字与实现已经分叉。
- 同一个“组织金库”语义，在两套表上规则不同。Boss 从 `bank_accounts` 取 job 账户没有周额度、没有税；从 `org_treasury` 取有 25,000/周和 20% 税。运营很难向玩家解释“为什么这个组织的钱能随便提，那个不能”。
- `custom-economy` 作为空壳仍被 ensure（`T-CityLite.base/configs/modules/custom.cfg`:15），`custom-testing` 的 07 套件还在用 `local hasAddScaledMoney = true` 假装断言它的 `AddScaledMoney` export；这是最典型的“文档/测试/代码三方不一致”。
- `T-CityLite.base/tests/architecture/table_owners.json` 没有登记 `bank_accounts` / `bank_statements`，`T-CityLite.base/tests/architecture/query_allowlist.json` 也没有它们；`T-CityLite.base/tests/architecture/test_query_discipline.py`:41-47 只扫 4 个目录，至少这条闸门扫不到 qb-banking 的 `SELECT *`。
- `T-CityLite.base/economy_baseline.json` 定义了起始现金/银行、目标时薪、稀有度倍率，但全仓没有 Lua 代码读取它（grep 只命中注释/文档/JSON 自身）；`qb-shops` 的动态定价只用 `economy_reward_scale` 乘基础价（`T-CityLite.base/resources/[qb]/qb-shops/server/main.lua`:46-60）。`economy_price_scale` 同样没有运行时读者。

---

### 2.5 性能：玩家侧是内存优先，但银行流水同步写、启动全表载入、手机离线查询全表扫

**结论**

- 玩家侧 `EconomyService` 本身是内存操作，单次 Add/Remove 不直接写 SQL；真正的持久化由 `PersistenceManager` 批量刷盘。这一点是对的。
- 但每一笔玩家资金变动会同时触发：`UpdatePlayerData()`（完整 PlayerData 回推客户端）、3 个客户端/服务端事件、`fireAuditLog` → qb-log → `custom-logs` 文件队列（每 5 秒 flush），以及最多 5 个 `QBCore:Server:OnMoneyChange` 监听器（dashboard、security、transaction_monitor ×2、custom-director live_events）。`fireAuditLog` 对**每一笔**金额都调用日志，`amount > 100000` 只决定是否 `tagEveryone`，不决定是否写（`T-CityLite.base/resources/[qb]/qb-core/server/services/economy_service.lua`:100-104）。
- qb-banking 的流水是在交易路径里同步 `MySQL.insert.await`（`T-CityLite.base/resources/[qb]/qb-banking/server.lua`:123、142、164）；启动时用 `SELECT * FROM bank_accounts` 和 `SELECT * FROM bank_statements` 把全表读进内存（682、696），没有 LIMIT、没有分页、没有保留策略。
- 手机离线转账按手机号查 `players`：`JSON_UNQUOTE(JSON_EXTRACT(charinfo, '$.phone')) = ?`（`T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua`:59-65）。DB 里其实已经有 `phone_number` 虚拟列和 `idx_players_phone` 索引（`SHOW CREATE TABLE players`），但这条 SQL 没用它们；代码里的 TODO 说“Step 3 再加虚拟列/索引”，实际是**列和索引已经在了，查询没接上**。当前 `players` 只有 4 行，规模上来就是全表扫描。
- 行业卖单是 6 次同步 SQL：库存 CAS、配额 CAS、卖单 INSERT、金库 UPDATE、余额 SELECT、流水 INSERT（`T-CityLite.base/resources/[custom]/custom-industry/server/sale.lua`:13-14、441-450 + `T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`:359-382）。行业提现约 3 次。
- dashboard 每小时对 `player_vehicles` / `player_houses` 做 `COUNT(*)` 全表聚合（`T-CityLite.base/resources/[system]/economy-dashboard/server/main.lua`:144-152），每周写一次 JSON；`agent_economy_metrics` 是 `GROUP BY job` 的视图，查询时也扫全 `players`。

**证据**

| 热路径 | 同步 DB / 全表行为 | 证据 |
|---|---|---|
| `EconomyService.AddMoney/RemoveMoney` | 0 次同步 SQL；O(在线玩家数) 的 `getPlayerByCitizenId` 线性查找；每笔触发 5 个监听器 + 1 次完整客户端同步 | `T-CityLite.base/resources/[qb]/qb-core/server/services/economy_service.lua`:32-40、115-193；监听器见 2.5 首段 |
| qb-banking 存取/转账 | 每次 1–2 次 `INSERT ... await`；同一笔取款可能插 2 条 | `T-CityLite.base/resources/[qb]/qb-banking/server.lua`:123、142、164、363、380 |
| qb-banking 启动 | 2 次无 LIMIT 的 `SELECT *`，把全部账户和全部历史流水放进 Lua 表 | `T-CityLite.base/resources/[qb]/qb-banking/server.lua`:681-693、695-707 |
| 手机离线转账 | SQL 仍用 `JSON_EXTRACT`，未用现成的 `phone_number` 索引；再加异步 `AddMoneyOffline` | `T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua`:59-65、87-105；`SHOW CREATE TABLE players` 里已有 `phone_number` + `idx_players_phone` |
| 行业卖单 | 约 6 次同步 SQL；单笔卖单期间还持有配额/库存的 CAS 逻辑 | `T-CityLite.base/resources/[custom]/custom-industry/server/sale.lua`:13-14、441-450；`T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`:359-382 |
| 行业提现 | UPDATE → SELECT → INSERT 三条同步 SQL，再加一次 `AddMoney` | `T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`:247-282、359-382 |
| 周报 | 每小时 `COUNT(*)` 两张大表；每周 `SaveResourceFile` 写 JSON | `T-CityLite.base/resources/[system]/economy-dashboard/server/main.lua`:144-152、258 |
| 审计落盘 | 文件写入是 5 秒批量队列；如果 webhook 非空，每笔资金动作还会发一次 Discord HTTP | `T-CityLite.base/resources/[custom]/custom-logs/server/logs.lua`:108-119、173-178、241-255；`T-CityLite.base/configs/modules/economy.cfg`:56 当前为空 |

**索引与“按玩家查最近 N 条”**

- `bank_statements` 的索引是 `KEY citizenid (citizenid)` 和 `KEY idx_bank_statements_date (date)`，没有 `(citizenid, date)` 复合索引；代码里也**没有**“按 citizenid 查最近 N 条”的 SQL——`openBank` 直接把该玩家所有 checking 流水从内存数组平铺返回。也就是说，既没有查询，也没有支撑该查询的索引。
- `org_ledger` 有 `UNIQUE (org_id, ref)` 和 `KEY idx_org_created (org_id, created_at)`；`Treasury.GetLedger` 按 `org_id` 过滤、`ORDER BY id DESC LIMIT ?`，过滤能走索引，排序不完全是索引顺序（`T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`:510-523）。
- `industry_audit` 有 `KEY idx_org_created (org_id, created_at)`，与“按组织看最近审计”匹配。
- `crypto_transactions` 有 `KEY citizenid`，但 0 行、无写入者。
- 手机号查询本来有索引支撑：`players.phone_number` 是 `charinfo.$.phone` 的虚拟生成列，且有 `idx_players_phone`；问题是 `custom-phone` 的 SQL 没用这个列。这是“索引有了、查询没接上”，不是“缺索引”。

**风险**

- 现在数据量很小（bank_statements 2 行），看不出问题；一旦银行历史到几十万行，启动时 `SELECT *` 会把内存和启动时间一起拉长，`openBank` 每次全量平铺也会越来越慢。
- 每一次小店购买、工资、税都会触发完整日志链；如果运营配置了 Discord webhook，等于把每一笔小额交易都发一次 HTTP，既慢又泄露玩家信息。
- dashboard 的 inflow/outflow 把玩家间转账同时计入两边（`T-CityLite.base/resources/[system]/economy-dashboard/server/main.lua`:60-73）：`netFlow` 会抵消，但 `totalInflow` 和 `sinkRatio` 会被大额转账放大/稀释，不能直接当“货币投放量”用。
- 没有压测数据。本文的“性能”结论都是静态复杂度与代码路径，不代表真机吞吐；这一项标为**未跑**。

---

### 2.6 安全：玩家侧校验已收敛，但 qb-banking 账户侧有可复制/销毁资金的代码路径

**先记已经做对的部分**

- `SecurityService.ValidateAmount` 是唯一的金额校验实现：非数字 / NaN / ±inf / 负数 / 0（除非 `allowZero`）/ 超 500 万一律拒绝，不夹取（`T-CityLite.base/resources/[qb]/qb-core/server/services/security_service.lua`:168-181）。`AddMoney` / `RemoveMoney` / `SetMoney` 三个入口都接了这一条。**单笔阈值是 5,000,000，不是 999,999**；`999999` 在玩家侧是合法金额（`T-CityLite.base/resources/[qb]/qb-core/server/services/security_service.lua`:19、175-179）。
- 离线入账 `EconomyAddMoneyOffline` 有货币白名单、正数检查、`affectedRows` 检查，并用 `JSON_SET` 算术 + `ROUND(...,2)`，避免了“先读整块 JSON 再写回”的丢更新（`T-CityLite.base/resources/[qb]/qb-core/server/services/economy_service.lua`:297-334）。
- 行业金库有三条硬不变量：余额判断与扣减在同一条 UPDATE、先改余额再插流水且失败补偿、`org_ledger.uniq_org_ref` 做幂等（`T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`:1-15、349-385）。
- 手机离线汇款在入账失败时会退回发送方（`T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua`:101-104）；罚单缴纳用“先 claim 再扣款”（`T-CityLite.base/resources/[custom]/custom-police/server/p1.lua`:180-201）；武器维修先扣枪再扣钱，钱不够会把枪还回去（`T-CityLite.base/resources/[qb]/qb-weapons/server/main.lua`:108-119）。

**风险表**

| 编号 | 风险 | 证据 | 影响 |
|---|---|---|---|
| S0 | **qb-banking 的资金回调缺少账户级授权**：`withdraw` / `deposit` / `internalTransfer` / `externalTransfer` 只对 `account_type == 'job'` / `'gang'` 做检查，而且判断写成 `job.name ~= accountName and not job.isboss`——任何 job 的 Boss 都能操作任意 job 账户，本 job 的非 Boss 员工也能操作本 job 账户；`shared` 账户则完全没有 `citizenid` / `users` 校验，任何玩家只要知道账户名就能提款/划拨。`openBank` 里的 `hasAccess` 只过滤 UI 列表，回调不复验；shared 流水的 `CreateBankStatement` 还会把记录写到调用者 citizenid 名下（113-121），受害者 UI 看不到。 | `T-CityLite.base/resources/[qb]/qb-banking/server.lua`:366-382（withdraw）、403-417（deposit）、449-469（internalTransfer）、494-510（externalTransfer）；`hasAccess` 在 234-243 只用于 openBank 返回值；`CreateBankStatement` 在 113-121 | **P0**：可清空任意 shared 账户；任何 Boss 可清空任意 job 账户；这是宪法①“NUI 隐藏 ≠ 权限”的直接违反。代码路径已核实，**未在真机复现**。 |
| S1 | **qb-banking 多处忽略 `RemoveMoney` / `AddMoney` 返回值**：`openAccount` 先扣 bank 再建户，`deposit` 先扣 cash 再给账户加钱，`internalTransfer` 先扣 checking 再给 shared 账户加钱，`withdraw` 先扣账户再给 cash。金额超过 500 万时，玩家侧 `RemoveMoney` 会拒绝，但账户侧 `AddMoney`（qb-banking 自己的实现）没有上限，照样加钱；反过来，账户侧扣款成功后 `AddMoney('cash', >5M)` 会拒绝，钱被销毁。 | `T-CityLite.base/resources/[qb]/qb-banking/server.lua`:527-530（openAccount）、398-400（checking deposit）、414-415（account deposit）、440-447（internalTransfer checking→shared）、361-363（checking withdraw）、378-380（account withdraw） | **P0**：有 >500 万 cash 的玩家可向 shared/job 账户“存款” 600 万，cash 不减少、账户 +600 万；有 >500 万的 bank 可 `openAccount` 白拿 600 万；反向提现会销毁资金。代码路径已核实，**未在真机复现**。 |
| S2 | **账户侧没有接入统一金额校验**：`qb-banking` 的 `AddMoney` / `RemoveMoney` 只做内存加减和 SQL，不检查 NaN/inf/负数/500 万/整数；`RemoveMoney` 甚至没有余额守卫。账户余额列是 `int(11)`，而回调接受小数，MySQL 会四舍五入（实测 `CAST(100.5 AS SIGNED)=101`、`CAST(99.5 AS SIGNED)=100`），内存余额与 DB/流水可能分叉。 | `T-CityLite.base/resources/[qb]/qb-banking/server.lua`:129-171；`bank_accounts.account_balance int(11)` 见 `SHOW CREATE TABLE bank_accounts`；mysql `SELECT CAST(100.5 AS SIGNED)` 实测 101 | **P0/P1**：可被小数存取反复利用造成账面漂移；任何调用方都能把账户扣成负数。 |
| S3 | **手机转账无速率限制、无幂等 ref、无流水**：每次回调都是一次完整转账；客户端重试/连点就是第二笔；离线路径没有 `requestId`，只有“失败回滚”。 | `T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua`:6-111；全文件无 rate limit / ref / INSERT | **P1**：重复付款、无审计、可被脚本高频调用（每次还会打一条日志/可能的 webhook）。 |
| S4 | **`EconomyAddMoneyOffline` 不检查收款人是否在线，也没有幂等 ref**：先按 citizenid 直接写 DB；如果收款人在查询与写入之间上线，内存里的 PlayerData 会在下一次 `PersistenceManager` 整行 upsert 时覆盖这次入账；调用方重试也可能重复入账。 | `T-CityLite.base/resources/[qb]/qb-core/server/services/economy_service.lua`:299-334；`T-CityLite.base/resources/[qb]/qb-core/server/services/persistence_manager.lua`:31 的 `ON DUPLICATE KEY UPDATE money = :money` | **P1**：离线收款可能丢钱/重复；手机、crypto、core-framework 三个调用方共享这个风险。 |
| S5 | **车辆购买先 INSERT 车辆、后扣款，且扣款返回值被忽略**：DB insert 是异步 fire-and-forget，`RemoveMoney` 不检查；如果金额超 500 万或扣款失败，车已经落库（或扣款成功但 INSERT 失败，钱没了车也没有）。 | `T-CityLite.base/resources/[qb]/qb-vehicleshop/server/purchases.lua`:54-67；调用入口 `:126-135` | **P1/P2**：取决于在售车价是否可能 >500 万；属于非原子写。 |
| S6 | **qb-crypto 的 Buy/Sell 忽略扣款返回值**：`BuyCrypto` 只检查 `bank >= total_price`，然后忽略 `RemoveMoney` 的 false，继续 `AddMoney('crypto', Coins)`；当 `total_price > 500 万` 而 `Coins <= 500 万` 时，bank 没扣、crypto 到账。`SellCrypto` 反过来先扣 crypto、再给 bank，`AddMoney` 失败则 crypto 被销毁。 | `T-CityLite.base/resources/[qb]/qb-crypto/server/main.lua`:445-462、464-482 | **P1（若启用）**：资源当前不在启动集，属于潜在漏洞；重新 ensure 前必须修。 |
| S7 | **`dailyLimit` 配置没有任何读者；ATM 需要 `bank_card`，但 `orderCard` 已被禁用、全仓没有发放 `bank_card` 的代码** | `T-CityLite.base/resources/[qb]/qb-banking/config.lua`:4-6 与 `T-CityLite.base/resources/[qb]/qb-banking/server.lua`:283-346、513-515；全仓 grep `bank_card` 只有物品定义、ATM 检查和 useable 注册 | **P2**：日限额是假的；ATM 实际不可达，柜台与手机规则继续分叉。 |
| S8 | **`bank_statements.reason` 只有 `varchar(50)`，客户端 memo 不截断，数据库是 STRICT 模式**：超长 memo 会让 `INSERT` 失败；此时钱已经动过，callback 返回错误，玩家会重试（未实际插入超长行，按 STRICT 语义推断）。 | `SHOW CREATE TABLE bank_statements`；`SELECT @@sql_mode` 实测含 `STRICT_TRANS_TABLES`；`T-CityLite.base/resources/[qb]/qb-banking/server.lua`:356-357、363 | **P2**：账面与玩家感知不一致；极端情况下重复操作。 |
| S9 | **`deleteAccount` 先退款再删账户，非事务**：退款 `AddMoney` 的返回值未检查；如果退款失败（例如余额超过 500 万），账户仍会被删，钱凭空消失；如果 `DELETE` 失败，玩家已经拿到退款、账户还在，重试会再退一次。 | `T-CityLite.base/resources/[qb]/qb-banking/server.lua`:572-592 | **P2**：仅账户所有者可触发，但会造成资金损失或重复退款。 |
| S10 | **`givecash` 忽略扣款/入账返回值**：金额 >500 万时两边的 `Add/RemoveMoney` 都会拒绝，但命令仍提示成功。 | `T-CityLite.base/resources/[qb]/qb-banking/server.lua`:711-730 | **P3**：不产生钱，但会产生错误反馈。 |
| S11 | **退款/兑换/转账类动作普遍没有 ref**：手机、qb-banking、qb-core 的 `TransferMoney` 都没有 ref；只有行业金库有。 | `T-CityLite.base/resources/[qb]/qb-core/server/services/economy_service.lua`:262-280；`T-CityLite.base/resources/[qb]/qb-banking/server.lua`:420-511；`T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua`:6-111 | **P1/P2**：动作可重试但不可重放；网络重试与玩家连点无法区分。 |
| S12 | **离线入账绕过交易税**：`AddMoneyOffline` 以 `src=-1` 触发 `OnMoneyChange`，`transaction_monitor` 的 `SinkWithdraw` 拿不到 Player，5% / 3% 都不扣；手机离线转账因此免税。 | `T-CityLite.base/resources/[qb]/qb-core/server/services/economy_service.lua`:324；`T-CityLite.base/resources/[custom]/custom-taxes/server/transaction_monitor.lua`:60-67、108-111 | **P1**：大额转账可以故意发给离线玩家来避税，税基被绕开。 |
| S13 | **custom-market 卖单先删物品、后付款，且把 `pcall` 成功当成付款成功**：`pcall` 只判断调用有没有抛错，不检查 `AddScaled` 返回 0（AddMoney 失败时它返回 0）；总价 >500 万或 AddMoney 拒绝时，卖家物品已删、钱未到，也不会走 fallback。 | `T-CityLite.base/resources/[custom]/custom-market/server/main.lua`:259-276；`T-CityLite.base/resources/[standalone]/core-framework/services/economy_service.lua`:39-56 | **P2**：卖家可能钱货两空；不产生通胀，但会造成玩家资产损失。 |

**速率限制现状**

| 入口 | 限制 | 证据 |
|---|---|---|
| qb-banking withdraw / deposit / transfer | 同玩家同 action 2 秒 | `T-CityLite.base/resources/[qb]/qb-banking/server.lua`:23-36 |
| 手机银行转账 | 无 | `T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua`:6-111 |
| qb-crypto 买/卖/转 | 无 | `T-CityLite.base/resources/[qb]/qb-crypto/server/main.lua`:445-529 |
| 行业提现 | 同组织串行 + 每周额度 25,000 | `T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`:216-236 |
| `custom-security` 的 `RateLimitMs` | 只覆盖 `shop_purchase` | `T-CityLite.base/resources/[custom]/custom-security/server/security.lua`:171-175 |

**风险（总结）**

- 本轮最严重的问题有两个：① qb-banking 的资金回调没有账户级授权（S0），shared 账户可被非成员操作，job 账户的 Boss 判断写错后任何 Boss 都能操作任意 job 账户；② 同一批回调忽略扣款返回值（S1），金额超过 500 万时能凭空给账户加钱或销毁资金。玩家侧的 500 万校验保护不了 `bank_accounts`。
- 所有“无 ref”的转账都不可幂等；行业金库已经给出了正确样板，但还没推广到银行/手机。
- “服务端权威”的边界目前停在 `players.money`；账户表和行业表是另外两个需要各自守卫的权威层。

---

### 2.7 语义：五层货币边界大体清楚，但“组织金库”有两套规则，“市政”这一层不存在

**结论**

- 仓库里实际有 **6 个资金层**（不是 5 个）：现金、个人银行、`org_treasury` 组织金库、`bank_accounts` 的 job/gang/shared 账户、加密币、以及“不存在的市政层”。前五层都有明确的存储与写入口，但第 3、4 层都叫“组织/公共资金”，规则完全不同。
- `checking` 是 qb-banking 的**虚拟账户**：它不在 `bank_accounts` 里，余额直接取 `Player.PlayerData.money.bank`；`bank_statements` 用 `citizenid + account_name='checking'` 表示个人流水，用 `account_name` 表示 shared/job 流水。这是把两种语义压进了一张表。
- 没有市政银行/公共财政账户。`bank_accounts` 的 22 行全部是 `job`（含 `mayor`，余额 0）；税全部销毁；医院/警局/车行/房产中介的 job 账户收的是服务费，不是税。
- 现金和加密币不允许负数（`DontAllowMinus`）；个人银行允许最低 -5,000（`MinusLimit`）；`org_treasury` 不允许负数（UPDATE 守卫）；`bank_accounts` 账户侧没有负数守卫。
- “哪都能花”在**账户层**是成立的：qb-banking 的 `withdraw` / `deposit` / `internalTransfer` / `externalTransfer` 没有对 shared 账户做成员校验，job/gang 的 boss 判断也写错了（任何 Boss 可操作任意 job 账户）。`openBank` 的权限过滤只影响 UI 展示，服务端回调只要知道账户名就会执行（S0）。钱类型本身仍由服务端选择或配置决定，没有找到客户端直接指定 `moneytype` 的入口；资源层任何服务端资源也都可以调 `Player.Functions.RemoveMoney` 或 qb-banking 的账户 Add/Remove export。

**证据**

| 层 | 存储 | 写入口 | 负数规则 | 流水 | 谁能花 |
|---|---|---|---|---|---|
| 现金 | `players.money.cash` JSON | `Player.Functions.*` / `EconomyService` | 不允许 <0（`DontAllowMinus`） | 只有 qb-log 文件 | 商店、加油、车库、市政厅、罚单；银行存取 |
| 个人银行 | `players.money.bank` JSON | 同上 | 最低 -5,000（`MinusLimit`） | 仅 qb-banking 动作写 `bank_statements`；其余 qb-log | 费用、税、工资、转账、手机转账 |
| 组织金库（行业） | `org_treasury.balance` bigint | `custom-industry` 的 `Treasury.Deposit/Withdraw` | 不允许 <0（同一条 UPDATE 守卫） | `org_ledger` + `industry_audit` | 仅 Boss 提现，25,000/周额度 + 20% 税；结算按比例分配给在线成员 |
| job/gang/shared 账户 | `bank_accounts.account_balance` int | `qb-banking` 的 `AddMoney/RemoveMoney` | 没有守卫，可负 | `bank_statements` | UI 设计是 job/gang Boss 或 shared 用户；服务端实际未校验 shared 成员、Boss 判断写错（S0） |
| 市政/公共财政 | **不存在** | — | — | — | 税直接销毁；`mayor` 只是 0 余额的 job 账户 |
| 加密币 | `players.money.crypto` JSON | `Player.Functions.*`；qb-crypto 买卖/转账 | 不允许 <0（`DontAllowMinus`） | 无（`crypto_transactions` 0 行、无写入者） | 只有 qb-crypto；该资源当前未加载，等于冻结 |

**线下银行 vs 手机银行**

| 维度 | qb-banking 柜台/ATM | 手机 Maze Bank |
|---|---|---|
| 功能 | checking 存取、job/gang/shared 账户存取与划拨、外部汇款、ATM | 只做个人 `bank` → 手机号转账；存取必须线下 |
| 入口 | 柜台回调 `openBank`；ATM 需要 `bank_card` | 手机 App 回调 `phone:server:bankTransfer` |
| 单笔上限 | 玩家侧受 500 万 `ValidateAmount`；shared/job 账户侧无上限 | 100,000（硬编码） |
| 日限额 | `Config.dailyLimit=5000` / `useDailyLimit=true`，**无读者** | 无 |
| 冷却 | 同 action 2 秒 | 无 |
| 对手方 | `externalTransfer` 要求目标在线；`internalTransfer` 只能在本人可访问账户间 | 在线/离线都支持（离线直接改 `players.money`） |
| 流水 | `bank_statements`（部分路径重复） | 无；只有 qb-log 文件 |
| 手续费 | 无（`atm_fee` 配置未调用） | 无 |
| 失败回滚 | 多处不回滚（见 S1） | 离线入账失败会退回发送方 |

**风险**

- “组织金库”一词在玩家/运营语境里会同时指 `org_treasury` 和 job 账户；两者权限、税、额度、负数规则都不同。只要一个组织同时拥有 job 账户和行业金库，就会出现“从哪边提更划算”的套利解释成本（目前没有直接转账通道，但规则不一致本身就会制造误解）。
- `bank_accounts` 的 job/gang 账户是服务费的真实归集地（医院、警局、车行、房产），但账户侧没有金额校验、没有负数守卫、没有周额度；更严重的是授权判断写错（S0）：任何 Boss 可提空任意 job 账户，任何玩家可提空任意 shared 账户。服务方的再投入没有制度约束。
- `mayor` 账户余额 0 且没有任何税流入，说明“市政预算”只是概念，不是实现；任何“公共财政”设计都需要先建账户和资金流，而不是复用 job 账户。
- 加密币层当前是**冻结**的：`qb-crypto` 不在启动集，`crypto_transactions` 0 行、无写入者；如果玩家通过其他路径拿到 crypto，只能看不能花（除非重新加载 qb-crypto，而那会同时带回 S6）。

---

## 3. 原则 × 现状矩阵

| # | 原则 | 状态 | 一行证据 |
|---|---|---|---|
| 1 | 唯一写入口 + 唯一校验 | **部分** | `players.money` 只有 owner 1 条 `JSON_SET`，但 `bank_accounts` 有 5 条直接余额 SQL、`org_treasury` 有 3 条；三套账本各自为政（2.1） |
| 2 | 每笔资金变动有可对账的复式流水 | **缺失** | `bank_statements` 只有 2 行、`economy_snapshots` 0 行；手机/工资/税/商店只有文件日志（2.2） |
| 3 | 货币分层，层间只能显式跨越 | **部分** | 现金/银行/行业金库/账户/加密币都有存储，但“组织金库”对应 `org_treasury` 与 `bank_accounts` 两套规则（2.7） |
| 4 | 税与费有明确归宿且可查询 | **部分** | 税全部销毁、没有市政账户；`SinkService` 统计只在内存且无人调用；`economy_snapshots` 无写入者（2.3） |
| 5 | 金额校验统一且是拒绝语义 | **部分** | 玩家侧 `ValidateAmount` 很完整；qb-banking 账户侧完全没有接入，且 `int` 列会四舍五入小数（2.6 S2） |
| 6 | 扣款/入账原子，可重试动作幂等 | **部分** | 行业 `Treasury` 有唯一 ref + 余额守卫 + 补偿；qb-banking/手机转账无 ref、无回滚（2.6 S1/S3/S11） |
| 7 | 产出与回收闭环且可观测 | **缺失** | 工资是纯 faucet（`PayCheckSociety=false`）；全仓无 `SetConvar` 回写 `economy_reward_scale`，`custom-economy` 服务端已删；SinkService 只有 5 个静态调用点（2.3/2.4） |
| 8 | 观测/审计离开交易热路径 | **部分** | 玩家钱是内存优先；但 qb-banking 每次存取 `await` 插流水、启动 `SELECT *` 全表载入、手机离线按手机号全表扫（2.5） |
| 9 | 权限最小化，限额/冷却服务端执行 | **部分** | qb-banking 有 2 秒冷却，但 shared 账户回调无成员校验、job 账户 Boss 判断写错（S0）；手机转账无冷却，`dailyLimit` 无读者，ATM 无卡可用（2.6/2.7） |
| 10 | 关键路径有会失败的测试，闸门覆盖真实写点 | **部分** | 22 条经济架构测试 + 43 条行业测试通过，但 `query_discipline` 只扫 4 个目录，`custom-testing` 的 07 套件断言硬编码 true（2.4/附录 A） |

---

## 4. 优先表

> **估工**是单人熟悉本仓后的粗估，不含真机验证窗口；**证据强度**里“强（静态）”表示代码 + SQL 行为已核实，但没有在运行实例上复现利用。P0 = 先修再开新功能；P1 = 下个迭代；P2 = 排期；P3 = 清理。

| 项 | 类型 | 证据强度 | 影响面 | 估工 | 依赖 | 建议优先级 |
|---|---|---|---|---|---|---|
| qb-banking 资金回调重新做账户级授权：shared 账户校验 `citizenid`/`users`，job/gang 严格 `job.name == accountName and isboss`；不复用 UI 的 `hasAccess` | security | 强（静态） | 全服账户资金；shared/job 账户可被非成员清空 | 0.5d | — | **P0** |
| qb-banking 所有 `AddMoney` / `RemoveMoney` 检查返回值；存款/开户/划拨/取款改成“先校验、后原子执行”，失败必须回滚 | security | 强（静态） | 全服资金；shared/job 账户可被复制 | 1d | — | **P0** |
| qb-banking 账户侧接入 `ValidateAmount`：500 万上限、整数/小数策略、NaN/inf/负数、余额守卫；`account_balance` 改 bigint 或明确整数语义 | security / fix | 强（静态 + SQL 舍入实测） | 组织账户、银行 UI | 1d | 上一条 | **P0** |
| `EconomyAddMoneyOffline` 增加“收款人在线则拒绝/转交内存”检查 + 幂等 ref（或调用方必须传 ref） | security / fix | 强（静态） | 手机离线、crypto、core-framework 转账 | 0.5–1d | — | **P1** |
| 手机银行：写统一流水、加服务端冷却、加 request ref；离线查询加手机号虚拟列/索引 | fix / security / perf | 强（静态） | 所有手机玩家 | 1–2d | 流水方案 | **P1** |
| qb-vehicleshop：先扣款成功再落库；DB insert 失败要退款；`CollectVehiclePurchaseTax` 与注释/配置对齐（实现或删掉 8% 说法） | fix / security | 强（静态） | 车行 | 0.5d | — | **P1** |
| custom-market 卖单：先付款成功再删物品，检查 `AddScaled` 的返回值而不是只看 `pcall` | fix | 强（静态） | 市场卖家 | 0.5d | — | **P2** |
| 新建一张业务无关的 `money_events` 流水表（source/target/account/amount/ref/reason/balance_after），由 `EconomyService` 和 `Treasury` 双写；`bank_statements` 保留为银行 UI 视图 | feat | 中（现状证据强，方案未验证） | 全服审计、退款、通胀分析 | 3–5d | 前三条 | **P1** |
| 税/费归宿与统计持久化：决定每类税是销毁还是进公共账户；把 sink 统计/周快照写进 `economy_snapshots` 或新表；删除无读者的 sink 配置或实现它 | feat / fix | 强（0 行/无调用） | 经济观测、回收能力 | 2d | 流水方案 | **P1** |
| 两套组织金库收敛：明确 `org_treasury` 与 job/gang 账户的归属；至少统一“谁能提、额度、税、负数、流水”五项规则 | feat | 中 | 组织经济、服务方账户 | 3d+ | 流水方案 | **P2** |
| `bank_statements` 分页/保留/索引：不要再启动全表载入；加 `(citizenid, date)` 复合索引和保留策略；写入改异步批量 | perf | 强（静态） | 银行 UI、内存/启动 | 1d | 流水方案 | **P2** |
| 日志降噪：`fireAuditLog` 只对需要审计的动作/金额落文件或 Discord；Discord webhook 走批量/摘要，不作为逐笔通道 | perf / security | 强（静态） | 全服热路径、PII 外发 | 0.5d | — | **P2** |
| 自适应 Loop：要么恢复一个真正会 `SetConvar('economy_reward_scale', ...)` 的消费者，要么把“自适应”从注释/文档/state 里删掉 | feat / fix | 强（全仓无 setter） | 经济调控 | 2d | 税/流水 | **P2** |
| 真实测试：用会失败的测试替换 `custom-testing` 07 套件的硬编码断言；把 qb-banking / 手机 / 金库纳入 query/table-owner/金额闸门 | fix | 强（硬编码、扫描目录） | 回归保护 | 2d | P0/P1 | **P2** |
| `qb-crypto` 若重新启用：先修 Buy/Sell 返回值、加冷却/上限、补 `crypto_transactions` 或明确删除该表 | security / fix | 强（静态） | 加密币 | 0.5d | 启用决策 | **P1（启用前）** |
| 清理空壳与死表：`custom-economy` 的 server/economy.lua 已删但资源仍 ensure、state JSON 过期；`economy_baseline.json` / `economy_price_scale` 无运行时读者；`phone_invoices` / `crypto_transactions` / 未实现的 sink 配置需要有“保留/删除”结论 | fix | 强（静态） | 维护成本、误导 | 1d | — | **P3** |

---

## 5. 不建议做

1. **不建议复活 `custom-economy` 的 server/economy.lua 或再写一个自适应 Loop**。现在已经有 `core_economy` 的 `economy_reward_scale` 和 `core-framework` 的 `economy_wage_multiplier` 两套倍率；再加一套只会让“为什么这个奖励是 1.4 倍”更难回答。先决定唯一倍率语义，再谈自适应。
2. **不建议把 `bank_statements` 扩成全局流水表**。它的 `account_name` 同时表示 checking/shared/job，`citizenid` 对 job 账户是 NULL，`reason` 只有 50 字符；这些语义是为银行 UI 设计的。全局流水应新建表，用 `ref`/`actor`/`from_account`/`to_account` 表达，而不是在这张表上打补丁。
3. **不建议把 `org_treasury` 并进 `bank_accounts`**。行业金库的 bigint、唯一 ref、余额守卫、补偿、审计是当前最完整的一套；并进 int 余额、无 ref、无守卫的账户表是降级。反过来也不建议把 job 账户直接升级成 `org_treasury` 的语义而不处理历史数据。
4. **不建议先加税或提高税率来“回收货币”**。在流水和归宿没补齐之前，加税只是把更多钱无声销毁，既无法对账，也无法判断是税太重还是某个 faucet 太肥。先把 faucet/sink 和快照做出来。
5. **不建议把 Discord webhook 或本地日志当作权威审计**。它们是观测手段，不是账本；`custom-logs` 已经有过“静默丢弃”的历史（`T-CityLite.base/resources/[custom]/custom-logs/server/logs.lua`:5-13 的注释），不能承担退款/仲裁。
6. **不建议用 NUI 隐藏、每日限额文案或客户端冷却来替代服务端校验**。`dailyLimit` 已经证明“配置写了但服务端没读”会发生；安全边界必须在服务端。
7. **不建议在没跑真机并发/重启验证前重写 qb-banking 的 UI**。当前问题在服务端语义，UI 只是把错误放大；先修 S1/S2，再改界面。

---

## 附录 A：复现命令与数据快照

> 数据库查询通过容器内 `mariadb` 客户端执行，连接串从运行实例的 server.cfg 读取；本文不记录口令。下文的 SQL 都可以在 `TCityLite` 库直接重放（只读）。

### A.1 经济表行数（2026-11-28 16:16 +01:00）

```sql
SELECT 'agent_economy_metrics', COUNT(*) FROM agent_economy_metrics
UNION ALL SELECT 'bank_accounts', COUNT(*) FROM bank_accounts
UNION ALL SELECT 'bank_statements', COUNT(*) FROM bank_statements
UNION ALL SELECT 'crypto_transactions', COUNT(*) FROM crypto_transactions
UNION ALL SELECT 'economy_snapshots', COUNT(*) FROM economy_snapshots
UNION ALL SELECT 'org_ledger', COUNT(*) FROM org_ledger
UNION ALL SELECT 'phone_invoices', COUNT(*) FROM phone_invoices;
```

实测结果：

| 表/视图 | 行数 | 备注 |
|---|---:|---|
| `agent_economy_metrics` | 3 | 是 VIEW，不是表；按 job 聚合 `players` |
| `bank_accounts` | 22 | 全部 `job` 类型；21 个余额 0，`ambulance` 2,000 |
| `bank_statements` | 2 | `ambulance` deposit 2,000（2026-11-10）、`DXI50064` checking withdraw 1,000（2026-11-11） |
| `crypto_transactions` | 0 | 无写入者 |
| `economy_snapshots` | 0 | 无写入者 |
| `org_ledger` | 42 | `sale` 18 笔、`withdraw` 3 笔、`quarter-*` 若干 |
| `phone_invoices` | 0 | 只有 custom-police 的 `/fine` 兜底写入点 |

相邻表（不是题目列出的 7 张，但属于经济事实）：`org_treasury` 2 行（`cartel` 200,000 / `mining_co` 2,602）、`industry_audit` 117 行、`industry_sales` 2 行、`industry_facility` 1 行、`industry_cycle_results` 2 行、`industry_demand` 33 行、`players` 4 行、`crypto` 1 行。`information_schema.table_rows` 对 `bank_statements` 显示 0（统计信息滞后），精确 `COUNT(*)` 是 2；本文一律使用精确 count。另外，`agent_economy_metrics` 里 `miner` 的 `total_cash=1,003,327.25`（只有 1 个玩家）说明这个库更像开发/测试库，不适合直接当经济平衡基线。

### A.2 表结构 / 索引 / 模式

```sql
SHOW CREATE TABLE bank_accounts;
SHOW CREATE TABLE bank_statements;
SHOW CREATE TABLE org_ledger;
SHOW CREATE TABLE org_treasury;
SHOW CREATE TABLE economy_snapshots;
SHOW CREATE TABLE crypto_transactions;
SHOW CREATE TABLE phone_invoices;
SHOW CREATE TABLE industry_audit;
SELECT @@sql_mode;
SELECT CAST(100.5 AS SIGNED), CAST(99.5 AS SIGNED);
```

关键结果：

- `bank_statements`：`id`、`citizenid`、`account_name`、`amount int(11)`、`reason varchar(50)`、`statement_type enum('deposit','withdraw')`、`date timestamp ... ON UPDATE current_timestamp()`；索引 `citizenid`、`idx_bank_statements_date`；没有 `(citizenid, date)` 复合索引，也没有 `account_name` 索引。
- `bank_accounts`：`account_balance int(11) NOT NULL DEFAULT 0`；唯一键 `account_name`；没有余额非负约束。
- `org_ledger`：`UNIQUE uniq_org_ref (org_id, ref)`、`KEY idx_org_created (org_id, created_at)`；`delta bigint`、`balance_after bigint`。
- `org_treasury`：`balance bigint`、`prestige int`、`updated_at ON UPDATE`；主键 `org_id`；没有负数 CHECK，靠 UPDATE 守卫。
- `economy_snapshots`：`week_start date`、`total_inflow/outflow/sink bigint`、`vehicle_count/house_count int`、`global_multiplier decimal(4,2)`、`hot_activities` JSON；`KEY idx_week`。
- `sql_mode` 实测：`STRICT_TRANS_TABLES,ERROR_FOR_DIVISION_BY_ZERO,NO_AUTO_CREATE_USER,NO_ENGINE_SUBSTITUTION`。
- 取整实测：`CAST(100.5 AS SIGNED)=101`、`CAST(99.5 AS SIGNED)=100`。
- `players` 已有 `phone_number` 虚拟生成列（`json_unquote(json_extract(charinfo,'$.phone'))`）和 `idx_players_phone` 索引；`custom-phone` 的离线汇款 SQL 仍未使用它。

### A.3 静态计数命令形状

```powershell
# 生产代码的 Add/Remove 调用点（排除注释、函数定义、测试资源）
$root = 'T-CityLite.base/resources'
$files = Get-ChildItem -LiteralPath $root -Recurse -Filter *.lua -File |
  Where-Object { $_.FullName -notmatch '\\(tests|suites)\\' -and $_.FullName -notmatch 'custom-testing|tcity-e2e' }
$files | ForEach-Object {
  Select-String -LiteralPath $_.FullName -Pattern '\.Functions\.AddMoney\s*\(' -AllMatches |
    Where-Object { $_.Line.TrimStart() -notmatch '^(--|function|local function)' }
} | Measure-Object  # 69
```

把 `AddMoney` 换成 `RemoveMoney` 得 63。`TriggerReward` 3、`SinkWithdraw` 5、`EconomyAddMoneyOffline` 3。直接 SQL 形态用 `Select-String -Pattern 'UPDATE\s+players\s+SET\s+money|JSON_SET\(money|PlayerData\.money\[[^\]]+\]\s*='` 得到 1 + 6。

### A.4 测试

在本 worktree 下用 Python 3.12 的 pytest 跑定向闸门：

```powershell
python -m pytest tests/architecture/test_economy_single_owner.py `
  tests/architecture/test_economy_service_single_registrar.py `
  tests/architecture/test_money_write_path.py `
  tests/architecture/test_query_discipline.py -q
# 22 passed in 10.59s

python -m pytest tests/unit/layer3_business/test_industry_treasury.py `
  tests/unit/layer3_business/test_industry_sales.py -q
# 43 passed in 2.78s
```

**未跑**：全量 `pytest tests/architecture tests/unit/layer3_business -q`（约 4–5 分钟）、真机并发/重启复现、任何压测。本文没有对运行实例执行写操作。

### A.5 启动集核对

对运行实例的 server.cfg（gitignored）与 `T-CityLite.base/configs/modules/*.cfg` 的 `ensure` 行检索：

- 有：`qb-core`、`qb-banking`、`core-framework`、`core_economy`、`economy-dashboard`、`custom-economy`、`custom-taxes`、`custom-phone`、`custom-industry`、`custom-market`、`custom-quest`、`custom-police`、`custom-logs`、`custom-security`、`custom-director`、`qb-shops`、`qb-vehicleshop`、`qb-ambulancejob`、`qb-inventory`、`qb-fuel`、`qb-garages`、`qb-cityhall`、`qb-weapons`、`qb-drugs`、`qb-pawnshop`、`qb-management` 等。
- 没有：`qb-crypto`、`qb-houses`、`qb-streetraces`。这三者贡献的 8 Add + 7 Remove 在本文中标注为“未加载 / 潜在”。

---

## 附录 B：未验证与边界

- **未真机复现利用链**：S1（qb-banking 返回值）、S2（账户侧小数/上限）、S6（qb-crypto 买卖）都是代码路径 + SQL 行为推导；没有在运行实例上用真实玩家执行。上线前应按 `docs/engineering/LIVE_VERIFICATION.md` 在空服窗口做一次受控复现。
- **未跑并发**：所有“先查后写”的竞态（qb-banking 余额检查与 UPDATE 之间、手机离线查询与入账之间）都没有并发压测。Lua 单线程只能保证单资源内不交错，跨 `await` 仍可能交错。
- **未跑规模数据**：`bank_statements` 2 行、`org_ledger` 42 行，`EXPLAIN` 在这么小的表上没有代表性；索引结论来自表结构，不是执行计划。
- **未验证 webhook 实际配置**：`T-CityLite.base/configs/modules/economy.cfg`:56 的 `economy_discord_webhook` 为空；如果运行实例的 convar 被覆盖，逐笔 HTTP 的风险会立即生效。这一点没有读运行实例的 convar 值。
- **未验证 `custom-economy` 的 `T-CityLite.base/resources/[custom]/custom-economy/data/economy_state.json` 是否被外部工具读写**：本文只确认资源内没有服务端脚本读它，且文件里的 `SavedAt` 是 2026-06-05、`RewardScale=1.4` 与 `T-CityLite.base/configs/modules/economy.cfg` 的 1.0 不一致。
- **未验证 qb-banking UI 的真实调用频率**：`bank_statements` 只有 2 行，可能是玩家少，也可能是 UI 路径没被使用；无法仅凭行数判断真实交易量。
- **未审计物品/车辆/房产的全部经济影响**：本文聚焦货币路径；物品复制、车辆保值、房产 21% 加价的长期通胀效应没有展开。
