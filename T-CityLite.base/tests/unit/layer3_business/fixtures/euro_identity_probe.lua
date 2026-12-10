-- euro_identity_probe.lua — S6d（#587）货运四档 / 运费系数快照 / 合同门槛的真源码探针
--
-- 用法:
--   lua5.4 euro_identity_probe.lua <quest_logistics_tiers.lua> \
--       <quest_logistics_validators.lua> <quest_manager.lua>
--
-- 做法：不复制实现，直接 load 真实源码；只桩掉 FiveM / QBCore / 押金 / 执照等外部符号。
-- 输出最后一行是 JSON：{ ok, failed, results = [{ name, ok, detail }] }。
--
-- 覆盖：
--   1. 四档边界 0/416/417/1666/1667/4166/4167 与系数 ×1.00/1.05/1.10/1.15；
--   2. 读取键 trucker 优先、nil/0 回退历史键 trucking；
--   3. 分档合同接单闸：熟练 416 拒 / 417 过；专家 1666 拒 / 1667 过（还要 hazmat）；
--      资深 4166 拒 / 4167 过；未知档位 key fail-open；
--   4. 运费系数在**接单时**快照：接单后把 rep 从 500 改成 5000，bind 仍写 ×1.05；
--      结算只读 manifest：同样 1000 运费结出 1050（不是 ×1.15 的 1150）；
--   5. 档案投影：下一档差额 rep、三条合同解锁状态、满档 next_threshold=nil。

local TIERS = arg[1]
local VALIDATORS = arg[2]
local MANAGER = arg[3]
if not TIERS or not VALIDATORS or not MANAGER then
    error('用法: lua5.4 euro_identity_probe.lua <tiers.lua> <validators.lua> <manager.lua>')
end

local function readFile(path)
    local file = assert(io.open(path, 'r'))
    local text = file:read('a')
    file:close()
    return text
end

-- ==============================================================
-- 外部依赖桩
-- ==============================================================

local state = {
    created = {},
    hasHazmat = true,
    hasHeavy = true,
    hasDriver = true,
}

local player = {
    PlayerData = {
        source = 1,
        citizenid = 'CID_TIER',
        job = { name = 'unemployed', label = 'Civilian', grade = { name = 'Freelancer', level = 0 } },
        metadata = { rep = {}, licences = { heavy = true, driver = true } },
        money = { cash = 0, bank = 1000 },
    },
    Functions = {
        GetRep = function(repKey)
            return player.PlayerData.metadata.rep[repKey] or 0
        end,
        AddRep = function(repKey, amount)
            player.PlayerData.metadata.rep[repKey] =
                (player.PlayerData.metadata.rep[repKey] or 0) + (tonumber(amount) or 0)
        end,
        AddMoney = function() return true end,
        RemoveMoney = function() return true end,
    },
}

local function setRep(trucker, legacy)
    player.PlayerData.metadata.rep = { trucker = trucker }
    if legacy ~= nil then player.PlayerData.metadata.rep.trucking = legacy end
end

local QBCore = {
    Functions = {
        GetPlayer = function(source) return tonumber(source) == 1 and player or nil end,
        GetPlayerByCitizenId = function(citizenid)
            return citizenid == player.PlayerData.citizenid and player or nil
        end,
        GetDutyCount = function() return 0 end,
    },
    Shared = { Round = function(value) return math.floor(value + 0.5) end },
}

exports = setmetatable({}, {
    __index = function(_, resource)
        if resource == 'qb-core' then
            return { GetCoreObject = function() return QBCore end }
        end
        if resource == 'custom-certificates' then
            return {
                HasLicense = function(_, _, license)
                    if license == 'hazmat' then return state.hasHazmat end
                    if license == 'heavy' then return state.hasHeavy end
                    if license == 'driver' then return state.hasDriver end
                    return false
                end,
            }
        end
        if resource == 'custom-career' then
            return { PlayerMatchesTags = function() return true end }
        end
        return nil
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

local function makeTemplate(id, tier, manifest, extra)
    local template = {
        id = id,
        title = id,
        category = 'logistics',
        conditions = { cooldown_hours = 0, min_license = 'heavy' },
        logistics_tier = tier,
        rewards = { money = { type = 'bank', min = 100, max = 100 }, rep = { trucker = 10 } },
        logistics_manifest = manifest,
        steps = {
            {
                id = 'step_bind',
                type = 'validator',
                title = '绑定',
                data = {
                    coords = { x = 0.0, y = 0.0, z = 0.0 },
                    validator_id = 'validate_logistics_vehicle',
                    validator_data = { allowed_classes = { 10 }, rental_fee_percent = 0 },
                },
            },
        },
    }
    for key, value in pairs(extra or {}) do template[key] = value end
    return template
end

local manifests = {
    reefer = {
        cargo = 'frozen_goods', units = 1, weight_kg = 1000,
        max_weight_kg = 2000, class_limits = { [10] = 2000 },
        hazard = 0, quality = 100, par_min = 10, hard_limit_min = 20, consignee = 'market',
    },
    hazmat = {
        cargo = 'hazmat_chemicals', units = 1, weight_kg = 1000,
        max_weight_kg = 2000, class_limits = { [10] = 2000 },
        hazard = 2, quality = 100, par_min = 10, hard_limit_min = 20, consignee = 'market',
    },
    blackmarket = {
        cargo = 'seized_goods', units = 1, weight_kg = 1000,
        max_weight_kg = 2000, class_limits = { [10] = 2000 },
        hazard = 0, quality = 100, par_min = 10, hard_limit_min = 20, consignee = 'police_seized',
    },
}

local TEMPLATES = {
    euro_v2_reefer = makeTemplate('euro_v2_reefer', 'journeyman', manifests.reefer),
    euro_v2_hazmat = makeTemplate('euro_v2_hazmat', 'expert', manifests.hazmat),
    euro_v2_blackmarket = makeTemplate('euro_v2_blackmarket', 'master', manifests.blackmarket),
    euro_probe_unknown_tier = makeTemplate('euro_probe_unknown_tier', 'legend', manifests.reefer),
}

QuestRegistry = {
    _templates = TEMPLATES,
    GetTemplate = function(questId) return TEMPLATES[questId] end,
    GetAllIds = function()
        local ids = {}
        for id in pairs(TEMPLATES) do ids[#ids + 1] = id end
        table.sort(ids)
        return ids
    end,
}

QuestDB = {
    CreateQuest = function(_, questId)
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
}

QuestManager = { _resolvedTemplates = {}, _currentSteps = {}, _completing = {} }

GetConvar = function(_, default) return default or '' end
GetConvarInt = function(_, default) return default or 0 end
GetCurrentResourceName = function() return 'custom-quest' end
GetPlayerName = function(source) return 'player' .. tostring(source) end
GetPlayerPed = function() return 1 end
GetEntityCoords = function() return vector3(0.0, 0.0, 0.0) end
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

-- bind 步取车辆信息
NetworkGetEntityFromNetworkId = function(netId) return 1000 + (tonumber(netId) or 0) end
DoesEntityExist = function() return true end
GetVehicleNumberPlateText = function() return 'TIER123' end
NetworkGetNetworkIdFromEntity = function() return 77 end
GetEntityModel = function() return 1 end
GetVehicleClass = function() return 10 end
GetVehiclePedIsIn = function() return 77 end
GetVehicleTrailerVehicle = function() return 0 end
KeyManager = { GetOwner = function() return player.PlayerData.citizenid end }
MySQL = nil

QuestValidators = {
    _validators = {},
    Register = function(id, fn) QuestValidators._validators[id] = fn end,
}

QuestMoney = function(value) return tostring(value) end

-- print 在源码加载期会打很多行；先静音，结果用 io.write 输出 JSON。
local realPrint = print
print = function() end

assert(load(readFile(TIERS), '@quest_logistics_tiers'))()
assert(load(readFile(VALIDATORS), '@quest_logistics_validators'))()
assert(load(readFile(MANAGER), '@quest_manager'))()

print = realPrint

local bind = assert(QuestValidators._validators['validate_logistics_vehicle'])

-- ==============================================================
-- 断言收集
-- ==============================================================

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = { name = name, ok = ok == true, detail = detail or '' }
end

local function accept(questId)
    local ok, message = QuestManager.TriggerQuest(1, questId)
    return ok, message
end

-- ==============================================================
-- 1. 四档边界 + 系数
-- ==============================================================

local boundaries = {
    { 0, 'apprentice', 1.00 },
    { 416, 'apprentice', 1.00 },
    { 417, 'journeyman', 1.05 },
    { 1666, 'journeyman', 1.05 },
    { 1667, 'expert', 1.10 },
    { 4166, 'expert', 1.10 },
    { 4167, 'master', 1.15 },
}
local boundaryOk = true
local boundaryDetail = {}
for _, case in ipairs(boundaries) do
    local rank = QuestLogisticsTiers.RankForRep(case[1])
    if rank.key ~= case[2] or rank.multiplier ~= case[3] then
        boundaryOk = false
        boundaryDetail[#boundaryDetail + 1] = ('%d→%s×%.2f'):format(
            case[1], rank.key, rank.multiplier)
    end
end
check('tier_boundaries_and_multipliers', boundaryOk, table.concat(boundaryDetail, ','))

-- ==============================================================
-- 2. rep 键：trucker 优先，nil/0 回退 trucking
-- ==============================================================

setRep(0, 500)
check('legacy_trucking_rep_fallback',
    QuestLogisticsTiers.ReadTruckerRep(player) == 500
        and QuestLogisticsTiers.RankForRep(QuestLogisticsTiers.ReadTruckerRep(player)).key == 'journeyman',
    tostring(QuestLogisticsTiers.ReadTruckerRep(player)))

setRep(500, 9999)
check('trucker_rep_wins_over_legacy',
    QuestLogisticsTiers.ReadTruckerRep(player) == 500,
    tostring(QuestLogisticsTiers.ReadTruckerRep(player)))

-- Functions.GetRep 退化成 nil 时，仍能从 metadata.rep 读（服务端缓存空窗的兜底）。
local rawPlayer = { PlayerData = { metadata = { rep = { trucker = 1667 } } } }
check('metadata_rep_fallback_without_function',
    QuestLogisticsTiers.ReadTruckerRep(rawPlayer) == 1667,
    tostring(QuestLogisticsTiers.ReadTruckerRep(rawPlayer)))

-- ==============================================================
-- 3. 分档合同接单闸
-- ==============================================================

-- 熟练档：416 拒 + 中文差额；417 过。
setRep(416)
local createdBefore = #state.created
local ok416, msg416 = accept('euro_v2_reefer')
check('journeyman_rejected_at_416',
    ok416 == false
        and tostring(msg416):find('货运档位', 1, true) ~= nil
        and tostring(msg416):find('还差 1 rep', 1, true) ~= nil
        and #state.created == createdBefore,
    tostring(msg416))

setRep(417)
local ok417, msg417 = accept('euro_v2_reefer')
check('journeyman_accepted_at_417',
    ok417 == true and #state.created == createdBefore + 1,
    ('ok=%s msg=%s created=%d'):format(tostring(ok417), tostring(msg417), #state.created))

-- 专家档：1666 拒；1667 且持 hazmat 证 → 过。
setRep(1666)
local ok1666, msg1666 = accept('euro_v2_hazmat')
check('expert_rejected_at_1666',
    ok1666 == false and tostring(msg1666):find('还差 1 rep', 1, true) ~= nil,
    tostring(msg1666))

setRep(1667)
state.hasHazmat = true
local ok1667, msg1667 = accept('euro_v2_hazmat')
check('expert_accepted_at_1667_with_hazmat',
    ok1667 == true,
    ('ok=%s msg=%s'):format(tostring(ok1667), tostring(msg1667)))

-- 危险品单即使档位够，无 hazmat 许可仍拒（S6c 门控不能被档位绕过）。
state.hasHazmat = false
local okNoHazmat, msgNoHazmat = accept('euro_v2_hazmat')
check('expert_still_needs_hazmat_license',
    okNoHazmat == false and tostring(msgNoHazmat):find('危险品运输许可', 1, true) ~= nil,
    tostring(msgNoHazmat))
state.hasHazmat = true

-- 资深档：4166 拒；4167 过。
setRep(4166)
local ok4166, msg4166 = accept('euro_v2_blackmarket')
check('master_rejected_at_4166',
    ok4166 == false and tostring(msg4166):find('还差 1 rep', 1, true) ~= nil,
    tostring(msg4166))

setRep(4167)
local ok4167, msg4167 = accept('euro_v2_blackmarket')
check('master_accepted_at_4167',
    ok4167 == true,
    ('ok=%s msg=%s'):format(tostring(ok4167), tostring(msg4167)))

-- 未知档位 key：配置写错不把玩家挡在外面（fail-open）。
setRep(0)
local okUnknown, msgUnknown = accept('euro_probe_unknown_tier')
check('unknown_tier_key_fails_open',
    okUnknown == true,
    ('ok=%s msg=%s'):format(tostring(okUnknown), tostring(msgUnknown)))

-- ==============================================================
-- 4. 运费系数：接单快照 → manifest → 结算只读 manifest
-- ==============================================================

setRep(500)
local okSnapAccept, snapAcceptMsg = accept('euro_v2_reefer')
check('snapshot_accept_ok', okSnapAccept == true, tostring(snapAcceptMsg))

-- 接单后升到资深：这一趟仍应按接单时的熟练 ×1.05。
setRep(5000)
local okBind, bindMsg = bind(1, {
    allowed_classes = { 10 },
    rental_fee_percent = 0,
    rental_deposit = 0,
}, { questId = 'euro_v2_reefer', citizenid = 'CID_TIER', vehicleNetId = 77 })
local snapshotManifest = GetLogisticsManifest('CID_TIER', 'euro_v2_reefer')
check('freight_multiplier_snapshotted_at_accept',
    okBind == true and snapshotManifest ~= nil
        and snapshotManifest.freight_multiplier == 1.05
        and snapshotManifest.freight_tier == 'journeyman'
        and snapshotManifest.freight_rep == 500,
    snapshotManifest and ('×%s tier=%s rep=%s'):format(
        tostring(snapshotManifest.freight_multiplier),
        tostring(snapshotManifest.freight_tier),
        tostring(snapshotManifest.freight_rep)) or 'nil')

-- rep 已改成 5000（×1.15），结算必须仍按 manifest 的 ×1.05：1000 → 1050。
local settlement = BuildLogisticsSettlement('CID_TIER', 'euro_v2_reefer', 1000)
check('settlement_uses_snapshot_not_live_rep',
    settlement ~= nil
        and settlement.freightMultiplier == 1.05
        and settlement.baseAmount == 1050
        and settlement.finalAmount == 1050,
    settlement and ('×%s base=%s final=%s'):format(
        tostring(settlement.freightMultiplier),
        tostring(settlement.baseAmount),
        tostring(settlement.finalAmount)) or 'nil')

local fields = QuestLogistics.SettlementFields(settlement)
check('settlement_log_shows_tier_and_multiplier',
    fields:find('档位=熟练', 1, true) ~= nil
        and fields:find('系数=×1.05', 1, true) ~= nil
        and fields:find('运费=$1050', 1, true) ~= nil,
    fields)

ClearLogisticsManifest('CID_TIER', 'euro_v2_reefer')
check('snapshot_cleared_with_manifest',
    QuestLogisticsTiers.GetFreightSnapshot('CID_TIER', 'euro_v2_reefer') == nil,
    'snapshot')

-- ==============================================================
-- 5. 档案投影：下一档差额 + 合同解锁
-- ==============================================================

setRep(416)
local profile416 = QuestLogisticsTiers.ProfileForPlayer(player)
check('profile_next_threshold_and_deficit',
    profile416.rank == 'apprentice'
        and profile416.next_rank == 'journeyman'
        and profile416.next_threshold == 417
        and profile416.remaining == 1,
    ('rank=%s next=%s threshold=%s remaining=%s'):format(
        tostring(profile416.rank), tostring(profile416.next_rank),
        tostring(profile416.next_threshold), tostring(profile416.remaining)))

local unlocked416 = 0
local reefer416 = nil
for _, contract in ipairs(profile416.contracts) do
    if contract.unlocked then unlocked416 = unlocked416 + 1 end
    if contract.id == 'euro_v2_reefer' then reefer416 = contract end
end
check('profile_hides_no_contracts_but_locks_them',
    #profile416.contracts == 3 and unlocked416 == 0
        and reefer416 ~= nil and reefer416.remaining == 1
        and reefer416.tier_label == '熟练',
    ('contracts=%d unlocked=%d'):format(#profile416.contracts, unlocked416))

setRep(500)
local profile500 = QuestLogisticsTiers.ProfileForPlayer(player)
local reefer500 = nil
for _, contract in ipairs(profile500.contracts) do
    if contract.id == 'euro_v2_reefer' then reefer500 = contract end
end
check('profile_unlocks_contract_at_threshold',
    reefer500 ~= nil and reefer500.unlocked == true
        and (#profile500.unlocked_contracts == 1
            and profile500.unlocked_contracts[1] == 'euro_v2_reefer'),
    ('unlocked=%d'):format(#profile500.unlocked_contracts))

setRep(5000)
local profileMaster = QuestLogisticsTiers.ProfileForPlayer(player)
local allUnlocked = #profileMaster.unlocked_contracts == 3
check('profile_master_has_no_next_threshold',
    profileMaster.rank == 'master'
        and profileMaster.next_threshold == nil
        and profileMaster.remaining == 0
        and allUnlocked,
    ('rank=%s unlocked=%d'):format(
        tostring(profileMaster.rank), #profileMaster.unlocked_contracts))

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
