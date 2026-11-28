-- 注意：账户资金回调的权限与原子性不在本文件配置——
-- 服务端判定见 server.lua 的 CanUseAccount / transferAtomic（job·gang 必须 Boss，
-- shared 必须 owner 或 users 成员）；这里的 maxAccounts / dailyLimit 只是业务参数，
-- 不是权限边界（NUI 隐藏按钮不等于授权）。
Config = {
    useTarget = GetConvar('UseTarget', 'false') == 'true',
    atmModels = { 'prop_atm_01', 'prop_atm_02', 'prop_atm_03', 'prop_fleeca_atm' },
    useDailyLimit = true,
    dailyLimit = 5000,
    -- S4 / #435：手机与柜台共用同一套规则。读者是 qb-core 的
    -- server/services/bank_rules_service.lua（qb-banking 启动时调用
    -- BankRulesConfigure 推送）；这里仍是业务参数的唯一来源。
    maxPerTransfer = 100000, -- 单笔上限
    cooldownSeconds = 2,     -- 同一玩家同一类操作的最小间隔
    maxPerDay = 0,           -- 每日笔数上限；0 = 不限（dailyLimit 金额上限仍生效）
    maxAccounts = 2,
    blipInfo = {
        name = 'Bank',
        sprite = 108,
        color = 2,
        scale = 0.55
    },
    locations = {
        vector3(149.05, -1041.3, 29.37),
        vector3(313.32, -280.03, 54.17),
        vector3(-351.94, -50.72, 49.04),
        vector3(-1212.68, -331.83, 37.78),
        vector3(-2961.67, 482.31, 15.7),
        vector3(1175.64, 2707.71, 38.09),
        vector3(247.65, 223.87, 106.29),
        vector3(-111.98, 6470.56, 31.63)
    }
}
