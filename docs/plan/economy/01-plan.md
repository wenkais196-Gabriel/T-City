---
id: economy-audit-build-plan
type: plan
status: active
system: economy
owner: hermes
updated: 2026-11-28
review_by: 2027-03-31
stage: P
plan_status: 1
---

# 计划：经济系统摸底收口与统一账本（Hermes × CC）

```plan-status
ALL | todo | - | 2026-11-28
```

---

## 1. 两份原则的对照

我先独立写了 10 条原则、CC 也独立写了 10 条（写在 `docs/research/economy-audit.md`），**互不可见**。
合并后重叠 7 条、互补 6 条：

| 议题 | 我的表述 | CC 的表述 | 合并 |
|---|---|---|---|
| 唯一入口 | 唯一网关 | 唯一写入口 + 唯一校验 | 同 |
| 流水 | 不可变流水（append-only） | 每笔有可对账的**复式**流水 | CC 更严：要**成对**（转出/转入），采纳 |
| 守恒 | 全服余额 + 销毁 = 常数 | （未单列） | 采纳我的 |
| 分层 | 五层语义分层 | 层间只能**显式动作**跨越 | CC 的更可执行，采纳 |
| 税去处 | 税有去处 | 税与费有明确归宿且**可查询** | 同 |
| 幂等 | ref 幂等 | 扣款入账**原子** + ref | CC 补了原子性，采纳 |
| 渠道一致 | 两个渠道同一套规则 | 限额/冷却服务端执行 | 同 |
| 可审计 | 可审计 | 观测离开热路径（异步/分页/索引） | 合并为"可审计且不拖热路径" |
| 反滥用 | 反滥用 | 金额校验**拒绝语义**（不 clamp） | CC 的"拒绝语义"更具体，采纳 |
| 闭环 | （未单列） | faucet/sink 闭环可观测、可自动调节 | 采纳（我漏了"谁能调节"这一层） |
| 测试 | （未单列） | 关键路径要有**会失败**的测试 | 采纳（且现网确有假测试，见 §3） |

**我改判的三处**（原本我判断错/漏）：

1. 我原计划"迁移 101 处 `AddMoney` 到统一接口"（估 5–8 天）。摸底发现
   `QBCore:Server:OnMoneyChange` 已是全服唯一资金变更钩子（`T-CityLite.base/resources/[qb]/qb-core/server/services/economy_service.lua` 第 60 行），
   **流水只需接一次钩子，零侵入** → 估工降到 1–2 天。
2. 我只看到"没有流水"，没看到**线下银行有可利用的授权洞与资金复制洞**（#431 / #432）。
3. 我没有单列"faucet/sink 闭环由谁调节" —— CC 指出全仓没有 `SetConvar('economy_reward_scale', …)` 的写者，
   所谓"自适应"是注释里的神话。

## 2. 摸底事实（两侧独立确认）

| 事实 | 数据 | 来源 |
|---|---|---|
| 货币点总数 | `AddMoney` **101** + `RemoveMoney` **75** 处（25/24 个资源）；`TriggerReward` 仅 **18** 处 | 全仓静态扫描 |
| 直接 SQL 改玩家钱 | 1 处（qb-core，合规） | 同上 |
| 逐笔审计的去向 | `fireAuditLog` → `qb-log:server:CreateLog` → `custom-logs` 只发 **Discord webhook** | 两侧各自复核 |
| `bank_statements` | **2 行**（全库），只有 `qb-banking` 写 | SQL |
| `bank_accounts` | 22 行，全是 `job` 类型（`police`/`mayor`/`miner`…） | SQL |
| `economy_snapshots` | **0 行**，全仓无写入者（死表） | grep + SQL |
| 税的去处 | 100% 进 `SinkService`（销毁），无市政账户；sink 统计只在内存 | 代码 |
| 组织金库 | 两套存储：`org_treasury`（`mining_co` 2,602）与 `bank_accounts.job`（`miner` 等 22 个） | SQL |
| 手机银行 | 转账 = `RemoveMoney` + `AddMoney` 两行；无流水/无冷却/无 ref；单笔上限硬编码 $100k | 代码 111 行 |
| 线下银行授权 | `job` 账户"同职业非 Boss 可提"、"任意 Boss 可提任意 job 账户"、"`shared` 账户零校验" | 代码第 348 行起 |
| 线下银行原子性 | `RemoveMoney` / `AddMoney` 返回值被丢弃 → 可"取到现金但余额不扣" | 代码第 358–366 行 |
| 假测试 | `T-CityLite.base/resources/[custom]/custom-testing/suites/07_economy_admin_test.lua` 第 11–12 行断言字面量 `true` | 代码 |

## 3. 合并后的优先级

### P0（安全，先修再谈新功能）

| # | 项 | issue | 估工 |
|---|---|---|---|
| 1 | 线下银行**账户级授权**重做（shared 成员校验 / job·gang 必须 Boss / 统一 `CanUseAccount`） | **#431** | 0.5 天 |
| 2 | 线下银行**原子性**：检查返回值、先扣后加、失败回滚、账户余额带守卫 | **#432** | 1 天 |

> 这两条是**可利用漏洞**（可清空他人账户 / 可复制资金），必须先于任何经济新功能。

### P1（统一账本与税的去处：这一轮的主线）

| # | 项 | issue | 估工 | 依赖 |
|---|---|---|---|---|
| 3 | `economy_ledger`（append-only + `ref` 唯一键 + `pair_id` 成对）+ 在 `OnMoneyChange` 上零侵入采集；`bank_statements` 降级为视图 | **#433** | 1–2 天 | P0 |
| 4 | 市政账户 + 税改道（`destination = city / sink`）+ `economy_snapshots` 真正落地 + 市政支出最小闭环 | **#434** | 2–3 天 | #433 |
| 5 | 手机银行与柜台统一规则（上限/冷却/ref/流水一致），修离线全表扫 | **#435** | 1–2 天 | #433 |

### P2

| # | 项 | issue | 估工 |
|---|---|---|---|
| 6 | 两套组织金库收敛（`org_treasury` vs `bank_accounts.job`），余额守恒迁移 | **#436** | 3 天+ |
| 7 | 测试与闸门：消灭假断言、闸门覆盖真实写点 | **#437** | 2 天 |
| 8 | 网关收敛（101 处 `AddMoney` 按资源分片迁到统一网关，**只为统一系数**，不阻塞账本） | 待建 | 5–8 天 |
| 9 | `bank_statements` 分页/保留/复合索引；审计日志降噪（Discord 只收摘要） | 待建 | 1.5 天 |

### P3（清理，等主线稳定）

`custom-economy` 空壳（服务端已删但资源仍 ensure）、`economy_baseline.json` / `economy_price_scale` 无读者、
`phone_invoices` / `crypto_transactions` 死表结论、`qb-crypto` 启用前的返回值修复。

## 4. 依赖树

```
#431 授权 ─┐
#432 原子 ─┴─► #433 统一账本 ─┬─► #434 税去处/市政/快照
                              ├─► #435 手机与柜台统一
                              └─► #436 组织金库收敛

#437 测试闸门（独立，可与 P0 并行）
网关收敛（P2，独立，可长期并行）
```

## 5. 安全与性能约束（本轮的硬要求）

1. **金额校验只用拒绝语义**，不许 clamp；`ValidateAmount` 是唯一实现，`bank_accounts` 侧必须接进来；
2. **流水异步**：交易回调不得 `await` 写库（qb-banking 现在就是每笔 `await` 插流水，且启动 `SELECT *` 全量载入 —— 这两处要在 #435 里一起改）；
3. **成对记账**：转账必须两条（转出/转入，`pair_id` 相同），对账时 `SUM(in) = SUM(out)`；
4. **ref 唯一键兜底**：任何可重试动作必须有 ref，重放返回 `duplicate_ref` 而不是静默成功；
5. **PII 最小化**：`economy_ledger` 只存 `citizenid`，不存姓名/手机号/身份证号明文。

## 6. 真机验收口径（每片都要）

- 先红后绿：新用例必须在旧代码上红（贴输出）；
- 反向注入**改代码路径**，不改假 DB 不解析的 SQL 片段（上一轮踩过）；
- 迁移连跑两次幂等；`players` 表在非资金改动前后 checksum 一致；
- 起服只走 `start.cmd`；控制台命令走 `tools/dev/fivem_console.py`；
- 交付三件套：代码 + 文档 + `CHANGELOG`；`tools/dev/release_check.py` 通过。
