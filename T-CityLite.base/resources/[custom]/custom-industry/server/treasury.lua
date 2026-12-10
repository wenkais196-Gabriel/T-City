-- server/treasury.lua — 组织金库的**唯一写入口**。
--
-- ── 归属：一个经济实体只有一处余额（S5 / #436）────────────────────────
--   * 产业组织 = Config.Industry.OrgWhitelist 的 id（mining_co / cartel）
--     → 唯一余额源 `org_treasury`（本文件）；`bank_accounts` 里同名的
--       job/gang 账户必须为 0（qb-banking 启动会重建 job 行，所以是 0 而不是删除）。
--   * 服务机构（police / ambulance / mechanic / bennys / realestate …）
--     → 余额源 `bank_accounts.account_type='job'`；不建 org_treasury。
--   * 市政 → `bank_accounts.account_type='city'`（S3 的 city_treasury）。
--   * 历史重叠由迁移 v4.9_org_treasury_converge.sql 并入并清零；归属文档
--     docs/server-design/13-org-money-ownership.md。
--
-- ── 五项规则（org_treasury，只在本文件实现一份）─────────────────────
--   1. 谁能提：该组织成员且达到 BossGrade（默认 4）——见 WithdrawForPlayer 的
--      IndustryAccess.IsOrgBoss；非 Boss 一律 not_boss。
--   2. 额度：自然周 $25,000（Config.Industry.WeeklyWithdrawQuota），从
--      org_ledger 的 withdraw / withdraw-rollback 净额派生；超额整笔拒绝。
--   3. 税：提现销毁 20%（Config.Industry.WithdrawTaxRate）：金库扣全额，
--      个人银行只进净值；发放失败退回全额（税不烧）。
--   4. 负数保护：余额判断与扣减是同一条 UPDATE 的 WHERE 守卫
--      （balance + ? >= 0），affectedRows 是唯一裁决依据，不是先读后写。
--   5. 流水：org_ledger（业务幂等键 (org_id, ref)）+ economy_ledger 的 org 层
--      （S2 对账层双写，见下方 mirrorToEconomyLedger）。两套流水的分工：
--      org_ledger 带 cycle / balance_after 语义；economy_ledger 让全服
--      Σin / Σout 可对账。
--
-- 三条并发/故障不变量（写错任一条，这一片就白写）：
--
-- 1. 余额判断与扣减必须是**一条** UPDATE：
--        balance = balance + ? WHERE org_id = ? AND balance + ? >= 0
--    affectedRows == 0 就是拒绝。先 Db.Single 再比较是 TOCTOU：两个并发取款
--    都能读到同一个余额，然后把账户扣成负数。
-- 2. 先改余额，成功后才插流水；插流水失败必须把余额改回去（补偿）。
--    失败方向永远是「钱没少、流水没记」，而不是「钱少了、流水没记」。
-- 3. 流水唯一键 org_ledger.uniq_org_ref(org_id, ref) 是幂等性的**数据库事实**。
--    Lua 只负责把唯一键冲突翻译成 duplicate_ref，不自己维护「ref 用过没有」的表。
--
-- 错误码只有六个：bad_org / bad_amount / no_account / insufficient_funds /
-- duplicate_ref / db_error。调用方只按码分支，不解析英文错误文本。

Treasury = {}

local MAX_REF_LEN = 96
local MAX_REASON_LEN = 64
-- 1e15 小于 2^53：金额在 Lua number 里仍然精确，也远在 bigint 范围内。
local MAX_AMOUNT = 1000000000000000

-- ref 是唯一性键，只接受可读的安全字符；不合形状的 ref 不会被当成幂等键。
local REF_PATTERN = '^[%w:_%-%.]+$'

local seq = 0

local validOrg = IndustryOrgId.IsValid -- 统一在 server/org_id.lua（S4 合并 4 份重复实现）

local function validAmount(amount)
    return type(amount) == 'number'
        and amount == amount -- NaN
        and amount > 0
        and amount <= MAX_AMOUNT
        and amount == math.floor(amount)
end

local function normalizeReason(reason)
    if type(reason) ~= 'string' or reason == '' then return 'unspecified' end
    if #reason > MAX_REASON_LEN then return reason:sub(1, MAX_REASON_LEN) end
    return reason
end

--- 缺省或形状不合法的 ref 一律改用服务端生成的 ref。
--- 为什么不是 reject：错误码里没有 bad_ref，而把一个形状不明的字符串当唯一键
--- 更危险（超长会撞 varchar(96)，怪字符会让日志/审计难读）。S1 的 ref 全部由
--- 命令层生成，这条只是兜底。
local function normalizeRef(orgId, reason, ref)
    if type(ref) == 'string' and #ref > 0 and #ref <= MAX_REF_LEN and ref:match(REF_PATTERN) then
        return ref
    end
    seq = seq + 1
    local safeReason = reason:gsub('[^%w_%-]', '_'):sub(1, 24)
    return ('sys:%s:%s:%d:%d'):format(orgId, safeReason, os.time(), seq)
end

local function normalizeCycle(cycleNo)
    if type(cycleNo) == 'number' and cycleNo == math.floor(cycleNo) and cycleNo >= 0 then
        return cycleNo
    end
    return 0
end

local function normalizeActor(actor)
    if type(actor) == 'string' and #actor > 0 and #actor <= 64 then return actor end
    return nil
end

local function nonNegative(value)
    local number = tonumber(value)
    if not number or number ~= number or number < 0 then return 0 end -- NaN / 负数兜底
    return math.floor(number)
end

--- 自然周起点（周一 00:00，服务器本地时区）。
--- 周额度桶必须与 org_ledger.created_at 的时区一致：SQL 用 FROM_UNIXTIME(?)
--- 把 epoch 交给 MySQL 按会话时区换算，Lua 侧只算 epoch。
---@param now number|nil
---@return number epoch
function Treasury.WeekStart(now)
    local epoch = math.floor(tonumber(now) or os.time())
    local t = os.date('*t', epoch)
    -- Lua 的 wday：周日=1 … 周六=7；周一是 2 → (2+5)%7 = 0。
    local daysSinceMonday = (tonumber(t.wday) + 5) % 7
    local midnight = os.time({
        year = t.year, month = t.month, day = t.day,
        hour = 0, min = 0, sec = 0, isdst = t.isdst,
    })
    return midnight - daysSinceMonday * 86400
end

--- 本组织本周已提现金额（自然周桶，周一 00:00 起）。
--- 口径：org_ledger 里 reason='withdraw' 与其补偿 reason='withdraw-rollback'
--- 的 delta 合计（-delta 求和）。发放失败会全额退回金库，那笔必须从额度里扣掉，
--- 否则一次 qb-core 故障会白占 Boss 一周的额度。派生而不是建表：已提现额度只是
--- 流水的投影，独立计数器在崩溃/手工修数后会与流水分叉。
---@param orgId string
---@param now number|nil
---@return number|nil withdrawn, string|nil errcode
function Treasury.GetWithdrawnThisWeek(orgId, now)
    if not validOrg(orgId) then return nil, 'bad_org' end
    local since = Treasury.WeekStart(now)
    local row, err = Db.Single(
        'SELECT COALESCE(SUM(-delta), 0) AS total FROM org_ledger '
            .. "WHERE org_id = ? AND reason IN ('withdraw', 'withdraw-rollback') "
            .. 'AND delta <> 0 AND created_at >= FROM_UNIXTIME(?) LIMIT 1',
        { orgId, since })
    if err then return nil, 'db_error' end
    return nonNegative(row and row.total), nil
end

-- ── 提现（P5）：命令与手机导出的唯一实现 ──────────────────────────
-- 规则只写这一份（/orgfundwithdraw 与 exports('WithdrawIndustryFunds') 都是薄包装）：
--   * 仅 Boss（IndustryAccess.IsOrgBoss）；
--   * 自然周额度从 org_ledger 派生（Treasury.GetWithdrawnThisWeek），超额整笔拒绝；
--   * 税 = 销毁：金库扣全额，个人银行只进净值；
--   * 同一组织的在途提现按 orgId 串行化（额度在 await 之间不能有第二个请求）；
--   * AddMoney 失败退回**全额**（税不烧）；
--   * 每一笔（含被拒绝的）都写 industry_audit 的 treasury.withdraw。
--
-- 时钟是测试注入点：命令路径传 opts.now（沿用 IndustryCommands.Now 的仿真开关），
-- 导出路径用 Treasury.Now。
Treasury.Now = os.time

local withdrawBusy = {}
local withdrawSeq = 0

--- 周额度与税率只从 Config.Industry 读；缺配置时 fail closed（不猜默认值，避免
--- 「配置漏加载 → 静默无税提现」）。
---@return number|nil quota, number|nil rate, string|nil errcode
function Treasury.WithdrawalConfig()
    local quota = tonumber(Config.Industry.WeeklyWithdrawQuota)
    if not quota or quota ~= quota or quota < 0 then return nil, nil, 'config_error' end
    local rate = tonumber(Config.Industry.WithdrawTaxRate)
    if not rate or rate ~= rate or rate < 0 or rate > 1 then return nil, nil, 'config_error' end
    return quota, rate, nil
end

--- 税向下取整到整美元；净值 = 全额 - 税。
---@return number tax, number net
function Treasury.TaxFor(amount, rate)
    local tax = math.floor(amount * rate + 1e-9)
    if tax < 0 then tax = 0 end
    if tax > amount then tax = amount end
    return tax, amount - tax
end

--- 导出路径的 ref：与命令层 makeRef 同一形状，便于日志/审计按 ref 串联。
local function withdrawRef(orgId, cid, now)
    withdrawSeq = withdrawSeq + 1
    local actor = tostring(cid or 'player'):gsub('[^%w_%-%.]', '_')
    return ('wd:%s:%s:%d:%d'):format(orgId, actor, math.floor(now), withdrawSeq)
end

--- treasury.withdraw 的审计 payload：金额 / 净值 / 销毁税 / 结果 / ref。
--- 只有数字与白名单字符，不含 citizenid 以外的身份信息（actor_cid 单独成列）。
local function withdrawPayload(amount, net, taxBurned, result, ref)
    local safeResult = tostring(result or 'unknown'):gsub('[^%w_%-%.]', '_')
    local safeRef = tostring(ref or ''):gsub('[^%w:_%-%.]', '_')
    return ('{"amount":%d,"net":%d,"tax_burned":%d,"result":"%s","ref":"%s"}'):format(
        math.floor(tonumber(amount) or 0),
        math.floor(tonumber(net) or 0),
        math.floor(tonumber(taxBurned) or 0),
        safeResult, safeRef)
end

local function auditWithdraw(orgId, cid, amount, net, taxBurned, result, ref)
    IndustryAudit.Write(orgId, cid, 'treasury.withdraw',
        withdrawPayload(amount, net, taxBurned, result, ref))
end

--- 存款的 ref：与 withdrawRef 同形（前缀不同），写进 org_ledger 的唯一键。
local depositSeq = 0
local function depositRef(orgId, cid, now)
    depositSeq = depositSeq + 1
    local actor = tostring(cid or 'player'):gsub('[^%w_%-%.]', '_')
    return ('dp:%s:%s:%d:%d'):format(orgId, actor, math.floor(now), depositSeq)
end

--- 存款的唯一实现（#430）：与 /orgfunddeposit、手机 App 的 deposit 动作共用。
---
--- 顺序是「先扣个人银行 → 再入金库 → 失败原路退回」：反过来会让金库先多钱、扣款失败时再回滚，
--- 玩家在金库流水里会看到一笔不存在的入账。四步：
---   1. Boss 判定（与提现同一个 IsOrgBoss）；
---   2. EnsureAccount（自助开户：新组织第一次存款就能建户，不必先敲控制台命令）；
---   3. RemoveMoney('bank') 返回 false = 余额不足/账户冻结，直接拒，不动金库；
---   4. Treasury.Deposit 失败 → AddMoney 全额退回，别让钱卡在中间。
---@param Player table QBCore 玩家对象
---@param orgId string
---@param amount number|string 不可信输入
---@param opts table|nil { ref = string|nil, now = number|nil }
---@return boolean ok, string|nil errcode, table info
function Treasury.DepositForPlayer(Player, orgId, amount, opts)
    opts = opts or {}
    local info = { amount = 0, balance = 0, created = false }

    if type(Player) ~= 'table' or type(Player.PlayerData) ~= 'table' then
        info.result = 'not_player'
        return false, 'not_player', info
    end
    local cid = Player.PlayerData.citizenid

    local value = tonumber(amount)
    if not validAmount(value) or not validOrg(orgId) then
        info.result = validOrg(orgId) and 'bad_amount' or 'bad_org'
        return false, info.result, info
    end
    info.amount = value

    if not IndustryAccess.IsOrgBoss(Player, orgId) then
        info.result = 'not_boss'
        return false, 'not_boss', info
    end

    local opened, openErr, created = Treasury.EnsureAccount(orgId)
    if not opened then
        info.result = openErr or 'db_error'
        return false, info.result, info
    end
    info.created = created == true

    local called, debited = pcall(function()
        return Player.Functions.RemoveMoney('bank', value, 'orgfunddeposit')
    end)
    if not called or debited ~= true then
        info.result = 'insufficient_funds'
        return false, 'insufficient_funds', info
    end

    local ref = opts.ref
    if type(ref) ~= 'string' or ref == '' then
        ref = depositRef(orgId, cid, tonumber(opts.now) or Treasury.Now())
    end
    info.ref = ref

    local ok, err = Treasury.Deposit(orgId, value, 'deposit', { actor = cid, ref = ref })
    if ok then
        info.balance = Treasury.GetBalance(orgId) or 0
        info.result = 'ok'
        return true, nil, info
    end

    -- 金库没入账：把钱退回个人银行。退不回去就是「钱在中间消失」，必须打 CRITICAL。
    local refundCalled, refunded = pcall(function()
        return Player.Functions.AddMoney('bank', value, 'orgfunddeposit-rollback')
    end)
    local result = (refundCalled and refunded == true) and 'deposit_failed_refunded' or 'deposit_failed'
    info.result = result
    if result == 'deposit_failed' then
        print(('[custom-industry] CRITICAL deposit+rollback failed org=%s ref=%s err=%s'):format(
            orgId, ref, tostring(err)))
    end
    return false, result, info
end

--- 提现的唯一实现。
---
--- 返回的 info 只含展示/审计需要的事实（金额、净值、税、额度、结果、ref），
--- 调用方按 errcode 分支拼文案，不重新计算任何金额规则。
---@param Player table QBCore 玩家对象
---@param orgId string
---@param amount number|string 不可信输入
---@param opts table|nil { ref = string|nil, now = number|nil }
---@return boolean ok, string|nil errcode, table info
function Treasury.WithdrawForPlayer(Player, orgId, amount, opts)
    opts = opts or {}
    local info = { amount = 0, net = 0, tax = 0 }

    if type(Player) ~= 'table' or type(Player.PlayerData) ~= 'table' then
        info.result = 'not_player'
        return false, 'not_player', info
    end
    local cid = Player.PlayerData.citizenid

    local value = tonumber(amount)
    if not validAmount(value) then
        info.result = 'bad_amount'
        auditWithdraw(orgId, cid, value or 0, 0, 0, 'bad_amount', nil)
        return false, 'bad_amount', info
    end
    info.amount = value

    --- 被拒绝的路径统一走这里：审计与返回码成对，ref 只在钱已经动过时才有。
    local function reject(code, ref)
        info.result = code
        auditWithdraw(orgId, cid, value, 0, 0, code, ref)
        return false, code, info
    end

    if not IndustryAccess.IsOrgBoss(Player, orgId) then
        return reject('not_boss')
    end

    local quota, taxRate, configErr = Treasury.WithdrawalConfig()
    if not quota then
        return reject(configErr or 'config_error')
    end

    -- 同一组织的在途提现串行化：额度从流水派生，读与写之间不能有第二个请求。
    if withdrawBusy[orgId] then
        return reject('withdraw_busy')
    end
    withdrawBusy[orgId] = true

    local now = tonumber(opts.now) or Treasury.Now()
    local already, quotaErr = Treasury.GetWithdrawnThisWeek(orgId, now)
    if already == nil then
        withdrawBusy[orgId] = nil
        return reject(quotaErr or 'db_error')
    end
    info.withdrawnThisWeek = already
    info.weeklyQuota = quota
    info.taxRate = taxRate

    -- 超额直接拒绝，不截断：静默截断会让玩家以为提了全额。
    if already + value > quota then
        withdrawBusy[orgId] = nil
        return reject('weekly_quota_exceeded')
    end

    local tax, net = Treasury.TaxFor(value, taxRate)
    info.tax, info.net = tax, net

    local ref = opts.ref
    if type(ref) ~= 'string' or ref == '' then
        ref = withdrawRef(orgId, cid, now)
    end
    info.ref = ref

    local ok, err = Treasury.Withdraw(orgId, value, 'withdraw', { actor = cid, ref = ref })
    if not ok then
        withdrawBusy[orgId] = nil
        info.net, info.tax = 0, 0
        return reject(err or 'db_error', ref)
    end

    -- 税 = 销毁：只把净值记进个人银行；AddMoney 失败时退回**全额**（税不烧）。
    local paid = true
    if net > 0 then
        local called, credited = pcall(function()
            return Player.Functions.AddMoney('bank', net, 'orgfundwithdraw')
        end)
        paid = called and credited == true
    end
    if not paid then
        local refunded, refundErr = Treasury.Deposit(orgId, value, 'withdraw-rollback', {
            actor = cid,
            ref = ref .. ':rb',
        })
        withdrawBusy[orgId] = nil
        info.net, info.tax = 0, 0
        local result = refunded and 'payout_failed_refunded' or 'payout_failed'
        info.result = result
        auditWithdraw(orgId, cid, value, 0, 0, result, ref)
        if not refunded then
            print(('[custom-industry] CRITICAL payout+rollback failed org=%s ref=%s err=%s'):format(
                orgId, ref, tostring(refundErr)))
        end
        return false, result, info
    end

    withdrawBusy[orgId] = nil
    info.result = 'ok'
    auditWithdraw(orgId, cid, value, net, tax, 'ok', ref)
    return true, nil, info
end

--- 余额 UPDATE 之后读一次余额，只为流水的 balance_after。
--- 授权判断已经由 affectedRows 完成，这次读**不**参与放行/拒绝。
local function readBalance(orgId)
    local row, err = Db.Single(
        'SELECT balance FROM org_treasury WHERE org_id = ? LIMIT 1',
        { orgId })
    if err then return nil, 'db_error' end
    if not row then return nil, 'no_account' end
    local balance = tonumber(row.balance)
    if not balance then return nil, 'db_error' end
    return balance, nil
end

local function insertLedger(orgId, delta, balanceAfter, reason, actor, ref, cycleNo)
    local id, err
    if actor then
        id, err = Db.Insert(
            'INSERT INTO org_ledger (org_id, delta, balance_after, reason, actor_cid, ref, cycle_no) '
                .. 'VALUES (?, ?, ?, ?, ?, ?, ?)',
            { orgId, delta, balanceAfter, reason, actor, ref, cycleNo })
    else
        -- actor_cid 显式为 NULL：参数数组里留 nil 洞会被 oxmysql 截断（db.lua 头注释）。
        id, err = Db.Insert(
            'INSERT INTO org_ledger (org_id, delta, balance_after, reason, actor_cid, ref, cycle_no) '
                .. 'VALUES (?, ?, ?, ?, NULL, ?, ?)',
            { orgId, delta, balanceAfter, reason, ref, cycleNo })
    end

    if id then return true, nil end
    if err == 'no_insert_id' then
        -- 驱动只回了 affectedRows、没回 insertId。普通 INSERT（非 IGNORE）到这里
        -- 说明行已经写进去了；把「拿不到 id」当成失败会让余额被无谓回滚。
        return true, nil
    end
    local text = type(err) == 'string' and err:lower() or ''
    if text:find('duplicate', 1, true) or text:find('uniq_org_ref', 1, true) then
        return false, 'duplicate_ref'
    end

    -- 有的 oxmysql 构建把 SQL 错误当字符串回包，db.lua 会把它归一化成
    -- 'db_error' 并丢掉原文。唯一键冲突因此可能看不出是 duplicate；
    -- 用一次**失败之后**的存在性检查把它认回来。这不是先读后写：
    -- 插入已经尝试过，这里只解释它为什么失败。
    local row, lookupErr = Db.Single(
        'SELECT id FROM org_ledger WHERE org_id = ? AND ref = ? LIMIT 1',
        { orgId, ref })
    if not lookupErr and row then return false, 'duplicate_ref' end

    return false, 'db_error'
end

-- ── S2 对账层（economy_ledger）双写 ───────────────────────────────────
-- org_ledger 是业务账（幂等键 (org_id, ref)）；economy_ledger 是全服对账层。
-- 每次 org_treasury 余额变化在 org_ledger 落库成功后，再追加一条 org 层流水：
--   * 为什么直接写表：custom-industry 与 qb-core 是两个 Lua state，看不见
--     qb-core 的 `_G.Bus.Ledger`；S2 的采集层也不采集 org 层。S2 的约定就是
--     「org / city 由 S3 / S5 直接写入」，所以这里用本资源已有的 Db 适配器追加。
--   * INSERT IGNORE + 全局唯一 ref：提现补偿 / 结算重试不会双记；对 IGNORE
--     撞键，驱动只回 affectedRows，Db.Insert 归一成 no_insert_id，不是错误。
--   * 失败只记录、不回滚资金：org_ledger 已经是权威业务流水；账本故障不能
--     把取款变成失败（方向反了）。
--   * economy_ledger.ref 是**单列全局唯一**，而 org_ledger.ref 只在组织内唯一
--     （例如 quarter-distribute:<周期> 两个组织会撞），所以镜像 ref 统一加
--     `org:<orgId>:` 前缀。超长时截断 ref 而不是 orgId（orgId 是区分度来源）。
--   * 税销毁没有对手方层：提现的 org:out 记**全额**，个人银行由 OnMoneyChange
--     采集净值的 bank:in；两者差额就是销毁税，不再造一个不存在的层。
--   * 补偿（compensate）不镜像：它只撤销一次根本没写成的业务流水。
local MIRROR_SOURCE = 'custom-industry'
local MIRROR_REF_MAX = 96

local function mirrorRef(orgId, ref)
    local prefix = ('org:%s:'):format(orgId)
    local room = MIRROR_REF_MAX - #prefix
    if room < 1 then return prefix:sub(1, MIRROR_REF_MAX) end
    return prefix .. tostring(ref):sub(1, room)
end

local function mirrorToEconomyLedger(orgId, delta, balanceAfter, reason, actor, ref)
    if type(delta) ~= 'number' or delta == 0 then return end
    local amount = math.abs(delta)
    local direction = delta > 0 and 'in' or 'out'
    local mirroredRef = mirrorRef(orgId, ref)
    -- 参数表不能有 nil 洞（oxmysql 会截断）；balance_after 可空列也写成 0 兜底。
    balanceAfter = tonumber(balanceAfter) or 0

    local id, err
    if actor then
        -- economy_ledger.citizenid 是 varchar(11)；权威 actor 仍在 org_ledger.actor_cid。
        id, err = Db.Insert(
            'INSERT IGNORE INTO economy_ledger '
                .. '(layer, citizenid, org_id, amount, direction, balance_after, reason, '
                .. 'source_resource, ref) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
            { 'org', tostring(actor):sub(1, 11), orgId, amount, direction, balanceAfter,
              reason, MIRROR_SOURCE, mirroredRef })
    else
        -- 参数表里留 nil 洞会被 oxmysql 截断（db.lua 头注释），NULL 只写进 SQL 文本。
        id, err = Db.Insert(
            'INSERT IGNORE INTO economy_ledger '
                .. '(layer, citizenid, org_id, amount, direction, balance_after, reason, '
                .. 'source_resource, ref) VALUES (?, NULL, ?, ?, ?, ?, ?, ?, ?)',
            { 'org', orgId, amount, direction, balanceAfter,
              reason, MIRROR_SOURCE, mirroredRef })
    end
    if not id and err ~= 'no_insert_id' then
        -- 不能抛回资金路径：这里只留痕，org_ledger 已经是权威业务流水。
        print(('[custom-industry] economy_ledger mirror failed org=%s ref=%s amount=%d err=%s'):format(
            tostring(orgId), tostring(ref), amount, tostring(err)))
    end
end

--- 把已经加上的 delta 减回去。补偿本身失败时只记录（钱与流水的不一致必须留痕）。
local function compensate(orgId, delta)
    local affected, err = Db.Update(
        'UPDATE org_treasury SET balance = balance + ? WHERE org_id = ?',
        { -delta, orgId })
    if err or affected ~= 1 then
        print(('[custom-industry] treasury rollback failed org=%s delta=%d err=%s'):format(
            tostring(orgId), -delta, tostring(err or ('affected=' .. tostring(affected)))))
        return false
    end
    return true
end

local function apply(orgId, delta, reason, opts)
    if not validOrg(orgId) then return false, 'bad_org' end
    if not validAmount(math.abs(delta)) then return false, 'bad_amount' end

    opts = opts or {}
    reason = normalizeReason(reason)
    local ref = normalizeRef(orgId, reason, opts.ref)
    local actor = normalizeActor(opts.actor)
    local cycleNo = normalizeCycle(opts.cycleNo)

    -- ① 余额与守卫在同一条 UPDATE 里：affectedRows 是唯一的裁决依据。
    local affected, updateErr = Db.Update(
        'UPDATE org_treasury SET balance = balance + ? WHERE org_id = ? AND balance + ? >= 0',
        { delta, orgId, delta })
    if updateErr then return false, 'db_error' end
    if affected ~= 1 then
        -- 正数只可能是账户不存在；负数既可能是余额不足，也可能是账户不存在。
        -- 施工计划规定取款一律报 insufficient_funds（S1 不自动开户）。
        if delta > 0 then return false, 'no_account' end
        return false, 'insufficient_funds'
    end

    -- ② 余额已变，接下来必须让流水落地；任何一步失败都回滚余额。
    local balanceAfter, readErr = readBalance(orgId)
    if not balanceAfter then
        compensate(orgId, delta)
        return false, readErr or 'db_error'
    end

    local inserted, insertErr = insertLedger(orgId, delta, balanceAfter, reason, actor, ref, cycleNo)
    if not inserted then
        compensate(orgId, delta)
        return false, insertErr
    end

    -- 业务流水落地后才镜像；镜像失败不回滚（org_ledger 是权威流水）。
    mirrorToEconomyLedger(orgId, delta, balanceAfter, reason, actor, ref)
    return true, nil
end

--- 确保组织金库账户存在（只建行，不改余额）。
--- S1 只有控制台 /orgfundgrant 走这里；玩家侧存/取仍要求账户已存在，
--- 避免打错一个 orgId 就凭空建账户。
---
--- 第三个返回值 created 只给审计用（fund.open 只在首次建行时写）。
---@param orgId string
---@return boolean ok, string|nil errcode, boolean created
function Treasury.EnsureAccount(orgId)
    if not validOrg(orgId) then return false, 'bad_org', false end

    -- 先读一次只为区分「本次新建」；真正的判据是插入后再读一次余额。
    local existing, lookupErr = Db.Single(
        'SELECT org_id FROM org_treasury WHERE org_id = ? LIMIT 1',
        { orgId })

    -- INSERT IGNORE：已存在时 affectedRows=0；org_treasury 没有 AUTO_INCREMENT，
    -- Db.Insert 会把这两种回包都归一成 no_insert_id —— 那不是错误。成功与否
    -- 统一用「插入后能读到余额」判定。
    Db.Insert(
        'INSERT IGNORE INTO org_treasury (org_id, balance) VALUES (?, 0)',
        { orgId })

    local balance = readBalance(orgId)
    if balance == nil then return false, 'db_error', false end

    local created = lookupErr == nil and existing == nil
    return true, nil, created
end

--- 组织入账。
---@param orgId string
---@param amount number 正整数
---@param reason string 写入流水的可读原因
---@param opts table|nil { actor = citizenid|nil, ref = string|nil, cycleNo = int|nil }
---@return boolean ok, string|nil errcode
function Treasury.Deposit(orgId, amount, reason, opts)
    if not validAmount(amount) then return false, 'bad_amount' end
    return apply(orgId, amount, reason, opts)
end

--- 组织出账。余额不足时不会产生任何余额变化与流水。
---@return boolean ok, string|nil errcode
function Treasury.Withdraw(orgId, amount, reason, opts)
    if not validAmount(amount) then return false, 'bad_amount' end
    return apply(orgId, -amount, reason, opts)
end

--- S7 结算专用：余额归零 + prestige 写**绝对值**。
---
--- 为什么不是 Withdraw(balance)：结算没有「失败方向」，它必须可重试，而
--- `balance + delta >= 0` 的增量语义在余额已经归零后无法区分「已扣过」与
--- 「还没扣」。所以这里写 `balance = 0` / `prestige = 绝对值`：
--- 同一周期重试只会得到同一行状态。
---
--- 清掉的余额写一条 `settlement-clear` 流水（ref = settle:<cycle>，UNIQUE 幂等）；
--- 余额快照由结算结果表提供，崩溃重试时即使余额已经是 0 也能补写。
---@param orgId string
---@param opts table { prestigeAfter = int, cycleNo = int, clearedBalance = int, ref = string|nil }
---@return boolean ok, string|nil errcode
function Treasury.ApplySettlement(orgId, opts)
    if not validOrg(orgId) then return false, 'bad_org' end

    opts = opts or {}
    local prestige = math.floor(tonumber(opts.prestigeAfter) or 0)
    if prestige < 0 then prestige = 0 end
    if prestige > 2147483647 then prestige = 2147483647 end
    local cycleNo = normalizeCycle(opts.cycleNo)
    local cleared = math.floor(tonumber(opts.clearedBalance) or 0)
    if cleared < 0 then cleared = 0 end
    local ref = normalizeRef(orgId, 'settlement', opts.ref)

    -- 账户可能不存在（只有控制台 grant 才建户）；结算必须能收尾。
    Db.Insert(
        'INSERT IGNORE INTO org_treasury (org_id, balance, prestige, cycle_no) '
            .. 'VALUES (?, 0, ?, ?)',
        { orgId, prestige, cycleNo })

    local affected, updateErr = Db.Update(
        'UPDATE org_treasury SET balance = 0, prestige = ?, cycle_no = ? WHERE org_id = ?',
        { prestige, cycleNo, orgId })
    if updateErr then return false, 'db_error' end
    if affected ~= 1 then return false, 'no_account' end

    if cleared > 0 then
        local id, insertErr = Db.Insert(
            'INSERT IGNORE INTO org_ledger '
                .. '(org_id, delta, balance_after, reason, actor_cid, ref, cycle_no) '
                .. 'VALUES (?, ?, 0, ?, NULL, ?, ?)',
            { orgId, -cleared, 'settlement-clear', ref, cycleNo })
        if not id and insertErr ~= 'no_insert_id' then
            return false, 'db_error'
        end
        if not id then
            -- INSERT IGNORE 的两种落空：已存在（幂等）与驱动没回 id。用存在性认回来。
            local row, lookupErr = Db.Single(
                'SELECT id FROM org_ledger WHERE org_id = ? AND ref = ? LIMIT 1',
                { orgId, ref })
            if lookupErr or not row then
                print(('[custom-industry] CRITICAL settlement ledger failed org=%s ref=%s'):format(
                    orgId, ref))
                return false, 'db_error'
            end
        end

        -- 结算清零同样是对账层的一笔 org:out（余额变化必须出现在 economy_ledger）。
        mirrorToEconomyLedger(orgId, -cleared, 0, 'settlement-clear', nil, ref)
    end

    return true, nil
end

---@return number|nil balance, string|nil errcode
function Treasury.GetBalance(orgId)
    if not validOrg(orgId) then return nil, 'bad_org' end
    local row, err = Db.Single(
        'SELECT balance FROM org_treasury WHERE org_id = ? LIMIT 1',
        { orgId })
    if err then return nil, 'db_error' end
    if not row then return nil, 'no_account' end
    local balance = tonumber(row.balance)
    if not balance then return nil, 'db_error' end
    return balance, nil
end

--- 最近流水（新→旧）。显式列名 + LIMIT，禁止 SELECT *。
---@return table rows, string|nil errcode
function Treasury.GetLedger(orgId, limit)
    if not validOrg(orgId) then return nil, 'bad_org' end
    local wanted = tonumber(limit) or 20
    wanted = math.floor(wanted)
    if wanted < 1 then wanted = 1 end
    if wanted > 100 then wanted = 100 end

    local rows, err = Db.Query(
        'SELECT id, org_id, delta, balance_after, reason, actor_cid, ref, cycle_no, created_at '
            .. 'FROM org_ledger WHERE org_id = ? ORDER BY id DESC LIMIT ?',
        { orgId, wanted })
    if err then return nil, 'db_error' end
    return rows or {}, nil
end
