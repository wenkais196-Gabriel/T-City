---
id: server-design-readme
type: meta
status: active
system: world
owner: hermes
updated: 2026-10-26
review_by: 2027-04-30
---

# T-City 服务器核心机制设计手册

> **版本**: v1.0  
> **日期**: 2026-06-05  
> **基础**: 所有权驱动留存与付费（Psychological Ownership Model）

---

## 阅读指引

本手册将"所有权感驱动留存与付费"的哲学翻译为可工程化落地的系统设计。建议按顺序阅读，每篇之间是递进关系：

| # | 文档 | 核心问题 | 类型 |
|:---|:---|:---|:---|
| 00 | [所有权哲学](00-ownership-philosophy.md) | 为什么玩家不付费？什么才能真正驱动留存？ | 哲学层 |
| 01 | [预设→涌现漏斗](01-preset-to-emergent-funnel.md) | 如何让预设任务成为涌现式玩法的入口而非终点？ | 系统层 |
| 02 | [世界痕迹系统](02-world-traces.md) | 如何让玩家行为留下可见、持久的世界后果？ | 功能层 |
| 03 | [不可替代性与声誉](03-irreplaceability-reputation.md) | 如何让玩家之间形成非我不可的互赖关系？ | 功能层 |
| 04 | [共治系统](04-co-governance.md) | 如何让玩家参与规则制定，从消费者变成主人？ | 功能层 |
| 05 | [叙事所有权](05-narrative-ownership.md) | 如何让服务器拥有自己的历史，让玩家成为历史的一部分？ | 功能层 |
| 06 | [付费模型](06-payment-model.md) | Patron（养服务器）+ Identity（买面儿）双轨设计 | 商业层 |
| 07 | [架构集成](07-architecture-integration.md) | 以上所有系统如何嵌入 T-City Phase 0-3 架构？ | 工程层 |
| 08 | [Agent 中枢游戏导演](08-agent-director.md) | 如何让 AI/Agent 以可审计、可预算、可回滚的方式介入叙事？ | 工程层（设计稿） |
| 09 | [任务的三种入口](09-quest-pre-start-and-kinds.md) | 日常是货架、剧情是剧本、奇遇是天气：预开始四阶段与奇遇样板 | 系统层（待排期） |
| 10 | [警情全生命周期](10-police-incident-lifecycle.md) | 三个按钮、一个判定源、一条归档线：警情从报警到案卷 | 系统层（待排期） |
| 11 | [工作平板](11-work-tablet.md) | 手机和平板是同一台设备的两种形态：surface、pane 契约与不变量 | 系统层（方案细化中） |
| 12 | [产业运营与组织运营](12-industry-operations.md) | 组织缺的是"自己的钱"不是玩法：账本 → 设施 → 配额 → 周期转生 | 系统层（MVP 设计稿，未排期） |
| 13 | [组织资金归属](13-org-money-ownership.md) | 一个经济实体只有一处余额：产业组织 `org_treasury` / 服务机构 `job` 账户 | 系统层（S5 已落地） |
| 14 | [身份、公职与资质](14-identity-authority.md) | 身份只提供事实，权限由动词决定：office / qualification / affiliation 三轴 | 系统层（L4 设计稿，待施工） |

---

## 设计原则速查

```
预设内容 → 把玩家推进涌现式系统 → 产生互赖关系 → 产生所有权感
                                                      ↓
                                          Patron 月供 ← → Identity 消费
                                          （养这地方）     （我的成就得让人看见）
```

**四大工程锚点**：
- **世界痕迹** — "我上次下线前做的事，这次上线还能看到后果"
- **不可替代性** — "这个服务器上有些事，非我不可"
- **规则参与** — "这个世界的规则，我有发言权"
- **叙事所有权** — "这个服务器有自己的故事，我的行为是故事的一部分"

**付费铁律**：
- ✅ 卖美观（绑成就的 cosmetic）
- ✅ 卖便利（不扭曲核心玩法）
- ✅ 卖身份（Patron 养服务器）
- ❌ 不卖游戏货币
- ❌ 不卖数值优势
- ❌ 不卖执法豁免

---

## 实施优先级

```
P0 (Phase 0-1 嵌入):
  → World State 表结构 + 事件发布链路
  → metadata service 预留四个锚点的 key schema
  → Bus service contract 定义

P1 (Phase 2 独立开发):
  → Patron 透明化系统（最早验证"养服务器"假设）
  → 声誉图基础设施

P2 (Phase 3 深度集成):
  → 预设→涌现任务漏斗
  → 共治投票系统
  → 赛季编年史
```
