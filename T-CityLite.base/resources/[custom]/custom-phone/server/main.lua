local QBCore = exports['qb-core']:GetCoreObject()

-- PhoneIdentity lives in server/core/identity.lua (loaded before this file).

-- Create phone_numbers table if it does not exist
MySQL.ready(function()
    MySQL.query([[
        CREATE TABLE IF NOT EXISTS phone_numbers (
            id INT AUTO_INCREMENT PRIMARY KEY,
            citizenid VARCHAR(50) NOT NULL,
            number VARCHAR(20) NOT NULL UNIQUE,
            is_primary INT DEFAULT 0,
            INDEX (citizenid)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
    ]])

    -- phone_messages: SMS between players
    MySQL.query([[
        CREATE TABLE IF NOT EXISTS phone_messages (
            id INT AUTO_INCREMENT PRIMARY KEY,
            sender_number VARCHAR(20) NOT NULL,
            receiver_number VARCHAR(20) NOT NULL,
            message TEXT NOT NULL,
            timestamp DATETIME DEFAULT CURRENT_TIMESTAMP,
            is_read BOOLEAN DEFAULT FALSE,
            gps TEXT DEFAULT NULL,
            msg_status VARCHAR(20) DEFAULT NULL,
            INDEX idx_receiver (receiver_number, id),
            INDEX idx_sender (sender_number, id),
            INDEX idx_time (timestamp)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
    ]])

    -- v0.6 migration: add GPS columns to existing phone_messages table
    MySQL.query([[ALTER TABLE phone_messages ADD COLUMN IF NOT EXISTS gps TEXT DEFAULT NULL]])
    MySQL.query([[ALTER TABLE phone_messages ADD COLUMN IF NOT EXISTS msg_status VARCHAR(20) DEFAULT NULL]])

    -- phone_contacts: player address book
    MySQL.query([[
        CREATE TABLE IF NOT EXISTS phone_contacts (
            id INT AUTO_INCREMENT PRIMARY KEY,
            citizenid VARCHAR(50) NOT NULL,
            name VARCHAR(100) NOT NULL,
            number VARCHAR(20) NOT NULL,
            UNIQUE KEY uq_contact (citizenid, number),
            INDEX idx_citizenid (citizenid)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
    ]])

    -- phone_cityfeed: global bulletin board
    MySQL.query([[
        CREATE TABLE IF NOT EXISTS phone_cityfeed (
            id INT AUTO_INCREMENT PRIMARY KEY,
            citizenid VARCHAR(50) NOT NULL,
            -- citizen = 玩家帖子；city = 城市公告（世界痕迹第一条链），见 migrations/v3.15
            author_kind ENUM('citizen','city') NOT NULL DEFAULT 'citizen',
            content TEXT NOT NULL,
            likes INT DEFAULT 0,
            timestamp DATETIME DEFAULT CURRENT_TIMESTAMP,
            INDEX idx_time (timestamp)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
    ]])

    -- phone_jobboard: city job posting board
    MySQL.query([[
        CREATE TABLE IF NOT EXISTS phone_jobboard (
            id INT AUTO_INCREMENT PRIMARY KEY,
            task_id INT DEFAULT NULL,
            title VARCHAR(100) DEFAULT NULL,
            description TEXT DEFAULT NULL,
            target_tags JSON DEFAULT NULL,
            reward INT DEFAULT 0,
            status VARCHAR(20) DEFAULT 'open',
            taken_by VARCHAR(50) DEFAULT NULL,
            posted_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            deadline DATETIME DEFAULT NULL,
            INDEX idx_status (status),
            INDEX idx_posted (posted_at)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
    ]])

    -- v0.4.2: phone_calls call log table
    MySQL.query([[
        CREATE TABLE IF NOT EXISTS phone_calls (
            id INT AUTO_INCREMENT PRIMARY KEY,
            caller VARCHAR(20) NOT NULL,
            receiver VARCHAR(20) NOT NULL,
            duration INT DEFAULT 0,
            status VARCHAR(20) DEFAULT 'missed',
            timestamp DATETIME DEFAULT CURRENT_TIMESTAMP,
            INDEX idx_caller (caller),
            INDEX idx_receiver (receiver),
            INDEX idx_time (timestamp)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
    ]])

    -- phone_notifications: persistent user notification tray
    MySQL.query([[
        CREATE TABLE IF NOT EXISTS phone_notifications (
            id INT AUTO_INCREMENT PRIMARY KEY,
            citizenid VARCHAR(50) NOT NULL,
            title VARCHAR(200) NOT NULL,
            content TEXT NOT NULL,
            is_read BOOLEAN DEFAULT FALSE,
            timestamp DATETIME DEFAULT CURRENT_TIMESTAMP,
            INDEX idx_citizenid (citizenid),
            INDEX idx_time (timestamp)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
    ]])
end)

-- Helper to find online player by phone number
local function GetPlayerByPhone(phoneNum)
    for _, playerId in ipairs(QBCore.Functions.GetPlayers()) do
        local Player = QBCore.Functions.GetPlayer(playerId)
        if Player and Player.PlayerData.charinfo.phone == phoneNum then
            return Player
        end
    end
    return nil
end

-- ⚡ TTL Cache: avoid re-querying phone data on rapid open/close (30s TTL)
local phoneDataCache = {} -- { [citizenid] = { data, expires } }
local playerCitizen = {}  -- { [source] = citizenid } for playerDropped cleanup

-- Notification writes live in server/core/notify.lua; give that module the
-- one cache-eviction behaviour it needs without exposing the whole cache.
PhoneNotify.SetCacheInvalidator(function(citizenid)
    phoneDataCache[citizenid] = nil
end)

-- Job board cache shared by the open callback and the refresh thread. Declared
-- before getPhoneData on purpose: a later `local` would make the function read
-- a different (global) variable than the thread writes.
local phoneJobBoardCache = { data = nil, expires = 0 }

-- SMS window shared by the first screen and the paginated `getMessages`
-- callback. getPhoneData ships at most SMS_PAGE_SIZE messages per conversation
-- (30 x 50 conversations max); older pages are fetched on demand.
local SMS_PAGE_SIZE = 30
local SMS_PAGE_MAX = 50
local SMS_FIRST_SCREEN_MAX_ROWS = SMS_PAGE_SIZE * 50

--- Called by the job board write paths after insert/accept/complete. The
--- per-player phone cache embeds the job list, so clear both layers.
function PhoneInvalidateJobBoardCache()
    phoneJobBoardCache.expires = 0
    phoneDataCache = {}
end

-- Notifications live in server/core/notify.lua (loaded before this file).

--- Decode the extra SMS columns the NUI expects (gps object, status alias).
--- Shared by getPhoneData and getMessages so paginated rows look identical.
---@param msg table
local function NormaliseSmsRow(msg)
    if msg.gps and msg.gps ~= '' and msg.gps ~= 'null' then
        local ok, decoded = pcall(json.decode, msg.gps)
        if ok and decoded then msg.gps = decoded end
    else
        msg.gps = nil
    end
    if msg.msg_status then
        msg.status = msg.msg_status
        msg.msg_status = nil
    end
    return msg
end

-- 1. Main callback to load all phone data
QBCore.Functions.CreateCallback('phone:server:getPhoneData', function(source, cb)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb(nil) end

    local citizenid = Player.PlayerData.citizenid
    playerCitizen[source] = citizenid

    -- ⚡ Cache hit: return cached data if still valid (30s TTL)
    local cached = phoneDataCache[citizenid]
    if cached and cached.expires > os.time() then
        -- Update volatile fields (money, career, faction messages) from live state
        cached.data.playerData.money = Player.PlayerData.money
        cached.data.factionMessages = (GlobalState.FactionMessages and GlobalState.FactionMessages[cached.data.playerData.career.primary_role]) or {}
        return cb(cached.data)
    end

    local phoneNum = Player.PlayerData.charinfo.phone
    local name = Player.PlayerData.charinfo.firstname .. " " .. Player.PlayerData.charinfo.lastname

    local identity = PhoneIdentity.Resolve(source)

    -- S6d：货运档位是「当前身份之外」的维度（unemployed 也能跑欧卡），单独取一份
    -- 给 JobBoard/Quests 的职业档案卡渲染「可接合同」。资源缺失/导出异常时保持 nil。
    -- 注意：custom-career 的 GetPlayerIdentity 返回的是它自己的 CareerCache 引用，
    -- 直接挂字段会污染另一个资源的缓存（而且 job 更新后不会跟着刷新）——
    -- 这里浅拷贝一份再附加。
    if type(identity) == 'table' then
        local okTier, tier = pcall(function()
            return exports['custom-quest']:GetTruckerTier(source)
        end)
        if okTier and type(tier) == 'table' then
            local career = {}
            for key, value in pairs(identity) do career[key] = value end
            career.trucker_tier = tier
            identity = career
        end
    end

    local data = {
        success = true,
        playerData = {
            citizenid = citizenid,
            name = name,
            phone = phoneNum,
            money = Player.PlayerData.money,
            career = identity
        },
        contacts = {},
        messages = {},
        notifications = {},
        jobBoard = {},
        factionMessages = {}
    }

    -- ⚡ Parallel: fire 5 independent queries simultaneously (async counter pattern)
    local pending = 0
    local contacts, numberRows, messages, jobs, notifs

    local function tryAssemble()
        if pending > 0 then return end

        -- Process phone numbers
        local finalNumbers = {}
        local hasPrimary = false
        for _, val in ipairs(numberRows) do
            table.insert(finalNumbers, val.number)
            if val.is_primary == 1 then hasPrimary = true; data.playerData.phone = val.number end
        end
        if #finalNumbers == 0 or not hasPrimary then
            table.insert(finalNumbers, phoneNum)
            data.playerData.phone = phoneNum
            pcall(MySQL.prepare, 'INSERT IGNORE INTO phone_numbers (citizenid, number, is_primary) VALUES (?, ?, 1)', { citizenid, phoneNum })
        end
        data.playerData.phoneNumbers = finalNumbers

        data.contacts = contacts
        data.messages = messages
        data.jobBoard = jobs
        data.notifications = notifs

        local faction = identity.primary_role
        data.factionMessages = (GlobalState.FactionMessages and GlobalState.FactionMessages[faction]) or {}

        -- ⚡ Store in cache (30s TTL for personal data)
        phoneDataCache[citizenid] = { data = data, expires = os.time() + 30 }
        cb(data)
    end

    -- 1. Contacts
    pending = pending + 1
    MySQL.Async.fetchAll('SELECT id, name, number FROM phone_contacts WHERE citizenid = ? LIMIT 200', { citizenid }, function(result)
        contacts = result or {}
        pending = pending - 1
        tryAssemble()
    end)

    -- 2. Phone numbers
    pending = pending + 1
    MySQL.Async.fetchAll('SELECT number, is_primary FROM phone_numbers WHERE citizenid = ? LIMIT 50', { citizenid }, function(result)
        numberRows = result or {}
        pending = pending - 1
        tryAssemble()
    end)

    -- 3. Messages: newest SMS_PAGE_SIZE (30) per conversation in ONE query.
    -- The window function partitions by "the other party", so one chatty thread
    -- can no longer push every other conversation out of the payload. The outer
    -- LIMIT is a hard ceiling for pathological accounts. Column whitelist (no
    -- SELECT *) keeps message/gps payloads predictable.
    pending = pending + 1
    MySQL.Async.fetchAll(
        'SELECT id, sender_number, receiver_number, message, timestamp, is_read, gps, msg_status FROM ('
            .. 'SELECT id, sender_number, receiver_number, message, timestamp, is_read, gps, msg_status,'
            .. ' ROW_NUMBER() OVER ('
            .. '  PARTITION BY CASE WHEN sender_number = ? THEN receiver_number ELSE sender_number END'
            .. '  ORDER BY id DESC'
            .. ' ) AS row_num'
            .. ' FROM phone_messages'
            .. ' WHERE sender_number = ? OR receiver_number = ?'
            .. ') ranked WHERE row_num <= ' .. SMS_PAGE_SIZE
            .. ' ORDER BY id DESC LIMIT ' .. SMS_FIRST_SCREEN_MAX_ROWS,
        { phoneNum, phoneNum, phoneNum },
        function(result)
            messages = result or {}
            for _, msg in ipairs(messages) do NormaliseSmsRow(msg) end
            pending = pending - 1
            tryAssemble()
        end
    )

    -- 4. Job board (cache-aware: skip query if cache warm)
    if phoneJobBoardCache.data and phoneJobBoardCache.expires > os.time() then
        jobs = phoneJobBoardCache.data
    else
        pending = pending + 1
        MySQL.Async.fetchAll('SELECT id, task_id, title, description, target_tags, reward, status, taken_by, posted_at, deadline FROM phone_jobboard ORDER BY posted_at DESC LIMIT 20', {}, function(result)
            jobs = result or {}
            for i = 1, #jobs do
                if jobs[i] and type(jobs[i].target_tags) == 'string' then
                    local ok, decoded = pcall(json.decode, jobs[i].target_tags)
                    jobs[i].target_tags = ok and decoded or nil
                end
            end
            phoneJobBoardCache = { data = jobs, expires = os.time() + 120 }
            pending = pending - 1
            tryAssemble()
        end)
    end

    -- 5. Notifications (persistent, newest first, limit 50)
    pending = pending + 1
    MySQL.Async.fetchAll('SELECT id, title, content, app_id, is_read, timestamp FROM phone_notifications WHERE citizenid = ? ORDER BY timestamp DESC LIMIT 50', { citizenid }, function(result)
        notifs = result or {}
        pending = pending - 1
        tryAssemble()
    end)
end)

-- ⚡ Job board background refresh (every 2 minutes)
CreateThread(function()
    while true do
        Wait(2 * 60 * 1000)
        local jobs = MySQL.query.await(
            'SELECT id, task_id, title, description, target_tags, reward, status, taken_by, posted_at, deadline FROM phone_jobboard ORDER BY posted_at DESC LIMIT 20', {}) or {}
        for i = 1, #jobs do
            if jobs[i] and type(jobs[i].target_tags) == 'string' then
                local ok, decoded = pcall(json.decode, jobs[i].target_tags)
                jobs[i].target_tags = ok and decoded or nil
            end
        end
        phoneJobBoardCache = { data = jobs, expires = os.time() + 120 }
    end
end)

-- ----------------------------------------------------
-- Contact CRUD Callbacks
-- ----------------------------------------------------
QBCore.Functions.CreateCallback('phone:server:addContact', function(source, cb, name, number)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false, message = 'Invalid player' }) end

    if not name or #name == 0 or #name > 30 then
        return cb({ success = false, message = 'Name must be between 1 and 30 characters' })
    end
    if not number or #number == 0 or #number > 15 then
        return cb({ success = false, message = 'Number must be between 1 and 15 digits' })
    end

    local citizenid = Player.PlayerData.citizenid

    MySQL.Async.insert('INSERT INTO phone_contacts (citizenid, name, number) VALUES (?, ?, ?) ON DUPLICATE KEY UPDATE name = VALUES(name)', {
        citizenid, name, number
    }, function(result)
        local contactId = PhoneDb.InsertId(result)
        phoneDataCache[citizenid] = nil -- ⚡ Invalidate cache
        if contactId > 0 then
            cb({ success = true, contact = { id = contactId, citizenid = citizenid, name = name, number = number } })
        else
            cb({ success = false, message = 'Database error' })
        end
    end)
end)

QBCore.Functions.CreateCallback('phone:server:deleteContact', function(source, cb, id)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false }) end

    MySQL.Async.execute('DELETE FROM phone_contacts WHERE id = ? AND citizenid = ?', { id, Player.PlayerData.citizenid }, function(affected)
        phoneDataCache[Player.PlayerData.citizenid] = nil -- ⚡ Invalidate cache
        cb({ success = PhoneDb.AffectedRows(affected) > 0 })
    end)
end)

-- ----------------------------------------------------
-- SMS Callbacks
-- ----------------------------------------------------
QBCore.Functions.CreateCallback('phone:server:sendMessage', function(source, cb, receiver_number, message)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false, message = 'Invalid player' }) end

    -- Input validation (Security Hardening)
    if not receiver_number or #receiver_number == 0 or #receiver_number > 15 then
        return cb({ success = false, message = 'Invalid recipient number' })
    end
    if not message or #message == 0 or #message > 500 then
        return cb({ success = false, message = 'Message must be between 1 and 500 characters' })
    end

    local sender_number = Player.PlayerData.charinfo.phone

    MySQL.Async.insert('INSERT INTO phone_messages (sender_number, receiver_number, message) VALUES (?, ?, ?)', {
        sender_number, receiver_number, message
    }, function(result)
        local messageId = PhoneDb.InsertId(result)
        if messageId > 0 then
            local msgData = {
                id = messageId,
                sender_number = sender_number,
                receiver_number = receiver_number,
                message = message,
                timestamp = os.date('%Y-%m-%d %H:%M:%S'),
                is_read = false
            }

            -- Route real-time event to recipient if online
            local targetPlayer = GetPlayerByPhone(receiver_number)
            if targetPlayer then
                TriggerClientEvent('phone:client:newMessage', targetPlayer.PlayerData.source, msgData)
                -- Transition period: the legacy event above stays, the unified
                -- channel is additive until every app subscribes to it.
                PhoneEvents.Push(targetPlayer.PlayerData.source, 'message.new', msgData)
                -- Server-originated: persisted and pushed once. The client echo
                -- of this event is dropped by phone:server:storeNotification.
                PhoneNotify(targetPlayer.PlayerData.source, {
                    title = "💬 New Message",
                    content = "From " .. (Player.PlayerData.charinfo.firstname .. " " .. Player.PlayerData.charinfo.lastname) .. ": " .. message,
                })
            end

            cb({ success = true, message = msgData })
        else
            cb({ success = false, message = 'Database error' })
        end
    end)
end)

RegisterNetEvent('phone:server:markMessagesRead', function(sender_number)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    
    local my_number = Player.PlayerData.charinfo.phone
    MySQL.Async.execute('UPDATE phone_messages SET is_read = 1 WHERE sender_number = ? AND receiver_number = ?', {
        sender_number, my_number
    })
end)

-- ----------------------------------------------------
-- SMS pagination (keyset)
-- ----------------------------------------------------
-- Older messages for one conversation. `number` must be a conversation the
-- caller can actually see: their own charinfo number, a saved contact, or a
-- counterparty already present in one of their own messages (system senders
-- such as 'City Services' and unknown inbound numbers are not contacts). The
-- SQL below is scoped to the caller's charinfo number as well, so an arbitrary
-- number can never read another player's thread.
QBCore.Functions.CreateCallback('phone:server:getMessages', function(source, cb, payload)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false, message = 'Invalid player' }) end

    local data = type(payload) == 'table' and payload or {}
    local number = data.number
    if type(number) ~= 'string' or number == '' or #number > 20 then
        return cb({ success = false, message = 'Invalid conversation number' })
    end

    -- Keyset cursor: strictly older than the oldest id the client holds.
    local beforeId = tonumber(data.before_id)
    if beforeId and beforeId <= 0 then beforeId = nil end

    local limit = math.floor(tonumber(data.limit) or SMS_PAGE_SIZE)
    if limit < 1 then limit = 1 end
    if limit > SMS_PAGE_MAX then limit = SMS_PAGE_MAX end

    local citizenid = Player.PlayerData.citizenid
    local ownNumber = Player.PlayerData.charinfo.phone

    local ok, result = pcall(function()
        local allowed = number == ownNumber
        if not allowed then
            local contact = MySQL.query.await(
                'SELECT 1 AS allowed FROM phone_contacts WHERE citizenid = ? AND number = ? LIMIT 1',
                { citizenid, number })
            allowed = contact ~= nil and #contact > 0
        end
        if not allowed then
            local history = MySQL.query.await(
                'SELECT 1 AS allowed FROM phone_messages'
                    .. ' WHERE (sender_number = ? AND receiver_number = ?)'
                    .. ' OR (sender_number = ? AND receiver_number = ?) LIMIT 1',
                { number, ownNumber, ownNumber, number })
            allowed = history ~= nil and #history > 0
        end
        if not allowed then
            return { success = false, message = 'Conversation not allowed' }
        end

        local args = { ownNumber, number, number, ownNumber }
        local sql = 'SELECT id, sender_number, receiver_number, message, timestamp, is_read, gps, msg_status'
            .. ' FROM phone_messages'
            .. ' WHERE ((sender_number = ? AND receiver_number = ?)'
            .. ' OR (sender_number = ? AND receiver_number = ?))'
        if beforeId then
            sql = sql .. ' AND id < ?'
            args[#args + 1] = beforeId
        end
        -- One extra row tells the client whether another page exists without a
        -- second round trip; the probe row itself is not sent.
        local queryLimit = limit + 1
        -- `queryLimit` is a clamped integer, never user text: safe to inline.
        sql = sql .. ' ORDER BY id DESC LIMIT ' .. queryLimit

        local messages = MySQL.query.await(sql, args) or {}
        local hasMore = #messages > limit
        if hasMore then messages[#messages] = nil end
        for _, msg in ipairs(messages) do NormaliseSmsRow(msg) end

        local last = messages[#messages]
        return {
            success = true,
            messages = messages,
            next_before_id = last and last.id or nil,
            has_more = hasMore,
        }
    end)

    if not ok then
        print(('[custom-phone] phone:server:getMessages failed: %s'):format(result))
        return cb({ success = false, message = 'Database error' })
    end
    cb(result)
end)

-- ----------------------------------------------------
-- Server-side system messages (trusted resources only)
-- ----------------------------------------------------
-- custom-director calls this after a human approval. No net event or callback
-- is registered for this path, so a client can never inject a system sender.
-- sender_number stores the sender label, not a number: phone_messages has no
-- foreign key, so a label such as 'City Services' is allowed and is rendered
-- as-is by the client. Labels beyond 20 chars do not fit the VARCHAR(20)
-- sender_number column; the default label does.
-- Validation and label handling live in server/sms.lua (loaded before this
-- file) so the rules can be unit tested without a FiveM runtime.
--- Server-side system message. Not exposed to clients.
---@param receiverNumber string
---@param message string
---@param senderLabel string|nil  默认 'City Services'
---@return boolean ok, string|nil errCode
exports('SendSystemMessage', function(receiverNumber, message, senderLabel)
    local valid, validationError = Sms.Validate(receiverNumber, message)
    if not valid then return false, validationError end

    local sender = Sms.SenderLabel(senderLabel)

    local insertOk, insertResult = pcall(function()
        return MySQL.insert.await(
            'INSERT INTO phone_messages (sender_number, receiver_number, message) VALUES (?, ?, ?)',
            { sender, receiverNumber, message })
    end)
    local insertId = insertOk and PhoneDb.InsertId(insertResult) or 0
    if insertId == 0 then
        return false, 'db_error'
    end

    -- Online receiver: push the same two client events the player-to-player
    -- callback sends. Offline receivers still get the persisted row.
    local targetPlayer = GetPlayerByPhone(receiverNumber)
    if targetPlayer then
        local timestamp = os.date('%Y-%m-%d %H:%M:%S')
        local msgData = {
            id = insertId,
            sender_number = sender,
            receiver_number = receiverNumber,
            message = message,
            timestamp = timestamp,
            is_read = false,
        }
        TriggerClientEvent('phone:client:newMessage', targetPlayer.PlayerData.source, msgData)
        PhoneEvents.Push(targetPlayer.PlayerData.source, 'message.new', msgData)
        PhoneNotify(targetPlayer.PlayerData.source, {
            title = sender,
            content = Sms.TruncateChars(message, 200),
        })
    end

    return true, nil
end)

-- ----------------------------------------------------
-- CityFeed 城市公告（世界痕迹第一条链的出海口）
-- ----------------------------------------------------
-- 谁调：core-framework 的世界痕迹写者结案后触发（将来也可能由 director 的 L1 动作触发）。
-- 为什么是导出而不是 net event：玩家不该能发城市公告；导出只在服务端侧可达。
-- 校验规则在 server/city_feed.lua（可离线反证），这里只做 IO。
-- 文案是模板拼出来的（见调用方），本函数不接任何生成式模型。
--- 写一条城市公告。
---@param content string
---@param meta table|nil { region_id, region_label, incident_id } 预留：本阶段不入库、不打日志
---@return boolean ok, number|string id_or_code
exports('PostCityBulletin', function(content, meta)
    local valid, cleaned = CityFeed.ValidateBulletin(content)
    if not valid then return false, cleaned end

    local okInsert, insertResult = pcall(function()
        return MySQL.insert.await(
            'INSERT INTO phone_cityfeed (citizenid, content, author_kind) VALUES (?, ?, ?)',
            { CityFeed.CITY_AUTHOR, cleaned, 'city' })
    end)
    local postId = okInsert and PhoneDb.InsertId(insertResult) or 0
    if postId == 0 then
        return false, 'db_error'
    end

    -- 不做实时推送：CityFeed 在 App 打开时拉一次（onMount → getCityFeed），
    -- 结案后的公告下一次打开就能看到。少一条客户端 net event = 少一个契约面。
    print(('[custom-phone] city bulletin #%s: %s'):format(tostring(postId), cleaned))
    return true, postId
end)

-- ----------------------------------------------------
-- Notification Persistence (DB-backed)
-- ----------------------------------------------------
-- Notifications created by server code are persisted and pushed by
-- server/core/notify.lua. The only notification that can arrive here is a
-- client-originated one, which is stored without being echoed back.
RegisterNetEvent('phone:server:storeNotification', function(notification, origin)
    if type(notification) ~= 'table' then return end

    -- Server-pushed notifications are already stored before they are sent.
    -- Older clients echo them back from phone:client:newNotification; dropping
    -- that echo breaks the store -> push -> store loop and keeps one row.
    if origin == 'server' or notification.origin == 'server' then return end

    PhoneNotify.Store(source, notification, 'client')
end)

QBCore.Functions.CreateCallback('phone:server:markNotificationsRead', function(source, cb)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false }) end
    MySQL.Async.execute('UPDATE phone_notifications SET is_read = 1 WHERE citizenid = ?', {
        Player.PlayerData.citizenid
    }, function(_)
        phoneDataCache[Player.PlayerData.citizenid] = nil
        cb({ success = true })
    end)
end)

QBCore.Functions.CreateCallback('phone:server:clearNotifications', function(source, cb)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false }) end
    MySQL.Async.execute('DELETE FROM phone_notifications WHERE citizenid = ?', {
        Player.PlayerData.citizenid
    }, function(_)
        phoneDataCache[Player.PlayerData.citizenid] = nil
        cb({ success = true })
    end)
end)

QBCore.Functions.CreateCallback('phone:server:deleteNotification', function(source, cb, id)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false }) end
    MySQL.Async.execute('DELETE FROM phone_notifications WHERE id = ? AND citizenid = ?', {
        id, Player.PlayerData.citizenid
    }, function(affected)
        if PhoneDb.AffectedRows(affected) > 0 then
            phoneDataCache[Player.PlayerData.citizenid] = nil
            cb({ success = true })
        else
            cb({ success = false })
        end
    end)
end)

-- ----------------------------------------------------
-- CityFeed Callbacks & SQL
-- ----------------------------------------------------
QBCore.Functions.CreateCallback('phone:server:getCityFeed', function(source, cb)
    -- author_kind 决定这一条是玩家帖子还是城市公告（世界痕迹第一条链）。
    -- 名字解析放在 Lua 里：city 行没有 players 记录，JOIN 只会给 NULL。
    MySQL.Async.fetchAll('SELECT f.id, f.citizenid, f.content, f.likes, f.timestamp, f.author_kind, p.charinfo FROM phone_cityfeed f LEFT JOIN players p ON f.citizenid = p.citizenid ORDER BY f.timestamp DESC LIMIT 30', {}, function(posts)
        local formatted = {}
        for i = 1, #posts do
            local row = posts[i]
            local name = nil
            if type(row.charinfo) == 'string' and row.charinfo ~= '' then
                local okChar, char = pcall(json.decode, row.charinfo)
                if okChar and type(char) == 'table' and char.firstname then
                    name = ('%s %s'):format(char.firstname, char.lastname or '')
                end
            end
            local formattedRow = CityFeed.FormatRow({
                id = row.id,
                citizenid = row.citizenid,
                name = name,
                content = row.content,
                likes = row.likes,
                timestamp = row.timestamp,
                author_kind = row.author_kind,
            })
            if formattedRow then table.insert(formatted, formattedRow) end
        end
        cb({ success = true, feed = formatted })
    end)
end)

QBCore.Functions.CreateCallback('phone:server:postCityFeed', function(source, cb, content)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false, message = 'Invalid player' }) end

    -- Input validation (Security Hardening)
    if not content or #content == 0 or #content > 200 then
        return cb({ success = false, message = 'Content must be between 1 and 200 characters' })
    end

    local citizenid = Player.PlayerData.citizenid
    local name = Player.PlayerData.charinfo.firstname .. " " .. Player.PlayerData.charinfo.lastname

    -- author_kind 由服务端写死为 citizen：客户端参数里没有、也不接受这个字段。
    MySQL.Async.insert("INSERT INTO phone_cityfeed (citizenid, content, author_kind) VALUES (?, ?, 'citizen')", {
        citizenid, content
    }, function(result)
        local postId = PhoneDb.InsertId(result)
        if postId > 0 then
            cb({
                success = true,
                post = {
                    id = postId,
                    name = name,
                    author_kind = 'citizen',
                    citizenid = citizenid,
                    content = content,
                    likes = 0,
                    timestamp = os.date('%Y-%m-%d %H:%M:%S')
                }
            })
        else
            cb({ success = false })
        end
    end)
end)

QBCore.Functions.CreateCallback('phone:server:likeCityFeed', function(source, cb, id)
    MySQL.Async.execute('UPDATE phone_cityfeed SET likes = likes + 1 WHERE id = ?', { id }, function(affected)
        if PhoneDb.AffectedRows(affected) > 0 then
            MySQL.Async.fetchScalar('SELECT likes FROM phone_cityfeed WHERE id = ?', { id }, function(likes)
                cb({ success = true, likes = likes or 0 })
            end)
        else
            cb({ success = false })
        end
    end)
end)

-- ----------------------------------------------------
-- v0.4.2 Advanced Premium NUI Callback Registrations
-- ----------------------------------------------------

-- 1. Mobile Nearby Citizens Scanner (Pay / Share card scanner)
QBCore.Functions.CreateCallback('phone:server:getNearbyPlayers', function(source, cb)
    local src = source
    local ped = GetPlayerPed(src)
    if not ped or ped <= 0 then return cb({}) end

    local playerCoords = GetEntityCoords(ped)
    local nearbyList = {}

    for _, playerId in ipairs(QBCore.Functions.GetPlayers()) do
        if playerId ~= src then
            local targetPed = GetPlayerPed(playerId)
            if targetPed and targetPed > 0 then
                local targetCoords = GetEntityCoords(targetPed)
                local dist = #(playerCoords - targetCoords)
                if dist <= 8.0 then
                    local Target = QBCore.Functions.GetPlayer(playerId)
                    if Target then
                        table.insert(nearbyList, {
                            id = playerId,
                            name = Target.PlayerData.charinfo.firstname .. " " .. Target.PlayerData.charinfo.lastname,
                            phone = Target.PlayerData.charinfo.phone
                        })
                    end
                end
            end
        end
    end
    cb(nearbyList)
end)

-- 2. AirDrop Contact sharing to nearby player
QBCore.Functions.CreateCallback('phone:server:shareContactNearby', function(source, cb, targetPlayerId, contactName, contactNumber)
    local Player = QBCore.Functions.GetPlayer(source)
    local Target = QBCore.Functions.GetPlayer(targetPlayerId)
    if not Player or not Target then return cb({ success = false, message = 'Citizen not found' }) end

    -- Verify distance is still < 8m (Security boundary validation)
    local pPed = GetPlayerPed(source)
    local tPed = GetPlayerPed(targetPlayerId)
    if pPed and tPed then
        local dist = #(GetEntityCoords(pPed) - GetEntityCoords(tPed))
        if dist > 8.0 then
            return cb({ success = false, message = 'Target citizen has walked too far away' })
        end
    end

    -- Input validation (Security Hardening)
    if not contactName or #contactName == 0 or #contactName > 30 then
        return cb({ success = false, message = 'Name must be between 1 and 30 characters' })
    end
    if not contactNumber or #contactNumber == 0 or #contactNumber > 15 then
        return cb({ success = false, message = 'Number must be between 1 and 15 digits' })
    end

    local targetCid = Target.PlayerData.citizenid

    -- Insert contact directly into target player database
    MySQL.Async.insert('INSERT INTO phone_contacts (citizenid, name, number) VALUES (?, ?, ?) ON DUPLICATE KEY UPDATE name = VALUES(name)', {
        targetCid, contactName, contactNumber
    }, function(result)
        if PhoneDb.InsertId(result) > 0 then
            -- Persisted server-originated notification (pushed once).
            PhoneNotify(targetPlayerId, {
                title = "📥 Contact Received",
                content = ("%s shared their card: %s. Added to contacts!"):format(contactName, contactNumber),
            })
            cb({ success = true, message = 'Contact shared successfully!' })
        else
            cb({ success = false, message = 'Database error' })
        end
    end)
end)

-- 2.9 车库坐标（Garage App 的"在地图上标注"按需解析）
-- 为什么不塞进车辆列表：qb-garages 没启动 / 车库被删时坐标是 nil，按钮就整个不渲染 ——
-- 玩家看到的是"这个 App 没有标注功能"，而不是"这间车库没有坐标"。
QBCore.Functions.CreateCallback('phone:server:garageCoords', function(_, cb, garageKey)
    local key = tostring(garageKey or '')
    if key == '' then return cb(nil) end
    local ok, garages = pcall(function() return exports['qb-garages']:getAllGarages() end)
    if not ok or type(garages) ~= 'table' then return cb(nil) end
    -- ⚠️ qb-garages 的 getAllGarages() 返回的是**数组**（`garages[#garages+1] = { name = 车库键 }`），
    -- 不是 name → entry 的字典。原来直接 `garages[key]` 永远 nil，手机里的「📍 地图」点了没反应
    -- （PO 2026-11-12 报的"手机车库无法给出载具位置"）。
    local entry = nil
    if garages[key] then
        entry = garages[key]            -- 兼容将来改成字典
    else
        for _, candidate in pairs(garages) do
            if type(candidate) == 'table' and candidate.name == key then entry = candidate break end
        end
    end
    if type(entry) ~= 'table' then return cb(nil) end
    local point = entry.takeVehicle or entry.putVehicle
    if not point or not point.x or not point.y then return cb(nil) end
    cb({ x = point.x + 0.0, y = point.y + 0.0 })
end)

-- 3. Fetch owned vehicles for Garage App
QBCore.Functions.CreateCallback('phone:server:getOwnedVehicles', function(source, cb)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({}) end

    MySQL.Async.fetchAll('SELECT vehicle, plate, garage, state, fuel, engine, body, depotprice, status FROM player_vehicles WHERE citizenid = ? LIMIT 200', {
        Player.PlayerData.citizenid
    }, function(vehicles)
        local list = {}
        for i = 1, #vehicles do
            local depotPrice = tonumber(vehicles[i].depotprice) or 0
            local status = "Stored"
            if vehicles[i].state == 0 then
                status = "Out of Garage"
            elseif vehicles[i].state == 2 or depotPrice > 0 then
                status = "Impounded"
            end

            -- 扣押原因：库里没有专门字段，约定写在 status 列里（'impound:<原因>'），
            -- 没有就留空 —— 前端显示"原因未记录"，不编造。
            local rawStatus = tostring(vehicles[i].status or '')
            local impoundReason = ''
            local captured = rawStatus:match('^impound:(.+)$')
            if captured then impoundReason = captured:sub(1, 60) end

            -- 车库坐标：手机里能一键在地图标注（PO 2026-11-10 提的"pillboxgarage 在哪"）
            local coords = nil
            local ok, garages = pcall(function() return exports['qb-garages']:getAllGarages() end)
            if ok and type(garages) == 'table' then
                local entry = garages[vehicles[i].garage or '']
                if type(entry) == 'table' then
                    local point = entry.takeVehicle or entry.putVehicle
                    if type(point) == 'table' or type(point) == 'vector3' or type(point) == 'vector4' then
                        coords = { x = point.x, y = point.y }
                    end
                end
            end

            -- Match friendly model name
            local model = vehicles[i].vehicle:upper()
            table.insert(list, {
                model = model,
                plate = vehicles[i].plate,
                garage = vehicles[i].garage or "Main Impound",
                garageKey = vehicles[i].garage or '',
                coords = coords,
                status = status,
                depotPrice = depotPrice,
                impoundReason = impoundReason,
                fuel = tonumber(vehicles[i].fuel) or 100,
                engine = math.floor((tonumber(vehicles[i].engine) or 1000) / 10),
                body = math.floor((tonumber(vehicles[i].body) or 1000) / 10)
            })
        end
        cb(list)
    end)
end)

-- 4. Yellow Pages & Service Hotline callbacks

-- Batch endpoint: get all hotline statuses in one call
QBCore.Functions.CreateCallback('phone:server:getAllHotlineStatus', function(source, cb)
    local result = {}
    local jobTypes = { 'police', 'surrender', 'ambulance', 'mechanic', 'mayor', 'bank' }
    local playerJobs = {}

    for _, pid in ipairs(QBCore.Functions.GetPlayers()) do
        -- Hotline keys are QB job names (police/ambulance/...), not the NUI
        -- role, so count the resolved identity's job_name.
        local identity = PhoneIdentity.Resolve(pid)
        local job = identity.job_name
        if job and job ~= 'unemployed' and job ~= 'none' then
            playerJobs[job] = (playerJobs[job] or 0) + 1
        end
    end

    for _, jt in ipairs(jobTypes) do
        result[jt] = playerJobs[jt] or 0
    end

    cb(result)
end)

QBCore.Functions.CreateCallback('phone:server:getHotlineStatus', function(source, cb, jobType)
    local count = 0
    for _, playerId in ipairs(QBCore.Functions.GetPlayers()) do
        local Player = QBCore.Functions.GetPlayer(playerId)
        if Player and Player.PlayerData.job.name == jobType and Player.PlayerData.job.onduty then
            count = count + 1
        end
    end
    cb(count)
end)

-- 5. Trigger active transfer ringing on relevant on-duty workers
QBCore.Functions.CreateCallback('phone:server:triggerHotlineCall', function(source, cb, jobType)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false }) end

    local callerName = Player.PlayerData.charinfo.firstname .. " " .. Player.PlayerData.charinfo.lastname
    local callerPhone = Player.PlayerData.charinfo.phone

    local activeWorkers = {}
    for _, playerId in ipairs(QBCore.Functions.GetPlayers()) do
        local Target = QBCore.Functions.GetPlayer(playerId)
        if Target and Target.PlayerData.job.name == jobType and Target.PlayerData.job.onduty then
            table.insert(activeWorkers, playerId)
            
            -- Persisted server-originated notification (pushed once).
            PhoneNotify(playerId, {
                title = "📞 Inbound Hot Call",
                content = ("Emergency call from %s (%s)"):format(callerName, callerPhone),
            })
        end
    end

    if #activeWorkers > 0 then
        cb({ success = true, active = true, message = 'Connecting to available agents...' })
    else
        cb({ success = true, active = false, message = 'All lines busy. Re-routing to automated system.' })
    end
end)

-- 6. Automated IVR dynamic query
QBCore.Functions.CreateCallback('phone:server:queryAutomatedIvr', function(source, cb, actionType)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb(nil) end

    if actionType == 'economy' then
        local wage = GetConvar and GetConvar('economy_wage_multiplier', '1.0') or '1.0'
        cb({
            title = "📊 Market Index",
            info = ("Economy Wage Multiplier: %s | Maze Bank Savings Rate: 1.25%% APR"):format(wage)
        })
    elseif actionType == 'licenses' then
        local licenses = Player.PlayerData.metadata['licences'] or {}
        local list = {}
        for k, v in pairs(licenses) do
            if v then table.insert(list, k:upper()) end
        end
        cb({
            title = "🪪 Gov Certificates",
            info = #list > 0 and ("Active Licenses: " .. table.concat(list, ", ")) or "No certified licenses found."
        })
    else
        cb(nil)
    end
end)

-- ----------------------------------------------------
-- Phone Call System (real server-side implementation)
-- ----------------------------------------------------

-- In-memory active calls: { [callId] = { caller, receiver, startTime, status } }
local activeCalls = {}
local RING_TIMEOUT_MS = 45000

-- pma-voice owns the real voice channel; calls are silent without it. Keep the
-- export optional so the phone still works on a server without the resource.
local function setVoiceChannel(src, channel)
    if not src or src <= 0 then return end
    pcall(function() exports['pma-voice']:setPlayerCall(src, channel) end)
end

QBCore.Functions.CreateCallback('phone:server:initiateCall', function(source, cb, targetNumber)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false, message = 'Invalid player' }) end

    local callerNumber = Player.PlayerData.charinfo.phone
    local callerName = Player.PlayerData.charinfo.firstname .. ' ' .. Player.PlayerData.charinfo.lastname

    if targetNumber == callerNumber then
        return cb({ success = false, message = 'Cannot call yourself' })
    end
    if not targetNumber or #targetNumber == 0 then
        return cb({ success = false, message = 'Invalid number' })
    end

    -- Find target player
    local targetPlayer = nil
    for _, pid in ipairs(QBCore.Functions.GetPlayers()) do
        local P = QBCore.Functions.GetPlayer(pid)
        if P and P.PlayerData.charinfo.phone == targetNumber then
            targetPlayer = P
            break
        end
    end

    if not targetPlayer then
        -- Offline: record as missed call
        MySQL.Async.insert('INSERT INTO phone_calls (caller, receiver, status) VALUES (?, ?, ?)', {
            callerNumber, targetNumber, 'missed'
        })
        return cb({ success = false, message = 'Number unreachable. Left a missed call.' })
    end

    -- Create call record
    MySQL.Async.insert('INSERT INTO phone_calls (caller, receiver, status) VALUES (?, ?, ?)', {
        callerNumber, targetNumber, 'ringing'
    }, function(result)
        -- activeCalls keys must be scalars: the NUI round-trips callId through
        -- JSON, so a table key ({ insertId = ... }) could never be looked up.
        local callId = PhoneDb.InsertId(result)
        if callId == 0 then return cb({ success = false, message = 'Database error' }) end

        activeCalls[callId] = {
            caller = source,
            receiver = targetPlayer.PlayerData.source,
            callerNumber = callerNumber,
            receiverNumber = targetNumber,
            startTime = os.time(),
            status = 'ringing'
        }

        -- Ring timeout: an unanswered call must not stay 'ringing' forever
        -- (receiver crashed/closed the phone). Only the same call object may
        -- be timed out; a newer call with the same id cannot happen, but a
        -- rejected/answered call has been removed or changed status.
        local thisCall = activeCalls[callId]
        SetTimeout(RING_TIMEOUT_MS, function()
            if activeCalls[callId] ~= thisCall or thisCall.status ~= 'ringing' then return end
            activeCalls[callId] = nil
            MySQL.Async.execute('UPDATE phone_calls SET status = ?, duration = ? WHERE id = ?', {
                'missed', 0, callId,
            })
            setVoiceChannel(thisCall.caller, 0)
            setVoiceChannel(thisCall.receiver, 0)
            TriggerClientEvent('phone:client:callEnded', thisCall.caller, { callId = callId, status = 'missed' })
            TriggerClientEvent('phone:client:callEnded', thisCall.receiver, { callId = callId, status = 'missed' })
        end)

        -- Push incoming call to target
        TriggerClientEvent('phone:client:incomingCall', targetPlayer.PlayerData.source, {
            callId = callId,
            callerNumber = callerNumber,
            callerName = callerName
        })

        cb({ success = true, callId = callId, message = 'Calling ' .. targetNumber .. '...' })
    end)
end)

-- ----------------------------------------------------
-- System / dispatch call (no human caller)
-- ----------------------------------------------------
-- A call whose caller side is the server (dispatch, 911 callback, agent).
-- caller = 0 is the marker; voice is one-sided (the player hears the call UI,
-- the server has no client event target).
local SYSTEM_CALLER = 0

local function startSystemCall(targetSource, label, number, speech)
    local Player = QBCore.Functions.GetPlayer(targetSource)
    if not Player then return false, 'Invalid player' end
    local receiverNumber = Player.PlayerData.charinfo.phone
    if not receiverNumber then return false, 'No phone number' end

    label = tostring(label or 'City Dispatch'):sub(1, 32)
    number = tostring(number or '000'):sub(1, 15)
    speech = type(speech) == 'string' and speech:sub(1, 300) or nil

    MySQL.Async.insert('INSERT INTO phone_calls (caller, receiver, status) VALUES (?, ?, ?)', {
        number, receiverNumber, 'ringing'
    }, function(result)
        local callId = PhoneDb.InsertId(result)
        if callId == 0 then return end

        local call = {
            caller = SYSTEM_CALLER,
            receiver = targetSource,
            callerNumber = number,
            receiverNumber = receiverNumber,
            startTime = os.time(),
            status = 'ringing',
            system = true,
            speech = speech,
        }
        activeCalls[callId] = call

        SetTimeout(RING_TIMEOUT_MS, function()
            if activeCalls[callId] ~= call or call.status ~= 'ringing' then return end
            activeCalls[callId] = nil
            MySQL.Async.execute('UPDATE phone_calls SET status = ?, duration = ? WHERE id = ?', {
                'missed', 0, callId,
            })
            setVoiceChannel(targetSource, 0)
            TriggerClientEvent('phone:client:callEnded', targetSource, { callId = callId, status = 'missed' })
        end)

        TriggerClientEvent('phone:client:incomingCall', targetSource, {
            callId = callId,
            callerNumber = number,
            callerName = label,
        })
    end)
    return true
end

exports('StartSystemCall', startSystemCall)

-- Console command for local testing: phone_call <serverId> [label]
RegisterCommand('phone_call', function(_, args)
    local target = tonumber(args[1])
    if not target then
        print('[custom-phone] usage: phone_call <serverId> [label]')
        return
    end
    local label = args[2] or 'City Dispatch'
    local speech = nil
    if #args >= 3 then
        local parts = {}
        for i = 3, #args do parts[#parts + 1] = args[i] end
        speech = table.concat(parts, ' ')
    end
    local ok, err = startSystemCall(target, label, nil, speech)
    print(('[custom-phone] phone_call -> %s (%s)'):format(tostring(target), tostring(ok and 'ok' or err)))
end, true)

QBCore.Functions.CreateCallback('phone:server:answerCall', function(source, cb, callId)
    callId = tonumber(callId)
    local call = callId and activeCalls[callId]
    if not call then return cb({ success = false, message = 'Call not found' }) end
    if call.receiver ~= source then return cb({ success = false, message = 'Not your call' }) end

    call.status = 'ongoing'
    call.startTime = os.time()

    MySQL.Async.execute('UPDATE phone_calls SET status = ? WHERE id = ?', { 'ongoing', callId })
    if call.caller and call.caller > 0 then setVoiceChannel(call.caller, callId) end
    setVoiceChannel(call.receiver, callId)

    -- Notify caller that call was answered (skip the server-side caller)
    if call.caller and call.caller > 0 then
        TriggerClientEvent('phone:client:callAnswered', call.caller, { callId = callId })
    end
    if call.system and call.speech then
        TriggerClientEvent('phone:client:systemSpeech', call.receiver, {
            callId = callId,
            text = call.speech,
        })
    end

    cb({ success = true, message = 'Call connected' })
end)

QBCore.Functions.CreateCallback('phone:server:rejectCall', function(source, cb, callId)
    callId = tonumber(callId)
    local call = callId and activeCalls[callId]
    if not call then return cb({ success = false, message = 'Call not found' }) end

    local isCaller = (call.caller == source)
    local isReceiver = (call.receiver == source)
    if not isCaller and not isReceiver then return cb({ success = false, message = 'Not your call' }) end

    local status = 'missed'
    local duration = 0
    if isCaller then
        status = 'cancelled'
    end

    MySQL.Async.execute('UPDATE phone_calls SET status = ?, duration = ? WHERE id = ?', { status, duration, callId })

    local otherParty = isCaller and call.receiver or call.caller
    setVoiceChannel(call.caller, 0)
    setVoiceChannel(call.receiver, 0)
    if otherParty and otherParty > 0 then
        TriggerClientEvent('phone:client:callEnded', otherParty, { callId = callId, status = status })
    end
    TriggerClientEvent('phone:client:callEnded', source, { callId = callId, status = status })

    activeCalls[callId] = nil
    cb({ success = true })
end)

QBCore.Functions.CreateCallback('phone:server:hangupCall', function(source, cb, callId)
    callId = tonumber(callId)
    local call = callId and activeCalls[callId]
    if not call then return cb({ success = false, message = 'Call not found' }) end

    local isCaller = (call.caller == source)
    local isReceiver = (call.receiver == source)
    if not isCaller and not isReceiver then return cb({ success = false, message = 'Not your call' }) end

    local duration = os.time() - call.startTime
    local status = 'completed'
    if call.status == 'ringing' and isCaller then
        status = 'cancelled'
    elseif call.status == 'ringing' then
        status = 'missed'
    end

    MySQL.Async.execute('UPDATE phone_calls SET status = ?, duration = ? WHERE id = ?', { status, duration, callId })

    local otherParty = isCaller and call.receiver or call.caller
    setVoiceChannel(call.caller, 0)
    setVoiceChannel(call.receiver, 0)
    if otherParty and otherParty > 0 then
        TriggerClientEvent('phone:client:callEnded', otherParty, { callId = callId, status = status })
    end
    TriggerClientEvent('phone:client:callEnded', source, { callId = callId, status = status })

    activeCalls[callId] = nil
    cb({ success = true })
end)

-- ----------------------------------------------------
-- Call history (read-only; does not touch activeCalls)
-- ----------------------------------------------------
-- The NUI opens this from the Phone app's "Recent" list. The viewer's own
-- number comes from charinfo, so a client can never read another player's log.
QBCore.Functions.CreateCallback('phone:server:getCallHistory', function(source, cb)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return cb({ success = false, calls = {} }) end

    local ownNumber = Player.PlayerData.charinfo.phone
    local citizenid = Player.PlayerData.citizenid
    if not ownNumber then return cb({ success = false, calls = {} }) end

    -- Names of players currently online, keyed by their phone number.
    local onlineNames = {}
    for _, playerId in ipairs(QBCore.Functions.GetPlayers()) do
        local Online = QBCore.Functions.GetPlayer(playerId)
        if Online and Online.PlayerData.charinfo and Online.PlayerData.charinfo.phone then
            local info = Online.PlayerData.charinfo
            onlineNames[info.phone] = info.firstname .. ' ' .. info.lastname
        end
    end

    -- LEFT JOIN resolves the viewer's own contact name in the same round trip.
    -- The other party is the receiver for outgoing rows and the caller for
    -- incoming rows; `direction` uses the same caller check.
    MySQL.Async.fetchAll([[
        SELECT c.id, c.caller, c.receiver, c.duration, c.status, c.timestamp,
               ct.name AS contact_name
        FROM phone_calls c
        LEFT JOIN phone_contacts ct
               ON ct.citizenid = ? AND ct.number = IF(c.caller = ?, c.receiver, c.caller)
        WHERE c.caller = ? OR c.receiver = ?
        ORDER BY c.id DESC
        LIMIT 20
    ]], { citizenid, ownNumber, ownNumber, ownNumber }, function(rows)
        local calls = {}
        for _, row in ipairs(rows or {}) do
            local outgoing = row.caller == ownNumber
            local otherNumber = outgoing and row.receiver or row.caller
            calls[#calls + 1] = {
                id = row.id,
                direction = outgoing and 'out' or 'in',
                number = otherNumber,
                name = onlineNames[otherNumber] or row.contact_name or '',
                status = row.status,
                duration = tonumber(row.duration) or 0,
                timestamp = row.timestamp,
            }
        end
        cb({ success = true, calls = calls })
    end)
end)

-- ----------------------------------------------------
-- Player cleanup (cache + orphaned calls)
-- ----------------------------------------------------
AddEventHandler('playerDropped', function()
    local src = source

    local citizenid = playerCitizen[src]
    if citizenid then
        phoneDataCache[citizenid] = nil
        playerCitizen[src] = nil
    end

    for callId, call in pairs(activeCalls) do
        if call.caller == src or call.receiver == src then
            local duration = call.startTime and math.max(0, os.time() - call.startTime) or 0
            local status = call.status == 'ringing' and 'missed' or 'completed'

            MySQL.Async.execute('UPDATE phone_calls SET status = ?, duration = ? WHERE id = ?', {
                status, duration, callId
            })

            setVoiceChannel(call.caller, 0)
            setVoiceChannel(call.receiver, 0)
            local otherParty = call.caller == src and call.receiver or call.caller
            if otherParty and otherParty ~= src then
                TriggerClientEvent('phone:client:callEnded', otherParty, { callId = callId, status = status })
            end

            activeCalls[callId] = nil
        end
    end
end)

-- Dev-only focus telemetry: the client watchdog reports whether NUI focus
-- stuck after opening the phone. No player data is involved.
--
-- FIT-03: both diagnostic channels below are client-controlled console output,
-- so they are whitelisted, rate limited per source and stripped of control
-- characters (a newline in `phase`/`message` would forge server log lines).
local FOCUS_PHASES = {
    ['close-start'] = true,
    ['close'] = true,
    ['open-start'] = true,
    ['open-nui-sent'] = true,
    ['anim-timeout'] = true,
    ['reassert'] = true,
    ['loop-exit'] = true,
    ['phonefix'] = true,
    ['probe-start'] = true,
    ['probe'] = true,
    ['probe-end'] = true,
    ['appQuery-hit'] = true,
    ['appAction-hit'] = true,
    ['open-ack'] = true,
    ['open-ack-timeout'] = true,
}
local FOCUS_COOLDOWN = 5         -- seconds between logged focus events per source
local CLIENT_ERROR_COOLDOWN = 10 -- seconds between logged NUI errors per source
local diagAt = {}
local diagDropped = {}

---@return boolean dropped
local function diagRateLimited(channel, src, cooldown)
    local now = os.time()
    for key, last in pairs(diagAt) do
        if now - last > 120 then
            diagAt[key] = nil
            diagDropped[key] = nil
        end
    end
    local key = ('%s:%s'):format(channel, tostring(src))
    local last = diagAt[key]
    if last and now - last < cooldown then
        diagDropped[key] = (diagDropped[key] or 0) + 1
        return true
    end
    if last and diagDropped[key] then
        print(('[custom-phone][%s] src=%s dropped %d event(s) in the last window'):format(
            channel, tostring(src), diagDropped[key]))
        diagDropped[key] = nil
    end
    diagAt[key] = now
    return false
end

--- Coerce one client-provided diagnostic field into a log-safe string.
local function diagField(value, limit)
    if type(value) == 'boolean' then return tostring(value) end
    if type(value) == 'number' then
        if value ~= value then return 'nan' end
        return tostring(math.floor(value))
    end
    if type(value) ~= 'string' then return '?' end
    value = value:gsub('%c', ' ')
    if #value > limit then value = value:sub(1, limit) end
    return value
end

RegisterNetEvent('phone:server:focusState', function(state)
    local src = source
    if type(state) ~= 'table' then return end
    local phase = state.phase
    if type(phase) ~= 'string' or not FOCUS_PHASES[phase] then return end
    -- One cooldown per PHASE, not per source: a single open emits
    -- open-nui-sent -> open-start -> open-ack in a few frames, and a per-source
    -- window silently swallowed every event after the first — exactly the
    -- evidence needed to tell "NUI never answered" from "focus never applied".
    if diagRateLimited('focus:' .. phase, src, FOCUS_COOLDOWN) then return end
    local attempt = math.floor(tonumber(state.attempt) or 0)
    if attempt ~= attempt then attempt = 0 end
    if attempt < 0 then attempt = 0 end
    if attempt > 100 then attempt = 100 end
    -- Only the four known fields are read; everything else is dropped.
    print(('[custom-phone][focus] src=%s phase=%s attempt=%d focused=%s keepInput=%s'):format(
        tostring(src),
        phase,
        attempt,
        tostring(state.focused == true),
        tostring(state.keepInput == true)))
end)


RegisterNetEvent('phone:server:clientError', function(data)
    local src = source
    if type(data) ~= 'table' then return end
    if diagRateLimited('nui-error', src, CLIENT_ERROR_COOLDOWN) then return end
    -- Whitelisted fields only, each truncated: a client can neither flood the log
    -- nor forge arbitrary content into it. `event`/`status`/`source` are what
    -- make a NUI transport failure (404 callback, abort, bad JSON) traceable
    -- from the server side without DevTools on the game machine.
    local status = tonumber(data.status)
    print(('[custom-phone][nui-error] src=%s source=%s event=%s status=%s | %s | %s'):format(
        tostring(src),
        diagField(data.source, 32),
        diagField(data.event, 48),
        status and tostring(math.floor(status)) or '-',
        diagField(data.message, 300),
        diagField(data.stack, 500)))
end)


-- ----------------------------------------------------
-- Job app registry request events (request_id protocol)
-- ----------------------------------------------------
-- The NUI bridges in client/main.lua no longer use QBCore callbacks: qb-core
-- keeps one pending slot per callback name, so concurrent app queries (MDT
-- refresh runs units + incidents in parallel) clobber each other. The request
-- id is generated by the client and echoed only to that same source; a client
-- can never resolve another player's request because the response is unicast
-- to the calling source. The legacy callbacks below stay for other callers.
-- [phone-app-protocol] begin (extracted by test_phone_request_protocol.py)
local function validAppRequestId(requestId)
    return type(requestId) == 'string' and #requestId >= 3 and #requestId <= 64
end

local function replyAppRequest(eventName, src, requestId, response)
    TriggerClientEvent(eventName, src, requestId, response)
end

-- 诊断挂钩是可选依赖：diag 模块不在时（单元测试沙箱）退化为 no-op。
-- RecordRecv/RecordDone 写入服务端内存环，成为 SR/SD 两槽的唯一事实来源。
local function diagRecv(src, requestId, kind)
    local diag = PhoneDiag
    if type(diag) == 'table' then diag.RecordRecv(src, requestId, kind) end
end

local function diagDone(src, requestId, code)
    local diag = PhoneDiag
    if type(diag) == 'table' then diag.RecordDone(src, requestId, code) end
end

--- Per-player token-bucket key. playerCitizen is the getPhoneData cache; the
--- QBCore lookup is only a fallback for a request that races the first open.
-- App request budgets. Queries are polled (an MDT refreshes its lists every few
-- seconds), so the query bucket is deliberately much wider than the action one:
-- actions mutate state and stay on the limiter defaults (30/min, burst 10).
local APP_QUERY_RATE, APP_QUERY_BURST = 120, 40
local APP_ACTION_RATE, APP_ACTION_BURST = 30, 10

local function appRateKey(src, kind)
    local citizenid = playerCitizen[src]
    if not citizenid and QBCore and QBCore.Functions then
        local Player = QBCore.Functions.GetPlayer(src)
        if Player and Player.PlayerData then citizenid = Player.PlayerData.citizenid end
    end
    return ('app:%s:%s'):format(tostring(citizenid or src), kind)
end

-- NUI 自证握手：页面加载时上报 build id / location.host / GetParentResourceName()。
-- 有这条 = 页面跑的是新 bundle 且 NUI→Lua 路由通；完全没有 = 旧包或路由不通。
local NUI_READY_COOLDOWN_MS = 5000
local nuiReadyAt = {}

RegisterNetEvent('phone:server:nuiReady', function(info)
    local src = source
    local stamp = GetGameTimer()
    if nuiReadyAt[src] and stamp - nuiReadyAt[src] < NUI_READY_COOLDOWN_MS then return end
    nuiReadyAt[src] = stamp
    if type(info) ~= 'table' then return end
    local function field(value, maxLength)
        if type(value) ~= 'string' then return '-' end
        return value:gsub('[^%w%-_%.:/%?=&]', ''):sub(1, maxLength)
    end
    print(('[custom-phone][nui-ready] src=%s build=%s host=%s parent=%s href=%s'):format(
        tostring(src), field(info.build, 16), field(info.host, 48),
        field(info.parent, 48), field(info.href, 96)))
end)

-- 四段探针：页面用一次真实 appQuery 走完整条链路后回报终态码与耗时。
local PROBE_COOLDOWN_MS = 3000
local probeAt = {}

RegisterNetEvent('phone:server:nuiProbe', function(info)
    local src = source
    local stamp = GetGameTimer()
    if probeAt[src] and stamp - probeAt[src] < PROBE_COOLDOWN_MS then return end
    probeAt[src] = stamp
    if type(info) ~= 'table' then return end
    local code = type(info.code) == 'string' and info.code:gsub('[^%w%-_%.]', ''):sub(1, 32) or '-'
    local build = type(info.build) == 'string' and info.build:gsub('[^%w%-_.]', ''):sub(1, 16) or '-'
    local dur = math.floor(tonumber(info.dur) or 0)
    print(('[custom-phone][probe] src=%s build=%s code=%s dur=%dms'):format(
        tostring(src), build, code, dur))
end)

RegisterNetEvent('phone:server:appQueryRequest', function(requestId, data)
    local src = source
    diagRecv(src, requestId, 'query')
    if not validAppRequestId(requestId) then
        diagDone(src, requestId, 'bad_id')
        return
    end
    if type(data) ~= 'table' then
        diagDone(src, requestId, 'bad_request')
        replyAppRequest('phone:client:appQueryResponse', src, requestId,
            { success = false, error = 'bad_request' })
        return
    end
    if not PhoneRateLimit.Allow(appRateKey(src, 'query'), APP_QUERY_RATE, APP_QUERY_BURST) then
        diagDone(src, requestId, 'rate_limited')
        replyAppRequest('phone:client:appQueryResponse', src, requestId,
            { success = false, error = 'rate_limited' })
        return
    end
    local ok, result = PhoneApps.Query(src, tostring(data.app_id or ''), tostring(data.query or ''), data.params)
    diagDone(src, requestId, ok and 'ok' or 'app_error')
    if ok then
        replyAppRequest('phone:client:appQueryResponse', src, requestId, { success = true, data = result })
    else
        replyAppRequest('phone:client:appQueryResponse', src, requestId, { success = false, error = tostring(result) })
    end
end)

RegisterNetEvent('phone:server:appActionRequest', function(requestId, data)
    local src = source
    diagRecv(src, requestId, 'action')
    if not validAppRequestId(requestId) then
        diagDone(src, requestId, 'bad_id')
        return
    end
    if type(data) ~= 'table' then
        diagDone(src, requestId, 'bad_request')
        replyAppRequest('phone:client:appActionResponse', src, requestId,
            { success = false, error = 'bad_request' })
        return
    end
    if not PhoneRateLimit.Allow(appRateKey(src, 'action'), APP_ACTION_RATE, APP_ACTION_BURST) then
        diagDone(src, requestId, 'rate_limited')
        replyAppRequest('phone:client:appActionResponse', src, requestId,
            { success = false, error = 'rate_limited' })
        return
    end
    local ok, result, detail = PhoneApps.Action(src, tostring(data.app_id or ''), tostring(data.action or ''), data.params)
    diagDone(src, requestId, ok and 'ok' or 'app_error')
    if ok then
        replyAppRequest('phone:client:appActionResponse', src, requestId, { success = true, data = result })
    else
        -- detail 是给玩家看的原因（例如「任务已结束」）：只回 error code 会让 UI 一片空白。
        replyAppRequest('phone:client:appActionResponse', src, requestId,
            { success = false, error = tostring(result), detail = detail })
    end
end)
-- [phone-app-protocol] end


-- ----------------------------------------------------
-- Job app registry callbacks (registered here because main owns QBCore)
-- ----------------------------------------------------
QBCore.Functions.CreateCallback('phone:server:getPhoneApps', function(source, cb)
    cb({ success = true, apps = PhoneApps.ForPlayer(source) })
end)

QBCore.Functions.CreateCallback('phone:server:appQuery', function(source, cb, appId, queryName, params)
    if not PhoneRateLimit.Allow(appRateKey(source, 'query'), APP_QUERY_RATE, APP_QUERY_BURST) then
        return cb({ success = false, error = 'rate_limited' })
    end
    local ok, result = PhoneApps.Query(source, tostring(appId or ''), tostring(queryName or ''), params)
    if ok then cb({ success = true, data = result })
    else cb({ success = false, error = tostring(result) }) end
end)

QBCore.Functions.CreateCallback('phone:server:appAction', function(source, cb, appId, actionName, params)
    if not PhoneRateLimit.Allow(appRateKey(source, 'action'), APP_ACTION_RATE, APP_ACTION_BURST) then
        return cb({ success = false, error = 'rate_limited' })
    end
    local ok, result, detail = PhoneApps.Action(source, tostring(appId or ''), tostring(actionName or ''), params)
    if ok then cb({ success = true, data = result })
    else cb({ success = false, error = tostring(result), detail = detail }) end
end)


-- Citizen-side citation list. custom-police owns the query (ownership is
-- enforced there); the phone only forwards the caller's own rows.
QBCore.Functions.CreateCallback('phone:server:getMyCitations', function(source, cb)
    local ok, res = pcall(function() return exports['custom-police']:GetMyCitations(source) end)
    if not ok or type(res) ~= 'table' then
        cb({ success = false, error = 'unavailable' })
        return
    end
    local rows = type(res.rows) == 'table' and res.rows or {}
    cb({ success = true, rows = rows, count = tonumber(res.count) or #rows })
end)

QBCore.Functions.CreateCallback('phone:server:payCitation', function(source, cb, citationId)
    local ok, res, reason = pcall(function() return exports['custom-police']:PayCitation(source, citationId) end)
    if not ok then
        cb({ success = false, error = 'unavailable' })
        return
    end
    if type(res) ~= 'table' then
        -- PayCitation returns `false, reason` when the payment is rejected.
        local err = type(reason) == 'string' and reason or 'rejected'
        cb({ success = false, error = err })
        return
    end
    cb({ success = true, id = res.id, amount = res.amount })
end)
