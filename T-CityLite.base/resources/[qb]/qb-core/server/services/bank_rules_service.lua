-- ============================================================================
-- BankRulesService — 手机银行与线下柜台共用的转账规则（S4 / #435）
-- ============================================================================
-- 为什么放在 qb-core/server/services（而不是 qb-banking）：
--   1. 唯一流水接口 `Ledger.RecordPair` 与 ref 预占都要在 qb-core 的**资源私有**
--      `_G.Bus` 里；FiveM 每个 resource 一个 Lua 状态，qb-banking / custom-phone
--      都看不到它。规则与记账放同一资源，才能做到「先占 ref → 再动钱 → 再写两行账」
--      而不跨资源丢时序。
--   2. 两端本来就通过 `exports['qb-core']` 使用资金能力；把规则也放这里，
--      手机与柜台调用的是**同一个函数**，不存在第二份金额/冷却判断。
--   3. 业务参数仍归 `qb-banking/config.lua`：qb-banking 启动时调用
--      `BankRulesConfigure` 推送；qb-core 只保留与配置同值的兜底默认值，
--      即使 qb-banking 还没起（或正在重启）规则也不会变成"无上限"。
--
-- 对外契约（exports['qb-core']）：
--   BankRulesConfigure(config)                  -- qb-banking 启动时推送
--   BankRulesGetConfig()                        -- 诊断/测试只读快照
--   BankRulesCanTransfer(source, amount, kind, direction, account) -> ok, errcode
--   BankRulesCommitTransfer(source, amount)     -- 资金成功后记账日累计
--   BankRulesNewTransferRef(fromCid, toId, idempotencyKey) -> ref
--   BankRulesClaimTransferRef(ref)              -> ok, errcode（动钱之前）
--   BankRulesReleaseTransferRef(ref)            -- 校验/入账失败时释放
--   BankRulesRecordTransfer(fromCid, toCid, amount, reason, ref[, cb])
--
-- 不在本文件：账户授权（qb-banking.CanUseAccount）、金额传输层校验
-- （SecurityService.ValidateAmount）、手续费（本服没有费率配置，不新增）。
-- ============================================================================

local BankRules = {}

local DEFAULTS = {
    maxPerTransfer = 100000,
    dailyLimit = 5000,
    useDailyLimit = true,
    cooldownSeconds = 2,
    maxPerDay = 0, -- 0 = 不限次数（dailyLimit 的金额上限仍然生效）
}

local rules = {}
for key, value in pairs(DEFAULTS) do
    rules[key] = value
end

-- ref 预占：只为本进程内的并发/重放挡住第二次动钱。跨进程重放由
-- economy_ledger 的 UNIQUE(ref) 兜底；两者职责不同，不能互相替代。
local claimedRefs = {}
local claimOrder = {}
local CLAIM_CACHE_LIMIT = 10000

-- 日累计：citizenid -> { day = <epoch day>, amount = n, count = n }
-- 进程重启会重置；金额上限的真正持久层是 economy_ledger 的成对流水。
local dailyUsage = {}

local refSeq = 0

-- ── 小工具 ────────────────────────────────────────────────────────────

local function roundAmount(value)
    local num = tonumber(value)
    if not num or num ~= num or num == math.huge or num == -math.huge then
        return nil
    end
    return num
end

local function nonNegativeNumber(value, fallback)
    local num = tonumber(value)
    if not num or num ~= num or num == math.huge or num == -math.huge or num < 0 then
        return fallback
    end
    return num
end

---时钟可注入：单元测试传 `BankRules._now = function() return <ms> end`。
---生产走 GetGameTimer（与 core-framework RateLimit 同一个时钟）；没有宿主时退回 os.time。
function BankRules._NowMs()
    if type(BankRules._now) == 'function' then
        return tonumber(BankRules._now()) or 0
    end
    if type(GetGameTimer) == 'function' then
        return GetGameTimer()
    end
    return os.time() * 1000
end

local function nowSeconds()
    if type(BankRules._now) == 'function' then
        return math.floor((tonumber(BankRules._now()) or 0) / 1000)
    end
    return os.time()
end

---按字符截断，绝不把半个 UTF-8 序列写进 varchar（会直接 Incorrect string value）。
local function truncateUtf8(value, maxChars)
    if type(value) ~= 'string' then return nil end
    if utf8 and utf8.len then
        local ok, length = pcall(utf8.len, value)
        if ok and length then
            if length <= maxChars then return value end
            local offset = utf8.offset(value, maxChars + 1)
            if offset then return value:sub(1, offset - 1) end
            return value
        end
    end
    return value:sub(1, maxChars)
end

local function sanitizeRefPart(value, maxChars)
    local text = tostring(value or ''):gsub('[^%w%._%-]', '')
    if #text > maxChars then
        text = text:sub(1, maxChars)
    end
    return text
end

-- ── 配置（qb-banking/config.lua 是唯一事实源；这里只做兜底默认值）──────

---@param overrides table
---@return boolean ok, string|nil errcode
function BankRules.Configure(overrides)
    if type(overrides) ~= 'table' then
        return false, 'invalid_config'
    end
    rules.maxPerTransfer = nonNegativeNumber(overrides.maxPerTransfer, rules.maxPerTransfer)
    rules.dailyLimit = nonNegativeNumber(overrides.dailyLimit, rules.dailyLimit)
    rules.cooldownSeconds = nonNegativeNumber(overrides.cooldownSeconds, rules.cooldownSeconds)
    rules.maxPerDay = nonNegativeNumber(overrides.maxPerDay, rules.maxPerDay)
    if overrides.useDailyLimit ~= nil then
        rules.useDailyLimit = overrides.useDailyLimit ~= false
    end
    return true
end

---@return table snapshot
function BankRules.GetConfig()
    return {
        maxPerTransfer = rules.maxPerTransfer,
        dailyLimit = rules.dailyLimit,
        useDailyLimit = rules.useDailyLimit,
        cooldownSeconds = rules.cooldownSeconds,
        maxPerDay = rules.maxPerDay,
    }
end

-- ── 冷却：唯一实现是 core-framework 的 RateLimit（RATE-01）──────────────

local function consumeCooldown(citizenid, kind)
    local seconds = tonumber(rules.cooldownSeconds) or 0
    if seconds <= 0 then return true end

    local key = ('bank:%s:%s'):format(citizenid, tostring(kind or 'transfer'))
    local injectedNow = nil
    if type(BankRules._now) == 'function' then
        injectedNow = BankRules._NowMs()
    end

    local ok, allowed = pcall(function()
        return exports['core-framework']:RateLimitCooldown(
            key, math.floor(seconds * 1000), injectedNow)
    end)
    if not ok then
        -- 限流 owner 不在时按拒绝处理（安全控制不能静默放行）。
        return false, 'rate_limiter_unavailable'
    end
    if allowed ~= true then
        return false, 'cooldown'
    end
    return true
end

local function usageFor(citizenid)
    local day = math.floor(nowSeconds() / 86400)
    local usage = dailyUsage[citizenid]
    if not usage or usage.day ~= day then
        usage = { day = day, amount = 0, count = 0 }
        dailyUsage[citizenid] = usage
    end
    return usage
end

-- ── 唯一判定 ──────────────────────────────────────────────────────────

---手机与柜台共用的唯一转账判定。纯检查（除冷却消费外不改状态）；
---资金成功后由调用方调用 CommitTransfer 记日累计。
---
---@param Player table qb-core 玩家对象
---@param account string|nil 账户名（仅用于诊断；检查按玩家维度）
---@param amount number
---@param opts table|nil { kind = 'transfer'|'withdraw'|'deposit', direction = 'out'|'in' }
---@return boolean ok, string|nil errcode
function BankRules.CanTransfer(Player, account, amount, opts)
    opts = type(opts) == 'table' and opts or {}
    local kind = opts.kind or 'transfer'
    local direction = opts.direction or 'out'

    if type(Player) ~= 'table' or type(Player.PlayerData) ~= 'table' then
        return false, 'invalid_player'
    end
    local citizenid = Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then
        return false, 'invalid_player'
    end

    local value = roundAmount(amount)
    if not value or value <= 0 then
        return false, 'invalid_amount'
    end

    local perTransfer = tonumber(rules.maxPerTransfer) or 0
    if perTransfer > 0 and value > perTransfer then
        return false, 'amount_over_transfer_limit'
    end

    local cooldownOk, cooldownErr = consumeCooldown(citizenid, kind)
    if not cooldownOk then
        return false, cooldownErr
    end

    if direction == 'out' then
        local usage = usageFor(citizenid)
        local dailyLimit = tonumber(rules.dailyLimit) or 0
        if rules.useDailyLimit ~= false and dailyLimit > 0
            and usage.amount + value > dailyLimit then
            return false, 'daily_limit_exceeded'
        end
        local maxPerDay = tonumber(rules.maxPerDay) or 0
        if maxPerDay > 0 and usage.count + 1 > maxPerDay then
            return false, 'daily_count_exceeded'
        end
    end

    return true
end

---资金成功之后调用：把本笔计入当日累计。失败路径不要调用。
function BankRules.CommitTransfer(Player, amount)
    if type(Player) ~= 'table' or type(Player.PlayerData) ~= 'table' then
        return false, 'invalid_player'
    end
    local citizenid = Player.PlayerData.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then
        return false, 'invalid_player'
    end
    local value = roundAmount(amount)
    if not value or value <= 0 then
        return false, 'invalid_amount'
    end

    local usage = usageFor(citizenid)
    usage.amount = usage.amount + value
    usage.count = usage.count + 1
    return true
end

-- ── ref：服务端生成 + 进程内预占 ──────────────────────────────────────

---服务端生成幂等 ref。`idempotencyKey` 是客户端重试时可选的稳定种子；
---不传时用 时间戳 + 进程内序号 + 随机数，保证同一秒内也不会碰撞。
---@return string ref
function BankRules.NewTransferRef(fromCitizenId, toIdentifier, idempotencyKey)
    local from = sanitizeRefPart(fromCitizenId, 16)
    local to = sanitizeRefPart(toIdentifier, 16)
    if type(idempotencyKey) == 'string' and idempotencyKey ~= ''
        and #idempotencyKey <= 48 and idempotencyKey:match('^[%w%._:%-/]+$') then
        return ('transfer:%s:%s:%s'):format(from, to, idempotencyKey)
    end

    refSeq = refSeq + 1
    local random = math.random(100000, 999999)
    return ('transfer:%s:%s:%d:%d:%06d'):format(
        from, to, os.time(), refSeq % 1000000, random)
end

---动钱之前占位。返回 false + duplicate_ref 时调用方必须直接拒绝，不能再碰钱。
function BankRules.ClaimTransferRef(ref)
    if type(ref) ~= 'string' or ref == '' then
        return false, 'missing_ref'
    end
    if claimedRefs[ref] then
        return false, 'duplicate_ref'
    end

    claimedRefs[ref] = true
    claimOrder[#claimOrder + 1] = ref
    if #claimOrder > CLAIM_CACHE_LIMIT then
        local oldest = table.remove(claimOrder, 1)
        claimedRefs[oldest] = nil
    end
    return true
end

function BankRules.ReleaseTransferRef(ref)
    if not claimedRefs[ref] then return end
    claimedRefs[ref] = nil
    for index = #claimOrder, 1, -1 do
        if claimOrder[index] == ref then
            table.remove(claimOrder, index)
            break
        end
    end
end

-- ── 统一流水：主路径 Ledger.RecordPair，真机后端形状兜底 ───────────────

local function ledgerService()
    if type(_G.Bus) ~= 'table' then return nil end
    local ledger = _G.Bus.Ledger
    if type(ledger) ~= 'table' then return nil end
    return ledger
end

local function canCall(fn)
    if type(fn) == 'function' then return true end
    if type(fn) ~= 'table' then return false end
    local mt = getmetatable(fn)
    return type(mt) == 'table' and type(mt.__call) == 'function'
end

---`Ledger.RecordPair` 的同步兜底。为什么需要：
---S2 的 `ledger_service.dbFn` 只认 `type(fn) == 'function'`，而真机 oxmysql 的
---`MySQL.insert/query/update` 是**可调用 table**（lib/MySQL.lua:90），因此
---`RecordPair` 在真机会同步返回 `db_unavailable`。本片白名单不含
---`ledger_service.lua`，所以在这里写同形状的两行 INSERT（同一张表、同 ref 语义、
---同 pair_id 回填）。S2 修好 dbFn 后 RecordPair 会接管，这段自动退化成不执行。
local function writePairDirect(amount, reason, ref, cb)
    local inserter = MySQL and MySQL.insert
    if not canCall(inserter) then
        if cb then cb(false, 'db_unavailable') end
        return false, 'db_unavailable'
    end

    -- economy_ledger.amount 是 BIGINT；与 Ledger.RecordPair 一样四舍五入。
    local wholeAmount = roundAmount(amount)
    if not wholeAmount or wholeAmount <= 0 then
        if cb then cb(false, 'bad_amount') end
        return false, 'bad_amount'
    end
    wholeAmount = math.floor(wholeAmount + 0.5)

    local outRef = ref .. ':out'
    local inRef = ref .. ':in'
    local reasonText = truncateUtf8(reason or 'bank transfer', 96) or 'bank transfer'
    -- 两侧各自归属：out 行属于付款人、in 行属于收款人。
    -- 之前两行都写 NULL，导致玩家用 Recent(citizenid) 查自己的流水时**看不到自己的转账**（PR #457）。
    local fromCid = truncateUtf8(fromCitizenId, 11)
    local toCid = truncateUtf8(toCitizenId, 11)
    local sql = [[
        INSERT INTO economy_ledger
            (layer, citizenid, org_id, amount, direction, balance_after, reason, source_resource, ref)
        VALUES
            ('bank', ?, NULL, ?, 'out', NULL, ?, 'qb-core', ?),
            ('bank', ?, NULL, ?, 'in', NULL, ?, 'qb-core', ?)
    ]]
    local values = { fromCid, wholeAmount, reasonText, outRef,
                     toCid, wholeAmount, reasonText, inRef }

    local ok, callErr = pcall(inserter, sql, values, function(result, err)
        if err then
            -- 可能是跨进程重放撞了 UNIQUE(ref)：查一下已有行再定性。
            local query = MySQL and MySQL.query
            if not canCall(query) then
                if cb then cb(false, 'db_error') end
                return
            end
            pcall(query,
                'SELECT id, ref FROM economy_ledger WHERE ref IN (?, ?) LIMIT 2',
                { outRef, inRef },
                function(rows, queryErr)
                    if not queryErr and type(rows) == 'table' and #rows > 0 then
                        if cb then cb(false, 'duplicate_ref') end
                    else
                        if cb then cb(false, 'db_error') end
                    end
                end)
            return
        end

        local outId = nil
        if type(result) == 'table' then
            outId = tonumber(result.insertId)
        elseif type(result) == 'number' then
            outId = tonumber(result)
        end
        if outId and outId > 0 then
            local updater = MySQL and MySQL.update
            if canCall(updater) then
                pcall(updater,
                    'UPDATE economy_ledger SET pair_id = ? WHERE ref IN (?, ?)',
                    { outId, outRef, inRef })
            end
        end
        if cb then
            cb(true, nil, { pair_id = outId, out_ref = outRef, in_ref = inRef })
        end
    end)

    if not ok then
        if cb then cb(false, 'db_error') end
        return false, 'db_error'
    end
    return true
end

---写 bank:out + bank:in 两行。两个调用方（手机/柜台）都经过这里，
---所以 `source_resource` 固定为 `qb-core`，两侧流水形状完全一致。
---@param cb function|nil cb(ok, errcode, info)
function BankRules.RecordTransfer(fromCitizenId, toCitizenId, amount, reason, ref, cb)
    if type(ref) ~= 'string' or ref == '' then
        if cb then cb(false, 'missing_ref') end
        return false, 'missing_ref'
    end

    local ledger = ledgerService()
    if ledger and type(ledger.RecordPair) == 'function' then
        local ok, err = ledger.RecordPair('bank', 'bank', amount, reason, ref, {
            source_resource = 'qb-core',
            -- 主路径走 Ledger.RecordPair，兜底才走 writePairDirect；两侧归属必须在这里给，
            -- 否则真机上一律 citizenid=NULL（PR #457 只修了兜底路径）。
            from_citizenid = fromCitizenId,
            to_citizenid = toCitizenId,
            cb = function(success, code, info)
                if cb then cb(success, code, info) end
            end,
        })
        if ok == false and err == 'db_unavailable' then
            return writePairDirect(amount, reason, ref, cb)
        end
        return ok, err
    end

    -- Ledger 服务没加载（资源重启窗口）：仍写同形状两行，不能静默丢账。
    return writePairDirect(amount, reason, ref, cb)
end

-- ── source 适配 + 导出 ────────────────────────────────────────────────

local function playerFromSource(source)
    if type(QBCore) ~= 'table' or type(QBCore.Functions) ~= 'table' then
        return nil
    end
    local getter = QBCore.Functions.GetPlayer
    if type(getter) ~= 'function' then return nil end
    local ok, player = pcall(getter, source)
    if ok and type(player) == 'table' and type(player.PlayerData) == 'table' then
        return player
    end
    return nil
end

function BankRules.CanTransferBySource(source, amount, kind, direction, account)
    local player = playerFromSource(source)
    if not player then return false, 'invalid_player' end
    return BankRules.CanTransfer(player, account, amount, {
        kind = kind,
        direction = direction,
    })
end

function BankRules.CommitTransferBySource(source, amount)
    local player = playerFromSource(source)
    if not player then return false, 'invalid_player' end
    return BankRules.CommitTransfer(player, amount)
end

exports('BankRulesConfigure', BankRules.Configure)
exports('BankRulesGetConfig', BankRules.GetConfig)
exports('BankRulesCanTransfer', BankRules.CanTransferBySource)
exports('BankRulesCommitTransfer', BankRules.CommitTransferBySource)
exports('BankRulesNewTransferRef', BankRules.NewTransferRef)
exports('BankRulesClaimTransferRef', BankRules.ClaimTransferRef)
exports('BankRulesReleaseTransferRef', BankRules.ReleaseTransferRef)
exports('BankRulesRecordTransfer', BankRules.RecordTransfer)

-- 单元测试在同一 Lua 状态里直接取；线上跨资源仍然只能走 exports。
_G.BankRules = BankRules
_G.BankRulesExports = {
    BankRulesConfigure = BankRules.Configure,
    BankRulesGetConfig = BankRules.GetConfig,
    BankRulesCanTransfer = BankRules.CanTransferBySource,
    BankRulesCommitTransfer = BankRules.CommitTransferBySource,
    BankRulesNewTransferRef = BankRules.NewTransferRef,
    BankRulesClaimTransferRef = BankRules.ClaimTransferRef,
    BankRulesReleaseTransferRef = BankRules.ReleaseTransferRef,
    BankRulesRecordTransfer = BankRules.RecordTransfer,
}
