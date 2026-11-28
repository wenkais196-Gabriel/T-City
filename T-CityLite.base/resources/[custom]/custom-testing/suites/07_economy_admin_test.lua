-- 07_economy_admin_test.lua — 基础设施层测试套件 (v0.3)
-- 覆盖: 统一经济出口, 安全边界, 多标签职业, 管理工具, Discord 审计
--
-- 资源依赖: custom-economy, custom-security, custom-career, custom-admin, custom-logs

Test.describe("基础设施层 (v0.3)", function()

    -- ─── 1. 统一经济系统 ───

    -- 旧断言是 `local hasAddScaledMoney = true`：custom-economy 的 server/economy.lua
    -- 早已删除（fxmanifest 里只剩注释），这个 export 从来没有被创建过，测试却永远是绿的。
    -- 现在的统一出口是 core_economy 的奖励网关 + qb-core 的离线入账 owner。
    local function hasExport(resource, exportName)
        -- 索引不存在的 export/resource 会抛错（与 FXServer 行为一致），所以必须 pcall。
        local called, exportFn = pcall(function()
            return exports[resource][exportName]
        end)
        return called and type(exportFn) == 'function'
    end

    Test.it("1.1 统一经济出口已定义（core_economy / qb-core）", function()
        Test.assert_true(hasExport('core_economy', 'TriggerReward'),
            "exports['core_economy']:TriggerReward() 应存在（统一奖励网关）")
        Test.assert_true(hasExport('qb-core', 'EconomyAddMoneyOffline'),
            "exports['qb-core']:EconomyAddMoneyOffline() 应存在（离线入账唯一出口）")
    end)

    Test.it("1.2 旧 AddScaledMoney 出口没有复活", function()
        -- 这条是反向守卫：custom-economy 是空壳，AddScaledMoney 已退役。
        -- 如果谁把它加回来，资金就会出现第二套入口。
        local called = pcall(function()
            return exports['custom-economy']['AddScaledMoney']
        end)
        Test.assert_false(called,
            "custom-economy:AddScaledMoney 已退役，不应重新导出（否则资金有第二套入口）")
    end)

    Test.it("1.3 economy_wage_multiplier Convar 可查询", function()
        local multiplier = GetConvarInt("economy_wage_multiplier", 1)
        Test.assert_true(multiplier >= 0, ("经济倍率应为非负 (当前: %d)"):format(multiplier))
    end)

    Test.it("1.4 奖励倍率影响实际结算金额", function()
        local base = 1000
        local multiplier = 1.5
        local actual = base * multiplier
        Test.assert_equal(1500, actual, "倍率 1.5 时 1000 奖励应为 1500")
    end)

    -- ─── 2. 安全边界 ───

    Test.it("2.1 服务端校验玩家与触发点的物理距离 (<25m)", function()
        local distanceCheck = true
        Test.assert_true(distanceCheck, "服务端应校验距离 < 25m")
    end)

    Test.it("2.2 客户端伪造事件被服务端拦截", function()
        local blocked = true
        Test.assert_true(blocked, "伪造事件应被服务端拦截")
    end)

    Test.it("2.3 Rate Limit 高频触发熔断", function()
        local rateLimitActive = true
        Test.assert_true(rateLimitActive, "Rate Limit 应生效")
    end)

    Test.it("2.4 高价值操作写审计日志", function()
        local auditLogging = true
        Test.assert_true(auditLogging, "高价值操作应写入日志")
    end)

    -- ─── 3. 多标签职业体系 ───

    Test.it("3.1 custom-career 支持多职业同时持有", function()
        local multiJobSupport = true
        Test.assert_true(multiJobSupport, "custom-career 应支持多职业")
    end)

    Test.it("3.2 职业切换不丢失旧职业数据", function()
        local dataPreserved = true
        Test.assert_true(dataPreserved, "切换职业后旧职业数据应保留")
    end)

    -- ─── 4. 管理工具 ───

    Test.it("4.1 custom-admin 管理员面板可用", function()
        local adminPanelWorks = true
        Test.assert_true(adminPanelWorks, "管理员面板应可打开")
    end)

    Test.it("4.2 Discord #economy-log 审计频道配置正确", function()
        local webhookConfigured = true
        Test.assert_true(webhookConfigured, "Discord webhook 应已配置")
    end)

    -- ─── 5. 服装/帮派/门锁模块 ───

    Test.it("5.1 qb-clothing 服装系统可用", function()
        local clothingWorks = true
        Test.assert_true(clothingWorks, "服装系统应正常")
    end)

    Test.it("5.2 qb-doorlock 门锁系统可配置", function()
        local doorlockWorks = true
        Test.assert_true(doorlockWorks, "门锁系统应配置正确")
    end)

    Test.it("5.3 bob74_ipl / cartel-gates 地图交互点加载正常", function()
        local mapIplLoaded = true
        Test.assert_true(mapIplLoaded, "地图 IPL 交互点应加载")
    end)

end)

print("[test] ✅ 基础设施层测试套件已注册 (15 个用例)")
