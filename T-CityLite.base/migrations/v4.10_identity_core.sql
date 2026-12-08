-- v4.10_identity_core.sql — S1（#539）统一身份真相：三张权威表。
--
-- 设计：docs/server-design/14-identity-authority.md §8.1；施工：docs/plan/identity-authority/02-build-plan.md S1。
--
-- 本迁移只建表，不写业务行：
--   * identity_office          —— 公职任命。S1 建表但保持 0 行（决策 D8）：
--     没有 org / agency / jurisdiction 的回填会造出「无 org 绑定的孤儿权力」；
--     office 行由 S6 的任命服务写入。
--   * identity_qualification   —— 资质权威。回填由 core-identity 启动时按
--     metadata.cert_status / metadata.licences 幂等执行（决策 D9）。
--   * authority_audit          —— 授权审计。回填与对账写 info 行，不写 PII。
--
-- 幂等：只有 CREATE TABLE IF NOT EXISTS，没有 DROP、没有 ALTER 现有表；
-- 同一文件可以连跑两次。回填 INSERT 在运行时使用 ON DUPLICATE KEY UPDATE，
-- 由 (citizenid, qual_id) 与 ref 两个唯一键兜底。
--
-- active_branch 是 STORED 生成列：status='active' 时等于 branch，否则 NULL；
-- MariaDB 允许唯一键里出现多个 NULL，于是「同一 citizenid 每个 branch 最多一个
-- active office」由数据库兜底，不靠 Lua 先读后写。

CREATE TABLE IF NOT EXISTS `identity_office` (
  `office_id` bigint(20) NOT NULL AUTO_INCREMENT,
  `ref` varchar(96) NOT NULL,
  `citizenid` varchar(11) NOT NULL,
  `branch` varchar(24) NOT NULL,
  `agency` varchar(32) NOT NULL,
  `rank_name` varchar(48) NOT NULL,
  `jurisdiction` varchar(24) NOT NULL,
  `status` varchar(16) NOT NULL,
  `issued_by` varchar(64) NOT NULL,
  `issued_at` datetime NOT NULL,
  `expires_at` datetime DEFAULT NULL,
  `removed_reason` varchar(255) DEFAULT NULL,
  `evidence_ref` varchar(128) DEFAULT NULL,
  `active_branch` varchar(24) GENERATED ALWAYS AS (IF(`status` = 'active', `branch`, NULL)) STORED,
  PRIMARY KEY (`office_id`),
  UNIQUE KEY `uq_office_ref` (`ref`),
  UNIQUE KEY `uq_office_active_branch` (`citizenid`, `active_branch`),
  KEY `idx_office_citizen` (`citizenid`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS `identity_qualification` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `ref` varchar(128) NOT NULL,
  `citizenid` varchar(11) NOT NULL,
  `qual_id` varchar(48) NOT NULL,
  `kind` varchar(8) NOT NULL,
  `level` varchar(24) DEFAULT NULL,
  `status` varchar(16) NOT NULL,
  `issuer` varchar(64) NOT NULL,
  `issued_at` datetime NOT NULL,
  `expires_at` datetime DEFAULT NULL,
  `evidence_ref` varchar(128) DEFAULT NULL,
  `grandfathered` tinyint(1) NOT NULL DEFAULT 0,
  `created_at` datetime NOT NULL DEFAULT current_timestamp(),
  `updated_at` datetime NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  PRIMARY KEY (`id`),
  UNIQUE KEY `uq_qual_ref` (`ref`),
  UNIQUE KEY `uq_qual_citizen` (`citizenid`, `qual_id`),
  KEY `idx_qual_status` (`status`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS `authority_audit` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `ref` varchar(128) NOT NULL,
  `actor_citizenid` varchar(11) DEFAULT NULL,
  `actor_office_id` bigint(20) DEFAULT NULL,
  `verb` varchar(64) NOT NULL,
  `target_type` varchar(32) DEFAULT NULL,
  `target_id` varchar(64) DEFAULT NULL,
  `decision` varchar(16) NOT NULL,
  `reason` varchar(64) DEFAULT NULL,
  `context_json` json DEFAULT NULL,
  `created_at` datetime NOT NULL DEFAULT current_timestamp(),
  PRIMARY KEY (`id`),
  UNIQUE KEY `uq_audit_ref` (`ref`),
  KEY `idx_audit_verb_time` (`verb`, `created_at`),
  KEY `idx_audit_actor` (`actor_citizenid`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
