-- v4.7_economy_ledger.sql — S2 统一资金流水（#433）。
--
-- 一张 append-only 的账本，五个层（cash / bank / org / city / crypto）共用。
-- 与 `org_ledger` 的分工：`org_ledger` 是产业金库的内部账（带 cycle / prestige 语义），
-- `economy_ledger` 是**全服资金流**的对账层 —— 成对记录（pair_id）让 Σin = Σout 可验证。
--
-- 关键列：
--   ref      外部幂等键。**单列 UNIQUE**：同一 ref 第二次写入必须被数据库拒绝。
--            成对写入时两行不能共用同一个 ref（否则第二行必撞键），所以
--            Ledger.RecordPair 会落成 `<base>:out` / `<base>:in`。
--            MySQL 的唯一索引允许多行 NULL，因此无 ref 的普通流水不受影响。
--   pair_id  成对两行共享的值（约定为 out 行的 id）。S4 转账 / S5 组织金库用它
--            验证「一笔业务两行账」。
--   layer    moneytype 的映射：cash→cash / bank→bank / crypto→crypto；
--            org / city 由 S3 / S5 直接写入（玩家事件采集不到这两个层）。
--   amount   BIGINT。金额入口（SecurityService.ValidateAmount）允许小数（工资佣金），
--            采集层按四舍五入落整；这是本片的既定取舍，避免 BIGINT 列在严格模式下
--            因 0.5 这类值直接报错。
--
-- Idempotent: CREATE TABLE IF NOT EXISTS + 三个索引各自先查 information_schema
-- 再 PREPARE/EXECUTE（形状沿用 v2.1 / v4.3）；连跑两次是 no-op。
--
-- 上游设计：docs/plan/economy/02-build-plan.md §2 S2；施工单元：#433。

CREATE TABLE IF NOT EXISTS `economy_ledger` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `ts` datetime(3) NOT NULL DEFAULT current_timestamp(3),
  `layer` enum('cash','bank','org','city','crypto') NOT NULL,
  `citizenid` varchar(11) DEFAULT NULL,
  `org_id` varchar(64) DEFAULT NULL,
  `amount` bigint(20) NOT NULL,
  `direction` enum('in','out') NOT NULL,
  `balance_after` bigint(20) DEFAULT NULL,
  `reason` varchar(96) NOT NULL,
  `source_resource` varchar(48) DEFAULT NULL,
  `ref` varchar(96) DEFAULT NULL,
  `pair_id` bigint(20) DEFAULT NULL,
  PRIMARY KEY (`id`),
  UNIQUE KEY `uniq_ref` (`ref`),
  KEY `idx_citizen` (`citizenid`,`id` DESC),
  KEY `idx_layer_ts` (`layer`,`ts`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ── 索引补建（老库/半成品表）──────────────────────────────────────────────
-- MySQL 8 没有 `ADD INDEX IF NOT EXISTS`，沿用 v2.1 的 information_schema 守卫。
SET @has_uniq_ref := (
    SELECT COUNT(*) FROM information_schema.STATISTICS
    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'economy_ledger'
      AND INDEX_NAME = 'uniq_ref'
);
SET @sql_uniq_ref := IF(@has_uniq_ref = 0,
    'ALTER TABLE economy_ledger ADD UNIQUE KEY uniq_ref (ref)', 'DO 0');
PREPARE stmt_uniq_ref FROM @sql_uniq_ref;
EXECUTE stmt_uniq_ref;
DEALLOCATE PREPARE stmt_uniq_ref;

SET @has_idx_citizen := (
    SELECT COUNT(*) FROM information_schema.STATISTICS
    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'economy_ledger'
      AND INDEX_NAME = 'idx_citizen'
);
SET @sql_idx_citizen := IF(@has_idx_citizen = 0,
    'ALTER TABLE economy_ledger ADD INDEX idx_citizen (citizenid, id DESC)', 'DO 0');
PREPARE stmt_idx_citizen FROM @sql_idx_citizen;
EXECUTE stmt_idx_citizen;
DEALLOCATE PREPARE stmt_idx_citizen;

SET @has_idx_layer_ts := (
    SELECT COUNT(*) FROM information_schema.STATISTICS
    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'economy_ledger'
      AND INDEX_NAME = 'idx_layer_ts'
);
SET @sql_idx_layer_ts := IF(@has_idx_layer_ts = 0,
    'ALTER TABLE economy_ledger ADD INDEX idx_layer_ts (layer, ts)', 'DO 0');
PREPARE stmt_idx_layer_ts FROM @sql_idx_layer_ts;
EXECUTE stmt_idx_layer_ts;
DEALLOCATE PREPARE stmt_idx_layer_ts;
