-- mining_skill_gate_probe.lua — S5（#543）custom-mining 技能门禁 / 日配额适配探针
--
-- 用法:
--   lua5.4 mining_skill_gate_probe.lua <custom-mining 资源目录> <scenario>
--
-- 真加载 config.lua / server/identity_gate.lua / server/main.lua /
-- server/smelter.lua；只把 FiveM 运行时（QBCore / exports / 事件）换成桩。
-- 场景由 arg[2] 决定，每个进程只跑一个场景，输出最后一行 JSON。
--
-- 场景（门禁决策全部来自桩 core-identity 的 Can / SkillConsume）：
--   no_skill / skill_ok / quota_denied / identity_error / smelt_ok /
--   smelt_quota_denied / smelt_no_skill / smelt_recipes_allowed / smelt_recipes_denied

local RESOURCE = arg[1]
local SCENARIO = arg[2]
if not RESOURCE or not SCENARIO then
    error('用法: lua5.4 mining_skill_gate_probe.lua <custom-mining 资源目录> <scenario>')
end

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = {
        name = name,
        ok = ok and true or false,
        detail = tostring(detail or ''),
    }
end

-- ==============================================================
-- 0. 运行时桩
-- ==============================================================

function GetConvar(_, default) return default end
function vector3(x, y, z) return { x = x, y = y, z = z } end
function _L(_, key, ...)
    local args = { ... }
    if #args > 0 then
        return tostring(key) .. ':' .. table.concat(args, ',')
    end
    return tostring(key)
end

local realTime = os.time
local clock = 1790000000
os = setmetatable({
    time = function(value)
        if value ~= nil then return realTime(value) end
        return clock
    end,
}, { __index = os })

math.random = function() return 0.99 end

local state = {
    items = {},
    removed = {},
    feedback = {},
    events = {},
    callbacks = {},
    handlers = {},
}

---每个场景重置一次玩家与调用记录。
local function resetState()
    state.items = {}
    state.removed = {}
    state.feedback = {}
    state.events = {}
end

local function hasItem(_, name, _)
    for _, entry in ipairs(state.items) do
        if entry.name == name then return true end
    end
    return true -- 探针只关心「有没有被拒绝」，不模拟背包数量
end

local function addItem(_, _src, name, count)
    state.items[#state.items + 1] = {
        name = tostring(name),
        count = tonumber(count) or 0,
    }
    return true
end

local function removeItem(_, _src, name, count)
    state.removed[#state.removed + 1] = {
        name = tostring(name),
        count = tonumber(count) or 0,
    }
    return true
end

local function push(_, _src, kind, text)
    state.feedback[#state.feedback + 1] = {
        kind = tostring(kind or ''),
        text = tostring(text or ''),
    }
end

local gate = {
    canDecision = 'allow',
    canReason = nil,
    canThrows = false,
    consumeOk = true,
    consumeReason = nil,
    consumeUsed = 1,
    consumeLimit = 300,
    consumeThrows = false,
}

local exportsStub = {
    ['core-identity'] = {
        service_identity_Can = function(_, _src, verb, _target, ctx)
            if gate.canThrows then error('service unavailable') end
            if verb ~= 'skill.mining' then return 'not_policy', 'not_policy' end
            if type(ctx) ~= 'table' or ctx.qual_id ~= 'mining' then
                return 'deny', 'qual_missing'
            end
            return gate.canDecision, gate.canReason
        end,
        service_identity_SkillConsume = function(_, _cid, skillKey, units)
            if gate.consumeThrows then error('service unavailable') end
            if gate.consumeOk == true then
                return true, nil, gate.consumeUsed, gate.consumeLimit
            end
            return false, gate.consumeReason or 'daily_limit',
                gate.consumeUsed, gate.consumeLimit
        end,
    },
    ['custom-storage'] = {
        service_storage_CanAccess = function(_, _src, _orgId) return false, 'no_org' end,
    },
    ['qb-inventory'] = {
        AddItem = addItem,
        RemoveItem = removeItem,
    },
    ['custom-notify'] = {
        Push = push,
    },
}

exports = setmetatable({}, {
    __index = function(_, name) return exportsStub[name] end,
})

local player = {
    PlayerData = {
        citizenid = 'CIDPROBE',
        job = { name = 'unemployed', grade = { level = 0 }, onduty = false },
        metadata = {},
    },
}

local QBCore = {
    Functions = {
        GetPlayer = function(source) if tonumber(source) == 1 then return player end return nil end,
        HasItem = hasItem,
        CreateCallback = function(name, fn) state.callbacks[name] = fn end,
    },
    Commands = { Add = function() end },
}

exports['qb-core'] = { GetCoreObject = function(_) return QBCore end }

function GetPlayerPed(_) return 0 end
function GetResourceState(_) return 'missing' end
function TriggerClientEvent(name, src, payload)
    state.events[#state.events + 1] = { name = name, src = src, payload = payload }
end
function RegisterNetEvent(name, fn) state.handlers[name] = fn end
Bus = { RegisterService = function() end }

-- ==============================================================
-- 1. 加载被测资源（顺序照 fxmanifest）
-- ==============================================================

local function loadSource(relative)
    local path = RESOURCE .. '/' .. relative
    local chunk, err = loadfile(path)
    assert(chunk, '无法加载 ' .. path .. ': ' .. tostring(err))
    return chunk()
end

loadSource('config.lua')
loadSource('server/identity_gate.lua')
loadSource('server/main.lua')
loadSource('server/smelter.lua')

assert(type(MiningIdentityGate) == 'table', 'identity_gate.lua 没有导出 MiningIdentityGate')
assert(type(state.handlers['mining:server:mineOre']) == 'function',
    'main.lua 没有注册 mining:server:mineOre')

-- ==============================================================
-- 2. 场景
-- ==============================================================

local function lastFeedback()
    return state.feedback[#state.feedback]
end

local function feedbackContains(needle)
    for _, entry in ipairs(state.feedback) do
        if entry.text:find(needle, 1, true) then return true end
    end
    return false
end

local function lastEvent()
    return state.events[#state.events]
end

local function runMine()
    resetState()
    source = 1
    state.handlers['mining:server:mineOre']('quarry')
end

local function runSmelt()
    resetState()
    source = 1
    state.handlers['mining:server:smeltOre']('iron_ingot')
end

if SCENARIO == 'no_skill' then
    player.PlayerData.job = { name = 'miner', grade = { level = 3 } }
    gate.canDecision = 'deny'
    gate.canReason = 'qual_missing'
    runMine()
    check('no_skill_no_items',
        #state.items == 0,
        ('items=%d'):format(#state.items))
    check('no_skill_no_event', lastEvent() == nil, 'oreMined must not fire')
    check('no_skill_feedback',
        feedbackContains('mining_staff_only'),
        lastFeedback() and lastFeedback().text or 'nil')
elseif SCENARIO == 'skill_ok' then
    -- 平民（unemployed）：旧 job 门禁会拒绝，S5 必须放行。
    player.PlayerData.job = { name = 'unemployed', grade = { level = 0 } }
    gate.canDecision = 'allow'
    gate.consumeOk = true
    gate.consumeUsed = 1
    gate.consumeLimit = 300
    runMine()
    local event = lastEvent()
    check('skill_ok_adds_item',
        #state.items == 1 and state.items[1].count == 1,
        ('items=%d'):format(#state.items))
    check('skill_ok_fires_event',
        event ~= nil and event.name == 'mining:client:oreMined' and event.payload.yield == 1,
        event and event.name or 'nil')
    check('skill_ok_no_error_feedback',
        not feedbackContains('mining_staff_only')
            and not feedbackContains('mining_daily_limit'),
        lastFeedback() and lastFeedback().text or 'nil')
elseif SCENARIO == 'quota_denied' then
    player.PlayerData.job = { name = 'unemployed', grade = { level = 0 } }
    gate.canDecision = 'allow'
    gate.consumeOk = false
    gate.consumeReason = 'daily_limit'
    gate.consumeUsed = 300
    gate.consumeLimit = 300
    runMine()
    check('quota_denied_no_items', #state.items == 0,
        ('items=%d'):format(#state.items))
    check('quota_denied_no_event', lastEvent() == nil, 'oreMined must not fire')
    check('quota_denied_feedback',
        feedbackContains('mining_daily_limit'),
        lastFeedback() and lastFeedback().text or 'nil')
elseif SCENARIO == 'identity_error' then
    player.PlayerData.job = { name = 'unemployed', grade = { level = 0 } }
    gate.canThrows = true
    runMine()
    check('identity_error_fails_closed', #state.items == 0 and lastEvent() == nil,
        ('items=%d'):format(#state.items))
    check('identity_error_feedback',
        feedbackContains('mining_staff_only'),
        lastFeedback() and lastFeedback().text or 'nil')
elseif SCENARIO == 'smelt_ok' then
    player.PlayerData.job = { name = 'unemployed', grade = { level = 0 } }
    gate.canDecision = 'allow'
    gate.consumeOk = true
    gate.consumeUsed = 1
    gate.consumeLimit = 150
    runSmelt()
    check('smelt_ok_consumes_inputs',
        #state.removed == 2
            and state.removed[1].name == 'iron_ore'
            and state.removed[2].name == 'coal',
        ('removed=%d'):format(#state.removed))
    check('smelt_ok_adds_ingot',
        #state.items == 1 and state.items[1].name == 'iron_ingot',
        ('items=%d'):format(#state.items))
elseif SCENARIO == 'smelt_quota_denied' then
    player.PlayerData.job = { name = 'unemployed', grade = { level = 0 } }
    gate.canDecision = 'allow'
    gate.consumeOk = false
    gate.consumeReason = 'daily_limit'
    gate.consumeUsed = 150
    gate.consumeLimit = 150
    runSmelt()
    check('smelt_quota_denied_keeps_inputs', #state.removed == 0,
        ('removed=%d'):format(#state.removed))
    check('smelt_quota_denied_no_output', #state.items == 0,
        ('items=%d'):format(#state.items))
    check('smelt_quota_denied_feedback',
        feedbackContains('mining_smelt_daily_limit'),
        lastFeedback() and lastFeedback().text or 'nil')
elseif SCENARIO == 'smelt_no_skill' then
    player.PlayerData.job = { name = 'miner', grade = { level = 3 } }
    gate.canDecision = 'deny'
    gate.canReason = 'qual_missing'
    runSmelt()
    check('smelt_no_skill_keeps_inputs',
        #state.removed == 0 and #state.items == 0,
        ('removed=%d items=%d'):format(#state.removed, #state.items))
    check('smelt_no_skill_feedback',
        feedbackContains('mining_smelter_staff_only'),
        lastFeedback() and lastFeedback().text or 'nil')
elseif SCENARIO == 'smelt_recipes_allowed' then
    player.PlayerData.job = { name = 'unemployed', grade = { level = 0 } }
    gate.canDecision = 'allow'
    local recipes = nil
    state.callbacks['mining:server:getSmeltRecipes'](1, function(value) recipes = value end)
    check('smelt_recipes_allowed_for_civilian',
        type(recipes) == 'table' and #recipes == 4,
        ('recipes=%s'):format(type(recipes) == 'table' and #recipes or 'nil'))
elseif SCENARIO == 'smelt_recipes_denied' then
    player.PlayerData.job = { name = 'miner', grade = { level = 3 } }
    gate.canDecision = 'deny'
    gate.canReason = 'qual_missing'
    local recipes = nil
    state.callbacks['mining:server:getSmeltRecipes'](1, function(value) recipes = value end)
    check('smelt_recipes_denied_without_skill',
        type(recipes) == 'table' and #recipes == 0,
        ('recipes=%s'):format(type(recipes) == 'table' and #recipes or 'nil'))
else
    error('unknown scenario ' .. tostring(SCENARIO))
end

-- ==============================================================
-- 输出
-- ==============================================================

local failures = 0
local encoded = {}
for _, row in ipairs(results) do
    if not row.ok then failures = failures + 1 end
    encoded[#encoded + 1] = ('{"name":%q,"ok":%s,"detail":%q}'):format(
        row.name, row.ok and 'true' or 'false', row.detail)
end
io.write(('{"ok":%s,"failed":%d,"results":[%s]}\n'):format(
    failures == 0 and 'true' or 'false', failures, table.concat(encoded, ',')))
os.exit(failures == 0 and 0 or 1)
