-- v4.8_city_treasury.sql — S3 市政账户 + 税改道 + 宏观快照（#434）。
--
-- 为什么复用 `bank_accounts` 而不是新建 `city_treasury` 表：
--   1) qb-banking 启动时把 `bank_accounts` **全量**载入 `Accounts`
--      （resources/[qb]/qb-banking/server.lua 的 `SELECT * FROM bank_accounts`），
--      余额查询/增减的出口（`GetAccount` / `GetAccountBalance` / `AddMoney` /
--      `RemoveMoney`）无需新增存储即可读到市政账户；
--      注意：现有玩家银行 UI 的 `CanUseAccount` 对 `city` 类型 fail closed（不是成员/职业/帮派），
--      所以市政账户不会出现在玩家自己的账户列表里 —— 这是刻意的权限边界；
--      管理面/手机端要展示时按 `account_type='city'` 单独取，不需要再建一张表。
--   2) S3 只需要约定 `account_name = 'city_treasury'`，不复制余额守卫规则；
--   3) 新建同构表会让“组织/公共资金”出现第三套账本（`org_treasury` 已经是第二套），
--      日后再收敛要同时迁移三份余额和流水。
-- 代价：`account_balance` 仍是 `int(11)`（约 21 亿上限），与 bank_accounts 既有语义一致；
--       超出这个量级之前应先做类型迁移，而不是在 S3 里单开一张表。
--
-- `city_treasury_audit` 是本片的**变更流水 + 幂等键**：不依赖 `bank_statements`
-- （后者没有 ref、且按 qb-banking 的 player/account 语义写入）。`ref` 唯一键让
-- Deposit/Spend 重放不会二次改余额；economy_ledger 仍是对账层，二者分工不同。
--
-- Idempotent: 枚举 MODIFY 可重复执行；账户 INSERT ... ON DUPLICATE KEY UPDATE
-- 不重置余额；索引先用 information_schema 判重再 PREPARE/EXECUTE；快照去重
-- 只删同 week_start 的旧行（该表在 S3 之前全仓 0 写入者）。
--
-- 上游设计：docs/plan/economy/02-build-plan.md §2 S3；施工单元：#434。

-- ── 1. 给 bank_accounts 增加 city 枚举值 ──────────────────────────────────
-- 重复执行同样的 MODIFY 是 no-op；已有 'city' 的库不会被改成别的枚举。
ALTER TABLE `bank_accounts`
  MODIFY COLUMN `account_type` enum('shared','job','gang','city') NOT NULL;

-- ── 2. 市政账户（唯一行，按 account_name 幂等）────────────────────────────
-- ON DUPLICATE KEY 只校正类型，**不碰余额**：迁移重跑不能把市政余额清零。
INSERT INTO `bank_accounts` (`citizenid`, `account_name`, `account_balance`, `account_type`, `users`)
VALUES (NULL, 'city_treasury', 0, 'city', '[]')
ON DUPLICATE KEY UPDATE `account_type` = 'city';

-- ── 3. 市政变更流水（ref 幂等）───────────────────────────────────────────
CREATE TABLE IF NOT EXISTS `city_treasury_audit` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `ref` varchar(96) NOT NULL,
  `direction` enum('in','out') NOT NULL,
  `amount` bigint(20) NOT NULL,
  `reason` varchar(96) NOT NULL,
  `actor` varchar(64) DEFAULT NULL,
  `balance_after` bigint(20) DEFAULT NULL,
  `created_at` datetime(3) NOT NULL DEFAULT current_timestamp(3),
  PRIMARY KEY (`id`),
  UNIQUE KEY `uniq_ref` (`ref`),
  KEY `idx_created` (`created_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

SET @has_city_audit_uniq := (
    SELECT COUNT(*) FROM information_schema.STATISTICS
    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'city_treasury_audit'
      AND INDEX_NAME = 'uniq_ref'
);
SET @sql_city_audit_uniq := IF(@has_city_audit_uniq = 0,
    'ALTER TABLE city_treasury_audit ADD UNIQUE KEY uniq_ref (ref)', 'DO 0');
PREPARE stmt_city_audit_uniq FROM @sql_city_audit_uniq;
EXECUTE stmt_city_audit_uniq;
DEALLOCATE PREPARE stmt_city_audit_uniq;

-- ── 4. economy_snapshots：week_start 唯一键（upsert 的落点）───────────────
-- 该表自 v2.0 起只有普通索引 idx_week，且全仓没有写入者（S3 之前的审计结论）。
-- 先删同周重复行，否则 ADD UNIQUE KEY 会失败；DELETE 本身可重复执行。
DELETE `old` FROM `economy_snapshots` `old`
INNER JOIN `economy_snapshots` `keep`
    ON `old`.`week_start` = `keep`.`week_start`
   AND `old`.`id` < `keep`.`id`;

SET @has_snapshot_week_uniq := (
    SELECT COUNT(*) FROM information_schema.STATISTICS
    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'economy_snapshots'
      AND INDEX_NAME = 'uniq_week'
);
SET @sql_snapshot_week_uniq := IF(@has_snapshot_week_uniq = 0,
    'ALTER TABLE economy_snapshots ADD UNIQUE KEY uniq_week (week_start)', 'DO 0');
PREPARE stmt_snapshot_week_uniq FROM @sql_snapshot_week_uniq;
EXECUTE stmt_snapshot_week_uniq;
DEALLOCATE PREPARE stmt_snapshot_week_uniq;
