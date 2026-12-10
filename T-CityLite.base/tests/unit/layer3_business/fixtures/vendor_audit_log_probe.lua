-- vendor_audit_log_probe.lua — 真加载 quest_vendor / quest_vendor_bridge，抓 print 行做断言。
--
-- 覆盖 #500 的四类可 grep 行 + 收摊统计进 AdvanceStep 第 4 参：
--   1. 成交成功：恰好一行 `[vendor] 售出`，字段与真实 SettleOffer 返回值一致；
--   2. 成交失败（insufficient_stock）：一行 `[vendor] 拒单`，且没有售出行；
--   3. 玩家按 N：一行 `[vendor] 拒单 原因=player_rejected`，会话 rejects +1；
--   4. 收摊：`[vendor] 结算` 一行，且 AdvanceStep 收到的 data
--      `{ sold, revenue, rejects, stock_left }` 与 CloseFor 的 summary 一致。
--
-- 用法：lua5.4 vendor_audit_log_probe.lua <custom-quest resource dir>
--
-- 探针不改写被测代码；pytest 会把 bridge 复制到临时目录做两条变异
-- （删掉售出 print / 把 AdvanceStep 第 4 参改回 {}），同一探针必须变红。

local RES = arg[1] or error('用法: lua5.4 vendor_audit_log_probe.lua <resource dir>')

-- ── FXServer 环境桩 ────────────────────────────────────────────────────────
local STATE = {
    now = 1000000,
    logs = {},        -- 当前场景的 print 行
    allLogs = {},     -- 所有场景的 print 行（PII 检查用）
    advances = {},
    moneyCalls = {},
    handlers = {},
}

function RegisterNetEvent(name, fn) STATE.handlers[name] = fn end
function AddEventHandler() end
function CreateThread() end
function Wait() end
function TriggerClientEvent() end
function TriggerEvent() end
function GetGameTimer() return STATE.now end
function GetPlayers() return { '1' } end
function GetPlayerPed(src) return tonumber(src) or 1 end
function GetEntityCoords() return { x = 0.0, y = 0.0, z = 0.0 } end
function vector3(x, y, z) return { x = x or 0.0, y = y or 0.0, z = z or 0.0 } end
function QuestMoney(value) return tostring(value) end

local player = {
    PlayerData = { citizenid = '', source = 1, money = { cash = 1000 } },
    Functions = { RemoveMoney = function() return true end },
}
-- 单独赋值：写在表构造器里时 `player` 还没进入作用域（会捕获到全局 nil），
-- pcall 把那个错误吃掉后 SettleOffer 会误报 money_failed（探针实测）。
player.Functions.AddMoney = function(account, amount, reason)
    local numeric = tonumber(amount) or 0
    STATE.moneyCalls[#STATE.moneyCalls + 1] = {
        account = account, amount = numeric, reason = reason,
    }
    player.PlayerData.money.cash = player.PlayerData.money.cash + numeric
    return true
end

exports = {
    ['qb-core'] = {
        GetPlayer = function(_, src) return tonumber(src) == 1 and player or nil end,
        GetPlayerByCitizenId = function(_, cid)
            return cid == player.PlayerData.citizenid and player or nil
        end,
    },
}

local BOOTHS = {}
QuestBooth = { Get = function(cid) return BOOTHS[cid] end }
Broadcast = { Scope = function() return 0 end }
QuestMinigame = {}

local TEMPLATE = {
    id = 'quest_hotdog',
    steps = {
        { id = 'step_sell', type = 'vendor', title = '开卖' },
    },
}
QuestRegistry = {
    GetTemplate = function(questId)
        if questId == TEMPLATE.id then return TEMPLATE end
        return nil
    end,
}
QuestManager = {
    AdvanceStep = function(citizenid, questId, stepId, data)
        STATE.advances[#STATE.advances + 1] = {
            citizenid = citizenid, questId = questId, stepId = stepId, data = data,
        }
        return true, 'ok'
    end,
}

-- ── 载入真实实现（不复制逻辑） ──────────────────────────────────────────────
local realPrint = print
local function capture(...)
    local parts = {}
    for i = 1, select('#', ...) do parts[i] = tostring(select(i, ...)) end
    local line = table.concat(parts, '\t')
    STATE.logs[#STATE.logs + 1] = line
    STATE.allLogs[#STATE.allLogs + 1] = line
end
print = capture

local function load_lua(path, name)
    local handle = assert(io.open(path, 'r'))
    local source = handle:read('a')
    handle:close()
    assert(load(source, '@' .. name))()
end

load_lua(RES .. '/server/quest_vendor.lua', 'quest_vendor.lua')
load_lua(RES .. '/server/quest_vendor_bridge.lua', 'quest_vendor_bridge.lua')

-- ── 场景脚手架 ──────────────────────────────────────────────────────────────
local PRICES = { common = 40, rare = 52, exotic = 68 }
local nextBoothNetId = 1000

local function resetLogs()
    STATE.logs = {}
    STATE.advances = {}
    STATE.moneyCalls = {}
end

local function logsMatching(needle)
    local out = {}
    for _, line in ipairs(STATE.logs) do
        if line:find(needle, 1, true) then out[#out + 1] = line end
    end
    return out
end

local function callAction(citizenid, action, payload)
    player.PlayerData.citizenid = citizenid
    source = 1
    local handler = STATE.handlers['quest:server:vendorAction']
    assert(type(handler) == 'function', 'bridge 没注册 vendorAction')
    handler(action, payload)
end

local function openStand(citizenid, stock)
    nextBoothNetId = nextBoothNetId + 1
    BOOTHS[citizenid] = {
        netId = nextBoothNetId, x = 0.0, y = 0.0, z = 0.0,
        questId = TEMPLATE.id, ownerCitizenid = citizenid,
    }
    player.PlayerData.citizenid = citizenid
    local session, err = QuestVendor.Open(citizenid, TEMPLATE.id, nextBoothNetId, { prices = PRICES })
    assert(session, 'Open 失败: ' .. tostring(err))
    if stock and stock > 0 then
        assert(QuestVendor.AddStock(citizenid, 'common', stock))
    end
    return session
end

local function makeOffer(citizenid, count)
    local session = QuestVendor.Get(citizenid)
    assert(session, '会话不存在: ' .. tostring(citizenid))
    session.npc.active = true
    session.npc.spawnedAt = STATE.now
    local offer, err = QuestVendor.CreateOffer(citizenid, 'common', count or 1)
    assert(offer, 'CreateOffer 失败: ' .. tostring(err))
    return offer
end

-- ── 断言脚手架 ──────────────────────────────────────────────────────────────
local checks, passed = 0, 0
local function check(name, ok, detail)
    checks = checks + 1
    if ok then passed = passed + 1 end
    realPrint(('%s %s%s'):format(ok and 'OK  ' or 'FAIL', name,
        detail ~= nil and (' — ' .. tostring(detail)) or ''))
end

-- 1) 成交成功：恰好一行售出，字段与真实内核返回值一致
do
    local cid = 'cid-audit-a-0001'
    player.PlayerData.money.cash = 1000
    openStand(cid, 2)
    local offer = makeOffer(cid, 1)
    resetLogs()
    callAction(cid, 'accept', { offerId = offer.offerId })

    local soldLines = logsMatching('[vendor] 售出')
    local expected = '[vendor] 售出 common ×1 $40 现金 1000→1040 成品 1'
    check('sale_log_reports_one_line_and_fields',
        #soldLines == 1 and soldLines[1] == expected,
        ('lines=%d first=%s logs=[%s]'):format(
            #soldLines, soldLines[1] or 'nil', table.concat(STATE.logs, ' || ')))
    check('sale_pays_once_with_fixed_reason',
        #STATE.moneyCalls == 1 and STATE.moneyCalls[1].amount == 40
            and STATE.moneyCalls[1].reason == 'quest-vendor-sale'
            and player.PlayerData.money.cash == 1040,
        ('calls=%d amount=%s reason=%s cash=%s'):format(
            #STATE.moneyCalls,
            tostring(STATE.moneyCalls[1] and STATE.moneyCalls[1].amount),
            tostring(STATE.moneyCalls[1] and STATE.moneyCalls[1].reason),
            tostring(player.PlayerData.money.cash)))
end

-- 2) 成交失败（insufficient_stock）：拒单行出现，售出行绝不出现
do
    local cid = 'cid-audit-b-0002'
    player.PlayerData.money.cash = 1000
    local session = openStand(cid, 2)
    local offer = makeOffer(cid, 2)
    session.stock.common = 0          -- 报价之后库存被别处卖空
    resetLogs()
    callAction(cid, 'accept', { offerId = offer.offerId })

    local rejectLines = logsMatching('[vendor] 拒单')
    local soldLines = logsMatching('[vendor] 售出')
    check('settle_failure_rejects_without_sale_line',
        #rejectLines == 1 and #soldLines == 0
            and rejectLines[1]:find('原因=insufficient_stock', 1, true) ~= nil,
        ('reject=%d sold=%d first=%s'):format(#rejectLines, #soldLines,
            rejectLines[1] or 'nil'))
    check('settle_failure_does_not_pay',
        #STATE.moneyCalls == 0 and player.PlayerData.money.cash == 1000,
        ('calls=%d cash=%s'):format(#STATE.moneyCalls, tostring(player.PlayerData.money.cash)))
end

-- 3) 玩家按 N：拒单行带原因，会话 rejects 计数 +1
do
    local cid = 'cid-audit-c-0003'
    player.PlayerData.money.cash = 500
    local session = openStand(cid, 1)
    local offer = makeOffer(cid, 1)
    resetLogs()
    callAction(cid, 'reject', { offerId = offer.offerId })

    local rejectLines = logsMatching('[vendor] 拒单')
    local soldLines = logsMatching('[vendor] 售出')
    check('reject_action_reports_player_rejection',
        #rejectLines == 1 and #soldLines == 0
            and rejectLines[1]:find('原因=player_rejected', 1, true) ~= nil
            and session.rejects == 1,
        ('reject=%d sold=%d rejects=%s first=%s'):format(
            #rejectLines, #soldLines, tostring(session.rejects), rejectLines[1] or 'nil'))
end

-- 4) 收摊：结算行 + AdvanceStep data 与 summary 一致（#500 核心断言）
do
    local cid = 'cid-audit-d-0004'
    player.PlayerData.money.cash = 1000
    openStand(cid, 2)
    local first = makeOffer(cid, 1)
    callAction(cid, 'accept', { offerId = first.offerId })
    local second = makeOffer(cid, 1)
    callAction(cid, 'reject', { offerId = second.offerId })

    -- 包一层 CloseFor 只为拿到真实 summary，返回值原样透传。
    local captured = nil
    local realCloseFor = QuestVendorBridge.CloseFor
    QuestVendorBridge.CloseFor = function(citizenid, questId, reason)
        local summary = realCloseFor(citizenid, questId, reason)
        if citizenid == cid then captured = summary end
        return summary
    end

    resetLogs()
    callAction(cid, 'close', {})

    local settleLines = logsMatching('[vendor] 结算')
    check('close_log_reports_summary',
        captured ~= nil and #settleLines == 1
            and settleLines[1] == '[vendor] 结算 售出=1 拒单=1 收入=$40 剩余成品=1',
        ('summary=%s lines=%d first=%s'):format(
            captured ~= nil and 'yes' or 'nil', #settleLines, settleLines[1] or 'nil'))

    local advance = STATE.advances[1]
    local data = advance and advance.data or {}
    check('advance_data_matches_summary',
        captured ~= nil and advance ~= nil
            and data.sold == captured.sold
            and data.revenue == captured.revenue
            and data.rejects == captured.rejects
            and data.stock_left == 1,
        ('advance=%s data=%s/%s summary=%s'):format(
            advance and 'yes' or 'nil', tostring(data.sold), tostring(data.revenue),
            captured and (tostring(captured.sold) .. '/' .. tostring(captured.revenue)) or 'nil'))
    check('advance_data_keys_are_fixed',
        advance ~= nil and type(data) == 'table'
            and data.sold ~= nil and data.revenue ~= nil
            and data.rejects ~= nil and data.stock_left ~= nil,
        type(data) == 'table' and ('sold=%s revenue=%s rejects=%s stock_left=%s'):format(
            tostring(data.sold), tostring(data.revenue),
            tostring(data.rejects), tostring(data.stock_left)) or tostring(data))
end

-- 5) PII：新增日志不得出现完整 citizenid（offerId 已掩码）
do
    local all = table.concat(STATE.allLogs, '\n')
    local leaked = nil
    for _, cid in ipairs({
        'cid-audit-a-0001', 'cid-audit-b-0002', 'cid-audit-c-0003', 'cid-audit-d-0004',
    }) do
        if all:find(cid, 1, true) then leaked = cid end
    end
    check('logs_do_not_leak_citizenid', leaked == nil, leaked)
end

realPrint(('SUMMARY %d/%d'):format(passed, checks))
if passed ~= checks then
    os.exit(1)
end
