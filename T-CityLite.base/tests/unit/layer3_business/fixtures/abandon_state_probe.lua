-- tests/unit/layer3_business/fixtures/abandon_state_probe.lua
--
-- 真加载 custom-quest 的 quest_cache.lua / quest_db.lua / quest_manager.lua，
-- 用内存版 player_quests 覆盖 #491 的读路径契约：
--
--   1. AbandonQuest 的四种状态（active / completed / abandoned / 不存在）都返回
--      (false, '<可读原因>')，绝不把 Lua 异常抛给手机侧；
--   2. 完成任务后 GetActiveQuests 必须不再列出该任务（DB 行是唯一真相）；
--   3. 反向控制：如果 status 写入没生效（等价于删掉 UPDATE 里的 SET status），
--      GetActiveQuests 必须仍能列出它 —— 否则第 2 条断言等于没测。
--
-- MySQL 桩刻意保留两种形状：
--   * MySQL.Async.* 只有回调（真 oxmysql 的回调永远晚于函数返回）；
--   * MySQL.query.await 才是同步读路径（生产里 GetActiveQuests 走这条）。
-- 输出协议：每行 `KEY|VALUE`，由 lua_probe.run_probe 解析。

local RES = arg[1] or error('need resource dir')

local OUT = {}
local function emit(key, value)
    OUT[#OUT + 1] = tostring(key) .. '|' .. tostring(value)
end

-- ── 内存态 ────────────────────────────────────────────────────────────
-- rows[quest_id] = { citizenid, status, current_step }
local state = {
    rows = {},
    players = {},
    disableStatusWrite = false,   -- 反向控制：模拟「完成写库没生效」
    queryCount = 0,
}

local function makePlayer(source)
    return {
        PlayerData = {
            source = source,
            citizenid = 'CID' .. tostring(source),
            job = { name = 'unemployed' },
            metadata = {},
            money = { cash = 0, bank = 0 },
        },
        Functions = {},
    }
end
state.players[1] = makePlayer(1)

-- ── FiveM 桩 ──────────────────────────────────────────────────────────
local QBCore = {
    Functions = {
        GetPlayer = function(source) return state.players[tonumber(source) or -1] end,
        GetPlayerByCitizenId = function(citizenid)
            for _, player in pairs(state.players) do
                if player.PlayerData.citizenid == citizenid then return player end
            end
            return nil
        end,
        Notify = function() end,
        HasPermission = function() return false end,
    },
    Shared = { Round = function(value) return math.floor(value + 0.5) end },
}

exports = setmetatable({}, {
    __index = function(_, name)
        if name == 'qb-core' then
            return {
                GetCoreObject = function() return QBCore end,
                GetPlayer = function(_, source) return state.players[tonumber(source) or -1] end,
            }
        end
        -- story-engine 之类的可选依赖：任何方法都返回 true，不参与本探针断言
        return setmetatable({}, { __index = function() return function() return true end end })
    end,
    __call = function() return true end,
})

Config = {
    Quest = {
        Enabled = true,
        MaxActiveQuests = 3,
        Events = {
            QUEST_ACCEPTED = 'quest:client:accepted',
            QUEST_COMPLETED = 'quest:client:completed',
            QUEST_FAILED = 'quest:client:failed',
            QUEST_ABANDONED = 'quest:client:abandoned',
            QUEST_STEP_ADVANCED = 'quest:client:stepAdvanced',
        },
        Cache = { ActiveQuestTTL = 1800, CooldownTTL = 300 },
    },
}

-- 两条模板：q1 用于四态；hotdog_shift 的最后一个步骤用于完成契约。
local TEMPLATES = {
    q1 = {
        id = 'q1', title = 'Probe Quest', steps = {},
        conditions = {}, rewards = {},
    },
    hotdog_shift = {
        id = 'hotdog_shift', title = '热狗摊 · 一班',
        steps = {
            { id = 'step_rent_cart', type = 'reach', title = '租车' },
            { id = 'step_sell', type = 'vendor', title = '开卖' },
            { id = 'step_return_cart', type = 'reach', title = '还车' },
        },
        conditions = { cooldown_hours = 0 },
        rewards = { money = { type = 'bank', min = 1, max = 1 } },
    },
}
QuestRegistry = {
    GetTemplate = function(questId) return TEMPLATES[questId] end,
}

QuestSecurity = {
    ResetStepAttempts = function() end,
    IsExportAllowed = function() return true end,
}
QuestRewards = {
    granted = 0,
    GrantRewards = function() QuestRewards.granted = QuestRewards.granted + 1 return true end,
}

GetConvar = function(_, default) return default or '' end
GetConvarInt = function(_, default) return default or 0 end
GetCurrentResourceName = function() return 'custom-quest' end
GetPlayerName = function(source) return 'player' .. tostring(source) end
GetPlayerPed = function() return 0 end
GetEntityCoords = function() return { x = 0.0, y = 0.0, z = 0.0 } end
CreateThread = function() end          -- quest_cache 的清理线程：不要真跑
Wait = function() end
Citizen = { CreateThread = CreateThread, Wait = Wait }
RegisterNetEvent = function() end
AddEventHandler = function() end
TriggerClientEvent = function() end
TriggerServerEvent = function() end
TriggerEvent = function() end
SetTimeout = function() end
vector3 = function(x, y, z) return { x = x, y = y, z = z } end
json = { encode = function() return '{}' end, decode = function() return {} end }
print = function() end

-- ── MySQL 桩 ──────────────────────────────────────────────────────────
-- 同步读：生产读路径只能走这里（MySQL.query.await）。
MySQL = { Async = {}, query = {} }

function MySQL.query.await(sql, params)
    state.queryCount = state.queryCount + 1
    local rows = {}
    if not sql:find('FROM player_quests', 1, true) then return rows end

    if sql:find('SELECT status', 1, true) then
        local questId = params[2]
        local row = state.rows[questId]
        if row and row.citizenid == params[1] then
            rows[1] = { status = row.status }
        end
        return rows
    end

    -- 活跃列表：只认 status='in_progress'
    local wantStatus = params[2]
    for questId, row in pairs(state.rows) do
        if row.citizenid == params[1] and row.status == wantStatus then
            rows[#rows + 1] = {
                quest_id = questId,
                status = row.status,
                current_step = row.current_step or 'step1',
                progress_data = '{}',
                started_at = '2026-12-05 11:51:22',
            }
        end
    end
    table.sort(rows, function(a, b) return a.quest_id < b.quest_id end)
    return rows
end

-- 异步写：CompleteQuest / LogEvent / AbandonQuest 都走这里。
-- 回调立刻执行（探针不需要模拟线程调度），但读路径不依赖回调 —— 这正是要点。
function MySQL.Async.execute(sql, params, cb)
    local affected = 0
    if sql:find('UPDATE player_quests', 1, true) and not state.disableStatusWrite then
        local setStatus = params[1]
        local citizenid = params[2]
        local questId = params[3]
        local fromStatus = params[4]
        local row = state.rows[questId]
        if row and row.citizenid == citizenid and row.status == fromStatus then
            row.status = setStatus
            affected = 1
        end
    end
    if cb then cb(affected) end
end

function MySQL.Async.fetchAll(sql, params, cb)
    -- 真 oxmysql 的回调在查询函数返回后才执行：这里保留空回调，
    -- 证明「把 Async 当同步 fallback」读不到任何东西。
    if cb then cb({}) end
end
function MySQL.Async.fetchScalar(_, _, cb) if cb then cb(nil) end end
function MySQL.Async.insert(_, _, cb) if cb then cb(1) end end

-- ── 加载被测源码（顺序与 fxmanifest 一致）────────────────────────────
local function load(path)
    assert(loadfile(path))()
end
load(RES .. '/server/quest_cache.lua')
load(RES .. '/server/quest_db.lua')
load(RES .. '/server/quest_manager.lua')

local CID = 'CID1'

local function reset(questStatus, warmCache)
    state.rows = {}
    if questStatus then
        state.rows.q1 = {
            citizenid = CID, status = questStatus, current_step = 'step1',
        }
    end
    if warmCache then
        -- 模拟接取/推进时写进内存的条目：DB 已经变了，这份内存还停在 in_progress
        QuestCache.SetActiveQuests(CID, {
            { quest_id = 'q1', status = 'in_progress', current_step = 'step1', progress_data = '{}' },
        })
    else
        QuestCache.InvalidateActive(CID)
    end
end

local function callAbandon()
    local ok, success, message, code = pcall(QuestManager.AbandonQuest, 1, 'q1')
    return ok, success, message, code
end

local function report(tag, ok, success, message, code)
    emit(tag .. '_THREW', not ok)
    emit(tag .. '_ACTION', tostring(success))
    emit(tag .. '_MSG', tostring(message))
    emit(tag .. '_CODE', tostring(code))
    emit(tag .. '_DB_STATUS', state.rows.q1 and state.rows.q1.status or 'nil')
end

-- 1) active：DB 行 in_progress（缓存冷）→ 必须放弃成功
reset('in_progress', false)
local ok, success, message, code = callAbandon()
report('ACTIVE', ok, success, message, code)

-- 2) completed：DB 行 completed → (false, 'Quest already completed', 'not_active')
reset('completed', false)
ok, success, message, code = callAbandon()
report('COMPLETED', ok, success, message, code)

-- 3) abandoned
reset('abandoned', false)
ok, success, message, code = callAbandon()
report('ABANDONED', ok, success, message, code)

-- 4) 不存在：DB 里没有这个任务 → not_found（不是 not_active）
reset(nil, false)
ok, success, message, code = callAbandon()
report('MISSING', ok, success, message, code)

-- 5) 陈旧缓存必须被 DB 真相纠正（#491 的读路径）
reset('completed', true)
emit('STALE_CACHE_SEED_COUNT', #(QuestCache.GetActiveQuests(CID) or {}))
local staleList = QuestManager.GetActiveQuests(1) or {}
emit('STALE_CACHE_LIST_COUNT', #staleList)
emit('STALE_CACHE_IS_ACTIVE', tostring(QuestManager.IsQuestActive(1, 'q1')))

-- 6) 完成契约：推进最后一步 → DB 写 completed → GetActiveQuests 必须为空
state.rows = {
    hotdog_shift = {
        citizenid = CID, status = 'in_progress', current_step = 'step_return_cart',
    },
}
QuestCache.SetActiveQuests(CID, {
    { quest_id = 'hotdog_shift', status = 'in_progress', current_step = 'step_return_cart', progress_data = '{}' },
})
local advanced = QuestManager.AdvanceStep(CID, 'hotdog_shift', 'step_return_cart')
emit('COMPLETE_ADVANCED', tostring(advanced))
emit('COMPLETE_DB_STATUS', state.rows.hotdog_shift.status)
local afterComplete = QuestManager.GetActiveQuests(1) or {}
local listed = false
for _, quest in ipairs(afterComplete) do
    if quest.quest_id == 'hotdog_shift' then listed = true end
end
emit('COMPLETE_LIST_COUNT', #afterComplete)
emit('COMPLETE_STILL_LISTED', tostring(listed))

-- 7) 反向控制：同样的完成流程，但 UPDATE 的 status 写入不生效。
--    若把 quest_db.lua 的 `SET status = ?` 删掉，这里就会列出任务 —— 断言才会红。
state.rows = {
    hotdog_shift = {
        citizenid = CID, status = 'in_progress', current_step = 'step_return_cart',
    },
}
QuestCache.InvalidateActive(CID)
state.disableStatusWrite = true
QuestManager.AdvanceStep(CID, 'hotdog_shift', 'step_return_cart')
state.disableStatusWrite = false
local brokenList = QuestManager.GetActiveQuests(1) or {}
local brokenListed = false
for _, quest in ipairs(brokenList) do
    if quest.quest_id == 'hotdog_shift' then brokenListed = true end
end
emit('BROKEN_COMPLETE_DB_STATUS', state.rows.hotdog_shift.status)
emit('BROKEN_COMPLETE_LIST_COUNT', #brokenList)
emit('BROKEN_COMPLETE_STILL_LISTED', tostring(brokenListed))

io.write(table.concat(OUT, '\n'), '\n')
