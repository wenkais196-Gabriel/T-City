-- config.lua — custom-flight-school
--
-- 只放航校自己的坐标/载具/费用。检查点、降落点、半径、时间窗全部来自
-- core-identity/config/exam.lua 的 Config.Exam（fxmanifest 先加载它），
-- 这里不复制第二份规则，改考试规则只改 core-identity。

Config = Config or {}

Config.FlightSchool = {
    -- LSIA 3 号机库航校办公室（沿用旧 quest 的报名点）。
    coords = { x = -1150.0, y = -2650.0, z = 13.0 },
    radius = 10.0,

    -- 教练机停机位；每场考试单独路由桶，其他人看不到。
    spawn = { x = -1130.0, y = -2680.0, z = 13.5, heading = 330.0 },
    model = 'mammatus',
    bucket_base = 10000,

    -- 服务端 SetPedIntoVehicle 在某些 build 上不可用/延迟：给玩家 30 秒自己上机，
    -- 这期间不算 vehicle_lost；一旦上机，离开驾驶位才失败。
    boarding_grace_seconds = 30,

    -- 报名费（cash）。ExamStart 失败、载具生成失败都会原路退回。
    fee = 1000,

    -- 只放 HUD 文案；数字/判定不进客户端。
    hud = {
        title = 'Pilot Flight Exam',
        checkpoint = 'Checkpoint',
        landing = 'Land at Sandy Shores',
        hint = 'Stay in the training aircraft',
        cancel = '/flighttest cancel to abort',
    },
}
