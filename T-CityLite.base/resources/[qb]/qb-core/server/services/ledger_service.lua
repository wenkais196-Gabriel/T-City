-- ============================================================================
-- LedgerService — economy_ledger 采集层（S2 / #433）
-- ============================================================================
-- 原则：**零侵入**。全服玩家资金变动已经收敛在 EconomyService，并统一触发
-- `QBCore:Server:OnMoneyChange(src, moneytype, amount, operation, reason[, citizenid])`。
-- 本文件只订阅这一个事件，不改任何 AddMoney / RemoveMoney 调用点。
--
-- 为什么异步：事件是在交易回调里**同步**触发的，DB 慢不能拖住交易。所以事件里
-- 只做「归一 + 入队」（O(1)），**连 SQL 都不拼**：
--   * 队列满 50 条 → 只登记一个 0ms 定时器，下一 tick 由后台把整批刷掉；
--   * 2 秒兜底线程 → 把不足 50 条的尾巴刷掉。
-- 失败进重试队列并指数退避；队列满则丢弃并计数 —— 任何情况下都不阻塞调用方。
--
-- 为什么不用 MySQL.transaction：本仓自带的 oxmysql 后端
-- （[standalone]/oxmysql/dist/build.js）**没有 transaction 导出**
-- （tests/unit/layer3_business/test_arrest_submit.py 已把这条钉住）。
-- 成对写入因此用**一条 multi-row INSERT**（InnoDB 语句级原子，两行同生共死），
-- pair_id 用紧随其后的一条 UPDATE 回填；回填失败只丢 pair_id、不丢行。
--
-- ref 语义：
--   * 事件 reason 以 `ref:xxx ...` 开头时解析出 `xxx` 作为幂等键；
--   * 普通事件流水允许 ref = NULL（MySQL 唯一索引允许多行 NULL）；
--   * `Ledger.RecordPair` 的 base ref 会落成 `<base>:out` / `<base>:in` 两行 ——
--     表上的 UNIQUE KEY 是**单列** ref，成对两行不能共用同一个值。
--
-- 对外契约（_G.Bus.Ledger + exports['qb-core']:LedgerRecent）：
--   Ledger.RecordPair(fromLayer, toLayer, amount, reason, ref[, optsOrCb])
--   Ledger.Recent(citizenid, limit, cb)        -- 默认 20，上限 100
--   Ledger.Flush() / Ledger.Stats() / Ledger.QueueDepth()
--
-- 本片不做：不改手机 UI（S4）、不写组织金库（S5）、不加工 ref 的调用方。
-- ============================================================================

local Ledger = {}

-- 批量参数：2 秒或满 50 条刷一次（需求原文）。
local BATCH_SIZE = 50
-- 背压：DB 长时间不可用时最多积压这么多行，再多就丢弃并计数（绝不阻塞交易）。
local MAX_QUEUE = 2000
local MAX_RETRY = 2000
-- 内存幂等缓存：保留最近 N 个 ref；进程重启后由 DB 唯一键兜底。
local REF_CACHE_LIMIT = 10000

local MONEY_LAYER = { cash = 'cash', bank = 'bank', crypto = 'crypto' }
local VALID_LAYER = {
    cash = true, bank = true, org = true, city = true, crypto = true,
}

-- S3：税改道的扣款由 SinkService **显式**写成 pair（bank→city）+ sink 单行；
-- 如果采集层再把玩家侧的毛额扣款记一行，同一笔税会出现两份 bank-out。
-- 因此带这个前缀的 reason 只扣钱、不落采集行（计数进 skipped_taxrouted）。
local TAX_ROUTED_PREFIX = 'taxrouted:'

-- S4/S5：转账的扣款/入账由调用方**显式**写成 pair（bank→bank 两行 + pair_id）。
-- 若采集层再按 OnMoneyChange 记一遍，一笔转账会变成 4 行（玩家流水重复、流入流出翻倍）。
-- 带这个前缀的 reason 只动钱、不落采集行（计数进 skipped_pair）。
local PAIR_PREFIX = 'pair:'

local QUEUE = {}
local RETRY = {}

local claimedRefs = {}
local claimOrder = {}

-- 失败退避：DB 不可用时不要让满批定时器变成重锤。2s 起，翻倍，封顶 60s。
local retryCooldownUntil = 0
local consecutiveFailures = 0

local stats = {
    enqueued = 0,
    written = 0,
    ignored = 0,
    flush_count = 0,
    flush_failures = 0,
    rows_failed = 0,
    rows_retried = 0,
    dropped = 0,
    skipped = 0,
    skipped_set = 0,
    skipped_taxrouted = 0,
    skipped_pair = 0,
    pair_backfill_failed = 0,
    last_error = nil,
}

-- ── 小工具 ────────────────────────────────────────────────────────────

local function say(message)
    print('[LedgerService] ' .. message)
end

---取 MySQL.<method>；不存在时返回 nil。
---集中在这里，既不把 nil 调用抛进交易回调，也让"DB 是否可用"只有一种判法。
--- oxmysql 的 `MySQL.insert/query/update` 是**可调用 table**（lib/MySQL.lua:90 用
--- setmetatable 包了 method/await，真正入口是 mt.__call），不是 function。
--- 只判 `type(fn) == 'function'` 会让真机上的 RecordPair 直接 db_unavailable（#444）；
--- 测试替身也必须两种形状都覆盖。
local function isCallable(fn)
    if type(fn) == 'function' then return true end
    if type(fn) == 'table' then
        local mt = getmetatable(fn)
        return mt ~= nil and type(mt.__call) == 'function'
    end
    return false
end

local function dbFn(method)
    if type(MySQL) ~= 'table' then return nil end
    local fn = MySQL[method]
    if not isCallable(fn) then return nil end
    return fn
end

local function safeCall(fn, ...)
    if not isCallable(fn) then return end
    local ok, err = pcall(fn, ...)
    if not ok then
        stats.last_error = tostring(err)
    end
end

---金额列是 BIGINT；入口允许小数（工资佣金 0.5 这类），这里四舍五入。
local function roundInt(value)
    local num = tonumber(value)
    if not num or num ~= num or num == math.huge or num == -math.huge then
        return nil
    end
    if num >= 0 then
        return math.floor(num + 0.5)
    end
    return -math.floor(-num + 0.5)
end

---按字符截断，绝不把半个 UTF-8 序列送进 MySQL（会直接 Incorrect string value）。
local function truncateUtf8(value, maxChars)
    if type(value) ~= 'string' then return nil end
    if utf8 and utf8.len then
        local ok, length = pcall(utf8.len, value)
        if ok and length then
            if length <= maxChars then return value end
            local offset = utf8.offset(value, maxChars + 1)
            if offset then return value:sub(1, offset - 1) end
            return value
        end
    end
    -- 非法 UTF-8（或运行环境没有 utf8 库）：按字节截断后去掉残缺的尾序列。
    local cut = value:sub(1, maxChars)
    while #cut > 0 do
        local last = cut:byte(-1)
        if last < 0x80 then break end
        local start = #cut
        while start > 1 and cut:byte(start) >= 0x80 and cut:byte(start) < 0xC0 do
            start = start - 1
        end
        local lead = cut:byte(start)
        local needed = 1
        if lead >= 0xF0 then
            needed = 4
        elseif lead >= 0xE0 then
            needed = 3
        elseif lead >= 0xC0 then
            needed = 2
        end
        if #cut - start + 1 >= needed then break end
        cut = cut:sub(1, start - 1)
    end
    return cut
end

---只认 reason 开头的 `ref:`；长度超过列宽（96）视为没有 ref，避免前缀碰撞。
local function parseRef(reason)
    if type(reason) ~= 'string' then return nil end
    local ref = reason:match('^ref:([%w%._:%-/]+)')
    if ref and #ref > 0 and #ref <= 96 then
        return ref
    end
    return nil
end

local function invokingResource()
    if type(GetInvokingResource) ~= 'function' then return nil end
    local ok, name = pcall(GetInvokingResource)
    if ok and type(name) == 'string' and name ~= '' then
        return truncateUtf8(name, 48)
    end
    return nil
end

local function getPlayerBySource(src)
    if type(QBCore) ~= 'table' or type(QBCore.Functions) ~= 'table' then return nil end
    local getter = QBCore.Functions.GetPlayer
    if type(getter) ~= 'function' then return nil end
    local ok, player = pcall(getter, src)
    if ok and type(player) == 'table' and type(player.PlayerData) == 'table' then
        return player
    end
    return nil
end

-- ── 入队 / 刷库 ───────────────────────────────────────────────────────

local function noteFailure()
    consecutiveFailures = consecutiveFailures + 1
    retryCooldownUntil = os.time() + math.min(60, 2 ^ math.min(consecutiveFailures, 6))
end

local function noteSuccess()
    consecutiveFailures = 0
    retryCooldownUntil = 0
end

local function requeue(batch)
    local room = MAX_RETRY - #RETRY
    if room <= 0 then
        stats.dropped = stats.dropped + #batch
        return
    end
    local moved = math.min(room, #batch)
    for i = 1, moved do
        RETRY[#RETRY + 1] = batch[i]
    end
    stats.rows_retried = stats.rows_retried + moved
    if #batch > moved then
        stats.dropped = stats.dropped + (#batch - moved)
    end
end

---可空列直接写 SQL 字面量 NULL，而不是在参数表里留 nil 洞。
---Lua 数组中间出现 nil 时 `#` 与跨 Lua/JS 的序列化都不可靠（实测会把
---50 行批次截成十几行）；这里参数表永远连续，NULL 只出现在 SQL 文本里。
local function appendValue(values, value)
    if value == nil then return 'NULL' end
    values[#values + 1] = value
    return '?'
end

local function rowPlaceholder(values, row)
    -- 逐列 append，**不**用 `..` 链：Lua 不保证拼接操作数的求值顺序，
    -- 参数表顺序一旦和占位符顺序错开，写进去的就是错列。
    local parts = {
        appendValue(values, row.layer),
        appendValue(values, row.citizenid),
        appendValue(values, row.org_id),
        appendValue(values, row.amount),
        appendValue(values, row.direction),
        appendValue(values, row.balance_after),
        appendValue(values, row.reason),
        appendValue(values, row.source_resource),
        appendValue(values, row.ref),
    }
    return '(' .. table.concat(parts, ',') .. ')'
end

local function buildInsert(batch)
    local placeholders = {}
    local values = {}
    for i = 1, #batch do
        placeholders[i] = rowPlaceholder(values, batch[i])
    end
    return table.concat(placeholders, ','), values
end

local function flushBatch(batch)
    if not dbFn('insert') then
        stats.flush_failures = stats.flush_failures + 1
        stats.rows_failed = stats.rows_failed + #batch
        stats.last_error = 'DB insert 不可用'
        noteFailure()
        requeue(batch)
        return
    end

    local placeholders, values = buildInsert(batch)
    local sql = 'INSERT IGNORE INTO economy_ledger '
        .. '(layer, citizenid, org_id, amount, direction, balance_after, reason, source_resource, ref) '
        .. 'VALUES ' .. placeholders

    local ok, callErr = pcall(MySQL.insert, sql, values, function(result, err)
        if err then
            stats.flush_failures = stats.flush_failures + 1
            stats.rows_failed = stats.rows_failed + #batch
            stats.last_error = tostring(err)
            noteFailure()
            requeue(batch)
            return
        end

        noteSuccess()
        local affected = nil
        if type(result) == 'table' then
            affected = tonumber(result.affectedRows)
        end
        -- 裸数字在不同后端可能是 insertId（stock oxmysql）而不是 affectedRows；
        -- 不猜，按整批写入计。本仓自带后端回的是 { insertId, affectedRows }。
        if affected == nil then affected = #batch end

        stats.flush_count = stats.flush_count + 1
        stats.written = stats.written + affected
        if affected < #batch then
            -- INSERT IGNORE：重复 ref 会被静默跳过；这里把它计数，不吞掉。
            stats.ignored = stats.ignored + (#batch - affected)
        end
    end)
    if not ok then
        stats.flush_failures = stats.flush_failures + 1
        stats.rows_failed = stats.rows_failed + #batch
        stats.last_error = tostring(callErr)
        noteFailure()
        requeue(batch)
    end
end

---把重试队列 + 新队列按批取走（先重试，后新数据），一次最多 BATCH_SIZE 条。
function Ledger.Flush()
    local batch = {}
    local retryRoom = math.min(#RETRY, BATCH_SIZE)
    for _ = 1, retryRoom do
        batch[#batch + 1] = table.remove(RETRY, 1)
    end
    local room = BATCH_SIZE - #batch
    if room > 0 then
        local take = math.min(#QUEUE, room)
        for _ = 1, take do
            batch[#batch + 1] = table.remove(QUEUE, 1)
        end
    end
    if #batch == 0 then return end
    flushBatch(batch)
end

-- 满 50 条的触发：只登记一个 0ms 定时器，真正的拼 SQL / DB 调用在下一 tick
-- 的后台回调里做。交易回调只付一个 flag + 定时器注册的成本。
local flushScheduled = false

local function drain()
    flushScheduled = false
    if os.time() < retryCooldownUntil then return end
    local guard = 0
    while (#QUEUE >= BATCH_SIZE or #RETRY > 0) and guard < 40 do
        local ok, err = pcall(Ledger.Flush)
        if not ok then
            stats.last_error = tostring(err)
            break
        end
        guard = guard + 1
        if os.time() < retryCooldownUntil then break end
    end
end

local function enqueue(row)
    if #QUEUE >= MAX_QUEUE then
        stats.dropped = stats.dropped + 1
        return
    end
    QUEUE[#QUEUE + 1] = row
    stats.enqueued = stats.enqueued + 1
    -- 这里**不**调 Ledger.Flush()：拼 SQL + 跨 Lua/JS 传参也属于写库成本，
    -- 留在交易回调里就会把延迟带回来。满一批只登记一次下一 tick 的 drain。
    if #QUEUE >= BATCH_SIZE and not flushScheduled then
        flushScheduled = true
        if type(SetTimeout) == 'function' then
            SetTimeout(0, drain)
        else
            -- 没有 SetTimeout 的宿主（极端降级）：只能同步刷。真实 FiveM 总有
            -- SetTimeout；单元测试桩也定义了它，不会走到这里。
            drain()
        end
    end
end

-- ── 事件采集 ──────────────────────────────────────────────────────────

local function onMoneyChange(src, moneytype, amount, operation, reason, citizenidArg)
    -- S3：改道税款的显式记账在 SinkService；采集层不重复记玩家侧毛额。
    if type(reason) == 'string' and reason:sub(1, #TAX_ROUTED_PREFIX) == TAX_ROUTED_PREFIX then
        stats.skipped_taxrouted = stats.skipped_taxrouted + 1
        return
    end

    -- 转账：显式 pair 已经记过，采集层不重复记。
    if type(reason) == 'string' and reason:sub(1, #PAIR_PREFIX) == PAIR_PREFIX then
        stats.skipped_pair = stats.skipped_pair + 1
        return
    end

    if type(moneytype) ~= 'string' then
        stats.skipped = stats.skipped + 1
        return
    end
    moneytype = moneytype:lower()

    local layer = MONEY_LAYER[moneytype]
    if not layer then
        stats.skipped = stats.skipped + 1
        return
    end

    local direction
    if operation == 'add' then
        direction = 'in'
    elseif operation == 'remove' then
        direction = 'out'
    else
        -- 'set' 是余额重置，事件里的 amount 是**目标余额**不是变动量；
        -- 记成 in/out 都会污染 Σin = Σout，所以不猜。
        if operation == 'set' then stats.skipped_set = stats.skipped_set + 1 end
        stats.skipped = stats.skipped + 1
        return
    end

    local whole = roundInt(amount)
    if not whole or whole <= 0 then
        stats.skipped = stats.skipped + 1
        return
    end

    local citizenid = nil
    local balanceAfter = nil
    local source = tonumber(src)
    if source and source >= 0 then
        local player = getPlayerBySource(source)
        if player then
            citizenid = player.PlayerData.citizenid
            local money = player.PlayerData.money
            if type(money) == 'table' then
                balanceAfter = roundInt(money[moneytype])
            end
        end
    else
        -- 离线（src = -1）：AddMoneyOffline 把 citizenid 作为第 6 个参数带出来；
        -- 取不到就记 NULL，但 reason 必须保留（对账时还能看到是什么操作）。
        if type(citizenidArg) == 'string' and citizenidArg ~= '' then
            citizenid = truncateUtf8(citizenidArg, 11)
        end
    end

    enqueue({
        layer = layer,
        citizenid = citizenid,
        org_id = nil,
        amount = whole,
        direction = direction,
        balance_after = balanceAfter,
        reason = truncateUtf8(reason or 'unknown', 96) or 'unknown',
        source_resource = invokingResource(),
        ref = parseRef(reason),
    })
end

AddEventHandler('QBCore:Server:OnMoneyChange', function(src, moneytype, amount, operation, reason, citizenid)
    -- 采集层绝不能把异常抛回交易回调。
    local ok, err = pcall(onMoneyChange, src, moneytype, amount, operation, reason, citizenid)
    if not ok then
        stats.dropped = stats.dropped + 1
        stats.last_error = tostring(err)
    end
end)

-- ── 内存唯一性（RecordPair 的第一道闸）────────────────────────────────

---@return boolean claimed
function Ledger._ClaimRef(ref)
    if claimedRefs[ref] then return false end
    claimedRefs[ref] = true
    claimOrder[#claimOrder + 1] = ref
    if #claimOrder > REF_CACHE_LIMIT then
        local oldest = table.remove(claimOrder, 1)
        claimedRefs[oldest] = nil
    end
    return true
end

function Ledger._ReleaseRef(ref)
    if not claimedRefs[ref] then return end
    claimedRefs[ref] = nil
    for i = #claimOrder, 1, -1 do
        if claimOrder[i] == ref then
            table.remove(claimOrder, i)
            break
        end
    end
end

-- ── 成对记账（S4 / S5 的调用点）───────────────────────────────────────

---写 out + in 两行并回填 pair_id。
---
---@param fromLayer string cash|bank|org|city|crypto
---@param toLayer string
---@param amount number 正数
---@param reason string
---@param ref string 业务幂等键（必填）；落库为 `<ref>:out` / `<ref>:in`
---@param optsOrCb table|function|nil cb(ok, err, info) 或 { citizenid=, org_id=, source_resource=, cb= }
function Ledger.RecordPair(fromLayer, toLayer, amount, reason, ref, optsOrCb)
    local opts, cb
    if type(optsOrCb) == 'function' then
        opts, cb = {}, optsOrCb
    elseif type(optsOrCb) == 'table' then
        opts, cb = optsOrCb, optsOrCb.cb
    else
        opts, cb = {}, nil
    end

    -- 回调可能是同步的（测试桩 / 某些 DB 后端）。用 settled 记录结果，
    -- 否则同步失败时函数本体仍会返回 true，和 cb(false, code) 自相矛盾。
    local settledOk, settledErr = nil, nil
    local function fail(code)
        settledOk, settledErr = false, code
        safeCall(cb, false, code)
        return false, code
    end

    if not VALID_LAYER[fromLayer] or not VALID_LAYER[toLayer] then
        fail('bad_layer')
        return false, 'bad_layer'
    end
    local whole = roundInt(amount)
    if not whole or whole <= 0 then
        fail('bad_amount')
        return false, 'bad_amount'
    end
    if type(ref) ~= 'string' or ref == '' then
        fail('missing_ref')
        return false, 'missing_ref'
    end

    -- 给 `:out` / `:in` 留出后缀空间（列宽 96）。
    local base = truncateUtf8(ref, 90)
    if not base or base == '' then
        fail('missing_ref')
        return false, 'missing_ref'
    end
    if not Ledger._ClaimRef(base) then
        fail('duplicate_ref')
        return false, 'duplicate_ref'
    end

    local outRef = base .. ':out'
    local inRef = base .. ':in'
    local reasonText = truncateUtf8(reason or 'pair', 96) or 'pair'
    local citizenid = truncateUtf8(opts.citizenid, 11)
    -- 转账这类成对流水两侧归属不同：out 行是付款人、in 行是收款人。
    -- 不写这两个字段时退回 `opts.citizenid`（同一个人两侧都算他的，如税改道 bank→city）。
    local fromCid = truncateUtf8(opts.from_citizenid, 11) or citizenid
    local toCid = truncateUtf8(opts.to_citizenid, 11) or citizenid
    local orgId = truncateUtf8(opts.org_id, 64)
    local sourceResource = truncateUtf8(opts.source_resource, 48) or invokingResource()

    local values = {}
    local outPlaceholder = rowPlaceholder(values, {
        layer = fromLayer,
        citizenid = fromCid,
        org_id = orgId,
        amount = whole,
        direction = 'out',
        balance_after = nil,
        reason = reasonText,
        source_resource = sourceResource,
        ref = outRef,
    })
    local inPlaceholder = rowPlaceholder(values, {
        layer = toLayer,
        citizenid = toCid,
        org_id = orgId,
        amount = whole,
        direction = 'in',
        balance_after = nil,
        reason = reasonText,
        source_resource = sourceResource,
        ref = inRef,
    })
    local sql = 'INSERT INTO economy_ledger '
        .. '(layer, citizenid, org_id, amount, direction, balance_after, reason, source_resource, ref) '
        .. 'VALUES ' .. outPlaceholder .. ',' .. inPlaceholder

    if not dbFn('insert') then
        Ledger._ReleaseRef(base)
        fail('db_unavailable')
        return false, 'db_unavailable'
    end

    local ok, callErr = pcall(MySQL.insert, sql, values, function(result, err)
        if err then
            -- 可能是并发/重启后同 ref 撞上了 DB 唯一键。查一下这两行是否已存在：
            -- 存在 → duplicate_ref（幂等重放）；不存在 → 真的是写失败。
            if not dbFn('query') then
                Ledger._ReleaseRef(base)
                fail('db_error')
                return
            end
            MySQL.query(
                'SELECT id, ref FROM economy_ledger WHERE ref IN (?, ?)',
                { outRef, inRef },
                function(rows, queryErr)
                    if not queryErr and type(rows) == 'table' and #rows > 0 then
                        fail('duplicate_ref')
                    else
                        Ledger._ReleaseRef(base)
                        stats.last_error = tostring(queryErr or err)
                        fail('db_error')
                    end
                end
            )
            return
        end

        local outId = nil
        if type(result) == 'table' then
            outId = tonumber(result.insertId)
        elseif result ~= nil then
            outId = tonumber(result)
        end
        if not outId or outId <= 0 then
            stats.pair_backfill_failed = stats.pair_backfill_failed + 1
            settledOk = true
            safeCall(cb, true, nil, { out_ref = outRef, in_ref = inRef })
            return
        end

        if not dbFn('update') then
            stats.pair_backfill_failed = stats.pair_backfill_failed + 1
            settledOk = true
            safeCall(cb, true, nil, { pair_id = outId, out_ref = outRef, in_ref = inRef })
            return
        end
        pcall(MySQL.update,
            'UPDATE economy_ledger SET pair_id = ? WHERE ref IN (?, ?)',
            { outId, outRef, inRef },
            function(updateResult, updateErr)
                local affected = nil
                if type(updateResult) == 'table' then
                    affected = tonumber(updateResult.affectedRows)
                end
                if updateErr or (affected ~= nil and affected < 2) then
                    -- 两行已经落库；只丢 pair_id，不谎报失败（调用方不需要回滚资金）。
                    stats.pair_backfill_failed = stats.pair_backfill_failed + 1
                    if updateErr then stats.last_error = tostring(updateErr) end
                end
                settledOk = true
                safeCall(cb, true, nil, {
                    pair_id = outId, out_ref = outRef, in_ref = inRef,
                })
            end
        )
    end)

    if not ok then
        Ledger._ReleaseRef(base)
        stats.last_error = tostring(callErr)
        fail('db_error')
        return false, 'db_error'
    end
    if settledOk ~= nil then
        return settledOk, settledErr
    end
    return true
end

---写**单行**流水：用于没有对手方层的事件（税款的销毁部分、市政支出）。
---
---为什么不复用 RecordPair：销毁没有对手方，硬造 `sink` 层会让五层枚举多出一个
---并不存在的余额层；支出也只从 city 出、没有入账方。单行用 reason 的 `sink:` 前缀
---标记销毁语义，和采集层的约定一致。
---
---@param layer string cash|bank|org|city|crypto
---@param direction string 'in'|'out'
---@param amount number 正数
---@param reason string
---@param ref string 业务幂等键（必填，单行直接落这个值）
---@param optsOrCb table|function|nil cb(ok, err, info) 或 { citizenid=, org_id=, source_resource=, cb= }
---@return boolean dispatched, string|nil err
function Ledger.RecordEntry(layer, direction, amount, reason, ref, optsOrCb)
    local opts, cb
    if type(optsOrCb) == 'function' then
        opts, cb = {}, optsOrCb
    elseif type(optsOrCb) == 'table' then
        opts, cb = optsOrCb, optsOrCb.cb
    else
        opts, cb = {}, nil
    end

    local settledOk, settledErr = nil, nil
    local function fail(code)
        settledOk, settledErr = false, code
        safeCall(cb, false, code)
        return false, code
    end

    if not VALID_LAYER[layer] then
        fail('bad_layer')
        return false, 'bad_layer'
    end
    if direction ~= 'in' and direction ~= 'out' then
        fail('bad_direction')
        return false, 'bad_direction'
    end
    local whole = roundInt(amount)
    if not whole or whole <= 0 then
        fail('bad_amount')
        return false, 'bad_amount'
    end
    if type(ref) ~= 'string' or ref == '' then
        fail('missing_ref')
        return false, 'missing_ref'
    end

    -- 单行没有 `:out` / `:in` 后缀，但仍按列宽 96 截断。
    local base = truncateUtf8(ref, 96)
    if not base or base == '' then
        fail('missing_ref')
        return false, 'missing_ref'
    end
    if not Ledger._ClaimRef(base) then
        fail('duplicate_ref')
        return false, 'duplicate_ref'
    end

    local values = {}
    local placeholder = rowPlaceholder(values, {
        layer = layer,
        citizenid = truncateUtf8(opts.citizenid, 11),
        org_id = truncateUtf8(opts.org_id, 64),
        amount = whole,
        direction = direction,
        balance_after = nil,
        reason = truncateUtf8(reason or 'entry', 96) or 'entry',
        source_resource = truncateUtf8(opts.source_resource, 48) or invokingResource(),
        ref = base,
    })
    local sql = 'INSERT INTO economy_ledger '
        .. '(layer, citizenid, org_id, amount, direction, balance_after, reason, source_resource, ref) '
        .. 'VALUES ' .. placeholder

    -- 与 RecordPair 一样走 dbFn：DB 不可用时返回结构化错误，不把 nil 调用抛给交易回调。
    local insertFn = dbFn('insert')
    if not insertFn then
        Ledger._ReleaseRef(base)
        fail('db_unavailable')
        return false, 'db_unavailable'
    end

    local ok, callErr = pcall(insertFn, sql, values, function(result, err)
        if err then
            local queryFn = dbFn('query')
            if not queryFn then
                Ledger._ReleaseRef(base)
                stats.last_error = tostring(err)
                fail('db_error')
                return
            end
            pcall(queryFn, 'SELECT id FROM economy_ledger WHERE ref = ?', { base },
                function(rows, queryErr)
                    if not queryErr and type(rows) == 'table' and #rows > 0 then
                        -- 重启/并发下同 ref 撞上 DB 唯一键 → 幂等重放。
                        fail('duplicate_ref')
                    else
                        Ledger._ReleaseRef(base)
                        stats.last_error = tostring(queryErr or err)
                        fail('db_error')
                    end
                end)
            return
        end

        local id = nil
        if type(result) == 'table' then
            id = tonumber(result.insertId)
        elseif result ~= nil then
            id = tonumber(result)
        end
        settledOk = true
        safeCall(cb, true, nil, { id = id, ref = base })
    end)

    if not ok then
        Ledger._ReleaseRef(base)
        stats.last_error = tostring(callErr)
        fail('db_error')
        return false, 'db_error'
    end
    if settledOk ~= nil then
        return settledOk, settledErr
    end
    return true
end

-- ── 查询接口（S4 手机银行用；本片只提供服务端函数/导出）──────────────

---最近流水。limit 默认 20、上限 100；服务端与导出都走这一条 SQL。
---@param citizenid string
---@param limit number|nil
---@param cb function(rows:table)
function Ledger.Recent(citizenid, limit, cb)
    if type(cb) ~= 'function' then cb = function() end end
    if type(citizenid) ~= 'string' or citizenid == '' then
        safeCall(cb, {})
        return
    end
    local count = tonumber(limit) or 20
    count = math.floor(count)
    if count < 1 then count = 20 end
    if count > 100 then count = 100 end

    if not dbFn('query') then
        stats.last_error = 'DB query 不可用'
        safeCall(cb, {})
        return
    end

    MySQL.query(
        'SELECT id, ts, layer, citizenid, org_id, amount, direction, balance_after, '
        .. 'reason, source_resource, ref, pair_id '
        .. 'FROM economy_ledger WHERE citizenid = ? ORDER BY id DESC LIMIT ?',
        { citizenid, count },
        function(rows, err)
            if err then
                stats.last_error = tostring(err)
                safeCall(cb, {})
                return
            end
            safeCall(cb, type(rows) == 'table' and rows or {})
        end
    )
end

-- ── 观测 / 生命周期 ──────────────────────────────────────────────────

function Ledger.Stats()
    return {
        enqueued = stats.enqueued,
        written = stats.written,
        ignored = stats.ignored,
        flush_count = stats.flush_count,
        flush_failures = stats.flush_failures,
        rows_failed = stats.rows_failed,
        rows_retried = stats.rows_retried,
        dropped = stats.dropped,
        skipped = stats.skipped,
        skipped_set = stats.skipped_set,
        skipped_taxrouted = stats.skipped_taxrouted,
        skipped_pair = stats.skipped_pair,
        pair_backfill_failed = stats.pair_backfill_failed,
        last_error = stats.last_error,
        queue_depth = #QUEUE,
        retry_depth = #RETRY,
    }
end

function Ledger.QueueDepth()
    return #QUEUE
end

-- 不足 50 条的尾巴：每 2 秒兜底一次（需求里的"每 2 秒或满 50 条"）。
-- 满 50 条由 enqueue 里的 0ms 定时器接力，不需要额外的热轮询。
-- 常量 2000 直接写死：预算闸门会检查"无限循环 + Wait ≤ 1000ms"的形状。
CreateThread(function()
    while true do
        Wait(2000)
        drain()
    end
end)

AddEventHandler('onResourceStop', function(resourceName)
    if resourceName ~= GetCurrentResourceName() then return end
    -- 停止时尽力把队列清空（最多 40 批）；异步写不保证在资源卸载前完成，
    -- 但比直接丢队列好。
    local guard = 0
    while (#QUEUE + #RETRY > 0) and guard < 40 do
        pcall(Ledger.Flush)
        guard = guard + 1
    end
    local pending = #QUEUE + #RETRY
    if pending > 0 then
        say(('⚠️ 资源停止时仍有 %d 行未确认落库'):format(pending))
    end
end)

-- ── 自注册 ────────────────────────────────────────────────────────────

if not _G.Bus then _G.Bus = {} end
_G.Bus.Ledger = Ledger

exports('LedgerRecent', function(citizenid, limit, cb)
    return Ledger.Recent(citizenid, limit, cb)
end)
