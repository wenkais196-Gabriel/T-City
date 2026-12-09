---
id: identity-authority-plan
type: plan
status: draft
system: identity
owner: hermes
updated: 2026-12-09
review_by: 2027-06-30
stage: P
plan_status: 1
---

# 计划：身份 / 公职 / 资质 —— 施工路线（S1–S8）

```plan-status
S1 | done | #621 | 2026-12-08
S2 | done | #624 | 2026-12-08
S3 | done | #623 | 2026-12-08
S4a | done | #622 | 2026-12-08
S4b | done | #626 | 2026-12-09
S5 | done | #635 | 2026-12-09
S6 | done | #648 | 2026-12-09
S7 | done | #651 | 2026-12-09
S8 | done | #655 | 2026-12-09
S9 | wip | #654 | 2026-12-09
```

> 上游设计：[`docs/server-design/14-identity-authority.md`](../../server-design/14-identity-authority.md)。
> 选型证据：[`docs/research/2026-12-identity-refactor-vs-projection.md`](../../research/2026-12-identity-refactor-vs-projection.md)。
> 施工 brief：[`docs/plan/identity-authority/02-build-plan.md`](02-build-plan.md)。
> 本文只排顺序、依赖与验收；具体改哪些文件在 02-build-plan。

---

## 0. 本轮代拍的决策（可回退）

| # | 议题 | 本轮选择 | 理由 | 回退旋钮 |
|---|---|---|---|---|
| **D1** | 先公职权责还是平民自由 | **平民自由优先**：S1 → S2 → S3/S4 → S5 → S6 → S7 | 公职分类本身不产生自由；自由来自职业不再唯一 + 资质可跨职业 | 把 S6 提前到 S5 之前；S6 仍依赖 S3 |
| **D2** | 公职分层 | `branch / agency / rank / jurisdiction` | 避免一个机关一个 job 的配置爆炸 | agency 先只做 3 个（LSPD/LSSD/FIB） |
| **D3** | 律师 / 银行归类 | 律师 = `bar` + 律所；银行职员 = org + banking；监管 = `treasury` office | 公权力与服务分离 | 改银行职员为 office 需重写冲突矩阵 |
| **D4** | 职业去留 | **保留为 `affiliation.post`** | 284 处引用、35 个资源；删它是重写 | P2 后再评估是否删 job |
| **D5** | 资质存储 | **表 + metadata 投影** | 需要唯一键、过期、issuer、审计 | 先只做主表，投影后续补 |
| **D6** | 辖区 | `city / county / state / federal / water / base` | 县警/FIB/军队要分权 | 先只做 city/county |
| **D7** | 迁移方式 | **投影先行 + 影子模式 + 逐 verb enforce** | 可回滚、可测试 | `identity_authority_mode=off` |
| **D8** | S1 的 office 回填 | **只建表，0 行** | S1 没有 org/agency/jurisdiction；回填会造「无 org 绑定的孤儿权力」（设计 §4.4） | office 行由 S6 的任命服务写入 |
| **D9** | legacy 资质映射 | `driver→drive.light`、`heavy→drive.heavy`、`pilot→air.fixed`、`boat→boat`、`weapon→weapon`、`hazmat→hazmat`；`held→active`，`unclaimed` 不建行，`suspended/revoked` 原样；`business` 不回填；`driver` 标 `grandfathered=1` | 现有语义能一一对上；`business` 没有消费点 | 新增资质先登记 `Config.QuaidCatalog` |
| **D10** | S1 对账范围 | **只对账 qualification**；job/gang→office 留给 S6 | S1 不建 office 行（D8），对账没有可比对象 | S6 增加 office 对账 |
| **D12** | 组织种子与映射 | 种子放 `T-CityLite.base/resources/[system]/core-identity/config/orgs.lua`：**19 个 job 组织（覆盖 21 个 job 名）+ 6 个帮派 = 25 条**；`identity_org` 增 `job_name` / `gang_name`（各自 UNIQUE） | 映射必须有唯一事实源，回填与回退共用同一份。2026-12-08 实测 config 是 25 条组织；「21」是 job 名数（lscustoms 有 3 个 job），不是组织数 | 新增组织先改 config/orgs.lua，再跑种子漂移测试 |
| **D13** | 成员写入方式 | **不改 qb-management**；qb-core 仍是 job/gang 唯一写者，identity 只监听 `QBCore:Server:OnJobUpdate` / `OnGangUpdate` 镜像成员行；读取未命中时回退 `job.name` / `gang.name` 与种子映射匹配 | 重写 hire/fire/transfer 的 blast radius 太大；事件镜像 + 读回退能保持行为不变 | qb-management 改调 `Identity.SyncMember` 时再收口 |
| **D14** | 主职唯一 | DB 兜底：`active_primary = IF(status='active' AND is_primary=1, 1, NULL)` 生成列 + `UNIQUE(citizenid, active_primary)`；`UNIQUE(org_id, citizenid)` 保证同组织一条 | 双主职/重复成员不能靠 Lua 先读后写 | 删除生成列前必须先在服务层加锁 |
| **D15** | 读者改造 | `custom-storage` / `custom-industry` 先调 `exports['core-identity']:service_identity_GetOrgMembership(src, orgId)`；**未命中（nil / member=false / 服务未就绪）再走原 config 判定** | 迁移期双读；identity 的 deny 不能当硬拒绝，否则未回填的组织会立刻失去仓库/产业访问 | S5 把生产门禁完全切到 identity 后再删 legacy 分支 |

决策写进 `CHANGELOG.md` 与设计稿 §16；若你要改，改的是参数与顺序，不是目标模型。

---

## 1. 基线事实

不重复设计稿 §1；这里只留施工要用的四个数：

| 项 | 基线（2026-12-06） | 施工含义 |
|---|---|---|
| `PlayerData.job` 引用 | 284 处 / 35 个资源 | 不能同批替换；S1 先做投影，S6 只改执法 |
| `type == 'leo'` | 83 处 | S2 先接 5 个代表动词，S6 再扩 |
| 组织映射副本 | 3 份（career / storage / industry） | S3 收敛为 `identity_org` |
| 证书可用性 | 驾照默认 `true`、非航空不拦、吊销可买回 | S4 先修授予路径，再谈扩展 |

复核命令见设计稿 §1.5。

---

## 2. 范围

### 2.1 要做

- 一套身份权威（office / qualification / org）+ metadata 投影。
- 一个 `Can(actor, verb, target, ctx)` 权限入口 + 策略表 + 影子模式。
- 组织实体与多归属；资产按 `org_id` 归属。
- 资质 `skill` / `permit` 生命周期；修复证书授予路径。
- 公职 `security / legal / administration / treasury` 四个分支的**可运行切片**。
- 手机 / MDT / JobBoard 的显示投影。

### 2.2 明确不做

| 不做 | 理由 |
|---|---|
| 删除职业、工资、老板菜单 | 284 处引用；删它是重写 |
| 一次加 15 个机关 job | 用 branch/agency/rank/jurisdiction |
| 在 P0 改行为 | P0 只统一真相；行为切换在 P1/P2 |
| 新开 NUI 页面做身份管理 | v1 用现有手机身份卡 / MDT |
| 让公职直接改银行余额 | 钱只走 `CityTreasuryService` / `Player.Functions` |
| 为不存在的玩法造技能 | 只替换已有 loop（采矿/酿酒/热狗/出租），新玩法另开内容 issue |
| 一次开放全部技能 | 先载具/武器/采矿/钓鱼 |
| 选举 / 弹劾系统 | v1 只做任命/停职/免职 + 审计 |

---

## 3. 目标模型（摘要）

```
角色
├─ class: civilian | public_office
├─ affiliation[]: org_id + post + rank + status
├─ office: branch + agency + rank + jurisdiction + status
├─ qualification[]: kind(skill|permit) + level + status + issuer + expires_at
└─ duty: on/off shift
```

判定顺序：

1. `Can()` 先看 verb 是否登记；未登记返回 `not_policy`。
2. 公职动词必须有 active office + 正确 agency + 在辖区 + 必要 duty。
3. 资质动词看 `skill/permit` 状态与有效期。
4. 资产动词看 `org_member` + post allowlist。
5. 任何拒绝都带 reason，敏感动作写 `authority_audit`。

---

## 4. 切片与依赖

| # | 切片 | 依赖 | 目标 |
|---|---|---|---|
| **S1** | 统一身份真相 + `authority_audit` | 无 | 建权威、回填、投影、不改行为 |
| **S2** | `Can()` + 策略表 + 影子模式 | S1 | 5 个代表动词先接，证明等价 |
| **S3** | 组织实体 + 多归属 | S1 | 一人多组织、资产按 org |
| **S4a** | 证书授予路径堵漏（#542 前半） | S1 | 先扣费后授权、吊销不可自助买回、失败回滚 |
| **S4b** | 资质/许可统一（#542 剩余） | S1 | skill/permit 生命周期；metadata 投影 |
| **S5** | 平民技能门禁替换 | S3、S4b | 采矿/酿酒/热狗等已有 loop |
| **S6** | 公职 office + 安全分支 | S2、S3 | LSPD/LSSD/FIB + 辖区 + 执勤 |
| **S7** | 法律/行政/财政分支 | S4、S6 | 检察官/法警、市长预算、treasury |
| **S8** | 投影与客户端 | S3、S4、S6 | 手机身份卡、JobBoard、MDT |

依赖图：

```
S1 ──► S2 ───────────────┐
 │                        ├──► S6 ──► S7 ──► S8
 ├──► S3 ─────────────────┤
 └──► S4 ──► S5           │
        └─────────────────┘
```

- **S1 是唯一链头**；S2/S3/S4a、S4b 可在 S1 合并后并行。
- S5 依赖 S3（组织/配额）与 S4b（skill/permit）。
- S6 依赖 S2（`Can()`）与 S3（office 绑定 org）。
- S7 依赖 S4b（bar 资质）与 S6（office 模型）。
- S8 依赖 S3/S4b/S6 的投影字段。
- S4a（授予路径堵漏）不依赖 S2/S3，可与 S4b 分开合并；S4b 才建 qualification 服务。

---

## 5. 验收标准（可执行）

| # | 标准 | 怎么验证 |
|---|---|---|
| 1 | 迁移幂等 | 同一迁移连跑两次无错；行数不翻倍；`pytest tests/architecture/test_migration_versions.py` 绿 |
| 2 | fixture 与迁移一致 | `pytest tests/architecture/test_fixture_schema.py` 绿 |
| 3 | 新表 owner 唯一且被扫描 | `pytest tests/architecture/test_table_owners.py` 绿；`scan` 含 `core-identity` |
| 4 | 资源会启动 | `python tools/dev/boot_cfg.py --check` 绿；起服后 `core-identity` 在资源列表 |
| 5 | 投影等价 | 回填后 `PlayerData.job` / `metadata.licences` / `cert_status` 与 legacy 逐玩家一致；差异报告 0 |
| 6 | `Can()` 矩阵 | 每个 verb 的 allow/deny 用例全绿；反向注入删条件 → 对应用例红 |
| 7 | 影子模式 | 脚本场景跑 24h：`authority_shadow_mismatch = 0`；无 PII |
| 8 | 证书授予 | 无现金购买失败；吊销后购买失败；同 `ref` 第二次不重复扣费 |
| 9 | 多组织 | 1 主 + 2 兼职可存取各自资产；不能串仓；主职投影正确 |
| 10 | 公职 | 停职/下班/越辖区/错机关四类拒绝都能复现；法官不需要 duty |
| 11 | 文档闸门 | `python tools/docs_lifecycle.py --check` 0 error；`pytest tests/architecture/test_docs_links.py tests/architecture/test_docs_status.py tests/architecture/test_tree_placement.py -q` 绿 |
| 12 | 交付闸门 | `python tools/dev/release_check.py` 无新增阻断；`gh` issue lint 0 违规 |

运行环境：本机 pytest 走 `uv run --with pytest python -m pytest <path> -q`；
全量 `tests/unit + tests/architecture` 可能十几分钟，放后台跑。

---

## 6. 架构对照

| 项 | 内容 |
|---|---|
| 涉及平面 | P0 shared/config、P1 NUI（仅 S8）、P2 client（仅投影/UI）、P3 server（主战场）、P4 DB（新表/迁移） |
| 跨平面契约 | 新增 server-only 导出 `Identity.*`；不新增 net event；`metadata.identity` 是投影；错误码见设计稿 §10.3 |
| 依赖方向 | P1 → P2 → P3 → P4；identity 服务在 P3，读 P4；P0 只放 verb/agency 常量，不放 IO |
| 宪法条款 | 1 服务端权威（S2/S6/S7）、2 钱只走网关（S4/S7）、3 SQL 参数化（S1/S3）、4 新事件登记（全片不新增 net event）、5 幂等（S1/S4）、6 表 owner（S1/S3）、7 诊断不落 PII（S2/S8）、8 一次一个平面（每片）、9 测试（全片）、10 交付三件套（每片 PR） |

---

## 7. 回滚方式

| 层 | 回滚 |
|---|---|
| 行为 | `identity_authority_mode=off`；恢复 legacy 判定 |
| 代码 | 每片一个 PR，`git revert <sha>` |
| 数据 | 新表只增不删；旧列保留到 P3；删除列单独 PR + 备份 |
| 运行时 | `restart core-identity`；若改 qb-core 适配器，整机重启（不要热 restart qb-core） |
| 客户端 | S8 前端回退到 legacy 投影；NUI 不做破坏性改动 |

---

## 8. 风险

| 风险 | 概率 | 影响 | 缓解 |
|---|---|---|---|
| 影子模式差异太多，无法收敛 | 中 | S2 卡住 | 先只接 5 个代表 verb；差异按 verb 分组；必要时退回 B 方案 |
| `PlayerData.job` 投影与 legacy 双向写打架 | 中 | 权限/工资错乱 | 投影单向；`SetJob` 适配器只走 identity service；对账任务 |
| 多组织导致资产串仓 | 中 | 经济/仓库漏洞 | `org_member` 唯一约束 + 资产 ACL 用例 |
| 公职头衔没有动词 | 中 | 纸面官、玩家失望 | 每片先写 verb 再发头衔；S6/S7 验收含真实动作 |
| 资质开放导致通胀 | 中 | 经济失衡 | 先做载具/武器；生产类技能带日配额；产业配额联动 |
| 删除旧列破坏上游 | 低 | 资源报错 | P3 单独 PR + 备份 + 回滚脚本；旧列保留到确认 |
| qb-core 适配器热重启崩溃 | 中 | 玩家卡死 | 改 qb-core 一律整机重启；S1 不碰 qb-core 热路径 |

---

## 9. 测试计划

| 层 | 内容 |
|---|---|
| 单元 | identity service、状态机、`Can()` 矩阵、投影、回填、幂等 |
| 契约 | 表 owner、fixture、迁移版本、export 签名、无新 net event |
| 反向注入 | 删 status/agency/jurisdiction/duty/qual 条件 → 对应用例红；先授权后扣费 → 免费证用例红 |
| 影子 | 脚本场景（逮捕/开单/判决/发证/查证/取车）新旧判定逐条对比 |
| 真机 | `core-identity` 启动无 SCRIPT ERROR；手机身份卡；MDT office 快照；市长预算 cap |
| 闸门 | docs links/status/tree、release_check、issue_lint |

反向注入的最低要求：每条断言必须能指出「删哪一行 → 哪条用例红」；只改 SQL 字面量不算。

---

## 10. 并行度与文件所有权

| 片 | 独占文件/目录 | 禁止触碰 |
|---|---|---|
| S1 | `[system]/core-identity/**`、迁移、fixture、table_owners | `custom-police/**`、`custom-justice/**` |
| S2 | core-identity 的 can.lua、config/policy.lua | 各业务资源的权威判定（只加 shadow 探针） |
| S3 | core-identity 的 org.lua、identity_org 迁移 | 产业/银行钱路径 |
| S4a | certificates / cityhall 的授予路径 | 公职 office 逻辑、钱网关 |
| S4b | core-identity 的 qualification.lua、certificates 适配 | 公职 office 逻辑 |
| S5 | `custom-mining/**`、quest 的已存在 loop | 新玩法内容 |
| S6 | core-identity 的 office.lua、custom-police 服务端 | `custom-justice/**`、经济 |
| S7 | `custom-justice/**`、`city_treasury_service.lua` 的权限入口 | `custom-police/**` |
| S8 | custom-phone 的身份投影与 web 前端 | 服务端权威判定 |

并行规则：S2/S3/S4 可在 S1 合并后同时开，但迁移版本号预先分配
（S1 `v4.10`、S3 `v4.11`、S4 `v4.12`），避免撞版本闸门。

---

## 11. Issue 映射

| 片 | Issue | 状态 |
|---|---|---|
| Epic | #538 | open（S1/S2/S3/S4a 已合并） |
| S1 | #539 | done（PR #621） |
| S2 | #540 | done（PR #624） |
| S3 | #541 | done（PR #623） |
| S4a | #542 | done（PR #622，授予路径） |
| S4b | #542 | done（PR #626，资质统一） |
| S5 | #543 | done（PR #635） |
| S6 | #544 | done（PR #648） |
| S7 | #545 | wip（施工分支 `feat/identity-s7`；落地记录见 02-build-plan） |
| S8 | #546 | done（S8a #634、S8b #655） |
| S9 | #653 | wip（S9a 服务端基础 #654 已合并；S9b 航校 UI 待做） |

> 已回填；本文与各 issue、epic 路线图双向可查。

---

## 12. 下一步

1. S1–S8 已合并（S8a #634 / S8b #655）；S9a 考试服务端基础 #654 已合并，默认关闭。下一片是 S9b（航校 UI + 旧 quest 退役）。
2. S9b 需要 S9a 的会话 API；打开 `pilot_exam_required=1` 之前必须先上线航校 UI，否则首次发照会被 `exam_required` 拒绝。
3. 每片一个 PR；合并前跑 §5 的闸门，实机项见桌面清单。
4. 若要改 D1（先公职），回 `D1=A` 即可；其余决策已按推荐代拍。
