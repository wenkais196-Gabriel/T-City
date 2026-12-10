-- v4.12_identity_qualification.sql — S4b（#542）资质过期扫描索引。
--
-- 本迁移只加索引，无数据变更：
--   * 每日 reconcile 的过期扫描是
--       WHERE status IN ('active','suspended') AND expires_at IS NOT NULL
--         AND expires_at <= NOW()
--     没有 (status, expires_at) 索引时会对 identity_qualification 全表扫。
--   * 授权读取仍然按 (citizenid, qual_id) 唯一键，不受本索引影响。
--
-- 幂等：CREATE INDEX IF NOT EXISTS 由 MariaDB 10.1+ 支持；同一文件可连跑两次，
-- 第二次是 no-op。不要改成 ALTER TABLE ADD INDEX —— 那在重复执行时会报 1061。
--
-- 回滚：DROP INDEX `idx_qual_status_expires` ON `identity_qualification`;（只在确认不再需要时）

CREATE INDEX IF NOT EXISTS `idx_qual_status_expires`
    ON `identity_qualification` (`status`, `expires_at`);
