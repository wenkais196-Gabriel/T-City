"""S5 产业 UI：服务端只读快照 + 玩家侧入口 + 手机 App 可见性。

这里钉住九件事（真跑 Lua + 离线假 DB，MySQL 之外不 mock）：

1. **Snapshot 逐字段来自 SQL/配置**：余额、设施、库存、配额、售价、`orgRemaining`
   与 `maxQty` 的算式（`min(stock, orgRemaining, globalRemaining)`）全部由服务端算好；
2. **未建厂**：`facility.built=false` + `buildCost` + `buildBlocked`（demand/sellable 省略），
   不抛错；建设价格与禁用原因由服务端算，前端不复制购置窗口 / Boss / 余额规则；
3. **EstimateSale 与 SettleSale 同金额**：同一组输入、同一套 core_economy 系数，
   且 Estimate 前后不写库、不占配额；
4. **鉴权**：非成员 `not_member`、成员非 Boss 的写操作 `not_boss`，均不写库；
5. **不可信 qty**：超过 maxQty 夹紧；负数/小数/非数字 `bad_qty` 且零写入；
6. **不可信价格字段**：price/revenue/multiplier 被忽略并记录，结果与不传完全一致；
7. **手机可见性**：`PhoneApps.ForPlayer` 只给 org 成员 industry 瓦片（job 与 gang 都覆盖）；
8. **接线**：manifest 全加载后 5 个 callback + 4 个 export 都在，且不新增事件/线程。
9. **配额双源对账（S6 前置，#364）**：全服已用取 `max(quota_used, SUM(industry_sales.qty))`，
   单组织剩余再与全服剩余取 min；计数器欠账时条件回填并只写一条 `quota_drift` 审计。

反向注入：把 Snapshot 的 `orgRemaining = info.org.remaining` 改成
`info.demand.remaining`，第 1 条必须变红。把 `readDemand` 的 `max()` 改回直接用
计数器，第 12 节的前两条必须变红。
"""

from __future__ import annotations

import textwrap

from industry_harness import (
    ACCESS_SRC,
    CONFIG_SRC,
    FALSE,
    MANIFEST,
    NIL,
    ORG_ID_SRC,
    PHONE_APP,
    PHONE_MANIFEST,
    PHONE_REGISTRY,
    SALE_SRC,
    TRUE,
    UI_SRC,
    run_script,
    run_ui as run,
    run_ui_phone,
    run_wiring,
)


#: P5 提现导出用的假 DB 扩展（S5 的假 DB 只按 ref 查流水，没有 SUM 聚合）。
#: 真库口径：org_ledger 里 withdraw / withdraw-rollback 的 -delta 合计。
WITHDRAW_UI_PRELUDE = r"""
local __baseSingleForWithdraw = MySQL.single.await
MySQL.single.await = function(sql, values)
    if sql:find('SUM(-delta)', 1, true) then
        local total = 0
        for _, row in ipairs(__ledger) do
            local reason = tostring(row.reason)
            local counted = reason == 'withdraw' or reason == 'withdraw-rollback'
            if row.org_id == values[1] and counted and (row.delta or 0) ~= 0 then
                total = total - row.delta
            end
        end
        return { total = total }
    end
    return __baseSingleForWithdraw(sql, values)
end

--- 会记账的 Boss：AddMoney 只允许 bank / orgfundwithdraw；
--- bank.fail = true 时模拟发放失败（用于验证全额退回）。
function __withdrawBoss(bank)
    local player = boss()
    player.Functions = {
        AddMoney = function(kind, amount, reason)
            if kind ~= 'bank' then
                error('AddMoney moneytype 必须是 bank，实际 ' .. tostring(kind))
            end
            if reason ~= 'orgfundwithdraw' then
                error('AddMoney reason 必须是 orgfundwithdraw，实际 ' .. tostring(reason))
            end
            if bank and bank.fail then return false end
            if bank then bank.total = (bank.total or 0) + amount end
            return true
        end,
        RemoveMoney = function() return false end,
    }
    return player
end
"""


#: #428 两时钟读路径的假 DB 扩展：`IndustryCycle.Current()` 从 `industry_state`
#: 读一行，而 S5 的假 DB 没有这张表（没有行 = 旧单时钟回落）。其余查询仍走原链路。
TWO_CLOCK_UI_PRELUDE = r"""
local __baseSeasonSingle = MySQL.single.await
local __industryState = nil
MySQL.single.await = function(sql, values)
    if sql:find('FROM industry_state', 1, true) then
        return __industryState and __industryCopy(__industryState) or nil
    end
    return __baseSeasonSingle(sql, values)
end

---@param fields table 与 STATE_SELECT 的列同名；不传 season_started_epoch 即旧单时钟行。
function __seedIndustryState(fields)
    __industryState = {
        cycle_no = fields.cycle_no or 1,
        phase = fields.phase or 'expansion',
        started_epoch = fields.started_epoch or 0,
        ends_epoch = fields.ends_epoch or 0,
        warning_done = fields.warning_done or false,
        settled_cycle_no = fields.settled_cycle_no or 0,
        result_announced_cycle = fields.result_announced_cycle or 0,
        quarter_no = fields.quarter_no,
        season = fields.season,
        season_no = fields.season_no,
        season_started_epoch = fields.season_started_epoch,
        season_ends_epoch = fields.season_ends_epoch,
        quarter_started_epoch = fields.quarter_started_epoch,
        quarter_ends_epoch = fields.quarter_ends_epoch,
    }
end
"""


# ══════════════════════════════════════════════════════════════════
# 1. Snapshot：逐字段与假 DB 一致
# ══════════════════════════════════════════════════════════════════


def test_snapshot_fields_match_seeded_sql():
    """余额 47675 / 库存 45 / 配额 10-5、本组织 5-5 → orgRemaining 0、maxQty 0。"""
    out = run("""
        __reset()
        __seedOrg('mining_co', 47675)
        __seedFacilityRow('mining_co', 45, { workstations = 3, level = 1, produced_units = 777 })
        __seedDemand('iron_ore', 10, 5)
        __seedSale('mining_co', 'iron_ore', 5)

        local snap, err = IndustryUi.Snapshot(boss(), 'mining_co')
        __emit('OK', tostring(snap ~= nil))
        __emit('ERR', tostring(err or 'nil'))
        __emit('ORGID', tostring(snap and snap.orgId))
        __emitSnapshotIdentity(snap)
        __emit('TYPE', tostring(snap and snap.facility and snap.facility.type))
        __emit('LABEL', tostring(snap and snap.facility and snap.facility.label))
        __emit('LEVEL', tostring(snap and snap.facility and snap.facility.level))
        __emit('MAXLEVEL', tostring(snap and snap.facility and snap.facility.maxLevel))
        __emit('WS', tostring(snap and snap.facility and snap.facility.workstations))
        __emit('WSCAP', tostring(snap and snap.facility and snap.facility.workstationCap))
        __emit('STOCK', tostring(snap and snap.facility and snap.facility.stock))
        __emit('STOCKCAP', tostring(snap and snap.facility and snap.facility.stockCap))
        __emit('NEXTCOST', tostring(snap and snap.facility and snap.facility.nextWorkstationCost))
        __emit('HIREBLOCK', tostring(snap and snap.facility and snap.facility.hireBlocked))
        __emit('ITEM', tostring(snap and snap.demand and snap.demand.item))
        __emit('UNIT', tostring(snap and snap.demand and snap.demand.unitPrice))
        __emit('GTOTAL', tostring(snap and snap.demand and snap.demand.globalTotal))
        __emit('GUSED', tostring(snap and snap.demand and snap.demand.globalUsed))
        __emit('GREM', tostring(snap and snap.demand and snap.demand.globalRemaining))
        __emit('ORGCAP', tostring(snap and snap.demand and snap.demand.orgCap))
        __emit('ORGUSED', tostring(snap and snap.demand and snap.demand.orgUsed))
        __emit('ORGREM', tostring(snap and snap.demand and snap.demand.orgRemaining))
        __emit('MAXQTY', tostring(snap and snap.sellable and snap.sellable.maxQty))
        __emit('SELLBLOCK', tostring(snap and snap.sellable and snap.sellable.blocked))
        __emit('PRODUCED', tostring(snap and snap.producedUnits))
    """)

    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"Snapshot 失败：{out}"
    assert out["ORGID"] == "mining_co"
    assert out["ORG"] == "洛圣都矿业公司"
    assert out["GRADE"] == "Mine Owner"
    assert out["ISBOSS"] == TRUE
    assert out["BAL"] == "47675"
    assert out["TYPE"] == "mine"
    assert out["LABEL"] == "矿业设施"
    assert out["LEVEL"] == "1"
    assert out["MAXLEVEL"] == "5"
    assert out["WS"] == "3"
    assert out["WSCAP"] == "10"
    assert out["STOCK"] == "45"
    assert out["STOCKCAP"] == "540"
    # floor(50000 × 1.35^3) = 123018
    assert out["NEXTCOST"] == "123018", "工位成本曲线变了"
    assert out["HIREBLOCK"] == "funds", "余额 47675 < 123018 时应置灰 + funds"
    assert out["ITEM"] == "iron_ore"
    assert out["UNIT"] == "50"
    assert out["GTOTAL"] == "10"
    assert out["GUSED"] == "5"
    assert out["GREM"] == "5"
    assert out["ORGCAP"] == "5"
    assert out["ORGUSED"] == "5"
    assert out["ORGREM"] == "0"
    assert out["MAXQTY"] == "0", "maxQty 必须是 min(stock, orgRemaining, globalRemaining)"
    assert out["SELLBLOCK"] == "org_cap", "本组织配额用完时原因必须是 org_cap（不是 demand）"
    assert out["PRODUCED"] == "777"


# ══════════════════════════════════════════════════════════════════
# 2. 未建厂
# ══════════════════════════════════════════════════════════════════


def test_unbuilt_facility_returns_build_fields_without_subsections():
    out = run("""
        __reset()
        __seedOrg('mining_co', 500)

        local snap, err = IndustryUi.Snapshot(boss(), 'mining_co')
        __emit('OK', tostring(snap ~= nil))
        __emit('ERR', tostring(err or 'nil'))
        __emit('BUILT', tostring(snap and snap.facility and snap.facility.built))
        __emit('BUILDCOST', tostring(snap and snap.facility and snap.facility.buildCost))
        __emit('BUILDBLOCK', tostring(snap and snap.facility and snap.facility.buildBlocked))
        __emit('DEMAND', tostring(snap and snap.demand))
        __emit('SELLABLE', tostring(snap and snap.sellable))
        __emit('PRODUCED', tostring(snap and snap.producedUnits))
        __emit('BAL', tostring(snap and snap.balance))
        __emit('ISBOSS', tostring(snap and snap.isBoss))
    """)
    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"未建厂不应报错：{out}"
    assert out["BUILT"] == FALSE, "未建厂必须显式给出 facility.built=false"
    assert out["BUILDCOST"] == "50000", "建设价格必须来自 Config.Industry.Facilities.mine.baseCost"
    assert out["BUILDBLOCK"] == "funds", "余额 500 < 50000 时必须给出 funds"
    assert out["DEMAND"] == NIL
    assert out["SELLABLE"] == NIL
    assert out["PRODUCED"] == "0"
    assert out["BAL"] == "500"
    assert out["ISBOSS"] == TRUE


# ══════════════════════════════════════════════════════════════════
# 3. EstimateSale 与 SettleSale 金额一致，且 Estimate 只读
# ══════════════════════════════════════════════════════════════════


def test_estimate_sale_matches_settle_sale_revenue_and_writes_nothing():
    out = run("""
        __reset()
        __seedOrg('mining_co', 0)
        __seedFacilityRow('mining_co', 100, { workstations = 3 })
        __seedDemand('iron_ore', 20, 0)
        __globalMultiplier = 1.25
        __activityHeat = 1.2

        local estimate, err = IndustryUi.EstimateSale(boss(), 'mining_co', 10)
        __emit('EST_OK', tostring(estimate and estimate.ok))
        __emit('EST_ERR', tostring(err or 'nil'))
        __emit('EST_QTY', tostring(estimate and estimate.qty))
        __emit('EST_UNIT', tostring(estimate and estimate.unitPrice))
        __emit('EST_REV', tostring(estimate and estimate.revenue))
        __emit('EST_BLOCK', tostring(estimate and estimate.blocked))
        __emit('PRE_SALES', tostring(__salesCount()))
        __emit('PRE_STOCK', tostring(__stock('mining_co')))
        __emit('PRE_QUOTA', tostring(__demandRow('iron_ore').quota_used))
        __emit('PRE_BAL', tostring(__balance('mining_co')))

        local ok, settleErr, result = IndustrySales.SettleSale(
            'mining_co', 'iron_ore', 10, 'compare-ref')
        __emit('SETTLE_OK', tostring(ok))
        __emit('SETTLE_ERR', tostring(settleErr or 'nil'))
        __emit('SETTLE_REV', tostring(result and result.revenue))
    """)
    # floor(10 × 50 × 1.25 × 1.2) = 750
    assert out["EST_OK"] == TRUE
    assert out["EST_ERR"] == NIL, f"{out}"
    assert out["EST_QTY"] == "10"
    assert out["EST_UNIT"] == "50"
    assert out["EST_REV"] == "750"
    assert out["EST_BLOCK"] == NIL
    assert out["PRE_SALES"] == "0"
    assert out["PRE_STOCK"] == "100"
    assert out["PRE_QUOTA"] == "0"
    assert out["PRE_BAL"] == "0", "EstimateSale 不能写库/占配额"
    assert out["SETTLE_OK"] == TRUE
    assert out["SETTLE_REV"] == "750", "EstimateSale 与 SettleSale 不是同一套系数/取整"

    source = SALE_SRC.read_text(encoding="utf-8")
    assert "function IndustrySales.QuoteRevenue" in source
    assert "function IndustrySales.Inspect" in source
    assert "economyCoefficients" in source, "报价必须复用 S4 的 core_economy 系数"


# ══════════════════════════════════════════════════════════════════
# 4. 鉴权：非成员 / 非 Boss
# ══════════════════════════════════════════════════════════════════


def test_non_member_and_non_boss_are_rejected_without_writes():
    out = run("""
        __seedBasic({ workstations = 1 })

        local snap, snapErr = IndustryUi.Snapshot(outsider(), 'mining_co')
        __emit('OUT_SNAP', tostring(snap))
        __emit('OUT_SNAP_ERR', tostring(snapErr or 'nil'))

        local ok1, err1 = IndustryUi.Sell(outsider(), 'mining_co', 1)
        local ok2, err2 = IndustryUi.Sell(member(), 'mining_co', 1)
        local ok3, err3 = IndustryUi.HireWorkstation(member(), 'mining_co')

        local memberSnap = IndustryUi.Snapshot(member(), 'mining_co')
        __emit('SELL_OUT', tostring(ok1) .. ':' .. tostring(err1))
        __emit('SELL_MEMBER', tostring(ok2) .. ':' .. tostring(err2))
        __emit('HIRE_MEMBER', tostring(ok3) .. ':' .. tostring(err3))
        __emit('MEMBER_ISBOSS', tostring(memberSnap and memberSnap.isBoss))
        __emitWriteState()
    """)
    assert out["OUT_SNAP"] == NIL
    assert out["OUT_SNAP_ERR"] == "not_member"
    assert out["SELL_OUT"] == "false:not_member"
    assert out["SELL_MEMBER"] == "false:not_boss"
    assert out["HIRE_MEMBER"] == "false:not_boss"
    assert out["MEMBER_ISBOSS"] == FALSE, "普通成员的快照必须带 isBoss=false"
    assert out["SALES"] == "0"
    assert out["STOCK"] == "10"
    assert out["BAL"] == "0"
    assert out["WS"] == "1", "被拒绝的请求写库了"


# ══════════════════════════════════════════════════════════════════
# 5. 不可信 qty
# ══════════════════════════════════════════════════════════════════


def test_forged_qty_is_clamped_or_rejected_without_extra_writes():
    out = run("""
        __seedBasic()

        local estimate = IndustryUi.EstimateSale(boss(), 'mining_co', 999)
        __emit('EST_QTY', tostring(estimate and estimate.qty))
        __emit('EST_REV', tostring(estimate and estimate.revenue))
        __emit('EST_BLOCK', tostring(estimate and estimate.blocked))

        local ok, err, result = IndustryUi.Sell(boss(), 'mining_co', 999)
        __emit('OVER_OK', tostring(ok))
        __emit('OVER_ERR', tostring(err or 'nil'))
        __emit('OVER_QTY', tostring(result and result.qty))
        __emit('OVER_REQUESTED', tostring(result and result.requested_qty))
        __emit('OVER_STOCK', tostring(__stock('mining_co')))
        __emit('OVER_BAL', tostring(__balance('mining_co')))

        __seedBasic()

        local okNeg, errNeg = IndustryUi.Sell(boss(), 'mining_co', -5)
        local okText, errText = IndustryUi.Sell(boss(), 'mining_co', 'abc')
        local okFloat, errFloat = IndustryUi.Sell(boss(), 'mining_co', 1.5)
        __emit('NEG', tostring(okNeg) .. ':' .. tostring(errNeg))
        __emit('TEXT', tostring(okText) .. ':' .. tostring(errText))
        __emit('FLOAT', tostring(okFloat) .. ':' .. tostring(errFloat))
        __emit('BAD_SALES', tostring(__salesCount()))
        __emit('BAD_STOCK', tostring(__stock('mining_co')))
        __emit('BAD_BAL', tostring(__balance('mining_co')))
        __emit('BAD_QUOTA', tostring(__demandRow('iron_ore').quota_used))
    """)
    assert out["EST_QTY"] == "10", "EstimateSale 没有按 maxQty 夹紧"
    assert out["EST_REV"] == "500"
    assert out["EST_BLOCK"] == "stock"
    assert out["OVER_OK"] == TRUE
    assert out["OVER_ERR"] == NIL
    assert out["OVER_QTY"] == "10"
    assert out["OVER_REQUESTED"] == "999"
    assert out["OVER_STOCK"] == "0"
    assert out["OVER_BAL"] == "500"

    assert out["NEG"] == "false:bad_qty"
    assert out["TEXT"] == "false:bad_qty"
    assert out["FLOAT"] == "false:bad_qty"
    assert out["BAD_SALES"] == "0", "非法 qty 产生了卖单"
    assert out["BAD_STOCK"] == "10"
    assert out["BAD_BAL"] == "0"
    assert out["BAD_QUOTA"] == "0"


# ══════════════════════════════════════════════════════════════════
# 6. 前端上送价格/倍率/收益 → 忽略
# ══════════════════════════════════════════════════════════════════


def test_client_supplied_price_fields_are_ignored():
    out = run("""
        __seedBasic()
        __globalMultiplier = 1.0
        __activityHeat = 1.0

        local ok1, err1, forged = IndustryUi.Sell(boss(), 'mining_co', 2, {
            price = 1, unit_price = 1, revenue = 999999,
            multiplier = 999, quota_used = 0,
        })
        __emit('FORGED_OK', tostring(ok1))
        __emit('FORGED_ERR', tostring(err1 or 'nil'))
        __emit('FORGED_REV', tostring(forged and forged.revenue))
        __emit('FORGED_UNIT', tostring(forged and forged.unit_price))
        __emit('FORGED_BAL', tostring(__balance('mining_co')))
        __emit('FORGED_QUOTA', tostring(__demandRow('iron_ore').quota_used))

        __seedBasic()
        __globalMultiplier = 1.0
        __activityHeat = 1.0

        local ok2, err2, plain = IndustryUi.Sell(boss(), 'mining_co', 2)
        __emit('PLAIN_OK', tostring(ok2))
        __emit('PLAIN_ERR', tostring(err2 or 'nil'))
        __emit('PLAIN_REV', tostring(plain and plain.revenue))
        __emit('PLAIN_UNIT', tostring(plain and plain.unit_price))
        __emit('PLAIN_BAL', tostring(__balance('mining_co')))
        __emit('PLAIN_QUOTA', tostring(__demandRow('iron_ore').quota_used))
    """)
    assert out["FORGED_OK"] == TRUE
    assert out["FORGED_ERR"] == NIL
    assert out["PLAIN_OK"] == TRUE
    assert out["PLAIN_ERR"] == NIL
    assert out["FORGED_REV"] == "100"
    assert out["PLAIN_REV"] == "100"
    assert out["FORGED_UNIT"] == "50"
    assert out["PLAIN_UNIT"] == "50"
    assert out["FORGED_BAL"] == out["PLAIN_BAL"] == "100"
    assert out["FORGED_QUOTA"] == out["PLAIN_QUOTA"] == "2"


# ══════════════════════════════════════════════════════════════════
# 7. 手机 App 可见性（job + gang）
# ══════════════════════════════════════════════════════════════════


#: 两个手机 harness 共用的输出助手（io.write 的 key|value 协议）。
_EMIT_STUB = """function __emit(key, value)
  io.write(tostring(key) .. '|' .. tostring(value) .. string.char(10))
end
"""


#: 两个手机 harness 共用的玩家表。job / gang 各一个 Boss，source=2 是「无组织」对照。
_PLAYER_STUB = """    GetPlayer = function(source)
      if source == 1 then
        return { PlayerData = { job = { name = 'miner', label = '洛圣都矿业公司',
                 grade = { level = 4, name = 'Mine Owner' } } } }
      end
      if source == 2 then
        return { PlayerData = { job = { name = 'police', grade = { level = 4 } } } }
      end
      if source == 3 then
        return { PlayerData = { gang = { name = 'cartel', grade = { level = 4 } } } }
      end
      return nil
    end,
"""

def _run_phone_chunks(stub: str, mids: list[str], body: str) -> dict[str, str]:
    """拼装 custom-phone 注册表 + industry app 并执行。

    `phone_apps.lua` 以 `return PhoneApps` 结尾；拼进同一个 chunk 会让后面的代码不可达，
    所以 harness 里按 chunk 分隔，等价于 FiveM 的加载方式。两个手机 harness 共用这一段，
    避免同一份拼装逻辑抄两遍（Sonar 新代码重复率会因此超标）。
    """
    registry = PHONE_REGISTRY.read_text(encoding="utf-8").rsplit("return PhoneApps", 1)[0]
    script = "\n".join(
        [stub, registry, *mids, PHONE_APP.read_text(encoding="utf-8"), textwrap.dedent(body)]
    )
    return run_script(script)


def run_phone(body: str) -> dict[str, str]:
    """加载 custom-phone 注册表 + industry app，QBCore/exports 用最小桩。"""
    stub = """
_G.QBCore = {
  Functions = {
""" + _PLAYER_STUB + """  },
}
__calls = {}
_G.exports = {
  ['custom-industry'] = {
    CanAccessIndustry = function(_, source) return source == 1 or source == 3 end,
    GetIndustrySnapshot = function(_, source, orgId)
      return {
        orgLabel = '洛圣都矿业公司', gradeName = 'Mine Owner', isBoss = true, balance = 100,
        producedUnits = 7,
        facility = { label = '矿业设施', level = 1, workstations = 2, workstationCap = 10,
                     stock = 3, stockCap = 540 },
        demand = { unitPrice = 50, globalTotal = 10, globalUsed = 5, globalRemaining = 5,
                   orgCap = 5, orgUsed = 0, orgRemaining = 5 },
        sellable = { maxQty = 3, blocked = nil },
      }
    end,
    EstimateIndustrySale = function(_, source, orgId, qty)
      __calls[#__calls + 1] = 'estimate'
      return { ok = true, qty = tonumber(qty) or 1, unitPrice = 50, revenue = 50,
               blocked = nil, maxQty = 3 }
    end,
    SellIndustryStock = function(_, source, orgId, qty, params)
      __calls[#__calls + 1] = 'sell'
      return true, nil, { qty = tonumber(qty) or 1, revenue = 50, unit_price = 50 }
    end,
    HireIndustryWorkstation = function(_, source, orgId)
      __calls[#__calls + 1] = 'hire'
      __hireArgs = { source = source, orgId = orgId }
      return true, nil, 67500, 3
    end,
    BuildIndustryFacility = function(_, source, orgId, facilityType)
      __calls[#__calls + 1] = 'build'
      __buildArgs = { source = source, orgId = orgId, facilityType = facilityType }
      if __buildErr then return false, __buildErr end
      return true, nil, 50000
    end,
    WithdrawIndustryFunds = function(_, source, orgId, amount)
      __calls[#__calls + 1] = 'withdraw'
      __withdrawArgs = { source = source, orgId = orgId, amount = amount }
      if __withdrawErr then return false, __withdrawErr end
      local value = tonumber(amount) or 0
      return true, nil, {
        amount = value,
        net = math.floor(value * 0.8),
        tax = math.floor(value * 0.2),
        result = 'ok',
      }
    end,
  },
}
function Money(value) return tostring(value) end
function GetResourceState(name) return name == 'custom-industry' and 'started' or 'missing' end
function __emit(key, value)
  io.write(tostring(key) .. '|' .. tostring(value) .. string.char(10))
end
"""
    # phone_apps.lua 以 `return PhoneApps` 结尾；拼进同一个 chunk 会让后面的
    # adapter 不可达。harness 里把它当独立文件：按 chunk 分隔，等价于 FiveM 的加载。
    return _run_phone_chunks(stub, [], body)


def run_phone_with_real_access(body: str) -> dict[str, str]:
    """同一 Lua state 里加载真实 config + IndustryAccess + IndustryUi，再装手机注册表。

    与 run_phone 的区别：`CanAccessIndustry` 不是桩，而是 ui.lua 注册的真实函数，
    因此这条用例覆盖「手机可见性 → IndustryAccess.OrgMembership → Config.OrgWhitelist」
    整条链，而不是只验证注册表调用了某个回调。
    """
    stub = """
GetConvar = function(name, default)
  if name == 'industry_enable' then return 'true' end
  return default
end
__industryExports = {}
local coreObject = {
  Functions = {
""" + _PLAYER_STUB + """  },
}
_G.QBCore = coreObject
exports = setmetatable({}, {
  __index = function(_, resource)
    if resource == 'qb-core' then return { GetCoreObject = function() return coreObject end } end
    if resource == 'custom-industry' then return __industryExports end
    return nil
  end,
  __call = function(_, name, fn) __industryExports[name] = fn end,
})
function Money(value) return tostring(value) end
function GetResourceState(name) return 'started' end
function __emit(key, value)
  io.write(tostring(key) .. '|' .. tostring(value) .. string.char(10))
end
"""
    # 模拟 FiveM 导出调用把 self 吃掉：adapter 用 `exports['x']:Fn(src)`。
    wrap = (
        "local realCanAccess = __industryExports.CanAccessIndustry\n"
        "__industryExports.CanAccessIndustry = function(_, source) return realCanAccess(source) end\n"
    )
    return _run_phone_chunks(
        stub,
        [
            CONFIG_SRC.read_text(encoding="utf-8"),
            ORG_ID_SRC.read_text(encoding="utf-8"),
            ACCESS_SRC.read_text(encoding="utf-8"),
            UI_SRC.read_text(encoding="utf-8"),
            # wrap 必须排在 ui.lua 之后：它要拿到真实的 CanAccessIndustry 再包一层。
            wrap,
        ],
        body,
    )


def test_phone_app_is_visible_only_to_org_members():
    out = run_phone_with_real_access("""
        local function has(apps, id)
            for _, app in ipairs(apps) do
                if app.id == id then return true end
            end
            return false
        end
        __emit('MINER', tostring(has(PhoneApps.ForPlayer(1), 'industry')))
        __emit('POLICE', tostring(has(PhoneApps.ForPlayer(2), 'industry')))
        __emit('CARTEL', tostring(has(PhoneApps.ForPlayer(3), 'industry')))

        local ok, err = PhoneApps.Query(2, 'industry', 'snapshot', {})
        __emit('NON_MEMBER_QUERY', tostring(ok) .. ':' .. tostring(err))
    """)
    assert out["MINER"] == TRUE, "miner（job 型组织）成员看不到 industry 瓦片"
    assert out["POLICE"] == FALSE, "非组织成员拿到了 industry 瓦片"
    assert out["CARTEL"] == TRUE, "cartel（gang 型组织）成员看不到 industry 瓦片"
    assert out["NON_MEMBER_QUERY"] == "false:app_forbidden"


# ══════════════════════════════════════════════════════════════════
# 8. 手机适配层：快照投影 + 先 estimate 再 sell
# ══════════════════════════════════════════════════════════════════


def test_phone_snapshot_projection_and_sell_calls_estimate_first():
    out = run_phone("""
        local ok, data = PhoneApps.Query(1, 'industry', 'snapshot', {})
        __emit('SNAP_OK', tostring(ok))
        __emit('ROW_STOCK', tostring(data and data.rows and data.rows[1] and data.rows[1]['库存']))
        __emit('ROW_QUOTA', tostring(data and data.rows and data.rows[1] and data.rows[1]['配额']))
        __emit('RAW_BAL', tostring(data and data.snapshot and data.snapshot.balance))

        local okSell, result = PhoneApps.Action(1, 'industry', 'sell', { qty = 2 })
        __emit('SELL_OK', tostring(okSell))
        __emit('SELL_QTY', tostring(result and result.qty))
        __emit('CALLS', table.concat(__calls, ','))
    """)
    assert out["SNAP_OK"] == TRUE, f"{out}"
    assert out["ROW_STOCK"] == "3 / 540"
    assert out["ROW_QUOTA"] == "全服剩 5 / 10 · 本组织剩 5 / 5"
    assert out["RAW_BAL"] == "100", "手机查询必须把原始快照一起给专用皮肤"
    assert out["SELL_OK"] == TRUE
    assert out["SELL_QTY"] == "2"
    assert out["CALLS"] == "estimate,sell", "卖单必须先 EstimateSale 再 SellIndustryStock"


# ══════════════════════════════════════════════════════════════════
# 9. job / gang 两种组织走向同一套判定
# ══════════════════════════════════════════════════════════════════


def test_gang_org_uses_same_snapshot_and_access_rules():
    out = run("""
        __reset()
        __seedOrg('cartel', 250)
        __seedFacilityRow('cartel', 5, { workstations = 1, produced_units = 9 })
        __seedDemand('iron_ore', 20, 0)

        local snap, err = IndustryUi.Snapshot(gangBoss(), 'cartel')
        __emit('OK', tostring(snap ~= nil))
        __emit('ERR', tostring(err or 'nil'))
        __emitSnapshotIdentity(snap)
        __emit('MAXQTY', tostring(snap and snap.sellable and snap.sellable.maxQty))
        __emit('PRODUCED', tostring(snap and snap.producedUnits))

        -- 用 job 型组织的 orgId 调 gang 玩家 → not_member（orgId 不可信）
        local cross, crossErr = IndustryUi.Snapshot(gangBoss(), 'mining_co')
        __emit('CROSS', tostring(cross) .. ':' .. tostring(crossErr))
    """)
    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"{out}"
    assert out["ORG"] == "卡特尔"
    assert out["GRADE"] == "Boss"
    assert out["ISBOSS"] == TRUE
    assert out["BAL"] == "250"
    assert out["MAXQTY"] == "5"
    assert out["PRODUCED"] == "9"
    assert out["CROSS"] == "nil:not_member"


# ══════════════════════════════════════════════════════════════════
# 10. industry_enable=false：整套 UI 入口都返回 disabled
# ══════════════════════════════════════════════════════════════════


def test_disabled_industry_returns_disabled_and_never_writes():
    out = run("""
        __reset()
        __seedOrg('mining_co', 1000)
        __seedFacilityRow('mining_co', 10, { workstations = 1 })
        __seedDemand('iron_ore', 20, 0)

        local snap, snapErr = IndustryUi.Snapshot(boss(), 'mining_co')
        local estimate, estimateErr = IndustryUi.EstimateSale(boss(), 'mining_co', 1)
        local okSell, sellErr = IndustryUi.Sell(boss(), 'mining_co', 1)
        local okHire, hireErr = IndustryUi.HireWorkstation(boss(), 'mining_co')
        __emit('SNAP', tostring(snap) .. ':' .. tostring(snapErr))
        __emit('ESTIMATE', tostring(estimate) .. ':' .. tostring(estimateErr))
        __emit('SELL', tostring(okSell) .. ':' .. tostring(sellErr))
        __emit('HIRE', tostring(okHire) .. ':' .. tostring(hireErr))
        __emit('CAN_ACCESS', tostring(IndustryUi.CanAccess(boss())))
        __emitWriteState()
    """, convars={"industry_enable": "false"})
    assert out["SNAP"] == "nil:disabled"
    assert out["ESTIMATE"] == "nil:disabled"
    assert out["SELL"] == "false:disabled"
    assert out["HIRE"] == "false:disabled"
    assert out["CAN_ACCESS"] == FALSE
    assert out["SALES"] == "0"
    assert out["STOCK"] == "10"
    assert out["BAL"] == "1000"
    assert out["WS"] == "1", "关闭状态下写库了"


# ══════════════════════════════════════════════════════════════════
# 11. 接线：manifest 全加载后 callback / export 都存在
# ══════════════════════════════════════════════════════════════════


def test_ui_wiring_registers_callbacks_and_exports():
    out = run_wiring(False)
    callbacks = set(filter(None, out["CALLBACKS"].split(",")))
    exports = set(filter(None, out["EXPORTS"].split(",")))
    assert callbacks == {
        "industry:server:uiState",
        "industry:server:snapshot",
        "industry:server:estimate",
        "industry:server:sell",
        "industry:server:hire",
        "industry:server:canOpenOrgMenu",
    }, f"callback 注册面变了：{sorted(callbacks)}"
    assert exports == {
        "CanAccessIndustry",
        "GetIndustrySnapshot",
        "EstimateIndustrySale",
        "SellIndustryStock",
        "HireIndustryWorkstation",
        "DepositIndustryFunds",   # #430：手机存款入口
        "WithdrawIndustryFunds",
        "BuildIndustryFacility",
    }, f"export 注册面变了：{sorted(exports)}"
    # S5 只加 callback/export，不新增服务端事件或线程。
    assert out["QBCORE_COUNT"] == "7"
    assert out["EVENTS"] == "1"
    assert out["THREADS"] == "1"
    assert out["HAS_GLOBAL"] == FALSE

    manifest = MANIFEST.read_text(encoding="utf-8")
    assert "server/ui.lua" in manifest, "ui.lua 没进 server_scripts"
    assert "client/main.lua" in manifest, "client/main.lua 没进清单"
    assert "server_only" not in manifest, "client_scripts 与 server_only 'yes' 冲突"

    phone_manifest = PHONE_MANIFEST.read_text(encoding="utf-8")
    assert "server/apps/industry.lua" in phone_manifest
    assert phone_manifest.index("server/apps/industry.lua") < phone_manifest.index("server/main.lua")


def test_ui_layer_boss_guard_short_circuits_before_the_sales_layer():
    """UI 层的 Boss 复验必须**自己**挡住，而不是靠 S4 内层兜底。

    S4 的 `SellForPlayer` 也会复验 Boss，所以「删掉 UI 层这一句」在行为用例里看不出来——
    但那样就少了一层防御，且安全审查时无法证明这一段真的执行过。这里用桩把内层替换掉，
    断言非 Boss 根本到不了内层，而 Boss 能到。
    """
    out = run("""
        __seedBasic({ workstations = 1 })

        local reached = 0
        local realSell = IndustrySales.SellForPlayer
        IndustrySales.SellForPlayer = function(...) reached = reached + 1; return true end

        local ok1, err1 = IndustryUi.Sell(member(), 'mining_co', 1)
        __emit('MEMBER_SELL', tostring(ok1) .. ':' .. tostring(err1))
        __emit('MEMBER_REACHED', tostring(reached))

        reached = 0
        IndustryUi.Sell(boss(), 'mining_co', 1)
        __emit('BOSS_REACHED', tostring(reached))

        IndustrySales.SellForPlayer = realSell
    """)
    assert out["MEMBER_SELL"] == "false:not_boss"
    assert out["MEMBER_REACHED"] == "0", "非 Boss 的请求到达了销售层：UI 层的 Boss 复验没有短路"
    assert out["BOSS_REACHED"] == "1", "Boss 的请求应该到达销售层（正向对照）"


def test_disabled_resource_still_answers_the_ui_probe():
    """`industry_enable=false` 时也必须能回答「产业开没开」。

    否则客户端一启动就问 `industry:server:uiState`，服务端没有这个回调，
    qb-core 会打 `SCRIPT ERROR: Execution of function reference in script host failed`
    —— 每个玩家每次上线一条，而且是在**支持配置**下出现的噪音。
    关闸分支只允许注册这一个回调，其余命令 / 导出 / 事件一个都不能有。
    """
    # 关闸分支里有顶层的 `return`。这些文件是被拼成**一个 chunk** 执行的，
    # 顶层 return 会结束整个 chunk —— 后面的 emit 全被跳过（接线用例在启用分支下才碰不到这问题）。
    # 所以整段包进 pcall：return 只退出这个函数，统计照样打出来。
    out = run_wiring(enabled=False, pcall=True)

    assert out["LOAD_OK"] == "true:nil", f"关闸分支加载失败：{out.get('LOAD_OK')}"
    assert out["CALLBACKS"] == "industry:server:uiState", (
        f"关闸时只该留 uiState 回答器，实际：{out['CALLBACKS']}"
    )
    # 导出是在文件顶层注册的（不经 Register()），关闸时依然存在；它们内部各自判 enabled()，
    # 所以在关闭状态下调用只会拿到 disabled 错误码，不会真的读库或给钱。
    assert out["EXPORTS"] == (
        "CanAccessIndustry,GetIndustrySnapshot,EstimateIndustrySale,"
        "SellIndustryStock,HireIndustryWorkstation,DepositIndustryFunds,"
        "WithdrawIndustryFunds,BuildIndustryFacility"
    ), f"导出面变了：{out['EXPORTS']}"
    assert out["QBCORE_COUNT"] == "0", f"关闸时不该注册命令：{out}"
    assert out["NATIVE"] == "", f"关闸时不该注册原生命令：{out['NATIVE']}"
    assert out["THREADS"] == "0", f"关闸时不该有调度：{out['THREADS']}"


# ══════════════════════════════════════════════════════════════════
# 12. 配额双源对账（S6 前置，#364）
#
# 全服已用不能只信可变计数器：`quota_used` 可以被中途失败或被直接改库落下，
# `SUM(industry_sales.qty)` 才是不可篡改的真相。读取时取两者较大值，并把
# 计数器条件回填；单组织剩余再与全服剩余取 min，结构上排除「全服剩 0、本组织还有额度」。
# ══════════════════════════════════════════════════════════════════


def test_snapshot_uses_sales_sum_when_counter_is_behind():
    """计数器被置 0、流水 5、total=20 → 全服剩 15（不是 20），本组织剩 5。"""
    out = run("""
        __seedBasic({ total = 20, used = 0 })
        __seedSale('mining_co', 'iron_ore', 5)

        local snap, err = IndustryUi.Snapshot(boss(), 'mining_co')
        __emit('OK', tostring(snap ~= nil))
        __emit('ERR', tostring(err or 'nil'))
        __emit('GUSED', tostring(snap and snap.demand.globalUsed))
        __emit('GREM', tostring(snap and snap.demand.globalRemaining))
        __emit('ORGUSED', tostring(snap and snap.demand.orgUsed))
        __emit('OREM', tostring(snap and snap.demand.orgRemaining))
        __emit('MAXQTY', tostring(snap and snap.sellable.maxQty))
        __emit('QUOTA', tostring(__demandRow('iron_ore').quota_used))
        __emit('DRIFT_AUDITS', tostring(__auditCount('quota_drift')))
    """)
    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"Snapshot 失败：{out}"
    assert out["GUSED"] == "5", "全服已用没有取计数器与流水合计的较大值"
    assert out["GREM"] == "15", "旧实现会给 20：计数器欠账时必须用流水合计"
    assert out["ORGUSED"] == "5"
    assert out["OREM"] == "5"
    assert out["MAXQTY"] == "5", "maxQty 必须落到流水算出的全服剩余"
    assert out["QUOTA"] == "5", "读路径没有把计数器对账回流水合计"
    assert out["DRIFT_AUDITS"] == "1"


def test_org_remaining_is_capped_by_global_remaining():
    """流水 20 / total 20 / cap 10：全服耗尽时本组织也不许还有额度。"""
    out = run("""
        __seedBasic({ total = 20, used = 0 })
        __seedSale('mining_co', 'iron_ore', 5)
        __seedSale('cartel', 'iron_ore', 15)

        local snap, err = IndustryUi.Snapshot(boss(), 'mining_co')
        __emit('OK', tostring(snap ~= nil))
        __emit('ERR', tostring(err or 'nil'))
        __emit('GREM', tostring(snap and snap.demand.globalRemaining))
        __emit('ORGUSED', tostring(snap and snap.demand.orgUsed))
        __emit('OREM', tostring(snap and snap.demand.orgRemaining))
        __emit('MAXQTY', tostring(snap and snap.sellable.maxQty))
        __emit('BLOCK', tostring(snap and snap.sellable.blocked))
    """)
    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"Snapshot 失败：{out}"
    assert out["GREM"] == "0", "全服已用必须等于流水合计 20"
    assert out["ORGUSED"] == "5"
    assert out["OREM"] == "0", "全服剩 0 时本组织剩余必须也是 0（旧实现会给 5）"
    assert out["MAXQTY"] == "0"
    assert out["BLOCK"] in ("org_cap", "demand"), f"全服耗尽时 blocked 原因异常：{out}"


def test_drift_reconciliation_writes_one_numeric_audit_and_is_idempotent():
    """quota_used 落后流水 → 条件回填 + 一条 quota_drift；重复读不再写。"""
    out = run("""
        __seedBasic({ total = 20, used = 0 })
        __seedSale('mining_co', 'iron_ore', 5)

        local info1 = IndustrySales.Inspect('mining_co', 'iron_ore')
        local quota1 = __demandRow('iron_ore').quota_used
        local audits1 = __auditCount('quota_drift')
        local payload = __auditPayload('quota_drift')

        local info2 = IndustrySales.Inspect('mining_co', 'iron_ore')
        local quota2 = __demandRow('iron_ore').quota_used
        local audits2 = __auditCount('quota_drift')

        __emit('USED1', tostring(info1 and info1.demand.used))
        __emit('QUOTA1', tostring(quota1))
        __emit('AUDITS1', tostring(audits1))
        __emit('PAYLOAD', tostring(payload))
        __emit('USED2', tostring(info2 and info2.demand.used))
        __emit('QUOTA2', tostring(quota2))
        __emit('AUDITS2', tostring(audits2))
        __emit('RECONCILE_UPDATES', tostring(__sqlUpdateCount(
            'UPDATE industry_demand SET quota_used = ?')))
    """)
    assert out["USED1"] == "5"
    assert out["QUOTA1"] == "5", "读路径没有按流水回填计数器"
    assert out["AUDITS1"] == "1", "漂移必须恰好写一条 quota_drift 审计"
    assert out["PAYLOAD"] == (
        '{"cycle_no":0,"quota_total":20,"quota_used":0,"sales_sum":5}'
    ), f"审计 payload 必须只放数字：{out['PAYLOAD']}"
    assert out["USED2"] == "5"
    assert out["QUOTA2"] == "5"
    assert out["AUDITS2"] == "1", "重复读重复写了审计"
    assert out["RECONCILE_UPDATES"] == "1", "幂等对账只应执行一次条件 UPDATE"


def test_normal_sale_adds_no_reconcile_update_or_drift_audit():
    """无漂移的正常卖单：只写一条 industry.sale，不触发对账 UPDATE。"""
    out = run("""
        __seedBasic({ total = 20, used = 0 })

        local ok, err = IndustryUi.Sell(boss(), 'mining_co', 2)
        __emitWriteState()
        __emit('OK', tostring(ok))
        __emit('ERR', tostring(err or 'nil'))
        __emit('QUOTA', tostring(__demandRow('iron_ore').quota_used))
        __emit('SALE_AUDITS', tostring(__auditCount('industry.sale')))
        __emit('DRIFT_AUDITS', tostring(__auditCount('quota_drift')))
        __emit('RECONCILE_UPDATES', tostring(__sqlUpdateCount(
            'UPDATE industry_demand SET quota_used = ?')))
        __emit('QUOTA_CAS', tostring(__sqlUpdateCount(
            'UPDATE industry_demand SET quota_used = quota_used + ?')))
    """)
    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"正常卖单失败：{out}"
    assert out["SALES"] == "1"
    assert out["STOCK"] == "8"
    assert out["BAL"] == "100"
    assert out["QUOTA"] == "2"
    assert out["SALE_AUDITS"] == "1"
    assert out["DRIFT_AUDITS"] == "0", f"正常卖单写了漂移审计：{out}"
    assert out["RECONCILE_UPDATES"] == "0", "正常卖单多了一次对账 UPDATE"
    assert out["QUOTA_CAS"] == "1", "配额 CAS 必须仍然只有一条"


# ══════════════════════════════════════════════════════════════════
# 13. W1 手机动作入口：卖出 / 雇工位（#388）
#
# 手机侧不新增权限判定、不收金额/工位号：动作只把「自己的 orgId」交给
# custom-industry 的玩家侧入口，Boss 判定仍在 IndustryAccess.IsOrgBoss。
# ══════════════════════════════════════════════════════════════════


def test_hire_export_reuses_the_gated_player_entry():
    """HireIndustryWorkstation 必须是 ui.lua 既有玩家侧入口的导出，不是第二份判定。"""
    src = UI_SRC.read_text(encoding="utf-8")
    assert "exports('HireIndustryWorkstation', IndustryUi.HireWorkstation)" in src
    assert "function IndustryUi.HireWorkstation" in src
    # 导出本身不再复制 Boss 判定；判定只在 HireWorkstation 里出现一次。
    export_block = src[src.index("exports('HireIndustryWorkstation'"):]
    assert "IsOrgBoss" not in export_block.split("\n", 1)[0]


def test_phone_hire_forwards_only_org_id_and_returns_server_cost():
    """客户端塞的 cost/workstations/amount 不能进导出；结果只认服务端返回值。"""
    out = run_phone("""
        local ok, result = PhoneApps.Action(1, 'industry', 'hire', {
            orgId = 'mining_co', cost = 1, workstations = 999, amount = 1,
        })
        __emit('OK', tostring(ok))
        __emit('COST', tostring(result and result.cost))
        __emit('WS', tostring(result and result.workstations))
        __emit('CALLS', table.concat(__calls, ','))
        __emit('ARG_ORG', tostring(__hireArgs and __hireArgs.orgId))
        __emit('ARG_SRC', tostring(__hireArgs and __hireArgs.source))
    """)
    assert out["OK"] == TRUE, f"{out}"
    assert out["COST"] == "67500", "手机动作必须回服务端算出的成本"
    assert out["WS"] == "3", "手机动作必须回服务端算出的工位数"
    assert out["CALLS"] == "hire"
    assert out["ARG_ORG"] == "mining_co"
    assert out["ARG_SRC"] == "1"


def test_phone_actions_forward_not_boss_from_the_server():
    """服务端拒绝码必须原样穿过手机动作层（不能被折叠成 action_rejected）。"""
    out = run_phone("""
        local industry = exports['custom-industry']
        industry.SellIndustryStock = function() return false, 'not_boss' end
        industry.HireIndustryWorkstation = function() return false, 'not_boss' end

        local okSell, sellErr = PhoneApps.Action(1, 'industry', 'sell', { qty = 2 })
        local okHire, hireErr = PhoneApps.Action(1, 'industry', 'hire', { orgId = 'mining_co' })
        __emit('SELL', tostring(okSell) .. ':' .. tostring(sellErr))
        __emit('HIRE', tostring(okHire) .. ':' .. tostring(hireErr))
    """)
    assert out["SELL"] == "false:not_boss"
    assert out["HIRE"] == "false:not_boss"


def test_phone_hire_against_real_ui_pays_once_and_rejects_non_boss():
    """真实链路：Boss 雇工位扣一次款、工位 +1；成员 / 越权 orgId 零写入。"""
    out = run_ui_phone("""
        __seedBasic({ balance = 100000, workstations = 1 })

        local okBoss, hire = PhoneApps.Action(1, 'industry', 'hire', { orgId = 'mining_co' })
        __emit('BOSS_OK', tostring(okBoss))
        __emit('BOSS_COST', tostring(hire and hire.cost))
        __emit('BOSS_WS', tostring(hire and hire.workstations))
        __emit('WS_AFTER_BOSS', tostring(__facilityRows['mining_co'].workstations))
        __emit('BAL_AFTER_BOSS', tostring(__balance('mining_co')))

        local okMember, memberErr = PhoneApps.Action(4, 'industry', 'hire', { orgId = 'mining_co' })
        local okForged, forgedErr = PhoneApps.Action(1, 'industry', 'hire', { orgId = 'cartel' })
        __emit('MEMBER', tostring(okMember) .. ':' .. tostring(memberErr))
        __emit('FORGED_ORG', tostring(okForged) .. ':' .. tostring(forgedErr))
        __emit('WS_FINAL', tostring(__facilityRows['mining_co'].workstations))
        __emit('BAL_FINAL', tostring(__balance('mining_co')))
    """)
    assert out["BOSS_OK"] == TRUE, f"{out}"
    assert out["BOSS_COST"] == "67500"
    assert out["BOSS_WS"] == "2"
    assert out["WS_AFTER_BOSS"] == "2"
    assert out["BAL_AFTER_BOSS"] == "32500", "雇工位必须只扣一次 67500"
    assert out["MEMBER"] == "false:not_boss", "普通成员伪造 hire 必须被服务端拒绝"
    assert out["FORGED_ORG"] == "false:not_member", "orgId 不是自己的组织时必须拒绝"
    assert out["WS_FINAL"] == "2", "被拒绝的 hire 写库了"
    assert out["BAL_FINAL"] == "32500", "被拒绝的 hire 扣钱了"


def test_phone_sell_against_real_ui_writes_one_sale_and_one_ledger_row():
    """真实链路：Boss 卖 5 件 → industry_sales 与 org_ledger 各一行。"""
    out = run_ui_phone("""
        __seedBasic({ balance = 0, stock = 10, workstations = 1 })
        __seedDemand('iron_ore', 20, 0)
        __emit('LEDGER_BEFORE', tostring(#__ledger))
        __emit('SALES_BEFORE', tostring(__salesCount()))

        local ok, result = PhoneApps.Action(1, 'industry', 'sell', {
            orgId = 'mining_co', qty = 5,
        })
        __emit('OK', tostring(ok))
        __emit('QTY', tostring(result and result.qty))
        __emit('REV', tostring(result and result.revenue))
        __emit('LEDGER_AFTER', tostring(#__ledger))
        __emit('SALES_AFTER', tostring(__salesCount()))
        __emit('STOCK_AFTER', tostring(__stock('mining_co')))
        __emit('BAL_AFTER', tostring(__balance('mining_co')))
    """)
    assert out["OK"] == TRUE, f"{out}"
    assert out["QTY"] == "5"
    assert out["REV"] == "250"
    assert out["LEDGER_BEFORE"] == "0"
    assert out["SALES_BEFORE"] == "0"
    assert out["LEDGER_AFTER"] == "1", "卖出必须在 org_ledger 恰好写一行"
    assert out["SALES_AFTER"] == "1", "卖出必须在 industry_sales 恰好写一行"
    assert out["STOCK_AFTER"] == "5"
    assert out["BAL_AFTER"] == "250"


def test_phone_member_forged_sell_returns_not_boss_without_writes():
    """成员伪造 sell：estimate 只读可通过，写路径必须被 not_boss 挡住。"""
    out = run_ui_phone("""
        __seedBasic({ stock = 10, workstations = 1 })
        __seedDemand('iron_ore', 20, 0)

        local ok, err = PhoneApps.Action(4, 'industry', 'sell', {
            orgId = 'mining_co', qty = 5,
        })
        __emit('SELL', tostring(ok) .. ':' .. tostring(err))
        __emit('SALES', tostring(__salesCount()))
        __emit('STOCK', tostring(__stock('mining_co')))
        __emit('BAL', tostring(__balance('mining_co')))
        __emit('QUOTA', tostring(__demandRow('iron_ore').quota_used))
    """)
    assert out["SELL"] == "false:not_boss", "普通成员的伪造卖单没有被拒绝"
    assert out["SALES"] == "0"
    assert out["STOCK"] == "10"
    assert out["BAL"] == "0"
    assert out["QUOTA"] == "0", "被拒绝的卖单占了配额"


# ══════════════════════════════════════════════════════════════════
# 14. P5（#418）提现：快照只读字段 + 跨资源导出 + 手机动作
#
# 规则只在 Treasury.WithdrawForPlayer；导出与命令只是入口。这里钉住：
#   * 快照的 treasury 三字段来自配置/流水（不参与判定）；
#   * 导出与命令同一组金额断言（税 20% 销毁、周额度超额拒绝）；
#   * 导出拒绝非 Boss / 非正整数；
#   * 同组织在途提现串行化（withdraw_busy）；
#   * 手机动作只转发 orgId + amount，错误码原样穿过。
# ══════════════════════════════════════════════════════════════════


def test_snapshot_exposes_read_only_withdraw_quota():
    """treasury = { weeklyQuota, withdrawnThisWeek, taxRate } 来自配置 + 流水。"""
    out = run(WITHDRAW_UI_PRELUDE + r"""
        __reset()
        __seedOrg('mining_co', 50000)
        -- 本周已提 15,000 的两条流水（-delta 合计 = 额度已用）。
        Treasury.Withdraw('mining_co', 10000, 'withdraw', { ref = 'seed-w1' })
        Treasury.Withdraw('mining_co', 5000, 'withdraw', { ref = 'seed-w2' })

        local snap, err = IndustryUi.Snapshot(boss(), 'mining_co')
        __emit('OK', tostring(snap ~= nil))
        __emit('ERR', tostring(err or 'nil'))
        __emit('QUOTA', tostring(snap and snap.treasury and snap.treasury.weeklyQuota))
        __emit('WITHDRAWN', tostring(snap and snap.treasury and snap.treasury.withdrawnThisWeek))
        __emit('RATE', tostring(snap and snap.treasury and snap.treasury.taxRate))
        __emit('BAL', tostring(snap and snap.balance))
        __emit('BUILT', tostring(snap and snap.facility and snap.facility.built))
        __emit('SALES', tostring(__salesCount()))
    """)

    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"快照失败：{out}"
    assert out["QUOTA"] == "25000", "周额度必须来自 config/cycle.lua"
    assert out["WITHDRAWN"] == "15000", "本周已提必须从 org_ledger 的 -delta 派生"
    assert out["RATE"] == "0.2", "税率必须来自 config/cycle.lua"
    assert out["BAL"] == "35000"
    assert out["BUILT"] == FALSE, "未建厂也必须能读到 treasury 字段"
    assert out["SALES"] == "0"


def test_withdraw_export_burns_tax_and_enforces_weekly_quota():
    """导出与命令同一组断言：25,000 → 银行 +20,000 / 金库 −25,000 / 税 5,000。"""
    out = run(WITHDRAW_UI_PRELUDE + r"""
        __reset()
        __seedOrg('mining_co', 50000)
        local bank = { total = 0 }
        local Player = __withdrawBoss(bank)

        local ok1, err1, info1 =
            __exportFns.WithdrawIndustryFunds(Player, 'mining_co', 25000)
        local payload1 = __lastAuditPayload('treasury.withdraw')
        __emit('OK1', tostring(ok1))
        __emit('ERR1', tostring(err1 or 'nil'))
        __emit('BANK1', tostring(bank.total))
        __emit('BAL1', tostring(__balance('mining_co')))
        __emit('LEDGER1', tostring(__ledgerCount()))
        __emit('DELTA1', tostring(__ledger[1] and __ledger[1].delta))
        __emit('PAYLOAD1', tostring(payload1))
        __emit('NET1', tostring(info1 and info1.net))
        __emit('TAX1', tostring(info1 and info1.tax))

        local ok2, err2 = __exportFns.WithdrawIndustryFunds(Player, 'mining_co', 25000)
        local payload2 = __lastAuditPayload('treasury.withdraw')
        __emit('OK2', tostring(ok2))
        __emit('ERR2', tostring(err2 or 'nil'))
        __emit('BANK2', tostring(bank.total))
        __emit('BAL2', tostring(__balance('mining_co')))
        __emit('LEDGER2', tostring(__ledgerCount()))
        __emit('REJECTED', tostring(payload2
            and payload2:find('weekly_quota_exceeded', 1, true) ~= nil))
    """)

    assert out["OK1"] == TRUE, f"导出提现失败：{out}"
    assert out["ERR1"] == NIL
    assert out["BANK1"] == "20000", "导出没有按 20% 税只把净值打进银行"
    assert out["BAL1"] == "25000", "金库没有按全额扣 25,000"
    assert out["LEDGER1"] == "1", "提现应恰好一条流水"
    assert out["DELTA1"] == "-25000", "流水 delta 必须是税前全额"
    assert '"result":"ok"' in out["PAYLOAD1"], out["PAYLOAD1"]
    assert '"tax_burned":5000' in out["PAYLOAD1"], out["PAYLOAD1"]
    assert '"net":20000' in out["PAYLOAD1"], out["PAYLOAD1"]
    assert out["NET1"] == "20000", "info 没有回净值"
    assert out["TAX1"] == "5000", "info 没有回税额"

    assert out["OK2"] == FALSE
    assert out["ERR2"] == "weekly_quota_exceeded", (
        f"导出超额没有返回 weekly_quota_exceeded：{out['ERR2']}"
    )
    assert out["BANK2"] == "20000", "被额度拒绝的导出提现动了个人银行"
    assert out["BAL2"] == "25000", "被额度拒绝的导出提现动了金库"
    assert out["LEDGER2"] == "1", "被额度拒绝的导出提现写了流水"
    assert out["REJECTED"] == TRUE


def test_withdraw_export_rejects_non_boss_and_bad_amounts():
    out = run(WITHDRAW_UI_PRELUDE + r"""
        __reset()
        __seedOrg('mining_co', 50000)
        local bank = { total = 0 }
        local Player = __withdrawBoss(bank)

        local okMember, errMember =
            __exportFns.WithdrawIndustryFunds(member(), 'mining_co', 1000)
        local okOut, errOut =
            __exportFns.WithdrawIndustryFunds(outsider(), 'mining_co', 1000)
        __emit('MEMBER', tostring(okMember) .. ':' .. tostring(errMember))
        __emit('OUTSIDER', tostring(okOut) .. ':' .. tostring(errOut))

        local codes = {}
        for _, bad in ipairs({ 0, -5, 1.5 }) do
            local ok, err = __exportFns.WithdrawIndustryFunds(Player, 'mining_co', bad)
            codes[#codes + 1] = tostring(ok) .. ':' .. tostring(err)
        end
        local okText, errText =
            __exportFns.WithdrawIndustryFunds(Player, 'mining_co', 'abc')
        codes[#codes + 1] = tostring(okText) .. ':' .. tostring(errText)
        __emit('AMOUNTS', table.concat(codes, ','))
        __emit('BANK', tostring(bank.total))
        __emit('BAL', tostring(__balance('mining_co')))
        __emit('LEDGER', tostring(__ledgerCount()))
    """)

    assert out["MEMBER"] == "false:not_boss"
    assert out["OUTSIDER"] == "false:not_boss", "非组织成员的导出提现没有被拒绝"
    assert out["AMOUNTS"] == ",".join(["false:bad_amount"] * 4), (
        f"非正整数金额必须统一返回 bad_amount：{out['AMOUNTS']}"
    )
    assert out["BANK"] == "0"
    assert out["BAL"] == "50000", "被拒绝的导出提现动了金库"
    assert out["LEDGER"] == "0", "被拒绝的导出提现写了流水"


def test_withdraw_export_serializes_in_flight_requests_per_org():
    """额度查询的 await 点插入第二个请求 → 必须拿到 withdraw_busy，钱只动一次。"""
    out = run(WITHDRAW_UI_PRELUDE + r"""
        __reset()
        __seedOrg('mining_co', 50000)
        local bank = { total = 0 }
        local Player = __withdrawBoss(bank)

        local inner = {}
        local baseSingle = MySQL.single.await
        local fired = false
        MySQL.single.await = function(sql, values)
            if sql:find('SUM(-delta)', 1, true) and not fired then
                fired = true
                inner.ok, inner.err =
                    __exportFns.WithdrawIndustryFunds(Player, 'mining_co', 1000)
            end
            return baseSingle(sql, values)
        end

        local ok, err = __exportFns.WithdrawIndustryFunds(Player, 'mining_co', 25000)
        __emit('INNER_FIRED', tostring(fired))
        __emit('OUTER', tostring(ok) .. ':' .. tostring(err or 'nil'))
        __emit('INNER', tostring(inner.ok) .. ':' .. tostring(inner.err))
        __emit('BANK', tostring(bank.total))
        __emit('LEDGER', tostring(__ledgerCount()))
        __emit('BAL', tostring(__balance('mining_co')))
    """)

    assert out["INNER_FIRED"] == TRUE, "交错点没有触发（用例没咬到串行化）"
    assert out["OUTER"] == "true:nil"
    assert out["INNER"] == "false:withdraw_busy", (
        f"同组织在途的第二个提现没有被串行化：{out['INNER']}"
    )
    assert out["BANK"] == "20000", "第二个请求也发了钱"
    assert out["LEDGER"] == "1", "第二个请求写了流水"
    assert out["BAL"] == "25000"


def test_phone_withdraw_forwards_only_org_id_and_amount():
    """手机动作只发 orgId + amount；净值/税只认服务端返回值。"""
    out = run_phone("""
        local ok, result = PhoneApps.Action(1, 'industry', 'withdraw', {
            orgId = 'mining_co', amount = 5000,
            price = 1, unit_price = 1, net = 999999, tax = 0, multiplier = 99,
        })
        __emit('OK', tostring(ok))
        __emit('AMOUNT', tostring(result and result.amount))
        __emit('NET', tostring(result and result.net))
        __emit('TAX', tostring(result and result.tax))
        __emit('CALLS', table.concat(__calls, ','))
        __emit('ARG_ORG', tostring(__withdrawArgs and __withdrawArgs.orgId))
        __emit('ARG_AMOUNT', tostring(__withdrawArgs and __withdrawArgs.amount))
        __emit('ARG_SRC', tostring(__withdrawArgs and __withdrawArgs.source))
    """)

    assert out["OK"] == TRUE, f"{out}"
    assert out["AMOUNT"] == "5000"
    assert out["NET"] == "4000", "手机层必须回服务端算出的净值（不能自己乘）"
    assert out["TAX"] == "1000"
    assert out["CALLS"] == "withdraw"
    assert out["ARG_ORG"] == "mining_co"
    assert out["ARG_AMOUNT"] == "5000", "amount 必须原样转发给导出"
    assert out["ARG_SRC"] == "1"


def test_phone_withdraw_forwards_server_error_codes():
    out = run_phone("""
        __withdrawErr = 'weekly_quota_exceeded'
        local ok1, err1 = PhoneApps.Action(1, 'industry', 'withdraw', {
            orgId = 'mining_co', amount = 25000,
        })
        __withdrawErr = 'not_boss'
        local ok2, err2 = PhoneApps.Action(1, 'industry', 'withdraw', {
            orgId = 'mining_co', amount = 1000,
        })
        __emit('QUOTA', tostring(ok1) .. ':' .. tostring(err1))
        __emit('NOT_BOSS', tostring(ok2) .. ':' .. tostring(err2))
    """)

    assert out["QUOTA"] == "false:weekly_quota_exceeded", "额度错误码被手机层折叠了"
    assert out["NOT_BOSS"] == "false:not_boss", "Boss 错误码被手机层折叠了"


# ══════════════════════════════════════════════════════════════════
# 15. #427 手机建厂入口：未建厂快照 + BuildIndustryFacility 导出
#
# 规则仍然只有一处：Facility.Build（购置窗口 / 已建 / 扣款 / 回滚）。
# ui.lua 的导出只做 source → Player 解析与成员/Boss 复验；手机动作只转发
# orgId + facilityType。快照的 buildBlocked 是展示字段，写路径不复用它。
# ══════════════════════════════════════════════════════════════════


def test_unbuilt_snapshot_build_card_is_ready_when_purchasable_boss_funded():
    """用例 1：可购置 + Boss + 余额够 → built=false / buildCost / buildBlocked=nil。"""
    out = run("""
        __reset()
        __seedOrg('mining_co', 80000)

        local snap, err = IndustryUi.Snapshot(boss(), 'mining_co')
        __emit('OK', tostring(snap ~= nil))
        __emit('ERR', tostring(err or 'nil'))
        __emit('BUILT', tostring(snap and snap.facility and snap.facility.built))
        __emit('COST', tostring(snap and snap.facility and snap.facility.buildCost))
        __emit('BLOCK', tostring(snap and snap.facility and snap.facility.buildBlocked))
        __emit('DEMAND', tostring(snap and snap.demand))
        __emit('SELLABLE', tostring(snap and snap.sellable))
    """)
    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"快照失败：{out}"
    assert out["BUILT"] == FALSE, "未建厂必须显式给出 facility.built=false"
    assert out["COST"] == "50000", "buildCost 必须来自配置，不能由前端猜"
    assert out["BLOCK"] == NIL, "Boss + 余额够 + 可购置时不应有禁用原因"
    assert out["DEMAND"] == NIL
    assert out["SELLABLE"] == NIL


def test_unbuilt_snapshot_reports_purchases_closed_and_export_rejects():
    """用例 2：冬天（purchasable=false）→ buildBlocked=purchases_closed；导出也拒绝。"""
    out = run("""
        __reset()
        __seedOrg('mining_co', 80000)
        local realCurrent = IndustryCycle.Current
        IndustryCycle.Current = function()
            local state = realCurrent()
            state.purchasable = false
            state.phase = 'recession'
            state.label = '冬'
            return state
        end

        local snap, err = IndustryUi.Snapshot(boss(), 'mining_co')
        __emit('OK', tostring(snap ~= nil))
        __emit('ERR', tostring(err or 'nil'))
        __emit('BLOCK', tostring(snap and snap.facility and snap.facility.buildBlocked))

        local built, buildErr = __exportFns.BuildIndustryFacility(boss(), 'mining_co', 'mine')
        __emit('BUILD', tostring(built) .. ':' .. tostring(buildErr or 'nil'))
        __emit('ROWS', tostring(__facilityCount()))
        __emit('BAL', tostring(__balance('mining_co')))
    """)
    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"快照失败：{out}"
    assert out["BLOCK"] == "purchases_closed", "冬天必须由服务端给出 purchases_closed"
    assert out["BUILD"] == "false:purchases_closed"
    assert out["ROWS"] == "0"
    assert out["BAL"] == "80000", "关闭购置时不能扣款"


def test_build_export_rejects_non_boss_without_writes():
    """用例 3：非 Boss / 非成员 → 拒绝且无新行、金库不变。"""
    out = run("""
        __reset()
        __seedOrg('mining_co', 80000)

        local okMember, errMember =
            __exportFns.BuildIndustryFacility(member(), 'mining_co', 'mine')
        local okOut, errOut =
            __exportFns.BuildIndustryFacility(outsider(), 'mining_co', 'mine')
        __emit('MEMBER', tostring(okMember) .. ':' .. tostring(errMember))
        __emit('OUTSIDER', tostring(okOut) .. ':' .. tostring(errOut))
        __emit('ROWS', tostring(__facilityCount()))
        __emit('BAL', tostring(__balance('mining_co')))
        __emit('AUDITS', tostring(__auditCount('facility.build')))
    """)
    assert out["MEMBER"] == "false:not_boss"
    assert out["OUTSIDER"] == "false:not_member"
    assert out["ROWS"] == "0", "被拒绝的建厂写了设施行"
    assert out["BAL"] == "80000", "被拒绝的建厂动了金库"
    assert out["AUDITS"] == "0", "非 Boss 请求不该到达 Facility.Build（不应有审计）"


def test_build_export_builds_once_and_charges_config_cost():
    """用例 4：Boss + 余额够 → 1 行设施、金库 −baseCost；重复调用不重复扣款。"""
    out = run("""
        __reset()
        __seedOrg('mining_co', 80000)

        local ok, err, cost = __exportFns.BuildIndustryFacility(boss(), 'mining_co', 'mine')
        __emit('OK', tostring(ok))
        __emit('ERR', tostring(err or 'nil'))
        __emit('COST', tostring(cost))
        __emit('ROWS', tostring(__facilityCount()))
        __emit('TYPE', tostring(__facility('mining_co') and __facility('mining_co').facility_type))
        __emit('BAL', tostring(__balance('mining_co')))
        __emit('PAYLOAD', tostring(__auditPayload('facility.build')))

        -- UI 探针的 __facilityRows 只服务快照读路径，不跟随 `INSERT INTO
        -- industry_facility` 更新；把已建行同步过去，第二次才会命中 already_built。
        __facilityRows['mining_co'] = __facilities['mining_co']
        local ok2, err2 = __exportFns.BuildIndustryFacility(boss(), 'mining_co', 'mine')
        __emit('OK2', tostring(ok2))
        __emit('ERR2', tostring(err2 or 'nil'))
        __emit('ROWS2', tostring(__facilityCount()))
        __emit('BAL2', tostring(__balance('mining_co')))
    """)
    assert out["OK"] == TRUE, f"{out}"
    assert out["ERR"] == NIL
    assert out["COST"] == "50000", "导出必须回服务端算出的 buildCost"
    assert out["ROWS"] == "1", "建厂必须恰好写一行 industry_facility"
    assert out["TYPE"] == "mine"
    assert out["BAL"] == "30000", "建厂必须只扣一次 baseCost 50000"
    assert '"result":"ok"' in out["PAYLOAD"], out["PAYLOAD"]
    assert out["OK2"] == FALSE
    assert out["ERR2"] == "already_built"
    assert out["ROWS2"] == "1"
    assert out["BAL2"] == "30000", "重复建厂不能再次扣款"


def test_phone_build_forwards_only_org_id_and_facility_type():
    """手机动作只转发 orgId + facilityType；价格 / Boss / 窗口都由服务端算。"""
    out = run_phone("""
        local ok, result = PhoneApps.Action(1, 'industry', 'build', {
            orgId = 'mining_co', facilityType = 'mine',
            price = 1, cost = 999999, buildBlocked = nil,
        })
        __emit('OK', tostring(ok))
        __emit('COST', tostring(result and result.cost))
        __emit('CALLS', table.concat(__calls, ','))
        __emit('ARG_ORG', tostring(__buildArgs and __buildArgs.orgId))
        __emit('ARG_TYPE', tostring(__buildArgs and __buildArgs.facilityType))
        __emit('ARG_SRC', tostring(__buildArgs and __buildArgs.source))
    """)
    assert out["OK"] == TRUE, f"{out}"
    assert out["COST"] == "50000", "手机动作必须回服务端算出的成本"
    assert out["CALLS"] == "build"
    assert out["ARG_ORG"] == "mining_co"
    assert out["ARG_TYPE"] == "mine"
    assert out["ARG_SRC"] == "1"


def test_phone_build_forwards_server_error_codes():
    """服务端拒绝码必须原样穿过手机动作层。"""
    out = run_phone("""
        __buildErr = 'not_boss'
        local ok1, err1 = PhoneApps.Action(1, 'industry', 'build', {
            orgId = 'mining_co', facilityType = 'mine',
        })
        __buildErr = 'purchases_closed'
        local ok2, err2 = PhoneApps.Action(1, 'industry', 'build', {
            orgId = 'mining_co', facilityType = 'mine',
        })
        __emit('NOT_BOSS', tostring(ok1) .. ':' .. tostring(err1))
        __emit('CLOSED', tostring(ok2) .. ':' .. tostring(err2))
    """)
    assert out["NOT_BOSS"] == "false:not_boss", "Boss 错误码被手机层折叠了"
    assert out["CLOSED"] == "false:purchases_closed", "窗口错误码被手机层折叠了"


# ══════════════════════════════════════════════════════════════════
# 16. #428 两时钟快照投影：season / quarter 只读字段
#
# 数据源只有 IndustryCycle.Current（season_* / quarter_*）与
# IndustryCycle.SeasonMultipliers（产/价/配额）：ui.lua 不另写 SQL、不重算倍率。
# 单时钟（没有 season 时间戳）必须整个省略 season，不拿 {} 伪造。
# ══════════════════════════════════════════════════════════════════


def test_two_clock_snapshot_projects_winter_season_and_quarter():
    """two_clock + winter：key/label/no/endsAt/倍率/可购置全来自周期状态与配置。"""
    out = run(TWO_CLOCK_UI_PRELUDE + r"""
        __reset()
        __seedOrg('mining_co', 500)
        -- 验收口径：冬天产不出。配置里的 0.25 是旧数值，这里显式钉住夹具值；
        -- 倍率本身仍由 SeasonMultipliers 从配置读取（不是 ui.lua 算的）。
        Config.Industry.Cycle.Seasons.winter.production = 0
        __seedIndustryState({
            cycle_no = 15, phase = 'recession',
            season = 'winter', season_no = 4,
            season_started_epoch = 1700000000, season_ends_epoch = 1700003600,
            quarter_no = 2, quarter_started_epoch = 1690000000,
            quarter_ends_epoch = 1701000000,
        })

        local state = IndustryCycle.Current()
        local snap, err = IndustryUi.Snapshot(boss(), 'mining_co')
        __emit('OK', tostring(snap ~= nil))
        __emit('ERR', tostring(err or 'nil'))
        __emit('KEY', tostring(snap and snap.season and snap.season.key))
        __emit('LABEL', tostring(snap and snap.season and snap.season.label))
        __emit('NO', tostring(snap and snap.season and snap.season.no))
        __emit('WEEKINDEX', tostring(snap and snap.season and snap.season.weekIndex))
        __emit('STARTED', tostring(snap and snap.season and snap.season.startedAt))
        __emit('ENDS', tostring(snap and snap.season and snap.season.endsAt))
        __emit('PROD', tostring(snap and snap.season and snap.season.production))
        __emit('PRICE', tostring(snap and snap.season and snap.season.price))
        __emit('QUOTA', tostring(snap and snap.season and snap.season.quota))
        __emit('PURCH', tostring(snap and snap.season and snap.season.purchasable))
        __emit('QNO', tostring(snap and snap.quarter and snap.quarter.no))
        __emit('QENDS', tostring(snap and snap.quarter and snap.quarter.endsAt))
        __emit('WEEKS', tostring(snap and snap.quarter and snap.quarter.weeksPerQuarter))
        __emit('SAME_NO', tostring(
            snap and snap.season and snap.season.no == state.season_no))
        __emit('SAME_ENDS', tostring(
            snap and snap.season and snap.season.endsAt == state.season_ends_epoch))
        __emit('SAME_QNO', tostring(
            snap and snap.quarter and snap.quarter.no == state.quarter_no))
        __emit('SAME_QENDS', tostring(
            snap and snap.quarter and snap.quarter.endsAt == state.quarter_ends_epoch))
        __emit('SAME_WEEKS', tostring(
            snap and snap.quarter and snap.quarter.weeksPerQuarter
                == IndustryCycle.WeeksPerQuarter()))
    """)
    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"快照失败：{out}"
    assert out["KEY"] == "winter", "season.key 必须来自 state.season_name"
    assert out["LABEL"] == "冬", "season.label 必须来自季节配置"
    assert out["NO"] == "4", "season.no 必须来自 state.season_no"
    # cycle_no=15 → 季度内周序 ((15-1) % 13) + 1 = 2
    assert out["WEEKINDEX"] == "2", "weekIndex 必须是季度内周序（WeekOfQuarter）"
    assert out["STARTED"] == "1700000000"
    assert out["ENDS"] == "1700003600"
    assert out["PROD"] == "0", "冬天必须投影配置里的 production（夹具钉住 0）"
    assert out["PRICE"] == "1.5"
    assert out["QUOTA"] == "1.3"
    assert out["PURCH"] == FALSE, "冬天 purchasable 必须来自配置"
    assert out["QNO"] == "2"
    assert out["QENDS"] == "1701000000"
    assert out["WEEKS"] == "13"
    assert out["SAME_NO"] == TRUE
    assert out["SAME_ENDS"] == TRUE
    assert out["SAME_QNO"] == TRUE
    assert out["SAME_QENDS"] == TRUE
    assert out["SAME_WEEKS"] == TRUE


def test_two_clock_snapshot_quarter_matches_state_for_summer():
    """two_clock + summer：quarter 三字段与 state 一致，倍率取自 SeasonMultipliers。"""
    out = run(TWO_CLOCK_UI_PRELUDE + r"""
        __reset()
        __seedOrg('mining_co', 500)
        __seedIndustryState({
            cycle_no = 15, phase = 'maturity',
            season = 'summer', season_no = 2,
            season_started_epoch = 1700000000, season_ends_epoch = 1700007200,
            quarter_no = 2, quarter_started_epoch = 1690000000,
            quarter_ends_epoch = 1701000000,
        })

        local state = IndustryCycle.Current()
        local snap, err = IndustryUi.Snapshot(boss(), 'mining_co')
        __emit('OK', tostring(snap ~= nil))
        __emit('ERR', tostring(err or 'nil'))
        __emit('KEY', tostring(snap and snap.season and snap.season.key))
        __emit('PROD', tostring(snap and snap.season and snap.season.production))
        __emit('PRICE', tostring(snap and snap.season and snap.season.price))
        __emit('QUOTA', tostring(snap and snap.season and snap.season.quota))
        __emit('PURCH', tostring(snap and snap.season and snap.season.purchasable))
        __emit('QNO', tostring(snap and snap.quarter and snap.quarter.no))
        __emit('QENDS', tostring(snap and snap.quarter and snap.quarter.endsAt))
        __emit('WEEKS', tostring(snap and snap.quarter and snap.quarter.weeksPerQuarter))
        __emit('SAME_QNO', tostring(
            snap and snap.quarter and snap.quarter.no == state.quarter_no))
        __emit('SAME_QENDS', tostring(
            snap and snap.quarter and snap.quarter.endsAt == state.quarter_ends_epoch))
        __emit('SAME_WEEKS', tostring(
            snap and snap.quarter and snap.quarter.weeksPerQuarter
                == IndustryCycle.WeeksPerQuarter()))
    """)
    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"快照失败：{out}"
    assert out["KEY"] == "summer"
    assert out["PROD"] == "1.0", "夏天 production 必须来自 SeasonMultipliers"
    assert out["PRICE"] == "0.95"
    assert out["QUOTA"] == "0.85"
    assert out["PURCH"] == TRUE
    assert out["QNO"] == "2"
    assert out["QENDS"] == "1701000000"
    assert out["WEEKS"] == "13"
    assert out["SAME_QNO"] == TRUE, "quarter.no 与 state.quarter_no 不一致"
    assert out["SAME_QENDS"] == TRUE, "quarter.endsAt 与 state.quarter_ends_epoch 不一致"
    assert out["SAME_WEEKS"] == TRUE, "weeksPerQuarter 与 IndustryCycle.WeeksPerQuarter 不一致"


def test_legacy_single_clock_snapshot_omits_season_entirely():
    """旧单时钟（无行回落 / 真实 legacy 行）都没有 season，不是空表。"""
    out = run(TWO_CLOCK_UI_PRELUDE + r"""
        __reset()
        __seedOrg('mining_co', 500)

        -- 1) 没有 industry_state 行 → fallbackState（legacy / static）。
        local fallbackState = IndustryCycle.Current()
        local fallback, fallbackErr = IndustryUi.Snapshot(boss(), 'mining_co')
        __emit('FALLBACK_OK', tostring(fallback ~= nil))
        __emit('FALLBACK_ERR', tostring(fallbackErr or 'nil'))
        __emit('FALLBACK_TWO_CLOCK', tostring(fallbackState.two_clock))
        __emit('FALLBACK_SEASON_TYPE', type(fallback and fallback.season))
        __emit('FALLBACK_QUARTER_TYPE', type(fallback and fallback.quarter))

        -- 2) 真实旧单时钟行：season_started_at 为 NULL，phase 仍走 Phases。
        __seedIndustryState({
            cycle_no = 3, phase = 'expansion',
            started_epoch = 100, ends_epoch = 200,
        })
        local state = IndustryCycle.Current()
        local snap, err = IndustryUi.Snapshot(boss(), 'mining_co')
        __emit('TWO_CLOCK', tostring(state.two_clock))
        __emit('LEGACY', tostring(state.legacy))
        __emit('OK', tostring(snap ~= nil))
        __emit('ERR', tostring(err or 'nil'))
        __emit('SEASON_NIL', tostring(snap and snap.season == nil))
        __emit('SEASON_TYPE', type(snap and snap.season))
        __emit('QUARTER_TYPE', type(snap and snap.quarter))
        __emit('PHASE_KEY', tostring(snap and snap.phase and snap.phase.key))
    """)
    assert out["FALLBACK_TWO_CLOCK"] == FALSE
    assert out["FALLBACK_SEASON_TYPE"] == "nil", "静态回落状态伪造了 season 字段"
    assert out["FALLBACK_QUARTER_TYPE"] == "nil", "静态回落状态伪造了 quarter 字段"
    assert out["TWO_CLOCK"] == FALSE, "旧单时钟行不该被判成 two_clock"
    assert out["LEGACY"] == FALSE  # Current 的 legacy 标记只给 fallbackState
    assert out["OK"] == TRUE
    assert out["ERR"] == NIL, f"快照失败：{out}"
    assert out["SEASON_NIL"] == TRUE, "legacy 快照必须省略 season（不是 {}）"
    assert out["SEASON_TYPE"] == "nil"
    assert out["QUARTER_TYPE"] == "nil", "legacy 快照必须省略 quarter"
    assert out["PHASE_KEY"] == "expansion", "legacy 仍要保留旧 phase 字段"
