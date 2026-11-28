-- ============================================================================
-- EconomySnapshotService — 宏观快照落地（S3 / #434）
-- ============================================================================
-- `economy_snapshots` 表在 v2.0 就有了，但全仓没有写入者（经济审计 2026-11-28）。
-- 本文件是唯一写入者：每 10 分钟从 `economy_ledger` 聚合一次**本周累计**
-- （total_inflow / total_outflow / total_sink），再补上车辆/房产数量与全局乘数，
-- 用 `week_start` 唯一键 upsert —— 同周重复跑只会更新那一行，不会堆重复行。
--
-- 为什么不在交易热路径：聚合扫描的是 append-only 流水表，和逐笔交易无关；
-- 放在 10 分钟定时线程里，交易回调不付任何 SQL 成本。
--
-- “按周期增量”的落法：每次把本周（周一 00:00 本地时间起）的累计值覆盖进同一行；
-- 下一步（远端消费方）用相邻两次读数的差就能得到 10 分钟增量，而表里只保留一行/周。
--
-- 失败语义：DB 不可用时只打印并计数，不阻塞其它服务；下一次定时再试。
-- ============================================================================

local EconomySnapshots = {}

local FIRST_DELAY_MS = 60 * 1000

local stats = {
    generated = 0,
    failed = 0,
    last_error = nil,
    last_snapshot = nil,
}

-- ── DB 适配（与 LedgerService 同形：MySQL 缺失时返回 nil，不抛 nil 调用）──

local function dbFn(method)
    if type(MySQL) ~= 'table' then return nil end
    local fn = MySQL[method]
    if type(fn) ~= 'function' then return nil end
    return fn
end

local function safeCall(fn, ...)
    if type(fn) ~= 'function' then return end
    pcall(fn, ...)
end

local function say(message)
    print('[EconomySnapshot] ' .. message)
end

---自然周起点（周一 00:00，本地时区），返回 `YYYY-MM-DD` 与时间戳。
---os.date('*t').wday：周日=1、周一=2 … 周六=7；+5 % 7 得到“距周一的天数”。
---@param timestamp number|nil
---@return string dateText, number weekTs
function EconomySnapshots.WeekStart(timestamp)
    local ts = tonumber(timestamp) or os.time()
    local parts = os.date('*t', ts)
    local daysSinceMonday = (parts.wday + 5) % 7
    local monday = ts - daysSinceMonday * 86400
    local normalized = os.date('*t', monday)
    normalized.hour, normalized.min, normalized.sec = 0, 0, 0
    local weekTs = os.time(normalized)
    return os.date('%Y-%m-%d', weekTs), weekTs
end

---全局乘数：优先问 core_economy（与奖励网关同一单位：倍率，不是百分数）；
---资源不在时退回 convar（economy_global_multiplier > economy_reward_scale > 1.0）。
local function resolveGlobalMultiplier()
    if type(GetResourceState) == 'function' and GetResourceState('core_economy') == 'started' then
        local ok, value = pcall(function()
            return exports['core_economy']:GetGlobalMultiplier()
        end)
        local num = tonumber(value)
        if ok and num and num > 0 then
            return math.min(99.99, num)
        end
    end

    if type(GetConvarFloat) == 'function' then
        local manual = tonumber(GetConvarFloat('economy_global_multiplier', -1.0))
        if manual and manual > 0 then return math.min(99.99, manual) end
        local adaptive = tonumber(GetConvarFloat('economy_reward_scale', -1.0))
        if adaptive and adaptive > 0 then return math.min(99.99, adaptive) end
    end

    return 1.0
end

local LEDGER_AGGREGATE_SQL = [[
SELECT
  COALESCE(SUM(CASE WHEN direction = 'in'  THEN amount ELSE 0 END), 0) AS total_inflow,
  COALESCE(SUM(CASE WHEN direction = 'out' THEN amount ELSE 0 END), 0) AS total_outflow,
  COALESCE(SUM(CASE WHEN direction = 'out' AND reason LIKE 'sink:%' THEN amount ELSE 0 END), 0) AS total_sink
FROM economy_ledger
WHERE ts >= ?
]]

local ASSET_COUNT_SQL = [[
SELECT
  (SELECT COUNT(*) FROM player_vehicles) AS vehicle_count,
  (SELECT COUNT(*) FROM player_houses WHERE citizenid IS NOT NULL) AS house_count
]]

local UPSERT_SQL = [[
INSERT INTO economy_snapshots
  (week_start, total_inflow, total_outflow, total_sink,
   vehicle_count, house_count, global_multiplier, hot_activities, generated_at)
VALUES (?, ?, ?, ?, ?, ?, ?, NULL, CURRENT_TIMESTAMP)
ON DUPLICATE KEY UPDATE
  total_inflow = VALUES(total_inflow),
  total_outflow = VALUES(total_outflow),
  total_sink = VALUES(total_sink),
  vehicle_count = VALUES(vehicle_count),
  house_count = VALUES(house_count),
  global_multiplier = VALUES(global_multiplier),
  generated_at = CURRENT_TIMESTAMP
]]

---生成并 upsert 当前周的快照。
---@param cb function|nil cb(ok:boolean, snapshot:table|nil, err:string|nil)
---@return boolean dispatched
function EconomySnapshots.Generate(cb)
    local queryFn = dbFn('query')
    if not queryFn then
        stats.failed = stats.failed + 1
        stats.last_error = 'DB query 不可用'
        safeCall(cb, false, nil, stats.last_error)
        return false
    end

    local weekStart = EconomySnapshots.WeekStart(os.time())
    local since = weekStart .. ' 00:00:00'

    local ok, callErr = pcall(queryFn, LEDGER_AGGREGATE_SQL, { since }, function(rows, err)
        if err then
            stats.failed = stats.failed + 1
            stats.last_error = tostring(err)
            say('aggregate failed: ' .. stats.last_error)
            safeCall(cb, false, nil, stats.last_error)
            return
        end

        local row = type(rows) == 'table' and rows[1] or {}
        local inflow = tonumber(row.total_inflow) or 0
        local outflow = tonumber(row.total_outflow) or 0
        local sink = tonumber(row.total_sink) or 0

        pcall(queryFn, ASSET_COUNT_SQL, {}, function(assets, assetErr)
            if assetErr then
                stats.failed = stats.failed + 1
                stats.last_error = tostring(assetErr)
                say('asset count failed: ' .. stats.last_error)
                safeCall(cb, false, nil, stats.last_error)
                return
            end

            local assetRow = type(assets) == 'table' and assets[1] or {}
            local vehicleCount = tonumber(assetRow.vehicle_count) or 0
            local houseCount = tonumber(assetRow.house_count) or 0
            local multiplier = resolveGlobalMultiplier()

            local snapshot = {
                week_start = weekStart,
                total_inflow = math.floor(inflow),
                total_outflow = math.floor(outflow),
                total_sink = math.floor(sink),
                vehicle_count = vehicleCount,
                house_count = houseCount,
                global_multiplier = multiplier,
            }

            local insertFn = dbFn('insert')
            if not insertFn then
                stats.failed = stats.failed + 1
                stats.last_error = 'DB insert 不可用'
                safeCall(cb, false, nil, stats.last_error)
                return
            end

            local insertOk, insertErr = pcall(insertFn, UPSERT_SQL, {
                snapshot.week_start,
                snapshot.total_inflow,
                snapshot.total_outflow,
                snapshot.total_sink,
                snapshot.vehicle_count,
                snapshot.house_count,
                snapshot.global_multiplier,
            }, function(_, writeErr)
                if writeErr then
                    stats.failed = stats.failed + 1
                    stats.last_error = tostring(writeErr)
                    say('upsert failed: ' .. stats.last_error)
                    safeCall(cb, false, nil, stats.last_error)
                    return
                end

                stats.generated = stats.generated + 1
                stats.last_snapshot = snapshot
                say(('week %s | in=%d out=%d sink=%d vehicles=%d houses=%d mult=%.2f')
                    :format(snapshot.week_start, snapshot.total_inflow, snapshot.total_outflow,
                        snapshot.total_sink, snapshot.vehicle_count, snapshot.house_count,
                        snapshot.global_multiplier))
                safeCall(cb, true, snapshot, nil)
            end)
            if not insertOk then
                stats.failed = stats.failed + 1
                stats.last_error = tostring(insertErr)
                say('upsert pcall failed: ' .. stats.last_error)
                safeCall(cb, false, nil, stats.last_error)
            end
        end)
    end)

    if not ok then
        stats.failed = stats.failed + 1
        stats.last_error = tostring(callErr)
        say('aggregate pcall failed: ' .. stats.last_error)
        safeCall(cb, false, nil, stats.last_error)
        return false
    end
    return true
end

---观测数据（排障用）。
function EconomySnapshots.Stats()
    return {
        generated = stats.generated,
        failed = stats.failed,
        last_error = stats.last_error,
        last_snapshot = stats.last_snapshot,
    }
end

-- ── 定时线程：不在交易热路径 ──────────────────────────────────────────
-- 首跑等 60 秒，避开资源启动时的 DB 争抢；之后每 10 分钟一次。
CreateThread(function()
    Wait(FIRST_DELAY_MS)
    while true do
        EconomySnapshots.Generate()
        -- 字面量常量表达式：预算闸门能算出 600000ms（慢轮询），
        -- 用变量会让它落进 polling_loops_unknown_interval。
        Wait(10 * 60 * 1000)
    end
end)

-- ── 自注册 ────────────────────────────────────────────────────────────

if not _G.Bus then _G.Bus = {} end
_G.Bus.EconomySnapshots = EconomySnapshots

AddEventHandler('onResourceStart', function(resourceName)
    if resourceName ~= GetCurrentResourceName() then return end
    if not _G.Bus then _G.Bus = {} end
    _G.Bus.EconomySnapshots = EconomySnapshots
    print('[EconomySnapshot] ✅ 宏观快照已注册（每 10 分钟 upsert economy_snapshots）')
end)
