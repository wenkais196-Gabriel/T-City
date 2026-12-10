-- main.lua — custom-market 动态交易市场引擎
--
-- 模块化·高性能·安全·可拓展 — 四原则设计
--
-- 核心机制:
--   1. 每商品独立 OrderBook: 供给/需求 → 实时动态价格
--   2. "买多就涨，卖多就跌" → 买 = demand↑ → price↑, 卖 = supply↑ → price↓
--   3. 均值回归: 每Tick价格向 basePrice 缓慢回归
--   4. 统一结算: 通过 Bus.EconomyService.AddScaled() 走统一经济出口
--   5. 价格约束: minPrice/maxPrice 硬顶 + MaxDeviation 软顶
--
-- 使用:
--   local price = Bus.MarketService.GetPrice('cocaine')
--   local ok, actualPrice = Bus.MarketService.Buy(source, 'cocaine', 10)
--   local ok, actualPrice = Bus.MarketService.Sell(source, 'cocaine', 5)
--   local stats = Bus.MarketService.GetMarketStats()  -- 全市场快照

local QBCore = exports['qb-core']:GetCoreObject()
MarketService = {}

-- ==============================================================
-- 内存 OrderBook (商品名 → 实时状态)
-- ==============================================================

local orderBooks = {}

-- ==============================================================
-- S6b: 货种供给指数（市场出口）
-- ==============================================================
-- 供给字段优先挂在既有 orderBook 上（supplyIndex / supplyTrend / supplyHazard /
-- supplyInjectedToday / supplyDay / supplyUpdatedAt）；只有非市场商品的 cargo 才落到
-- supplyStates 兜底表。两者都是内存态（custom-market 本来就没有持久化表，不新增表）。
local supplyStates = {}

local function supplyConfig()
    return (Config.Market and Config.Market.Supply) or {}
end

local function supplySetting(key, fallback)
    local value = supplyConfig()[key]
    if value == nil then return fallback end
    return value
end

local function round2(value)
    local number = tonumber(value) or 0
    if number >= 0 then return math.floor(number * 100 + 0.5) / 100 end
    return math.ceil(number * 100 - 0.5) / 100
end

local function todayStamp()
    local ok, value = pcall(os.date, '%Y-%m-%d')
    if ok and type(value) == 'string' and value ~= '' then return value end
    return tostring(math.floor(os.time() / 86400))
end

local function supplyBaseline()
    return tonumber(supplySetting('Baseline', 1.00)) or 1.00
end

--- 读取（或创建）某货种的供给状态。
--- 优先用既有 orderBook（供给字段写进既有 market 结构）；非商品 cargo 才用兜底表。
---@param cargo string
---@param create boolean|nil
---@return table|nil state
local function supplyStateOf(cargo, create)
    local book = orderBooks[cargo]
    if book then
        if create and book.supplyIndex == nil then
            book.supplyIndex = supplyBaseline()
            book.supplyTrend = 0
            book.supplyHazard = 0
            book.supplyInjectedToday = 0
            book.supplyDay = todayStamp()
            book.supplyUpdatedAt = os.time()
        end
        return book
    end

    local state = supplyStates[cargo]
    if not state and create then
        state = {
            supplyIndex = supplyBaseline(),
            supplyTrend = 0,
            supplyHazard = 0,
            supplyInjectedToday = 0,
            supplyDay = todayStamp(),
            supplyUpdatedAt = os.time(),
        }
        supplyStates[cargo] = state
    end
    return state
end

--- 当前 export 调用方（FiveM server native；离线探针可桩）。
local function injectCaller()
    if type(GetInvokingResource) ~= 'function' then return nil end
    local ok, name = pcall(GetInvokingResource)
    if not ok or type(name) ~= 'string' or name == '' then return nil end
    return name
end

local function callerAllowed(caller)
    local allowed = supplySetting('AllowedCallers', {})
    return type(allowed) == 'table' and allowed[caller] == true
end

--- 供给系数 → 价格倍率。供给低于基线抬价、高于基线压价，供给部分封顶 ±5%；
--- 冷链货（hazard = 1）在 supply < 0.95 时再给 +5% 缺货溢价。
---@param cargo string
---@return number factor
local function supplyPriceFactor(cargo)
    local state = supplyStateOf(cargo, false)
    local supply = state and tonumber(state.supplyIndex) or nil
    if not supply then return 1.0 end

    local priceCap = tonumber(supplySetting('PriceCap', 0.05)) or 0.05
    local factor = 1.0 + (1.0 - supply)
    if factor < 1.0 - priceCap then factor = 1.0 - priceCap end
    if factor > 1.0 + priceCap then factor = 1.0 + priceCap end

    local coldHazard = tonumber(supplySetting('ColdChainHazard', 1)) or 1
    local shortage = tonumber(supplySetting('ColdChainShortage', 0.95)) or 0.95
    local premium = tonumber(supplySetting('ColdChainPremium', 0.05)) or 0.05
    if (tonumber(state.supplyHazard) or 0) == coldHazard and supply < shortage then
        factor = factor + premium
        local maxFactor = 1.0 + priceCap + premium
        if factor > maxFactor then factor = maxFactor end
    end
    return factor
end

--- 把供给系数叠到市价上（只在有供给状态时改变价格；默认 1.00 = 原价）。
local function effectivePrice(cargo, basePrice)
    local price = tonumber(basePrice) or 0
    local factor = supplyPriceFactor(cargo)
    if factor == 1.0 then return QBCore.Shared.Round(price) end
    return QBCore.Shared.Round(price * factor)
end

-- 初始化 OrderBook
local function initOrderBook(itemName)
    local cfg = Config.Market.Commodities[itemName]
    if not cfg then return nil end

    if not orderBooks[itemName] then
        orderBooks[itemName] = {
            basePrice       = cfg.basePrice,
            currentPrice    = cfg.basePrice,
            supplyVolume    = cfg.supplyVolume,
            demandVolume    = cfg.demandVolume,
            minPrice        = cfg.minPrice,
            maxPrice        = cfg.maxPrice,
            label           = cfg.label,
            category        = cfg.category,
            -- 统计
            totalBought     = 0,
            totalSold       = 0,
            lastUpdated     = os.time(),
            -- S6b 供给指数（写进既有 orderBook，避免另起一张状态表）
            supplyIndex        = supplyBaseline(),
            supplyTrend        = 0,
            supplyHazard       = 0,
            supplyInjectedToday = 0,
            supplyDay          = nil,
            supplyUpdatedAt    = nil,
        }
    end

    return orderBooks[itemName]
end

-- 启动时初始化所有商品
for itemName, _ in pairs(Config.Market.Commodities) do
    initOrderBook(itemName)
end

-- ==============================================================
-- 价格计算公式
-- ==============================================================

--- 计算当前价格
--- price = basePrice * (1 + elasticity * (demand - supply) / max(supply, 1))
--- 然后 clamp 到 [basePrice*(1-maxDeviation), basePrice*(1+maxDeviation)]
--- 再 clamp 到 [minPrice, maxPrice]
---@param book table OrderBook
---@return number currentPrice
local function calculatePrice(book)
    local e = Config.Market.Elasticity
    local supply = math.max(book.supplyVolume, Config.Market.MinVolume)
    local demand = math.max(book.demandVolume, Config.Market.MinVolume)

    -- 供需比驱动
    local ratio = (demand - supply) / supply
    local rawPrice = book.basePrice * (1 + e * ratio)

    -- 软约束: basePrice 偏离上限
    local maxDev = Config.Market.MaxDeviation
    local softMin = book.basePrice * (1 - maxDev)
    local softMax = book.basePrice * (1 + maxDev)
    local clamped = rawPrice
    if clamped < softMin then clamped = softMin end
    if clamped > softMax then clamped = softMax end

    -- 硬约束: 绝对上下限
    if book.minPrice and clamped < book.minPrice then clamped = book.minPrice end
    if book.maxPrice and clamped > book.maxPrice then clamped = book.maxPrice end

    return QBCore.Shared.Round(clamped)
end

--- 均值回归: 每Tick向basePrice靠拢
local function applyMeanReversion(book)
    local decay = Config.Market.DecayRate
    local targetSupply = Config.Market.Commodities[book.label:lower():gsub(' ', '_')] -- hack fallback
    -- 简化回归: supply和demand向初始值各回一步
    local cfg = nil
    for name, c in pairs(Config.Market.Commodities) do
        if c.label == book.label then cfg = c; break end
    end
    if not cfg then return end

    -- 供需都向初始值回归
    book.supplyVolume = book.supplyVolume + (cfg.supplyVolume - book.supplyVolume) * decay
    book.demandVolume = book.demandVolume + (cfg.demandVolume - book.demandVolume) * decay

    -- 确保不低于最小值
    book.supplyVolume = math.max(book.supplyVolume, Config.Market.MinVolume)
    book.demandVolume = math.max(book.demandVolume, Config.Market.MinVolume)
end

-- ==============================================================
-- 公共 API
-- ==============================================================

--- 获取商品当前价格
---@param itemName string
---@return number|nil price
function MarketService.GetPrice(itemName)
    local book = orderBooks[itemName]
    if not book then
        book = initOrderBook(itemName)
    end
    if not book then return nil end

    -- 检查运行时价格覆盖
    local price = book.currentPrice
    local override = Config.Market.GetRuntimePriceOverride(itemName)
    if override then price = override end

    -- S6b：供给系数回馈（默认 1.00 时不改变价格）。
    return effectivePrice(itemName, price)
end

--- 批量获取多个商品价格
---@param itemNames string[]
---@return table { [itemName] = price }
function MarketService.GetPrices(itemNames)
    local result = {}
    for _, name in ipairs(itemNames) do
        result[name] = MarketService.GetPrice(name)
    end
    return result
end

--- 获取商品完整市场信息
---@param itemName string
---@return table|nil { price, supply, demand, basePrice, label, category }
function MarketService.GetCommodityInfo(itemName)
    local book = orderBooks[itemName]
    if not book then
        book = initOrderBook(itemName)
    end
    if not book then return nil end

    return {
        price = effectivePrice(itemName, book.currentPrice),
        supply = book.supplyVolume,
        demand = book.demandVolume,
        basePrice = book.basePrice,
        label = book.label,
        category = book.category,
        minPrice = book.minPrice,
        maxPrice = book.maxPrice,
        totalBought = book.totalBought,
        totalSold = book.totalSold,
    }
end

--- 读取货种供给系数（S6b 市场出口，只读）。
--- 1.00 = 均衡；< 1 = 缺货（价格上浮）；> 1 = 供给过剩（价格下压）。
---@param cargo string 货种 id（与 quest logistics manifest.cargo 一致）
---@return table { cargo = string, supply = number, trend = number }
function MarketService.GetSupply(cargo)
    local name = type(cargo) == 'string' and cargo or tostring(cargo or '')
    local state = supplyStateOf(name, false)
    local supply = state and tonumber(state.supplyIndex)
    if not supply then
        return { cargo = name, supply = 1.00, trend = 0 }
    end
    return {
        cargo = name,
        supply = round2(supply),
        trend = round2(tonumber(state.supplyTrend) or 0),
    }
end

--- 写入货种供给变化（S6b；只允许任务服务端调用）。
---
--- 参数校验：
---   * cargo 必须是 1–64 字符的字符串；
---   * deltaPercent 单次钳制在 ±5%（超出的部分丢弃并打日志）；
---   * 同一天正向注入累计 ≤ +15%，超过只打日志、不生效（防刷）；
---   * 负向注入不占日上限（用于缺货/价格上浮）。
---@param cargo string
---@param deltaPercent number
---@param opts table|nil { hazard = 0|1 } 任务货单的 hazard 原样带上
---@return boolean ok
---@return number effectiveDelta 实际生效的百分点（日上限拒绝时 0）
---@return string|nil reason 'invalid_cargo' | 'forbidden_caller' | 'invalid_delta' | 'daily_cap'
function MarketService.InjectSupply(cargo, deltaPercent, opts)
    if type(cargo) ~= 'string' or cargo == '' or #cargo > 64 then
        print('[market] ⛔ InjectSupply 拒绝：cargo 非法')
        return false, 0, 'invalid_cargo'
    end

    local caller = injectCaller()
    if not callerAllowed(caller) then
        print(('[market] ⛔ InjectSupply 拒绝：调用方 %s 不在允许清单（只允许任务服务端）')
            :format(tostring(caller)))
        return false, 0, 'forbidden_caller'
    end

    local raw = tonumber(deltaPercent)
    if not raw or raw ~= raw then
        print(('[market] ⛔ InjectSupply 拒绝：deltaPercent 非法（cargo=%s）'):format(cargo))
        return false, 0, 'invalid_delta'
    end

    local maxAbs = tonumber(supplySetting('InjectMaxAbs', 5)) or 5
    local delta = raw
    local clampedTo = nil
    if delta > maxAbs then
        delta, clampedTo = maxAbs, maxAbs
    elseif delta < -maxAbs then
        delta, clampedTo = -maxAbs, -maxAbs
    end
    delta = round2(delta)
    if clampedTo then
        -- 反向用例要求：传入 200 时必须能在日志里看到「钳制」和最终生效值。
        print(('[market] ⚠️ InjectSupply 参数钳制 cargo=%s 请求=%.2f%% → %.2f%%（单次上限 ±%.0f%%）')
            :format(cargo, raw, delta, maxAbs))
    end

    local state = supplyStateOf(cargo, true)

    local today = todayStamp()
    if state.supplyDay ~= today then
        state.supplyDay = today
        state.supplyInjectedToday = 0
    end

    if type(opts) == 'table' and tonumber(opts.hazard) ~= nil then
        state.supplyHazard = math.max(0, math.floor(tonumber(opts.hazard)))
        if state.supplyHazard > 2 then state.supplyHazard = 2 end
    end

    if delta == 0 then
        return true, 0, nil
    end

    local dailyCap = tonumber(supplySetting('DailyCap', 15)) or 15
    if delta > 0 and state.supplyInjectedToday + delta > dailyCap + 1e-9 then
        -- 日上限：只记日志，不写状态（supply 不再上涨）。
        print(('[market] ⛔ InjectSupply 日上限 cargo=%s 今日已注入 +%.2f%% / 上限 +%.0f%%，'
            .. '本次 %+.2f%% 不生效'):format(cargo, state.supplyInjectedToday, dailyCap, delta))
        return false, 0, 'daily_cap'
    end

    local minSupply = tonumber(supplySetting('Min', 0.50)) or 0.50
    local maxSupply = tonumber(supplySetting('Max', 1.50)) or 1.50
    local before = tonumber(state.supplyIndex) or supplyBaseline()
    local after = before + delta / 100
    if after < minSupply then after = minSupply end
    if after > maxSupply then after = maxSupply end

    state.supplyIndex = after
    state.supplyTrend = round2((after - before) * 100)
    state.supplyUpdatedAt = os.time()
    if delta > 0 then
        -- 日上限按「请求注入量」累计（即使供给已顶到上限也算一次注入），防止刷单。
        state.supplyInjectedToday = round2(state.supplyInjectedToday + delta)
    end

    print(('[market] 💉 InjectSupply cargo=%s 请求=%+.2f%% 生效=%+.2f%% 供给=%.2f '
        .. '今日=+%.2f/%.0f 调用方=%s'):format(
        cargo, delta, state.supplyTrend, state.supplyIndex,
        state.supplyInjectedToday, dailyCap, tostring(caller)))

    return true, state.supplyTrend, nil
end

--- 从市场购买商品 (玩家买入 → demand↑ → 价格↑)
---@param source number 买家
---@param itemName string 商品名
---@param quantity number 购买数量
---@return boolean success
---@return number actualPrice 实际单价
---@return string|nil error
function MarketService.Buy(source, itemName, quantity)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return false, 0, 'Player not found' end

    quantity = tonumber(quantity) or 0
    if quantity <= 0 then return false, 0, 'Invalid quantity' end

    local book = orderBooks[itemName]
    if not book then return false, 0, 'Unknown commodity: ' .. tostring(itemName) end

    -- 1. 计算当前价格（S6b：含供给系数回馈）
    local price = effectivePrice(itemName, book.currentPrice)
    local totalCost = price * quantity

    -- 2. 扣款（优先走统一经济出口）
    local bankBalance = Player.PlayerData.money.bank
    if bankBalance < totalCost then
        return false, price, ('余额不足，需要 $%s，当前 $%s'):format(Money(totalCost), Money(bankBalance))
    end

    local deductOk = Player.Functions.RemoveMoney('bank', totalCost, 'MarketBuy:' .. itemName)
    if not deductOk then
        return false, price, '扣款失败'
    end

    -- 3. 给予物品
    if exports['qb-inventory'] and exports['qb-inventory'].AddItem then
        local added = exports['qb-inventory']:AddItem(source, itemName, quantity, nil, nil, 'MarketBuy')
        if not added then
            -- 回滚
            Player.Functions.AddMoney('bank', totalCost, 'MarketBuy rollback')
            return false, price, '物品添加失败，已退款'
        end
    end

    -- 4. 更新 OrderBook: demand↑ → price↑
    book.demandVolume = book.demandVolume + quantity
    book.totalBought = book.totalBought + quantity
    book.currentPrice = calculatePrice(book)
    book.lastUpdated = os.time()

    -- 5. 审计日志
    if quantity * price > 50000 and exports['custom-logs'] then
        exports['custom-logs']:LogEconomy('MarketBuy', ('**%s** (%s) | 购买 %d x %s @ $%s/个 = $%s'):format(
            GetPlayerName(source), Player.PlayerData.citizenid,
            quantity, itemName, Money(price), Money(totalCost)
        ), 65280)
    end

    -- 6. 通知
    TriggerClientEvent('QBCore:Notify', source,
        ('购买了 %d x %s @ $%s/个 (总计 $%s)'):format(quantity, book.label, Money(price), Money(totalCost)),
        'success'
    )

    return true, price, nil
end

--- 向市场出售商品 (玩家卖出 → supply↑ → 价格↓)
---@param source number 卖家
---@param itemName string 商品名
---@param quantity number 出售数量
---@return boolean success
---@return number actualPrice 实际单价
---@return string|nil error
function MarketService.Sell(source, itemName, quantity)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return false, 0, 'Player not found' end

    quantity = tonumber(quantity) or 0
    if quantity <= 0 then return false, 0, 'Invalid quantity' end

    local book = orderBooks[itemName]
    if not book then return false, 0, 'Unknown commodity: ' .. tostring(itemName) end

    -- 1. 检查玩家是否有足够物品
    local hasItem = QBCore.Functions.HasItem(source, itemName, quantity)
    if not hasItem then
        return false, book.currentPrice, ('你没有足够的 %s'):format(book.label)
    end

    -- 2. 计算价格（S6b：供给系数回馈后，卖出价再比市价略低 5%，模拟市场折价）
    local price = QBCore.Shared.Round(effectivePrice(itemName, book.currentPrice) * 0.95)
    local totalRevenue = price * quantity

    -- 3. 移除物品
    if exports['qb-inventory'] and exports['qb-inventory'].RemoveItem then
        exports['qb-inventory']:RemoveItem(source, itemName, quantity, nil, 'MarketSell')
    end

    -- 4. 付款（走统一经济出口）
    -- Bus 是每个资源独立的 Lua state，跨资源拿不到；改用 core-framework 的
    -- service_economy_* export（Bus.RegisterService 会自动导出）。
    local paid = false
    if GetResourceState('core-framework') == 'started' then
        paid = pcall(function()
            exports['core-framework']:service_economy_AddScaled(
                source, 'bank', totalRevenue, 'MarketSell:' .. itemName)
        end)
    end
    if not paid then
        Player.Functions.AddMoney('bank', totalRevenue, 'MarketSell:' .. itemName)
    end

    -- 5. 更新 OrderBook: supply↑ → price↓
    book.supplyVolume = book.supplyVolume + quantity
    book.totalSold = book.totalSold + quantity
    book.currentPrice = calculatePrice(book)
    book.lastUpdated = os.time()

    -- 6. 审计日志
    if quantity * price > 50000 and exports['custom-logs'] then
        exports['custom-logs']:LogEconomy('MarketSell', ('**%s** (%s) | 出售 %d x %s @ $%s/个 = $%s'):format(
            GetPlayerName(source), Player.PlayerData.citizenid,
            quantity, itemName, Money(price), Money(totalRevenue)
        ), 16744576)
    end

    -- 7. 通知
    TriggerClientEvent('QBCore:Notify', source,
        ('出售了 %d x %s @ $%s/个 (总计 $%s)'):format(quantity, book.label, Money(price), Money(totalRevenue)),
        'success'
    )

    return true, price, nil
end

--- 获取全市场快照
---@return table[] 所有商品的市场数据
function MarketService.GetMarketStats()
    local stats = {}
    for itemName, book in pairs(orderBooks) do
        table.insert(stats, {
            name = itemName,
            label = book.label,
            category = book.category,
            price = book.currentPrice,
            basePrice = book.basePrice,
            supply = book.supplyVolume,
            demand = book.demandVolume,
            change = QBCore.Shared.Round((book.currentPrice - book.basePrice) / book.basePrice * 100),
            totalBought = book.totalBought,
            totalSold = book.totalSold,
        })
    end
    return stats
end

--- 获取某分类的所有商品
---@param category string
---@return table[]
function MarketService.GetCategory(category)
    local items = {}
    for itemName, book in pairs(orderBooks) do
        if book.category == category then
            table.insert(items, {
                name = itemName,
                label = book.label,
                price = book.currentPrice,
                basePrice = book.basePrice,
                change = QBCore.Shared.Round((book.currentPrice - book.basePrice) / book.basePrice * 100),
            })
        end
    end
    return items
end

-- ==============================================================
-- 定时均值回归 Tick
-- ==============================================================

CreateThread(function()
    print(('[market] ⏰ 价格Tick已启动: 每 %ds 回归均衡'):format(Config.Market.TickInterval))

    while true do
        Wait(Config.Market.TickInterval * 1000)

        local updatedCount = 0
        for itemName, book in pairs(orderBooks) do
            local oldPrice = book.currentPrice
            applyMeanReversion(book)
            book.currentPrice = calculatePrice(book)
            if book.currentPrice ~= oldPrice then
                updatedCount = updatedCount + 1
            end
        end

        if updatedCount > 0 then
            print(('[market] 📊 均值回归: %d 种商品价格更新'):format(updatedCount))
        end
    end
end)

-- ==============================================================
-- 每小时统计报告
-- ==============================================================

CreateThread(function()
    while true do
        Wait(3600 * 1000)  -- 每小时

        local totalVolume = 0
        for _, book in pairs(orderBooks) do
            totalVolume = totalVolume + book.totalBought + book.totalSold
        end

        if totalVolume > 0 then
            print(('[market] 📈 小时报告: 总交易量 %d 单位'):format(totalVolume))
        end
    end
end)

-- ==============================================================
-- 注册到 Bus
-- ==============================================================

if Bus and Bus.RegisterService then
    Bus.RegisterService('market', {
        GetPrice        = MarketService.GetPrice,
        GetPrices       = MarketService.GetPrices,
        GetCommodityInfo = MarketService.GetCommodityInfo,
        GetSupply       = MarketService.GetSupply,
        InjectSupply    = MarketService.InjectSupply,
        Buy             = MarketService.Buy,
        Sell            = MarketService.Sell,
        GetMarketStats  = MarketService.GetMarketStats,
        GetCategory     = MarketService.GetCategory,
    })
end

-- ==============================================================
-- 管理命令
-- ==============================================================

QBCore.Commands.Add('market', '查看交易市场价格 (可选参数: 分类名)', {}, false, function(source, args)
    local category = args[1]
    local items

    if category then
        items = MarketService.GetCategory(category)
        if #items == 0 then
            TriggerClientEvent('QBCore:Notify', source, ('没有找到分类: %s'):format(category), 'error')
            return
        end
    else
        items = MarketService.GetMarketStats()
    end

    TriggerClientEvent('chat:addMessage', source, {
        color = { 255, 215, 0 },
        args = { '市场行情', category and ('分类: ' .. category) or '全部商品' }
    })

    for _, item in ipairs(items) do
        local arrow = item.change >= 0 and '📈' or '📉'
        local color = item.change >= 0 and { 255, 100, 100 } or { 100, 255, 100 }
        TriggerClientEvent('chat:addMessage', source, {
            color = color,
            args = { '  ', ('%s %s | $%s (%s%d%%) | 供需 %d/%d'):format(
                arrow, item.label, Money(item.price),
                item.change >= 0 and '+' or '', item.change,
                item.supply or 0, item.demand or 0
            ) }
        })
    end
end, 'user')

QBCore.Commands.Add('marketsetprice', '手动设置商品价格 (管理员)', {{name='item', help='商品名'}, {name='price', help='新价格'}}, true, function(source, args)
    local itemName = args[1]
    local newPrice = tonumber(args[2])

    if not itemName or not newPrice then
        TriggerClientEvent('QBCore:Notify', source, _L(src, 'market_setprice_usage'), 'error')
        return
    end

    local book = orderBooks[itemName]
    if not book then
        TriggerClientEvent('QBCore:Notify', source, _L(src, 'market_unknown_item', itemName), 'error')
        return
    end

    book.currentPrice = newPrice
    TriggerClientEvent('QBCore:Notify', source, ('%s 价格已设为 $%s'):format(book.label, Money(newPrice)), 'success')
end, 'admin')

print('[custom-market] 📊 动态交易市场已注册到 Bus')
print('[custom-market]   Exports: GetPrice, Buy, Sell, GetMarketStats, GetCategory, GetSupply, InjectSupply')
print('[custom-market]   命令: /market (查看行情), /marketsetprice (管理员定价)')
