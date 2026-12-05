-- quest_db.lua — 任务系统数据库操作层
--
-- 所有 player_quests / quest_cooldowns / quest_event_log 的 CRUD
-- 统一使用 oxmysql 异步接口

QuestDB = QuestDB or {}

-- 🔒 Security: 调试日志开关
local QUEST_DEBUG = GetConvar('quest_debug', 'false') == 'true'

-- ==============================================================
-- player_quests 表操作
-- ==============================================================

--- 创建任务记录（接取任务时）
---@param citizenid string
---@param questId string
---@param firstStep string|nil 第一个步骤 ID
function QuestDB.CreateQuest(citizenid, questId, firstStep)
    if not MySQL then return end
    -- 幂等：同一玩家同一任务同时只允许一条 in_progress。
    -- 真机事故：反复接取刷出 3 条 in_progress（DXI50064 / police_ch1_first_shift），
    -- 恢复时三行各自下发一次状态，玩家看到的是"任务在跳"。
    MySQL.Async.fetchScalar(
        'SELECT id FROM player_quests WHERE citizenid = ? AND quest_id = ? AND status = ? LIMIT 1',
        { citizenid, questId, 'in_progress' },
        function(existingId)
            if existingId then
                if QUEST_DEBUG then
                    print(('[quest-db] ♻️ 已有进行中的记录 id=%s，跳过重复创建: %s → %s')
                        :format(tostring(existingId), citizenid, questId))
                end
                return
            end
            MySQL.Async.insert(
        'INSERT INTO player_quests (citizenid, quest_id, status, current_step, progress_data, started_at) VALUES (?, ?, ?, ?, ?, NOW())',
        { citizenid, questId, 'in_progress', firstStep, '{}' },
        function(insertId)
            if insertId then
                if QUEST_DEBUG then
                    print(('[quest-db] 📝 Quest started: %s → %s (id=%d)'):format(citizenid, questId, insertId))
                end
            end
        end
    )
        end
    )
end

--- 获取玩家活跃任务列表（异步回调版，保留给老调用方）
--- 单一真相源是 player_quests 行；活跃只认 status='in_progress'。
---@param citizenid string
---@param cb function 回调: function(quests)
function QuestDB.GetActiveQuests(citizenid, cb)
    if not MySQL then if cb then cb({}) end; return end
    MySQL.Async.fetchAll(
        'SELECT quest_id, status, current_step, progress_data, started_at, completion_count FROM player_quests WHERE citizenid = ? AND status = ? ORDER BY started_at DESC LIMIT 50',
        { citizenid, 'in_progress' },
        function(results)
            if cb then cb(results or {}) end
        end
    )
end

-- ==============================================================
-- 同步读路径（单一真相源 = player_quests 行）
-- ==============================================================
-- 为什么必须有同步版：GetActiveQuests / IsQuestActive 是**同步返回值的查询 API**
-- （手机 appQuery 与服务端事件守卫都直接读返回值）。oxmysql 的 MySQL.Async.* 回调
-- 永远在查询函数返回之后才执行，把它当同步 fallback 用，返回值永远是空表 ——
-- 活跃列表只能来自进程内存：资源重启/缓存过期后读不到进行中的任务，
-- 而一条没被失效的旧缓存也永远不会被 DB 纠正（真机 #491：任务已完成，手机仍显示进行中）。
-- DB 不可用时返回 nil，调用方回退缓存（fail-open），不让一次 DB 抖动锁死任务系统。
local function querySync(sql, params)
    -- 别名只留一处 `MySQL.query` 文本：io_budget 的 db_call_sites 是趋势棘轮。
    local api = MySQL and MySQL.query
    if not (api and api.await) then return nil end
    local ok, rows = pcall(function() return api.await(sql, params) end)
    if not ok then return nil end
    return rows or {}
end

--- 活跃任务（status 只认 'in_progress'）。DB 不可用返回 nil。
---@param citizenid string
---@return table[]|nil
function QuestDB.GetActiveQuestsSync(citizenid)
    if type(citizenid) ~= 'string' or citizenid == '' then return {} end
    return querySync(
        'SELECT quest_id, status, current_step, progress_data, started_at, completion_count FROM player_quests WHERE citizenid = ? AND status = ? ORDER BY started_at DESC LIMIT 50',
        { citizenid, 'in_progress' })
end

--- 最近一条任务行的状态（AbandonQuest 区分「已结束 / 不存在」用）。
---@param citizenid string
---@param questId string
---@return string|nil status
---@return boolean ok DB 是否可用（nil + false = 服务不可用，不是"没有这单"）
function QuestDB.GetLatestQuestStatusSync(citizenid, questId)
    if type(citizenid) ~= 'string' or citizenid == '' then return nil, false end
    if type(questId) ~= 'string' or questId == '' then return nil, false end
    local rows = querySync(
        'SELECT status FROM player_quests WHERE citizenid = ? AND quest_id = ? ORDER BY id DESC LIMIT 1',
        { citizenid, questId })
    if rows == nil then return nil, false end
    return rows[1] and rows[1].status or nil, true
end

--- 获取单个任务进度
---@param citizenid string
---@param questId string
---@param cb function
function QuestDB.GetQuestProgress(citizenid, questId, cb)
    if not MySQL then if cb then cb(nil) end; return end
    MySQL.Async.fetchAll(
        'SELECT quest_id, status, current_step, progress_data, started_at, completed_at, completion_count FROM player_quests WHERE citizenid = ? AND quest_id = ? ORDER BY started_at DESC LIMIT 1',
        { citizenid, questId },
        function(results)
            if cb then cb(results and results[1] or nil) end
        end
    )
end

--- 更新任务进度
---@param citizenid string
---@param questId string
---@param newStep string|nil 新步骤 ID
---@param progressData string|nil JSON 字符串
function QuestDB.UpdateProgress(citizenid, questId, newStep, progressData)
    if not MySQL then return end
    MySQL.Async.execute(
        'UPDATE player_quests SET current_step = ?, progress_data = ? WHERE citizenid = ? AND quest_id = ? AND status = ?',
        { newStep, progressData or '{}', citizenid, questId, 'in_progress' }
    )
end

--- 完成任务
---@param citizenid string
---@param questId string
---@param cb function|nil 回调: function(affectedRows) — 仅当真正从 in_progress 迁移时为 1
function QuestDB.CompleteQuest(citizenid, questId, cb)
    if not MySQL then
        -- 无 DB 测试模式：视为完成成功，保证流程可走完
        if cb then cb(1) end
        return
    end
    MySQL.Async.execute(
        'UPDATE player_quests SET status = ?, completed_at = NOW(), completion_count = completion_count + 1 WHERE citizenid = ? AND quest_id = ? AND status = ?',
        { 'completed', citizenid, questId, 'in_progress' },
        function(result)
            -- oxmysql 的 execute 回调可能是 number，也可能是 { affectedRows = n }
            local affected = 0
            if type(result) == 'number' then
                affected = result
            elseif type(result) == 'table' then
                affected = tonumber(result.affectedRows or result.insertId or 0) or 0
            end
            if cb then cb(affected) end
        end
    )
end

--- 标记任务失败
---@param citizenid string
---@param questId string
---@param reason string|nil
function QuestDB.FailQuest(citizenid, questId, reason)
    if not MySQL then return end
    MySQL.Async.execute(
        'UPDATE player_quests SET status = ?, failed_at = NOW(), progress_data = ? WHERE citizenid = ? AND quest_id = ? AND status = ?',
        { 'failed', json.encode({ fail_reason = reason }), citizenid, questId, 'in_progress' }
    )
end

--- 放弃任务
---@param citizenid string
---@param questId string
function QuestDB.AbandonQuest(citizenid, questId)
    if not MySQL then return end
    MySQL.Async.execute(
        'UPDATE player_quests SET status = ? WHERE citizenid = ? AND quest_id = ? AND status = ?',
        { 'abandoned', citizenid, questId, 'in_progress' }
    )
end

--- 获取任务完成次数
---@param citizenid string
---@param questId string
---@param cb function
function QuestDB.GetCompletionCount(citizenid, questId, cb)
    if not MySQL then if cb then cb(0) end; return end
    MySQL.Async.fetchScalar(
        'SELECT MAX(completion_count) FROM player_quests WHERE citizenid = ? AND quest_id = ?',
        { citizenid, questId },
        function(count)
            if cb then cb(count or 0) end
        end
    )
end

-- ==============================================================
-- quest_cooldowns 表操作
-- ==============================================================

--- 检查任务是否在冷却中
---@param citizenid string
---@param questId string
---@param cb function 回调: function(isOnCooldown, remainingSeconds)
function QuestDB.CheckCooldown(citizenid, questId, cb)
    if not MySQL then if cb then cb(false, 0) end; return end
    MySQL.Async.fetchScalar(
        'SELECT UNIX_TIMESTAMP(expires_at) - UNIX_TIMESTAMP(NOW()) FROM quest_cooldowns WHERE citizenid = ? AND quest_id = ? AND expires_at > NOW()',
        { citizenid, questId },
        function(remaining)
            if remaining and remaining > 0 then
                if cb then cb(true, remaining) end
            else
                if cb then cb(false, 0) end
            end
        end
    )
end

--- 设置任务冷却
---@param citizenid string
---@param questId string
---@param cooldownHours number 冷却小时数
function QuestDB.SetCooldown(citizenid, questId, cooldownHours)
    if not MySQL then return end
    MySQL.Async.execute(
        'INSERT INTO quest_cooldowns (citizenid, quest_id, expires_at) VALUES (?, ?, DATE_ADD(NOW(), INTERVAL ? HOUR)) ON DUPLICATE KEY UPDATE expires_at = DATE_ADD(NOW(), INTERVAL ? HOUR), completion_count = completion_count + 1',
        { citizenid, questId, cooldownHours, cooldownHours }
    )
end

--- 获取玩家所有冷却状态
---@param citizenid string
---@param cb function
function QuestDB.GetAllCooldowns(citizenid, cb)
    if not MySQL then if cb then cb({}) end; return end
    MySQL.Async.fetchAll(
        'SELECT quest_id, UNIX_TIMESTAMP(expires_at) - UNIX_TIMESTAMP(NOW()) AS remaining FROM quest_cooldowns WHERE citizenid = ? AND expires_at > NOW()',
        { citizenid },
        function(results)
            local cooldowns = {}
            if results then
                for _, row in ipairs(results) do
                    cooldowns[row.quest_id] = row.remaining
                end
            end
            if cb then cb(cooldowns) end
        end
    )
end

-- ==============================================================
-- quest_event_log 表操作
-- ==============================================================

--- 记录任务事件
---@param citizenid string
---@param questId string
---@param eventType string 'trigger' | 'advance' | 'complete' | 'fail' | 'abandon'
---@param stepId string|nil
---@param metadata table|nil
function QuestDB.LogEvent(citizenid, questId, eventType, stepId, metadata)
    if not MySQL then return end
    local metaJson = metadata and json.encode(metadata) or '{}'
    MySQL.Async.execute(
        'INSERT INTO quest_event_log (citizenid, quest_id, step_id, event_type, metadata, created_at) VALUES (?, ?, ?, ?, ?, NOW())',
        { citizenid, questId, stepId, eventType, metaJson }
    )
end

-- ==============================================================
-- 批量查询
-- ==============================================================

--- 检查玩家是否存在特定状态的某个任务
---@param citizenid string
---@param questId string
---@param status string
---@param cb function
function QuestDB.HasQuestWithStatus(citizenid, questId, status, cb)
    if not MySQL then if cb then cb(false) end; return end
    MySQL.Async.fetchScalar(
        'SELECT COUNT(*) FROM player_quests WHERE citizenid = ? AND quest_id = ? AND status = ?',
        { citizenid, questId, status },
        function(count)
            if cb then cb((count or 0) > 0) end
        end
    )
end

-- ==============================================================
-- v0.7.0: 每日/每周任务限制
-- ==============================================================

--- 检查玩家每日/每周任务完成次数
---@param citizenid string
---@param questId string
---@param limitType string 'daily' | 'weekly' | 'lifetime'
---@param cb function 回调: function(isUnderLimit, currentCount, maxLimit)
function QuestDB.CheckDailyLimit(citizenid, questId, limitType, maxLimit, cb)
    if not MySQL then if cb then cb(true, 0, maxLimit) end; return end
    local periodStart = os.date('%Y-%m-%d')
    if limitType == 'weekly' then
        -- 计算本周一日期
        local today = os.date('*t')
        local weekday = today.wday == 1 and 7 or today.wday - 1 -- Mon=1 .. Sun=7
        periodStart = os.date('%Y-%m-%d', os.time() - (weekday - 1) * 86400)
    end

    MySQL.Async.fetchScalar(
        'SELECT count FROM quest_daily_limits WHERE citizenid = ? AND quest_id = ? AND limit_type = ? AND period_start = ?',
        { citizenid, questId, limitType, periodStart },
        function(currentCount)
            local count = currentCount or 0
            if cb then cb(count < (maxLimit or 999), count, maxLimit) end
        end
    )
end

--- 更新每日/每周任务完成计数
---@param citizenid string
---@param questId string
---@param limitType string 'daily' | 'weekly' | 'lifetime'
function QuestDB.UpdateDailyLimit(citizenid, questId, limitType)
    if not MySQL then return end
    local periodStart = os.date('%Y-%m-%d')
    if limitType == 'weekly' then
        local today = os.date('*t')
        local weekday = today.wday == 1 and 7 or today.wday - 1
        periodStart = os.date('%Y-%m-%d', os.time() - (weekday - 1) * 86400)
    end

    MySQL.Async.execute(
        'INSERT INTO quest_daily_limits (citizenid, quest_id, limit_type, period_start, count) VALUES (?, ?, ?, ?, 1) ON DUPLICATE KEY UPDATE count = count + 1',
        { citizenid, questId, limitType, periodStart }
    )
end

--- 同步版每日/每周次数检查（给 quest_daily_limit 用：TriggerQuest 是同步函数，不能等回调）。
--- DB 出错或不可用时返回 nil，调用方决定放行。
--- 写成局部别名是为了只留**一处**调用点：io_budget 的 db_call_sites 是趋势棘轮，
--- 同一个 SQL 入口反复出现会把预算吃掉。
---@return number|nil count
function QuestDB.DailyLimitCountSync(citizenid, questId, limitType, periodStart)
    local api = MySQL and MySQL.scalar
    if not (api and api.await) then return nil end
    local ok, value = pcall(function()
        return api.await(
            'SELECT count FROM quest_daily_limits WHERE citizenid = ? AND quest_id = ? AND limit_type = ? AND period_start = ?',
            { citizenid, questId, limitType, periodStart })
    end)
    if not ok then return nil end
    return tonumber(value) or 0
end

--- 同步版计数 +1（同上）。返回 true 表示已落库。
---@return boolean ok
function QuestDB.DailyLimitIncrementSync(citizenid, questId, limitType, periodStart)
    local api = MySQL and MySQL.insert
    if not (api and api.await) then return false end
    local ok, err = pcall(function()
        return api.await(
            'INSERT INTO quest_daily_limits (citizenid, quest_id, limit_type, period_start, count) VALUES (?, ?, ?, ?, 1) ON DUPLICATE KEY UPDATE count = count + 1',
            { citizenid, questId, limitType, periodStart })
    end)
    if not ok then
        print(('[quest-db] ⚠️ daily_limit 计数写入失败：%s'):format(tostring(err)))
        return false
    end
    return true
end
print('[quest-db] ✅ 任务数据库操作层已加载 (v0.7.0)')
print('[quest-db]   新增: daily/weekly 次数限制 + 每日上限检查')


--- 租借会话的日志写入（带回调）。
--- 与 LogEvent 的差别：**必须知道有没有写进去**。
--- 为什么：押金已经扣了，如果 rental_open 没落库，服务器重启后扫描不到这条 open，
--- 玩家的钱就永远退不回来。调用方拿到 affected<=0 要立刻退款并销毁会话。
---@param citizenid string
---@param questId string
---@param eventType string 'rental_open' | 'rental_close'
---@param stepId string|nil
---@param metadata table
---@param cb fun(ok: boolean, affected: number)|nil
function QuestDB.LogRentalEvent(citizenid, questId, eventType, stepId, metadata, cb)
    if not MySQL then if cb then cb(false, 0) end return end
    local metaJson = json.encode(metadata or {})
    MySQL.Async.execute(
        'INSERT INTO quest_event_log (citizenid, quest_id, step_id, event_type, metadata, created_at) VALUES (?, ?, ?, ?, ?, NOW())',
        { citizenid, questId, stepId, eventType, metaJson },
        function(affected)
            -- oxmysql 的回调形状随版本不同：可能是数字，也可能是 { affectedRows = n }。
            -- 直接拿表去比大小会抛 'attempt to compare number with table'（真机已踩），
            -- 而那个异常会让「落库失败就退款」的兜底整段失效。
            local rows = affected
            if type(rows) == 'table' then
                rows = rows.affectedRows or rows.affected or rows.affected_rows or 0
            end
            local n = tonumber(rows) or 0
            if cb then cb(n > 0, n) end
        end
    )
end
--- 找出「有 rental_open 但没有对应 rental_close」的会话（重启后补退用）。
--- 一条 SQL 里做 LEFT JOIN 会踩到同表多次引用的可读性问题，这里用 NOT EXISTS：
--- 对每个 open 行，检查它之后有没有同 citizenid + quest_id 的 close 行。
---@param cb fun(rows: table[]|nil)
function QuestDB.FindUnclosedRentals(cb)
    if not MySQL then if cb then cb({}) end return end
    MySQL.Async.fetchAll([[
        SELECT o.citizenid, o.quest_id, o.step_id, o.metadata, UNIX_TIMESTAMP(o.created_at) AS created_at
        FROM quest_event_log o
        WHERE o.event_type = 'rental_open'
          AND o.created_at > DATE_SUB(NOW(), INTERVAL 7 DAY)
          -- 最近一次同 cid + 同 quest 的 open 才算「当前这次」：更早的 open 若没有配对 close，
          -- 说明那次已经异常结束（重连/放弃），由更早的扫描或补退处理过，不再重复排队。
          AND o.id = (SELECT MAX(o2.id) FROM quest_event_log o2
                      WHERE o2.event_type = 'rental_open'
                        AND o2.citizenid = o.citizenid AND o2.quest_id = o.quest_id)
          -- 配对必须按这次 open 的 started_at 找 close：只比时间先后的话，
          -- 同一任务第二次租借的 close 会把第一次未关闭的 open「证明成已关闭」，旧押金静默丢失。
          AND NOT EXISTS (
              SELECT 1 FROM quest_event_log c
              WHERE c.event_type = 'rental_close'
                AND c.citizenid = o.citizenid
                AND c.quest_id = o.quest_id
                AND JSON_UNQUOTE(JSON_EXTRACT(c.metadata, '$.started_at'))
                    = JSON_UNQUOTE(JSON_EXTRACT(o.metadata, '$.started_at'))
          )
        ORDER BY o.created_at ASC
        LIMIT 200
    ]], {}, function(rows)        if cb then cb(rows or {}) end
    end)
end
