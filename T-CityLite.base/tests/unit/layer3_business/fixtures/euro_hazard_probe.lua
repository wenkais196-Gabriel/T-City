-- euro_hazard_probe.lua — S6c 危险品许可接单门控（真跑 quest_manager.TriggerQuest）
--
-- 用法:
--   lua5.4 euro_hazard_probe.lua <quest_manager.lua>
--
-- 只桩外部依赖，不复制实现。输出最后一行 JSON：
--   { ok, failed, results = [{ name, ok, detail }] }
--
-- 覆盖：
--   1. hazard=2 且无 hazmat 许可 → 接单被拒（中文提示），任务不落库；
--   2. 有 hazmat 许可 → 正常接单；
--   3. hazard=0 的普通货单不需要 hazmat；
--   4. 手机任务卡的 insured=true 会传到 SetLogisticsInsurance；
--   5. 不勾选（无 options）会显式覆盖为 false，避免上一趟残留。

local MANAGER = arg[1]
if not MANAGER then
    error('用法: lua5.4 euro_hazard_probe.lua <quest_manager.lua>')
end

local function readFile(path)
    local file = assert(io.open(path, 'r'))
    local text = file:read('a')
    file:close()
    return text
end

-- ==============================================================
-- 内存态 + 桩
-- ==============================================================

local state = {
    created = {},
    hasHazmat = false,
    hasHeavy = true,
    insuranceCalls = {},
}

local player = {
    PlayerData = {
        source = 1,
        citizenid = 'CID1',
        job = { name = 'unemployed' },
        metadata = { licences = { heavy = true } },
        money = { cash = 0, bank = 1000 },
        items = {},
    },
    Functions = {
        AddMoney = function() return true end,
        RemoveMoney = function() return true end,
        AddRep = function() return true end,
    },
}

local QBCore = {
    Functions = {
        GetPlayer = function(source) return tonumber(source) == 1 and player or nil end,
        GetPlayerByCitizenId = function(citizenid)
            return citizenid == player.PlayerData.citizenid and player or nil
        end,
        GetDutyCount = function() return 0 end,
        HasPermission = function() return false end,
    },
    Shared = { Round = function(value) return math.floor(value + 0.5) end },
}

exports = setmetatable({}, {
    __index = function(_, name)
        if name == 'qb-core' then
            return {
                GetCoreObject = function() return QBCore end,
                GetPlayer = function(_, source) return QBCore.Functions.GetPlayer(source) end,
            }
        end
        if name == 'custom-certificates' then
            return {
                HasLicense = function(_, _source, certType)
                    if certType == 'hazmat' then return state.hasHazmat end
                    if certType == 'heavy' then return state.hasHeavy end
                    return false
                end,
            }
        end
        if name == 'custom-career' then
            return {
                PlayerMatchesTags = function() return true end,
            }
        end
        return setmetatable({}, {
            __index = function() return function() return true end end,
        })
    end,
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
        Rewards = { DefaultAccountType = 'bank' },
    },
}

local function makeTemplate(id, hazard)
    return {
        id = id,
        title = id,
        category = 'logistics',
        conditions = { cooldown_hours = 0, min_license = 'heavy' },
        rewards = { money = { type = 'bank', min = 1, max = 1 } },
        logistics_manifest = {
            cargo = 'aviation_fuel', units = 1, weight_kg = 30000,
            max_weight_kg = 34000, class_limits = { [10] = 34000 },
            hazard = hazard, quality = 100, par_min = 10, hard_limit_min = 20,
            consignee = 'market',
        },
        steps = {
            { id = 'step_bind_tanker', type = 'validator', title = '绑定',
              data = { coords = { x = 0.0, y = 0.0, z = 0.0 } } },
        },
    }
end

local TEMPLATES = {
    euro_fuel_tanker = makeTemplate('euro_fuel_tanker', 2),
    euro_probe_normal = makeTemplate('euro_probe_normal', 0),
}

QuestRegistry = {
    GetTemplate = function(questId) return TEMPLATES[questId] end,
}

QuestDB = {
    CreateQuest = function(citizenid, questId)
        state.created[#state.created + 1] = questId
    end,
    LogEvent = function() end,
    GetActiveQuestsSync = function() return {} end,
}

QuestCache = {
    GetActiveQuests = function() return {} end,
    SetActiveQuests = function() end,
    IndexEvent = function() end,
    InvalidateActive = function() end,
    InvalidateCooldowns = function() end,
}

QuestManager = { _resolvedTemplates = {}, _currentSteps = {}, _completing = {} }
function SetLogisticsInsurance(citizenid, questId, insured)
    state.insuranceCalls[#state.insuranceCalls + 1] = {
        citizenid = citizenid, questId = questId, insured = insured == true,
    }
    return true
end

GetConvar = function(_, default) return default or '' end
GetConvarInt = function(_, default) return default or 0 end
GetCurrentResourceName = function() return 'custom-quest' end
GetPlayerName = function(source) return 'player' .. tostring(source) end
GetPlayerPed = function() return 0 end
GetEntityCoords = function() return { x = 0.0, y = 0.0, z = 0.0 } end
CreateThread = function() end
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

-- ==============================================================
-- 加载真实源码
-- ==============================================================

local realPrint = print
print = function() end
assert(load(readFile(MANAGER), '@quest_manager'))()
print = realPrint

-- ==============================================================
-- 断言收集
-- ==============================================================

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = { name = name, ok = ok == true, detail = detail or '' }
end

-- 1) 无证 → 拒绝，且不落库
state.hasHazmat = false
local createdBefore = #state.created
local ok1, msg1 = QuestManager.TriggerQuest(1, 'euro_fuel_tanker')
check('hazard_rejected_without_license',
    ok1 == false and tostring(msg1):find('危险品运输许可', 1, true) ~= nil,
    tostring(msg1))
check('hazard_rejection_does_not_create_quest',
    #state.created == createdBefore,
    ('created=%d'):format(#state.created))

-- 2) 有证 → 接单成功
state.hasHazmat = true
local ok2, msg2 = QuestManager.TriggerQuest(1, 'euro_fuel_tanker')
check('hazard_accepted_with_license',
    ok2 == true and #state.created == createdBefore + 1,
    ('ok=%s msg=%s created=%d'):format(tostring(ok2), tostring(msg2), #state.created))

-- 3) 普通货单（hazard=0）无证也能接
state.hasHazmat = false
local ok3, msg3 = QuestManager.TriggerQuest(1, 'euro_probe_normal')
check('normal_cargo_does_not_require_hazmat',
    ok3 == true,
    ('ok=%s msg=%s'):format(tostring(ok3), tostring(msg3)))

-- 4) 保险选项：insured=true 传到 SetLogisticsInsurance
state.hasHazmat = true
local beforeCalls = #state.insuranceCalls
local ok4 = QuestManager.TriggerQuest(1, 'euro_fuel_tanker', { insured = true })
local call4 = state.insuranceCalls[#state.insuranceCalls]
check('insurance_option_reaches_choice_store',
    ok4 == true and #state.insuranceCalls == beforeCalls + 1
        and call4 ~= nil and call4.insured == true
        and call4.questId == 'euro_fuel_tanker',
    call4 and tostring(call4.insured) or 'nil')

-- 5) 不勾选（无 options）→ 显式写 false，覆盖残留
local ok5 = QuestManager.TriggerQuest(1, 'euro_fuel_tanker')
local call5 = state.insuranceCalls[#state.insuranceCalls]
check('missing_insurance_option_overrides_to_false',
    ok5 == true and call5 ~= nil and call5.insured == false,
    call5 and tostring(call5.insured) or 'nil')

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
