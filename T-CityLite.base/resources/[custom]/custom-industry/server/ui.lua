-- server/ui.lua — S5 产业 UI：服务端只读快照 + 玩家侧写入口。
--
-- 本文件是 Boss 菜单与手机 App 共用的**唯一**读模型：
--   * Snapshot 的所有数字都来自 SQL / Treasury.Get / Config；前端不做二次计算。
--   * EstimateSale 只读，收益复用 IndustrySales.QuoteRevenue（与 SettleSale 同一套系数）。
--   * Sell / HireWorkstation 是玩家侧写入口：先复验成员身份 + Boss，再委托既有模块。
--
-- 客户端传来的数据一律不可信：
--   * orgId 必须能通过 IndustryAccess.OrgMembership（等价于「就是自己的组织」）；
--   * qty 会被夹到 [1, maxQty]；负数/小数/非数字直接 bad_qty，不写库；
--   * 价格 / 倍率 / 收益 / 配额字段收到就忽略并记录，不参与任何计算。
--
-- 本文件没有 net event；对客户端只暴露 QBCore callback（Register 时注册）。
-- 跨资源入口是 exports：CanAccessIndustry / GetIndustrySnapshot /
-- EstimateIndustrySale / SellIndustryStock / HireIndustryWorkstation
-- （第三参 kind='stock' 时升级库存上限，不另开导出）/
-- WithdrawIndustryFunds（与 /orgfundwithdraw 共用 Treasury.WithdrawForPlayer）/
-- BuildIndustryFacility（与 /orgbuild 共用 Facility.Build）。

IndustryUi = {}

local BOSS_GRADE_FALLBACK = 4

-- 与 commands.lua 相同的惰性解析：FiveM 不跨资源共享 Lua 全局，qb-core 的导出
-- 只能在第一次使用时取一次并缓存（见 [custom]/AGENTS.md 的已知坑）。
local QBCore
local coreLastError = nil

local function core()
    if QBCore then return QBCore end
    local ok, value = pcall(function() return exports['qb-core']:GetCoreObject() end)
    if ok and type(value) == 'table' then
        QBCore = value
        return value
    end
    coreLastError = ok and ('not a table: ' .. type(value)) or tostring(value)
    return nil
end

local function resolvePlayer(value)
    if type(value) == 'table' and type(value.PlayerData) == 'table' then return value end
    if type(value) ~= 'number' then return nil end
    local qb = core()
    if not qb or type(qb.Functions) ~= 'table' then return nil end
    local player = qb.Functions.GetPlayer(value)
    if player and type(player.PlayerData) == 'table' then return player end
    return nil
end

local function enabled()
    return Config.Industry.Enabled == true
end

local function toInt(value)
    local number = tonumber(value)
    if not number or number ~= number or number ~= math.floor(number) then return nil end
    return number
end

local function bossGrade()
    return tonumber(Config.Industry.BossGrade) or BOSS_GRADE_FALLBACK
end

--- 未建厂时快照展示的建设方案：配置里按键排序后的第一个设施类型。
--- 当前只有 mine；排序让快照可复现，不依赖 pairs 的遍历顺序。
---@return string|nil
local function defaultFacilityType()
    local types = {}
    for facilityType in pairs(Config.Industry.Facilities or {}) do
        types[#types + 1] = facilityType
    end
    table.sort(types)
    return types[1]
end

--- 玩家所属组织。按键排序后逐个判定，保证同一玩家只拿到一个稳定结果。
---@param Player table QBCore 玩家对象
---@return string|nil orgId
function IndustryUi.PlayerOrgId(Player)
    if type(Player) ~= 'table' or type(Player.PlayerData) ~= 'table' then return nil end
    local orgIds = {}
    for orgId in pairs(Config.Industry.OrgWhitelist or {}) do
        orgIds[#orgIds + 1] = orgId
    end
    table.sort(orgIds)
    for _, orgId in ipairs(orgIds) do
        if IndustryAccess.OrgMembership(Player, orgId) then return orgId end
    end
    return nil
end

--- 解析并复验目标组织：nil 表示取调用者自己的组织；显式 orgId 必须是调用者的组织。
---@return string|nil orgId, string|nil errcode
local function resolveOrgId(Player, orgId)
    if orgId == nil then
        local own = IndustryUi.PlayerOrgId(Player)
        if not own then return nil, 'not_member' end
        return own, nil
    end
    if not IndustryOrgId.IsValid(orgId) then return nil, 'bad_org' end
    if not IndustryAccess.OrgMembership(Player, orgId) then return nil, 'not_member' end
    return orgId, nil
end

--- 组织展示名与职级名取自玩家自己的 job/gang（与 OrgWhitelist 的 kind 对齐）。
local function orgIdentity(Player, orgId)
    local def = Config.Industry.OrgWhitelist[orgId]
    local data = Player.PlayerData
    local identity
    if def and def.kind == 'gang' then
        identity = data.gang
    else
        identity = data.job
    end
    if type(identity) ~= 'table' or identity.name ~= (def and def.name) then
        identity = nil
    end

    local label = identity and identity.label or orgId
    local grade = identity and identity.grade
    local gradeName = type(grade) == 'table' and grade.name or ''
    return tostring(label), tostring(gradeName)
end

local function limitingReason(info)
    if info.stock <= 0 then return 'stock' end
    if info.org.remaining <= 0 then return 'org_cap' end
    if info.demand.remaining <= 0 then return 'demand' end
    -- maxQty > 0：再按「哪个上限最小」说明是库存还是某层配额；
    -- 只剩配置 MaxQty 兜底时给 none。
    if info.maxQty == info.stock then return 'stock' end
    if info.maxQty == info.org.remaining then return 'org_cap' end
    if info.maxQty == info.demand.remaining then return 'demand' end
    return 'none'
end

local function saleBlocked(info)
    if info.stock <= 0 then return 'stock' end
    if info.org.remaining <= 0 then return 'org_cap' end
    if info.demand.remaining <= 0 then return 'demand' end
    if info.maxQty <= 0 then return 'none' end
    return nil
end

--- 手机 App 可见性：只要求成员身份（与 IndustryAccess 同一套 job/gang 判定）。
---@param value number|table source 或 QBCore 玩家对象
---@return boolean
function IndustryUi.CanAccess(value)
    if not enabled() then return false end
    local Player = resolvePlayer(value)
    if not Player then return false end
    return IndustryUi.PlayerOrgId(Player) ~= nil
end

--- 只读快照。未建厂时 facility 只带 built=false / buildCost / buildBlocked，
--- demand / sellable 省略；建设价格与禁用原因仍由服务端算。
---@param value number|table source 或 QBCore 玩家对象
---@param orgId string|nil 必须等于调用者自己的组织；nil 表示自动解析
---@return table|nil snapshot, string|nil errcode
function IndustryUi.Snapshot(value, orgId)
    if not enabled() then return nil, 'disabled' end

    local Player = resolvePlayer(value)
    if not Player then return nil, 'not_player' end

    local resolved, orgErr = resolveOrgId(Player, orgId)
    if not resolved then return nil, orgErr end

    local member, level = IndustryAccess.OrgMembership(Player, resolved)
    if not member then return nil, 'not_member' end

    local orgLabel, gradeName = orgIdentity(Player, resolved)

    -- 阶段只用于展示与「购置是否开放」；价格/配额倍率由 sale.lua 在服务端算。
    local cycleState, cycleErr = IndustryCycle.Current()
    if not cycleState then return nil, cycleErr or 'db_error' end

    local balance, balanceErr = Treasury.GetBalance(resolved)
    local hasAccount = true
    if balance == nil then
        if balanceErr == 'no_account' then
            balance = 0
            hasAccount = false
        else
            return nil, balanceErr or 'db_error'
        end
    end

    -- S8 永久加成：未建厂也要能看见等级与加成（读路径，不落库）。
    local prestige, prestigeErr = IndustryCycle.PrestigeForOrg(resolved)
    if not prestige then return nil, prestigeErr or 'db_error' end

    local snapshot = {
        orgId = resolved,
        orgLabel = orgLabel,
        gradeName = gradeName,
        isBoss = level >= bossGrade(),
        balance = balance,
        producedUnits = 0,
        prestige = prestige,
        phase = {
            key = cycleState.phase,
            label = cycleState.label,
            cycleNo = cycleState.cycle_no,
            endsAt = cycleState.ends_epoch,
            productionMultiplier = cycleState.production,
            priceMultiplier = cycleState.price,
            quotaMultiplier = cycleState.quota,
            purchasable = cycleState.purchasable == true,
        },
    }

    -- P1 两时钟（#409 / #428）：把内层季节与外层季度投影进只读快照。
    -- 全部来自 IndustryCycle.Current + SeasonMultipliers，前端只渲染，不自行判季/算倍率。
    -- 单时钟（legacy / 静态种子行）没有 season 时间戳：整个字段省略，不伪造。
    if cycleState.two_clock then
        local multipliers, multiplierErr = IndustryCycle.SeasonMultipliers(cycleState.season_name)
        if not multipliers then return nil, multiplierErr or 'bad_season' end
        snapshot.season = {
            key = cycleState.season_name,
            label = multipliers.label,
            no = cycleState.season_no,
            weekIndex = IndustryCycle.WeekOfQuarter(cycleState.cycle_no),
            startedAt = cycleState.season_started_epoch,
            endsAt = cycleState.season_ends_epoch,
            production = multipliers.prod,
            price = multipliers.price,
            quota = multipliers.quota,
            purchasable = multipliers.purchasable == true,
        }
        snapshot.quarter = {
            no = cycleState.quarter_no,
            endsAt = cycleState.quarter_ends_epoch,
            weeksPerQuarter = IndustryCycle.WeeksPerQuarter(),
        }
    end

    -- P5 提现（#418）：只读展示字段，不参与任何判定。额度与税率来自 Config；
    -- 「本周已提」与 Treasury.WithdrawForPlayer 的额度判断同一口径（org_ledger 派生）。
    local weeklyQuota, taxRate, treasuryErr = Treasury.WithdrawalConfig()
    if not weeklyQuota then return nil, treasuryErr or 'config_error' end
    local withdrawnThisWeek, withdrawnErr = Treasury.GetWithdrawnThisWeek(resolved, Treasury.Now())
    if not withdrawnThisWeek then return nil, withdrawnErr or 'db_error' end
    snapshot.treasury = {
        -- #430：金库账户是否存在。EnsureAccount 只在存款路径被调，所以新组织第一次进来是 false；
        -- 快照只如实报告，不在读路径里建户（GET 不该写库）。
        hasAccount = hasAccount,
        weeklyQuota = weeklyQuota,
        withdrawnThisWeek = withdrawnThisWeek,
        taxRate = taxRate,
    }

    -- #430：最近 10 条金库流水（只读）。只给 Boss 看——成员能看余额已经够用，
    -- 少一次查询也少一份不该扩散的经营数据。字段名固定，前端不做二次加工。
    if snapshot.isBoss then
        local rows, ledgerErr = Treasury.GetLedger(resolved, 10)
        if not rows then return nil, ledgerErr or 'db_error' end
        local ledger = {}
        for _, entry in ipairs(rows) do
            ledger[#ledger + 1] = {
                delta = math.floor(tonumber(entry.delta) or 0),
                balanceAfter = math.floor(tonumber(entry.balance_after) or 0),
                reason = tostring(entry.reason or ''),
                at = tostring(entry.created_at or ''),
            }
        end
        snapshot.treasury.ledger = ledger
    end

    local row, facilityErr = Facility.Get(resolved)
    if not row then
        if facilityErr ~= 'not_built' then return nil, facilityErr or 'db_error' end

        -- #427：未建厂时给手机端建设卡片所需的服务端事实。价格来自配置；
        -- 禁用原因与 Facility.Build 的判定同源（Boss / 可购置 / 金库余额），
        -- 前端只渲染，不复制规则。
        local buildType = defaultFacilityType()
        local buildConfig = buildType and Config.Industry.Facilities[buildType]
        if type(buildConfig) ~= 'table' then return nil, 'bad_type' end
        local buildCost = math.floor(tonumber(buildConfig.baseCost) or 0)
        local buildBlocked
        if level < bossGrade() then
            buildBlocked = 'not_boss'
        elseif cycleState.purchasable ~= true then
            buildBlocked = 'purchases_closed'
        elseif balance < buildCost then
            buildBlocked = 'funds'
        end
        snapshot.facility = {
            built = false,
            buildCost = buildCost,
            buildBlocked = buildBlocked,
        }
        return snapshot, nil
    end

    local facilityType = tostring(row.facility_type or '')
    local facilityConfig = Config.Industry.Facilities[facilityType]
    if type(facilityConfig) ~= 'table' then return nil, 'bad_type' end

    local item = (Config.Industry.Sales or {}).SeedItem
    local info, infoErr = IndustrySales.Inspect(resolved, item)
    if not info then return nil, infoErr or 'db_error' end

    local workstations = math.floor(tonumber(row.workstations) or 0)
    local workstationCap = math.floor(tonumber(facilityConfig.workstationCap) or 0)
    local stock = math.floor(tonumber(row.stock) or 0)
    local levelNum = math.floor(tonumber(row.level) or 1)
    local nextCost = Facility.WorkstationCost(facilityType, workstations)

    -- P3（#411）：库存等级落库，上限/下一级价格都由服务端算；前端只渲染。
    local stockMaxLevel = math.floor(tonumber(facilityConfig.stockLevelMax) or 0)
    local stockLevel = math.floor(tonumber(row.stock_level) or 0)
    if stockLevel < 0 then stockLevel = 0 end
    if stockLevel > stockMaxLevel then stockLevel = stockMaxLevel end
    local stockCap = Facility.StockCapFor(stockLevel, facilityType)
    local nextStockUpgradeCost = Facility.StockUpgradeCost(facilityType, stockLevel)

    local hireBlocked
    if cycleState.purchasable ~= true then
        hireBlocked = 'phase' -- 衰退期：买不了，但卖得掉
    elseif workstations >= workstationCap then
        hireBlocked = 'cap'
    elseif nextCost == nil or balance < nextCost then
        hireBlocked = 'funds'
    end

    local stockUpgradeBlocked
    if nextStockUpgradeCost == nil then
        stockUpgradeBlocked = 'max_level'
    elseif balance < nextStockUpgradeCost then
        stockUpgradeBlocked = 'funds'
    end

    snapshot.producedUnits = math.floor(tonumber(row.produced_units) or 0)
    snapshot.facility = {
        built = true,
        type = facilityType,
        label = facilityConfig.label or facilityType,
        level = levelNum,
        maxLevel = math.floor(tonumber(facilityConfig.maxLevel) or 1),
        workstations = workstations,
        workstationCap = workstationCap,
        stock = stock,
        stockLevel = stockLevel,
        stockMaxLevel = stockMaxLevel,
        stockCap = stockCap,
        nextStockUpgradeCost = nextStockUpgradeCost,
        stockUpgradeBlocked = stockUpgradeBlocked,
        nextWorkstationCost = nextCost,
        hireBlocked = hireBlocked,
    }
    snapshot.demand = {
        item = info.item,
        unitPrice = info.unitPrice,
        globalTotal = info.demand.total,
        globalUsed = info.demand.used,
        globalRemaining = info.demand.remaining,
        orgCap = info.org.cap,
        orgUsed = info.org.used,
        orgRemaining = info.org.remaining,
    }
    snapshot.sellable = {
        maxQty = info.maxQty,
        blocked = saleBlocked(info),
    }
    return snapshot, nil
end

local UNTRUSTED_FIELDS = {
    'price', 'unit_price', 'unitPrice', 'revenue', 'multiplier',
    'quota_used', 'quotaUsed', 'global_remaining', 'org_remaining',
}

--- 前端带价格/倍率/收益字段时只记录一次，绝不参与计算（不是报错）。
local function noteUntrusted(orgId, untrusted)
    if type(untrusted) ~= 'table' then return end
    local found = {}
    for _, key in ipairs(UNTRUSTED_FIELDS) do
        if untrusted[key] ~= nil then found[#found + 1] = key end
    end
    if #found > 0 then
        print(('[custom-industry] ignored client-supplied pricing fields org=%s keys=%s'):format(
            tostring(orgId), table.concat(found, ',')))
    end
end

--- 只读报价：qty 会被夹到 [1, maxQty]；revenue 与 SettleSale 同一套系数。
--- blocked 说明「为什么卖不了这么多」：stock / org_cap / demand / none。
---@param value number|table source 或 QBCore 玩家对象
---@param orgId string|nil
---@param qty number|string 不可信输入
---@return table|nil estimate, string|nil errcode
function IndustryUi.EstimateSale(value, orgId, qty)
    if not enabled() then return nil, 'disabled' end

    local Player = resolvePlayer(value)
    if not Player then return nil, 'not_player' end

    local resolved, orgErr = resolveOrgId(Player, orgId)
    if not resolved then return nil, orgErr end

    local item = (Config.Industry.Sales or {}).SeedItem
    local info, infoErr = IndustrySales.Inspect(resolved, item)
    if not info then return nil, infoErr or 'db_error' end

    local requested = toInt(qty)
    if not requested or requested < 1 then
        return {
            ok = false, qty = 0, unitPrice = info.unitPrice, revenue = 0,
            blocked = 'none', maxQty = info.maxQty, error = 'bad_qty',
        }, nil
    end

    local effective = math.min(requested, info.maxQty)
    if effective < 1 then
        return {
            ok = false, qty = 0, unitPrice = info.unitPrice, revenue = 0,
            blocked = limitingReason(info), maxQty = info.maxQty,
        }, nil
    end

    local revenue, revenueErr = IndustrySales.QuoteRevenue(info.unitPrice, effective)
    if not revenue then return nil, revenueErr or 'bad_amount' end

    local blocked
    if effective < requested then blocked = limitingReason(info) end

    return {
        ok = true,
        qty = effective,
        unitPrice = info.unitPrice,
        revenue = revenue,
        blocked = blocked,
        maxQty = info.maxQty,
    }, nil
end

--- 玩家侧卖单。qty 不可信：非法形状拒绝，超过 maxQty 夹紧。
---@return boolean ok, string|nil errcode, table|nil result
function IndustryUi.Sell(value, orgId, qty, untrusted)
    if not enabled() then return false, 'disabled' end

    local Player = resolvePlayer(value)
    if not Player then return false, 'not_player' end

    local resolved, orgErr = resolveOrgId(Player, orgId)
    if not resolved then return false, orgErr end

    if not IndustryAccess.IsOrgBoss(Player, resolved) then return false, 'not_boss' end

    noteUntrusted(resolved, untrusted)

    local item = (Config.Industry.Sales or {}).SeedItem
    local info, infoErr = IndustrySales.Inspect(resolved, item)
    if not info then return false, infoErr or 'db_error' end

    local requested = toInt(qty)
    if not requested or requested < 1 then return false, 'bad_qty' end

    local effective = math.min(requested, info.maxQty)
    if effective < 1 then
        local reason = limitingReason(info)
        if reason == 'stock' then return false, 'stock_empty' end
        if reason == 'org_cap' then return false, 'org_cap_reached' end
        if reason == 'demand' then return false, 'demand_exhausted' end
        return false, 'bad_qty'
    end

    local ok, saleErr, result = IndustrySales.SellForPlayer(
        Player, resolved, item, effective, nil)
    if not ok then return false, saleErr or 'db_error' end

    if type(result) == 'table' then result.requested_qty = requested end
    return true, nil, result
end

--- 玩家侧设施投资入口：默认雇工位；`kind == 'stock'` 时升级库存上限。
---
--- 两个动作共用同一个导出，是为了不改 W1 已钉死的导出面（`test_industry_ui.py`
--- 的接线契约）；Boss 判定仍然只在这里做一次，扣款/写库都委托 facility.lua。
---@param kind string|nil 'stock' = 库存上限升级，其余 = 雇工位
---@return boolean ok, string|nil errcode, number|nil cost, number|nil value, number|nil cap
function IndustryUi.HireWorkstation(value, orgId, kind)
    if not enabled() then return false, 'disabled' end

    local Player = resolvePlayer(value)
    if not Player then return false, 'not_player' end

    local resolved, orgErr = resolveOrgId(Player, orgId)
    if not resolved then return false, orgErr end

    if not IndustryAccess.IsOrgBoss(Player, resolved) then return false, 'not_boss' end

    if kind == 'stock' then return IndustryUi.UpgradeStock(value, orgId) end

    return Facility.AddWorkstation(resolved, {
        actor = Player.PlayerData.citizenid,
    })
end

--- 玩家侧库存上限升级（P3/#411）。Boss 判定只在服务端这一处；
--- 价格 / 等级 / 上限全部由 facility 模块从配置与 SQL 计算，客户端只带 orgId。
---@return boolean ok, string|nil errcode, number|nil cost, number|nil stockLevel, number|nil stockCap
function IndustryUi.UpgradeStock(value, orgId)
    if not enabled() then return false, 'disabled' end

    local Player = resolvePlayer(value)
    if not Player then return false, 'not_player' end

    local resolved, orgErr = resolveOrgId(Player, orgId)
    if not resolved then return false, orgErr end

    if not IndustryAccess.IsOrgBoss(Player, resolved) then return false, 'not_boss' end

    return Facility.UpgradeStock(resolved, {
        actor = Player.PlayerData.citizenid,
    })
end

--- 玩家侧建厂入口（#427）。与 /orgbuild 共用 Facility.Build：
--- 购置窗口（IndustryCycle.CanPurchase）、已建判定、扣款与回滚全部在那一个函数里；
--- 这里只做 source → Player 解析、成员/Boss 复验与 facilityType 形状校验。
---@param value number|table source 或 QBCore 玩家对象
---@param orgId string
---@param facilityType string Config.Industry.Facilities 的键
---@return boolean ok, string|nil errcode, number|nil cost
function IndustryUi.BuildFacility(value, orgId, facilityType)
    if not enabled() then return false, 'disabled' end

    local Player = resolvePlayer(value)
    if not Player then return false, 'not_player' end

    local resolved, orgErr = resolveOrgId(Player, orgId)
    if not resolved then return false, orgErr end

    if not IndustryAccess.IsOrgBoss(Player, resolved) then return false, 'not_boss' end

    if type(facilityType) ~= 'string' or #facilityType == 0 or #facilityType > 64 then
        return false, 'bad_type'
    end
    if not facilityType:match('^[%w_%-]+$') then return false, 'bad_type' end

    return Facility.Build(resolved, facilityType, {
        actor = Player.PlayerData.citizenid,
    })
end

--- 手机提现入口（P5）：与 /orgfundwithdraw 共用 Treasury.WithdrawForPlayer。
---
--- 这里只做「source → Player」的解析；Boss 判定、周额度、税、串行化、退款与审计
--- 全部在那一个函数里，避免手机端出现第二份金钱规则。
---@param value number|table source 或 QBCore 玩家对象
---@param orgId string
---@param amount number|string 不可信输入
---@return boolean ok, string|nil errcode, table|nil info
function IndustryUi.WithdrawFunds(value, orgId, amount)
    if not enabled() then return false, 'disabled' end

    local Player = resolvePlayer(value)
    if not Player then return false, 'not_player' end

    return Treasury.WithdrawForPlayer(Player, orgId, amount)
end

-- 跨资源只读入口在加载期注册：手机 App 的 audience.visible 需要它稳定存在，
-- 否则 industry_enable=false 时每次拉 App 列表都会在 pcall 里撞一次 No such export。
-- 这些函数自己都先判 Config.Industry.Enabled（关闭时返回 false / 'disabled'），
-- 所以「注册了但整套不启动」不会产生任何业务副作用。
exports('CanAccessIndustry', IndustryUi.CanAccess)
exports('GetIndustrySnapshot', IndustryUi.Snapshot)
exports('EstimateIndustrySale', IndustryUi.EstimateSale)
exports('SellIndustryStock', IndustryUi.Sell)
-- 手机 App 的雇工位入口：与 Boss 菜单回调复用同一个玩家侧函数，
-- 成员/Boss 判定只在 IndustryUi.HireWorkstation 里执行一次。
-- `kind='stock'` 走库存上限升级；其余走雇工位。手机 App 的 action 只把 orgId
-- 交给这里（Boss 复验与扣款都在服务端完成，NUI 隐藏 ≠ 权限）。
exports('HireIndustryWorkstation', IndustryUi.HireWorkstation)

--- 手机存款入口（#430）：与 /orgfunddeposit 共用 Treasury.DepositForPlayer。
--- 注意 exports 必须在函数定义**之后**注册，否则拿到的是 nil（加载期求值）。
function IndustryUi.DepositFunds(value, orgId, amount)
    if not enabled() then return false, 'disabled' end

    local Player = resolvePlayer(value)
    if not Player then return false, 'not_player' end

    return Treasury.DepositForPlayer(Player, orgId, amount)
end
exports('DepositIndustryFunds', IndustryUi.DepositFunds)

--- 手机提现入口：与 /orgfundwithdraw 共用 Treasury.WithdrawForPlayer（P5/#418）。
exports('WithdrawIndustryFunds', IndustryUi.WithdrawFunds)
-- 手机建厂入口（#427）：与 /orgbuild 共用 Facility.Build；手机只传
-- orgId + facilityType，价格 / 购置窗口 / Boss 判定全部在服务端完成。
exports('BuildIndustryFacility', IndustryUi.BuildFacility)

local function respond(cb, ok, data, errcode)
    if ok then
        cb({ ok = true, data = data })
    else
        cb({ ok = false, error = errcode or 'db_error' })
    end
end

--- 服务端接线：只在 industry_enable 打开时由 main.lua 调用。
function IndustryUi.Register()
    local qb = core()
    -- ⚠️ 跨资源导出的函数在本 build 是**可调用表**（`type(fn) == 'table'`，靠 __call 调用）。
    -- 所以不能写 `type(qb.Functions.CreateCallback) ~= 'function'` —— 那条守卫恒真，
    -- 会把整套 UI 回调静默掉（实测：qb=table functions=table createCallback=table）。
    -- 同一个坑在 AGENTS.md 的 NUI `cb` 一条里记过；这里只判 nil 与可调用性。
    local createCallback = qb and qb.Functions and qb.Functions.CreateCallback
    if not createCallback then
        print(('[custom-industry] UI callbacks not registered: qb=%s err=%s'):format(
            type(qb), tostring(coreLastError)))
        return false
    end

    -- 客户端启动时先问一次「产业开没开」；关闭时这里不会注册，客户端也就不注入菜单。
    qb.Functions.CreateCallback('industry:server:uiState', function(_source, cb)
        cb({ ok = true, enabled = true })
    end)

    -- 组织菜单入口（/orgmenu）：qb-management 的两个菜单（qb-bossmenu 与 qb-orgmenu）
    -- 会在同一坐标抢交互，玩家会随机进其中一个，而「产业」项只注入组织菜单。
    -- 给组织菜单一个确定入口；这里只校验「在某个组织里」，是否 Boss 由各动作自己复验。
    qb.Functions.CreateCallback('industry:server:canOpenOrgMenu', function(source, cb)
        local Player = resolvePlayer(source)
        if not Player then cb({ ok = false, error = 'no_player' }) return end
        local resolved = resolveOrgId(Player, nil)
        if not resolved then cb({ ok = false, error = 'no_org' }) return end
        cb({ ok = true, orgId = resolved, isBoss = IndustryAccess.IsOrgBoss(Player, resolved) })
    end)

    qb.Functions.CreateCallback('industry:server:snapshot', function(source, cb, orgId)
        local snapshot, err = IndustryUi.Snapshot(source, orgId)
        respond(cb, snapshot ~= nil, snapshot, err)
    end)

    -- Boss 菜单只操作调用者自己的组织，因此不在回调参数里收 orgId；
    -- 手机 App 的 exports 仍接受 orgId 并做同一套复验。
    qb.Functions.CreateCallback('industry:server:estimate', function(source, cb, qty)
        local estimate, err = IndustryUi.EstimateSale(source, nil, qty)
        respond(cb, estimate ~= nil, estimate, err)
    end)

    qb.Functions.CreateCallback('industry:server:sell', function(source, cb, qty, untrusted)
        local ok, err, result = IndustryUi.Sell(source, nil, qty, untrusted)
        respond(cb, ok, result, err)
    end)

    qb.Functions.CreateCallback('industry:server:hire', function(source, cb, orgId)
        local ok, err, cost, workstations = IndustryUi.HireWorkstation(source, orgId)
        respond(cb, ok, { cost = cost, workstations = workstations }, err)
    end)

    return true
end
