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
function M.make_player(source, citizenid, job, bank, cash)
    local player = {
        PlayerData = { source = source, citizenid = citizenid, job = job },
        money = { bank = bank or 0, cash = cash or 0 },
        ledger = {}, rep = {},
    }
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
---@param state table { players = {}, city = {} }
function M.qb_core_stub(state)
    return {
        GetPlayer = function(_, source) return state.players[tonumber(source) or -1] end,
        GetPlayerByCitizenId = function(_, citizenid)
            for _, player in pairs(state.players) do
                if player.PlayerData.citizenid == citizenid then return player end
            end
            return nil
        end,
        CityTreasuryDeposit = function(_, amount, reason, ref, cb)
            state.city[#state.city + 1] = { amount = amount, reason = reason, ref = ref }
            if cb then cb(true) end
            return true
        end,
    }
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
