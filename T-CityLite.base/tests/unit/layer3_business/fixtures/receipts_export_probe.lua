-- receipts_export_probe.lua — 真跑 server/main.lua 的 GetQuestReceipts（不复制实现）。
--
-- 用法: lua5.4 receipts_export_probe.lua <custom-quest/server/main.lua>
--
-- 为什么要打桩跑整份 main.lua：
--   导出在 main.lua 里，入参归一化（source(number) → citizenid(string)）也跟着导出走。
--   只测 quest_settle.lua 看不到这条边界，只测手机 app 又看不到导出本体 —— 真机上
--   手机传 source、导出只认 string，于是永远 bad_id（#511）。
--
-- 桩约定：
--   source 7  → 在线玩家，PlayerData.citizenid = 'DXI50064'（账单归属）
--   source 9  → 玩家存在但没有 citizenid（解析失败）
--   source 11 → citizenid 为空串（解析失败）
--   source 13 → GetPlayer 抛异常（导出必须 pcall 住，回 bad_id）
--   其余数字 → GetPlayer 返回 nil
--
-- 输出（每行 9 段，供 pytest 解析）：
--   case|has_rows|count|error|recent_calls|recent_cid|recent_questid|net_text|amount_text

local SOURCE = arg[1]
if not SOURCE then error('用法: lua5.4 receipts_export_probe.lua <main.lua>') end

local captured = {}
local recent = {}

local players = {
    [7] = { PlayerData = { citizenid = 'DXI50064' } },
    [9] = { PlayerData = {} },
    [11] = { PlayerData = { citizenid = '' } },
}

-- 任意未定义的全局都返回可调用、可索引的代理：FiveM native / 第三方资源 API 的通用桩。
-- 只有下面显式放进去的基础库是真值 —— 否则 `type` / `pcall` 会变成代理表，断言全失真。
local function proxy()
    return setmetatable({}, {
        __index = function() return proxy() end,
        __call = function() return proxy() end,
    })
end

local exports_stub = setmetatable({}, {
    __call = function(_, name, fn)
        captured[name] = fn
        return fn
    end,
    __index = function(_, resource)
        if resource ~= 'qb-core' then return proxy() end
        return {
            GetCoreObject = function() return proxy() end,
            GetPlayer = function(_, src)
                if src == 13 then error('get_player_boom') end
                return players[src]
            end,
        }
    end,
})

local env = setmetatable({
    exports = exports_stub,
    QuestSettle = {
        Recent = function(citizenid, questId, limit)
            recent[#recent + 1] = { citizenid = citizenid, questId = questId, limit = limit }
            return {
                {
                    questId = 'hotdog_vendor',
                    issuedAt = 1700000000,
                    net = 10,
                    rows = { { id = 'deposit', amount = 10 } },
                },
            }
        end,
    },
    QuestMoney = function(amount) return tostring(amount) end,
    print = function() end,
}, { __index = function() return proxy() end })

for _, name in ipairs({
    'type', 'tostring', 'tonumber', 'pcall', 'ipairs', 'pairs',
    'math', 'table', 'string', 'os', 'debug', 'assert', 'error', 'setmetatable',
}) do
    env[name] = _G[name]
end

local chunk, err = loadfile(SOURCE, 't', env)
assert(chunk, tostring(err))
chunk()

local GetQuestReceipts = captured.GetQuestReceipts
assert(type(GetQuestReceipts) == 'function', 'GetQuestReceipts 没有被 main.lua 导出')

local function report(name, result)
    local rows = type(result) == 'table' and type(result.rows) == 'table' and #result.rows or 0
    local receipt = rows > 0 and result.rows[1] or nil
    local last = recent[#recent]
    print(('%s|%s|%s|%s|%d|%s|%s|%s|%s'):format(
        name,
        rows > 0 and 'true' or 'false',
        tostring(type(result) == 'table' and result.count or -1),
        tostring(type(result) == 'table' and result.error or ''),
        #recent,
        last and last.citizenid and tostring(last.citizenid) or '',
        last and last.questId and tostring(last.questId) or '',
        receipt and tostring(receipt.net_text) or '',
        receipt and receipt.rows and receipt.rows[1] and tostring(receipt.rows[1].amount_text) or ''))
end

local function run(name, ...)
    recent = {}
    local ok, result = pcall(GetQuestReceipts, ...)
    if not ok then
        print(('%s|error|error|probe_error:%s|%d||||'):format(name, tostring(result), #recent))
        return
    end
    report(name, result)
end

-- 1) 手机侧口径：source(number) → 必须解析出 citizenid 再去读账本
run('num_source', 7, nil)
-- 2) 既有口径：citizenid(string) 行为不变
run('str_cid', 'DXI50064', nil)
-- 3) 守卫不能放松：nil / 0 / 空串 / 未知 source / 解析不到 / GetPlayer 抛错 / 非 string number
run('nil_id', nil, nil)
run('zero_source', 0, nil)
run('empty_cid', '', nil)
run('unknown_source', 99, nil)
run('player_no_citizenid', 9, nil)
run('empty_player_cid', 11, nil)
run('player_throws', 13, nil)
run('non_string', {}, nil)
-- 4) number 口径下 opts 仍然透传（quest_id 过滤）
run('num_quest_filter', 7, { quest_id = 'hotdog_vendor' })
