---
id: industry-ops-p0-closeout-plan
type: plan
status: final
system: economy
owner: hermes
updated: 2026-12-10
review_by: 2027-03-31
stage: V
plan_status: 1
---

# 记录：产业两时钟 P0 收口（#424–#428 五条）

```plan-status
 ALL | done | #665 | 2026-12-10
```

> 对应圣诞冲刺 Must 8「产业两时钟 P0 收尾」。冲刺文里把这一项指向
> `12-plan.md` 的 P0（配额按阶段独立，真机未取数），但 12/9 之前从未建过
> 覆盖 #424–#428 的计划文档 —— 全仓 grep 这五个号 0 命中，所以 BOARD 只能显示
> 「P0 wip」而找不到对应页面。本文就是补上的那一页：五条各自的症状、改动、
> 证据数字、以及**仍未验证的部分**。

## 1. 结论

五条全部合并（2026-12-10），代码 + 用例 + CHANGELOG 同批入库：

| Issue | 症状（玩家/运营视角） | PR | 关键改动 |
|---|---|---|---|
| #424 | 季度结算给所有组织发 20 万「起跑金」，卖得越多补贴越多 | #660 | 发放条件 = 本季 revenue>0 或结算前有设施行；新增 `industry_quarter_stipend_cap` 封顶；未发写 `starter_withheld` 审计；删掉 `1e15` 假上限 |
| #425 | 仿真器跑到第二个季度就全是 0，跨季回归无法做 | #662 | `ctx.has_facility` 以 `Facility.Get` 为准；季度结算删行后按策略自动重建并补首工位（ref 带季号，幂等）；52 周 × 四策略回归用例 |
| #426 | 周期推进失败时零日志，卡死只能靠查库 | #661 | `recordTickFailure` 按 `(reason, cycle_no, phase, season_no)` 四元组 60 秒节流；`SettleAll` 包 pcall；新增 `/orgcycle`（restricted + source==0 双闸） |
| #427 | 手机端没有建厂入口，玩家必须找运营代建 | #663 | 未建厂时快照返回 `facility={built=false,buildCost,buildBlocked}`（Boss/购置窗口/金库三判定同源）；`industry.lua` 新增 `build` 动作；`Industry.svelte` 建设卡片 |
| #428 | 快照不暴露季节/季度，玩家看不到「一周四季」 | #665 | 快照投影 `season{key,label,no,weekIndex,...}` 与 `quarter{no,endsAt,...}`；手机顶部季节条 + 冬季「产不出」提示 |

## 2. 证据（2026-12-10 实跑，非推断）

| 项 | 数字 |
|---|---|
| `test_industry_settlement` + `balance` | 33 passed（#424） |
| `test_industry_cycle` + `production` + `settlement` | 55 passed（#426） |
| `test_industry_sales` / `production` / `cycle` | 59 passed（Sonar 拆分后回归） |
| `test_industry_ui` | 38 passed（#427 35 + #428 三条） |
| `test_industry_sim` | 7 passed，其中 52 周用例单跑 77s |
| NUI `tests/nui/run.mjs --surface=both` | #427 后 68 passed；#428 后 70 passed |
| 反向注入 | 每条功能都有 1–3 条注入能顶红（删日志/改节流键/去 pcall/去 season 投影/production 恒 1/重建分支置 false） |

注入方法统一为「改实现 → 跑用例必须红 → 从备份还原 → 再跑必须绿」，还原用的原件放在
`.hermes/runs/<片>/backup/`（已随清理删除，最终状态由 master 的 CI 兜底）。

## 3. 顺带清掉的既有债（不是本次引入，但让 PR 闸门变红）

SonarCloud 的 PR 分析把**本次触碰的整份文件**计为 new code，于是：

| 文件 | 既有债 | 处理 |
|---|---|---|
| 手机 NUI 的 harness.mjs（`T-CityLite.base/resources/[custom]/custom-phone/web/tests/nui/`） | `handleNui` 认知复杂度 24>15（S3776）、`postMessage(..., '*')`（S2819） | 抽 `appQueryResponse()` 分派；origin 改用 `window.location.origin`（实测消息仍送达） |
| `test_industry_{sales,production,cycle}.py` | 51 处 `assert A and B`（S9072） | 机械拆分，消息保留；59 passed |
| `tools/dev/industry_sim/run_sim.py` | `--out` / `--write-baseline` / `--baseline` 直接 open（S8707 Path Traversal）、`compare_to_baseline` 复杂度 17>15 | 三条路径统一走 `_safe_output_path`（cwd 或临时目录之下）+ 拆 `_compare_metric`；新增越界路径必须被拒的用例 |

同一现象的另一种表现：两条接线用例把「控制台命令集合」整串钉死（`/orgcycle` 一加就红），
以及一条断言钉的是 Lua `error()` 的 `chunk:line:` 前缀。**规则**：断言要钉玩家/运营可见的
行为，不要钉实现细节的字符串形状。

## 4. 未做（明确不做，不是漏了）

- **不删起跑金**。删除属于货币化重设计（`13-plan.md`），涉及新玩家冷启动曲线，未拍板。
- **不建 4 季度 baseline JSON**。现有 13 周 baseline + 「每季度 revenue>0」的不变量用例已覆盖回归目的。
- **不改 `/orgcycle` 为普通玩家可见命令**。它是运营诊断面，双闸（restricted + source==0）是设计意图。

## 5. 真机待验（本片唯一剩余风险）

| 项 | 验法 | 判据 |
|---|---|---|
| 起跑金封顶 + `starter_withheld` | 造一个零销售组织跑完一季 | 金库不变；审计表出现 `starter_withheld` |
| 建厂扣费 | 手机 Boss 页点「建设」 | 金库 -$50,000，快照 `built=true`，设施行出现在 `industry_facilities` |
| `/orgcycle` | 控制台执行 | 9 字段一行；非 restricted 身份执行被拒 |
| 季节条 | `setr industry_season_seconds 120` | 倒计时与 `season.endsAt` 一致；冬季显示「产不出」 |
| 失败节流 | 人为让 `phase/season` 不一致 | 60 秒内日志只刷一条，`cycle.tick_failed` 审计带四元组 |

## 6. 本片仍未关闭的 Issue

| Issue | 优先级 | 与本次的关系 |
|---|---|---|
| #420 phase 与 season 不一致静默卡死 | P1 | #426 补了**可见性**（日志 + 审计），#420 要的是**自愈**（判定与推进规则），两者互补不重叠 |
| #429 更正「库存 +900 打平」错误结论 | P1 | 文档结论与阈值扫描脚本入库，属数值口径 |
| #430 手机端存款与金库流水 | P1 | #427 只解决「建厂」，金库读写仍只有 Boss 面板 |
| #451 手机产业四个动作无速率限制 | P1（安全） | 与 #426 无关；卖出/雇工位/升库存/提现四个出口 |
