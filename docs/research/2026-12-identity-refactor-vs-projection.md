---
id: research-2026-12-identity-refactor-vs-projection
type: research
status: draft
system: identity
owner: hermes
updated: 2026-12-06
review_by: 2027-06-30
tracks: [qb-core, custom-career, custom-certificates, custom-storage]
---

# 选型：身份 / 公职 / 资质 —— 重构 vs 投影

> **问题**：身份、职业、组织、证书这四件事要不要重构？如果重构，是一次性重写，还是先加投影层？
> **结论**：**目标是重构，手段是投影先行、逐动词切换**。纯投影到不了目标；大爆炸重构风险不可接受；
> 渐进重构（strangler）加权得分最高，且每一步都能回滚。
>
> 配套设计：[`docs/server-design/14-identity-authority.md`](../server-design/14-identity-authority.md)。
> 施工计划：[`docs/plan/identity-authority/01-plan.md`](../plan/identity-authority/01-plan.md)。

---

## 1. 问题陈述

现在的身份系统不是「设计错了」，而是**长出了五套半**：`job`、`gang`、career 的
`rank_tier/department/certs`、`metadata.licences`、`metadata.cert_status`、
`metadata.qualifications`，外加死列 `players.qualifications` 和手机显示投影 `PhoneIdentity`。

这带来三个具体后果：

1. **权限不可审计**：同一个「执法权」有 83 处 `type == 'leo'`、约 95 处按 `job.name`、219 处
   `onduty` 引用；改一个机关要改几十处。
2. **身份不可组合**：一人只能一个 job；job + gang 反而能并存；不能同时是警察 + 律师/预备役/银行顾问。
3. **资质不成立**：驾照默认 `true`；除飞机外不拦；吊销后市政厅能买回；先授权后扣费。

所以决策不是「要不要重构」，而是「**怎么重构才不把服搞挂**」。

---

## 2. 三个候选方案

| 方案 | 做法 | 交付形态 | 典型工期 |
|---|---|---|---|
| **A 大爆炸重构** | 一次性用 identity/office/qualification 替换 job/gang/licences；所有调用点同批迁移 | 一个大 PR / 一个长分支 | 8–12 周，单点切换 |
| **B 纯投影** | 保持 job/gang/licences 不变；新增只读 identity 投影，给手机/UI 显示 | 一个小 PR / 一个只读层 | 1–2 周 |
| **C 渐进重构（strangler）** | 先建新权威 + 投影，再逐动词切换；旧路径保留到新路径稳定 | 8 个可独立回滚的切片 | 10–15 周，分片上线 |

> **B 不是「什么都不做」**：它能解决「手机显示的身份不对」「没有统一身份卡」这类问题，
> 但它不改变任何权限判定，因此到不了「公职/平民 + 资质」的目标。

---

## 3. 评价维度与权重

权重按本项目当前风险结构定：**目标覆盖最重要，其次是可回滚性**；工期不是第一优先级，
因为「做错再重做」的成本远高于「分片多做两周」。

| 维度 | 权重 | 判据 |
|---|---|---|
| 目标覆盖 | 30% | 能否支持公职/平民、branch/agency/rank、skill/permit、多组织 |
| 风险 / 可回滚 | 20% | 出错时能否一键回旧路径；是否影响在线玩家 |
| 改动面 / 工期 | 15% | 涉及资源数、调用点数、并行度 |
| 可测试性 | 15% | 能否影子对比、离线单测、反向注入 |
| 上游兼容 | 10% | qb-garages / qb-shops / qb-management 是否要同批改 |
| 数据一致性 | 10% | 是否新增第六套存储、是否可对账 |

---

## 4. 证据（2026-12-06 实测）

| # | 事实 | 数值 | 来源 |
|---|---|---|---|
| 1 | `PlayerData.job` 引用 | 284 处 / 35 个资源 | `grep -rn --include=*.lua "PlayerData\.job" resources \| wc -l` |
| 2 | `type == 'leo'` / `type ~= 'leo'` | 83 处 | 同上，替换 pattern |
| 3 | 按 `job.name` 判断 | 约 95 处 | 按资源汇总 |
| 4 | `onduty` 引用 | 219 处 | `grep -rn --include=*.lua "onduty" resources \| wc -l` |
| 5 | `CheckTrinityAccess` 调用点 | 0 | `grep -rn "CheckTrinityAccess" resources \| wc -l` |
| 6 | `AddPlayerCert` / `RemovePlayerCert` 调用点 | 0 | 同上 |
| 7 | 职业 / 帮派 / 组织 | 22 / 7（含 none）/ 25 | jobs.lua、gangs.lua、custom-storage 配置 |
| 8 | 证书类型 | 5 | custom-certificates 配置 |
| 9 | 组织映射副本 | 3 份 | custom-career、custom-storage、custom-industry |
| 10 | 驾照默认值 | `true` | qb-core PlayerDefaults |
| 11 | 非航空载具校验 | 直接 `return true` | custom-certificates 客户端 export |
| 12 | 市政厅授予顺序 | 先 grant 后扣费 | qb-cityhall 服务端事件 |
| 13 | 吊销后恢复 | `GrantLicense` 只拒绝 `held` | custom-certificates 服务端 |
| 14 | 市长预算权 | `/cityfund spend` 仅管理员 | city_treasury_service |
| 15 | 标签系统里的 mayor | 算 `civilian` | custom-career `RoleOf` |
| 16 | 警察 + 帮派 | 允许并存；RoleOf 先判 gang | qb-core 无互斥；career RoleOf |

### 4.1 这些数字说明什么

- **改动面**：284 处 / 35 个资源不是「一天能替换」的量；A 方案的同批迁移会让一个 PR 同时碰
  执法、经济、手机、任务、载具五个平面，review 和回滚都不可行。
- **目标缺口**：B 方案不碰这 284 处，所以它能改善显示，但不能让「平民持证采矿」「县警只在县内执法」
  成立；目标覆盖只有 2/5。
- **已有资产**：`QualificationService`、`career_identity` state bag、`police_audit`、`police_units`、
  `world_state.region_id` 都可以复用；C 方案不需要从零造。
- **可利用缺口**：先授权后扣费、吊销可买回，说明「证书」现在连自己都守不住；这必须先修，
  否则新模型只是把漏洞换个名字。

---

## 5. 评分

### 5.1 原始分（1–5，越高越好）

| 维度 | 权重 | A 大爆炸 | B 纯投影 | C 渐进 |
|---|---:|---:|---:|---:|
| 目标覆盖 | 30% | 5.0 | 2.0 | 4.5 |
| 风险 / 可回滚 | 20% | 1.0 | 5.0 | 4.0 |
| 改动面 / 工期 | 15% | 1.0 | 5.0 | 3.0 |
| 可测试性 | 15% | 2.0 | 4.0 | 4.5 |
| 上游兼容 | 10% | 1.0 | 5.0 | 4.0 |
| 数据一致性 | 10% | 5.0 | 1.0 | 4.0 |
| **加权总分** | 100% | **2.75** | **3.55** | **4.08** |

计算口径：`Σ(权重 × 分数)`，权重和为 1。脚本输出见 §5.2。

### 5.2 计算与敏感性

```text
A 大爆炸: 0.30×5 + 0.20×1 + 0.15×1 + 0.15×2 + 0.10×1 + 0.10×5 = 2.75
B 纯投影: 0.30×2 + 0.20×5 + 0.15×5 + 0.15×4 + 0.10×5 + 0.10×1 = 3.55
C 渐进:   0.30×4.5 + 0.20×4 + 0.15×3 + 0.15×4.5 + 0.10×4 + 0.10×4 = 4.075 ≈ 4.08
```

敏感性检查：

| 权重方案 | A | B | C |
|---|---:|---:|---:|
| 基准（覆盖 30 / 风险 20 / 工期 15 / 测试 15 / 兼容 10 / 一致性 10） | 2.75 | 3.55 | **4.08** |
| 等权 | 2.50 | 3.67 | **4.00** |
| 覆盖优先（40 / 25 / 10 / 10 / 10 / 5） | 2.90 | 3.50 | **4.15** |

**结论对权重不敏感**：三种口径下 C 都第一，B 都第二，A 都第三。A 的分数被「风险 + 工期 + 兼容」
三项拖垮，而不是被「目标覆盖」拖垮——这正是「方向对、姿势错」的典型。

---

## 6. 方案细节对比

| 维度 | A 大爆炸 | B 纯投影 | C 渐进 |
|---|---|---|---|
| 公职/平民 | ✅ 完整 | ❌ 不改变判定 | ✅ 完整（S6/S7） |
| branch/agency/rank | ✅ | ❌ | ✅ |
| skill/permit | ✅ | ❌ 只显示 | ✅ |
| 一人多组织 | ✅ | ❌ | ✅ |
| 现有 35 个资源 | ❌ 同批改 | ✅ 不改 | ✅ 逐片适配 |
| 在线玩家影响 | ❌ 单点切换 | ✅ 无 | ✅ 可 shadow/off |
| 回滚 | ❌ 只能整体回退 | ✅ 删投影即可 | ✅ 逐片/逐 verb |
| 测试 | ⚠️ 只能整体回归 | ✅ 容易 | ✅ 影子对比 + 反向注入 |
| 数据一致性 | ✅ 一次收敛 | ❌ 新增第六套 | ✅ 先收敛再加维度 |
| 工期 | 8–12 周 | 1–2 周 | 10–15 周 |

### 6.1 A 方案的真实问题

不是「目标不对」，而是：

- 一个 PR 同时改执法、经济、手机、任务、载具；任何一处 review 漏掉，就是线上权限事故。
- 没有影子阶段，无法证明「新判定和旧判定等价」。
- 出问题时只能整体回退，回退又会把已经迁移的数据留在新表里，形成第二套半状态。
- 284 处引用里有一半是 UI/显示，不需要同批改；同批改等于把「显示」和「授权」绑在一起。

### 6.2 B 方案的真实价值

- 能最快解决「手机身份显示不对」「没有统一身份卡」。
- 能给运营一个「公职/资质」的可视化，先验证玩家是否理解这套概念。
- 但它**不能**回答「这个平民能不能采矿」「这个县警能不能在市区开单」；它是投影，不是权威。
- 如果只做 B，最终会得到第六套存储：显示用 identity，判定用 job，两边继续漂移。

### 6.3 C 为什么赢

- **先统一真相**：S1 建权威、收敛五套存储、补审计；行为不变，风险最低。
- **再动词化**：S2 把 83 处 leo 判断收进 `Can()`，影子模式证明等价；可以逐 verb 切换。
- **按自由度排序**：S3/S4/S5 先让平民多组织、多资质、技能门禁；S6/S7 再做公职分支。
- **每片可回滚**：convar `identity_authority_mode=off` + 单 PR revert；新表只增不删。
- **已有资产复用**：`QualificationService`、`career_identity`、`police_audit`、`police_units` 都能接。

---

## 7. 结论

| # | 结论 | 说明 |
|---|---|---|
| 1 | **目标选 A 的终态，路径选 C** | 公职/平民 + branch/agency/rank + skill/permit 是目标；大爆炸不是路径 |
| 2 | **B 是迁移技术，不是目的地** | 投影层必须有，但它是兼容层，不是权威 |
| 3 | **先修证书授予路径** | 先授权后扣费、吊销可买回，这两条不修，资质模型没有信任基础 |
| 4 | **先统一真相再加维度** | 五套存储收敛到一套，否则新模型只是第六套 |
| 5 | **每片必须可回滚** | `identity_authority_mode` + 单 PR revert + 旧列保留到 P3 |

**一句话给后续重构的佐证**：
> 证据支持「必须重构」，但不支持「一次重构」。C 的 4.08 分不是因为它更便宜，
> 而是因为它把「目标覆盖」和「可回滚」同时保住了；A 的 2.75 分也不是因为目标错，
> 而是因为它把 284 处引用、35 个资源和五个平面绑在一次切换里。

---

## 8. 什么情况下我会改判

| 触发条件 | 改判 |
|---|---|
| 玩家规模很小、可接受停机回滚，且团队有 2–3 人并行 review | A 可以缩短为 4–6 周的单次重构，但仍建议保留 shadow |
| 目标只是「手机显示身份」，不做任何权限 | B 足够；不要启动 C |
| `Can()` 的影子模式无法做到低噪声（差异太多、语义不清） | 退回 B + 手工规则，先补执行点，不强行重构 |
| 经济/产业侧先上线，组织实体必须先做 | 把 S3 提到 S2 前；`Can()` 可以晚一拍 |
| 公职分支只有 1–2 个机关，且不做辖区 | 可以跳过 S6 的 jurisdiction，先做 agency + rank |

---

## 9. 对后续施工的约束

1. **不许把 `PlayerData.job` 删掉**；它是兼容投影，P2 之前不改上游。
2. **不许在 P0 改行为**；P0 只建表、回填、对账。
3. **不许跳过影子模式**；每个 verb 切换前必须有 0 mismatch 的证据。
4. **不许把权限写进 NUI/手机 role**；服务端必须重判。
5. **不许把银行余额交给公职**；公职只能改政策/审批，钱走现有网关。
6. **不许一次开放全部技能**；先载具/武器/采矿/钓鱼，其余按玩法逐个接入。

---

## 10. 附录：复核命令

```bash
cd T-CityLite.base

grep -rn --include=*.lua "PlayerData\.job" resources | wc -l
grep -rn --include=*.lua "type == 'leo'\|type ~= 'leo'" resources | wc -l
grep -rn --include=*.lua "onduty" resources | wc -l

for s in CheckTrinityAccess HasQual AddPlayerCert PlayerMatchesTags; do
  printf '%-22s %s\n' "$s" "$(grep -rn --include=*.lua "$s" resources | wc -l)"
done

grep -rn "GrantLicense\|CanDriveVehicleClass\|requiredLicense" resources | head -60
grep -rn "cityfund" resources/[qb]/qb-core/server/services/city_treasury_service.lua | head
```
