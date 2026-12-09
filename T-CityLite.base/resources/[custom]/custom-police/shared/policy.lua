-- shared/policy.lua — one capability table for every police-side permission.
-- Job + onduty are necessary but not sufficient: rank gates are checked here,
-- server-side, and every caller must go through PolicePolicy.Can.
-- 警情自动结算的几何/时间参数。**客户端检测与服务端裁定共用这一份**：
-- 客户端按 ARRIVE_RADIUS 触发，服务端按 SERVER_RADIUS_GRACE 复算，
-- 两边写死各自的数字就等于给作弊开了口子（客户端改半径就能隔街"到场"）。
PoliceIncidentRules = {
    ARRIVE_RADIUS = 30.0,        -- 客户端触发半径（米，3D）
    ARRIVE_VERTICAL = 15.0,      -- 垂直容差（楼顶/高架/地下车库不误判）
    SERVER_RADIUS_GRACE = 35.0,  -- 服务端复算宽容（1 tick 的位置差）
    MANUAL_RADIUS = 100.0,       -- 手动补录的宽容（自动检测失灵时的出口）
    RESET_MULTIPLIER = 1.5,      -- 离开 45 米才重置（滞回，边界不抖动）
    DWELL_TICKS = 2,             -- 连续命中 2 次才算（开车路过不算）
    ARRIVE_MAX_SPEED = 2.0,      -- 到场时速度上限（m/s）：开过去不算到场（AC-P2-04）
    POLL_INTERVAL = 1000,        -- 轮询间隔（毫秒，与任务 checkpoint 一致）
    NONCE_TTL_MS = 30000,        -- 到场 nonce 有效期
}

PolicePolicy = {}

local CAPS = {
    ['units.view']      = { minGrade = 1 },
    ['incident.create'] = { minGrade = 0 },
    ['incident.assign'] = { minGrade = 2 },
    ['incident.update'] = { minGrade = 1 },
    ['incident.claim']  = { minGrade = 1 },
    ['incident.arrive'] = { minGrade = 1 },
    ['incident.clear']  = { minGrade = 1 },
    ['lookup.citizen']  = { minGrade = 1 },
    ['lookup.vehicle']  = { minGrade = 1 },
    ['citation.issue']  = { minGrade = 1 },
    ['citation.view']   = { minGrade = 1 },
    ['report.create']   = { minGrade = 1 },
    ['report.view']     = { minGrade = 1 },
    ['evidence.register'] = { minGrade = 1 },
    ['evidence.view']     = { minGrade = 1 },
    ['case.create']       = { minGrade = 2 },
    ['case.view']         = { minGrade = 1 },
    ['bolo.create']       = { minGrade = 2 },
    ['bolo.view']         = { minGrade = 1 },
    ['warrant.request']   = { minGrade = 2 },
    ['warrant.approve']   = { minGrade = 3 },
    ['warrant.view']      = { minGrade = 1 },
    ['arrest.create']     = { minGrade = 1 },
    ['search.player']     = { minGrade = 1 },
    ['impound.vehicle']   = { minGrade = 1 },
    ['audit.view']      = { minGrade = 3 },
}

---S6 五个执法 verb：capability → core-identity 的策略 verb。
---这五个 verb 一旦 identity 明确 deny / not_policy 就 fail-closed；只有
---identity 服务不可用（资源未启动 / export 抛错）才回退 legacy，避免重启窗口锁死全服。
local IDENTITY_VERBS = {
    ['arrest.create']     = 'police.arrest',
    ['citation.issue']    = 'police.cite',
    ['search.player']     = 'police.search',
    ['impound.vehicle']   = 'police.impound',
    ['evidence.register'] = 'police.evidence',
}

local IS_SERVER = type(IsDuplicityVersion) == 'function' and IsDuplicityVersion() == true

function PolicePolicy.Grade(data)
    local grade = data and data.job and data.job.grade
    return type(grade) == 'table' and tonumber(grade.level) or 0
end

function PolicePolicy.IsPolice(data)
    return data ~= nil and type(data.job) == 'table' and data.job.name == 'police'
end

---按目标玩家坐标解析 region（没有目标/目标离线时回退 actor 坐标）。
---返回 Regions.RegionOf 的 region_id；无法解析返回 nil（identity 判 unknown_region）。
---@param data table|nil actor PlayerData
---@param targetData table|nil target PlayerData
---@return string|nil
function PolicePolicy.RegionFor(data, targetData)
    if type(Regions) ~= 'table' or type(Regions.RegionOf) ~= 'function' then
        return nil
    end
    if type(GetPlayerPed) ~= 'function' or type(GetEntityCoords) ~= 'function' then
        return nil
    end

    local function coordsOf(source)
        local src = tonumber(source)
        if not src or src <= 0 then return nil end
        local ped = GetPlayerPed(src)
        if not ped or ped == 0 then return nil end
        return GetEntityCoords(ped)
    end

    local coords = nil
    local targetSource = type(targetData) == 'table' and targetData.source or nil
    if targetSource then coords = coordsOf(targetSource) end
    if not coords and type(data) == 'table' then
        coords = coordsOf(data.source)
    end
    if not coords then return nil end
    return Regions.RegionOf(coords.x, coords.y)
end

---调 core-identity 的 Can(src, verb, target, ctx)。
---返回 decision, reason；identity 不可用 / 不是服务端 / 无 source 时返回 nil。
---@param data table|nil
---@param verb string
---@param targetData table|nil
---@param ctx table|nil
---@return string|nil decision, string|nil reason
local function identityDecision(data, verb, targetData, ctx)
    if not IS_SERVER then return nil, nil end
    local source = type(data) == 'table' and tonumber(data.source) or nil
    if not source or source <= 0 then return nil, nil end

    local resolvedCtx = {}
    if type(ctx) == 'table' then
        for key, value in pairs(ctx) do resolvedCtx[key] = value end
    end
    if resolvedCtx.region == nil then
        resolvedCtx.region = PolicePolicy.RegionFor(data, targetData)
    end

    local ok, decision, reason = pcall(function()
        return exports['core-identity']:service_identity_Can(
            source, verb, nil, next(resolvedCtx) and resolvedCtx or nil)
    end)
    if not ok then return nil, nil end
    return decision, reason
end

---S6：五个执法 verb 走 core-identity；其余 capability 保留 legacy 能力表。
---identity 明确 deny → 拒绝；not_policy → fail-closed；服务不可用 → legacy。
---@param data table|nil actor PlayerData
---@param capability string
---@param targetData table|nil 可选，目标 PlayerData（用于辖区解析）
---@param ctx table|nil 可选，额外的 ctx（S7 的 legal_basis 等）
---@return boolean ok, string|nil reason
function PolicePolicy.Can(data, capability, targetData, ctx)
    if not PolicePolicy.IsPolice(data) then return false, 'not_police' end

    local verb = IDENTITY_VERBS[capability]
    if verb then
        local decision, reason = identityDecision(data, verb, targetData, ctx)
        if decision == 'allow' then
            return true, nil
        end
        if decision == 'deny' then
            return false, reason or 'denied'
        end
        if decision == 'not_policy' then
            -- 公职动词没登记策略不是「平民残余权利」；不能让漏登记变成放行。
            return false, 'not_policy'
        end
        -- nil = identity 不可用：回退 legacy（资源重启窗口）。
    end

    if data.job.onduty ~= true then return false, 'not_on_duty' end
    local rule = CAPS[capability]
    if not rule then return false, 'unknown_capability' end
    if PolicePolicy.Grade(data) < rule.minGrade then return false, 'rank_too_low' end
    return true, nil
end

function PolicePolicy.Capabilities()
    local list = {}
    for name, rule in pairs(CAPS) do list[#list + 1] = { name = name, minGrade = rule.minGrade } end
    table.sort(list, function(a, b) return a.name < b.name end)
    return list
end

return PolicePolicy
