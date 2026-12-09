-- main.lua — custom-mining 矿业系统服务端
--
-- 职责:
--   1. 处理矿石采集请求 (校验工具/位置/冷却)
--   2. 产出随机矿石
--   3. 自动存入组织仓库 (miner 150格)
--   4. 注册 Bus.MiningService

local QBCore = exports['qb-core']:GetCoreObject()

--- 采矿服务端反馈（C-5）：同一套分派，服务端按 source 直推。
local function feedback(src, text, kind)
    local pushKind = (kind == 'error') and 'error' or 'feed'
    pcall(function() exports['custom-notify']:Push(src, pushKind, tostring(text)) end)
end

MiningService = {}

-- 采集冷却: citizenid → last_mine_time
local cooldowns = {}

-- ==============================================================
-- 采集事件
-- ==============================================================

RegisterNetEvent('mining:server:mineOre', function(siteId)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end

    -- C-7（2026-11-12 PO 反馈"倒地后还能采矿"）：死亡/倒地状态下拒绝产出。
    -- 客户端在倒地被本地复活时 Ped 是活的，IsEntityDead 不可靠，只认状态袋与 metadata。
    local md = Player.PlayerData.metadata or {}
    if md.isdead == true or md.inlaststand == true then
        feedback(src, '你倒下了，无法采矿', 'error')
        return
    end

    -- 1. 技能校验（S5）：mining 资质 active 即可，不再要求 job=miner。
    if not MiningIdentityGate.Allowed(src) then
        feedback(src, _L(src, 'mining_staff_only'), 'error')
        return
    end

    -- 2. 系统开关
    if not Config.Mining.Enabled then
        feedback(src, _L(src, 'mining_disabled'), 'error')
        return
    end

    -- 3. 冷却校验
    local cid = Player.PlayerData.citizenid
    local now = os.time()
    local last = cooldowns[cid] or 0
    if now - last < Config.Mining.Security.cooldownSec then
        return -- 静默拒绝，防止UI抖动
    end
    cooldowns[cid] = now

    -- 4. 矿点校验
    local site = nil
    for _, s in ipairs(Config.Mining.Sites) do
        if s.id == siteId then site = s; break end
    end
    if not site then return end

    -- 4b. 🔒 矿点距离校验（服务端独立坐标，不信任客户端 siteId）
    local ped = GetPlayerPed(src)
    if ped and ped ~= 0 then
        local pc = GetEntityCoords(ped)
        local radius = (site.radius or 20.0) + 5.0
        if #(pc - site.coords) > radius then
            return
        end
    end

    -- 5. 工具检测 (客户端带了什么矿镐)
    local toolName = 'pickaxe'
    if QBCore.Functions.HasItem(src, 'pickaxe_legendary', 1) then
        toolName = 'pickaxe_legendary'
    elseif QBCore.Functions.HasItem(src, 'pickaxe_pro', 1) then
        toolName = 'pickaxe_pro'
    elseif not QBCore.Functions.HasItem(src, 'pickaxe', 1) then
        feedback(src, _L(src, 'mining_need_pickaxe'), 'error')
        return
    end

    local tool = Config.Mining.Tools[toolName]

    -- 6. 加权随机选矿 (按 weight 权重)
    -- 平民技能的 grade 取当前 job 的等级（unemployed = 0，只够采入门矿）。
    local job = Player.PlayerData.job
    local grade = job and job.grade and job.grade.level or 0
    local eligibleOres = {}
    local totalWeight = 0
    for _, ore in ipairs(site.ores) do
        if grade >= ore.minGrade then
            eligibleOres[#eligibleOres + 1] = ore
            totalWeight = totalWeight + ore.weight
        end
    end
    if #eligibleOres == 0 then return end

    local roll = math.random() * totalWeight
    local cumulative = 0
    local selectedOre = eligibleOres[1]
    for _, ore in ipairs(eligibleOres) do
        cumulative = cumulative + ore.weight
        if roll <= cumulative then selectedOre = ore; break end
    end

    -- 7. 计算产出 (可能双倍)
    local yield = 1
    if math.random() < tool.yieldBonus then
        yield = 2
    end

    -- 8. 安全清洗
    if GetResourceState('core-framework') == 'started' then
        local callOk, ok, _, cleanedCount = pcall(function()
            return exports['core-framework']:service_security_ValidateItemEvent(src, selectedOre.name, yield)
        end)
        if callOk and ok and tonumber(cleanedCount) then yield = cleanedCount end
    end

    -- 8b. 日配额（S5）：按最终产出单位记账；超限不产出、不扣耐久。
    local quotaOk, quotaReason, used, limit = MiningIdentityGate.Consume(
        cid, 'mining.ore', yield)
    if not quotaOk then
        if quotaReason == 'daily_limit' then
            feedback(src, _L(src, 'mining_daily_limit', used or 0, limit or 0), 'error')
        else
            feedback(src, _L(src, 'mining_quota_unavailable'), 'error')
        end
        return
    end

    -- 9. 尝试存入组织仓库 (优先)
    local storedInOrg = false
    if GetResourceState('custom-storage') == 'started' then
        local accessOk, canAccess = pcall(function()
            return exports['custom-storage']:service_storage_CanAccess(src, 'mining_co')
        end)
        if accessOk and canAccess then
            local addOk, added = pcall(function()
                return exports['custom-storage']:service_storage_AddItem('mining_co', selectedOre.name, yield, nil, nil)
            end)
            if addOk and added then storedInOrg = true end
        end
    end

    -- fallback: 玩家背包
    if not storedInOrg then
        exports['qb-inventory']:AddItem(src, selectedOre.name, yield, nil, nil, 'Mining')
    end

    -- 10. 通知客户端结果
    TriggerClientEvent('mining:client:oreMined', src, {
        oreName = selectedOre.name,
        oreLabel = selectedOre.label,
        yield = yield,
        storedInOrg = storedInOrg,
        isDouble = yield > 1,
    })
end)

-- ==============================================================
-- 回调: 获取矿点列表
-- ==============================================================
QBCore.Functions.CreateCallback('mining:server:getSites', function(source, cb)
    local sites = {}
    for _, s in ipairs(Config.Mining.Sites) do
        table.insert(sites, {
            id = s.id,
            label = s.label,
            coords = s.coords,
            radius = s.radius,
        })
    end
    cb(sites)
end)

-- ==============================================================
-- 公共 API
-- ==============================================================
function MiningService.GetSites() return Config.Mining.Sites end
function MiningService.GetSmeltRecipes() return Config.Mining.SmeltRecipes end
function MiningService.GetToolStats(toolName) return Config.Mining.Tools[toolName] end

-- ==============================================================
-- 注册到 Bus
-- ==============================================================
if Bus and Bus.RegisterService then
    Bus.RegisterService('mining', {
        GetSites = MiningService.GetSites,
        GetSmeltRecipes = MiningService.GetSmeltRecipes,
        GetToolStats = MiningService.GetToolStats,
    })
end

-- ==============================================================
-- 命令
-- ==============================================================
QBCore.Commands.Add('mine', '查看矿点列表', {}, false, function(source)
    TriggerClientEvent('chat:addMessage', source, {
        color = { 255, 200, 50 },
        args = { '⛏️ 矿点列表', '' }
    })
    for _, s in ipairs(Config.Mining.Sites) do
        TriggerClientEvent('chat:addMessage', source, {
            color = { 200, 200, 200 },
            args = { '  ', ('%s — 坐标: %.0f, %.0f'):format(s.label, s.coords.x, s.coords.y) }
        })
    end
end, 'user')

print('[custom-mining] ⛏️  矿业服务已注册到 Bus')
