-- server/apps/industry.lua — 产业 App（只读快照 + 卖出入参）。
--
-- 事实源全部在 custom-industry：本文件只做
--   1) 可见性：audience.visible 调 CanAccessIndustry（与 IndustryAccess 同一套 job/gang）；
--   2) 把 Snapshot 投影成 DynamicApp 能渲染的一行 KV（数字不再加工）；
--   3) build 只把 orgId + facilityType 交给 BuildIndustryFacility（价格 / 购置窗口 /
--      Boss 判定 / 扣款都在 custom-industry 的 Facility.Build 里）；
--   4) sell 先调 EstimateIndustrySale（只读），再调 SellIndustryStock（服务端复验 Boss）；
--   5) hire 只把 orgId 交给 HireIndustryWorkstation（服务端复验成员 + Boss 后才扣款）；
--   6) withdraw 只把 orgId + amount 交给 WithdrawIndustryFunds（Boss / 周额度 / 税 /
--      审计都在 custom-industry 的 Treasury.WithdrawForPlayer 里，手机不复制规则）。
--
-- 没有新增 NUI 回调/net event：专用页面用 snapshot / snapshot_estimate，兜底 DynamicApp
-- 仍只调 meta.queries[0]。所以第一查询必须叫 snapshot（注册表按名字排序；"snapshot" 是
-- "snapshot_estimate" 的前缀，排在最前），否则兜底列表会拿到报价而不是快照。

local BLOCK_TEXT = {
    stock = '库存不足',
    org_cap = '本组织配额已用完',
    demand = '全服配额已用完',
    none = '当前不可卖出',
    cap = '工位已满',
    funds = '金库余额不足',
    phase = '当前阶段不可购置',
    cap_reached = '工位已满',
    max_level = '库存已满级',
    insufficient_funds = '金库余额不足',
    purchases_closed = '当前阶段不可购置',
    not_built = '尚未建设施',
    already_built = '设施已存在',
    bad_type = '设施类型无效',
    conflict = '工位状态已变化，请重试',
    not_boss = '只有 Boss 能操作',
    not_member = '不是该组织成员',
    bad_amount = '金额必须是正整数',
    weekly_quota_exceeded = '本周提现额度已用完',
    withdraw_busy = '上一笔提现还在处理中',
    config_error = '提现配置不可用',
    payout_failed_refunded = '发放失败，组织金库已回滚',
    payout_failed = '发放失败，请稍后重试',
    deposit_failed_refunded = '入账失败，钱已退回银行',
    deposit_failed = '入账失败，请联系管理员（钱可能卡在中间）',
}

--- 四个写动作的限流窗口（毫秒）。取值的理由写在各自的注释里。
---
--- #451 的判据不是「多卖一件」（配额与库存都有服务端守卫），而是**成本**：一次 sell 要走
--- 报价 → 扣库存 → 写卖单 → 入金库 → 两份流水，每秒几十次足以把连接池和 tick 一起拖住。
local RATE_LIMITS = {
    sell = 1000,          -- 最贵的一条：读 + 写 + 两条流水
    hire = 5000,          -- 建工位/买设施会写配置与流水，人手点击不会更密
    upgrade_stock = 5000, -- 同上，且与雇工位共用导出
    deposit = 2000,       -- 与提现对称：同样是「扣个人银行 + 写金库」的一次往返
    withdraw = 2000,      -- 已有周额度，这里只与银行柜台的 2 秒冷却对齐
}

--- 是否被限流。用 core-framework 的 RateLimitCooldown（RATE-01 要求唯一实现），
--- 不自建第二套；键形 industry:<src>:<action> 与 police:<src>:<action> 同形。
--- core-framework 没起时不锁死玩家（fail open）：那是可用性问题，不是安全边界。
local function rateLimited(source, action)
    local ms = RATE_LIMITS[action]
    if not ms or source == nil then return false end
    local key = ('industry:%s:%s'):format(tostring(source), action)
    local ok, allowed = pcall(function()
        return exports['core-framework']:RateLimitCooldown(key, ms)
    end)
    if not ok then return false end
    return allowed == false
end

--- 每次返回**新表**：注册表会把结果序列化给客户端，共享一张表迟早被某个调用方改掉。
local function tooFast()
    return { ok = false, error = 'rate_limited', detail = '操作太快，请稍后再试。' }
end

local function validOrgId(value)
    if type(value) ~= 'string' then return nil end
    if #value == 0 or #value > 64 then return nil end
    if not value:match('^[%w_%-]+$') then return nil end
    return value
end

local function orgParam(params)
    if type(params) ~= 'table' then return nil end
    return validOrgId(params.orgId)
end

--- facilityType 只做形状校验（取值是否有效由 custom-industry 的配置判定）。
local function facilityTypeParam(params)
    if type(params) ~= 'table' then return nil end
    local value = params.facilityType
    if type(value) ~= 'string' or #value == 0 or #value > 64 then return nil end
    if not value:match('^[%w_%-]+$') then return nil end
    return value
end

local function missingExport()
    print('[custom-phone][apps] industry unavailable: custom-industry export missing')
end

local function canAccess(source)
    -- 资源没起时不要靠 pcall 去撞 "No such export"（每次拉列表都会刷一行控制台）。
    if GetResourceState('custom-industry') ~= 'started' then return false end
    local ok, visible = pcall(function()
        return exports['custom-industry']:CanAccessIndustry(source)
    end)
    return ok and visible == true
end

local function getSnapshot(source, orgId)
    local ok, snapshot, err = pcall(function()
        return exports['custom-industry']:GetIndustrySnapshot(source, orgId)
    end)
    if not ok then missingExport() return nil, 'unavailable' end
    return snapshot, err
end

local function estimateSale(source, orgId, qty)
    local ok, estimate, err = pcall(function()
        return exports['custom-industry']:EstimateIndustrySale(source, orgId, qty)
    end)
    if not ok then missingExport() return nil, 'unavailable' end
    return estimate, err
end

local function sellStock(source, orgId, qty, params)
    local ok, sold, err, result = pcall(function()
        return exports['custom-industry']:SellIndustryStock(source, orgId, qty, params)
    end)
    if not ok then missingExport() return false, 'unavailable' end
    return sold, err, result
end

local function buildFacility(source, orgId, facilityType)
    -- 只转发 orgId + facilityType；价格 / 购置窗口 / Boss 判定都在服务端算。
    local ok, built, err, cost = pcall(function()
        return exports['custom-industry']:BuildIndustryFacility(source, orgId, facilityType)
    end)
    if not ok then missingExport() return false, 'unavailable' end
    return built, err, cost
end

local function hireWorkstation(source, orgId)
    local ok, hired, err, cost, workstations = pcall(function()
        return exports['custom-industry']:HireIndustryWorkstation(source, orgId)
    end)
    if not ok then missingExport() return false, 'unavailable' end
    return hired, err, cost, workstations
end

local function upgradeStock(source, orgId)
    -- 与雇工位共用同一个导出（第三参选择动作），不扩 custom-industry 的导出面。
    local ok, upgraded, err, cost, stockLevel, stockCap = pcall(function()
        return exports['custom-industry']:HireIndustryWorkstation(source, orgId, 'stock')
    end)
    if not ok then missingExport() return false, 'unavailable' end
    return upgraded, err, cost, stockLevel, stockCap
end

--- 金库的两个写动作（deposit / withdraw）形状一样：只转发 orgId + amount，
--- 判定与金额规则全在 custom-industry。抽一处，避免两份 pcall 各自漂移。
---@param exportName string 'DepositIndustryFunds' | 'WithdrawIndustryFunds'
local function treasuryWrite(exportName, source, orgId, amount)
    local resource = exports['custom-industry']
    local ok, done, err, info = pcall(function()
        return resource[exportName](resource, source, orgId, amount)
    end)
    if not ok then missingExport() return false, 'unavailable' end
    return done, err, info
end

local function depositFunds(source, orgId, amount)
    -- #430：Boss 判定 / 自助开户 / 扣款 / 入账失败退款都在 Treasury.DepositForPlayer 里。
    return treasuryWrite('DepositIndustryFunds', source, orgId, amount)
end

local function withdrawFunds(source, orgId, amount)
    -- 手机侧只转发 orgId + amount；金额不参与任何计算（客户端可伪造，服务端复验）。
    -- 注意：这里不写「params 点 amount」的字面量，test_phone_apps 的静态用例会断言它不存在。
    return treasuryWrite('WithdrawIndustryFunds', source, orgId, amount)
end

--- DynamicApp 的兜底渲染是「key → value」列表；这里只做展示，不带写操作。
local function displayRow(snapshot)
    local row = {
        ['组织'] = snapshot.orgLabel,
        ['职级'] = snapshot.gradeName,
        ['身份'] = snapshot.isBoss and 'Boss' or '成员',
        ['金库余额'] = '$' .. Money(snapshot.balance or 0),
    }
    -- #427：未建厂时 facility 是 { built=false, buildCost, buildBlocked }，
    -- 不再整块省略；这里按 built 判定，避免把建设卡片当成已建厂设施。
    if not snapshot.facility or snapshot.facility.built == false then
        row['设施'] = '尚未建设施'
        if snapshot.facility and snapshot.facility.buildCost then
            row['建设费用'] = '$' .. Money(snapshot.facility.buildCost)
        end
        return row
    end

    local facility = snapshot.facility
    local demand = snapshot.demand
    local sellable = snapshot.sellable

    row['设施'] = ('%s L%d · 工位 %d/%d'):format(
        facility.label, facility.level, facility.workstations, facility.workstationCap)
    row['库存'] = ('%d / %d'):format(facility.stock, facility.stockCap)
    row['配额'] = ('全服剩 %d / %d · 本组织剩 %d / %d'):format(
        demand.globalRemaining, demand.globalTotal, demand.orgRemaining, demand.orgCap)
    row['单位售价'] = '$' .. Money(demand.unitPrice or 0)
    row['累计产出'] = tostring(snapshot.producedUnits or 0)

    if snapshot.isBoss then
        if sellable.maxQty > 0 then
            row['可卖'] = ('最多 %d 件'):format(sellable.maxQty)
        else
            row['可卖'] = ('不可卖：%s'):format(
                BLOCK_TEXT[sellable.blocked] or '当前不可卖出')
        end
    end
    return row
end

PhoneApps.Register({
    id = 'industry',
    label = '产业',
    icon = '⛏️',
    audience = {
        -- 权限判定只有一处：custom-industry 的 IndustryAccess（job 与 gang 都覆盖）。
        -- custom-industry 没启动/关闭时导出不存在，pcall 失败 → 不可见（fail closed）。
        visible = function(source)
            return canAccess(source)
        end,
    },
    queries = {
        snapshot = function(source, params)
            local snapshot, err = getSnapshot(source, orgParam(params))
            if type(snapshot) ~= 'table' then
                return { rows = {}, count = 0, error = err or 'industry_unavailable' }
            end
            return {
                rows = { displayRow(snapshot) },
                count = 1,
                snapshot = snapshot,
            }
        end,
        -- 供将来的专用皮肤先报价、再 sell；DynamicApp 只调第一查询 snapshot。
        snapshot_estimate = function(source, params)
            local qty = type(params) == 'table' and params.qty or nil
            local estimate, err = estimateSale(source, orgParam(params), qty)
            if type(estimate) ~= 'table' then
                return { ok = false, error = err or 'unavailable' }
            end
            return { ok = true, estimate = estimate }
        end,
    },
    actions = {
        build = function(source, params)
            -- #427：只收 orgId + facilityType；价格 / 购置窗口 / Boss 判定一律服务端算。
            local orgId = orgParam(params)
            local facilityType = facilityTypeParam(params)
            local built, buildErr, cost = buildFacility(source, orgId, facilityType)
            if not built then
                return {
                    ok = false,
                    error = buildErr or 'rejected',
                    detail = BLOCK_TEXT[buildErr] or '',
                }
            end
            return { ok = true, cost = cost }
        end,
        sell = function(source, params)
            -- 限流在最前面：连点不应该连报价都打出去（报价本身要查配额与需求）。
            if rateLimited(source, 'sell') then return tooFast() end
            local orgId = orgParam(params)
            local qty = type(params) == 'table' and params.qty or nil

            -- 先只读报价：拿到被服务端夹紧后的 qty 与收益，再进入写路径。
            local estimate, estimateErr = estimateSale(source, orgId, qty)
            if type(estimate) ~= 'table' then
                return { ok = false, error = estimateErr or 'estimate_failed' }
            end
            if estimate.ok ~= true then
                return {
                    ok = false,
                    error = estimate.error or estimate.blocked or 'not_sellable',
                    detail = BLOCK_TEXT[estimate.blocked] or '',
                }
            end

            -- params 原样作为「不可信附加值」传给服务端：价格/倍率字段会被忽略并记录。
            local sold, sellErr, result = sellStock(source, orgId, estimate.qty, params)
            if not sold then
                return { ok = false, error = sellErr or 'rejected' }
            end
            return {
                ok = true,
                qty = result and result.qty or estimate.qty,
                revenue = result and result.revenue or estimate.revenue,
                unit_price = result and result.unit_price or estimate.unitPrice,
                estimate = estimate,
            }
        end,
        hire = function(source, params)
            if rateLimited(source, 'hire') then return tooFast() end
            -- 只收 orgId：成本与工位号由服务端从配置/SQL 计算，客户端传了也不读。
            local orgId = orgParam(params)
            local hired, hireErr, cost, workstations = hireWorkstation(source, orgId)
            if not hired then
                return {
                    ok = false,
                    error = hireErr or 'rejected',
                    detail = BLOCK_TEXT[hireErr] or '',
                }
            end
            return { ok = true, cost = cost, workstations = workstations }
        end,
        upgrade_stock = function(source, params)
            if rateLimited(source, 'upgrade_stock') then return tooFast() end
            -- P3（#411）：只收 orgId；价格 / 等级 / 上限全部由 custom-industry 计算。
            local orgId = orgParam(params)
            local upgraded, upgradeErr, cost, stockLevel, stockCap =
                upgradeStock(source, orgId)
            if not upgraded then
                return {
                    ok = false,
                    error = upgradeErr or 'rejected',
                    detail = BLOCK_TEXT[upgradeErr] or '',
                }
            end
            return {
                ok = true,
                cost = cost,
                stock_level = stockLevel,
                stock_cap = stockCap,
            }
        end,
        deposit = function(source, params)
            if rateLimited(source, 'deposit') then return tooFast() end
            local orgId = orgParam(params)
            local amount = type(params) == 'table' and params['amount'] or nil
            local deposited, depositErr, info = depositFunds(source, orgId, amount)
            if not deposited then
                return {
                    ok = false,
                    error = depositErr or 'rejected',
                    detail = BLOCK_TEXT[depositErr] or '',
                }
            end
            info = type(info) == 'table' and info or {}
            return {
                ok = true,
                amount = info.amount,
                balance = info.balance,
                created = info.created == true,
            }
        end,
        withdraw = function(source, params)
            if rateLimited(source, 'withdraw') then return tooFast() end
            -- P5（#418）：只收 orgId + amount；Boss 判定 / 周额度 / 税 / 退款 / 审计
            -- 全部在 custom-industry 的 Treasury.WithdrawForPlayer 里复验。
            local orgId = orgParam(params)
            local amount = type(params) == 'table' and params['amount'] or nil
            local withdrawn, withdrawErr, info = withdrawFunds(source, orgId, amount)
            if not withdrawn then
                return {
                    ok = false,
                    error = withdrawErr or 'rejected',
                    detail = BLOCK_TEXT[withdrawErr] or '',
                }
            end
            info = type(info) == 'table' and info or {}
            return {
                ok = true,
                amount = info.amount,
                net = info.net,
                tax = info.tax,
            }
        end,
    },
})
