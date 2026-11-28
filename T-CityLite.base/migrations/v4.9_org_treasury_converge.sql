-- v4.9_org_treasury_converge.sql — S5 组织金库两套存储收敛（#436）。
--
-- 归属（唯一事实源；文档见 docs/server-design/13-org-money-ownership.md）：
--   * 产业组织 = Config.Industry.OrgWhitelist 的 id（mining_co / cartel）
--     → 余额唯一源 org_treasury；
--   * 服务机构（police / ambulance / mechanic / bennys / realestate …）
--     → 余额源 bank_accounts.account_type='job'；
--   * 市政 → bank_accounts.account_type='city'（S3 的 city_treasury）；
--   * 一个经济实体不得两处都有余额。
--
-- 本迁移只处理**历史重叠**：把产业组织对应的旧 bank_accounts 账户余额并入
-- org_treasury，再把旧账户清零。映射写死在下面（与 OrgWhitelist 一致）：
--
--   bank account_name | account_type | org_treasury.org_id
--   miner             | job          | mining_co
--   cartel            | gang         | cartel
--
-- 守恒：整段收敛在一个事务里；任何一步失败都回滚，不会出现「旧账户已清零、
-- 金库没加」的中间态。守恒口径是
--   SUM(bank_accounts job/gang 余额) + SUM(org_treasury.balance)
-- 迁移前后必须相等（测试 tests/unit/layer3_business/test_org_treasury_converge.py）。
--
-- 幂等：
--   1) tmp_org_converge 只收「org_ledger 里还没有同 ref」的账户；
--   2) ref = converge:<org_id>:<account_name>:v4.9，同时受
--      org_ledger.uniq_org_ref 与 economy_ledger.uniq_ref 保护；
--   3) 第二遍跑时旧账户已为 0 且 ref 已存在 → 临时表为空，全部语句 0 行。
-- 余额为 0 的重叠账户也会写一条 delta=0 的 converge 流水（且只写一次）：
-- 它证明「这个账户被收敛检查过」，而不是让首次上线无声无息。
--
-- 流水：
--   org_ledger     业务流水（reason='converge'，delta / balance_after）
--   economy_ledger S2 对账层（layer='org'，direction='in'，
--                  reason='converge'，source_resource='migration:v4.9'）
--   industry_audit 变更审计（action='treasury.converge'）
--
-- 本迁移不建表、不加列、不删行；bank 账户保留为只读的 0 余额行，因为
-- qb-banking 启动时会对 QBCore.Shared.Jobs 的每个 job 重建 0 余额账户
-- （server.lua 的 CreateJobAccount(job, 0)），删掉不会持久。
--
-- Idempotent: 纯 DML + 临时表；连跑两次第二遍是 no-op。
-- 执行方式：由部署脚本**串行**执行；不要并发跑同一个文件 —— NOT EXISTS 是普通读，
-- 两个并发实例会同时看到「尚未收敛」并各自累加（顺序重跑是安全的）。
--
-- 上游设计：docs/plan/economy/02-build-plan.md §2 S5；施工单元：#436。

-- ── 1. 本次要收敛的账户（映射唯一事实源；测试会解析这几行）──────────────
DROP TEMPORARY TABLE IF EXISTS `tmp_org_converge`;
CREATE TEMPORARY TABLE `tmp_org_converge` (
  `org_id` varchar(64) NOT NULL,
  `account_name` varchar(50) NOT NULL,
  `account_type` varchar(16) NOT NULL,
  `amount` bigint(20) NOT NULL,
  `ref` varchar(96) NOT NULL,
  PRIMARY KEY (`ref`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

INSERT INTO `tmp_org_converge` (`org_id`, `account_name`, `account_type`, `amount`, `ref`)
SELECT `m`.`org_id`, `b`.`account_name`, `b`.`account_type`, `b`.`account_balance`,
       CONCAT('converge:', `m`.`org_id`, ':', `b`.`account_name`, ':v4.9')
FROM (
    SELECT 'miner' AS `account_name`, 'mining_co' AS `org_id`, 'job' AS `account_type`
    UNION ALL
    SELECT 'cartel', 'cartel', 'gang'
) AS `m`
-- bank_accounts 是 utf8mb4_general_ci（qb-banking 建表），org/industry 表是
-- utf8mb4_unicode_ci；直接比较会报 1267。这里显式指定每侧排序规则。
JOIN `bank_accounts` AS `b`
  ON `b`.`account_name` = `m`.`account_name` COLLATE utf8mb4_general_ci
 AND `b`.`account_type` = `m`.`account_type` COLLATE utf8mb4_general_ci
WHERE NOT EXISTS (
    SELECT 1 FROM `org_ledger` AS `l`
    WHERE `l`.`org_id` = `m`.`org_id`
      AND `l`.`ref` = CONCAT('converge:', `m`.`org_id`, ':', `b`.`account_name`, ':v4.9')
                     COLLATE utf8mb4_unicode_ci
);

-- ── 2. 收敛（一个事务；失败即整段回滚）──────────────────────────────────
START TRANSACTION;

-- 2.1 金库账户缺失时先建 0 余额行（只建行，不改已有余额）。
INSERT IGNORE INTO `org_treasury` (`org_id`, `balance`)
SELECT `c`.`org_id`, 0
FROM `tmp_org_converge` AS `c`;

-- 2.2 审计：payload 只有金额 / 旧账户名 / ref，不含 PII。
INSERT INTO `industry_audit` (`org_id`, `actor_cid`, `action`, `payload`)
SELECT `c`.`org_id`, NULL, 'treasury.converge',
       CONCAT('{"amount":', `c`.`amount`, ',"account":"', `c`.`account_name`,
              '","ref":"', `c`.`ref`, '"}')
FROM `tmp_org_converge` AS `c`;

-- 2.3 业务流水：balance_after = 收敛前金库余额 + 本次并入额。
INSERT IGNORE INTO `org_ledger`
    (`org_id`, `delta`, `balance_after`, `reason`, `actor_cid`, `ref`, `cycle_no`)
SELECT `c`.`org_id`, `c`.`amount`, `t`.`balance` + `c`.`amount`,
       'converge', NULL, `c`.`ref`, 0
FROM `tmp_org_converge` AS `c`
JOIN `org_treasury` AS `t` ON `t`.`org_id` = `c`.`org_id`;

-- 2.4 S2 对账层：org_treasury 的每一笔余额变化都必须有 org 层流水。
--     ref 直接复用业务 ref（全局唯一：org_id + account_name + 版本号）。
INSERT IGNORE INTO `economy_ledger`
    (`layer`, `org_id`, `amount`, `direction`, `balance_after`, `reason`,
     `source_resource`, `ref`)
SELECT 'org', `c`.`org_id`, `c`.`amount`, 'in', `t`.`balance` + `c`.`amount`,
       'converge', 'migration:v4.9', `c`.`ref`
FROM `tmp_org_converge` AS `c`
JOIN `org_treasury` AS `t` ON `t`.`org_id` = `c`.`org_id`;

-- 2.5 余额并入金库（累加语义；绝不覆盖已有余额）。
UPDATE `org_treasury` AS `t`
JOIN `tmp_org_converge` AS `c` ON `c`.`org_id` = `t`.`org_id`
SET `t`.`balance` = `t`.`balance` + `c`.`amount`;

-- 2.6 旧账户清零（保留行：qb-banking 会重建 job 账户，删除不持久）。
UPDATE `bank_accounts` AS `b`
JOIN `tmp_org_converge` AS `c`
  ON `c`.`account_name` COLLATE utf8mb4_general_ci = `b`.`account_name`
 AND `c`.`account_type` COLLATE utf8mb4_general_ci = `b`.`account_type`
SET `b`.`account_balance` = 0;

COMMIT;

-- ── 3. 清理临时表（会话结束也会自动消失）────────────────────────────────
DROP TEMPORARY TABLE IF EXISTS `tmp_org_converge`;
