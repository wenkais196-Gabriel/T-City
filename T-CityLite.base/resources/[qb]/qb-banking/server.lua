local QBCore = exports['qb-core']:GetCoreObject()

-- ── S4 / #435：规则参数归本资源 config.lua，启动时推给 qb-core 的唯一实现 ──
-- 手机与柜台共用 BankRules；每天的金额/笔数累计与冷却状态都只在 qb-core 里存一份，
-- 不存在"手机按手机配置、柜台按柜台配置"的第二套规则。
local function PushBankRulesConfig()
    local ok, applied = pcall(function()
        return exports['qb-core']:BankRulesConfigure({
            maxPerTransfer = Config.maxPerTransfer,
            dailyLimit = Config.dailyLimit,
            useDailyLimit = Config.useDailyLimit,
            cooldownSeconds = Config.cooldownSeconds,
            maxPerDay = Config.maxPerDay,
        })
    end)
    if not ok or applied ~= true then
        print('[qb-banking] BankRules config push failed; qb-core defaults remain')
    end
end

-- qb-core 重启后，上面这份快照里的函数引用会全部失效（P1-6，PR #196）：
-- 本资源没有声明 qb-core 依赖，不会被重启级联带走，所以在 qb-core 起来时重解析一次。
AddEventHandler('onResourceStart', function(resourceName)
    if resourceName ~= 'qb-core' then return end
    -- ⚠️ 不能在事件里同步调：真机实测此刻 export 引用可能还指向 qb-core 旧 script host，
    -- 会抛 `Execution of function reference in script host failed`。放线程里重试到拿到新表。
    CreateThread(function()
        for _ = 1, 30 do
            local ok, core = pcall(function() return exports['qb-core']:GetCoreObject() end)
            if ok and core then
                QBCore = core
                PushBankRulesConfig()
                return
            end
            Wait(500)
        end
    end)
end)
local Accounts = {}
local Statements = {}

-- ── S4：柜台侧的规则门面（唯一判定在 qb-core BankRules）────────────────
-- 旧的本地 RateLimiter 表已删除：冷却/限额只允许一份实现（RATE-01），
-- 手机与柜台现在都调 qb-core 的 BankRulesCanTransfer。
local function CheckBankRules(src, amount, kind, direction)
    local called, allowed, errcode = pcall(function()
        return exports['qb-core']:BankRulesCanTransfer(src, amount, kind, direction)
    end)
    if not called then
        return false, 'rate_limiter_unavailable'
    end
    if allowed == true then return true end
    return false, errcode or 'rule_rejected'
end

local function CommitBankRules(src, amount)
    pcall(function()
        exports['qb-core']:BankRulesCommitTransfer(src, amount)
    end)
end

local function BankRuleMessage(errcode)
    if errcode == 'cooldown' then return '操作过于频繁，请稍后再试' end
    if errcode == 'amount_over_transfer_limit' then return '单笔金额超过银行上限' end
    if errcode == 'daily_limit_exceeded' then return '今日累计额度已用完' end
    if errcode == 'daily_count_exceeded' then return '今日交易次数已达上限' end
    if errcode == 'duplicate_ref' then return '重复的转账请求' end
    if errcode == 'rate_limiter_unavailable' then return '限流服务暂不可用，请稍后再试' end
    return Lang:t('error.error')
end

-- ref 的生成/占位/释放都走 qb-core：柜台与手机生成同一种形状，重放语义也一致。
local function NewTransferRef(fromCid, toCid, idempotencyKey)
    local called, ref = pcall(function()
        return exports['qb-core']:BankRulesNewTransferRef(fromCid, toCid, idempotencyKey)
    end)
    if not called or type(ref) ~= 'string' or ref == '' then return nil end
    return ref
end

local function ClaimTransferRef(ref)
    local called, claimed, errcode = pcall(function()
        return exports['qb-core']:BankRulesClaimTransferRef(ref)
    end)
    if not called then return false, 'rate_limiter_unavailable' end
    return claimed == true, errcode
end

local function ReleaseTransferRef(ref)
    pcall(function()
        exports['qb-core']:BankRulesReleaseTransferRef(ref)
    end)
end

local function RecordTransferPair(fromCid, toCid, amount, reason, ref)
    pcall(function()
        exports['qb-core']:BankRulesRecordTransfer(fromCid, toCid, amount, reason, ref)
    end)
end

-- Functions

local function getPlayerAndCitizenId(playerId)
    local Player = QBCore.Functions.GetPlayer(playerId)
    if not Player then return nil, nil end
    return Player, Player.PlayerData.citizenid
end

local function GetNumberOfAccounts(citizenid)
    local numberOfAccounts = 0
    for _, account in pairs(Accounts) do
        if account.citizenid == citizenid then
            numberOfAccounts = numberOfAccounts + 1
        end
    end
    return numberOfAccounts
end

-- ── 账户级授权（唯一判定）──────────────────────────────────────────────
-- withdraw / deposit / internalTransfer / externalTransfer 全部走这里，UI 的
-- hasAccess 只影响展示，不能当权限。规则：
--   shared：owner（account.citizenid）或 users 名单成员；
--   job   ：job.name == account_name 且 job.isboss == true；
--   gang  ：gang.name == account_name 且 gang.isboss == true；
--   其它 / 字段缺失：fail closed（拒绝）。
local function CanUseAccount(Player, account)
    if type(Player) ~= 'table' or type(Player.PlayerData) ~= 'table' then return false end
    if type(account) ~= 'table' then return false end

    local data = Player.PlayerData
    local citizenid = data.citizenid
    if type(citizenid) ~= 'string' or citizenid == '' then return false end

    local accountType = account.account_type
    if accountType == 'shared' then
        if account.citizenid == citizenid then return true end
        local users = account.users
        if type(users) == 'string' then
            local ok, decoded = pcall(json.decode, users)
            users = ok and decoded or nil
        end
        if type(users) == 'table' then
            for _, userCitizenId in ipairs(users) do
                if userCitizenId == citizenid then return true end
            end
        end
        return false
    end

    if accountType == 'job' then
        local job = data.job
        return type(job) == 'table' and job.name == account.account_name and job.isboss == true
    end

    if accountType == 'gang' then
        local gang = data.gang
        return type(gang) == 'table' and gang.name == account.account_name and gang.isboss == true
    end

    return false
end

-- ── 金额校验（唯一实现：qb-core SecurityService.ValidateAmount）─────────
-- qb-banking 是独立资源，FiveM 跨资源 _G 不共享（见 docs/engineering/
-- 2026-11-abstraction-convergence-plan.md §2）；同进程装配（单元测试 / 单资源加载）
-- 时直接把 SecurityService 注入 _G.Security，这里优先调用唯一实现。
--
-- 跨资源线上路径暂时取不到 qb-core 的 SecurityService（qb-core 没有导出
-- ValidateAmount；新增外部导出调用要先过 tests/architecture/test_service_contracts.py
-- 的登记表，不在本片文件白名单内）。兜底只做同规则的**传输层复刻**，不 clamp：
-- 非数字 / NaN / ±inf / 负数 / 0（除非 allowZero）/ 超 5,000,000 一律拒绝。
-- follow-up（S2 统一账本时）：由 qb-core 导出 ValidateAmount，删掉这段兜底。
local Security = _G.Security or (_G.Bus and (_G.Bus.SecurityService or _G.Bus.security))
local MAX_ACCOUNT_AMOUNT = 5000000 -- 与 qb-core SecurityService.MONEY_MAX_SINGLE_TRANSACTION 对齐

local function ValidateAmountFallback(amount, allowZero)
    local cleaned = tonumber(amount)
    if not cleaned then return false, nil end
    if cleaned ~= cleaned then return false, nil end                     -- NaN
    if cleaned == math.huge or cleaned == -math.huge then return false, nil end
    if cleaned < 0 then return false, nil end
    if cleaned == 0 and not allowZero then return false, nil end
    if cleaned > MAX_ACCOUNT_AMOUNT then return false, nil end
    return true, cleaned
end

local function ValidateAmount(amount, opts)
    opts = opts or {}
    local allowZero = opts.allowZero == true

    if type(Security) == 'table' and type(Security.ValidateAmount) == 'function' then
        return Security.ValidateAmount(amount, { allowZero = allowZero })
    end

    return ValidateAmountFallback(amount, allowZero)
end

local function AuditBankAction(title, color, message)
    TriggerEvent('qb-log:server:CreateLog', 'banking', title, color, message)
end

local function AuditAccessDenied(src, Player, action, accountName)
    local citizenid = (Player and Player.PlayerData and Player.PlayerData.citizenid) or 'unknown'
    AuditBankAction('Access Denied', 'red', string.format(
        '**%s** (%s) tried **%s** on account **%s**',
        tostring(GetPlayerName(src) or ('src:' .. tostring(src))),
        tostring(citizenid), tostring(action), tostring(accountName)))
end

-- Exported Functions

local function CreatePlayerAccount(playerId, accountName, accountBalance, accountUsers)
    local Player, citizenid = getPlayerAndCitizenId(playerId)
    if not Player or not citizenid then return false end

    if Accounts[accountName] then
        return false
    end

    -- 先落库、后进内存：insert 失败时不能留下一个“内存里有、库里没有”的账户。
    local insertOk, insertSuccess = pcall(MySQL.insert.await,
        'INSERT INTO bank_accounts (citizenid, account_name, account_balance, account_type, users) VALUES (?, ?, ?, ?, ?)',
        { citizenid, accountName, accountBalance, 'shared', accountUsers })
    if not insertOk or not insertSuccess then return false end

    Accounts[accountName] = {
        citizenid = citizenid,
        account_name = accountName,
        account_balance = accountBalance,
        account_type = 'shared',
        users = accountUsers
    }
    return insertSuccess
end
exports('CreatePlayerAccount', CreatePlayerAccount)

local function CreateJobAccount(accountName, accountBalance)
    Accounts[accountName] = {
        account_name = accountName,
        account_balance = accountBalance,
        account_type = 'job'
    }
    local insertSuccess = MySQL.insert.await('INSERT INTO bank_accounts (account_name, account_balance, account_type) VALUES (?, ?, ?)', { accountName, accountBalance, 'job' })
    return insertSuccess
end
exports('CreateJobAccount', CreateJobAccount)

local function CreateGangAccount(accountName, accountBalance)
    Accounts[accountName] = {
        account_name = accountName,
        account_balance = accountBalance,
        account_type = 'gang'
    }
    local insertSuccess = MySQL.insert.await('INSERT INTO bank_accounts (account_name, account_balance, account_type) VALUES (?, ?, ?)', { accountName, accountBalance, 'gang' })
    return insertSuccess
end
exports('CreateGangAccount', CreateGangAccount)

-- 流水写入不阻塞资金回调：bank_statements 只是 UI 历史视图，权威流水在
-- economy_ledger（S2/S4）。真机 oxmysql 的 MySQL.insert 是可调用 table，
-- 这里用回调形式写；写失败只记日志，绝不能把已经成功的资金动作改成失败。
local function InsertBankStatementAsync(sql, params)
    local inserter = MySQL and MySQL.insert
    if type(inserter) ~= 'function' and type(inserter) ~= 'table' then
        print('[qb-banking] bank_statements insert unavailable')
        return false
    end
    local ok, callErr = pcall(inserter, sql, params, function(_, err)
        if err then
            print(('[qb-banking] bank_statements insert failed: %s'):format(tostring(err)))
        end
    end)
    if not ok then
        print(('[qb-banking] bank_statements insert threw: %s'):format(tostring(callErr)))
        return false
    end
    return true
end

local function CreateBankStatement(playerId, account, amount, reason, statementType, accountType)
    local Player, citizenid = getPlayerAndCitizenId(playerId)
    if not Player or not citizenid then return false end

    local newStatement = {
        citizenid = citizenid,
        account_name = (accountType == 'player') and 'checking' or account,
        amount = amount,
        reason = reason,
        date = os.time() * 1000,
        statement_type = statementType
    }
    if accountType == 'player' or accountType == 'shared' then
        if accountType == 'player' then account = 'checking' end
        if not Statements[citizenid] then Statements[citizenid] = {} end
        if not Statements[citizenid][account] then Statements[citizenid][account] = {} end
        Statements[citizenid][account][#Statements[citizenid][account] + 1] = newStatement
    else
        if not Statements[account] then Statements[account] = {} end
        Statements[account][#Statements[account] + 1] = newStatement
    end

    InsertBankStatementAsync(
        'INSERT INTO bank_statements (citizenid, account_name, amount, reason, statement_type) VALUES (?, ?, ?, ?, ?)',
        { citizenid, account, amount, reason, statementType })
    return true
end
exports('CreateBankStatement', CreateBankStatement)

-- 账户侧余额写入：先改库、后改内存。DB 失败 / 余额守卫不通过时内存保持原值，
-- 避免出现「内存已扣、库里没扣」或「余额不足仍扣成负数」。
local function AppendAccountStatement(accountName, amount, reason, statementType)
    if not Statements[accountName] then Statements[accountName] = {} end
    Statements[accountName][#Statements[accountName] + 1] = {
        amount = amount,
        reason = reason,
        date = os.time() * 1000,
        statement_type = statementType,
    }
    InsertBankStatementAsync(
        'INSERT INTO bank_statements (account_name, amount, reason, statement_type) VALUES (?, ?, ?, ?)',
        { accountName, amount, reason, statementType })
end

local function AddMoney(accountName, amount, reason)
    local amountOk, cleanedAmount = ValidateAmount(amount, { allowZero = false })
    if not amountOk then return false end
    amount = cleanedAmount
    reason = reason or 'External Deposit'

    local accountToUpdate = Accounts[accountName]
    if not accountToUpdate then return false end

    local updateOk, affected = pcall(MySQL.update.await,
        'UPDATE bank_accounts SET account_balance = account_balance + ? WHERE account_name = ?',
        { amount, accountName })
    if not updateOk or type(affected) ~= 'number' or affected < 1 then
        print(("[qb-banking] AddMoney failed: account=%s amount=%s affected=%s"):format(
            tostring(accountName), tostring(amount), tostring(affected)))
        return false
    end

    accountToUpdate.account_balance = accountToUpdate.account_balance + amount
    AppendAccountStatement(accountName, amount, reason, 'deposit')
    return true
end
exports('AddMoney', AddMoney)
exports('AddGangMoney', AddMoney)

local function RemoveMoney(accountName, amount, reason)
    local amountOk, cleanedAmount = ValidateAmount(amount, { allowZero = false })
    if not amountOk then return false end
    amount = cleanedAmount
    reason = reason or 'External Withdrawal'

    local accountToUpdate = Accounts[accountName]
    if not accountToUpdate then return false end

    -- 条件更新：余额守卫与扣款在同一条 SQL 里，affected rows = 0 表示
    -- 账户不存在或余额不足（含并发扣款），内存不能跟着改。
    local updateOk, affected = pcall(MySQL.update.await,
        'UPDATE bank_accounts SET account_balance = account_balance - ? WHERE account_name = ? AND account_balance >= ?',
        { amount, accountName, amount })
    if not updateOk or type(affected) ~= 'number' or affected < 1 then
        print(("[qb-banking] RemoveMoney failed: account=%s amount=%s affected=%s"):format(
            tostring(accountName), tostring(amount), tostring(affected)))
        return false
    end

    accountToUpdate.account_balance = accountToUpdate.account_balance - amount
    AppendAccountStatement(accountName, amount, reason, 'withdraw')
    return true
end
exports('RemoveMoney', RemoveMoney)
exports('RemoveGangMoney', RemoveMoney)

-- ── 原子划转：先扣成功 → 再入账；入账失败补偿已扣金额并写审计 ──────────
-- 端点：{ kind = 'player', player = Player, moneyType = 'bank'|'cash' }
--       { kind = 'account', account = accountName }
local function EndpointLabel(endpoint)
    if endpoint.kind == 'account' then
        return 'account:' .. tostring(endpoint.account)
    end
    local citizenid = endpoint.player and endpoint.player.PlayerData and endpoint.player.PlayerData.citizenid
    return ('player:%s:%s'):format(tostring(citizenid), tostring(endpoint.moneyType))
end

local function DebitEndpoint(endpoint, amount, reason)
    if endpoint.kind == 'account' then
        local ok, result = pcall(RemoveMoney, endpoint.account, amount, reason)
        return ok and result == true
    end
    local ok, result = pcall(endpoint.player.Functions.RemoveMoney, endpoint.moneyType, amount, reason)
    return ok and result == true
end

local function CreditEndpoint(endpoint, amount, reason)
    if endpoint.kind == 'account' then
        local ok, result = pcall(AddMoney, endpoint.account, amount, reason)
        return ok and result == true
    end
    local ok, result = pcall(endpoint.player.Functions.AddMoney, endpoint.moneyType, amount, reason)
    return ok and result == true
end

local function transferAtomic(from, to, amount, reason)
    local amountOk, cleanedAmount = ValidateAmount(amount, { allowZero = false })
    if not amountOk then return false, 'invalid_amount' end
    amount = cleanedAmount

    if not DebitEndpoint(from, amount, reason) then
        return false, 'debit_failed'
    end

    if CreditEndpoint(to, amount, reason) then
        return true
    end

    -- 入账失败：补偿来源；补偿失败也必须留痕，不能静默。
    local rollbackOk = CreditEndpoint(from, amount, 'rollback: ' .. tostring(reason))
    local message = string.format('rollback=%s %s -> %s amount=%s reason=%s actor=%s',
        tostring(rollbackOk), EndpointLabel(from), EndpointLabel(to),
        tostring(amount), tostring(reason), tostring(from.actorSrc))
    AuditBankAction('Transfer Rollback', 'red', message)
    print('[qb-banking] transfer credit failed; ' .. message)
    return false, 'credit_failed'
end

local function GetAccount(accountName)
    if Accounts[accountName] then
        return Accounts[accountName]
    end
    return nil
end
exports('GetAccount', GetAccount)
exports('GetGangAccount', GetAccount)

local function GetAccountBalance(accountName)
    local account = GetAccount(accountName)
    return account and account.account_balance or 0
end
exports('GetAccountBalance', GetAccountBalance)

-- 流水是账本的旁路记录：钱已经动过之后，写流水失败不能把回调改成“失败”
-- （否则玩家重试会二次扣款）。失败只留日志。
local function TryCreateBankStatement(playerId, account, amount, reason, statementType, accountType)
    local callOk, created = pcall(CreateBankStatement, playerId, account, amount, reason, statementType, accountType)
    if not callOk or not created then
        print(("[qb-banking] statement failed: account=%s type=%s err=%s"):format(
            tostring(account), tostring(statementType), tostring(created)))
        return false
    end
    return true
end

-- Callbacks

QBCore.Functions.CreateCallback('qb-banking:server:openBank', function(source, cb)
    local src = source
    print(("[qb-banking] Server callback 'openBank' triggered for player ID: %s"):format(src))
    local Player, citizenid = getPlayerAndCitizenId(src)
    if not Player or not citizenid then 
        print("[qb-banking] Error: Player or citizenid is nil inside openBank callback!")
        return 
    end
    -- 🔒 Security: citizenid 脱敏 — 仅输出前4后4
    local maskedCid = citizenid:sub(1,4) .. "..." .. citizenid:sub(-4)
    print(("[qb-banking] Player Name: %s %s | CID: %s"):format(Player.PlayerData.charinfo.firstname, Player.PlayerData.charinfo.lastname, maskedCid))
    
    local job = Player.PlayerData.job
    local gang = Player.PlayerData.gang
    print(("[qb-banking] Debug OpenBank: Job Info -> Name=%s, Grade=%s, IsBoss=%s"):format(job.name, job.grade and job.grade.level or "nil", tostring(job.isboss)))
    print(("[qb-banking] Debug OpenBank: Gang Info -> Name=%s, Grade=%s, IsBoss=%s"):format(gang.name, gang.grade and gang.grade.level or "nil", tostring(gang.isboss)))
    local accounts = {}
    local statements = {}
    
    if job.name ~= 'unemployed' and not Accounts[job.name] then 
        print(("[qb-banking] Dynamically creating Job Account for: %s"):format(job.name))
        CreateJobAccount(job.name, 0) 
    end
    if gang.name ~= 'none' and not Accounts[gang.name] then 
        print(("[qb-banking] Dynamically creating Gang Account for: %s"):format(gang.name))
        CreateGangAccount(gang.name, 0) 
    end
    
    accounts[#accounts + 1] = { account_name = 'checking', account_type = 'checking', account_balance = Player.PlayerData.money.bank, users = {} }
    
    local flatStatements = {}
    local checkingStatements = Statements[citizenid] and Statements[citizenid]['checking'] or {}
    for _, stmt in ipairs(checkingStatements) do
        flatStatements[#flatStatements + 1] = {
            id = stmt.id,
            citizenid = stmt.citizenid,
            account_name = 'checking',
            amount = stmt.amount,
            reason = stmt.reason,
            statement_type = stmt.statement_type,
            date = stmt.date
        }
    end
    
    for accountName, accountInfo in pairs(Accounts) do
        local hasAccess = false
        if accountInfo.citizenid == citizenid then
            hasAccess = true
        elseif accountInfo.users and string.find(accountInfo.users, citizenid, 1, true) then
            hasAccess = true
        elseif (accountName == job.name and job.isboss) or (accountName == gang.name and gang.isboss) then
            hasAccess = true
        end
        
        if hasAccess then
            -- Append the accessible account to the accounts array returned to the NUI with decoded users array to avoid JS string-looping bug
            local accountCopy = {
                id = accountInfo.id,
                citizenid = accountInfo.citizenid,
                account_name = accountInfo.account_name,
                account_balance = accountInfo.account_balance,
                account_type = accountInfo.account_type,
                users = {}
            }
            if accountInfo.users then
                if type(accountInfo.users) == 'string' then
                    accountCopy.users = json.decode(accountInfo.users)
                else
                    accountCopy.users = accountInfo.users
                end
            end
            accounts[#accounts + 1] = accountCopy
            
            if Statements[accountName] then
                for _, stmt in ipairs(Statements[accountName]) do
                    flatStatements[#flatStatements + 1] = {
                        id = stmt.id,
                        citizenid = stmt.citizenid,
                        account_name = stmt.account_name or accountName,
                        amount = stmt.amount,
                        reason = stmt.reason,
                        statement_type = stmt.statement_type,
                        date = stmt.date
                    }
                end
            end
        end
    end
    
    print(("[qb-banking] Successfully fetched %s accounts and %s statements, sending to client."):format(#accounts, #flatStatements))
    cb(accounts, flatStatements, Player.PlayerData)
end)

QBCore.Functions.CreateCallback('qb-banking:server:openATM', function(source, cb)
    local src = source
    print(("[qb-banking] Server callback 'openATM' triggered for player ID: %s"):format(src))
    local Player, citizenid = getPlayerAndCitizenId(src)
    if not Player or not citizenid then 
        print("[qb-banking] Error: Player or citizenid is nil inside openATM callback!")
        return 
    end
    
    local bankCards = Player.Functions.GetItemsByName('bank_card')
    if not bankCards or #bankCards == 0 then 
        print("[qb-banking] ATM Access Denied: No 'bank_card' found in inventory.")
        TriggerClientEvent('QBCore:Notify', src, Lang:t('error.card'), 'error') 
        return
    end
    
    local acceptablePins = {}
    for _, bankCard in ipairs(bankCards) do 
        if bankCard.info and bankCard.info.cardPin then
            -- Cast the PIN to string to prevent Javascript strict-equality (===) type-mismatch rejection
            acceptablePins[#acceptablePins + 1] = tostring(bankCard.info.cardPin) 
        end
    end
    
    local job = Player.PlayerData.job
    local gang = Player.PlayerData.gang
    print(("[qb-banking] Debug OpenATM: Job Info -> Name=%s, Grade=%s, IsBoss=%s"):format(job.name, job.grade and job.grade.level or "nil", tostring(job.isboss)))
    print(("[qb-banking] Debug OpenATM: Gang Info -> Name=%s, Grade=%s, IsBoss=%s"):format(gang.name, gang.grade and gang.grade.level or "nil", tostring(gang.isboss)))
    local accounts = {}
    accounts[#accounts + 1] = { account_name = 'checking', account_type = 'checking', account_balance = Player.PlayerData.money.bank, users = {} }
    
    for accountName, accountInfo in pairs(Accounts) do
        local hasAccess = false
        if accountInfo.citizenid == citizenid then
            hasAccess = true
        elseif accountInfo.users and string.find(accountInfo.users, citizenid, 1, true) then
            hasAccess = true
        elseif (accountName == job.name and job.isboss) or (accountName == gang.name and gang.isboss) then
            hasAccess = true
        end
        
        if hasAccess then
            local accountCopy = {
                id = accountInfo.id,
                citizenid = accountInfo.citizenid,
                account_name = accountInfo.account_name,
                account_balance = accountInfo.account_balance,
                account_type = accountInfo.account_type,
                users = {}
            }
            if accountInfo.users then
                if type(accountInfo.users) == 'string' then
                    accountCopy.users = json.decode(accountInfo.users)
                else
                    accountCopy.users = accountInfo.users
                end
            end
            accounts[#accounts + 1] = accountCopy
        end
    end
    
    print(("[qb-banking] Successfully authorized ATM access. Found %s acceptable PINs. Fetched %s accounts."):format(#acceptablePins, #accounts))
    cb(accounts, Player.PlayerData, acceptablePins)
end)

QBCore.Functions.CreateCallback('qb-banking:server:withdraw', function(source, cb, data)
    local src = source
    local Player, citizenid = getPlayerAndCitizenId(src)
    if not Player or not citizenid then return cb({ success = false, message = Lang:t('error.error') }) end
    local accountName = data.accountName
    local withdrawAmount = tonumber(data.amount)
    if not withdrawAmount or withdrawAmount <= 0 then return cb({ success = false, message = "请输入有效的提现正数金额！" }) end

    local amountOk, cleanedAmount = ValidateAmount(withdrawAmount, { allowZero = false })
    if not amountOk then return cb({ success = false, message = Lang:t('error.amount') }) end
    withdrawAmount = cleanedAmount
    local reason = (data.reason ~= '' and data.reason) or 'Bank Withdrawal'

    if accountName == 'checking' then
        if Player.PlayerData.money.bank < withdrawAmount then return cb({ success = false, message = Lang:t('error.money') }) end
        local rulesOk, ruleErr = CheckBankRules(src, withdrawAmount, 'withdraw', 'out')
        if not rulesOk then return cb({ success = false, message = BankRuleMessage(ruleErr), code = ruleErr }) end
        local moved = transferAtomic(
            { kind = 'player', player = Player, moneyType = 'bank', actorSrc = src },
            { kind = 'player', player = Player, moneyType = 'cash' },
            withdrawAmount, 'bank withdrawal')
        if not moved then return cb({ success = false, message = Lang:t('error.error') }) end
        CommitBankRules(src, withdrawAmount)
        TryCreateBankStatement(src, 'checking', withdrawAmount, reason, 'withdraw', 'player')
        return cb({ success = true, message = Lang:t('success.withdraw') })
    end

    local account = Accounts[accountName]
    if not account then return cb({ success = false, message = Lang:t('error.account') }) end
    if not CanUseAccount(Player, account) then
        AuditAccessDenied(src, Player, 'withdraw', accountName)
        return cb({ success = false, message = 'access_denied' })
    end
    if GetAccountBalance(accountName) < withdrawAmount then return cb({ success = false, message = Lang:t('error.money') }) end
    local rulesOk, ruleErr = CheckBankRules(src, withdrawAmount, 'withdraw', 'out')
    if not rulesOk then return cb({ success = false, message = BankRuleMessage(ruleErr), code = ruleErr }) end

    -- Enrich Ledger Reason for public/shared account audit tracking
    local charName = Player.PlayerData.charinfo.firstname .. " " .. Player.PlayerData.charinfo.lastname
    local enrichedReason = string.format("[取款] %s (%s): %s", charName, citizenid, reason)

    local moved = transferAtomic(
        { kind = 'account', account = accountName, actorSrc = src },
        { kind = 'player', player = Player, moneyType = 'cash' },
        withdrawAmount, enrichedReason)
    if not moved then return cb({ success = false, message = Lang:t('error.error') }) end
    CommitBankRules(src, withdrawAmount)
    TryCreateBankStatement(src, accountName, withdrawAmount, enrichedReason, 'withdraw', account.account_type)
    cb({ success = true, message = Lang:t('success.withdraw') })
end)

QBCore.Functions.CreateCallback('qb-banking:server:deposit', function(source, cb, data)
    local src = source
    local Player, citizenid = getPlayerAndCitizenId(src)
    if not Player or not citizenid then return cb({ success = false, message = Lang:t('error.error') }) end
    local accountName = data.accountName
    local depositAmount = tonumber(data.amount)
    if not depositAmount or depositAmount <= 0 then return cb({ success = false, message = "请输入有效的存款正数金额！" }) end

    local amountOk, cleanedAmount = ValidateAmount(depositAmount, { allowZero = false })
    if not amountOk then return cb({ success = false, message = Lang:t('error.amount') }) end
    depositAmount = cleanedAmount
    local reason = (data.reason ~= '' and data.reason) or 'Bank Deposit'

    if accountName == 'checking' then
        if Player.PlayerData.money.cash < depositAmount then return cb({ success = false, message = Lang:t('error.money') }) end
        local rulesOk, ruleErr = CheckBankRules(src, depositAmount, 'deposit', 'in')
        if not rulesOk then return cb({ success = false, message = BankRuleMessage(ruleErr), code = ruleErr }) end
        local moved = transferAtomic(
            { kind = 'player', player = Player, moneyType = 'cash', actorSrc = src },
            { kind = 'player', player = Player, moneyType = 'bank' },
            depositAmount, 'bank deposit')
        if not moved then return cb({ success = false, message = Lang:t('error.error') }) end
        TryCreateBankStatement(src, 'checking', depositAmount, reason, 'deposit', 'player')
        return cb({ success = true, message = Lang:t('success.deposit') })
    end

    local account = Accounts[accountName]
    if not account then return cb({ success = false, message = Lang:t('error.account') }) end
    if not CanUseAccount(Player, account) then
        AuditAccessDenied(src, Player, 'deposit', accountName)
        return cb({ success = false, message = 'access_denied' })
    end
    if Player.PlayerData.money.cash < depositAmount then return cb({ success = false, message = Lang:t('error.money') }) end
    local rulesOk, ruleErr = CheckBankRules(src, depositAmount, 'deposit', 'in')
    if not rulesOk then return cb({ success = false, message = BankRuleMessage(ruleErr), code = ruleErr }) end

    -- Enrich Ledger Reason for public/shared account audit tracking
    local charName = Player.PlayerData.charinfo.firstname .. " " .. Player.PlayerData.charinfo.lastname
    local enrichedReason = string.format("[存款] %s (%s): %s", charName, citizenid, reason)

    local moved = transferAtomic(
        { kind = 'player', player = Player, moneyType = 'cash', actorSrc = src },
        { kind = 'account', account = accountName },
        depositAmount, enrichedReason)
    if not moved then return cb({ success = false, message = Lang:t('error.error') }) end
    cb({ success = true, message = Lang:t('success.deposit') })
end)

QBCore.Functions.CreateCallback('qb-banking:server:internalTransfer', function(source, cb, data)
    local src = source
    local Player, citizenid = getPlayerAndCitizenId(src)
    if not Player or not citizenid then return cb({ success = false, message = Lang:t('error.error') }) end
    local fromAccountName = data.fromAccountName
    local toAccountName = data.toAccountName
    local transferAmount = tonumber(data.amount)
    if not transferAmount or transferAmount <= 0 then return cb({ success = false, message = "请输入有效的转账正数金额！" }) end

    local amountOk, cleanedAmount = ValidateAmount(transferAmount, { allowZero = false })
    if not amountOk then return cb({ success = false, message = Lang:t('error.amount') }) end
    transferAmount = cleanedAmount
    local reason = (data.reason ~= '' and data.reason) or 'Internal transfer'
    -- Enrich Ledger Reason for internal transfer tracking
    local charName = Player.PlayerData.charinfo.firstname .. " " .. Player.PlayerData.charinfo.lastname
    local enrichedReasonFrom = string.format("[内部转出] %s (%s) 至 Checking: %s", charName, citizenid, reason)
    local enrichedReasonTo = string.format("[内部划入] 从 %s 账户划拨: %s", fromAccountName, reason)

    if fromAccountName == 'checking' then
        if Player.PlayerData.money.bank < transferAmount then return cb({ success = false, message = Lang:t('error.money') }) end
        local rulesOk, ruleErr = CheckBankRules(src, transferAmount, 'transfer', 'out')
        if not rulesOk then return cb({ success = false, message = BankRuleMessage(ruleErr), code = ruleErr }) end
        if toAccountName == 'checking' then
            local moved = transferAtomic(
                { kind = 'player', player = Player, moneyType = 'bank', actorSrc = src },
                { kind = 'player', player = Player, moneyType = 'bank' },
                transferAmount, reason)
            if not moved then return cb({ success = false, message = Lang:t('error.error') }) end
            CommitBankRules(src, transferAmount)
        else
            local toAccount = Accounts[toAccountName]
            if not toAccount then return cb({ success = false, message = Lang:t('error.account') }) end
            if not CanUseAccount(Player, toAccount) then
                AuditAccessDenied(src, Player, 'internal_transfer_to', toAccountName)
                return cb({ success = false, message = 'access_denied' })
            end
            local enrichedReasonDeposit = string.format("[存入] %s (%s) 自 Checking: %s", charName, citizenid, reason)
            local moved = transferAtomic(
                { kind = 'player', player = Player, moneyType = 'bank', actorSrc = src },
                { kind = 'account', account = toAccountName },
                transferAmount, enrichedReasonDeposit)
            if not moved then return cb({ success = false, message = Lang:t('error.error') }) end
            CommitBankRules(src, transferAmount)
        end
        TryCreateBankStatement(src, 'checking', transferAmount, reason, 'withdraw', 'player')
        return cb({ success = true, message = Lang:t('success.transfer') })
    end

    local fromAccount = Accounts[fromAccountName]
    if not fromAccount then return cb({ success = false, message = Lang:t('error.account') }) end
    if not CanUseAccount(Player, fromAccount) then
        AuditAccessDenied(src, Player, 'internal_transfer_from', fromAccountName)
        return cb({ success = false, message = 'access_denied' })
    end

    if toAccountName == 'checking' then
        if GetAccountBalance(fromAccountName) < transferAmount then return cb({ success = false, message = Lang:t('error.money') }) end
        local rulesOk, ruleErr = CheckBankRules(src, transferAmount, 'transfer', 'out')
        if not rulesOk then return cb({ success = false, message = BankRuleMessage(ruleErr), code = ruleErr }) end
        local moved = transferAtomic(
            { kind = 'account', account = fromAccountName, actorSrc = src },
            { kind = 'player', player = Player, moneyType = 'bank' },
            transferAmount, enrichedReasonFrom)
        if not moved then return cb({ success = false, message = Lang:t('error.error') }) end
        CommitBankRules(src, transferAmount)
        TryCreateBankStatement(src, 'checking', transferAmount, enrichedReasonTo, 'deposit', 'player')
        return cb({ success = true, message = Lang:t('success.transfer') })
    end

    local toAccount = Accounts[toAccountName]
    if not toAccount then return cb({ success = false, message = Lang:t('error.account') }) end
    if not CanUseAccount(Player, toAccount) then
        AuditAccessDenied(src, Player, 'internal_transfer_to', toAccountName)
        return cb({ success = false, message = 'access_denied' })
    end
    if GetAccountBalance(fromAccountName) < transferAmount then return cb({ success = false, message = Lang:t('error.money') }) end
    local rulesOk, ruleErr = CheckBankRules(src, transferAmount, 'transfer', 'out')
    if not rulesOk then return cb({ success = false, message = BankRuleMessage(ruleErr), code = ruleErr }) end

    local enrichedReasonCross = string.format("[对公划拨] %s (%s) -> %s: %s", charName, citizenid, toAccountName, reason)
    local moved = transferAtomic(
        { kind = 'account', account = fromAccountName, actorSrc = src },
        { kind = 'account', account = toAccountName },
        transferAmount, enrichedReasonCross)
    if not moved then return cb({ success = false, message = Lang:t('error.error') }) end
    CommitBankRules(src, transferAmount)
    cb({ success = true, message = Lang:t('success.transfer') })
end)

QBCore.Functions.CreateCallback('qb-banking:server:externalTransfer', function(source, cb, data)
    local src = source
    local Player, citizenid = getPlayerAndCitizenId(src)
    if not Player or not citizenid then return cb({ success = false, message = Lang:t('error.error') }) end
    local toAccountName = data.toAccountNumber
    local transferAmount = tonumber(data.amount)
    if not transferAmount or transferAmount <= 0 then return cb({ success = false, message = "请输入有效的汇款正数金额！" }) end

    local amountOk, cleanedAmount = ValidateAmount(transferAmount, { allowZero = false })
    if not amountOk then return cb({ success = false, message = Lang:t('error.amount') }) end
    transferAmount = cleanedAmount
    local toPlayer = QBCore.Functions.GetPlayerByCitizenId(toAccountName)
    if not toPlayer then return cb({ success = false, message = "汇款失败：无法找到目标公民，或该公民当前已离线！" }) end
    if toPlayer.PlayerData.citizenid == citizenid then return cb({ success = false, message = "汇款失败：您不能向自己的账户进行外部汇款！" }) end
    local fromAccountName = data.fromAccountName
    local reason = (data.reason ~= '' and data.reason) or 'External transfer'

    if fromAccountName == 'checking' then
        if Player.PlayerData.money.bank < transferAmount then return cb({ success = false, message = Lang:t('error.money') }) end

        -- 幂等：ref 先占位再动钱；同 ref 重放直接 duplicate_ref，余额只动一次。
        local transferRef = NewTransferRef(citizenid, toPlayer.PlayerData.citizenid, data.ref)
        if not transferRef then return cb({ success = false, message = '汇款服务暂不可用，请稍后再试' }) end
        local claimed, claimErr = ClaimTransferRef(transferRef)
        if not claimed then
            return cb({ success = false, message = BankRuleMessage(claimErr), code = claimErr })
        end

        local rulesOk, ruleErr = CheckBankRules(src, transferAmount, 'transfer', 'out')
        if not rulesOk then
            ReleaseTransferRef(transferRef)
            return cb({ success = false, message = BankRuleMessage(ruleErr), code = ruleErr })
        end

        local moved = transferAtomic(
            { kind = 'player', player = Player, moneyType = 'bank', actorSrc = src },
            { kind = 'player', player = toPlayer, moneyType = 'bank' },
            transferAmount, reason)
        if not moved then
            ReleaseTransferRef(transferRef)
            return cb({ success = false, message = Lang:t('error.error') })
        end

        CommitBankRules(src, transferAmount)
        RecordTransferPair(citizenid, toPlayer.PlayerData.citizenid, transferAmount, reason, transferRef)
        TryCreateBankStatement(src, 'checking', transferAmount, reason, 'withdraw', 'player')
        TryCreateBankStatement(toPlayer.PlayerData.source, 'checking', transferAmount, reason, 'deposit', 'player')
        return cb({ success = true, message = Lang:t('success.transfer') })
    end

    local fromAccount = Accounts[fromAccountName]
    if not fromAccount then return cb({ success = false, message = Lang:t('error.account') }) end
    if not CanUseAccount(Player, fromAccount) then
        AuditAccessDenied(src, Player, 'external_transfer_from', fromAccountName)
        return cb({ success = false, message = 'access_denied' })
    end
    if GetAccountBalance(fromAccountName) < transferAmount then return cb({ success = false, message = Lang:t('error.money') }) end
    local rulesOk, ruleErr = CheckBankRules(src, transferAmount, 'transfer', 'out')
    if not rulesOk then return cb({ success = false, message = BankRuleMessage(ruleErr), code = ruleErr }) end

    -- Enrich Ledger Reason for public/shared account wire transfer
    local charName = Player.PlayerData.charinfo.firstname .. " " .. Player.PlayerData.charinfo.lastname
    local targetName = toPlayer.PlayerData.charinfo.firstname .. " " .. toPlayer.PlayerData.charinfo.lastname
    local enrichedReasonFrom = string.format("[对公汇出] %s (%s) 汇至 %s (%s): %s", charName, citizenid, targetName, toPlayer.PlayerData.citizenid, reason)
    local enrichedReasonTo = string.format("[汇入] 从 %s 账户 (%s 经办): %s", fromAccountName, charName, reason)

    local moved = transferAtomic(
        { kind = 'account', account = fromAccountName, actorSrc = src },
        { kind = 'player', player = toPlayer, moneyType = 'bank' },
        transferAmount, enrichedReasonFrom)
    if not moved then return cb({ success = false, message = Lang:t('error.error') }) end
    CommitBankRules(src, transferAmount)
    TryCreateBankStatement(toPlayer.PlayerData.source, 'checking', transferAmount, enrichedReasonTo, 'deposit', 'player')
    cb({ success = true, message = Lang:t('success.transfer') })
end)

QBCore.Functions.CreateCallback('qb-banking:server:orderCard', function(source, cb, data)
    cb({ success = false, message = "本服已取消实体银行卡，请直接在柜台办理业务！" })
end)

QBCore.Functions.CreateCallback('qb-banking:server:openAccount', function(source, cb, data)
    local src = source
    local Player, citizenid = getPlayerAndCitizenId(src)
    if not Player or not citizenid then return cb({ success = false, message = Lang:t('error.error') }) end
    local accountName = data.accountName
    local initialAmount = tonumber(data.amount)
    if not initialAmount or initialAmount < 0 then return cb({ success = false, message = "请输入有效的开户初始存款金额！" }) end

    local amountOk, cleanedAmount = ValidateAmount(initialAmount, { allowZero = true })
    if not amountOk then return cb({ success = false, message = Lang:t('error.amount') }) end
    initialAmount = cleanedAmount

    if Accounts[accountName] then return cb({ success = false, message = "开户失败：该账户名称已被占用！" }) end
    if GetNumberOfAccounts(citizenid) >= Config.maxAccounts then return cb({ success = false, message = Lang:t('error.accounts') }) end
    if initialAmount > 0 and Player.PlayerData.money.bank < initialAmount then return cb({ success = false, message = Lang:t('error.money') }) end

    if initialAmount > 0 and not Player.Functions.RemoveMoney('bank', initialAmount, 'Opened account ' .. accountName) then
        return cb({ success = false, message = Lang:t('error.money') })
    end
    if not CreatePlayerAccount(src, accountName, initialAmount, json.encode({})) then
        if initialAmount > 0 then
            local rollbackOk = Player.Functions.AddMoney('bank', initialAmount, 'rollback: open account ' .. accountName)
            AuditBankAction('Account Open Rollback', 'red', string.format(
                'account=%s amount=%s rollback=%s', tostring(accountName), tostring(initialAmount), tostring(rollbackOk)))
        end
        return cb({ success = false, message = Lang:t('error.error') })
    end
    if initialAmount > 0 then
        TryCreateBankStatement(src, accountName, initialAmount, 'Initial deposit', 'deposit', 'shared')
        TryCreateBankStatement(src, 'checking', initialAmount, 'Initial deposit for ' .. accountName, 'withdraw', 'player')
    end
    TriggerEvent('qb-log:server:CreateLog', 'banking', 'Account Opened', 'green', string.format('**%s** opened account **%s** with an initial deposit of **$%s**', GetPlayerName(src), accountName, initialAmount))
    cb({ success = true, message = Lang:t('success.account') })
end)

QBCore.Functions.CreateCallback('qb-banking:server:renameAccount', function(source, cb, data)
    local src = source
    local Player, citizenid = getPlayerAndCitizenId(src)
    if not Player or not citizenid then return cb({ success = false, message = Lang:t('error.error') }) end
    local oldName = data.accountName
    local newName = data.newName
    if not oldName or not newName or oldName == '' or newName == '' then return cb({ success = false, message = "账户重命名失败：参数无效！" }) end
    if oldName == newName then return cb({ success = false, message = "新账户名不能与旧账户名相同！" }) end
    if Accounts[newName] then return cb({ success = false, message = "重命名失败：该账户名称已被占用！" }) end
    if not Accounts[oldName] then return cb({ success = false, message = Lang:t('error.error') }) end
    if Accounts[oldName].citizenid ~= citizenid then return cb({ success = false, message = Lang:t('error.access') }) end
    
    -- Rename memory mapping
    Accounts[newName] = Accounts[oldName]
    Accounts[newName].account_name = newName
    Accounts[oldName] = nil
    
    if Statements[oldName] then
        Statements[newName] = Statements[oldName]
        Statements[oldName] = nil
        MySQL.update.await('UPDATE bank_statements SET account_name = ? WHERE account_name = ?', { newName, oldName })
    end
    
    local result = MySQL.update.await('UPDATE bank_accounts SET account_name = ? WHERE account_name = ? AND citizenid = ?', { newName, oldName, citizenid })
    if not result then return cb({ success = false, message = Lang:t('error.error') }) end
    TriggerEvent('qb-log:server:CreateLog', 'banking', 'Account Renamed', 'red', string.format('**%s** renamed **%s** to **%s**', GetPlayerName(src), oldName, newName))
    cb({ success = true, message = Lang:t('success.rename') })
end)

QBCore.Functions.CreateCallback('qb-banking:server:deleteAccount', function(source, cb, data)
    local src = source
    local Player, citizenid = getPlayerAndCitizenId(src)
    if not Player or not citizenid then return cb({ success = false, message = Lang:t('error.error') }) end
    local accountName = data.accountName
    if not Accounts[accountName] then return cb({ success = false, message = Lang:t('error.error') }) end
    if Accounts[accountName].citizenid ~= citizenid then return cb({ success = false, message = Lang:t('error.access') }) end
    
    local refundAmount = Accounts[accountName].account_balance or 0
    -- 🔒 Security: citizenid 脱敏
    local maskedCid = citizenid:sub(1,4) .. "..." .. citizenid:sub(-4)
    print(("[qb-banking] Deleting account '%s' for citizen '%s'. Refunding $%s to checking."):format(accountName, maskedCid, refundAmount))
    
    -- Refund the money to the player's primary bank account in QBCore.
    -- 退款失败就不能删账户；0 余额跳过（qb-core 的 ValidateAmount 拒绝 0）。
    if refundAmount > 0 and not Player.Functions.AddMoney('bank', refundAmount, 'Account closure refund: ' .. accountName) then
        return cb({ success = false, message = Lang:t('error.error') })
    end

    -- Create ledger statement for the refund
    if refundAmount > 0 then
        TryCreateBankStatement(src, 'checking', refundAmount, 'Refund from closure of ' .. accountName, 'deposit', 'player')
    end
    
    -- Clean up statements in server memory and database to prevent ghost records on same-named accounts
    Statements[accountName] = nil
    MySQL.rawExecute.await('DELETE FROM bank_statements WHERE account_name = ?', { accountName })
    
    Accounts[accountName] = nil
    local result = MySQL.rawExecute.await('DELETE FROM bank_accounts WHERE account_name = ? AND citizenid = ?', { accountName, citizenid })
    if not result then return cb({ success = false, message = Lang:t('error.error') }) end
    
    TriggerEvent('qb-log:server:CreateLog', 'banking', 'Account Deleted', 'red', string.format('**%s** deleted account **%s** and was refunded **$%s**', GetPlayerName(src), accountName, refundAmount))
    cb({ success = true, message = Lang:t('success.delete') })
end)

QBCore.Functions.CreateCallback('qb-banking:server:addUser', function(source, cb, data)
    local src = source
    local Player, citizenid = getPlayerAndCitizenId(src)
    if not Player or not citizenid then return cb({ success = false, message = Lang:t('error.error') }) end
    local userToAdd = data.citizenid
    if not userToAdd or userToAdd == '' then return cb({ success = false, message = "请输入有效的 Citizen ID！" }) end
    if userToAdd == citizenid then return cb({ success = false, message = "您是该账户的所有者，无需重复添加！" }) end
    
    local accountName = data.accountName
    if not Accounts[accountName] then return cb({ success = false, message = Lang:t('error.account') }) end
    if Accounts[accountName].citizenid ~= citizenid then return cb({ success = false, message = Lang:t('error.access') }) end
    
    local account = Accounts[accountName]
    local users = {}
    if account.users then
        if type(account.users) == 'string' then
            users = json.decode(account.users) or {}
        else
            users = account.users
        end
    end
    
    for _, cid in ipairs(users) do
        if cid == userToAdd then return cb({ success = false, message = "该公民已在此共享账户的授权名单中！" }) end
    end
    
    users[#users + 1] = userToAdd
    local usersData = json.encode(users)
    Accounts[accountName].users = usersData
    local result = MySQL.update.await('UPDATE bank_accounts SET users = ? WHERE account_name = ? AND citizenid = ?', { usersData, accountName, citizenid })
    if not result then return cb({ success = false, message = Lang:t('error.error') }) end
    TriggerEvent('qb-log:server:CreateLog', 'banking', 'User Added', 'green', string.format('**%s** added **%s** to **%s**', GetPlayerName(src), userToAdd, accountName))
    cb({ success = true, message = Lang:t('success.userAdd') })
end)

QBCore.Functions.CreateCallback('qb-banking:server:removeUser', function(source, cb, data)
    local src = source
    local Player, citizenid = getPlayerAndCitizenId(src)
    if not Player or not citizenid then return cb({ success = false, message = Lang:t('error.error') }) end
    local userToRemove = data.citizenid
    if not userToRemove or userToRemove == '' then return cb({ success = false, message = "无效的 Citizen ID！" }) end
    
    local accountName = data.accountName
    if not Accounts[accountName] then return cb({ success = false, message = Lang:t('error.account') }) end
    if Accounts[accountName].citizenid ~= citizenid then return cb({ success = false, message = Lang:t('error.access') }) end
    
    local account = Accounts[accountName]
    local users = {}
    if account.users then
        if type(account.users) == 'string' then
            users = json.decode(account.users) or {}
        else
            users = account.users
        end
    end
    
    local userFound = false
    for i = #users, 1, -1 do
        if users[i] == userToRemove then
            table.remove(users, i)
            userFound = true
            break
        end
    end
    if not userFound then return cb({ success = false, message = Lang:t('error.noUser') }) end
    
    local usersData = json.encode(users)
    Accounts[accountName].users = usersData
    local result = MySQL.update.await('UPDATE bank_accounts SET users = ? WHERE account_name = ? AND citizenid = ?', { usersData, accountName, citizenid })
    if not result then return cb({ success = false, message = Lang:t('error.error') }) end
    TriggerEvent('qb-log:server:CreateLog', 'banking', 'User Removed', 'red', string.format('**%s** removed **%s** from **%s**', GetPlayerName(src), userToRemove, accountName))
    cb({ success = true, message = Lang:t('success.userRemove') })
end)

-- Items

QBCore.Functions.CreateUseableItem('bank_card', function(source, item)
    local Player = QBCore.Functions.GetPlayer(source)
    if not Player then return end
    if Player.Functions.GetItemByName(item.name) then
        TriggerClientEvent('qb-banking:client:useCard', source)
    end
end)

-- Threads

-- qb-banking 的 config.lua 是规则参数的唯一来源；启动时推给 qb-core。
CreateThread(function()
    PushBankRulesConfig()
end)

CreateThread(function()
    local accounts = MySQL.query.await('SELECT * FROM bank_accounts')

    for _, account in ipairs(accounts) do
        Accounts[account.account_name] = account
    end

    for job in pairs(QBCore.Shared.Jobs) do
        if Accounts[job] == nil then
            CreateJobAccount(job, 0)
        end
    end
end)

CreateThread(function()
    local statements = MySQL.query.await('SELECT * FROM bank_statements')
    for _, statement in ipairs(statements) do
        if statement.account_name == 'checking' then
            if not Statements[statement.citizenid] then Statements[statement.citizenid] = {} end
            if not Statements[statement.citizenid][statement.account_name] then Statements[statement.citizenid][statement.account_name] = {} end
            Statements[statement.citizenid][statement.account_name][#Statements[statement.citizenid][statement.account_name] + 1] = statement
        else
            if not Statements[statement.account_name] then Statements[statement.account_name] = {} end
            Statements[statement.account_name][#Statements[statement.account_name] + 1] = statement
        end
    end
end)

-- Commands

QBCore.Commands.Add('givecash', 'Give Cash', { { name = 'id', help = 'Player ID' }, { name = 'amount', help = 'Amount' } }, true, function(source, args)
    local src = source
    local Player = QBCore.Functions.GetPlayer(src)
    if not Player then return end
    local playerPed = GetPlayerPed(src)
    local playerCoords = GetEntityCoords(playerPed)
    local target = QBCore.Functions.GetPlayer(tonumber(args[1]))
    if not target then return TriggerClientEvent('QBCore:Notify', src, Lang:t('error.noUser'), 'error') end
    local targetPed = GetPlayerPed(tonumber(args[1]))
    local targetCoords = GetEntityCoords(targetPed)
    local amount = tonumber(args[2])
    if not amount then return TriggerClientEvent('QBCore:Notify', src, Lang:t('error.amount'), 'error') end
    if amount <= 0 then return TriggerClientEvent('QBCore:Notify', src, Lang:t('error.amount'), 'error') end
    if #(playerCoords - targetCoords) > 5 then return TriggerClientEvent('QBCore:Notify', src, Lang:t('error.toofar'), 'error') end
    if Player.PlayerData.money.cash < amount then return TriggerClientEvent('QBCore:Notify', src, Lang:t('error.money'), 'error') end
    if not Player.Functions.RemoveMoney('cash', amount, 'cash transfer') then
        return TriggerClientEvent('QBCore:Notify', src, Lang:t('error.money'), 'error')
    end
    if not target.Functions.AddMoney('cash', amount, 'cash transfer') then
        local rollbackOk = Player.Functions.AddMoney('cash', amount, 'rollback: cash transfer')
        AuditBankAction('Cash Transfer Rollback', 'red', string.format(
            'from=%s to=%s amount=%s rollback=%s', tostring(Player.PlayerData.citizenid),
            tostring(target.PlayerData.citizenid), tostring(amount), tostring(rollbackOk)))
        return TriggerClientEvent('QBCore:Notify', src, Lang:t('error.error'), 'error')
    end
    TriggerClientEvent('QBCore:Notify', src, string.format(Lang:t('success.give'), amount), 'success')
    TriggerClientEvent('QBCore:Notify', target.PlayerData.source, string.format(Lang:t('success.receive'), amount), 'success')
end)
