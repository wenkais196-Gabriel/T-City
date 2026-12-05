-- rental_timeout_probe.lua — 真跑 quest_rental.lua 验证 #509 到期收摊
--
-- 覆盖：
--   1 到期账单：rent = 押金，refund = 0，capped = true
--   2 returned 口径未变：20 分钟 = 20 × $8，退款 = 押金 − 租金
--   3 到期回调只结算一次：第二次幂等，不重复动钱、不重复失败任务
--   4 会话已经 returned 关掉 → 回调不扣钱、不失败任务
--   5 旧定时器（startedAt 不同）不会误杀同一任务的新会话
--   6 Open 真的按 max_minutes 排了 SetTimeout

local SOURCE = arg[1]
if not SOURCE then error('用法: lua5.4 rental_timeout_probe.lua <quest_rental.lua>') end

-- 外部符号桩：与 rental_probe.lua 同形状，多了 SetTimeout 捕获与 QuestManager。
QuestDB = {
    events = {},
    LogEvent = function() end,
    LogRentalEvent = function(cid, qid, ev, node, meta, cb)
        table.insert(QuestDB.events, { cid = cid, qid = qid, ev = ev, node = node, meta = meta or {} })
        if cb then cb(true) end
    end,
    FindUnclosedRentals = function(cb) cb({}) end,
}
json = { decode = function() return {} end }
AddEventHandler = function() end
CreateThread = function() end
Wait = function() end
exports = setmetatable({}, { __index = function() return setmetatable({}, {
    __index = function() return function() return nil end end }) end })

-- SetTimeout：只捕获，不执行（到期由用例显式调用 HandleTimeout）。
local Scheduled = nil
SetTimeout = function(ms, fn)
    Scheduled = { ms = ms, fn = fn }
end

-- QuestManager：只记录调用次数/参数，不碰钱。
local FailCalls = {}
local ReceiptCalls = 0
QuestManager = {
    FailQuest = function(source, questId, reason)
        FailCalls[#FailCalls + 1] = { source = source, questId = questId, reason = reason }
        return true, 'stub'
    end,
    IssueRentalTimeoutReceipt = function(source, citizenid, questId, receipt, summary)
        ReceiptCalls = ReceiptCalls + 1
    end,
}

local chunk = assert(loadfile(SOURCE))
chunk()

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = { name = name, ok = ok, detail = detail or '' }
end

local function makePlayer(cid, bank, source)
    local p = {
        PlayerData = { citizenid = cid, source = source or 1 },
        money = { bank = bank },
        addCount = 0,
        removeCount = 0,
        ledger = {},
    }
    p.Functions = {
        RemoveMoney = function(account, amount)
            if p.money[account] < amount then return false, 'not enough' end
            p.money[account] = p.money[account] - amount
            p.removeCount = p.removeCount + 1
            table.insert(p.ledger, { op = 'remove', amount = amount })
            return true
        end,
        AddMoney = function(account, amount)
            p.money[account] = p.money[account] + amount
            p.addCount = p.addCount + 1
            table.insert(p.ledger, { op = 'add', amount = amount })
            return true
        end,
    }
    return p
end

local function resetCalls()
    FailCalls = {}
    ReceiptCalls = 0
end

local T0 = 1700000000
local TERMS = { deposit = 250, rate_per_min = 8, grace_sec = 30, max_minutes = 20 }

-- 1/2. 到期账单 vs 正常归还口径（同一会话，纯函数）
QuestRental.Reset()
resetCalls()
local payer = makePlayer('cid-timeout', 1000, 11)
local okOpen, session = QuestRental.Open(payer, 'hotdog_shift', 'step_rent_cart', {
    deposit = TERMS.deposit,
    rate_per_min = TERMS.rate_per_min,
    grace_sec = TERMS.grace_sec,
    max_minutes = TERMS.max_minutes,
    now = T0,
})
check('open_for_timeout_case', okOpen == true and QuestRental.IsOpen('cid-timeout'), tostring(session))

local rTimeout = QuestRental.ComputeReceipt(session, T0 + 20 * 60, 'timeout')
check('timeout_forfeits_the_whole_deposit',
    rTimeout.minutes == 20 and rTimeout.rent == 250 and rTimeout.refund == 0 and rTimeout.capped == true,
    ('min=%s rent=%s refund=%s capped=%s'):format(
        rTimeout.minutes, rTimeout.rent, rTimeout.refund, tostring(rTimeout.capped)))

local rReturned = QuestRental.ComputeReceipt(session, T0 + 20 * 60, 'returned')
check('returned_keeps_the_normal_rate',
    rReturned.minutes == 20 and rReturned.rent == 160 and rReturned.refund == 90,
    ('min=%s rent=%s refund=%s'):format(
        rReturned.minutes, rReturned.rent, rReturned.refund))

check('expiry_timer_is_scheduled_at_max_minutes',
    type(Scheduled) == 'table' and Scheduled.ms == TERMS.max_minutes * 60 * 1000
        and type(Scheduled.fn) == 'function',
    Scheduled and ('ms=%s'):format(tostring(Scheduled.ms)) or 'nil')

-- 3. 到期回调两次：只结算一次（第二次幂等，不重复动钱/失败任务）
QuestRental.Reset()
resetCalls()
local expiring = makePlayer('cid-expire', 1000, 12)
QuestRental.Open(expiring, 'hotdog_shift', 'step_rent_cart', {
    deposit = TERMS.deposit,
    rate_per_min = TERMS.rate_per_min,
    grace_sec = TERMS.grace_sec,
    max_minutes = TERMS.max_minutes,
    now = T0,
})
local bankBeforeExpiry = expiring.money.bank
local okFirst, first = QuestRental.HandleTimeout(expiring, 'hotdog_shift', T0, T0 + 20 * 60)
check('first_expiry_closes_and_forfeits',
    okFirst == true and type(first) == 'table' and first.idempotent == false
        and first.rent == 250 and first.refund == 0
        and expiring.money.bank == bankBeforeExpiry
        and #FailCalls == 1 and FailCalls[1].reason == 'rental_timeout'
        and ReceiptCalls == 1,
    ('ok=%s rent=%s refund=%s bank=%s fails=%d receipts=%d'):format(
        tostring(okFirst), tostring(first and first.rent), tostring(first and first.refund),
        tostring(expiring.money.bank), #FailCalls, ReceiptCalls))

local okSecond, second = QuestRental.HandleTimeout(expiring, 'hotdog_shift', T0, T0 + 20 * 60)
check('second_expiry_is_idempotent',
    okSecond == true and type(second) == 'table' and second.idempotent == true
        and expiring.money.bank == bankBeforeExpiry
        and expiring.addCount == 0 and expiring.removeCount == 1
        and #FailCalls == 1 and ReceiptCalls == 1,
    ('idempotent=%s bank=%s adds=%s removes=%s fails=%d receipts=%d'):format(
        tostring(second and second.idempotent), tostring(expiring.money.bank),
        tostring(expiring.addCount), tostring(expiring.removeCount), #FailCalls, ReceiptCalls))

-- 4. 会话已被 returned 关掉：旧定时器触发时不扣钱、不失败任务
QuestRental.Reset()
resetCalls()
local returned = makePlayer('cid-returned', 1000, 13)
QuestRental.Open(returned, 'hotdog_shift', 'step_rent_cart', {
    deposit = TERMS.deposit,
    rate_per_min = TERMS.rate_per_min,
    grace_sec = TERMS.grace_sec,
    max_minutes = TERMS.max_minutes,
    now = T0,
})
local okReturn, returnedReceipt = QuestRental.Close(returned, 'returned', T0 + 600)
local bankAfterReturn = returned.money.bank
local addsAfterReturn = returned.addCount
local okLate, late = QuestRental.HandleTimeout(returned, 'hotdog_shift', T0, T0 + 20 * 60)
check('expiry_after_return_does_nothing',
    okReturn == true and returnedReceipt.refund == 170
        and okLate == true and type(late) == 'table' and late.idempotent == true
        and returned.money.bank == bankAfterReturn and returned.addCount == addsAfterReturn
        and #FailCalls == 0 and ReceiptCalls == 0,
    ('return_refund=%s late_idempotent=%s bank=%s adds=%s fails=%d receipts=%d'):format(
        tostring(returnedReceipt and returnedReceipt.refund), tostring(late and late.idempotent),
        tostring(returned.money.bank), tostring(returned.addCount), #FailCalls, ReceiptCalls))

-- 5. 旧定时器（startedAt 不同）不误杀同一任务的新会话
QuestRental.Reset()
resetCalls()
local reRenter = makePlayer('cid-rerent', 1000, 14)
QuestRental.Open(reRenter, 'hotdog_shift', 'step_rent_cart', {
    deposit = TERMS.deposit,
    rate_per_min = TERMS.rate_per_min,
    grace_sec = TERMS.grace_sec,
    max_minutes = TERMS.max_minutes,
    now = T0,
})
QuestRental.Close(reRenter, 'returned', T0 + 60)
local secondOpenAt = T0 + 3600
QuestRental.Open(reRenter, 'hotdog_shift', 'step_rent_cart', {
    deposit = TERMS.deposit,
    rate_per_min = TERMS.rate_per_min,
    grace_sec = TERMS.grace_sec,
    max_minutes = TERMS.max_minutes,
    now = secondOpenAt,
})
local okStale, stale = QuestRental.HandleTimeout(reRenter, 'hotdog_shift', T0, T0 + 20 * 60)
check('stale_timer_does_not_kill_the_next_session',
    okStale == true and type(stale) == 'table' and stale.idempotent == true
        and QuestRental.IsOpen('cid-rerent') == true
        and #FailCalls == 0 and ReceiptCalls == 0,
    ('idempotent=%s still_open=%s fails=%d receipts=%d'):format(
        tostring(stale and stale.idempotent), tostring(QuestRental.IsOpen('cid-rerent')),
        #FailCalls, ReceiptCalls))

local failures = 0
for _, r in ipairs(results) do
    if not r.ok then failures = failures + 1 end
    print(('%-42s %s  %s'):format(r.name, r.ok and 'OK' or 'FAIL', r.detail))
end
print(('SUMMARY %d/%d'):format(#results - failures, #results))
os.exit(failures == 0 and 0 or 1)
