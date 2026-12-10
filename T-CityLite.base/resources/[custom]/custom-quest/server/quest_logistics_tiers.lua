-- server/quest_logistics_tiers.lua — 欧卡 S6d：货运身份四档 + 运费系数 + 合同解锁
--
-- 阈值 = 已拍板的 0 / 250 / 1000 / 2500 ÷ custom-career 的 rep_gain.trucker（0.6）：
--   学徒 apprentice  0–416      ×1.00
--   熟练 journeyman  417–1,666  ×1.05
--   专家 expert      1,667–4,166 ×1.10
--   资深 master      4,167+     ×1.15
--
-- 读取口径（S6a 已统一写入键）：
--   * 先读 `trucker`；读不到或为 0 时回退历史键 `trucking`（老角色的 rep 不清零）；
--   * 与 custom-career 的 GetProfessionalProfile 同一套 GetRep 调用方式：本 build 的
--     Functions 可能是可调用表，所以只判 nil + pcall，不用 type(...) == 'function'。
--
-- 运费系数必须**在接单时快照**：
--   TriggerQuest → SnapshotAccept 记住当时的档位/系数；
--   bind 步生成 manifest 时写入 manifest.freight_multiplier；
--   结算只读 manifest，绝不按实时 rep 重算 —— 否则玩家接单后升档，这一趟会凭空多钱，
--   掉档（或换角色）则少钱，账单和接单时的承诺对不上。
--
-- 0 新表 / 0 新 net event：快照是内存账本，任务终结时随货单一起清。

local QBCore = exports['qb-core']:GetCoreObject()

QuestLogisticsTiers = QuestLogisticsTiers or {}

-- [quest-logistics-tier-defs] begin
-- 顺序即档位高低；min 单位是**原始 rep**（不是乘过 rep_gain 的有效值）。
local RANKS = {
    { key = 'apprentice', label = '学徒', min = 0,    multiplier = 1.00 },
    { key = 'journeyman', label = '熟练', min = 417,  multiplier = 1.05 },
    { key = 'expert',     label = '专家', min = 1667, multiplier = 1.10 },
    { key = 'master',     label = '资深', min = 4167, multiplier = 1.15 },
}

local RANK_BY_KEY = {}
for index, rank in ipairs(RANKS) do
    rank.order = index
    RANK_BY_KEY[rank.key] = rank
end
-- [quest-logistics-tier-defs] end

-- [quest-logistics-tier-store] begin
-- citizenid → questId → { rank, label, multiplier, rep }（接单时快照）
local AcceptSnapshots = {}
-- [quest-logistics-tier-store] end

local function findPlayer(source, citizenid)
    if type(QBCore) ~= 'table' or type(QBCore.Functions) ~= 'table' then return nil end
    if source then
        local ok, Player = pcall(QBCore.Functions.GetPlayer, source)
        if ok and Player then return Player end
    end
    if citizenid then
        local lookup = QBCore.Functions.GetPlayerByCitizenId
        if lookup ~= nil then
            local ok, Player = pcall(lookup, citizenid)
            if ok and Player then return Player end
        end
    end
    return nil
end

--- 读单个 rep 键；键不存在返回 nil（与"存在但为 0"区分，回退判断需要）。
---@param Player table|nil
---@param repKey string
---@return number|nil
local function readRepKey(Player, repKey)
    if type(Player) ~= 'table' then return nil end
    local getRep = type(Player.Functions) == 'table' and Player.Functions.GetRep or nil
    if getRep ~= nil then
        local ok, value = pcall(getRep, repKey)
        if ok and tonumber(value) then return tonumber(value) end
    end
    local metadata = type(Player.PlayerData) == 'table' and Player.PlayerData.metadata
    local repTable = type(metadata) == 'table' and metadata.rep
    if type(repTable) == 'table' then
        return tonumber(repTable[repKey])
    end
    return nil
end

--- 读货运 rep：trucker 优先，nil/0 回退历史键 trucking（与 custom-career 的 B1 修复一致）。
---@param Player table|nil
---@return number
function QuestLogisticsTiers.ReadTruckerRep(Player)
    local value = readRepKey(Player, 'trucker')
    if value == nil or value == 0 then
        local legacy = readRepKey(Player, 'trucking')
        if legacy ~= nil and legacy ~= 0 then value = legacy end
    end
    return tonumber(value) or 0
end

--- 原始 rep → 档位定义（RANKS 里的同一张表，只读）。
---@param rep number|nil
---@return table
function QuestLogisticsTiers.RankForRep(rep)
    local value = tonumber(rep) or 0
    local resolved = RANKS[1]
    for index = 2, #RANKS do
        if value >= RANKS[index].min then
            resolved = RANKS[index]
        else
            break
        end
    end
    return resolved
end

--- 档位 key → 定义；未知 key 返回 nil（配置写错时 fail-open，不把玩家挡在外面）。
---@param key string|nil
---@return table|nil
function QuestLogisticsTiers.RankByKey(key)
    if type(key) ~= 'string' then return nil end
    return RANK_BY_KEY[key]
end

--- 模板要求的档位描述 + 玩家当前进度。
---@param Player table|nil
---@param template table|nil
---@return table|nil
function QuestLogisticsTiers.DescribeForPlayer(Player, template)
    local requiredKey = type(template) == 'table' and template.logistics_tier or nil
    local required = RANK_BY_KEY[requiredKey]
    if not required then return nil end

    local rep = QuestLogisticsTiers.ReadTruckerRep(Player)
    local current = QuestLogisticsTiers.RankForRep(rep)
    local unlocked = rep >= required.min
    local remaining = math.max(0, required.min - rep)
    local text
    if unlocked then
        text = ('货运档位：%s（已有 rep %d）'):format(required.label, math.floor(rep))
    else
        text = ('货运档位：%s（还差 %d rep）'):format(required.label, math.ceil(remaining))
    end
    return {
        required = required.key,
        required_label = required.label,
        required_rep = required.min,
        current = current.key,
        current_label = current.label,
        rep = rep,
        remaining = remaining,
        unlocked = unlocked,
        multiplier = current.multiplier,
        text = text,
    }
end

---@param source number
---@param template table|nil
---@return table|nil
function QuestLogisticsTiers.DescribeForTemplate(source, template)
    return QuestLogisticsTiers.DescribeForPlayer(findPlayer(source, nil), template)
end

--- TriggerQuest 的准入闸：未达档位返回 false + 给玩家看的中文原因。
---@param Player table|nil
---@param template table|nil
---@return boolean ok
---@return string|nil message
---@return table|nil info
function QuestLogisticsTiers.CheckAccess(Player, template)
    local info = QuestLogisticsTiers.DescribeForPlayer(Player, template)
    if not info then return true, nil, nil end
    if info.unlocked then return true, nil, info end
    return false, ('接单失败：需要货运档位「%s」（rep %d），当前 rep %d，还差 %d rep'):format(
        info.required_label, info.required_rep, math.floor(info.rep),
        math.ceil(info.remaining)), info
end

--- 接单时快照运费系数。只对带 logistics_manifest 的模板调用。
---@param citizenid string
---@param Player table|nil
---@param questId string
---@return table|nil snapshot
function QuestLogisticsTiers.SnapshotAccept(citizenid, Player, questId)
    if type(citizenid) ~= 'string' or citizenid == ''
        or type(questId) ~= 'string' or questId == '' then
        return nil
    end
    local rep = QuestLogisticsTiers.ReadTruckerRep(Player)
    local rank = QuestLogisticsTiers.RankForRep(rep)
    local snapshot = {
        rank = rank.key,
        label = rank.label,
        multiplier = rank.multiplier,
        rep = rep,
        acceptedAt = os.time(),
    }
    AcceptSnapshots[citizenid] = AcceptSnapshots[citizenid] or {}
    AcceptSnapshots[citizenid][questId] = snapshot
    return snapshot
end

---@param citizenid string
---@param questId string
---@return table|nil
function QuestLogisticsTiers.GetFreightSnapshot(citizenid, questId)
    local row = type(citizenid) == 'string' and AcceptSnapshots[citizenid] or nil
    return type(row) == 'table' and row[questId] or nil
end

---@param citizenid string
---@param questId string
function QuestLogisticsTiers.ClearSnapshot(citizenid, questId)
    if AcceptSnapshots[citizenid] then
        AcceptSnapshots[citizenid][questId] = nil
    end
end

--- bind 生成 manifest 时取系数：接单快照优先；没有快照（重启后续跑等）按当前 rep
--- 兜底快照一次，仍取不到就按学徒 ×1.00 —— 绝不在结算时按实时 rep 重算。
---@param citizenid string|nil
---@param questId string|nil
---@return table
function QuestLogisticsTiers.FreightFields(citizenid, questId)
    local snapshot = questId and QuestLogisticsTiers.GetFreightSnapshot(citizenid, questId) or nil
    if not snapshot and type(citizenid) == 'string' and citizenid ~= '' then
        local Player = findPlayer(nil, citizenid)
        local rep = QuestLogisticsTiers.ReadTruckerRep(Player)
        local rank = QuestLogisticsTiers.RankForRep(rep)
        snapshot = {
            rank = rank.key,
            label = rank.label,
            multiplier = rank.multiplier,
            rep = rep,
            acceptedAt = os.time(),
        }
        -- 没走 TriggerQuest 的兜底（重启后续跑）：bind 时补一份快照，重试 bind 不再漂移。
        if type(questId) == 'string' and questId ~= '' then
            AcceptSnapshots[citizenid] = AcceptSnapshots[citizenid] or {}
            AcceptSnapshots[citizenid][questId] = snapshot
        end
    end
    if type(snapshot) ~= 'table' then
        local rank = RANKS[1]
        snapshot = { rank = rank.key, label = rank.label, multiplier = rank.multiplier }
    end
    return {
        tier = snapshot.rank,
        tier_label = snapshot.label,
        multiplier = tonumber(snapshot.multiplier) or 1.0,
        rep = tonumber(snapshot.rep),
    }
end

--- 职业档案卡「可接合同」的数据源：当前档位、下一档差额、三条分档合同。
---@param Player table|nil
---@return table
function QuestLogisticsTiers.ProfileForPlayer(Player)
    local rep = QuestLogisticsTiers.ReadTruckerRep(Player)
    local current = QuestLogisticsTiers.RankForRep(rep)
    local nextRank = RANKS[current.order + 1]

    local contracts = {}
    if type(QuestRegistry) == 'table' and type(QuestRegistry.GetAllIds) == 'function'
        and type(QuestRegistry.GetTemplate) == 'function' then
        for _, questId in ipairs(QuestRegistry.GetAllIds()) do
            local template = QuestRegistry.GetTemplate(questId)
            local required = type(template) == 'table' and RANK_BY_KEY[template.logistics_tier] or nil
            if required then
                contracts[#contracts + 1] = {
                    id = template.id,
                    title = template.title or template.id,
                    tier = required.key,
                    tier_label = required.label,
                    required_rep = required.min,
                    unlocked = rep >= required.min,
                    remaining = math.max(0, required.min - rep),
                }
            end
        end
    end
    table.sort(contracts, function(a, b)
        if a.required_rep ~= b.required_rep then return a.required_rep < b.required_rep end
        return tostring(a.id) < tostring(b.id)
    end)

    local unlockedContracts = {}
    for _, contract in ipairs(contracts) do
        if contract.unlocked then
            unlockedContracts[#unlockedContracts + 1] = contract.title
        end
    end

    return {
        job = 'trucker',
        rank = current.key,
        rank_label = current.label,
        rep = rep,
        multiplier = current.multiplier,
        next_rank = nextRank and nextRank.key or nil,
        next_rank_label = nextRank and nextRank.label or nil,
        -- 下一档的原始 rep 门槛；已满档为 nil（手机端显示「已达最高档位」）。
        next_threshold = nextRank and nextRank.min or nil,
        remaining = nextRank and math.max(0, nextRank.min - rep) or 0,
        contracts = contracts,
        unlocked_contracts = unlockedContracts,
    }
end

---@param source number
---@return table|nil
function QuestLogisticsTiers.ProfileForSource(source)
    local Player = findPlayer(source, nil)
    if not Player then return nil end
    return QuestLogisticsTiers.ProfileForPlayer(Player)
end

print('[quest-logistics-tiers] 🚚 S6d 货运四档已加载（0/417/1667/4167 · ×1.00/1.05/1.10/1.15）')
