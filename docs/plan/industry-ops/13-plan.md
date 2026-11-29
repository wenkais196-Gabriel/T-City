---
id: industry-ops-money-redesign-plan
type: plan
status: active
system: economy
owner: hermes
updated: 2026-11-29
review_by: 2027-03-31
stage: P
plan_status: 1
---

# 计划：产业货币化重设计（自购 → 金库保留 → 回购折算 → 新周期）

```plan-status
S1 | todo | - | 2026-11-29
S2 | todo | - | 2026-11-29
S3 | todo | - | 2026-11-29
S4 | todo | - | 2026-11-29
```

---

## 0. 为什么要重做

真机反复验到同一个印钱缺口（`#424`）：

| 时刻 | 读数 |
|---|---|
| 2026-11-29 10:08 整机重启 | `org/in/200000 quarter-starter` → 立刻 `org/out/210150 quarter-distribute` |
| 同一天早些时候 | 一次停机补推 **4 个季度**，每季 `starter_granted=410000` |

也就是说：**每次重启都发一次起跑金，并且当场可分**。玩家不需要投一分钱，
也能拿到 20 万级别的产业资本 —— 这不是平衡问题，是货币发行口子。

用户 2026-11-29 定的新规则：

> 最开始掏自己的钱买产业；一个结算周期后产业金库的钱保留不变；
> 采用回购的方式折算产业升级项到金库，上限是 200000；然后开新的一个周期。

四条规则对应四个切片，顺序不能反：**没有自购入口，回购就没有计价基础**。

## 1. 新模型（一句话）

> 产业资本来自**玩家自己的口袋**，周期之间只搬运「结余 + 升级项残值」，
> 系统**不再凭空发钱**。

```
周期 N:
  玩家自购 → facility/workstation/stock 建立（钱从个人 → 系统 sink，不进金库）
  经营      → 卖出收入进金库（org_treasury）
  周期结算:
      ① 金库结余 B 原样保留
      ② 回购值 R = min(200000, Σ 升级项残值)
      ③ 分配（Boss 40% + 成员平分）从金库出，按现有比例
      ④ 新周期起点 = B + R − 分配
```

## 2. 与现有实现的差距（改哪里）

| 规则 | 现状 | 差距 |
|---|---|---|
| 自购 | 建施/雇工位/升库存**已经**从金库或玩家扣（`facility.build`、`workstation-hire`、`stock-upgrade`） | 需要确认扣款来源一致：**必须个人账**，不许从金库扣（否则等于系统垫资） |
| 金库保留 | 季度结算把金库**清零**后再发 `starter_granted` | 删掉清零 + 删掉起跑金，改为原样保留 |
| 回购折算 | 不存在 | 新增：按设施/工位/库存等级算残值，写入金库，单季上限 200,000 |
| 新周期 | `RollSeason` 软重置（清设施/工位/库存/金库） | 改为只清「经营态」（产量/配额/声望不变），保留金额 |

关键文件：

- `T-CityLite.base/resources/[custom]/custom-industry/server/settlement.lua`（结算主流程、`starter_granted`）
- `T-CityLite.base/resources/[custom]/custom-industry/server/treasury.lua`（金库读写与镜像）
- `T-CityLite.base/resources/[custom]/custom-industry/server/cycle.lua`（两时钟、`RollSeason`）
- `T-CityLite.base/resources/[custom]/custom-industry/server/facility.lua`（建施/升级计价）
- `T-CityLite.base/tests/unit/layer3_business/`（结算与守恒用例）

## 3. 参数（先按此实现，模拟后再调）

| 参数 | 值 | 依据 |
|---|---|---|
| 单季回购上限 | **200,000** | 用户拍板 |
| 回购计价 | 已投入成本的 **50%** 残值 | 待模拟确认（见 §5 待拍板 1） |
| 分配比例 | Boss **40%** / 成员平分剩余 | 沿用 P2（#416） |
| 金库保留 | **100%** 结余带入 | 用户拍板 |
| 起跑金 | **删除** | 印钱源头（#424） |

## 4. 切片（S1–S4）

| 片 | 内容 | 验收 |
|---|---|---|
| **S1 关闭印钱口** | 删 `starter_granted`；季度结算不再清零金库；`RollSeason` 不再动金库金额 | 连续重启 3 次，`org_treasury.balance` **不变**；`economy_ledger` 无 `quarter-starter` 行 |
| **S2 自购入口** | 建施/雇工位/升库存的扣款**只允许个人账**；金库不足时不允许垫付；手机补 `build` action | 金库 0 时仍能自购；从金库扣款的路径**不存在**（静态闸门） |
| **S3 回购折算** | 结算时算 `R = min(200000, Σ残值)`，写金库 + `economy_ledger`（`org/in`，reason `industry-buyback`） | 注入「残值 500,000」→ 实发 **200,000**；注入「残值 0」→ 不写行；重复结算同 `ref` 幂等 |
| **S4 新周期可观测** | 快照暴露 `season/quarterNo/treasuryBefore/buyback/treasuryAfter`；结算审计带这五个字段 | 玩家能在手机看到「本季回购 X / 结余 Y」；审计行字段齐全 |

## 5. 待拍板（我会按推荐值实现，除非你改）

1. **残值率**：推荐「已投入成本 50%」。理由：回购太高 → 等于退款，玩家不承担经营风险；
   太低 → 升级项毫无长期价值。备用方案 30% / 70%，模拟后定。
2. **上限口径**：推荐「每季 200,000」。备用「累计 200,000（终身一次）」——后者会让老玩家吃亏。
3. **分配是否照旧**：推荐照旧（Boss 40% + 成员平分）。
   注意：金库保留后，分配会持续抽干金库，可能让「保留」名存实亡；若模拟显示金库永远贴着 0，
   则把分配改为「只分本季利润，不动历史结余」。

## 6. 不做

- 不做多组织配额时序优化（等 S1–S4 稳定）
- 不做排行榜 / 声望商店
- 不动税与提现额度（那是经济层，不是产业层）
- 不把回购做成「玩家随时卖回」（会变成提现漏洞）

## 7. 参考

- `docs/research/industry-optimization.md`（CC 的 748 行调研：A–F 优先级、4 季度 rebuild 实验、hoard 阈值扫描）
- `docs/plan/industry-ops/12-plan.md`（P0–P4 真机验收记录）
- `docs/plan/economy/03-delivery.md`（经济层 S1–S6 与本次真机复验）
- `#424`（起跑金无上限，本设计的直接触发点）
