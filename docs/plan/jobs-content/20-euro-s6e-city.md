---
id: euro-s6e-city
type: plan
status: active
system: quest
owner: hermes
updated: 2026-12-08
review_by: 2027-06-30
---

# 欧卡 S6e：城市关系（#588）

方案总表见 `20-euro-completeness.md` §8。本篇只记**实现口径 / 回滚**。

## 1. 路检

| 项 | 实现 |
|---|---|
| 复用入口 | `police:server:autoAlert`（服务端 `src == 0` 可信来源，建警情单 + 通知在勤警察） |
| 触发条件 | manifest 超载（S6c 载重上限表）/ `hazard >= 2` 且无 `hazmat` 许可 / `consignee = police_seized` |
| 采样点 | 装货步骤完成（`quest:server:onStepCompleted`）+ 交付校验器兜底 |
| 频控 | 同一玩家同一单最多 1 次；命中后玩家级 10 分钟冷却（跨单） |
| heat | 罚没交付写 `Player.Functions.SetMetaData('heat', true)`；heat 司机普通货单抽查概率 50% |

不新增 net event / 表 / 轮询。`custom-certificates` 不在时按「无许可」处理（宁严勿松）。

## 2. 代运

- 入口：`/transfercargo <目标serverId> [questId]`，或服务端导出
  `custom-quest:TransferLogisticsQuest(source, targetSource, questId)`。
- 窗口：最后一步 `interact`/`custom_event`（装货）之后、第一个
  `validate_delivery_arrival`（交付）之前；每单最多 1 次。
- 校验：B 的 `logistics_tier`（复用 S6d 四档）、`conditions.min_license`、
  `hazard >= 2` 的 hazmat；B 不能已在跑同一单。
- 钱：A 押金全额退回、B 同额扣除（先确认 B 银行够付，再扣 B、退 A）。
- 计时/里程：`record.startedAt` 重置为转移时刻；`record.routeKm` 用 B 的 ped 到下一个
  目的地的直线 ×1.4 重算（不是 A 的接单点）。
- 账本：manifest/货损/载具绑定/挂车注册表跟着换成 B；DB 复用 `player_quests`
  既有行（A 置 abandoned，B 以当前步骤开新行），0 新表。

## 3. 劫货隔离

| 单 | 行为 |
|---|---|
| 存量 9 条 + `euro_v2_reefer`（及其他未标 `hijackable` 的单） | PVE：挂车 state bag `questHijackable=false`；非任务本人客户端本地隐藏 + 锁门 |
| `euro_v2_blackmarket`（`consignee=police_seized`） | 可劫：`/hijackcargo <目标serverId>` 或导出 `HijackLogisticsCargo(hijacker, victim, questId)` |

劫货成功 = 受害单 `FailQuest('cargo_hijacked')`、货单实体回收、押金
`ForfeitLogisticsDeposit` 没收（终结算路退 0）。PVE 单在判定层直接拒绝，不依赖客户端。

## 4. 回滚

- 路检/heat/代运/劫货逻辑集中在
  `resources/[custom]/custom-quest/server/quest_logistics_city.lua`：从
  `resources/[custom]/custom-quest/fxmanifest.lua` 移除该行即可全部停用（validators/cargo
  的调用点都有 `type(QuestLogisticsCity) == 'table'` 守卫）。
- 想保留模块但关某条能力：把 `ROAD_CHECK_HEAT_CHANCE` 设为 0（只保留硬性触发），
  或把 `euro_v2_blackmarket` 的 `hijackable = true` 删掉（退回 PVE）。
- 客户端隔离 watchdog 在
  `resources/[custom]/custom-quest/client/quest_logistics_client.lua`；停用后不影响任务推进。
- 字体指纹：新增中文文案后已跑 `tools/dev/build_quest_font.py`，产物与 `.sha256` 一并提交。

## 5. 验证

```bash
cd T-CityLite.base
python -m pytest tests/unit/layer3_business/test_euro_city_s6e.py -q
python -m pytest tests/unit/layer3_business -q -k "euro or police or crime"
python -m pytest tests/architecture/test_net_event_inventory.py tests/architecture/test_quest_wiring.py -q
```

探针 `T-CityLite.base/tests/unit/layer3_business/fixtures/euro_city_probe.lua` 覆盖：
触发条件、单次去重/10 分钟冷却、heat 概率、
代运押金/里程/一次限制、劫货没收、PVE/黑市挂车 state bag。三条反向用例分别删频控、
不重置里程、把 PVE 判成可劫，探针必须红。
