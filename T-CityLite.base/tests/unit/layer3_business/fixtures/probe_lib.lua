-- fixtures/probe_lib.lua — 热狗探针共享骨架（只给测试用，不进资源）
--
-- 三个探针（departure / vendor-keys / readout）原本各复制一份
-- 「读源码 → 抽标记块 → 打结果」的骨架，SonarCloud 把新代码的重复率判红。
-- 公共部分收在这里，探针只保留各自的断言；**不复制被测实现**。
--
-- 用法（探针与 lib 必须同目录）：
--   local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
--   local lib = dofile(here .. '/probe_lib.lua')
--   local text = lib.load_source(arg[1])
--   local fns = lib.load_block(text, 'quest-hotdog-readout', { 'FormatRentRemaining' })
--
-- 输出：一行 JSON
--   {"ok":true,"total":3,"passed":3,"failed":0,
--    "results":[{"name":"...","ok":true,"detail":"..."}]}
-- 全过退出码 0，否则 1。

local M = {}

-- ---------------------------------------------------------------------------
-- 源码与标记块
-- ---------------------------------------------------------------------------

--- 读源码文件。
---@param path string
---@return string
function M.load_source(path)
    assert(path and path ~= '', '缺少源码路径')
    local file = assert(io.open(path, 'r'))
    local text = file:read('a')
    file:close()
    return text
end

local function pattern_escape(text)
    return (tostring(text):gsub('([%(%)%.%%%+%-%*%?%[%]%^%$])', '%%%1'))
end

--- 按 `-- [<marker>] begin` / `-- [<marker>] end` 抽块。
---@param source string
---@param marker string
---@return string
function M.extract_block(source, marker)
    assert(type(source) == 'string', 'source 必须是字符串')
    local escaped = pattern_escape(marker)
    local pattern = '%-%- %[' .. escaped .. '%] begin\n(.-)\n%-%- %[' .. escaped .. '%] end'
    local body = source:match(pattern)
    assert(body, '找不到标记块: ' .. tostring(marker))
    return body
end

--- 抽块并把块内的局部函数导出成表（块尾追加 `return { ... }`）。
---@param source string
---@param marker string
---@param names string[]
---@return table
function M.load_block(source, marker, names)
    local body = M.extract_block(source, marker)
    local exports = type(names) == 'table' and names or {}
    local fields = {}
    for index, name in ipairs(exports) do
        fields[index] = name .. ' = ' .. name
    end
    local chunk = assert(load(body .. '\nreturn { ' .. table.concat(fields, ', ') .. ' }',
        tostring(marker)))
    return chunk()
end

--- 截取 `marker` 到列 0 的 `end`（本仓库的局部函数写法）。
---@param source string
---@param marker string
---@return string|nil
function M.function_block(source, marker)
    local at = source:find(marker, 1, true)
    if not at then return nil end
    local body = source:sub(at)
    local end_at = body:find('\nend\n', 1, true)
    if not end_at then return nil end
    return body:sub(1, end_at + 4)
end

--- 纯文本包含判断（不走 Lua pattern）。
---@param source string
---@param needle string
---@return boolean
function M.contains(source, needle)
    return source:find(needle, 1, true) ~= nil
end

-- ---------------------------------------------------------------------------
-- 断言收集
-- ---------------------------------------------------------------------------

--- 追加一条断言结果。
---@param results table[]
---@param name string
---@param ok boolean|nil
---@param detail string|nil
function M.check(results, name, ok, detail)
    results[#results + 1] = {
        name = tostring(name),
        ok = ok == true,
        detail = detail == nil and '' or tostring(detail),
    }
end

-- ---------------------------------------------------------------------------
-- native / print 桩
-- ---------------------------------------------------------------------------

--- 统一桩：写入 globals 里的符号，并把 print 捕获到内存（不污染 JSON stdout）。
--- 返回的 captured.output 是捕获到的日志行；captured.restore() 还原所有全局。
---@param globals table|nil
---@return table { output: string[], restore: function }
function M.stub(globals)
    local captured = { output = {} }
    local saved = {}

    local function remember(name)
        if saved[name] == nil then
            local value = rawget(_G, name)
            saved[name] = { present = value ~= nil, value = value }
        end
    end

    remember('print')
    _G.print = function(...)
        local parts = {}
        for index = 1, select('#', ...) do
            parts[index] = tostring((select(index, ...)))
        end
        captured.output[#captured.output + 1] = table.concat(parts, '\t')
    end

    if type(globals) == 'table' then
        for name, value in pairs(globals) do
            remember(name)
            _G[name] = value
        end
    end

    function captured.restore()
        for name, record in pairs(saved) do
            if record.present then _G[name] = record.value else _G[name] = nil end
        end
    end
    return captured
end

-- ---------------------------------------------------------------------------
-- FiveM 数据桩（出租车两代探针共用；只造数据，不复制被测实现）
-- ---------------------------------------------------------------------------

--- 最小 vector3：只实现测试需要到的 __sub / __len。
function M.vector3(x, y, z)
    local meta = M._vector3_meta
    if not meta then
        meta = {}
        meta.__sub = function(a, b)
            return setmetatable({
                x = (a.x or 0) - (b.x or 0),
                y = (a.y or 0) - (b.y or 0),
                z = (a.z or 0) - (b.z or 0),
            }, meta)
        end
        meta.__len = function(a)
            return math.sqrt((a.x or 0) ^ 2 + (a.y or 0) ^ 2 + (a.z or 0) ^ 2)
        end
        M._vector3_meta = meta
    end
    return setmetatable({ x = x or 0.0, y = y or 0.0, z = z or 0.0 }, meta)
end

--- 测试用玩家：PlayerData + money（bank/cash）+ Functions.*。
--- 真 qb-core 的余额在 PlayerData.money（EconomyService 也读这里）；这里两份指向同一张表，
--- 让「生产代码按 PlayerData.money 读」与「探针按 player.money 断言」都能成立。
function M.make_player(source, citizenid, job, bank, cash)
    local player = {
        PlayerData = { source = source, citizenid = citizenid, job = job },
        money = { bank = bank or 0, cash = cash or 0 },
        ledger = {}, rep = {},
    }
    player.PlayerData.money = player.money
    player.Functions = {
        RemoveMoney = function(account, amount)
            if (player.money[account] or 0) < amount then return false end
            player.money[account] = player.money[account] - amount
            player.ledger[#player.ledger + 1] = { op = 'remove', account = account, amount = amount }
            return true
        end,
        AddMoney = function(account, amount)
            player.money[account] = (player.money[account] or 0) + amount
            player.ledger[#player.ledger + 1] = { op = 'add', account = account, amount = amount }
            return true
        end,
        AddRep = function(rep, amount)
            player.rep[rep] = (player.rep[rep] or 0) + amount
            return true
        end,
    }
    return player
end

--- qb-core 导出桩：GetPlayer / GetPlayerByCitizenId / 市政入账。
--- 兼容两种 exports 桩：旧 exports_stub 会把资源表当 self 传进来，新的
--- exports_registry_stub 按 FiveM 语义不传 self —— 这里统一丢掉第一个 self。
---@param state table { players = {}, city = {} }
function M.qb_core_stub(state)
    local core = { _is_core_stub = true }

    local function args_without_self(...)
        local args = { ... }
        if type(args[1]) == 'table' and args[1]._is_core_stub then table.remove(args, 1) end
        return args
    end

    core.GetPlayer = function(...)
        local args = args_without_self(...)
        return state.players[tonumber(args[1]) or -1]
    end
    core.GetPlayerByCitizenId = function(...)
        local args = args_without_self(...)
        local citizenid = args[1]
        for _, player in pairs(state.players) do
            if player.PlayerData.citizenid == citizenid then return player end
        end
        return nil
    end
    core.CityTreasuryDeposit = function(...)
        local args = args_without_self(...)
        local amount, reason, ref, cb = args[1], args[2], args[3], args[4]
        state.city[#state.city + 1] = { amount = amount, reason = reason, ref = ref }
        if cb then cb(true) end
        return true
    end
    return core
end

--- 可调用 exports 桩：同时支持 exports('Name', fn) 与 exports['resource']:Method()。
---@param resources table|nil 资源名 → 导出表；未登记的资源统一返回 nil 函数。
function M.exports_stub(resources)
    local exports_table
    exports_table = setmetatable({}, {
        __call = function(_, name, fn) rawset(exports_table, name, fn) end,
        __index = function(_, name)
            if type(resources) == 'table' and resources[name] ~= nil then
                return resources[name]
            end
            return setmetatable({}, { __index = function() return function() return nil end end })
        end,
    })
    return exports_table
end

--- 带注册表的 exports 桩：本资源 exports('Name', fn) 写进 resources[ownResource]，
--- 其它资源从 resources 里查。用于「被测资源自己导出、别的资源再调用」的探针。
--- `exports['res']:Method(...)` 的 colon **不把资源表当 self 传**（与 FiveM 一致），
--- 所以这里返回的是绑定了方法表的代理，而不是裸表。
---@param resources table 资源名 → 导出表（必须包含 ownResource）
---@param ownResource string 被测资源名
---@return table
function M.exports_registry_stub(resources, ownResource)
    local exports_table
    exports_table = setmetatable({}, {
        __call = function(_, name, fn)
            if type(resources[ownResource]) ~= 'table' then resources[ownResource] = {} end
            resources[ownResource][name] = fn
        end,
        __index = function(_, name)
            local resource = type(resources) == 'table' and resources[name] or nil
            if type(resource) ~= 'table' then
                return setmetatable({}, { __index = function() return function() return nil end end })
            end
            return setmetatable({}, {
                __index = function(_, method)
                    local fn = resource[method]
                    if type(fn) ~= 'function' then return function() return nil end end
                    -- colon 调用会把代理表当第一个参数传进来；FiveM 的 exports 不会，
                    -- 所以这里把 self 丢掉。
                    return function(_, ...) return fn(...) end
                end,
            })
        end,
    })
    return exports_table
end

-- ---------------------------------------------------------------------------
-- 出租车两代探针共用骨架：状态 / native 桩 / 事件与定时器 / 输出
--
-- taxi_trip_probe（#480 玩家乘客）与 taxi_shift_probe（#522 班次报到）原本各抄一份
-- state 表 + native 桩 + 输出循环，SonarCloud 判了新代码重复。这里只上收骨架，
-- 两个探针各自的断言表仍然留在各自文件里。
-- ---------------------------------------------------------------------------

--- 出租车探针共用状态表（只造数据，不复制被测实现）。
---@return table
function M.taxi_state()
    return {
        players = {}, peds = {}, coords = {}, speeds = {}, vehicles = {},
        exists = {}, timers = {}, clientEvents = {}, handlers = {},
        activeQuests = {}, city = {}, settled = {},
        netToEntity = {}, entityToNet = {}, plates = {},
        -- #522 班次探针专用字段（玩家乘客探针不用，留默认值即可）
        created = 0, createdModels = {}, registerCalls = {}, recycleCalls = {},
        keys = {}, lastEntity = nil, brokenSpawns = false,
    }
end

--- netId ↔ entity 映射（测试内稳定；netId 由 entity 派生）。
---@param state table
---@param entity number
---@return number
function M.taxi_netid(state, entity)
    local netId = state.entityToNet[entity]
    if netId then return netId end
    netId = 700 + entity
    state.entityToNet[entity] = netId
    state.netToEntity[netId] = entity
    return netId
end

--- 出租车探针共用 native 桩；各探针用 extra 覆盖/追加自己的业务桩。
--- DoesEntityExist 语义：默认存在，DeleteEntity 置 false。
---@param state table
---@param extra table|nil
---@return table
function M.taxi_stubs(state, extra)
    local stubs = {
        GetPlayers = function()
            local list = {}
            for source in pairs(state.players) do list[#list + 1] = tostring(source) end
            table.sort(list)
            return list
        end,
        GetPlayerPed = function(source) return state.peds[source] or 0 end,
        GetPlayerName = function(source) return 'P' .. tostring(source) end,
        GetVehiclePedIsIn = function(ped) return state.vehicles[ped] or 0 end,
        GetEntityCoords = function(entity) return state.coords[entity] or M.vector3(0, 0, 0) end,
        GetEntitySpeed = function(entity) return state.speeds[entity] or 0 end,
        DoesEntityExist = function(entity) return state.exists[entity] ~= false end,
        DeleteEntity = function(entity) state.exists[entity] = false end,
        TriggerClientEvent = function(name, source, payload, ...)
            state.clientEvents[#state.clientEvents + 1] = {
                name = name, source = source, payload = payload, extra = { ... },
            }
        end,
        SetTimeout = function(ms, fn) state.timers[#state.timers + 1] = { ms = ms, fn = fn } end,
        RegisterNetEvent = function() end,
        AddEventHandler = function(name, fn)
            state.handlers[name] = state.handlers[name] or {}
            table.insert(state.handlers[name], fn)
        end,
        GetGameTimer = function() return 1000 end,
        CreateVehicle = function() return 0 end,
        GetAllVehicles = function() return {} end,
        GetClosestVehicle = function() return 0 end,
        IsPointClearOfEntity = function() return true end,
        SetVehicleNumberPlateText = function(entity, plate) state.plates[entity] = plate end,
        NetworkGetNetworkIdFromEntity = function(entity) return M.taxi_netid(state, entity) end,
        NetworkGetEntityFromNetworkId = function(netId) return state.netToEntity[netId] or 0 end,
        -- #526：服务端复验客户端回报的 netId（实体类型 / 模型 / 坐标）。
        GetEntityType = function() return 2 end,
        GetEntityModel = function() return 1938957379 end,
        GetHashKey = function(name) return name == 'taxi' and 1938957379 or 0 end,
        joaat = function(name) return name == 'taxi' and 1938957379 or 0 end,
        QuestMoney = function(value) return ('%.2f'):format(tonumber(value) or 0) end,
        QuestDB = {
            GetActiveQuestsSync = function(citizenid) return state.activeQuests[citizenid] or {} end,
        },
        QuestSettle = {
            Issue = function(citizenid, questId, key, receipt)
                state.settled[#state.settled + 1] = {
                    citizenid = citizenid, questId = questId, key = key, receipt = receipt,
                }
                receipt.replayed = false
                return receipt
            end,
        },
        vector3 = M.vector3,
    }
    for key, value in pairs(extra or {}) do stubs[key] = value end
    return stubs
end

--- 出租车探针 exports 桩（qb-core + 各探针追加资源）。
---@param state table
---@param extra table|nil
---@return table
function M.taxi_exports(state, extra)
    local resources = { ['qb-core'] = M.qb_core_stub(state) }
    for key, value in pairs(extra or {}) do resources[key] = value end
    return M.exports_stub(resources)
end

--- 玩家 + ped + 车行坐标（两条出租车探针共用的最小布景）。
---@param state table
---@param source number
---@param citizenid string
---@param jobName string|nil
---@param bank number|nil
---@return table player
---@return number ped
function M.taxi_player(state, source, citizenid, jobName, bank)
    local player = M.make_player(source, citizenid,
        { name = jobName or 'unemployed', onduty = true }, bank or 0)
    state.players[source] = player
    local ped = 10000 + source
    state.peds[source] = ped
    state.coords[ped] = M.vector3(902.8, -163.3, 74.0)
    state.vehicles[ped] = 0
    return player, ped
end

--- 班次车实体工厂：created 自增、坐标入 state、brokenSpawns 时“生成不落地”。
---@param state table
---@return fun(x:number, y:number, z:number):number
function M.taxi_vehicle_factory(state)
    return function(x, y, z)
        state.created = state.created + 1
        local entity = 900 + state.created
        state.coords[entity] = M.vector3(x, y, z)
        state.exists[entity] = state.brokenSpawns ~= true
        state.lastEntity = entity
        return entity
    end
end

--- custom-vehicles 导出桩：记录临时钥匙。
---@param state table
---@return table
function M.taxi_keys_stub(state)
    return {
        GiveTempKeys = function(_, plate, citizenid)
            state.keys[#state.keys + 1] = { plate = plate, citizenid = citizenid, keyType = 'temp' }
            return true
        end,
    }
end

--- #522 班次车的 entity-registry 桩（按生产语义在回收时删实体）。
---@param state table
---@return table
function M.taxi_shift_registry(state)
    return {
        Register = function(citizenid, questId, entityType, netId, opts)
            state.registerCalls[#state.registerCalls + 1] = {
                citizenid = citizenid, questId = questId, entityType = entityType,
                netId = netId, opts = opts,
            }
        end,
        ForceRecycleAll = function(citizenid, questId)
            state.recycleCalls[#state.recycleCalls + 1] = {
                citizenid = citizenid, questId = questId,
            }
            for _, call in ipairs(state.registerCalls) do
                if call.citizenid == citizenid and call.questId == questId then
                    local entity = state.netToEntity[call.netId]
                    if entity then state.exists[entity] = false end
                end
            end
        end,
    }
end

--- #522 的 taxi_shift 模板（车行坐标与生产 config 同值）。
--- #526 跟进：模板带固定车位表；服务端复验必须能读到它。
---@return table
function M.taxi_shift_template()
    return {
        id = 'taxi_shift',
        conditions = { max_minutes = 20 },
        steps = {
            { id = 'step_report_in', data = { coords = { x = 902.8, y = -163.3, z = 74.0 } } },
            { id = 'step_serve_trips', data = {} },
            { id = 'step_return_depot', data = {} },
        },
        -- 与 config/quests/taxi_shift.lua 的 2026-12-06 实测车位同值。
        cabSpawns = {
            { x = 916.1802, y = -170.9407, z = 74.0330, h = 99.2126 },
            { x = 899.3802, y = -180.3297, z = 73.4264, h = 238.1102 },
            { x = 908.6638, y = -183.2571, z = 73.7634, h = 56.6929 },
            { x = 911.3802, y = -163.8330, z = 73.9487, h = 195.5905 },
        },
    }
end

--- 设置/清空活跃 taxi_shift（步骤决定在班判据）。
---@param state table
---@param citizenid string
---@param step string|nil
function M.taxi_quest(state, citizenid, step)
    if not step then
        state.activeQuests[citizenid] = {}
        return
    end
    state.activeQuests[citizenid] = {
        {
            quest_id = 'taxi_shift',
            current_step = step,
            started_at = os.date('%Y-%m-%d %H:%M:%S'),
        },
    }
end

--- 触发服务端事件（AddEventHandler 收集到的 handler 全部跑一遍）。
---@param state table
---@param name string
function M.fire(state, name, ...)
    for _, handler in ipairs(state.handlers[name] or {}) do handler(...) end
end

--- 跑完当前排队的 SetTimeout 回调（有上限，防止测试自己死循环）。
---@param state table
---@param limit number|nil
---@return number count
function M.drain_timers(state, limit)
    local count = 0
    while #state.timers > 0 and count < (limit or 30) do
        local timer = table.remove(state.timers, 1)
        count = count + 1
        timer.fn()
    end
    return count
end

--- 从捕获的 print 输出里挑出某个前缀的日志。
---@param captured table lib.stub 的返回值
---@param prefix string
---@param startIndex number|nil 只取这个下标之后的行
---@return string[]
function M.logs(captured, prefix, startIndex)
    local out = {}
    for index = (startIndex or 0) + 1, #captured.output do
        local line = captured.output[index]
        if line:sub(1, #prefix) == prefix then out[#out + 1] = line end
    end
    return out
end

--- 统计 QBCore:Notify 条数（可按接收者/文案过滤）。
---@param state table
---@param source number|nil
---@param needle string|nil
---@return number
function M.notify_count(state, source, needle)
    local count = 0
    for _, event in ipairs(state.clientEvents) do
        if event.name == 'QBCore:Notify' and (source == nil or event.source == source) then
            if not needle or tostring(event.payload):find(needle, 1, true) then count = count + 1 end
        end
    end
    return count
end

--- 旧版 KEY|VALUE + SUMMARY 输出（taxi_trip_probe 的历史契约，测试仍按此解析）。
---@param results table[]
---@param pairs table[]|nil { { key, value }, ... }
function M.emit_legacy(results, pairs)
    local failures = 0
    for _, row in ipairs(results) do
        if row.ok ~= true then failures = failures + 1 end
        io.write(('%s %s  %s\n'):format(row.name, row.ok and 'OK' or 'FAIL', row.detail or ''))
    end
    io.write(('SUMMARY %d/%d\n'):format(#results - failures, #results))
    for _, pair in ipairs(pairs or {}) do
        io.write(('%s|%s\n'):format(tostring(pair[1]), tostring(pair[2])))
    end
    os.exit(failures == 0 and 0 or 1)
end

-- ---------------------------------------------------------------------------
-- 班次探针共用运行时（taxi_shift_probe / bus_shift_probe；S5a 抽取）
--
-- 两个探针原本各抄一份「exports 桩 + entity-registry + QuestRegistry + native 桩 +
-- 加载被测文件 + 定时器骨架」。事件名 / 模型 / 模板 / 断言表仍留在各自探针。
-- ---------------------------------------------------------------------------

--- 班次探针共用状态表：taxi_state + 班次发车/回收桩需要的字段。
---@return table
function M.shift_state()
    local state = M.taxi_state()
    state.clock = 0
    state.owners = {}
    state.failCalls = {}
    state.abandonCalls = {}
    return state
end

--- 交班时限是长定时器（20 / 30 分钟），不能跟 20 s 超时一起被 step 掉。
--- > threshold_ms 的定时器进 deferred，由 drain 显式触发（模拟「放着不管到时限」）。
---@param state table
---@param threshold_ms number|nil 默认 60 s
---@return table rig { schedule, step, drain, reset, deferred }
function M.shift_timer_rig(state, threshold_ms)
    local rig = { deferred = {}, threshold_ms = threshold_ms or 60 * 1000 }

    local function next_due(list)
        local index, best = nil, nil
        for i, timer in ipairs(list) do
            if not best or timer.due < best.due then index, best = i, timer end
        end
        return index, best
    end

    function rig.schedule(ms, fn)
        local timer = { ms = ms, due = (state.clock or 0) + (ms or 0), fn = fn }
        if (ms or 0) > rig.threshold_ms then
            rig.deferred[#rig.deferred + 1] = timer
        else
            state.timers[#state.timers + 1] = timer
        end
    end

    function rig.step(limit)
        local count = 0
        while #state.timers > 0 and count < (limit or 2000) do
            local index, timer = next_due(state.timers)
            table.remove(state.timers, index)
            if timer.due > state.clock then state.clock = timer.due end
            count = count + 1
            timer.fn()
        end
        return count
    end

    function rig.drain(limit)
        local count = 0
        while #rig.deferred > 0 and count < (limit or 2000) do
            local index, timer = next_due(rig.deferred)
            table.remove(rig.deferred, index)
            if timer.due > state.clock then state.clock = timer.due end
            count = count + 1
            timer.fn()
        end
        return count
    end

    function rig.reset()
        state.timers = {}
        rig.deferred = {}
    end

    return rig
end

--- 服务端可见载具（探针里就是已创建且未删除的 900+ 实体）。
---@param state table
---@param min_entity number|nil
---@return number[]
function M.shift_visible_vehicles(state, min_entity)
    local list = {}
    local floor = min_entity or 900
    for entity, exists in pairs(state.exists) do
        if exists ~= false and type(entity) == 'number' and entity >= floor then
            list[#list + 1] = entity
        end
    end
    return list
end

--- 按事件名 + phase 过滤下行请求（spawn / cleanup）。
---@param state table
---@param event_name string
---@param phase string
---@return table[]
function M.shift_requests(state, event_name, phase)
    local list = {}
    for _, event in ipairs(state.clientEvents) do
        if event.name == event_name and type(event.payload) == 'table'
            and event.payload.phase == phase then
            list[#list + 1] = event
        end
    end
    return list
end

---@param state table
---@param event_name string
---@param phase string
---@return table|nil
function M.last_shift_request(state, event_name, phase)
    local list = M.shift_requests(state, event_name, phase)
    return list[#list]
end

--- 最后一个发给 source 的 cleanup 请求。
---@param state table
---@param event_name string
---@param phase string
---@param source number
---@return table|nil
function M.cleanup_for(state, event_name, phase, source)
    local list = M.shift_requests(state, event_name, phase)
    for index = #list, 1, -1 do
        if list[index].source == source then return list[index] end
    end
    return nil
end

--- 模拟客户端成功生成：在请求里的车位（可偏移）造实体并回报 netId。
--- handler(src, request_id, net_id) 由各探针传入（bus / taxi 的 Handle* 签名不同）。
--- net_id_override ~= nil 时故意不建立服务端映射（复现「客户端拿到 netId、服务端解析不到」）。
---@param state table
---@param factory fun(x:number, y:number, z:number):number
---@param src number
---@param request table
---@param handler fun(src:number, request_id:string, net_id:number):boolean, string|nil
---@param dx number|nil
---@param dy number|nil
---@param dz number|nil
---@param plate_override string|nil
---@param net_id_override number|nil
---@return boolean handled
---@return number entity
---@return number net_id
---@return string|nil code
function M.shift_client_spawn(state, factory, src, request, handler, dx, dy, dz,
    plate_override, net_id_override)
    assert(type(request) == 'table', '缺少 spawn 请求')
    local payload = request.payload
    local spot = payload.spot
    assert(type(spot) == 'table', 'spawn 请求没带车位')
    local entity = factory(spot.x + (dx or 0), spot.y + (dy or 0), spot.z + (dz or 0))
    state.plates[entity] = plate_override or payload.plate
    state.owners[entity] = src
    local net_id = net_id_override
    if net_id == nil then net_id = M.taxi_netid(state, entity) end
    if net_id_override ~= nil and net_id_override > 0 then
        state.netToEntity[net_id] = nil
    end
    local handled, code = handler(src, payload.request_id, net_id)
    return handled, entity, net_id, code
end

--- 某个 cid 在某个 questId 上的回收次数（前面的用例也会 release，不能用全局计数）。
---@param state table
---@param citizenid string
---@param quest_id string
---@return number
function M.shift_recycle_count(state, citizenid, quest_id)
    local count = 0
    for _, call in ipairs(state.recycleCalls) do
        if call.citizenid == citizenid and call.questId == quest_id then
            count = count + 1
        end
    end
    return count
end

--- 班次玩家：ped + cash + 可选坐标（taxi 用默认车行坐标，bus 传总站坐标）。
---@param state table
---@param source number
---@param citizenid string
---@param job_name string|nil
---@param cash number|nil
---@param coords table|nil
---@return table player
---@return number ped
function M.shift_player(state, source, citizenid, job_name, cash, coords)
    local player, ped = M.taxi_player(state, source, citizenid, job_name, 0)
    player.money.cash = cash or 0
    if coords then state.coords[ped] = coords end
    return player, ped
end

--- 班次探针共用运行时：exports / entity-registry / QuestRegistry / native 桩 / 加载被测文件。
--- opts:
---   common_source / common_name   quest_shift_common.lua
---   module_source / module_name   custom-vehicles 的 spawn_at_spots.lua
---   server_source / server_name   被测班次模块
---   template(questId) -> table|nil
---   model / model_hash
---   schedule(ms, fn)              shift_timer_rig 的 schedule
---   extra_globals table|nil       加载前写进 _G（如 KeyManager）
---   extra_stubs table|nil         追加 native 桩
---@return table captured lib.stub 的返回值
function M.shift_environment(state, opts)
    local resources = {
        ['qb-core'] = M.qb_core_stub(state),
        ['custom-vehicles'] = {},
    }
    exports = M.exports_registry_stub(resources, 'custom-vehicles')
    exports('GiveTempKeys', function(plate, citizenid)
        state.keys[#state.keys + 1] = {
            plate = plate, citizenid = citizenid, keyType = 'temp', via = 'export',
        }
        return true
    end)
    QuestEntityRegistry = M.taxi_shift_registry(state)
    QuestRegistry = { GetTemplate = opts.template }
    for key, value in pairs(opts.extra_globals or {}) do _G[key] = value end

    local stubs = {
        GetGameTimer = function() return state.clock or 0 end,
        SetTimeout = opts.schedule,
        GetAllVehicles = function() return M.shift_visible_vehicles(state) end,
        GetVehicleNumberPlateText = function(entity) return state.plates[entity] or '' end,
        NetworkGetEntityOwner = function(entity) return state.owners[entity] or 0 end,
        GetHashKey = function(name) return name == opts.model and opts.model_hash or 0 end,
        joaat = function(name) return name == opts.model and opts.model_hash or 0 end,
        GetEntityModel = function() return opts.model_hash end,
        QuestManager = {
            FailQuest = function(source, questId, reason)
                state.failCalls[#state.failCalls + 1] = {
                    source = source, questId = questId, reason = reason,
                }
                return true
            end,
            AbandonQuest = function(source, questId)
                state.abandonCalls[#state.abandonCalls + 1] = {
                    source = source, questId = questId,
                }
                return true
            end,
        },
        GetCurrentResourceName = function() return 'custom-quest' end,
    }
    for key, value in pairs(opts.extra_stubs or {}) do stubs[key] = value end

    local captured = M.stub(M.taxi_stubs(state, stubs))
    assert(load(opts.common_source, opts.common_name or 'quest_shift_common.lua'))()
    assert(load(opts.module_source, opts.module_name or 'spawn_at_spots.lua'))()
    assert(load(opts.server_source, opts.server_name or 'server.lua'))()
    return captured
end

-- ---------------------------------------------------------------------------
-- JSON 输出
-- ---------------------------------------------------------------------------

local JSON_ESCAPES = {
    ['"'] = '\\"',
    ['\\'] = '\\\\',
    ['\b'] = '\\b',
    ['\f'] = '\\f',
    ['\n'] = '\\n',
    ['\r'] = '\\r',
    ['\t'] = '\\t',
}

local function json_escape(value)
    return '"' .. tostring(value):gsub('[%z\1-\31\\"]', function(char)
        return JSON_ESCAPES[char] or ('\\u%04X'):format(string.byte(char))
    end) .. '"'
end

local function json_value(value)
    local kind = type(value)
    if kind == 'nil' then return 'null' end
    if kind == 'boolean' then return value and 'true' or 'false' end
    if kind == 'number' then
        if value ~= value then return 'null' end
        return tostring(value)
    end
    if kind == 'string' then return json_escape(value) end
    if kind ~= 'table' then return 'null' end

    -- 连续整数键按数组输出；其余按对象输出（键排序，结果稳定）。
    local count, isArray = 0, true
    for key in pairs(value) do
        count = count + 1
        if type(key) ~= 'number' or key % 1 ~= 0 then isArray = false end
    end
    if isArray then
        local parts = {}
        for index = 1, count do parts[index] = json_value(value[index]) end
        return '[' .. table.concat(parts, ',') .. ']'
    end

    local keys = {}
    for key in pairs(value) do keys[#keys + 1] = tostring(key) end
    table.sort(keys)
    local parts = {}
    for _, key in ipairs(keys) do
        parts[#parts + 1] = json_escape(key) .. ':' .. json_value(value[key])
    end
    return '{' .. table.concat(parts, ',') .. '}'
end

--- 输出一行 JSON，并按结果设置退出码：有 FAIL → 1。
--- 用 io.write 而不是 print：即使探针调用过 stub()，JSON 也必须到达 stdout。
---@param results table[] { { name = string, ok = boolean, detail = string }, ... }
function M.emit(results)
    local rows = type(results) == 'table' and results or {}
    local passed = 0
    for _, row in ipairs(rows) do
        if row.ok == true then passed = passed + 1 end
    end
    local payload = {
        ok = passed == #rows,
        total = #rows,
        passed = passed,
        failed = #rows - passed,
        results = rows,
    }
    io.write(json_value(payload), '\n')
    os.exit(payload.ok and 0 or 1)
end

return M
