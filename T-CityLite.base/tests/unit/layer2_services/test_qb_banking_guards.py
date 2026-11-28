"""qb-banking 线下银行：账户级授权 + 资金原子性（#431 / #432，S1）。

每个用例在独立 Lua 进程里加载**真** `qb-banking/server.lua` 与 qb-core 的
`SecurityService.ValidateAmount`，通过 `CreateCallback` 注册的真实回调执行动作，
断言余额/现金/审计事件，而不是只 grep 代码文本。

覆盖：
* `CanUseAccount`：同职业非 Boss、外职业 Boss、shared 非成员 / 成员 / owner、gang；
* 三条资金回调（withdraw / deposit / internalTransfer / externalTransfer）都过授权；
* `TransferAtomic`：扣款失败不产生现金、入账失败补偿已扣金额；
* `bank_accounts` 条件扣款（`account_balance >= ?`）与 affected rows；
* 账户侧 `Security.ValidateAmount`（拒绝语义，5,000,001 不落账）。
"""

from __future__ import annotations

from banking_harness import run_banking


def _run(body: str) -> dict[str, str]:
    out = run_banking(body)
    assert "HANDLER_ERROR" not in out, out
    return out


def _denied(out: dict[str, str]) -> None:
    assert out["SUCCESS"] == "false", out
    assert out["MESSAGE"] == "access_denied", out


# ══════════════════════════════════════════════════════════════════
# 1. 取款授权：同职业非 Boss / 同职业 Boss / 外职业 Boss
# ══════════════════════════════════════════════════════════════════


def test_same_job_non_boss_withdraw_is_denied():
    """旧代码 `job.name == accountName` 时整条判定为假 → 非 Boss 也能取空。"""
    out = _run("""
seedJob('police', 10000)
local staff = makePlayer(2, 'cid-staff', 'police', false)
local res = callWithdraw(staff, 'police', 500)
emit('SUCCESS', tostring(res.success))
emit('MESSAGE', tostring(res.message))
emit('CASH', staff.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('police'))
emit('ACCOUNT_DB', dbBalance('police'))
emit('DENIED_AUDIT', auditCount('Access Denied'))
""")
    _denied(out)
    assert out["CASH"] == "0", out
    assert out["ACCOUNT_MEMORY"] == "10000", out
    assert out["ACCOUNT_DB"] == "10000", out
    assert int(out["DENIED_AUDIT"]) >= 1, "授权失败没有写审计"


def test_same_job_boss_withdraw_is_allowed():
    out = _run("""
seedJob('police', 10000)
local boss = makePlayer(2, 'cid-boss', 'police', true)
local res = callWithdraw(boss, 'police', 500)
emit('SUCCESS', tostring(res.success))
emit('CASH', boss.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('police'))
emit('ACCOUNT_DB', dbBalance('police'))
""")
    assert out["SUCCESS"] == "true", out
    assert out["CASH"] == "500", out
    assert out["ACCOUNT_MEMORY"] == "9500", out
    assert out["ACCOUNT_DB"] == "9500", out


def test_other_job_boss_cannot_withdraw_from_mayor():
    """旧代码 `not job.isboss` 为假 → 任意 Boss 可提任意 job 账户。"""
    out = _run("""
seedJob('mayor', 10000)
local policeBoss = makePlayer(2, 'cid-police-boss', 'police', true)
local res = callWithdraw(policeBoss, 'mayor', 500)
emit('SUCCESS', tostring(res.success))
emit('MESSAGE', tostring(res.message))
emit('CASH', policeBoss.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('mayor'))
emit('ACCOUNT_DB', dbBalance('mayor'))
""")
    _denied(out)
    assert out["CASH"] == "0", out
    assert out["ACCOUNT_MEMORY"] == "10000", out
    assert out["ACCOUNT_DB"] == "10000", out


# ══════════════════════════════════════════════════════════════════
# 2. shared / gang 授权
# ══════════════════════════════════════════════════════════════════


def test_shared_non_member_withdraw_is_denied():
    """旧代码只判断 job/gang，shared 账户完全不校验成员。"""
    out = _run("""
makePlayer(90, 'cid-owner', 'unemployed', false)
seedShared(90, 'family', 10000, { 'cid-member' })
local outsider = makePlayer(3, 'cid-outsider', 'police', true)
local res = callWithdraw(outsider, 'family', 500)
emit('SUCCESS', tostring(res.success))
emit('MESSAGE', tostring(res.message))
emit('CASH', outsider.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('family'))
emit('ACCOUNT_DB', dbBalance('family'))
""")
    _denied(out)
    assert out["CASH"] == "0", out
    assert out["ACCOUNT_MEMORY"] == "10000", out
    assert out["ACCOUNT_DB"] == "10000", out


def test_shared_member_withdraw_is_allowed():
    out = _run("""
makePlayer(90, 'cid-owner', 'unemployed', false)
seedShared(90, 'family', 10000, { 'cid-member' })
local member = makePlayer(2, 'cid-member', 'unemployed', false)
local res = callWithdraw(member, 'family', 500)
emit('SUCCESS', tostring(res.success))
emit('CASH', member.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('family'))
""")
    assert out["SUCCESS"] == "true", out
    assert out["CASH"] == "500", out
    assert out["ACCOUNT_MEMORY"] == "9500", out


def test_shared_owner_withdraw_is_allowed():
    out = _run("""
local owner = makePlayer(90, 'cid-owner', 'unemployed', false)
seedShared(90, 'family', 10000, {})
local res = callWithdraw(owner, 'family', 500)
emit('SUCCESS', tostring(res.success))
emit('CASH', owner.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('family'))
""")
    assert out["SUCCESS"] == "true", out
    assert out["CASH"] == "500", out
    assert out["ACCOUNT_MEMORY"] == "9500", out


def test_gang_non_boss_withdraw_is_denied():
    out = _run("""
seedGang('cartel', 10000)
local member = makePlayer(2, 'cid-gang-member', 'unemployed', false, 'cartel', false)
local res = callWithdraw(member, 'cartel', 500)
emit('SUCCESS', tostring(res.success))
emit('MESSAGE', tostring(res.message))
emit('CASH', member.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('cartel'))
""")
    _denied(out)
    assert out["CASH"] == "0", out
    assert out["ACCOUNT_MEMORY"] == "10000", out


def test_gang_boss_withdraw_is_allowed():
    out = _run("""
seedGang('cartel', 10000)
local boss = makePlayer(2, 'cid-gang-boss', 'unemployed', false, 'cartel', true)
local res = callWithdraw(boss, 'cartel', 500)
emit('SUCCESS', tostring(res.success))
emit('CASH', boss.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('cartel'))
""")
    assert out["SUCCESS"] == "true", out
    assert out["CASH"] == "500", out
    assert out["ACCOUNT_MEMORY"] == "9500", out


# ══════════════════════════════════════════════════════════════════
# 3. 存款 / 划拨也必须过同一授权
# ══════════════════════════════════════════════════════════════════


def test_non_boss_deposit_into_job_account_is_denied():
    out = _run("""
seedJob('police', 10000)
local staff = makePlayer(2, 'cid-staff', 'police', false, 'none', false, 1000, 0)
local res = callDeposit(staff, 'police', 500)
emit('SUCCESS', tostring(res.success))
emit('MESSAGE', tostring(res.message))
emit('CASH', staff.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('police'))
""")
    _denied(out)
    assert out["CASH"] == "1000", out
    assert out["ACCOUNT_MEMORY"] == "10000", out


def test_shared_member_deposit_is_allowed():
    out = _run("""
makePlayer(90, 'cid-owner', 'unemployed', false)
seedShared(90, 'family', 10000, { 'cid-member' })
local member = makePlayer(2, 'cid-member', 'unemployed', false, 'none', false, 1000, 0)
local res = callDeposit(member, 'family', 500)
emit('SUCCESS', tostring(res.success))
emit('CASH', member.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('family'))
""")
    assert out["SUCCESS"] == "true", out
    assert out["CASH"] == "500", out
    assert out["ACCOUNT_MEMORY"] == "10500", out


def test_internal_transfer_from_job_account_requires_boss():
    out = _run("""
seedJob('police', 10000)
local staff = makePlayer(2, 'cid-staff', 'police', false)
local res = callInternal(staff, 'police', 'checking', 500)
emit('SUCCESS', tostring(res.success))
emit('MESSAGE', tostring(res.message))
emit('BANK', staff.PlayerData.money.bank)
emit('ACCOUNT_MEMORY', memBalance('police'))
""")
    _denied(out)
    assert out["BANK"] == "0", out
    assert out["ACCOUNT_MEMORY"] == "10000", out


def test_internal_transfer_into_job_account_requires_access():
    out = _run("""
seedJob('police', 10000)
local staff = makePlayer(2, 'cid-staff', 'police', false, 'none', false, 0, 1000)
local res = callInternal(staff, 'checking', 'police', 500)
emit('SUCCESS', tostring(res.success))
emit('MESSAGE', tostring(res.message))
emit('BANK', staff.PlayerData.money.bank)
emit('ACCOUNT_MEMORY', memBalance('police'))
""")
    _denied(out)
    assert out["BANK"] == "1000", out
    assert out["ACCOUNT_MEMORY"] == "10000", out


def test_internal_transfer_boss_account_to_checking_is_allowed():
    out = _run("""
seedJob('police', 10000)
local boss = makePlayer(2, 'cid-boss', 'police', true)
local res = callInternal(boss, 'police', 'checking', 500)
emit('SUCCESS', tostring(res.success))
emit('BANK', boss.PlayerData.money.bank)
emit('ACCOUNT_MEMORY', memBalance('police'))
""")
    assert out["SUCCESS"] == "true", out
    assert out["BANK"] == "500", out
    assert out["ACCOUNT_MEMORY"] == "9500", out


def test_internal_transfer_between_accounts_requires_access_to_both():
    out = _run("""
seedJob('police', 10000)
seedJob('mayor', 10000)
local policeBoss = makePlayer(2, 'cid-police-boss', 'police', true)
local res = callInternal(policeBoss, 'police', 'mayor', 500)
emit('SUCCESS', tostring(res.success))
emit('MESSAGE', tostring(res.message))
emit('FROM_MEMORY', memBalance('police'))
emit('TO_MEMORY', memBalance('mayor'))
""")
    _denied(out)
    assert out["FROM_MEMORY"] == "10000", out
    assert out["TO_MEMORY"] == "10000", out


def test_internal_transfer_between_accessible_accounts_is_allowed():
    """同一个人同时是 police Boss 与 cartel Boss：两边都有权限，必须放行。"""
    out = _run("""
seedJob('police', 10000)
seedGang('cartel', 10000)
local dualBoss = makePlayer(2, 'cid-dual-boss', 'police', true, 'cartel', true)
local res = callInternal(dualBoss, 'police', 'cartel', 500)
emit('SUCCESS', tostring(res.success))
emit('FROM_MEMORY', memBalance('police'))
emit('TO_MEMORY', memBalance('cartel'))
""")
    assert out["SUCCESS"] == "true", out
    assert out["FROM_MEMORY"] == "9500", out
    assert out["TO_MEMORY"] == "10500", out


def test_external_transfer_from_job_account_requires_boss():
    out = _run("""
seedJob('police', 10000)
local target = makePlayer(5, 'cid-target', 'unemployed', false)
local staff = makePlayer(2, 'cid-staff', 'police', false)
local res = callExternal(staff, 'police', 'cid-target', 500)
emit('SUCCESS', tostring(res.success))
emit('MESSAGE', tostring(res.message))
emit('TARGET_BANK', target.PlayerData.money.bank)
emit('ACCOUNT_MEMORY', memBalance('police'))
""")
    _denied(out)
    assert out["TARGET_BANK"] == "0", out
    assert out["ACCOUNT_MEMORY"] == "10000", out


# ══════════════════════════════════════════════════════════════════
# 4. 原子性：扣款失败不产生现金 / 入账失败回滚
# ══════════════════════════════════════════════════════════════════


def test_insufficient_checking_balance_is_rejected():
    out = _run("""
local player = makePlayer(2, 'cid-victim', 'unemployed', false, 'none', false, 0, 100)
local res = callWithdraw(player, 'checking', 1000)
emit('SUCCESS', tostring(res.success))
emit('CASH', player.PlayerData.money.cash)
emit('BANK', player.PlayerData.money.bank)
""")
    assert out["SUCCESS"] == "false", out
    assert out["CASH"] == "0", out
    assert out["BANK"] == "100", out


def test_failed_debit_does_not_create_cash():
    """旧代码丢弃 RemoveMoney 返回值：返回 false 时仍执行 AddMoney('cash')。"""
    out = _run("""
local player = makePlayer(2, 'cid-victim', 'unemployed', false, 'none', false, 0, 1000)
player.failRemove = true
local res = callWithdraw(player, 'checking', 500)
emit('SUCCESS', tostring(res.success))
emit('CASH', player.PlayerData.money.cash)
emit('BANK', player.PlayerData.money.bank)
""")
    assert out["SUCCESS"] == "false", out
    assert out["CASH"] == "0", out
    assert out["BANK"] == "1000", out


def test_account_guard_rejects_db_overdraw():
    """内存缓存余额 10000、库里只有 100：条件 UPDATE 必须拒绝且不能改内存。"""
    out = _run("""
seedJob('police', 10000)
DB.accounts['police'].account_balance = 100
local boss = makePlayer(2, 'cid-boss', 'police', true)
local res = callWithdraw(boss, 'police', 5000)
emit('SUCCESS', tostring(res.success))
emit('CASH', boss.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('police'))
emit('ACCOUNT_DB', dbBalance('police'))
""")
    assert out["SUCCESS"] == "false", out
    assert out["CASH"] == "0", out
    assert out["ACCOUNT_MEMORY"] == "10000", out
    assert out["ACCOUNT_DB"] == "100", out


def test_credit_failure_rolls_back_debited_account_amount():
    """入账抛错 → 已扣的账户余额必须补回，并写 Transfer Rollback 审计。"""
    out = _run("""
seedJob('police', 10000)
local boss = makePlayer(2, 'cid-boss', 'police', true)
boss.failAdd = true
local res = callWithdraw(boss, 'police', 500)
emit('SUCCESS', tostring(res.success))
emit('MESSAGE', tostring(res.message))
emit('CASH', boss.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('police'))
emit('ACCOUNT_DB', dbBalance('police'))
emit('ROLLBACK_AUDIT', auditCount('Transfer Rollback'))
""")
    assert out["SUCCESS"] == "false", out
    assert out["CASH"] == "0", out
    assert out["ACCOUNT_MEMORY"] == "10000", out
    assert out["ACCOUNT_DB"] == "10000", out
    assert int(out["ROLLBACK_AUDIT"]) >= 1, "回滚没有写审计"


def test_deposit_credit_failure_restores_cash():
    """存款入账失败（库更新 0 行）→ 已扣现金必须退回。"""
    out = _run("""
seedJob('police', 10000)
local boss = makePlayer(2, 'cid-boss', 'police', true, 'none', false, 1000, 0)
DB.fail_update = true
local res = callDeposit(boss, 'police', 500)
emit('SUCCESS', tostring(res.success))
emit('CASH', boss.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('police'))
emit('ACCOUNT_DB', dbBalance('police'))
emit('ROLLBACK_AUDIT', auditCount('Transfer Rollback'))
""")
    assert out["SUCCESS"] == "false", out
    assert out["CASH"] == "1000", out
    assert out["ACCOUNT_MEMORY"] == "10000", out
    assert out["ACCOUNT_DB"] == "10000", out
    assert int(out["ROLLBACK_AUDIT"]) >= 1, "回滚没有写审计"


def test_failed_cash_debit_does_not_credit_account():
    """旧代码存款分支丢弃 RemoveMoney('cash') 返回值 → 账户凭空加钱。"""
    out = _run("""
seedJob('police', 10000)
local boss = makePlayer(2, 'cid-boss', 'police', true, 'none', false, 1000, 0)
boss.failRemove = true
local res = callDeposit(boss, 'police', 500)
emit('SUCCESS', tostring(res.success))
emit('CASH', boss.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('police'))
emit('ACCOUNT_DB', dbBalance('police'))
""")
    assert out["SUCCESS"] == "false", out
    assert out["CASH"] == "1000", out
    assert out["ACCOUNT_MEMORY"] == "10000", out
    assert out["ACCOUNT_DB"] == "10000", out


def test_over_limit_withdraw_is_rejected_before_debit():
    """账户侧也必须过 Security.ValidateAmount：5,000,001 不能落账。"""
    out = _run("""
seedJob('police', 10000000)
local boss = makePlayer(2, 'cid-boss', 'police', true)
local res = callWithdraw(boss, 'police', 5000001)
emit('SUCCESS', tostring(res.success))
emit('CASH', boss.PlayerData.money.cash)
emit('ACCOUNT_MEMORY', memBalance('police'))
emit('ACCOUNT_DB', dbBalance('police'))
""")
    assert out["SUCCESS"] == "false", out
    assert out["CASH"] == "0", out
    assert out["ACCOUNT_MEMORY"] == "10000000", out
    assert out["ACCOUNT_DB"] == "10000000", out


def test_amount_validation_fallback_keeps_reject_semantics():
    """跨资源拿不到 SecurityService 时的传输层兜底：超限拒绝、合法金额放行。"""
    out = run_banking("""
seedJob('police', 10000000)
local overBoss = makePlayer(2, 'cid-over-boss', 'police', true)
local over = callWithdraw(overBoss, 'police', 5000001)
emit('OVER_SUCCESS', tostring(over.success))
emit('OVER_MEMORY', memBalance('police'))
local boss = makePlayer(3, 'cid-boss', 'police', true)
local normal = callWithdraw(boss, 'police', 500)
emit('NORMAL_SUCCESS', tostring(normal.success))
emit('NORMAL_MEMORY', memBalance('police'))
""", inject_security=False)
    assert out["OVER_SUCCESS"] == "false", out
    assert out["OVER_MEMORY"] == "10000000", out
    assert out["NORMAL_SUCCESS"] == "true", out
    assert out["NORMAL_MEMORY"] == "9999500", out
