"""S4 / #435 — 手机银行与线下柜台统一规则。

跑的是**真实源码**：qb-core 的 ``bank_rules_service.lua`` / ``ledger_service.lua`` /
``core-framework/rate_limit.lua``，以及 custom-phone / qb-banking 的真实回调。
假 MySQL 覆盖两种形状：

* ``table``（真机 oxmysql 的可调用 table）→ ``Ledger.RecordPair`` 的 ``dbFn`` 看不见它，
  BankRules 必须走同形状兜底；
* ``function``（S2 单测形状）→ RecordPair 主路径。

覆盖：
* 手机/柜台同一笔转账 → 两行 ``bank:out`` + ``bank:in``，形状逐字段一致；
* 冷却：2 秒内第二次被拒（两端一致）；
* 日限额：配置 1000，手机与柜台同一行为；qb-banking config 推送确实送达；
* 单笔上限 / 每日笔数；
* 同 ref 重放 → ``duplicate_ref``，余额只动一次；
* 离线收款走 phone_number 索引列并写 ledger；
* bank_statements 不再在交易回调里 await；
* 反向注入：删手机侧冷却 → 冷却用例红；删日限额判断 → 日限额用例红；
  删 ref 预占 → 幂等用例红。
"""

from __future__ import annotations

from pathlib import Path

from bank_rules_harness import (
    BANKING_SERVER,
    BANK_RULES,
    PHONE_BANKING,
    QB_CORE,
    RESOURCES,
    run_lua,
)

BASE = Path(__file__).resolve().parents[3]
QB_CORE_MANIFEST = QB_CORE / "fxmanifest.lua"
BANKING_CONFIG = RESOURCES / "[qb]" / "qb-banking" / "config.lua"


def _run(body: str, **kwargs) -> dict[str, str]:
    out = run_lua(body, **kwargs)
    assert "handler_error" not in out.values(), out
    return out


RULES_STEADY = """
configure({ maxPerTransfer = 100000, dailyLimit = 5000, useDailyLimit = true,
            cooldownSeconds = 0, maxPerDay = 0 })
"""


# ══════════════════════════════════════════════════════════════════
# 1. 同形状：手机 vs 柜台，两条 MySQL 后端形状
# ══════════════════════════════════════════════════════════════════

PHONE_TRANSFER_BODY = RULES_STEADY + """
makePlayer(1, 'cid-a', '111', 10000)
makePlayer(2, 'cid-b', '222', 0)
local res = callPhoneTransfer(1, '222', 500, 'rent', nil)
emit('SUCCESS', tostring(res.success))
emit('CODE', tostring(res.code))
emit('ROWS', #DB.ledger)
emit('SHAPE1', ledgerShape(1))
emit('SHAPE2', ledgerShape(2))
emit('REF1', ledgerRef(1))
emit('REF2', ledgerRef(2))
emit('FROM_BANK', Players[1].PlayerData.money.bank)
emit('TO_BANK', Players[2].PlayerData.money.bank)
"""

COUNTER_TRANSFER_BODY = RULES_STEADY + """
makePlayer(1, 'cid-a', '111', 10000)
makePlayer(2, 'cid-b', '222', 0)
local res = callExternal(Players[1], 'checking', 'cid-b', 500, nil)
emit('SUCCESS', tostring(res.success))
emit('CODE', tostring(res.code))
emit('ROWS', #DB.ledger)
emit('SHAPE1', ledgerShape(1))
emit('SHAPE2', ledgerShape(2))
emit('REF1', ledgerRef(1))
emit('REF2', ledgerRef(2))
emit('FROM_BANK', Players[1].PlayerData.money.bank)
emit('TO_BANK', Players[2].PlayerData.money.bank)
"""


def _assert_transfer_pair(out: dict[str, str]) -> None:
    assert out["SUCCESS"] == "true", out
    assert out["ROWS"] == "2", out
    assert out["SHAPE1"] == "bank|out|500|:out|1|qb-core", out
    assert out["SHAPE2"] == "bank|in|500|:in|1|qb-core", out
    assert out["REF1"].endswith(":out"), out
    assert out["REF2"].endswith(":in"), out
    assert out["REF1"][:-4] == out["REF2"][:-3], out
    assert out["FROM_BANK"] == "9500", out
    assert out["TO_BANK"] == "500", out


def test_phone_and_counter_write_the_same_pair_shape_on_live_mysql():
    """真机 oxmysql 形状（可调用 table）→ 走 BankRules 的兜底两行。"""
    phone = _run(PHONE_TRANSFER_BODY, target="phone", mysql_shape="table")
    counter = _run(COUNTER_TRANSFER_BODY, target="counter", mysql_shape="table")
    _assert_transfer_pair(phone)
    _assert_transfer_pair(counter)
    for key in ("SHAPE1", "SHAPE2"):
        assert phone[key] == counter[key], (phone, counter)


def test_transfer_record_passes_both_citizenids_to_record_pair():
    """主路径是 `Ledger.RecordPair`，只有兜底才走 `writePairDirect`。

    真机 2026-11-29 复现：只修兜底 → 生产主路径仍写 NULL（探针证明 `writePairDirect` 根本没跑）。
    所以两侧归属必须在 `RecordPair` 的 opts 里给。
    """
    source = BASE.joinpath(
        "resources/[qb]/qb-core/server/services/bank_rules_service.lua"
    ).read_text(encoding="utf-8", errors="ignore")
    assert "from_citizenid = fromCitizenId" in source
    assert "to_citizenid = toCitizenId" in source


def test_transfer_pair_rows_carry_both_citizenids():
    """成对两行必须各带归属：out 行=付款人、in 行=收款人（PR #457）。

    两行都写 NULL 时，玩家用 `Recent(citizenid)` 查自己的流水**看不到自己的转账** ——
    真机 2026-11-28 复现过（`economy_ledger` 里两条 `citizenid` 均为 NULL）。
    """
    source = BASE.joinpath(
        "resources/[qb]/qb-core/server/services/bank_rules_service.lua"
    ).read_text(encoding="utf-8", errors="ignore")
    assert "('bank', ?, NULL, ?, 'out'" in source, "out 行必须绑定付款人 citizenid"
    assert "('bank', ?, NULL, ?, 'in'" in source, "in 行必须绑定收款人 citizenid"
    assert "('bank', NULL, NULL" not in source, "不允许再出现 citizenid=NULL 的成对行"
    assert "local fromCid = truncateUtf8(fromCitizenId, 11)" in source
    assert "local toCid = truncateUtf8(toCitizenId, 11)" in source


def test_record_pair_main_path_has_the_same_shape_as_the_fallback():
    """S2 单测形状（function）→ RecordPair 主路径；形状必须与兜底一致。"""
    phone = _run(PHONE_TRANSFER_BODY, target="phone", mysql_shape="function")
    counter = _run(COUNTER_TRANSFER_BODY, target="counter", mysql_shape="function")
    _assert_transfer_pair(phone)
    _assert_transfer_pair(counter)
    for key in ("SHAPE1", "SHAPE2"):
        assert phone[key] == counter[key], (phone, counter)


# ══════════════════════════════════════════════════════════════════
# 2. 冷却：同一玩家 2 秒内第二次被拒（两端一致）
# ══════════════════════════════════════════════════════════════════

PHONE_COOLDOWN_BODY = """
configure({ maxPerTransfer = 100000, dailyLimit = 100000, useDailyLimit = true,
            cooldownSeconds = 2, maxPerDay = 0 })
setNow(1000000)
makePlayer(1, 'cid-a', '111', 10000)
makePlayer(2, 'cid-b', '222', 0)
local first = callPhoneTransfer(1, '222', 500, 'rent', nil)
advance(1000)
local second = callPhoneTransfer(1, '222', 500, 'rent', nil)
emit('FIRST', tostring(first.success))
emit('SECOND', tostring(second.success))
emit('SECOND_CODE', tostring(second.code))
emit('BANK', Players[1].PlayerData.money.bank)
emit('ROWS', #DB.ledger)
"""

COUNTER_COOLDOWN_BODY = """
configure({ maxPerTransfer = 100000, dailyLimit = 100000, useDailyLimit = true,
            cooldownSeconds = 2, maxPerDay = 0 })
setNow(1000000)
makePlayer(1, 'cid-a', '111', 10000)
makePlayer(2, 'cid-b', '222', 0)
local first = callExternal(Players[1], 'checking', 'cid-b', 500, nil)
advance(1000)
local second = callExternal(Players[1], 'checking', 'cid-b', 500, nil)
emit('FIRST', tostring(first.success))
emit('SECOND', tostring(second.success))
emit('SECOND_CODE', tostring(second.code))
emit('BANK', Players[1].PlayerData.money.bank)
emit('ROWS', #DB.ledger)
"""


def test_phone_cooldown_rejects_second_transfer_within_two_seconds():
    out = _run(PHONE_COOLDOWN_BODY, target="phone")
    assert out["FIRST"] == "true", out
    assert out["SECOND"] == "false", out
    assert out["SECOND_CODE"] == "cooldown", out
    assert out["BANK"] == "9500", out
    assert out["ROWS"] == "2", out


def test_counter_cooldown_matches_phone():
    out = _run(COUNTER_COOLDOWN_BODY, target="counter")
    assert out["FIRST"] == "true", out
    assert out["SECOND"] == "false", out
    assert out["SECOND_CODE"] == "cooldown", out
    assert out["BANK"] == "9500", out
    assert out["ROWS"] == "2", out


# ══════════════════════════════════════════════════════════════════
# 3. 日限额：配置 1000，手机与柜台同一行为
# ══════════════════════════════════════════════════════════════════

DAILY_LIMIT_RULES = """
configure({ maxPerTransfer = 100000, dailyLimit = 1000, useDailyLimit = true,
            cooldownSeconds = 0, maxPerDay = 0 })
"""

PHONE_DAILY_BODY = DAILY_LIMIT_RULES + """
makePlayer(1, 'cid-a', '111', 10000)
makePlayer(2, 'cid-b', '222', 0)
local first = callPhoneTransfer(1, '222', 600, 'a', nil)
local second = callPhoneTransfer(1, '222', 600, 'b', nil)
emit('FIRST', tostring(first.success))
emit('SECOND', tostring(second.success))
emit('SECOND_CODE', tostring(second.code))
emit('BANK', Players[1].PlayerData.money.bank)
emit('TO_BANK', Players[2].PlayerData.money.bank)
emit('ROWS', #DB.ledger)
"""

COUNTER_DAILY_BODY = DAILY_LIMIT_RULES + """
makePlayer(1, 'cid-a', '111', 10000)
makePlayer(2, 'cid-b', '222', 0)
local first = callExternal(Players[1], 'checking', 'cid-b', 600, nil)
local second = callExternal(Players[1], 'checking', 'cid-b', 600, nil)
emit('FIRST', tostring(first.success))
emit('SECOND', tostring(second.success))
emit('SECOND_CODE', tostring(second.code))
emit('BANK', Players[1].PlayerData.money.bank)
emit('TO_BANK', Players[2].PlayerData.money.bank)
emit('ROWS', #DB.ledger)
"""


def _assert_daily_limit(out: dict[str, str]) -> None:
    assert out["FIRST"] == "true", out
    assert out["SECOND"] == "false", out
    assert out["SECOND_CODE"] == "daily_limit_exceeded", out
    assert out["BANK"] == "9400", out
    assert out["TO_BANK"] == "600", out
    assert out["ROWS"] == "2", out


def test_daily_limit_is_shared_and_config_driven_on_phone():
    _assert_daily_limit(_run(PHONE_DAILY_BODY, target="phone"))


def test_daily_limit_is_shared_and_config_driven_on_counter():
    _assert_daily_limit(_run(COUNTER_DAILY_BODY, target="counter"))


def test_qb_banking_config_pushes_daily_limit_into_bank_rules():
    """qb-banking/config.lua 的 dailyLimit 真的被推送到唯一判定里。"""
    out = _run("""
emit('BEFORE', BankRules.GetConfig().dailyLimit)
Config.dailyLimit = 1000
Config.cooldownSeconds = 0
runAllThreads()
emit('AFTER', BankRules.GetConfig().dailyLimit)
emit('COOLDOWN', BankRules.GetConfig().cooldownSeconds)
""", target="counter", run_threads=True)
    assert out["BEFORE"] == "5000", out
    assert out["AFTER"] == "1000", out
    assert out["COOLDOWN"] == "0", out


# ══════════════════════════════════════════════════════════════════
# 4. 单笔上限 / 每日笔数
# ══════════════════════════════════════════════════════════════════

SINGLE_LIMIT_RULES = """
configure({ maxPerTransfer = 1000, dailyLimit = 100000, useDailyLimit = true,
            cooldownSeconds = 0, maxPerDay = 0 })
"""


def test_single_transfer_limit_is_enforced_on_both_sides():
    phone = _run(SINGLE_LIMIT_RULES + """
makePlayer(1, 'cid-a', '111', 10000)
makePlayer(2, 'cid-b', '222', 0)
local res = callPhoneTransfer(1, '222', 1001, 'too much', nil)
emit('SUCCESS', tostring(res.success))
emit('CODE', tostring(res.code))
emit('BANK', Players[1].PlayerData.money.bank)
emit('ROWS', #DB.ledger)
""", target="phone")
    counter = _run(SINGLE_LIMIT_RULES + """
makePlayer(1, 'cid-a', '111', 10000)
makePlayer(2, 'cid-b', '222', 0)
local res = callExternal(Players[1], 'checking', 'cid-b', 1001, nil)
emit('SUCCESS', tostring(res.success))
emit('CODE', tostring(res.code))
emit('BANK', Players[1].PlayerData.money.bank)
emit('ROWS', #DB.ledger)
""", target="counter")
    for out in (phone, counter):
        assert out["SUCCESS"] == "false", out
        assert out["CODE"] == "amount_over_transfer_limit", out
        assert out["BANK"] == "10000", out
        assert out["ROWS"] == "0", out


def test_max_per_day_counts_transfers():
    out = _run("""
configure({ maxPerTransfer = 100000, dailyLimit = 100000, useDailyLimit = true,
            cooldownSeconds = 0, maxPerDay = 1 })
makePlayer(1, 'cid-a', '111', 10000)
makePlayer(2, 'cid-b', '222', 0)
local first = callPhoneTransfer(1, '222', 100, 'a', nil)
local second = callPhoneTransfer(1, '222', 100, 'b', nil)
emit('FIRST', tostring(first.success))
emit('SECOND', tostring(second.success))
emit('SECOND_CODE', tostring(second.code))
emit('BANK', Players[1].PlayerData.money.bank)
""", target="phone")
    assert out["FIRST"] == "true", out
    assert out["SECOND"] == "false", out
    assert out["SECOND_CODE"] == "daily_count_exceeded", out
    assert out["BANK"] == "9900", out


# ══════════════════════════════════════════════════════════════════
# 5. 同 ref 重放：duplicate_ref，余额只动一次
# ══════════════════════════════════════════════════════════════════

PHONE_REPLAY_BODY = """
configure({ maxPerTransfer = 100000, dailyLimit = 100000, useDailyLimit = true,
            cooldownSeconds = 0, maxPerDay = 0 })
makePlayer(1, 'cid-a', '111', 10000)
makePlayer(2, 'cid-b', '222', 0)
local first = callPhoneTransfer(1, '222', 500, 'rent', 'idem-1')
local second = callPhoneTransfer(1, '222', 500, 'rent', 'idem-1')
emit('FIRST', tostring(first.success))
emit('SECOND', tostring(second.success))
emit('SECOND_CODE', tostring(second.code))
emit('BANK', Players[1].PlayerData.money.bank)
emit('TO_BANK', Players[2].PlayerData.money.bank)
emit('ROWS', #DB.ledger)
emit('REF1', ledgerRef(1))
"""

COUNTER_REPLAY_BODY = """
configure({ maxPerTransfer = 100000, dailyLimit = 100000, useDailyLimit = true,
            cooldownSeconds = 0, maxPerDay = 0 })
makePlayer(1, 'cid-a', '111', 10000)
makePlayer(2, 'cid-b', '222', 0)
local first = callExternal(Players[1], 'checking', 'cid-b', 500, 'idem-1')
local second = callExternal(Players[1], 'checking', 'cid-b', 500, 'idem-1')
emit('FIRST', tostring(first.success))
emit('SECOND', tostring(second.success))
emit('SECOND_CODE', tostring(second.code))
emit('BANK', Players[1].PlayerData.money.bank)
emit('TO_BANK', Players[2].PlayerData.money.bank)
emit('ROWS', #DB.ledger)
emit('REF1', ledgerRef(1))
"""


def _assert_replay(out: dict[str, str]) -> None:
    assert out["FIRST"] == "true", out
    assert out["SECOND"] == "false", out
    assert out["SECOND_CODE"] == "duplicate_ref", out
    assert out["BANK"] == "9500", out
    assert out["TO_BANK"] == "500", out
    assert out["ROWS"] == "2", out


def test_phone_same_ref_replay_moves_money_once():
    _assert_replay(_run(PHONE_REPLAY_BODY, target="phone"))


def test_counter_same_ref_replay_moves_money_once():
    _assert_replay(_run(COUNTER_REPLAY_BODY, target="counter"))


# ══════════════════════════════════════════════════════════════════
# 6. 离线收款：phone_number 索引列 + 同样写 ledger
# ══════════════════════════════════════════════════════════════════

def test_offline_recipient_uses_indexed_phone_column_and_writes_ledger():
    out = _run("""
configure({ maxPerTransfer = 100000, dailyLimit = 100000, useDailyLimit = true,
            cooldownSeconds = 0, maxPerDay = 0 })
makePlayer(1, 'cid-a', '111', 10000)
seedOfflinePlayer('cid-off', '333', 'Off', 'Line', 0)
local res = callPhoneTransfer(1, '333', 250, 'offline rent', nil)
emit('SUCCESS', tostring(res.success))
emit('ROWS', #DB.ledger)
emit('SHAPE1', ledgerShape(1))
emit('SHAPE2', ledgerShape(2))
emit('OFFLINE_COUNT', #DB.offline_credits)
emit('OFFLINE_CID', DB.offline_credits[1] and DB.offline_credits[1].citizenid or 'nil')
emit('BANK', Players[1].PlayerData.money.bank)
""", target="phone")
    assert out["SUCCESS"] == "true", out
    assert out["ROWS"] == "2", out
    assert out["SHAPE1"] == "bank|out|250|:out|1|qb-core", out
    assert out["SHAPE2"] == "bank|in|250|:in|1|qb-core", out
    assert out["OFFLINE_COUNT"] == "1", out
    assert out["OFFLINE_CID"] == "cid-off", out
    assert out["BANK"] == "9750", out


# ══════════════════════════════════════════════════════════════════
# 7. bank_statements：交易回调不再 await
# ══════════════════════════════════════════════════════════════════

def test_bank_statements_are_not_awaited_in_the_money_callback():
    out = _run("""
makePlayer(1, 'cid-a', '111', 1000)
local res = callWithdraw(Players[1], 'checking', 200)
emit('SUCCESS', tostring(res.success))
emit('STATEMENT_AWAITS', DB.statement_awaits)
emit('STATEMENT_ROWS', #DB.statements)
emit('CASH', Players[1].PlayerData.money.cash)
emit('BANK', Players[1].PlayerData.money.bank)
""", target="counter", run_threads=True)
    assert out["SUCCESS"] == "true", out
    assert out["STATEMENT_AWAITS"] == "0", out
    assert out["STATEMENT_ROWS"] == "1", out
    assert out["CASH"] == "200", out
    assert out["BANK"] == "800", out


# ══════════════════════════════════════════════════════════════════
# 8. 反向注入：用例确实钉住了冷却 / 日限额 / ref 预占
# ══════════════════════════════════════════════════════════════════

def test_reverse_removing_phone_cooldown_turns_the_cooldown_case_red():
    source = PHONE_BANKING.read_text(encoding="utf-8")
    marker = """        local rulesOk, ruleErr = canTransfer(source, amount)
        if not rulesOk then
            releaseTransferRef(ref)
            return cb({ success = false, code = ruleErr, message = ruleMessage(ruleErr) })
        end"""
    assert marker in source, "注入点变了：手机在线分支的 CanTransfer 调用找不到"
    mutated = source.replace(
        marker,
        "        local rulesOk, ruleErr = true, nil -- injected: phone cooldown removed",
        1,
    )
    out = _run(PHONE_COOLDOWN_BODY, target="phone", phone_source=mutated)
    # 原用例断言第二次被拒；删掉检查后第二笔会成功 —— 用例因此变红。
    assert out["FIRST"] == "true", out
    assert out["SECOND"] == "true", out
    assert out["BANK"] == "9000", out
    assert out["ROWS"] == "4", out


def test_reverse_single_limit_only_turns_the_daily_limit_case_red():
    source = BANK_RULES.read_text(encoding="utf-8")
    marker = """        if rules.useDailyLimit ~= false and dailyLimit > 0
            and usage.amount + value > dailyLimit then
            return false, 'daily_limit_exceeded'
        end"""
    assert marker in source, "注入点变了：CanTransfer 的日限额判断找不到"
    mutated = source.replace(marker, "        -- injected: daily limit removed", 1)
    out = _run(PHONE_DAILY_BODY, target="phone", bank_rules_source=mutated)
    # 原用例断言第二笔 daily_limit_exceeded；删掉判断后两笔都成功 —— 用例因此变红。
    assert out["FIRST"] == "true", out
    assert out["SECOND"] == "true", out
    assert out["BANK"] == "8800", out
    assert out["ROWS"] == "4", out


def test_reverse_removing_ref_claim_breaks_idempotency():
    source = BANK_RULES.read_text(encoding="utf-8")
    marker = """    if claimedRefs[ref] then
        return false, 'duplicate_ref'
    end"""
    assert marker in source, "注入点变了：ClaimTransferRef 的重复判断找不到"
    mutated = source.replace(marker, "    -- injected: ref claim removed", 1)
    out = _run(PHONE_REPLAY_BODY, target="phone", bank_rules_source=mutated)
    # 原用例断言第二笔 duplicate_ref 且余额只动一次；不占位后两笔都扣钱。
    # ledger 层的 UNIQUE(ref) 仍会拒掉第二对重复行（跨进程兜底），
    # 但钱已经动了 —— 这正是"预占必须在动钱之前"的反证。
    assert out["FIRST"] == "true", out
    assert out["SECOND"] == "true", out
    assert out["BANK"] == "9000", out
    assert out["ROWS"] == "2", out


# ══════════════════════════════════════════════════════════════════
# 9. 静态契约：不允许回退到本地常量 / 旧查询 / await 插流水
# ══════════════════════════════════════════════════════════════════

def test_phone_has_no_hardcoded_transfer_limit_or_legacy_lookup():
    source = PHONE_BANKING.read_text(encoding="utf-8")
    assert "100000" not in source, "手机侧又出现了硬编码单笔上限"
    assert "JSON_EXTRACT" not in source and "LIKE" not in source
    assert "phone_number = ?" in source, "离线查询没走 phone_number 虚拟列"
    assert "LIMIT 1" in source
    assert "RegisterNetEvent" not in source, "本片不允许新增 net event"


def test_qb_banking_calls_the_shared_rules_from_all_money_callbacks():
    source = BANKING_SERVER.read_text(encoding="utf-8")
    assert source.count("CheckBankRules(") >= 8, "有资金回调没有接共享规则"
    assert "exports['qb-core']:BankRulesCanTransfer(" in source
    assert "Config.dailyLimit" in source, "dailyLimit 没有读者"
    assert "BankRulesConfigure" in source
    # 旧实现：本地冷却表 / 交易回调里 await 插 bank_statements
    assert "CheckBankRateLimit" not in source
    assert "MySQL.insert.await(\n        'INSERT INTO bank_statements" not in source
    assert "MySQL.insert.await,\n        'INSERT INTO bank_statements" not in source


def test_bank_rules_is_registered_and_owns_the_four_knobs():
    manifest = QB_CORE_MANIFEST.read_text(encoding="utf-8")
    assert "server/services/bank_rules_service.lua" in manifest
    source = BANK_RULES.read_text(encoding="utf-8")
    for knob in ("maxPerTransfer", "dailyLimit", "cooldownSeconds", "maxPerDay"):
        assert knob in source, f"BankRules 缺配置项 {knob}"
    assert "function BankRules.CanTransfer(Player, account, amount, opts)" in source
    assert "RecordPair('bank', 'bank'" in source
    assert "RateLimitCooldown" in source, "冷却没有委派给 core-framework owner"


def test_phone_and_counter_share_the_same_rule_export():
    phone = PHONE_BANKING.read_text(encoding="utf-8")
    counter = BANKING_SERVER.read_text(encoding="utf-8")
    for source in (phone, counter):
        assert "exports['qb-core']:BankRulesCanTransfer(" in source
    # qb-banking 的参数来源仍然是 config.lua，而不是另一份写死的数字
    config = BANKING_CONFIG.read_text(encoding="utf-8")
    assert "maxPerTransfer = 100000" in config
    assert "dailyLimit = 5000" in config


def test_counter_is_reading_its_config_not_a_second_copy():
    source = BANKING_SERVER.read_text(encoding="utf-8")
    assert "Config.maxPerTransfer" in source
    assert "Config.cooldownSeconds" in source
    assert "Config.maxPerDay" in source
