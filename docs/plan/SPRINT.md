---
id: plan-sprint
type: plan
status: active
system: meta
owner: hermes
updated: 2026-12-10
review_by: 2026-12-26
---

# SPRINT — 圣诞冲刺的可执行队列

> 本文件只做一件事：把 `docs/plan/2026-12-christmas-sprint.md` §2 的 Must 清单变成
> **可拉取的队列**（≤7 条 + 七字段 + 文件集）。范围由那份文档冻结，分工与节拍见
> `docs/engineering/multi-agent-topology.md`（B 方案：1 编排 + 2 写 + 2 读 + 值守）。
> 状态真源仍是各计划的 `plan-status` 与 `docs/plan/BOARD.md`；本文件不复制计划正文。

## 规矩

| 条 | 内容 |
|---|---|
| 写者互斥 | 同一时刻一个 Writer 在写；两个 Writer 只在**文件集不相交**时并存。本表「允许写路径」是上界，任务书（`docs/engineering/templates/multi-agent-task.md`）里由 Lead 冻结到文件级 |
| 契约先行 | 并行前冻结 net event / 表 schema / NUI 消息 / 事务边界；改契约 = 停并行 |
| DoR | 七字段缺一 **不开工**：目标 / 平面 / 允许写路径 / 验收命令 / 证据形态 / 回滚 / 依赖。机器判据：`python3 tools/dev/dor_check.py` |
| WIP | **in-progress ≤2**（对应两个 Writer）；卡住写 `blocked: 原因`，**不许自行开子任务** |
| 审查 | Writer 不审自己；reviewer 只拿 diff、只出「可合 / 退回 + findings」，无合并权 |
| 共享面 | 24 份 `tests/architecture/*.json`、`CHANGELOG.md`、`docs/INDEX.md`、`docs/plan/BOARD.md`、根 `AGENTS.md` 只由 Lead 写；生成物只由工具写 |
| 真机 | 唯一运行树，每天固定窗口 **20:00–22:00**；窗口外只做离线可测的活 |
| 验证 | 合并前 `python3 tools/dev/verify.py`；合并后 BOARD 再生 + `tools/dev/release_check.py` |

## 队列（P1 主施工 12/11–12/17）

| ID | 状态 | 目标 | 平面 | 允许写路径 | 验收命令 | 证据形态 | 回滚 | 依赖 | 来源 |
|---|---|---|---|---|---|---|---|---|---|
| S1-01 | todo | 身份/资质 **S6**（公职 office + 安全分支）；S7 依赖 S6，不并行 | server/DB | `T-CityLite.base/resources/[custom]/custom-career/**`、`custom-certificates/**`、`custom-police/**`（office 分支）、`custom-phone/web/src/apps/Identity*` | `cd T-CityLite.base && python3 -m pytest tests/unit tests/architecture -q`（本片节点）+ `python3 tools/dev/verify.py --fast` | pytest 原文 + `plan-status` 取证 | revert 本片分支 | - | `docs/plan/identity-authority/02-build-plan.md` §S6 |
| S1-02 | todo | 职业完整度 **S4** | server/DB | `T-CityLite.base/resources/[custom]/custom-quest/**` | pytest 本片节点 | pytest 原文 + `plan-status` 取证 | revert 本片分支 | 与 S1-03 **文件集相交**：Lead 串行排序 | `docs/plan/jobs-content/15-career-completeness-plan.md` S4 |
| S1-03 | todo | 热狗摊 **C / D1 / D2**（新手第一条完整职业线） | server/NUI | `custom-quest/{server,client,config}/**quest_hotdog*`、`T-CityLite.base/resources/[custom]/custom-phone/server/apps/quests.lua`、`T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/Quests.svelte` | `cd .../custom-phone/web && node tests/nui/run.mjs` + pytest 本片节点 | NUI 场景输出 + 真机记录 | revert 本片分支 | 与 S1-02 文件集相交：Lead 排序 | `docs/plan/jobs-content/13-hotdog-remaining-plan.md` |
| S1-04 | todo | `world_trace` **读侧接 CityFeed**（接线，不是新建） | server/NUI | `T-CityLite.base/resources/[standalone]/core-framework/services/world_trace_service.lua`、`T-CityLite.base/resources/[custom]/custom-phone/server/city_feed.lua`、`T-CityLite.base/resources/[custom]/custom-phone/web/src/apps/CityFeed.svelte` | pytest 本片节点 + 真机读一条城市事件 | 真机截图 + 审计读数 | revert 本片分支 | - | Must #6；`world_trace_service` 在 `[standalone]/core-framework` |
| S1-05 | todo | **抗容量接线**：`connectqueue` ensure + 爆炸/实体阈值真机标定（离线三件已由 #676 合入） | 配置/运维 | `T-CityLite.base/configs/modules/*.cfg`、`T-CityLite.base/resources/[standalone]/connectqueue/**` | 真机：满员第 N+1 人进队列；循环爆炸被拦且不误杀改车/摆摊 | 控制台读数 + 录像 | revert 本片分支 | 真机窗口；qb-core deferrals 顺序实测 | Must #7 |
| S1-06 | todo | 安全七项审计 **P0 清零** + `bans` 表验证（缺表会拒连全员） | 只读 | `.hermes/reports/**`（建表 SQL 只出建议，不落仓） | 审计脚本 + 真机封禁一次并重连 | 报告（P0=0）+ 拒绝文案截图 | 不适用 | 生产库、真机窗口 | Must #8 |
| S1-07 | todo | 开服就绪：`launch_check` P0=0 + 备份新鲜 ≤24h + 恢复演练 + 对外可见性（列表文案/端口 `30130`/外部 `info.json`/662MB 首进分发） | 运维 | `tools/dev/**`、`docs/ops/**` | `python3 tools/dev/launch_check.py --json` + 恢复一次 + 外部网络取 `info.json` | JSON 存证 + 恢复耗时 + 外部截图 | 不适用 | 真机窗口、生产 cfg | Must #9/#10、`docs/engineering/2026-11-launch-runbook.md` |

> 文件集冲突的处理顺序：S1-01（A）→ S1-04（A）→ S1-05（A）；S1-02 / S1-03（B）由 Lead 二选一先做。
> 任何一条要动 `CHANGELOG.md` / 登记 JSON / `AGENTS.md`，先在卡片上写「契约变更」，由 Lead 落笔。

## 闸门自检（2026-12-10）

| 闸门 | 结果 |
|---|---|
| `python3 tools/dev/dor_check.py` | 本文件 7 行、七字段齐；`--stdin` 注入「目标为空」→ `1 个问题 / exit 1`，原文件 → PASS |
| `python3 tools/dev/verify.py --fast` | legacy / docs / launch / queue 四步全过（约 40s） |
| `pytest tests/architecture`（快照日） | 870 passed / 15 skipped / 0 failed（6m42s） |

## 不在本队列

- 真机/彩排类：Must #1（首小时彩排 + 载具/物流验收）、#2（存档与账本一致性取证）、#11（玩家侧合规件）、
  #12（20 人压测 + 满员演练）—— 由 Lead 出任务书后在 P2–P4 拉入。
- 产业两时钟 P0 自 2026-12-10 起**下沉 Nice**（见 `2026-12-christmas-sprint.md` §2.1），不在本冲刺队列。
- 第二 Writer 只在文件集不相交时并存；12/25 上线前不加第三条写线。
