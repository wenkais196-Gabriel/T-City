-- v4.13_identity_skill_usage.sql — S5（#543）平民技能每日产出配额。
--
-- 设计：docs/plan/identity-authority/02-build-plan.md 的 S5 节（Q2=A / Q5=A）。
--
-- 记账口径：
--   * 一行 = 一个角色 + 一项技能 + 一天（DB 的 CURDATE()）；`units` 是当天
--     已产出的单位数。跨重启不清零，配额从本表派生而不是内存计数器。
--   * 主键 (citizenid, skill_id, day) 是原子 UPSERT 的并发锚点：
--     `INSERT ... ON DUPLICATE KEY UPDATE units = IF(...)` 在同一行上串行化，
--     不需要先 SELECT 再 UPDATE。
--   * 只增不删；清理旧日期行属于独立的数据保留任务，不在本迁移里做。
--
-- 幂等：只有 CREATE TABLE IF NOT EXISTS，没有 DROP、没有 ALTER 现有表；
-- 同一文件可以连跑两次。

CREATE TABLE IF NOT EXISTS `identity_skill_usage` (
  `citizenid` varchar(11) NOT NULL,
  `skill_id` varchar(48) NOT NULL,
  `day` date NOT NULL,
  `units` int unsigned NOT NULL DEFAULT 0,
  `created_at` datetime NOT NULL DEFAULT current_timestamp(),
  `updated_at` datetime NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  PRIMARY KEY (`citizenid`, `skill_id`, `day`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
