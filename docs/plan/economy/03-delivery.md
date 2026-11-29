---
id: economy-delivery-record
type: plan
status: active
system: economy
owner: hermes
updated: 2026-11-28
review_by: 2027-03-31
stage: V
plan_status: 1
---

# 记录：经济系统统一账本 S1–S6 交付与验收

```plan-status
S1 | done | #440 | 2026-11-28
S2 | done | #441 | 2026-11-28
S3 | done | #443 | 2026-11-28
S4 | done | #442 | 2026-11-28
S5 | done | #450 | 2026-11-28
S6 | done | #447 | 2026-11-28
```

---

## 1. 结论

七片全部合并，`Σin = Σout` 的账本骨架、税的去处、两套金库收敛都已落地。
但**真机端到端（一次转账 / 一次收税 / 一次提现）尚未跑** —— 服务器停着，`economy_ledger` 里目前只有
迁移写入的 1 行 `converge` 记录。下表把"验过的"和"没验的"分开写，不给模糊结论。

| 片 | 内容 | issue | PR | 合并 commit |
|---|---|---|---|---|
| S1 | 银行账户级授权 + 资金原子性 | #431 #432 | #440 | `c91bf3c3` |
| S2 | 统一流水 `economy_ledger` | #433 | #441 | `99d41b09` |
| S3 | 市政账户 + 税改道 + 宏观快照 | #434 | #443 | `19f23695` |
| S4 | 手机与柜台统一转账规则 | #435 | #442 | `53fb5476` |
| S5 | 组织金库收敛 + 余额守恒迁移 | #436 | #450 | `06b845e7` |
| S6 | 杀假断言 + 金额校验静态规则 | #437 | #447 | `627da6a3` |

热修（不占分片号）：`dbFn` 接受可调用 table（#444 → PR #445 `0ec3aa56`）、
转账不再重复记账（#448 → PR #449 `08904596`）。

## 2. 数据层现状（活库实测）

| 项 | 值 |
|---|---|
| `economy_ledger` 行数 | **1**（`org/in/0/converge`，来自 v4.9 迁移） |
| `Σin` / `Σout` | 0 / 0（只有零额 converge 行） |
| `city_treasury`（`bank_accounts.account_type='city'`） | 已建，余额 0 |
| `economy_snapshots` | **0 行**（快照线程要跑满 10 分钟才落第一行） |
| `org_treasury` | `cartel` 200,000 / `mining_co` 210,000 |
| `bank_accounts` job/gang 合计 | 2,000 |
| 迁移守恒 | 迁移前后 **412,000 = 412,000**，连跑两次不变 |

## 3. 验过的（有工具读数）

| 项 | 证据 |
|---|---|
| 银行授权三条洞 | 旧代码 + 新测试 **16 failed**；注入 job 丢 `isboss` → 5 红、shared 放行 → 24 红 |
| 银行资金复制 | 同一批 8 条原子性用例在旧代码上全红 |
| 流水成对 + 幂等 | `RecordPair` 两行同 `pair_id`；内存 + DB 双层唯一性；注入内存失效 → 1 红 |
| 流水异步不阻塞 | 断言「回调耗时增幅 < 1.35」「计时区间 0 行落库」「drain 后 40000 笔全落库」 |
| 转账重复记账 | 注入删 `pair:` 跳过 → 1 红；全量 unit 1195 passed |
| 税 80/20 | 参数化用例（0.8→市政 800/销毁 200；1.0→1000/0）；注入 ratio=0 → 3 红 |
| 金库守恒 | 活库迁移连跑两次总额不变；`miner` 归零留 `delta=0` converge 流水 |
| 假测试 | `07_economy_admin_test.lua` 的字面量断言已换成真实 export 探测 |
| 全量回归 | `tests/unit` **1195 passed / 133 skipped**；`tests/architecture` **948 passed / 15 skipped** |

## 4. 真机验证状态（2026-11-29 更新）

| 项 | 状态 | 读数 |
|---|---|---|
| 一笔手机转账写**恰好 2 行** | **通过** | `id 48 out 1 DXI50064 pair=48` / `id 49 in 1 SMOKE0001 pair=48` |
| 交易税 → 市政 80% / 销毁 20% | **通过**（小、大两笔） | $100,000 → 税 5,000 = 市政 4,000 + 销毁 1,000；$210,150 → 税 10,507 = 市政 8,405 + 销毁 2,102 |
| 周快照首行 | **未落** | 服务器起后未满 10 分钟；`economy_snapshots` 仍 0 行 |
| 金库动作镜像 | **通过** | `/orgfundgrant` → `org/in/50` 立刻可见 |
| 柜台与手机冷却一致 | 未验 | 需要两端各连点一次 |

> 真机这一步抓出了 3 个单元测试永远抓不到的问题（见 §8）。

## 5. 这一轮发现的三类系统性问题

## 5. 这一轮发现的三类系统性问题

| 类型 | 实例 | 教训 |
|---|---|---|
| **测试替身与真机形状不一致** | S2 的 MySQL 注入成函数，真机是可调用 table → `RecordPair` 全废（#444） | 替身必须复刻真实调用形状；S4 的 harness 两种形状都覆盖才发现了它 |
| **两层记账互不感知** | 采集层 + 显式成对 → 一笔转账 4 行（#448） | 只要有两条记录路径，就要有"谁负责记"的约定（`pair:` / `taxrouted:` 前缀） |
| **闸门登记驱动** | 新写点默认不可见（#446 实测 9 passed 全绿） | 静态闸门要么全仓扫描 + 白名单，要么在 CI 强制登记 |

## 6. 遗留 issue

| # | 内容 | 优先级 |
|---|---|---|
| 446 | 资金写点闸门是登记驱动，新增写点不可见 | P2 |
| 451 | 手机产业四个动作（卖/雇/升级/提现）**没有速率限制** | P1（安全） |
| 453 | 转账日额度/笔数只在内存（`dailyUsage = {}`），重启即重置 | P2 |
| 459 | 活服 `restart qb-core` 必挂（qb-inventory 全局缓存 + manifest 缺 dependency） | P1 |
| 460 | `stale_core_cache` 闸门只认 `local`，全局缓存是盲区（baseline count=0 假安全） | P1 |
| 461 | `restart_sweep.py` 补不回来也返回 0 + 子串判成功 | P2 |
| 462 | `start-tcity.ps1` 起服前删日志，毁故障现场 | P2 |
| 448 后续 | `ref` 仍允许 NULL（176 处调用点没传）—— 收紧要到调用方改造 | P3 |
| S1 兜底 | qb-core 导出 `ValidateAmount` 后删掉银行侧的复刻 | P3 |

## 7. 三条代拍决策的实际落地

| 决策 | 落地 |
|---|---|
| 税去处 = 市政 80% + 销毁 20% | `QBConfig.Economy.taxCityRatio = 0.80`，单配置可改；`/cityfund spend` 提供支出闭环 |
| 先修安全再谈功能 | S1 先做，两条 P0 安全洞在 S3/S4 之前进仓 |
| 流水全记 | `layer` 覆盖 `cash/bank/org/city/crypto`；`bank_statements` 降级为 UI 视图 |

## 8. 真机复验抓出的新缺陷（2026-11-29）

单元测试全绿，真机仍有三个洞 —— 共同点是**测试替身比真机"干净"**。

| # | 缺陷 | 根因 | 修法 |
|---|---|---|---|
| **#455** | 市政税 80% 一分都进不去，`city_treasury` 恒为 0 | `city_treasury_service.lua` 的 `dbFn` 只认 `type(fn)=='function'`，而 oxmysql 的 `MySQL.*` 是**可调用 table**（与 #444 同型） | PR #456：`isCallable`（function 或带 `__call` 的 table） |
| **（随 PR #458）** | 市政审计行 `INSERT` 从未成功过 | 参数 `{ ref, direction, amount, reason, actor }` 里 `actor=nil`，oxmysql 用 msgpack 编码时把**末尾 nil 当数组结束** → 5 个占位符只收到 4 个参数 → `ER_WRONG_ARGUMENTS` | PR #458：`actor or ''` |
| **#457 → #458** | 转账两行 `citizenid` 全 NULL，玩家在手机银行看不到自己的转账 | PR #457 只修了兜底 `writePairDirect`；生产走的是主路径 `Ledger.RecordPair`（探针证明兜底从未执行） | PR #458：`RecordPair` 接受 `opts.from_citizenid` / `opts.to_citizenid` |

**教训（写进规范）**：修"某种 DB 调用形状"时，必须先确认**生产走的是哪一条路径**，
而不是修看起来最像的那一条。两次都是同一个人（我）在兜底路径上修了两次。

## 9. 产业侧的真机发现（与经济层相互影响）

| 现象 | 读数 | 结论 |
|---|---|---|
| 每次重启都发起跑金 | `org/in/200000 quarter-starter` → `org/out/210150 quarter-distribute` | **重启即印钱**，触发产业货币化重设计（`docs/plan/industry-ops/13-plan.md`） |
| 停机后补推多个季度 | 一次启动发 4 次 `starter_granted=410000` | 补推没有上限（#424 追加证据） |
| 活服 `restart qb-core` 打断玩家 | `qb-inventory` 全局缓存核心对象 + manifest 缺 `dependency 'qb-core'` | #459/#460，CC 独立审计证实 |
