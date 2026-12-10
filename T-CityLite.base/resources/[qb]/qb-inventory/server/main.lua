-- ⚠️ 必须保留**全局**名：server/functions.lua 与 server/commands.lua 在本文件之后加载，
--    顶层直接使用这个全局；改成 local 会让它们全部索引 nil。
--    qb-core 重启后这份快照里的函数引用会失效（#459），重取见下方 onResourceStart。
QBCore = exports['qb-core']:GetCoreObject()
Inventories = {}
Drops = {}
RegisteredShops = {}

CreateThread(function()
    MySQL.query('SELECT * FROM inventories', {}, function(result)
        if result and #result > 0 then
            for i = 1, #result do
                local inventory = result[i]
                local cacheKey = inventory.identifier
                local raw = inventory.items
                if type(raw) == 'string' then
                    Inventories[cacheKey] = {
                        items = json.decode(raw) or {},
                        isOpen = false
                    }
                elseif type(raw) == 'table' then
                    Inventories[cacheKey] = {
                        items = raw,
                        isOpen = false
                    }
                else
                    Inventories[cacheKey] = {
                        items = {},
                        isOpen = false
                    }
                end
            end
            print(#result .. ' inventories successfully loaded')
        end
    end)
end)

CreateThread(function()
    while true do
        for k, v in pairs(Drops) do
            if v and (v.createdTime + (Config.CleanupDropTime * 60) < os.time()) and not Drops[k].isOpen then
                local entity = NetworkGetEntityFromNetworkId(v.entityId)
                if DoesEntityExist(entity) then DeleteEntity(entity) end
                Drops[k] = nil
            end
        end
        Wait(Config.CleanupDropInterval * 60000)
    end
end)

-- Handlers

AddEventHandler('playerDropped', function()
    for _, inv in pairs(Inventories) do
        if inv.isOpen == source then
            inv.isOpen = false
        end
    end
end)

AddEventHandler('txAdmin:events:serverShuttingDown', function()
    for inventory, data in pairs(Inventories) do
        if data.isOpen then
            MySQL.prepare('INSERT INTO inventories (identifier, items) VALUES (?, ?) ON DUPLICATE KEY UPDATE items = ?', { inventory, json.encode(data.items), json.encode(data.items) })
        end
    end
end)

RegisterNetEvent('QBCore:Server:UpdateObject', function()
    -- 🔒 服务端事件的 `source` 是数字 0，不是空串 —— 原来这个判断永远为真，
    --    任何客户端都能触发它把共享的 QBCore 对象重新取一遍。
    if source ~= 0 then return end
    QBCore = exports['qb-core']:GetCoreObject()
end)

AddEventHandler('QBCore:Server:PlayerLoaded', function(Player)
    QBCore.Functions.AddPlayerMethod(Player.PlayerData.source, 'AddItem', function(item, amount, slot, info, reason)
        return AddItem(Player.PlayerData.source, item, amount, slot, info, reason)
    end)

    QBCore.Functions.AddPlayerMethod(Player.PlayerData.source, 'RemoveItem', function(item, amount, slot, reason)
        return RemoveItem(Player.PlayerData.source, item, amount, slot, reason)
    end)

    QBCore.Functions.AddPlayerMethod(Player.PlayerData.source, 'GetItemBySlot', function(slot)
        return GetItemBySlot(Player.PlayerData.source, slot)
    end)

    QBCore.Functions.AddPlayerMethod(Player.PlayerData.source, 'GetItemByName', function(item)
        return GetItemByName(Player.PlayerData.source, item)
    end)

    QBCore.Functions.AddPlayerMethod(Player.PlayerData.source, 'GetItemsByName', function(item)
        return GetItemsByName(Player.PlayerData.source, item)
    end)

    QBCore.Functions.AddPlayerMethod(Player.PlayerData.source, 'ClearInventory', function(filterItems)
        ClearInventory(Player.PlayerData.source, filterItems)
    end)

    QBCore.Functions.AddPlayerMethod(Player.PlayerData.source, 'SetInventory', function(items)
        SetInventory(Player.PlayerData.source, items)
    end)
end)

-- #459：qb-core 重启后，上面的全局 QBCore 是旧 script host 的快照，表里的函数引用全部失效。
-- fxmanifest 已声明 dependency 'qb-core'，restart 级联会连本资源一起重启（顶层缓存重跑）；
-- 这里兜底"没有被级联带走"的情况，并把已加载玩家的方法重挂到新宿主。
-- ⚠️ 不能在事件里同步调用 export：真机实测此刻可能仍指向旧宿主，会抛
--    `Execution of function reference in script host failed`（qb-clothing / qb-shops 同款写法）。
AddEventHandler('onResourceStart', function(resourceName)
    if resourceName ~= 'qb-core' then return end
    CreateThread(function()
        for _ = 1, 30 do
            local ok, core = pcall(function() return exports['qb-core']:GetCoreObject() end)
            if ok and core then
                QBCore = core
                for k in pairs(QBCore.Functions.GetQBPlayers()) do
                    QBCore.Functions.AddPlayerMethod(k, 'AddItem', function(item, amount, slot, info)
                        return AddItem(k, item, amount, slot, info)
                    end)

                    QBCore.Functions.AddPlayerMethod(k, 'RemoveItem', function(item, amount, slot)
                        return RemoveItem(k, item, amount, slot)
                    end)

                    QBCore.Functions.AddPlayerMethod(k, 'GetItemBySlot', function(slot)
                        return GetItemBySlot(k, slot)
                    end)

                    QBCore.Functions.AddPlayerMethod(k, 'GetItemByName', function(item)
                        return GetItemByName(k, item)
                    end)

                    QBCore.Functions.AddPlayerMethod(k, 'GetItemsByName', function(item)
                        return GetItemsByName(k, item)
                    end)

                    QBCore.Functions.AddPlayerMethod(k, 'ClearInventory', function(filterItems)
                        ClearInventory(k, filterItems)
                    end)

                    QBCore.Functions.AddPlayerMethod(k, 'SetInventory', function(items)
                        SetInventory(k, items)
                    end)
                end
                return
            end
            Wait(500)
        end
    end)
end)

AddEventHandler('onResourceStart', function(resourceName)
    if resourceName ~= GetCurrentResourceName() then return end
    local Players = QBCore.Functions.GetQBPlayers()
    for k in pairs(Players) do
        QBCore.Functions.AddPlayerMethod(k, 'AddItem', function(item, amount, slot, info)
            return AddItem(k, item, amount, slot, info)
        end)

        QBCore.Functions.AddPlayerMethod(k, 'RemoveItem', function(item, amount, slot)
            return RemoveItem(k, item, amount, slot)
        end)

        QBCore.Functions.AddPlayerMethod(k, 'GetItemBySlot', function(slot)
            return GetItemBySlot(k, slot)
        end)

        QBCore.Functions.AddPlayerMethod(k, 'GetItemByName', function(item)
            return GetItemByName(k, item)
        end)

        QBCore.Functions.AddPlayerMethod(k, 'GetItemsByName', function(item)
            return GetItemsByName(k, item)
        end)

        QBCore.Functions.AddPlayerMethod(k, 'ClearInventory', function(filterItems)
            ClearInventory(k, filterItems)
        end)

        QBCore.Functions.AddPlayerMethod(k, 'SetInventory', function(items)
            SetInventory(k, items)
        end)

        Player(k).state.inv_busy = false
    end
end)

-- Functions

local function checkWeapon(source, item)
    local currentWeapon = type(item) == 'table' and item.name or item
    local ped = GetPlayerPed(source)
    local weapon = GetSelectedPedWeapon(ped)
    local weaponInfo = QBCore.Shared.Weapons[weapon]
    if weaponInfo and weaponInfo.name == currentWeapon then
        RemoveWeaponFromPed(ped, weapon)
        TriggerClientEvent('qb-weapons:client:UseWeapon', source, { name = currentWeapon }, false)
    end
end

-- Events

RegisterNetEvent('qb-inventory:server:openVending', function(data)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    -- 🔒 Security: 距离校验 — 防止远程开售货机
    --     `data` 来自客户端：不是表时下面 `data.coords` 会抛错打崩事件线程。
    if type(data) ~= 'table' or not data.coords then return end
    local playerPed = GetPlayerPed(src)
    local playerCoords = GetEntityCoords(playerPed)
    local dx = playerCoords.x - (data.coords.x or data.coords[1])
    local dy = playerCoords.y - (data.coords.y or data.coords[2])
    local dz = playerCoords.z - (data.coords.z or data.coords[3])
    if dx*dx + dy*dy + dz*dz > 9.0 then return end -- 3m 平方
    CreateShop({
        name = 'vending',
        label = 'Vending Machine',
        coords = data.coords,
        slots = #Config.VendingItems,
        items = Config.VendingItems
    })
    OpenShop(src, 'vending')
end)

RegisterNetEvent('qb-inventory:server:closeInventory', function(inventory)
    local src = source
    local QBPlayer = QBCore.Functions.GetPlayer(src)
    if not QBPlayer then return end
    -- 🔒 `inventory` 来自客户端：不是字符串时下面 `:find` 会抛错；
    --    `Player(targetId)` 在目标已下线时是 nil，直接取 `.state` 也会抛错。
    if type(inventory) ~= 'string' then return end
    Player(source).state.inv_busy = false
    if inventory:find('shop%-') then return end
    if inventory:find('otherplayer%-') then
        local targetId = tonumber(inventory:match('otherplayer%-(.+)'))
        if not targetId then return end
        local target = Player(targetId)
        if target then target.state.inv_busy = false end
        return
    end
    if Drops[inventory] then
        Drops[inventory].isOpen = false
        if #Drops[inventory].items == 0 and not Drops[inventory].isOpen then -- if no listeed items in the drop on close
            TriggerClientEvent('qb-inventory:client:removeDropTarget', -1, Drops[inventory].entityId)
            Wait(500)
            local entity = NetworkGetEntityFromNetworkId(Drops[inventory].entityId)
            if DoesEntityExist(entity) then DeleteEntity(entity) end
            Drops[inventory] = nil
        end
        return
    end
    if not Inventories[inventory] then return end
    Inventories[inventory].isOpen = false
    MySQL.prepare('INSERT INTO inventories (identifier, items) VALUES (?, ?) ON DUPLICATE KEY UPDATE items = ?', { inventory, json.encode(Inventories[inventory].items), json.encode(Inventories[inventory].items) })
end)

RegisterNetEvent('qb-inventory:server:useItem', function(item)
    local src = source
    -- 🔒 `item` 来自客户端：不是表时下面 `item.slot` 直接抛错
    if type(item) ~= 'table' then return end
    local itemData = GetItemBySlot(src, item.slot)
    if not itemData then return end
    local itemInfo = QBCore.Shared.Items[itemData.name]
    if itemData.type == 'weapon' then
        TriggerClientEvent('qb-weapons:client:UseWeapon', src, itemData, itemData.info.quality and itemData.info.quality > 0)
        TriggerClientEvent('qb-inventory:client:ItemBox', src, itemInfo, 'use')
    elseif itemData.name == 'id_card' then
        UseItem(itemData.name, src, itemData)
        TriggerClientEvent('qb-inventory:client:ItemBox', source, itemInfo, 'use')
        local playerPed = GetPlayerPed(src)
        local playerCoords = GetEntityCoords(playerPed)
        local players = QBCore.Functions.GetPlayers()
        local gender = itemData.info.gender == 0 and 'Male' or 'Female'
        for _, v in pairs(players) do
            local targetPed = GetPlayerPed(v)
            local dist = #(playerCoords - GetEntityCoords(targetPed))
            if dist < 3.0 then
                TriggerClientEvent('chat:addMessage', v, {
                    template = '<div class="chat-message advert" style="background: linear-gradient(to right, rgba(5, 5, 5, 0.6), #74807c); display: flex;"><div style="margin-right: 10px;"><i class="far fa-id-card" style="height: 100%;"></i><strong> {0}</strong><br> <strong>Civ ID:</strong> {1} <br><strong>First Name:</strong> {2} <br><strong>Last Name:</strong> {3} <br><strong>Birthdate:</strong> {4} <br><strong>Gender:</strong> {5} <br><strong>Nationality:</strong> {6}</div></div>',
                    args = {
                        'ID Card',
                        itemData.info.citizenid,
                        itemData.info.firstname,
                        itemData.info.lastname,
                        itemData.info.birthdate,
                        gender,
                        itemData.info.nationality
                    }
                })
            end
        end
    elseif itemData.name == 'driver_license' then
        UseItem(itemData.name, src, itemData)
        TriggerClientEvent('qb-inventory:client:ItemBox', src, itemInfo, 'use')
        local playerPed = GetPlayerPed(src)
        local playerCoords = GetEntityCoords(playerPed)
        local players = QBCore.Functions.GetPlayers()
        for _, v in pairs(players) do
            local targetPed = GetPlayerPed(v)
            local dist = #(playerCoords - GetEntityCoords(targetPed))
            if dist < 3.0 then
                TriggerClientEvent('chat:addMessage', v, {
                    template = '<div class="chat-message advert" style="background: linear-gradient(to right, rgba(5, 5, 5, 0.6), #657175); display: flex;"><div style="margin-right: 10px;"><i class="far fa-id-card" style="height: 100%;"></i><strong> {0}</strong><br> <strong>First Name:</strong> {1} <br><strong>Last Name:</strong> {2} <br><strong>Birth Date:</strong> {3} <br><strong>Licenses:</strong> {4}</div></div>',
                    args = {
                        'Drivers License',
                        itemData.info.firstname,
                        itemData.info.lastname,
                        itemData.info.birthdate,
                        itemData.info.type
                    }
                })
            end
        end
    else
        UseItem(itemData.name, src, itemData)
        TriggerClientEvent('qb-inventory:client:ItemBox', src, itemInfo, 'use')
    end
end)

RegisterNetEvent('qb-inventory:server:openDrop', function(dropId)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    if type(dropId) ~= 'string' then return end
    local playerPed = GetPlayerPed(src)
    local playerCoords = GetEntityCoords(playerPed)
    local drop = Drops[dropId]
    if not drop then return end
    -- 🔒 一个人打开后不发 closeInventory（改过的客户端 / 直接崩游戏）就能把这份掉落物
    --    永久锁住，别人再也打不开。超过 2 分钟允许别人接管。
    local openedAt = drop.openedAt or 0
    if drop.isOpen and drop.openedBy ~= src and (os.time() - openedAt) < 120 then return end
    -- 🔒 距离校验必须在**写租约之前**：先写 openedBy/openedAt 再判距离的话，
    --    远处的人每 120 秒调一次就能不断续租 —— 他自己开不了（随后被距离拒），
    --    但把租约一直攥在手里，站在包旁边的合法玩家永远接管不了。
    local distance = #(playerCoords - drop.coords)
    if distance > 2.5 then return end
    drop.openedBy = src
    drop.openedAt = os.time()
    local formattedInventory = {
        name = dropId,
        label = dropId,
        maxweight = drop.maxweight,
        slots = drop.slots,
        inventory = drop.items
    }
    drop.isOpen = true
    TriggerClientEvent('qb-inventory:client:openInventory', source, Player.PlayerData.items, formattedInventory)
end)

RegisterNetEvent('qb-inventory:server:updateDrop', function(dropId, coords)
    -- 🔒 Security: 校验 source 有效性 + 距离限制 + 防坐标篡改
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    if type(dropId) ~= 'string' or not Drops[dropId] then return end
    -- 坐标必须是 vector3 类型且分量在合理范围内（FiveM 地图边界: -4000 ~ 8000）
    if type(coords) ~= 'vector3' and type(coords) ~= 'table' then return end
    local cx, cy, cz = coords.x or coords[1], coords.y or coords[2], coords.z or coords[3]
    if not cx or not cy or not cz then return end
    if cx < -5000 or cx > 9000 or cy < -5000 or cy > 9000 or cz < -200 or cz > 2000 then return end
    -- 服务端距离校验：玩家当前位置与声称的掉落坐标距离不得超过 5 米
    local playerPed = GetPlayerPed(src)
    local playerCoords = GetEntityCoords(playerPed)
    local dx = playerCoords.x - cx
    local dy = playerCoords.y - cy
    local dz = playerCoords.z - cz
    if dx*dx + dy*dy + dz*dz > 25.0 then return end -- 5m 平方
    -- 🔒 归属判据用**实体真实位置**，不用记账：任何玩家都能把包捡起来带走（这是玩法），
    --    所以"只有创建者能挪"会堵死正常搬运；而只校验"玩家 ↔ 声称坐标"又会让改过的客户端
    --    把别处的包挪到自己脚下（随后 openDrop 的距离校验就形同虚设 → 远程开包拿东西）。
    local drop = Drops[dropId]
    local entity = drop.entityId and NetworkGetEntityFromNetworkId(drop.entityId) or nil
    if entity and entity ~= 0 and DoesEntityExist(entity) then
        local entityCoords = GetEntityCoords(entity)
        local ex, ey, ez = tonumber(entityCoords.x), tonumber(entityCoords.y), tonumber(entityCoords.z)
        if ex then
            local ddx, ddy, ddz = ex - cx, ey - cy, ez - cz
            if ddx * ddx + ddy * ddy + ddz * ddz > 25.0 then return end
            -- 落库用**实体真值**而不是客户端声称值：否则声称坐标可以在实体 5 米内的任意
            -- 位置滑动，叠加 openDrop 的 2.5 米半径，等于能在离包 7.5 米处开包。
            Drops[dropId].coords = vector3(ex, ey, ez)
            return
        end
    elseif drop.owner and drop.owner ~= src
        and not QBCore.Functions.HasPermission(src, 'admin') then
        return  -- 实体已不存在：退回记账判据
    end
    Drops[dropId].coords = vector3(cx, cy, cz)
end)

RegisterNetEvent('qb-inventory:server:snowball', function(action)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    -- 🔒 Security: 限流 — 防止客户端高频刷雪球
    local cooldownKey = 'snowball_' .. src
    if _snowballCooldowns == nil then _snowballCooldowns = {} end
    local now = os.time()
    if _snowballCooldowns[cooldownKey] and (now - _snowballCooldowns[cooldownKey]) < 2 then return end
    _snowballCooldowns[cooldownKey] = now
    if action == 'add' then
        AddItem(src, 'weapon_snowball', 1, false, false, 'qb-inventory:server:snowball')
    elseif action == 'remove' then
        RemoveItem(src, 'weapon_snowball', 1, false, 'qb-inventory:server:snowball')
    end
end)

-- Callbacks

QBCore.Functions.CreateCallback('qb-inventory:server:GetCurrentDrops', function(_, cb)
    cb(Drops)
end)

QBCore.Functions.CreateCallback('qb-inventory:server:createDrop', function(source, cb, item)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then
        cb(false)
        return
    end
    local playerPed = GetPlayerPed(src)
    local playerCoords = GetEntityCoords(playerPed)
    if RemoveItem(src, item.name, item.amount, item.fromSlot, 'dropped item') then
        if item.type == 'weapon' then checkWeapon(src, item) end
        TaskPlayAnim(playerPed, 'pickup_object', 'pickup_low', 8.0, -8.0, 2000, 0, 0, false, false, false)
        local bag = CreateObjectNoOffset(Config.ItemDropObject, playerCoords.x + 0.5, playerCoords.y + 0.5, playerCoords.z, true, true, false)
        local dropId = NetworkGetNetworkIdFromEntity(bag)
        local newDropId = 'drop-' .. dropId
        local itemsTable = setmetatable({ item }, {
            __len = function(t)
                local length = 0
                for _ in pairs(t) do length = length + 1 end
                return length
            end
        })
        if not Drops[newDropId] then
            Drops[newDropId] = {
                name = newDropId,
                label = 'Drop',
                items = itemsTable,
                entityId = dropId,
                createdTime = os.time(),
                owner = src,
                coords = playerCoords,
                maxweight = Config.DropSize.maxweight,
                slots = Config.DropSize.slots,
                isOpen = true
            }
            TriggerClientEvent('qb-inventory:client:setupDropTarget', -1, dropId)
        else
            table.insert(Drops[newDropId].items, item)
        end
        cb(dropId)
    else
        cb(false)
    end
end)

--- 购买回包复验资质。
--- 打开商店时 qb-shops 已经过滤过商品，但玩家保持界面 / 改过的客户端仍能对旧注册列表发
--- attemptPurchase；吊销后必须在这里再判一次，不能只信 openShop 的过滤。
--- 目前只硬拦 weapon；其他 requiredLicense 键按同一形状预留，暂不阻断。
---@param player table QBCore Player object
---@param requiredLicense string|nil
---@return boolean
local function purchaseLicenseAllows(player, requiredLicense)
    if type(requiredLicense) ~= 'string' or requiredLicense == '' then
        return true
    end
    if requiredLicense ~= 'weapon' then
        return true
    end

    local metadata = type(player) == 'table' and type(player.PlayerData) == 'table'
        and player.PlayerData.metadata or nil
    if type(metadata) ~= 'table' then
        return false
    end

    local identity = metadata.identity
    local quals = type(identity) == 'table' and identity.quals or nil
    if type(quals) == 'table' then
        -- 投影存在就是权威：无行 = unclaimed，不能再回退 legacy。
        local row = quals['weapon']
        return type(row) == 'table' and row.status == 'active'
    end

    local certStatus = metadata.cert_status
    if type(certStatus) == 'table' and certStatus.weapon == 'held' then
        return true
    end
    local licences = metadata.licences
    return type(licences) == 'table' and licences.weapon == true
end

QBCore.Functions.CreateCallback('qb-inventory:server:attemptPurchase', function(source, cb, data)
    local itemInfo = data.item
    local amount = data.amount
    local shop = string.gsub(data.shop, 'shop%-', '')
    local Player = QBCore.Functions.GetPlayer(source)

    if not Player then
        cb(false)
        return
    end

    local shopInfo = RegisteredShops[shop]
    if not shopInfo then
        cb(false)
        return
    end

    local playerPed = GetPlayerPed(source)
    local playerCoords = GetEntityCoords(playerPed)
    if shopInfo.coords then
        local shopCoords = vector3(shopInfo.coords.x, shopInfo.coords.y, shopInfo.coords.z)
        if #(playerCoords - shopCoords) > 10 then
            cb(false)
            return
        end
    end

    local shopItem = shopInfo.items[itemInfo.slot]
    if not shopItem or shopItem.name ~= itemInfo.name then -- Check if item name passed is the same as the item in that slot
        cb(false)
        return
    end

    if amount > shopItem.amount then
        TriggerClientEvent('QBCore:Notify', source, 'Cannot purchase larger quantity than currently in stock', 'error')
        cb(false)
        return
    end

    if not CanAddItem(source, itemInfo.name, amount) then
        TriggerClientEvent('QBCore:Notify', source, 'Cannot hold item', 'error')
        cb(false)
        return
    end

    -- 服务端复核（必须在扣钱之前）：吊销/暂停后不能继续买枪。
    if not purchaseLicenseAllows(Player, shopItem.requiredLicense) then
        TriggerClientEvent('QBCore:Notify', source, 'Weapon license required', 'error')
        cb(false)
        return
    end

    local price = shopItem.price * amount
    -- E-2 / E-3（UX 经济模块）：购买结果要能对账。
    --   成功 → feed「支付 −$X · 物品 ×N · 余额 $Y」（金额与余额都在，玩家能自己核）
    --   失败 → error「现金不足，还差 $Z」（不只说"钱不够"，要给差额）
    -- 文案原来只有一句英文 `You do not have enough money`。
    local function shopMoney(n)
        local num = tonumber(n) or 0
        if num == math.floor(num) then return ('%d'):format(num) end
        return ('%.2f'):format(num)
    end
    local function shopFeedback(kind, text)
        pcall(function() exports['custom-notify']:Push(source, kind, text) end)
    end

    if Player.PlayerData.money.cash >= price then
        Player.Functions.RemoveMoney('cash', price, 'shop-purchase')
        AddItem(source, itemInfo.name, amount, nil, itemInfo.info, 'shop-purchase')
        TriggerEvent('qb-shops:server:UpdateShopItems', shop, itemInfo, amount)
        local remaining = Player.PlayerData.money.cash
        local itemLabel = (itemInfo.label or itemInfo.name)
        shopFeedback('feed', ('支付 −$%s · %s ×%d · 余额 $%s'):format(
            shopMoney(price), itemLabel, amount, shopMoney(remaining)))
        cb(true)
    else
        local shortfall = price - (tonumber(Player.PlayerData.money.cash) or 0)
        shopFeedback('error', ('现金不足，还差 $%s'):format(shopMoney(shortfall)))
        cb(false)
    end
end)

QBCore.Functions.CreateCallback('qb-inventory:server:giveItem', function(source, cb, target, item, amount, slot, info)
    local player = QBCore.Functions.GetPlayer(source)
    if not player or player.PlayerData.metadata['isdead'] or player.PlayerData.metadata['inlaststand'] or player.PlayerData.metadata['ishandcuffed'] then
        cb(false)
        return
    end
    local playerPed = GetPlayerPed(source)

    local Target = QBCore.Functions.GetPlayer(target)
    if not Target or Target.PlayerData.metadata['isdead'] or Target.PlayerData.metadata['inlaststand'] or Target.PlayerData.metadata['ishandcuffed'] then
        cb(false)
        return
    end
    local targetPed = GetPlayerPed(target)

    local pCoords = GetEntityCoords(playerPed)
    local tCoords = GetEntityCoords(targetPed)
    if #(pCoords - tCoords) > 5 then
        cb(false)
        return
    end

    local itemInfo = QBCore.Shared.Items[item:lower()]
    if not itemInfo then
        cb(false)
        return
    end

    local hasItem = HasItem(source, item)
    if not hasItem then
        cb(false)
        return
    end

    local itemAmount = GetItemByName(source, item).amount
    if itemAmount <= 0 then
        cb(false)
        return
    end

    local giveAmount = tonumber(amount)
    if giveAmount > itemAmount then
        cb(false)
        return
    end

    local removeItem = RemoveItem(source, item, giveAmount, slot, 'Item given to ID #' .. target)
    if not removeItem then
        cb(false)
        return
    end

    local giveItem = AddItem(target, item, giveAmount, false, info, 'Item given from ID #' .. source)
    if not giveItem then
        cb(false)
        return
    end

    if itemInfo.type == 'weapon' then checkWeapon(source, item) end
    TriggerClientEvent('qb-inventory:client:giveAnim', source)
    TriggerClientEvent('qb-inventory:client:ItemBox', source, itemInfo, 'remove', giveAmount)
    TriggerClientEvent('qb-inventory:client:giveAnim', target)
    TriggerClientEvent('qb-inventory:client:ItemBox', target, itemInfo, 'add', giveAmount)
    if Player(target).state.inv_busy then TriggerClientEvent('qb-inventory:client:updateInventory', target) end
    cb(true)
end)

-- Item move logic

local function getItem(inventoryId, src, slot)
    local items = {}
    if inventoryId == 'player' then
        local Player = QBCore.Functions.GetPlayer(src)
        if Player and Player.PlayerData.items then
            items = Player.PlayerData.items
        end
    elseif inventoryId:find('otherplayer-') then
        local targetId = tonumber(inventoryId:match('otherplayer%-(.+)'))
        local targetPlayer = QBCore.Functions.GetPlayer(targetId)
        if targetPlayer and targetPlayer.PlayerData.items then
            items = targetPlayer.PlayerData.items
        end
    elseif inventoryId:find('drop-') == 1 then
        if Drops[inventoryId] and Drops[inventoryId]['items'] then
            items = Drops[inventoryId]['items']
        end
    else
        if Inventories[inventoryId] and Inventories[inventoryId]['items'] then
            items = Inventories[inventoryId]['items']
        end
    end

    for _, item in pairs(items) do
        if item.slot == slot then
            return item
        end
    end
    return nil
end

local function getIdentifier(inventoryId, src)
    if inventoryId == 'player' then
        return src
    elseif inventoryId:find('otherplayer-') then
        return tonumber(inventoryId:match('otherplayer%-(.+)'))
    else
        return inventoryId
    end
end

-- otherplayer-* 容器必须对应附近的在线玩家，否则客户端可伪造本事件远程搬运他人物品
-- （警察搜身 / 抢劫等合法入口已在各自事件中校验 2.5m；管理员保留远程查看能力）
local function validateOtherPlayerInventory(src, inventoryId)
    if type(inventoryId) ~= 'string' or not inventoryId:find('otherplayer%-') then
        return true
    end

    local targetId = tonumber(inventoryId:match('otherplayer%-(%d+)'))
    if not targetId then return false end

    if QBCore.Functions.HasPermission(src, 'admin') or QBCore.Functions.HasPermission(src, 'god') then
        return true
    end

    local srcPed, targetPed = GetPlayerPed(src), GetPlayerPed(targetId)
    if srcPed == 0 or targetPed == 0 then return false end
    return #(GetEntityCoords(srcPed) - GetEntityCoords(targetPed)) <= 3.0
end

RegisterNetEvent('qb-inventory:server:SetInventoryData', function(fromInventory, toInventory, fromSlot, toSlot, fromAmount, toAmount)
    if type(fromInventory) ~= 'string' or type(toInventory) ~= 'string' then return end
    if toInventory:find('shop%-') then return end

    fromSlot, toSlot, fromAmount, toAmount = tonumber(fromSlot), tonumber(toSlot), tonumber(fromAmount), tonumber(toAmount)
    if not fromSlot or not toSlot or not fromAmount or not toAmount or fromAmount < 0 or toAmount < 0 then return end

    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    if not validateOtherPlayerInventory(src, fromInventory) or not validateOtherPlayerInventory(src, toInventory) then return end

    local fromItem = getItem(fromInventory, src, fromSlot)
    local toItem = getItem(toInventory, src, toSlot)

    if fromItem then
        if not toItem and toAmount > fromItem.amount then return end
        if fromInventory == 'player' and toInventory ~= 'player' then checkWeapon(src, fromItem) end

        local fromId = getIdentifier(fromInventory, src)
        local toId = getIdentifier(toInventory, src)

        if toItem and fromItem.name == toItem.name then
            if RemoveItem(fromId, fromItem.name, toAmount, fromSlot, 'stacked item') then
                AddItem(toId, toItem.name, toAmount, toSlot, toItem.info, 'stacked item')
            end
        elseif not toItem and toAmount < fromAmount then
            if RemoveItem(fromId, fromItem.name, toAmount, fromSlot, 'split item') then
                AddItem(toId, fromItem.name, toAmount, toSlot, fromItem.info, 'split item')
            end
        else
            if toItem then
                local fromItemAmount = fromItem.amount
                local toItemAmount = toItem.amount

                if RemoveItem(fromId, fromItem.name, fromItemAmount, fromSlot, 'swapped item') and RemoveItem(toId, toItem.name, toItemAmount, toSlot, 'swapped item') then
                    AddItem(toId, fromItem.name, fromItemAmount, toSlot, fromItem.info, 'swapped item')
                    AddItem(fromId, toItem.name, toItemAmount, fromSlot, toItem.info, 'swapped item')
                end
            else
                if RemoveItem(fromId, fromItem.name, toAmount, fromSlot, 'moved item') then
                    AddItem(toId, fromItem.name, toAmount, toSlot, fromItem.info, 'moved item')
                end
            end
        end
    end
end)
