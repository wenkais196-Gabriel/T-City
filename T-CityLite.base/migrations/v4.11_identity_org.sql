-- v4.11_identity_org.sql — S3（#541）组织实体与多归属。
--
-- 设计：docs/server-design/14-identity-authority.md §7 / §8.1；
-- 施工：docs/plan/identity-authority/02-build-plan.md 的 S3 节。
--
-- 本迁移只建表，不写业务行：
--   * identity_org          —— 组织实体。job_name / gang_name 是 job/gang → org 的
--     唯一映射（D12），由 core-identity 启动时从 config/orgs.lua 幂等 upsert。
--   * identity_org_member   —— 成员关系。一个玩家可以同时属于多个 org；
--     主职（is_primary=1）与兼职（is_primary=0）都存在这里。
--
-- 主职唯一由 DB 兜底（D14）：active_primary 是 STORED 生成列，
-- status='active' 且 is_primary=1 时等于 1，否则 NULL；MariaDB 允许唯一键里
-- 出现多个 NULL，于是 `UNIQUE(citizenid, active_primary)` 保证
-- 「同一玩家最多一个 active 主职」，不靠 Lua 先读后写。
-- `UNIQUE(org_id, citizenid)` 保证同一组织一条成员行（left 也复用该行，
-- 重新入职时换新 ref，见 server/org.lua 的 PlanMemberTransition）。
--
-- 幂等：只有 CREATE TABLE IF NOT EXISTS，没有 DROP、没有 ALTER 现有表；
-- 同一文件可以连跑两次。

CREATE TABLE IF NOT EXISTS `identity_org` (
  `org_id` varchar(32) NOT NULL,
  `label` varchar(96) NOT NULL,
  `type` varchar(16) NOT NULL,
  `job_name` varchar(32) DEFAULT NULL,
  `gang_name` varchar(32) DEFAULT NULL,
  `parent_org_id` varchar(32) DEFAULT NULL,
  `status` varchar(16) NOT NULL DEFAULT 'active',
  `created_at` datetime NOT NULL DEFAULT current_timestamp(),
  `updated_at` datetime NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  PRIMARY KEY (`org_id`),
  UNIQUE KEY `uq_org_job` (`job_name`),
  UNIQUE KEY `uq_org_gang` (`gang_name`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS `identity_org_member` (
  `id` bigint(20) NOT NULL AUTO_INCREMENT,
  `ref` varchar(128) NOT NULL,
  `org_id` varchar(32) NOT NULL,
  `citizenid` varchar(11) NOT NULL,
  `post` varchar(48) NOT NULL,
  `rank_name` varchar(48) DEFAULT NULL,
  `status` varchar(16) NOT NULL,
  `joined_at` datetime NOT NULL,
  `left_at` datetime DEFAULT NULL,
  `is_primary` tinyint(1) NOT NULL DEFAULT 0,
  `active_primary` tinyint(1) GENERATED ALWAYS AS (IF(`status` = 'active' AND `is_primary` = 1, 1, NULL)) STORED,
  `created_at` datetime NOT NULL DEFAULT current_timestamp(),
  `updated_at` datetime NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  PRIMARY KEY (`id`),
  UNIQUE KEY `uq_member_ref` (`ref`),
  UNIQUE KEY `uq_member_org` (`org_id`, `citizenid`),
  UNIQUE KEY `uq_member_primary` (`citizenid`, `active_primary`),
  KEY `idx_member_citizen` (`citizenid`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
