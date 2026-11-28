---
id: economy-build-plan
type: plan
status: active
system: economy
owner: hermes
updated: 2026-11-28
review_by: 2027-03-31
stage: P
plan_status: 1
---

# 计划：经济系统统一账本 —— 施工分片（S1–S6）

```plan-status
ALL | done | #450 | 2026-11-28
```

---

## 0. 三条待你拍板的决策，我代拍了（可回退）

| 议题 | 我拍的 | 理由 | 怎么回退 |
|---|---|---|---|
| **税的去处** | 市政 **80%** + 销毁 **20%** | 全进市政会让货币只循环不回收（通胀）；全销毁则"税收用途"不可见（你原本的诉求）。80/20 同时给"公共服务"和"通胀刹车"留口子 | 单一配置 `tax_destination_ratio`，改数字即可 |
| **先修安全再谈功能** | 是，S1 先做 | #431/#432 是**可利用缺陷**（可清空他人账户 / 可取现不扣款），修它只占 1.5 天；带病加账本会让新账本记错数据 | 无（安全不欠账） |
| **流水范围** | **全记**：cash / bank / org / city / crypto，成对（`pair_id`） | 只记个人则组织金库与市政永远是账外；对账要求 `Σin = Σout` | 单表加 `layer` 过滤即可缩小面 |

决策写进 `CHANGELOG` 与本文；若你要改，改的是**参数**，不是结构。

## 1. 分片与依赖

```
S1 (#431+#432) 银行授权 + 原子性 ── 无依赖，先做（安全）
        │
        ▼
S2 (#433) economy_ledger + 钩子采集 ── 主线，零侵入
        ├──► S3 (#434) 市政账户 + 税改道 + 快照
        ├──► S4 (#435) 手机与柜台规则统一
        └──► S5 (#436) 组织金库收敛
S6 (#437) 测试与闸门 ── 与 S1 并行，不阻塞
```

## 2. 每片的施工契约

### S1 —— 银行授权 + 原子性（#431 + #432，一个 PR）

| 项 | 内容 |
|---|---|
| 前序核验 | ① 非 Boss 同职业取款**成功**（复现） ② `shared` 账户非成员取款**成功**（复现） ③ 余额不足取款后现金**增加**（复现） |
| 文件白名单 | `T-CityLite.base/resources/[qb]/qb-banking/server.lua`、`T-CityLite.base/resources/[qb]/qb-banking/config.lua`（仅注释）、新增测试、`CHANGELOG.md` |
| 核心改动 | `CanUseAccount(Player, account)` 唯一授权（shared=成员/所有者；job·gang=**同职业且 isboss**）；所有资金回调走它；每处 `RemoveMoney/AddMoney` 判返回值；先扣后加、失败回滚；`UPDATE bank_accounts ... WHERE balance >= ?` 守卫 |
| 验收 | 三条复现全部反转成"被拒/无副作用"；反向注入（授权函数改回原判定 → 3 条红）；`release_check` 通过 |
| 不做 | 不碰手机银行（S4）、不建流水表（S2） |

### S2 —— 统一流水（#433）

| 项 | 内容 |
|---|---|
| 前序核验 | ① `OnMoneyChange` 参数与触发点 ② 一次转账后 `bank_statements` 不新增 ③ `fireAuditLog` 只发 Discord |
| 文件白名单 | 新迁移、`T-CityLite.base/resources/[qb]/qb-core/server/services/`（新增 `ledger_service.lua` + 在 `economy_service.lua` 加订阅）、测试、`CHANGELOG.md` |
| 核心改动 | `economy_ledger`（append-only、`ref` 唯一、`pair_id`）；异步批量写（队列 + 2 秒/50 条 flush）；`org_ledger` 双写；查询接口带 LIMIT + `(citizenid, id DESC)` 索引 |
| 验收 | 成对两条；同 ref 重放只落一条；交易回调耗时**不随**写库增长；反向注入删唯一键 → 幂等用例红 |
| 不做 | 不改 176 处调用点；不改税率 |

### S3 —— 市政与税（#434）

| 项 | 内容 |
|---|---|
| 前序核验 | S2 已合并；`SinkService` 调用点清单；`economy_snapshots` 无写入者 |
| 文件白名单 | `sink_service.lua`、`custom-taxes/server/*`、新迁移、快照线程、管理命令、测试、`CHANGELOG.md` |
| 核心改动 | `city_treasury`（或 `bank_accounts` 的 `city` 类型，二选一并写明）；税 `destination=city|sink` 比例 80/20；每周快照落 `economy_snapshots`；`/cityfund spend` 最小支出闭环 |
| 验收 | 交易税 → 市政 80% / 销毁 20%，`economy_ledger` 有对应层；快照每周一行非零；反向注入强制 sink → 用例红 |

### S4 —— 手机与柜台统一（#435）

| 项 | 内容 |
|---|---|
| 前序核验 | S2 已合并；手机转账后 `bank_statements` 不新增；`dailyLimit` 无读者 |
| 文件白名单 | `T-CityLite.base/resources/[custom]/custom-phone/server/banking.lua`、`T-CityLite.base/resources/[qb]/qb-banking/server.lua`（仅改调用）、共享规则模块、手机测试、`CHANGELOG.md` |
| 核心改动 | 单笔/累计上限、冷却、手续费、ref 统一到一个共享模块；手机写流水；离线查询加索引/虚拟列 |
| 验收 | 同笔转账两侧流水形状一致；冷却一致；同 ref 不重复 |

### S5 —— 组织金库收敛（#436）

| 项 | 内容 |
|---|---|
| 前序核验 | S2 已合并；`miner` 与 `mining_co` 的余额与流水分布 |
| 核心改动 | 明确归属（产业=org_treasury / 服务机构=job 账户）；重叠实体迁移（余额守恒）；五项规则统一 |
| 验收 | 一实体一处余额；迁移连跑两次总额不变 |

### S6 —— 测试与闸门（#437，可与 S1 并行）

| 项 | 内容 |
|---|---|
| 核心改动 | 杀掉 `07_economy_admin_test.lua` 的假断言；闸门覆盖 `qb-banking` / 手机 / 金库；加"余额写入必须先过 ValidateAmount"的静态规则 |
| 验收 | 注入错误 → 测试红（贴读数） |

## 3. 沉淀与打扫节点（每个 PR 都做）

| 时机 | 动作 |
|---|---|
| 每片合并前 | `CHANGELOG.md` 对应段落 + 该片文档（计划 §2 打勾/回写 PR 号） |
| 每片合并后 | 删 worktree + 删分支 + `git worktree prune`；scratch 里该次 CC 记录保留最近 3 份，其余删 |
| 每片真机后 | 读数写进 `docs/plan/economy/` 的验证记录（不写进本计划，保持计划可读） |
| 全轮结束 | 一条 `docs(economy): S1–S6 收口` PR：状态回写 + 总账核对（`Σin = Σout`）+ 开放 issue 清理 |

## 4. 验收纪律（沿用，不重复踩）

- 先红后绿，**注入改代码路径**（上轮踩过：改假 DB 不解析的 SQL 片段 = 假绿）；
- 迁移连跑两次；`players` 在非资金改动前后 checksum 一致；
- 起服只走 `start.cmd`；控制台走 `tools/dev/fivem_console.py`；
- 派工 brief 必带**文件白名单**，交付前自报 `git diff --name-only`（越界三次的教训）。
