-- smelter.lua — 冶炼引擎
--
-- 矿石 → 金属锭，消耗煤炭作为燃料
-- 3 ore + 1~2 coal → 1 ingot

local QBCore = exports['qb-core']:GetCoreObject()

--- 采矿服务端反馈（C-5）：同一套分派，服务端按 source 直推。
local function feedback(src, text, kind)
    local pushKind = (kind == 'error') and 'error' or 'feed'
    pcall(function() exports['custom-notify']:Push(src, pushKind, tostring(text)) end)
end


-- ==============================================================
-- 冶炼事件
-- ==============================================================
RegisterNetEvent('mining:server:smeltOre', function(recipeId)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end

    -- 1. 技能校验（S5）：与采矿同一项 mining 资质，不再要求 job=miner。
    if not MiningIdentityGate.Allowed(src) then
        feedback(src, _L(src, 'mining_smelter_staff_only'), 'error')
        return
    end

    -- 2. 配方校验
    local recipe = nil
    for _, r in ipairs(Config.Mining.SmeltRecipes) do
        if r.id == recipeId then recipe = r; break end
    end
    if not recipe then
        feedback(src, _L(src, 'unknown_recipe'), 'error')
        return
    end

    -- 3. 原料校验
    for _, input in ipairs(recipe.inputs) do
        if not QBCore.Functions.HasItem(src, input.name, input.count) then
            feedback(src,
                ('原料不足: 需要 %d x %s'):format(input.count, input.label), 'error')
            return
        end
    end

    -- 3b. 日配额（S5）：按产出单位记账；超限不扣原料。
    local citizenid = Player.PlayerData.citizenid
    local quotaOk, quotaReason, used, limit = MiningIdentityGate.Consume(
        citizenid, 'mining.bar', recipe.output.count)
    if not quotaOk then
        if quotaReason == 'daily_limit' then
            feedback(src, _L(src, 'mining_smelt_daily_limit', used or 0, limit or 0), 'error')
        else
            feedback(src, _L(src, 'mining_quota_unavailable'), 'error')
        end
        return
    end

    -- 4. 消耗原料
    for _, input in ipairs(recipe.inputs) do
        exports['qb-inventory']:RemoveItem(src, input.name, input.count, nil, 'Smelter')
    end

    -- 5. 判定成功/失败
    if math.random() < recipe.failRate then
        feedback(src, ('冶炼失败！%s已损坏'):format(recipe.label), 'error')
        return
    end

    -- 6. 产出 → 优先组织仓库
    local storedInOrg = false
    if GetResourceState('custom-storage') == 'started' then
        local accessOk, canAccess = pcall(function()
            return exports['custom-storage']:service_storage_CanAccess(src, 'mining_co')
        end)
        if accessOk and canAccess then
            local addOk, added = pcall(function()
                return exports['custom-storage']:service_storage_AddItem('mining_co', recipe.output.name, recipe.output.count, nil, nil)
            end)
            if addOk and added then storedInOrg = true end
        end
    end
    if not storedInOrg then
        exports['qb-inventory']:AddItem(src, recipe.output.name, recipe.output.count, nil, nil, 'Smelter')
    end

    feedback(src,
        ('✅ 冶炼成功: %d x %s%s'):format(recipe.output.count, recipe.output.label,
            storedInOrg and ' (已存入组织仓库)' or ''), 'success')
end)

-- ==============================================================
-- 回调: 获取配方
-- ==============================================================
QBCore.Functions.CreateCallback('mining:server:getSmeltRecipes', function(source, cb)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player or not MiningIdentityGate.Allowed(source) then
        cb({}); return
    end
    cb(Config.Mining.SmeltRecipes)
end)

print('[mining-smelter] 🔥 冶炼引擎已加载')
