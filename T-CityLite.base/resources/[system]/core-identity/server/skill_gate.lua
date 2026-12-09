-- server/skill_gate.lua — S5（#543）平民技能门禁 + 每日产出配额
--
-- 口径（3:0 表决）：
--   * Q1=A：只换门禁，不新增购买/考试；技能由现有任务/管理员授予。
--   * Q2=A：采矿 300 单位/日、冶炼 150 单位/日；配额由 DB 派生，跨重启不清零。
--   * Q5=A：identity_skill_usage(citizenid, skill_id, day, units)，按产出单位记账，
--     原子 UPSERT；超限不增加。
--
-- 本文件上半部分（Limit）是纯函数，lua5.4 可以直接加载；DB 服务层在
-- `MySQL` / `Db` 存在时才执行（与 qualification.lua / org.lua 同一约定）。
--
-- Consume 的并发不变式：
--   增量只发生在 `INSERT ... ON DUPLICATE KEY UPDATE` 的一条语句里，条件
--   `units + VALUES(units) <= limit` 也在 SQL 里；不允许先 SELECT 再 UPDATE。
--   MariaDB 的 affectedRows：0 = 条件不成立（未增加），1 = 新行，2 = 已更新。
--   因此 0 就是 daily_limit，不依赖读后再猜。

IdentityCore = IdentityCore or {}
IdentitySkill = IdentitySkill or {}

local DEFAULT_QUAL = 'mining'
local PAGE_SIZE_FALLBACK = 500

---技能当天的上限；未登记返回 nil（调用方按配置错误处理）。
---@param skillKey string
---@return number|nil
function IdentitySkill.Limit(skillKey)
    if type(skillKey) ~= 'string' or skillKey == '' then
        return nil
    end
    local limits = type(Config) == 'table' and Config.SkillDailyLimits or nil
    if type(limits) ~= 'table' then
        return nil
    end
    local value = tonumber(limits[skillKey])
    if not value or value < 0 then
        return nil
    end
    return math.floor(value)
end

---默认资质：采矿技能。
---@return string
function IdentitySkill.DefaultQual()
    return DEFAULT_QUAL
end

-- ==============================================================
-- DB 服务（仅 FiveM 运行时；裸 lua 探针到此为止）
-- ==============================================================

if type(MySQL) ~= 'table' or type(Db) ~= 'table' then
    return
end

-- 配额扣减用「条件 UPDATE → INSERT IGNORE → 再试一次 UPDATE」，不依赖
-- ON DUPLICATE KEY UPDATE 的 affectedRows。实测驱动在 no-op 时可能返回 1
-- （CLIENT_FOUND_ROWS），把超限误判成成功；条件 UPDATE 只有真正改了 units 才 >0。
local SQL_UPDATE_USAGE = [[
UPDATE `identity_skill_usage`
SET `units` = `units` + ?
WHERE `citizenid` = ? AND `skill_id` = ? AND `day` = CURDATE()
  AND `units` + ? <= ?
]]

local SQL_INSERT_USAGE = [[
INSERT IGNORE INTO `identity_skill_usage` (`citizenid`, `skill_id`, `day`, `units`)
VALUES (?, ?, CURDATE(), ?)
]]

local SQL_SELECT_USAGE = [[
SELECT `units`
FROM `identity_skill_usage`
WHERE `citizenid` = ? AND `skill_id` = ? AND `day` = CURDATE()
LIMIT 1
]]

local SQL_SELECT_MINERS = [[
SELECT `citizenid`
FROM `players`
WHERE JSON_UNQUOTE(JSON_EXTRACT(`job`, '$.name')) = 'miner'
ORDER BY `citizenid`
LIMIT ? OFFSET ?
]]

local SQL_BACKFILL_AUDIT = [[
INSERT INTO `authority_audit` (`ref`, `verb`, `decision`, `reason`, `context_json`)
VALUES (?, 'identity.skill.backfill', 'info', ?, ?)
ON DUPLICATE KEY UPDATE
    `reason` = VALUES(`reason`),
    `context_json` = VALUES(`context_json`)
]]

local function validCitizenId(citizenid)
    return type(citizenid) == 'string' and citizenid ~= '' and #citizenid <= 11
end

local function validSkillKey(skillKey)
    return type(skillKey) == 'string' and skillKey ~= ''
end

---读当天用量。没有行 = 0；入参/DB 错误返回 nil + 错误码。
---@param citizenid string
---@param skillKey string
---@return number|nil used, string|nil err
function IdentitySkill.Usage(citizenid, skillKey)
    if not validCitizenId(citizenid) then
        return nil, 'bad_citizenid'
    end
    if not validSkillKey(skillKey) then
        return nil, 'bad_skill'
    end

    local row, err = Db.Single(SQL_SELECT_USAGE, { citizenid, skillKey })
    if err then
        return nil, err
    end
    return tonumber(row and row.units) or 0, nil
end

---检查技能是否 active。返回 false + reason；DB 不可用按拒绝处理（fail closed）。
---@param source number|string QBCore source 或 citizenid
---@param qualId string|nil 默认 mining
---@return boolean ok, string|nil reason
function IdentitySkill.Check(source, qualId)
    local resolvedQual = type(qualId) == 'string' and qualId ~= '' and qualId or DEFAULT_QUAL
    if type(IdentityQualification) ~= 'table'
        or type(IdentityQualification.Get) ~= 'function' then
        return false, 'db_error'
    end

    local row, err = IdentityQualification.Get(source, resolvedQual)
    if err then
        return false, 'db_error'
    end
    if type(row) ~= 'table' then
        return false, 'qual_missing'
    end
    if row.status == 'active' then
        return true, nil
    end
    if row.status == 'suspended' then
        return false, 'qual_suspended'
    end
    if row.status == 'revoked' then
        return false, 'qual_revoked'
    end
    -- expired / 未知状态与 Can() 的资质分支一致：按缺失处理。
    return false, 'qual_missing'
end

local function resolveLimit(skillKey, limit)
    local cap = tonumber(limit)
    if cap == nil then
        cap = IdentitySkill.Limit(skillKey)
    end
    if cap == nil or cap < 0 then
        return nil
    end
    return math.floor(cap)
end

---原子扣减当天配额。超限不增加、返回 false。
---@param citizenid string
---@param skillKey string 例如 'mining.ore'
---@param units number 本次产出单位（正整数）
---@param limit number|nil 覆盖上限；nil 读 Config.SkillDailyLimits
---@return boolean ok, string|nil reason, number|nil used, number|nil limit
function IdentitySkill.Consume(citizenid, skillKey, units, limit)
    if not validCitizenId(citizenid) then
        return false, 'bad_citizenid', nil, nil
    end
    if not validSkillKey(skillKey) then
        return false, 'bad_skill', nil, nil
    end

    local amount = tonumber(units)
    if not amount or amount <= 0 or amount ~= math.floor(amount) then
        return false, 'bad_units', nil, nil
    end

    local cap = resolveLimit(skillKey, limit)
    if cap == nil then
        return false, 'no_limit', nil, nil
    end

    -- 单次请求就不可能装下：不动 DB，直接回当前用量。
    if amount > cap then
        local used = IdentitySkill.Usage(citizenid, skillKey) or 0
        return false, 'daily_limit', used, cap
    end

    local changed, err = Db.Update(SQL_UPDATE_USAGE, {
        amount, citizenid, skillKey, amount, cap,
    })
    if err then
        return false, 'db_error', nil, cap
    end

    if (tonumber(changed) or 0) == 0 then
        -- 没有行（或行已到上限）：先尝试建行；已存在则 INSERT IGNORE 为 0。
        local inserted, insertError = Db.Update(SQL_INSERT_USAGE, {
            citizenid, skillKey, amount,
        })
        if insertError then
            return false, 'db_error', nil, cap
        end
        if (tonumber(inserted) or 0) == 0 then
            -- 并发下别人刚建行：再试一次条件 UPDATE，仍为 0 才是真到上限。
            changed, err = Db.Update(SQL_UPDATE_USAGE, {
                amount, citizenid, skillKey, amount, cap,
            })
            if err then
                return false, 'db_error', nil, cap
            end
            if (tonumber(changed) or 0) == 0 then
                local used = IdentitySkill.Usage(citizenid, skillKey) or 0
                return false, 'daily_limit', used, cap
            end
        end
    end

    local used = IdentitySkill.Usage(citizenid, skillKey) or 0
    return true, nil, used, cap
end

local backfillRunning = false

---一次性回填：job.name='miner' 且没有 mining 资质行的角色授予 mining。
---幂等：已有行（含 suspended/revoked/expired）一律跳过，不复活停用资质。
---@param reason string 'startup'|'command'
---@return table|nil summary, string|nil err
function IdentitySkill.BackfillMiners(reason)
    if backfillRunning then
        return nil, 'already_running'
    end
    backfillRunning = true

    local pageSize = tonumber(Config and Config.BackfillPageSize) or PAGE_SIZE_FALLBACK
    local summary = {
        scanned = 0,
        granted = 0,
        skipped = 0,
        failed = 0,
    }
    local offset = 0
    local firstError = nil

    while true do
        local rows, err = Db.Query(SQL_SELECT_MINERS, { pageSize, offset })
        if not rows then
            summary.failed = summary.failed + 1
            firstError = firstError or err or 'query_failed'
            break
        end
        if #rows == 0 then
            break
        end

        for _, row in ipairs(rows) do
            summary.scanned = summary.scanned + 1
            local citizenid = type(row) == 'table' and row.citizenid or nil
            if not validCitizenId(citizenid) then
                summary.failed = summary.failed + 1
                firstError = firstError or 'bad_citizenid'
            else
                local current, readError = IdentityQualification.Get(citizenid, DEFAULT_QUAL)
                if readError then
                    summary.failed = summary.failed + 1
                    firstError = firstError or readError
                elseif type(current) == 'table' then
                    summary.skipped = summary.skipped + 1
                else
                    local ref = IdentityCore.AuditRef(
                        'qual', citizenid, DEFAULT_QUAL, 's5')
                    local ok, detail = IdentityQualification.Grant(
                        citizenid, DEFAULT_QUAL, 'migration:s5', ref, nil, 's5:backfill')
                    if ok then
                        summary.granted = summary.granted + 1
                    elseif detail == 'duplicate' or detail == 'already_active'
                        or detail == 'use_reinstate' then
                        summary.skipped = summary.skipped + 1
                    else
                        summary.failed = summary.failed + 1
                        firstError = firstError or detail
                    end
                end
            end
        end

        offset = offset + #rows
        if #rows < pageSize then
            break
        end
    end

    -- context_json 只放计数：citizenid / 姓名一律不进审计上下文。
    local auditReason = tostring(reason or 'startup')
    local _, auditError = Db.Update(SQL_BACKFILL_AUDIT, {
        ('skill-backfill:s5:%s'):format(auditReason),
        auditReason,
        json.encode(summary),
    })
    backfillRunning = false

    return summary, firstError or auditError
end
