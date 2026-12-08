---
id: euro-s6c-hazmat-migration
type: runbook
status: active
system: quest
owner: hermes
updated: 2026-12-08
review_by: 2027-06-30
---

# 欧卡 S6c — 危险品许可（hazmat）迁移 / 回滚说明

> 关联：`docs/plan/jobs-content/20-euro-completeness.md` §6（风险与成本）、issue #586。
> 本文只说明**数据与授权面**，机制实现见
> `T-CityLite.base/resources/[custom]/custom-quest/server/quest_logistics_validators.lua`
> 与 `T-CityLite.base/resources/[custom]/custom-quest/server/quest_manager.lua` 的 `4b2` 门控。

## 1. 事实与约束

- **无 DDL / 无新表**：许可状态沿用 `players.metadata.licences.hazmat`（boolean），
  与 `custom-certificates:HasLicense(source, 'hazmat')` 的既有查询口径一致。
- **授权入口**：`custom-career` 的证书体系。`AddPlayerCert(source, 'hazmat_license')`
  会把 `hazmat_license` 写进 `players.certs`，并同步
  `metadata.licences.hazmat = true`；`RemovePlayerCert` 反向操作。
- **接单门控**：模板 `logistics_manifest.hazard >= 2`（当前只有 `euro_fuel_tanker`）
  在 `TriggerQuest` 时查询 `custom-certificates:HasLicense(source, 'hazmat')`；
  无证返回「需要危险品运输许可（hazmat）」，任务不会落库。
- `custom-certificates` 的 `Config.CertificateTypes` **没有**新增 `hazmat` 条目：
  本许可是职业/管理授予的元数据许可，不需要市政厅实体证件物品。

## 2. 上线迁移（必须人工执行一次）

本次代码不自动给任何角色发证。上线后：

1. **新角色 / 正常玩法**：通过职业或管理流程调用
   ```lua
   exports['custom-career']:AddPlayerCert(source, 'hazmat_license')
   ```
   需要批量操作时，由管理脚本按 source 逐个调用（`AddPlayerCert` 是幂等的）。
2. **存量已跑过危险品线的司机（可选，grandfather）**：默认**不自动补发**。
   如果运营决定不惩罚改版前已经跑过 `euro_fuel_tanker` 的角色，可执行下面这段
   **一次性** SQL（先备份 `players.certs` / `players.metadata`）：

   ```sql
   -- 仅给完成过 euro_fuel_tanker 且没有 hazmat_license 的角色补证（MariaDB 10.2+）
   UPDATE players p
   JOIN (
       SELECT DISTINCT citizenid
       FROM player_quests
       WHERE quest_id = 'euro_fuel_tanker' AND status = 'completed'
   ) q ON q.citizenid = p.citizenid
   SET p.certs = JSON_ARRAY_APPEND(
           CASE WHEN p.certs IS NULL OR p.certs = '' THEN JSON_ARRAY()
                ELSE p.certs END,
           '$', 'hazmat_license'),
       p.metadata = JSON_SET(
           CASE WHEN p.metadata IS NULL OR p.metadata = '' THEN JSON_OBJECT()
                ELSE p.metadata END,
           '$.licences.hazmat', TRUE)
   WHERE JSON_CONTAINS(
           CASE WHEN p.certs IS NULL OR p.certs = '' THEN JSON_ARRAY()
                ELSE p.certs END,
           JSON_QUOTE('hazmat_license')) = 0;
   ```

   > 注意：`players.certs` / `players.metadata` 必须是合法 JSON 文本；
   > 若线上列类型/默认值不同（NULL / 空串 / `'[]'` / `'{}'`），先在测试库跑一遍。
   > 在线玩家还需重新登录或刷新 qb-core 玩家缓存后 `HasLicense` 才会读到新值。

3. **验证**：
   ```sql
   SELECT citizenid, certs,
          JSON_EXTRACT(metadata, '$.licences.hazmat') AS hazmat
   FROM players
   WHERE JSON_CONTAINS(certs, JSON_QUOTE('hazmat_license'));
   ```
   以及游戏内：无证角色在手机任务页看到「危险品运输许可（hazmat）」未满足，
   点接取被拒绝；有证角色可正常接单。

## 3. 回滚

按影响面从大到小：

1. **代码回滚**：`git revert` 本切片提交（S6c）。门控、保险、超载罚款一起撤销；
   模板的 `max_weight_kg` / `class_limits` 字段留在配置里也无副作用。
2. **撤销已发许可（只撤本次补发的角色）**：
   ```sql
   UPDATE players
   SET certs = JSON_REMOVE(
           certs,
           JSON_UNQUOTE(JSON_SEARCH(certs, 'one', 'hazmat_license'))),
       metadata = JSON_SET(metadata, '$.licences.hazmat', FALSE)
   WHERE JSON_CONTAINS(certs, JSON_QUOTE('hazmat_license'));
   ```
   若无法精确定位原补发名单，**不要**执行这条全表语句；改用
   `exports['custom-career']:RemovePlayerCert(source, 'hazmat_license')` 按角色撤销。
3. **数据回滚不需要动 `player_quests`**：S6c 没有新增表/列，任务记录里的
   `manifest.insured` 只是既有 JSON 审计字段的一部分。

## 4. 风险与已知边界

- 许可查询在 `custom-certificates` 资源缺失时按既有约定 fail-open（与 `min_license`
  一致）；生产必须确保 `custom-certificates` 已启动。
- `AddPlayerCert` 会把 `certs` 整包写回 `players.certs`，与其它证书共用同一列；
  批量 SQL 前务必备份，避免覆盖并发写入。
- 本切片不新增任何 net event，也不改现有 9 条模板的 id / step id。
