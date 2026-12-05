---
id: hotdog-live-evidence
type: audit
status: active
system: quest
owner: hermes
updated: 2026-12-05
review_by: 2027-03-01
---

# 热狗摊真机证据（2026-12-05）

> 两次真机跑（`hotdog_shift`）。第一次暴露三个断点（#490/#491/#495），第二次在修复后跑通并**证明押金结算恢复**。
> 本文只记「日志/DB 能证明的事」，证明不了的显式列为缺口 —— 不把"看起来正常"写成"已验证"。

## 1. 第一次跑（修复前，13:25 之前 / 11:51–11:55）

| 环节 | 证据 | 结论 |
|---|---|---|
| 接单 → 租车 → 放摊 | `ExecuteNode step_rent_cart` → `step_place_stand` → `摊位登记 netId=70` | 通 |
| 报价出现 | 客户端面板显示「异域热狗 ×1」，30 秒后 `报价清理：offer-DXI50064-1 (timeout)` | **按键收不到** —— 服务端从未收到 accept |
| 制作 | 状态条「成品 2」 | 能做出成品 |
| 收摊 → 完成 | `TRIGGERED step_return_cart dist=3.6` → `摊位关闭 reason=completed` | 通 |
| 手机状态 | Quests 页仍显示「进行中」；放弃报 `An error occurred while calling export AbandonQuest` | **读路径坏**（#491） |
| 押金 | 日志**没有** `🏁 rental closed` | **结算中断**（#495） |
| 字体 | `⚠️ 中文字体加载失败 … unknown font file fonts/hotdog_ui.ttf` | 未修（#492） |

DB 对照：`player_quests` 行 `status=completed`、`completed_at=11:55:33` —— **落库是对的，坏在读**。

## 2. 第二次跑（修复后，13:25:03 → 13:28:00）

服务端日志（`tcity_console.log`，行号 501–563）：

```
[client-ready] custom-quest v0.7.0 ChillyOtter2835(#1)
[quest-manager] 🔗 ExecuteNode (first): quest=hotdog_shift, step=step_rent_cart, type=rental
[quest-manager] 🔗 ExecuteNode: step=step_place_stand, type=BOOTH
[quest-booth] 🛣️ 路网点已加载：1402 个（350.0 米半径）
[entity-registry] 📋 Registered: DXI50064 | hotdog_shift | booth | netId=27 | policy=on_quest_end
[quest-booth] 📋 摊位登记：DXI50064 | hotdog_shift | netId=27 | (234.7, -768.4, 29.8)
[vendor-bridge] 🍔 开卖：DXI50064 | hotdog_shift | netId=27
[quest-manager] 🔗 ExecuteNode: step=step_sell, type=VENDOR
[quest-manager] 🏁 COMPLETING quest: hotdog_shift, citizenid=DXI50064, src=1, 用时=3.0 分钟
[entity-registry] 🧹 ForceRecycleAll: DXI50064 | hotdog_shift
[quest-booth] 🧹 摊位关闭：DXI50064 | hotdog_shift | reason=completed | netId=27
[quest-manager] 🏁 rental closed (returned): refund=$226 rent=$24 3min
[quest-rewards] 💰 ChillyOtter2835 (DXI50064) quest=hotdog_shift → $1 (bank)
```

客户端日志（`CitizenFX_log_*.log`，ms 时间轴）：

```
166453  [quest-hotdog-vendor] ⚠️ 中文字体加载失败，界面文字会显示成方块
209250  STEP: step_rent_cart → step_place_stand (type=booth)
209328  🛒 推车已生成：model=prop_hotdogstand_01 entity=542466
217985  📤 booth 上报：netId=27 pos=(234.7,-768.4,...)
218032  STEP: step_place_stand → step_sell (type=vendor)
283469  顾客走位超时（3.4 m），已拉到摊位前
368828  顾客走位超时（2.7 m），已拉到摊位前
375750  STEP: step_sell → step_return_cart (type=reach)
380688  🎉 QUEST_COMPLETED received: 热狗摊 · 一班
```

DB：`hotdog_shift / completed / step_return_cart / 13:25:03 → 13:28:00 / completion_count=1 / progress_data=[]`。

### 2.1 这一跑证明了什么

| 结论 | 判据 |
|---|---|
| **押金结算恢复（#495 真机生效）** | `🏁 rental closed (returned): refund=$226 rent=$24 3min` —— 226 + 24 = 250 = 押金；`$8/min × 3min = $24` 与配置一致。修之前这一行**从未出现过** |
| 完成链完整 | 完成 → 实体回收 → 摊位关闭（`reason=completed`）→ 奖励入账 → DB 行 `completed` |
| 摊位实体注册与回收 | `entity-registry` 登记 netId=27，`ForceRecycleAll` 在完成时清空 |
| 走位兜底生效 | 两名顾客都触发了 `顾客走位超时（x m），已拉到摊位前` —— 引擎没有卡死 |
| 手机侧不再报 abandon 错误 | 本次日志无 `AbandonQuest failed` |
| **成交可用（玩家确认）** | 玩家口述两名顾客各成交一次（一接受一拒绝），`Y`/`N` 均有反应 —— 但机器侧无留痕，见 2.2 |

### 2.2 这一跑**没有**机器证据的（缺口，不许当已验证）

| 缺口 | 为什么无法判定 |
|---|---|
| **成交（#490）** | 玩家口述本轮**成交两次、一接受一拒绝**（面板出报价、`Y`/`N` 都有反应），但**机器侧零痕迹**：服务端日志没有卖出行、`quest_event_log` 的 `step_sell advance` 里 `"data":[]`、`player_quests.progress_data=[]`。→ 结论只能写到「**玩家确认生效，机器无法复核**」 |
| **制作（G）** | 客户端与服务端都没有 cook/AddStock 日志；玩家确认做出了成品 |
| **账单 6 行** | 结算回执没有落日志、也没进 DB（`progress_data=[]`），只能靠游戏内 UI 看 |
| 字体 | `unknown font file fonts/hotdog_ui.ttf` 仍在（#492） |

### 2.3 `quest_event_log` 里的形态（本轮 15 条，id 196–202）

```
196 step_rent_cart    trigger      {"steps_total":5,"action":"start"}
197 step_rent_cart    advance      {...,"nodeType":"INTERACT"}
198 step_rent_cart    rental_open  {"deposit":250,"rate_per_min":8,"max_minutes":20}
199 step_place_stand  advance      {"booth":{"netId":27,"x":234.7,"y":-768.4,...}}
200 step_sell         advance      {"from_step":"step_sell","data":[],"to_step":"step_return_cart"}
201 step_rent_cart    rental_close {"minutes":3,"rent":24,"refund":226,"reason":"returned"}
202 step_return_cart  complete     {}
```

`step_sell advance` 的 `data` 是**空数组** —— 卖了几份、卖了多少钱，一条都没进任务记录。
上一轮（11:51–11:55，id 188–195）也是同样的 `"data":[]`，说明不是偶发。

**下一步必须先补观测**：钱路（成交/结算/退款）不能只在 UI 上可见。见 #500。

## 3. 复现步骤（下一轮照这个跑）

```
手机 Quests 接「热狗摊 · 一班」
→ 租赁点 E 租车 → 推到广场 E 放下
→ G 做第一份（应有 成品 0→1）
→ 顾客走到摊位前 → Y 成交（应有售出日志 + 现金增加）
→ 连按两次 Y（验证不双发）
→ E 收摊 → 推回还车点（应有 🏁 rental closed）
→ 手机 Quests：进行中清空 + 账单 6 行；对已完成单点放弃应显示「任务已结束」
```

## 4. 相关 issue

| issue | 内容 | 状态 |
|---|---|---|
| #490 | 报价面板按键失灵 + accept 落到死事件 | 已合并 `3d660c3e`（**玩家确认 Y/N 生效**，机器无留痕） |
| #491 | 读路径把 async 当 sync、abandon 抛异常 | 已合并 `f0131abe` |
| #495 | `closeRentalFor` 只吃 pcall 第一个返回值 | 已合并 `b8aaca43`（**本轮真机确认**） |
| #492 | 字体 + 报价单价对不上 | 待办 |
| #500 | 钱路无日志（成交/结算/退款只有 UI 可见） | 待办 |
