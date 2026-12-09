-- config/exam.lua — S9a（#653）飞行员首次发照考试的规则常量
--
-- 只放常量，不读 DB、不注册事件。判定纯函数在 server/exam.lua 的上半部分。
--
-- 开关 `pilot_exam_required` 默认 0：
--   0 = 完全保持现状（市政厅直接卖、Grant 不要求 exam 证据）；
--   1 = 首次 `air.fixed`（unclaimed → active）必须带 `exam:` 证据，
--       管理/发证机关（issuer 以 admin 开头）旁路并写审计。
-- 只拦首次发照；held 补卡、suspended/revoked/expired 的 reinstate 不受影响。
--
-- 路线：LSIA 起飞 → 3 个空中检查点 → Sandy Shores 跑道降落。
-- 坐标沿用既有 `quest_pilot_exam` 的 1/3/5 环与降落点（LSIA→Sandy 方向）；
-- `docs/plan/jobs-content/06-coord-audit.md` 把该模板归为「飞行类（高度不判）」，
-- 硬错误 0，因此坐标可直接作为 v1 基准。S9b 接客户端时只需读这里，不另存一份。
--
-- 默认值按设计稿「宽松、lag 友好，但 teleport 硬拒」取：采样间隔 1 秒时，
-- 100 m 半径至少能覆盖一次采样；120 m/s 的速度上限约 432 km/h，正常教练机
-- 巡航远低于它，但瞬移一定超。

Config = Config or {}

Config.Exam = {
    required_convar = 'pilot_exam_required',
    qual_id = 'air.fixed',

    -- 检查点判定
    checkpoint_radius = 100.0,             -- 水平半径（米）
    checkpoint_vertical_tolerance = 40.0,  -- 垂直容差（米）
    min_leg_seconds = 10,                  -- 相邻检查点/起飞后的最小间隔

    -- 会话时间窗与反作弊
    total_time_seconds = 900,              -- 总时间窗（15 分钟）
    max_speed = 120.0,                     -- m/s；相邻采样超过它判 teleport

    -- 降落判定（Sandy Shores 跑道）
    landing_radius = 150.0,
    landing_vertical_tolerance = 30.0,
    landing_speed = 40.0,                  -- m/s（约 144 km/h），高于大多数正常着陆
    landing_hold_seconds = 3,              -- 低速保持时间，之后判通过

    -- LSIA → Sandy 方向：旧 quest 的 1/3/5 环；landing 是旧 step_landing。
    checkpoints = {
        { x = -800.0, y = 1000.0, z = 150.0 },
        { x = 400.0, y = 2000.0, z = 150.0 },
        { x = 1600.0, y = 3000.0, z = 120.0 },
    },
    landing = { x = 1750.0, y = 3250.0, z = 41.0 },
}
