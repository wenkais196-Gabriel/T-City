-- server/quest_availability.lua — 只读的「这个玩家现在能接什么」计算层
--
-- 用途：给手机任务 App 提供列表；TriggerQuest 仍然是接任务的唯一权威。
-- 这里只做**同步**检查（不打 DB、不发网络事件），因为它是 UI 数据源，任何一次卡顿都会
-- 直接变成"手机点开一片空白"。
--
-- 与 quest_manager.lua 的关系：判定条件与 TriggerQuest 的准入检查保持一致（职业标签 /
-- 警力 / 执照 / 剧情线前置 / 剧情抉择 / 重复接取 / 冷却），但**不复制接取流程**——真正的
-- 接取仍然走 TriggerQuest，它会把所有条件再查一遍。所以这里算错最多是"显示错了"，
-- 不会让玩家凭空接到任务。
--
-- 依赖缺失时的策略与 TriggerQuest 一致：资源不在就跳过该检查（宽松），
-- 否则新服少装一个 custom-certificates 就会把全部任务藏起来。
--
-- 每条任务都带一份 requirements（需要什么 / 满足了没有）：玩家不该只看到一句
-- "You do not meet the requirements" 而不知道自己缺的是警力、执照还是一次剧情选择。

QuestAvailability = QuestAvailability or {}

-- 本资源里 `QBCore` **不是全局**：写成裸 QBCore 时 `type(QBCore) == 'table'` 恒为假，
-- 于是下面三处门控（剧情抉择 / 在勤警力 / 冷却）全部静默 fail-open —— 不报错，但从来没生效过。
local QBCore = exports['qb-core']:GetCoreObject()

local REASONS = {
    tags = 'You do not meet the requirements for this quest',
    tier = 'Your freight rank is not high enough for this contract',
    police = 'Not enough officers on duty',
    license = 'You do not hold the required license',
    hazmat = 'You do not hold the hazardous materials license',
    active = 'Quest already in progress',
    cooldown = 'Quest is on cooldown',
    arc = 'You must finish an earlier story arc first',
    choice = 'You must make a story choice first',
    arc_done = 'You already played this story arc',
    arc_disabled = 'This story arc is not available',
}

-- 手机是中文界面：需求也要说人话，别把 role=gang_member 原样丢给玩家
local ROLE_LABELS = {
    civilian = '平民',
    unemployed = '无业',
    gang_member = '帮派成员',
    police = '警察',
    ems = '急救',
    justice = '司法',
    taxi = '出租车司机',
}
local TIER_LABELS = { entry = '入门', mid = '中层', leader = '领袖' }
local REP_RANK_LABELS = {
    apprentice = '学徒',
    journeyman = '熟练',
    expert = '专家',
    master = '大师',
}
local ARC_LABELS = {
    cartel = '洛圣都地下帝国',
    police = '蓝墙内外',
    civilian = '洛圣都浮世绘',
}
-- 执照类型说人话：原始 key（driver/heavy/pilot…）对玩家没有意义，重点是「缺哪个证、去哪办」
local LICENSE_LABELS = {
    driver = '驾驶执照',
    heavy = '重型载具执照',
    pilot = '飞行执照',
    boat = '船舶执照',
    weapon = '武器执照',
}
-- 与 quest_manager 的 flagLabels 保持一致：那边用于拒绝提示，这里用于"需要先做出选择"
local CHOICE_LABELS = {
    cartel_mercy = '饶恕 Aztecas 头目',
    cartel_ruthless = '赶尽杀绝',
    cartel_calculated = '搜集证据后再行动',
    cartel_paranoid = '宁可错杀',
    police_justice = '提交证据给 IA',
    police_pragmatic = '保留证据当筹码',
    police_whistleblower = '向媒体曝光',
    police_insider = '接受交易',
    civ_defiant = '拒绝交保护费',
    civ_pragmatic = '交了保护费',
    civ_ambitious = '贷款扩张',
    civ_cautious = '稳扎稳打',
}

--- 安全调用另一个资源的导出：资源不存在就返回 nil（表示"跳过这项检查"）。
--- 注意：`exports[resource]` 是个代理表，**取一个不存在的导出会直接抛错**
--- （"No such export X in resource Y"），所以连索引本身都要包 pcall ——
--- 资源没启动时 `type(target[method])` 这一行就是崩溃点（真机踩过）。
local function callExport(resource, method, ...)
    if type(exports) ~= 'table' then return nil end
    local okTarget, target = pcall(function() return exports[resource] end)
    if not okTarget or target == nil then return nil end
    local okFn, fn = pcall(function() return target[method] end)
    if not okFn or type(fn) ~= 'function' then return nil end
    local ok, result = pcall(fn, target, ...)
    if not ok then return nil end
    return result
end

--- 把 required_tags 翻成人话。逐项单独问 custom-career，而不是整包判断：
--- 整包只能得到 true/false，说不出"缺的是哪一项"。
local function tagRequirements(source, tags)
    local entries = {}
    if type(tags) ~= 'table' then return entries end

    local order = { 'role', 'job', 'tier', 'org', 'department', 'district', 'gang', 'cert', 'rep_rank', 'rep' }
    for _, key in ipairs(order) do
        local value = tags[key]
        if value ~= nil then
            local met = callExport('custom-career', 'PlayerMatchesTags', source, { [key] = value })
            local text
            if key == 'role' then
                text = ('身份：%s'):format(ROLE_LABELS[value] or tostring(value))
            elseif key == 'job' then
                text = ('职业：%s'):format(ROLE_LABELS[value] or tostring(value))
            elseif key == 'tier' then
                text = ('资历：%s'):format(TIER_LABELS[value] or tostring(value))
            elseif key == 'cert' then
                text = ('证件：%s'):format(tostring(value))
            elseif key == 'rep_rank' then
                text = ('职业档案：%s'):format(REP_RANK_LABELS[value] or tostring(value))
            elseif key == 'rep' then
                if type(value) == 'table' then
                    local parts = {}
                    for k, v in pairs(value) do
                        parts[#parts + 1] = ('%s ≥ %s'):format(tostring(k), tostring(v))
                    end
                    table.sort(parts)
                    text = ('职业声望：%s'):format(table.concat(parts, '，'))
                else
                    text = ('职业声望 ≥ %s'):format(tostring(value))
                end
            else
                text = ('%s：%s'):format(key, tostring(value))
            end
            entries[#entries + 1] = {
                kind = 'tags',
                text = text,
                -- nil = custom-career 没装 → 按宽松策略视为满足（与 TriggerQuest 一致）
                met = met ~= false,
            }
        end
    end
    return entries
end

--- 剧情抉择：TriggerQuest 要求列出的 flag **全部**为 true（metadata story_flag_*）。
local function choiceRequirement(source, choices)
    local labels = {}
    for _, pc in ipairs(choices) do
        local flag = type(pc) == 'table' and pc.flag or nil
        if flag then labels[#labels + 1] = CHOICE_LABELS[flag] or tostring(flag) end
    end
    if #labels == 0 then return nil end

    local met = true
    if type(QBCore) == 'table' and type(QBCore.Functions) == 'table' and QBCore.Functions.GetPlayer then
        local Player = QBCore.Functions.GetPlayer(source)
        local metadata = Player and Player.PlayerData and Player.PlayerData.metadata
        if not metadata then
            met = false
        else
            for _, pc in ipairs(choices) do
                local flag = type(pc) == 'table' and pc.flag or nil
                if flag and metadata['story_flag_' .. flag] ~= true then met = false end
            end
        end
    end
    return {
        kind = 'choice',
        text = ('剧情选择：%s'):format(table.concat(labels, ' 或 ')),
        met = met,
    }
end

--- 计算一条任务对某个玩家的全部需求。
---@param source number
---@param template table
---@param activeIds table<string, boolean>|nil 调用方预先取好的活跃 quest_id 集合；
---       传了就用 O(1) 查表，不再逐条问 QuestManager.IsQuestActive（它会同步读 DB）。
---       List 循环必须传；单条 Detail/Check 不传，回退到一次 IsQuestActive 也只是一条 SQL。
---@return boolean ok, string|nil reasonCode, string|number|nil detail, table[] requirements
function QuestAvailability.Evaluate(source, template, activeIds)
    if type(template) ~= 'table' then return false, 'missing_template', nil, {} end

    local requirements = {}
    local function add(entry)
        if entry then requirements[#requirements + 1] = entry end
    end

    -- 1. 职业 / 标签（逐项列出）
    for _, entry in ipairs(tagRequirements(source, template.required_tags)) do add(entry) end

    -- 1b. S6d 货运档位：与 TriggerQuest 的 logistics_tier 闸同一套判定/文案。
    -- 资源内模块（同资源），缺失时跳过（与其它可选依赖同一策略）。
    if type(template.logistics_tier) == 'string'
        and type(QuestLogisticsTiers) == 'table'
        and type(QuestLogisticsTiers.DescribeForTemplate) == 'function' then
        local tier = QuestLogisticsTiers.DescribeForTemplate(source, template)
        if type(tier) == 'table' then
            add({ kind = 'tier', text = tier.text, met = tier.unlocked == true })
        end
    end

    local conditions = type(template.conditions) == 'table' and template.conditions or {}

    -- 2. 在勤警力（min_police = 0 不是约束，别拿"≥ 0（当前 0）"这种废话占玩家的眼睛）
    if conditions.min_police and tonumber(conditions.min_police) > 0 then
        local onDuty, known = 0, false
        if type(QBCore) == 'table' and QBCore.Functions and QBCore.Functions.GetDutyCount then
            onDuty = tonumber(QBCore.Functions.GetDutyCount('police')) or 0
            known = true
        end
        add({
            kind = 'police',
            text = known
                and ('在勤警力 ≥ %d（当前 %d）'):format(conditions.min_police, onDuty)
                or ('在勤警力 ≥ %d'):format(conditions.min_police),
            met = (not known) or onDuty >= conditions.min_police,
        })
    end

    -- 3. 执照
    if conditions.min_license then
        local hasLicense = callExport('custom-certificates', 'HasLicense', source, conditions.min_license)
        add({
            kind = 'license',
            text = ('执照：%s'):format(
                LICENSE_LABELS[conditions.min_license] or tostring(conditions.min_license)),
            met = hasLicense ~= false,
        })
    end

    -- 3b. S6c 危险品许可：与 TriggerQuest 的 hazard >= 2 门控保持一致。
    -- 资源缺失时 callExport 返回 nil（宽松跳过），与其它条件同一策略。
    local manifestCfg = type(template.logistics_manifest) == 'table'
        and template.logistics_manifest or nil
    if manifestCfg and (tonumber(manifestCfg.hazard) or 0) >= 2 then
        local hasHazmat = callExport('custom-certificates', 'HasLicense', source, 'hazmat')
        add({
            kind = 'hazmat',
            text = '危险品运输许可（hazmat）',
            met = hasHazmat ~= false,
        })
    end

    -- 4. 剧情线前置
    if conditions.prerequisite_arc then
        local arc = conditions.prerequisite_arc
        local completed = callExport('story-engine', 'IsArcCompleted', source, arc)
        add({
            kind = 'arc',
            text = ('先完成剧情线「%s」'):format(ARC_LABELS[arc] or tostring(arc)),
            met = completed ~= false,
        })
    end

    -- 4b. 剧情线一次性门控：TriggerQuest 的 4c 会拒"已完成的剧情线"，
    --     列表这边以前不查 —— 于是 18 条剧情任务在通关后仍然显示"可接"，点下去才被拒。
    if conditions.story_arc then
        local arc = conditions.story_arc
        local arcName = ARC_LABELS[arc] or tostring(arc)
        local enabled = callExport('story-engine', 'IsArcEnabled', arc)
        if enabled == false then
            add({ kind = 'arc_disabled', text = ('剧情线「%s」暂未开放'):format(arcName), met = false })
        else
            local completed = callExport('story-engine', 'IsArcCompleted', source, arc)
            add({
                kind = 'arc_done',
                text = ('剧情线「%s」未通关（每轮只能玩一遍）'):format(arcName),
                met = completed ~= true,
            })
        end
    end

    -- 5. 剧情抉择前置
    if type(conditions.player_choices) == 'table' then
        add(choiceRequirement(source, conditions.player_choices))
    end

    -- 6. 已在任务中（只有真的在进行中才列出来，否则是噪音）
    --    List 会传 activeIds（一次 GetActiveQuests 的同步 DB 读）；没有集合时才回退逐条问。
    --    两者判定相同：活跃 = player_quests 里 status='in_progress' 的那一行。
    if template.id then
        local active = nil
        if type(activeIds) == 'table' then
            active = activeIds[template.id] == true
        elseif type(QuestManager) == 'table' and QuestManager.IsQuestActive then
            active = QuestManager.IsQuestActive(source, template.id) and true or false
        end
        if active then
            add({ kind = 'active', text = '该任务已在进行中', met = false })
        end
    end

    -- 7. 冷却（只在模板声明了冷却时间时列出）
    local cooldownHours = tonumber(conditions.cooldown_hours) or 0
    if cooldownHours > 0 then
        local entry = { kind = 'cooldown', text = ('冷却 %d 小时'):format(cooldownHours), met = true }
        if type(QuestCooldown) == 'table' and QuestCooldown.IsOnCooldown then
            -- 冷却按 citizenid 记（不是 source），所以必须从玩家数据里取
            local citizenid
            if type(QBCore) == 'table' and type(QBCore.Functions) == 'table' and QBCore.Functions.GetPlayer then
                local Player = QBCore.Functions.GetPlayer(source)
                citizenid = Player and Player.PlayerData and Player.PlayerData.citizenid
            end
            if citizenid then
                local onCooldown, remaining = QuestCooldown.IsOnCooldown(citizenid, template.id)
                if onCooldown then
                    entry.met = false
                    entry.text = ('冷却中 · 还需 %d 分钟'):format(math.ceil((tonumber(remaining) or 0) / 60))
                end
            end
        end
        add(entry)
    end

    -- 第二遍：按需求顺序给出"最早失败的那一项"作为 reason
    for _, kind in ipairs({ 'tags', 'tier', 'police', 'license', 'hazmat', 'arc', 'arc_disabled', 'arc_done', 'choice', 'active', 'cooldown' }) do
        for _, req in ipairs(requirements) do
            if req.kind == kind and not req.met then
                return false, kind, kind == 'license' and conditions.min_license or nil, requirements
            end
        end
    end

    return true, nil, nil, requirements
end

--- 兼容旧调用：只要结论。
---@return boolean ok, string|nil reasonCode, string|number|nil detail
function QuestAvailability.Check(source, template)
    local ok, reason, detail = QuestAvailability.Evaluate(source, template)
    return ok, reason, detail
end

--- 需求 → 给人看的文案（第一条不满足的）
local function unmetText(requirements)
    for _, req in ipairs(requirements) do
        if not req.met then return req.text end
    end
    return nil
end

--- 手机任务列表：不满足条件的**也要出现**，并且把"需要什么"逐条摆出来，
--- 让玩家看得到"有这条线，但要先攒警力/拿执照/做剧情选择"，而不是以为内容不存在。
---@param source number
---@return table[] rows
function QuestAvailability.List(source)
    local rows = {}
    if type(QuestRegistry) ~= 'table' or not QuestRegistry.GetCategorizedList then return rows end

    -- #491 回归：Evaluate 第 6 段要判断"这条任务是否在进行中"。逐条调用
    -- QuestManager.IsQuestActive 会变成「目录条数条同步 SQL」——一次开手机几十上百条。
    -- 这里一次取回活跃 id 集合，循环内只做 O(1) 查表；DB 读仍然只有
    -- GetActiveQuests 这一处（player_quests 行的唯一真相）。
    local activeIds = nil
    if type(QuestManager) == 'table' and type(QuestManager.GetActiveQuests) == 'function' then
        activeIds = {}
        for _, quest in ipairs(QuestManager.GetActiveQuests(source) or {}) do
            if type(quest) == 'table' and quest.quest_id then
                activeIds[quest.quest_id] = true
            end
        end
    end

    local catalog = QuestRegistry.GetCategorizedList() or {}
    for category, quests in pairs(catalog) do
        for _, entry in ipairs(quests) do
            local template = entry
            if QuestRegistry.GetTemplate then
                template = QuestRegistry.GetTemplate(entry.id) or entry
            end
            local ok, reason, detail, requirements = QuestAvailability.Evaluate(source, template, activeIds)
            local contractTier = nil
            if type(template.logistics_tier) == 'string'
                and type(QuestLogisticsTiers) == 'table'
                and type(QuestLogisticsTiers.DescribeForTemplate) == 'function' then
                contractTier = QuestLogisticsTiers.DescribeForTemplate(source, template)
            end
            rows[#rows + 1] = {
                id = entry.id,
                title = entry.title,
                description = entry.description,
                category = category,
                level = entry.level or 1,
                rewards = entry.rewards,
                -- S6c：只有声明了物流货单的模板才能勾保险；UI 只按这个服务端字段显示开关。
                insurance_available = type(template.logistics_manifest) == 'table',
                available = ok == true,
                reason = reason,
                -- 不可接时给出"缺哪一条"，而不是一句英文占位
                reason_text = ok == true and nil or (unmetText(requirements) or (reason and REASONS[reason])),
                remaining_minutes = reason == 'cooldown' and detail or nil,
                requirements = requirements,
                -- S6d：分档合同的结构化档位信息（未达档位也要显示，不许隐藏）。
                contract_tier = contractTier,
            }
        end
    end

    table.sort(rows, function(a, b)
        if a.category ~= b.category then return tostring(a.category) < tostring(b.category) end
        if a.level ~= b.level then return (a.level or 0) < (b.level or 0) end
        return tostring(a.id) < tostring(b.id)
    end)
    return rows
end

--- 详情：给手机端的单条任务信息（步骤只给标题，不暴露坐标等执行细节）。
function QuestAvailability.Detail(source, questId)
    if type(questId) ~= 'string' or questId == '' then return nil, 'bad_id' end
    if type(QuestRegistry) ~= 'table' or not QuestRegistry.GetTemplate then return nil, 'no_registry' end
    local template = QuestRegistry.GetTemplate(questId)
    if not template then return nil, 'not_found' end

    local ok, reason, detail, requirements = QuestAvailability.Evaluate(source, template)
    local steps = {}
    for index, step in ipairs(template.steps or {}) do
        steps[#steps + 1] = {
            index = index,
            title = step.title or step.label or step.id,
            type = step.type,
        }
    end
    local contractTier = nil
    if type(template.logistics_tier) == 'string'
        and type(QuestLogisticsTiers) == 'table'
        and type(QuestLogisticsTiers.DescribeForTemplate) == 'function' then
        contractTier = QuestLogisticsTiers.DescribeForTemplate(source, template)
    end

    return {
        id = template.id,
        title = template.title,
        description = template.description,
        category = template.category,
        level = template.level or 1,
        rewards = template.rewards,
        steps = steps,
        -- S6c：同 List —— 保险开关只对带物流货单的模板出现。
        insurance_available = type(template.logistics_manifest) == 'table',
        available = ok == true,
        reason = reason,
        reason_text = ok == true and nil or (unmetText(requirements) or (reason and REASONS[reason])),
        remaining_minutes = reason == 'cooldown' and detail or nil,
        requirements = requirements,
        contract_tier = contractTier,
    }
end

return QuestAvailability
