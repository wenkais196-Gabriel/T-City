-- tests/fixtures/quest_availability_harness.lua
-- 由 test_quest_availability.py 用 lua5.4 执行：桩好依赖后 dofile 目标模块，跑一组用例。
-- __MODULE__ 会被替换成被测文件的绝对路径。
__cases = {}

local function emit(name, ok, code, msg)
    __cases[#__cases + 1] = string.format("%s|%s|%s|%s", name, tostring(ok), tostring(code or ""), tostring(msg or ""))
end

__state = {
    tags_match = true,
    police_on_duty = 3,
    has_license = true,
    active = false,
    on_cooldown = false,
    remaining = 0,
    career_missing = false,
    cert_missing = false,
    arc_completed = true,      -- prerequisite_arc 用的"前置线是否完成"
    arc_done = false,          -- story_arc：这条线自己是否已通关
    arc_enabled = true,
    story_missing = false,
    metadata = {},
    -- 活跃任务列表 + 模拟的 DB 读次数（QuestManager 的两个入口在生产里都同步读库）
    active_list = {},
    db_reads = 0,
}

exports = setmetatable({}, {
    __index = function(_, resource)
        if resource == 'custom-career' then
            if __state.career_missing then return nil end
            -- 记下真实收到的参数：callExport 走的是 
            -- exports['res']:Method(...) 的约定（第一个参数是 proxy 自己，必须被吃掉），
            -- 参数一旦错位，真实环境里会把 source 当成 tags、把 tags 丢掉。
            return { PlayerMatchesTags = function(_, src, tags)
                __state.last_src = src
                __state.last_tags = tags
                return __state.tags_match
            end }
        elseif resource == 'custom-certificates' then
            if __state.cert_missing then return nil end
            return { HasLicense = function(_, _, _) return __state.has_license end }
        elseif resource == 'story-engine' then
            if __state.story_missing then return nil end
            return {
                -- IsArcCompleted 有两个用途：查"前置线"和查"这条线自己通关没有"
                IsArcCompleted = function(_, _, id)
                    if id == 'police' then return __state.arc_completed or __state.arc_done end
                    return __state.arc_done
                end,
                IsArcEnabled = function(_, _) return __state.arc_enabled end,
            }
        elseif resource == 'qb-core' then
            -- 真实资源里 QBCore 全局不存在（见 quest_availability.lua 顶部），只能从 exports 取。
            -- 桩若只给全局，测试会绿而生产恒 fail-open —— 剧情抉择/警力/冷却三个门控形同虚设。
            return { GetCoreObject = function() return QBCore end }
        end
        return nil
    end,
})

QBCore = {
    Functions = {
        GetDutyCount = function(_) return __state.police_on_duty end,
        GetPlayer = function(_)
            return { PlayerData = { citizenid = 'CID1', metadata = __state.metadata } }
        end,
    },
}

-- QuestManager 的两个查询入口在生产中都同步读 player_quests；这里各计一次 DB 读。
-- IsQuestActive 计 1（它内部就是一次 GetActiveQuests → 一条 SQL，不要重复计成 2）。
QuestManager = {
    GetActiveQuests = function(_, _)
        __state.db_reads = __state.db_reads + 1
        return __state.active_list
    end,
    IsQuestActive = function(_, _, questId)
        __state.db_reads = __state.db_reads + 1
        for _, quest in ipairs(__state.active_list or {}) do
            if quest.quest_id == questId then return true end
        end
        return __state.active
    end,
}
QuestCooldown = { IsOnCooldown = function(_, _) return __state.on_cooldown, __state.remaining end }

-- 目录刻意放大到 12 条：List 逐条 Evaluate 时的 N+1 才能被计数抓出来（1 条看不见）。
local BULK_COUNT = 10
local function catalog()
    local civilian = {
        { id = 'q_free', title = 'free quest', description = 'd', category = 'civilian', level = 1 },
        { id = 'q_cop', title = 'needs police', description = 'd', category = 'civilian', level = 2 },
    }
    for index = 1, BULK_COUNT do
        civilian[#civilian + 1] = {
            id = 'q_bulk_' .. index,
            title = 'bulk quest ' .. index,
            description = 'd',
            category = 'civilian',
            level = 1,
        }
    end
    return { civilian = civilian }
end

QuestRegistry = {
    GetCategorizedList = catalog,
    GetTemplate = function(questId)
        if questId == 'q_cop' then
            return { id = 'q_cop', title = 'needs police', conditions = { min_police = 2, cooldown_hours = 3 } }
        end
        return { id = questId, title = 'free quest', conditions = {} }
    end,
}

dofile('__MODULE__')

local function reset()
    __state.tags_match = true
    __state.police_on_duty = 3
    __state.has_license = true
    __state.active = false
    __state.on_cooldown = false
    __state.remaining = 0
    __state.career_missing = false
    __state.cert_missing = false
    __state.arc_completed = true
    __state.arc_done = false
    __state.arc_enabled = true
    __state.story_missing = false
    __state.metadata = {}
    __state.active_list = {}
    __state.db_reads = 0
end

-- 1. all conditions met
reset()
local ok, code = QuestAvailability.Check(1, QuestRegistry.GetTemplate('q_free'))
emit('all_good', ok == true, code)

-- 2. tag mismatch
reset(); __state.tags_match = false
local tmplTags = { id = 't', required_tags = { role = 'police' } }
local ok2, code2 = QuestAvailability.Check(1, tmplTags)
emit('tags_mismatch', ok2, code2)

-- 3. tag match
reset()
local ok3 = QuestAvailability.Check(1, tmplTags)
emit('tags_match', ok3 == true, nil)

-- 3b. 参数不许错位：导出必须收到 (source, tags)，不是 (tags, nil)
emit('tag_args', __state.last_tags ~= nil, type(__state.last_tags), tostring(__state.last_src))

-- 4. not enough police
reset(); __state.police_on_duty = 1
local tmplPolice = { id = 't2', conditions = { min_police = 2 } }
local ok4, code4 = QuestAvailability.Check(1, tmplPolice)
emit('not_enough_police', ok4, code4)

-- 5. missing license
reset(); __state.has_license = false
local tmplLic = { id = 't3', conditions = { min_license = 'heavy' } }
local ok5, code5 = QuestAvailability.Check(1, tmplLic)
emit('missing_license', ok5, code5)

-- 6. already active
reset(); __state.active = true
local ok6, code6 = QuestAvailability.Check(1, QuestRegistry.GetTemplate('q_free'))
emit('already_active', ok6, code6)

-- 7. on cooldown
reset(); __state.on_cooldown = true; __state.remaining = 600
local ok7, code7, detail7 = QuestAvailability.Check(1, QuestRegistry.GetTemplate('q_cop'))
emit('on_cooldown', ok7, code7, detail7)

-- 8. dependency resource missing must be lenient (same as TriggerQuest)
reset(); __state.career_missing = true
local ok8 = QuestAvailability.Check(1, tmplTags)
emit('career_missing_is_lenient', ok8 == true, nil)

-- 9. List flags availability
reset(); __state.police_on_duty = 0
local list = QuestAvailability.List(1)
local byId = {}
for _, row in ipairs(list) do byId[row.id] = row end
emit('list_contains_free', byId['q_free'] ~= nil and byId['q_free'].available == true, nil)
emit('list_contains_cop', byId['q_cop'] ~= nil and byId['q_cop'].available == false, byId['q_cop'] and byId['q_cop'].reason)
emit('list_row_shape', byId['q_free'] ~= nil and byId['q_free'].category == 'civilian' and byId['q_free'].level == 1, nil)

-- 10. 剧情线前置没完成 → 必须被拒（TriggerQuest 会拒，列表就不能说"可接"）
reset(); __state.arc_completed = false
local tmplArc = { id = 't4', conditions = { prerequisite_arc = 'police' } }
local ok10, code10, _, req10 = QuestAvailability.Evaluate(1, tmplArc)
emit('arc_locked', ok10, code10)
local arcText = ''
for _, req in ipairs(req10 or {}) do
    if req.kind == 'arc' then arcText = req.text end
end
emit('arc_text', arcText:find('蓝墙内外', 1, true) ~= nil, arcText)

-- 11. 剧情抉择未做出 → 必须被拒
reset(); __state.metadata = {}
local tmplChoice = { id = 't5', conditions = { player_choices = { { flag = 'civ_defiant' }, { flag = 'civ_cautious' } } } }
local ok11, code11, _, req11 = QuestAvailability.Evaluate(1, tmplChoice)
emit('choice_locked', ok11, code11)
local choiceText = ''
for _, req in ipairs(req11 or {}) do
    if req.kind == 'choice' then choiceText = req.text end
end
emit('choice_text', choiceText:find('拒绝交保护费', 1, true) ~= nil, choiceText)

-- 12. 抉择满足后放行
reset(); __state.metadata = { story_flag_civ_defiant = true, story_flag_civ_cautious = true }
local ok12 = QuestAvailability.Check(1, tmplChoice)
emit('choice_ok', ok12 == true, nil)

-- 13. 需求清单：可接的任务也要列出"需要什么"，且警察任务缺警力时那条必须标成未满足
reset(); __state.police_on_duty = 0
local listAll = QuestAvailability.List(1)
local copRow
for _, row in ipairs(listAll) do if row.id == 'q_cop' then copRow = row end end
local copReq = copRow and copRow.requirements or {}
local policeUnmet, hasText = false, false
for _, req in ipairs(copReq) do
    if req.kind == 'police' then
        policeUnmet = (req.met == false)
        hasText = type(req.text) == 'string' and #req.text > 0
    end
end
emit('req_police_unmet', policeUnmet, hasText and 'has_text' or 'no_text')
emit('req_reason_is_human', copRow ~= nil and (copRow.reason_text or ''):find('在勤警力', 1, true) ~= nil, copRow and copRow.reason_text)

-- 14. 剧情线已通关 → 必须被拒（"每轮只能玩一遍"，TriggerQuest 的 4c 一直有这道门）
reset(); __state.arc_done = true
local tmplArcDone = { id = 't6', conditions = { story_arc = 'police' } }
local ok14, code14, _, req14 = QuestAvailability.Evaluate(1, tmplArcDone)
emit('arc_already_done', ok14, code14)
local doneText = ''
for _, req in ipairs(req14 or {}) do
    if req.kind == 'arc_done' then doneText = req.text end
end
emit('arc_done_text', doneText:find('每轮只能玩一遍', 1, true) ~= nil, doneText)

-- 15. min_police = 0 不是约束：不许出现在需求清单里（否则就是"≥ 0（当前 0）"这种废话）
reset()
local _, _, _, req15 = QuestAvailability.Evaluate(1, { id = 't7', conditions = { min_police = 0, cooldown_hours = 0 } })
emit('zero_police_is_noise', #(req15 or {}) == 0, tostring(#(req15 or {})))

-- 16. rep_rank / rep 门槛在 order 白名单里，未满足时必须拦住并给出可读文案
reset(); __state.tags_match = false
local tmplRepRank = { id = 't_rank', required_tags = { rep_rank = 'journeyman' } }
local ok16, code16, _, req16 = QuestAvailability.Evaluate(1, tmplRepRank)
local rankText = ''
for _, req in ipairs(req16 or {}) do
    if req.kind == 'tags' and req.met == false then rankText = req.text end
end
emit('rep_rank_locked', ok16, code16, rankText)

local tmplRep = { id = 't_rep', required_tags = { rep = 250 } }
local ok17, code17, _, req17 = QuestAvailability.Evaluate(1, tmplRep)
local repText = ''
for _, req in ipairs(req17 or {}) do
    if req.kind == 'tags' and req.met == false then repText = req.text end
end
emit('rep_locked', ok17, code17, repText)

reset(); __state.tags_match = true
local ok18, _, _, req18 = QuestAvailability.Evaluate(1, tmplRepRank)
local rankMetText = ''
for _, req in ipairs(req18 or {}) do
    if req.kind == 'tags' and req.met == true then rankMetText = req.text end
end
emit('rep_rank_ok', ok18 == true, tostring(#(req18 or {})), rankMetText)

-- 17. N+1 回归：一次 List 只允许 1 次 DB 读（12 条目录逐条查 = 12 次）
reset()
__state.active_list = {
    { quest_id = 'q_cop', status = 'in_progress', current_step = 's1' },
}
__state.db_reads = 0
local listN = QuestAvailability.List(1)
local copFromSet = false
for _, row in ipairs(listN or {}) do
    if row.id == 'q_cop' then
        copFromSet = (row.available == false and row.reason == 'active')
    end
end
-- 次数放 msg（code 留给原因码），测试/报告都直接读这个数字
emit('list_db_reads', __state.db_reads == 1, nil, tostring(__state.db_reads))
emit('list_active_from_set', copFromSet, nil)

print(table.concat(__cases, "\n"))
