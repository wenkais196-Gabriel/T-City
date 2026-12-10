-- server/reconcile.lua — legacy 资质 vs 新表的对账（只记录，不修正）
--
-- D10：S1 只对账 qualification；job/gang → office 的对账留给 S6。
-- 每次登录比较一遍，差异写 authority_audit 的 info 行；ref 由
-- citizenid + qual_id + legacy + db 派生，配合 UNIQUE 键用 INSERT IGNORE 防刷屏。
-- S1 不跑定时任务（设计 §12.1 的「定时对账」属于后续切片）。

IdentityReconcile = IdentityReconcile or {}

local SQL_RECONCILE_AUDIT = [[
INSERT IGNORE INTO authority_audit
    (`ref`, `actor_citizenid`, `verb`, `target_type`, `target_id`,
     `decision`, `reason`, `context_json`)
VALUES (?, ?, 'identity.reconcile', 'qualification', ?, 'info', 'legacy_mismatch', ?)
]]

---写差异审计行；返回真正新写入的行数（重复 ref 被 IGNORE）。
---@param citizenid string
---@param diffs table[]
---@return number written
function IdentityReconcile.Write(citizenid, diffs)
    if type(diffs) ~= 'table' or #diffs == 0 then
        return 0
    end

    local written = 0
    for _, diff in ipairs(diffs) do
        local ref = IdentityCore.AuditRef(
            'reconcile',
            citizenid,
            diff.qual_id,
            diff.legacy_status or '-',
            diff.db_status or '-'
        )
        -- context 只放资质状态，不放 citizenid（citizenid 在 actor_citizenid 列）。
        local context = json.encode({
            legacy = diff.legacy_status or false,
            db = diff.db_status or false,
            source = 'legacy',
        })
        local affected, err = Db.Update(SQL_RECONCILE_AUDIT, {
            ref,
            citizenid,
            diff.qual_id,
            context,
        })
        if err == nil and (affected or 0) > 0 then
            written = written + 1
        end
    end
    return written
end

---比较并落审计；返回差异数组与写入行数。
---@param citizenid string
---@param legacyRows table[]
---@param dbRows table[]
---@return table[] diffs, number written
function IdentityReconcile.Compare(citizenid, legacyRows, dbRows)
    local diffs = IdentityCore.DiffQualifications(legacyRows, dbRows)
    return diffs, IdentityReconcile.Write(citizenid, diffs)
end

---每日过期对账：把 `active/suspended` 且 `expires_at <= NOW()` 的行落成 expired。
---审计只写一条计数汇总（context 里没有 citizenid / 姓名）。
---@return number|nil expired, string|nil err
function IdentityReconcile.ExpireQualifications()
    if type(IdentityQualification) ~= 'table'
        or type(IdentityQualification.ExpireDue) ~= 'function' then
        return nil, 'qualification_unavailable'
    end
    return IdentityQualification.ExpireDue()
end
