"""P1-5 二期闸门：金额写路径是否仍然收敛（四条判据 + 反向形状）。

跑在**去掉注释与字符串**的代码上（`-- PlayerData.money[x] = 5` 不算命中，
`print("PlayerData.money[x] = 1")` 也不算）—— 这条闸门上一轮吃过亏：纯文本匹配把
注释里的一句话算成写路径。

S6 / #437 新增第 4 条：qb-banking / custom-phone / custom-industry 的真实资金写点
必须被看见；`UPDATE ... SET account_balance|balance = ... ± ?` 必须在同一函数内、
写之前调用统一金额校验。`compensate()` 是唯一登记在案的例外（见扫描器的 allowlist）。
"""

from __future__ import annotations

import money_write_path_scan as scan

OWNER = scan.MONEY_OWNER


# ══════════════════════════════════════════════════════════════════
# 1. 直接写 money 表只允许在收敛层
# ══════════════════════════════════════════════════════════════════


def test_money_table_is_written_only_by_the_convergence_layer():
    report = scan.scan_repo()
    foreign = {path: lines for path, lines in report["assignments"].items() if path != OWNER}
    assert not foreign, (
        "以下文件绕过收敛层直接写 PlayerData.money（走 Player.Functions.AddMoney/RemoveMoney/SetMoney）："
        f"{foreign}"
    )
    # 反向保护：收敛层一处都不写说明扫描器坏了（或写路径被搬走却没登记）
    assert report["assignments"].get(OWNER), "收敛层里找不到任何 money 赋值，扫描器可能失效"


# ══════════════════════════════════════════════════════════════════
# 2. 单笔阈值只定义一次
# ══════════════════════════════════════════════════════════════════


def test_single_transaction_threshold_is_defined_exactly_once():
    report = scan.scan_repo()
    sites = [(path, lines) for path, lines in report["thresholds"].items()]
    total = sum(len(lines) for _, lines in sites)
    assert total == 1, f"MONEY_MAX_SINGLE_TRANSACTION 应当只定义一次，实际 {total} 处：{sites}"


# ══════════════════════════════════════════════════════════════════
# 3. 三个写入口都接同一条校验
# ══════════════════════════════════════════════════════════════════


def test_every_money_entry_calls_the_shared_validator():
    report = scan.scan_repo()
    entries = report["entries"]
    expected = {
        f"{path}:{name}"
        for path in scan.ENTRY_FILES
        for name in ("AddMoney", "RemoveMoney", "SetMoney")
    }
    missing = sorted(name for name in expected if not entries.get(name))
    assert not missing, f"这些写入口没有调用 ValidateAmount：{missing}"


# ══════════════════════════════════════════════════════════════════
# 反向形状：注入错误写法，每条判据都必须红
# ══════════════════════════════════════════════════════════════════

BAD_ASSIGN = """
local function give(player, amount)
    player.PlayerData.money['cash'] = amount
end
"""

GOOD_ASSIGN = """
local function give(player, amount)
    player.Functions.AddMoney('cash', amount)
end
"""

BAD_THRESHOLD_TWICE = """
SecurityService.MONEY_MAX_SINGLE_TRANSACTION = 5000000
OtherService.MONEY_MAX_SINGLE_TRANSACTION = 1000000
"""

BAD_ENTRY = """
function EconomyService.AddMoney(citizenid, moneytype, amount, reason)
    local player = getPlayerByCitizenId(citizenid)
    money[moneytype] = money[moneytype] + amount
    return true
end
"""

GOOD_ENTRY = """
function EconomyService.AddMoney(citizenid, moneytype, amount, reason)
    local ok, cleaned = Security.ValidateAmount(amount, { allowZero = false })
    if not ok then return false end
    return true
end
"""


def test_reverse_foreign_assignment_is_flagged():
    other = "[custom]/custom-shop/server/main.lua"
    assert scan.money_assignments(other, BAD_ASSIGN), "注入的跨资源写表没被识别出来"
    assert not scan.money_assignments("[qb]/qb-core/server/player.lua", GOOD_ASSIGN), (
        "走 Player.Functions 的正常写法被判成了直接写表"
    )


def test_reverse_comment_and_string_are_not_flagged():
    """注释/字符串里的同样文本不算命中 —— 这条是上一轮踩过的坑。"""
    source = """
-- player.PlayerData.money['cash'] = 5   ← 注释
local msg = "player.PlayerData.money['cash'] = 5"
"""
    assert not scan.money_assignments("[custom]/x/server/main.lua", source)


def test_reverse_second_threshold_definition_is_flagged():
    assert len(scan.threshold_definitions("[qb]/qb-core/x.lua", BAD_THRESHOLD_TWICE)) == 2


def test_reverse_entry_without_validator_is_flagged():
    bodies = scan.entry_bodies(BAD_ENTRY)
    assert "AddMoney" in bodies, "切不出函数体，后面所有判据都是假的"
    assert scan.VALIDATOR_CALL not in bodies["AddMoney"]

    good = scan.entry_bodies(GOOD_ENTRY)
    assert scan.VALIDATOR_CALL in good["AddMoney"], "正常写法没被识别成调用校验"


# ══════════════════════════════════════════════════════════════════
# 4. 账户余额写点必须先在同一个函数里过金额校验（S6 / #437）
# ══════════════════════════════════════════════════════════════════

BAD_BALANCE_WRITE = """\
local function Give(accountName, amount)
    MySQL.update.await(
        'UPDATE bank_accounts SET account_balance = account_balance + ? WHERE account_name = ?',
        { amount, accountName })
end
"""

GOOD_BALANCE_WRITE = """\
local function Give(accountName, amount)
    local ok, cleaned = ValidateAmount(amount, { allowZero = false })
    if not ok then return false end
    MySQL.update.await(
        'UPDATE bank_accounts SET account_balance = account_balance + ? WHERE account_name = ?',
        { cleaned, accountName })
end
"""

LATE_VALIDATOR = """\
local function Give(accountName, amount)
    MySQL.update.await(
        'UPDATE bank_accounts SET account_balance = account_balance + ? WHERE account_name = ?',
        { amount, accountName })
    ValidateAmount(amount, { allowZero = false })
end
"""

COMMENTED_VALIDATOR = """\
local function Give(accountName, amount)
    -- ValidateAmount(amount, { allowZero = false })
    MySQL.update.await(
        'UPDATE bank_accounts SET account_balance = account_balance + ? WHERE account_name = ?',
        { amount, accountName })
end
"""

TOP_LEVEL_AFTER_VALIDATOR = """\
local function Validate(amount)
    return ValidateAmount(amount, { allowZero = false })
end
MySQL.update.await(
    'UPDATE bank_accounts SET account_balance = account_balance + ? WHERE account_name = ?',
    { amount, accountName })
"""


def _lua(tmp_path, name, body):
    path = tmp_path / name
    path.write_text(body, encoding="utf-8")
    return path


def test_reverse_balance_write_needs_a_validator_before_it_in_the_same_function(tmp_path):
    bad = _lua(tmp_path, "bad.lua", BAD_BALANCE_WRITE)
    sites = scan.balance_sites("qb-banking", bad, BAD_BALANCE_WRITE)
    assert [(site.kind, site.column) for site in sites] == [
        (scan.BALANCE_KIND_MUTATION, "account_balance")
    ], "没认出 UPDATE account_balance 的增量写"

    violations, allowlisted, problems = scan.judge_balance_writes([("qb-banking", bad)])
    assert [violation.site.line for violation in violations] == [3], "没校验的写点必须被拒"
    assert allowlisted == 0 and problems == []

    good = _lua(tmp_path, "good.lua", GOOD_BALANCE_WRITE)
    assert scan.judge_balance_writes([("qb-banking", good)])[0] == [], "合规样例应为绿"

    late = _lua(tmp_path, "late.lua", LATE_VALIDATOR)
    assert scan.judge_balance_writes([("qb-banking", late)])[0], "写之后才校验不算先过校验"

    commented = _lua(tmp_path, "commented.lua", COMMENTED_VALIDATOR)
    assert scan.judge_balance_writes([("qb-banking", commented)])[0], "注释里的 ValidateAmount 不算调用"

    top_level = _lua(tmp_path, "top_level.lua", TOP_LEVEL_AFTER_VALIDATOR)
    assert scan.judge_balance_writes([("qb-banking", top_level)])[0], (
        "顶层写点不能借用上一个函数的 ValidateAmount（不在任何函数里 = 不满足「同一函数」）"
    )


def test_balance_writes_without_validation_rejects_real_and_injected_sites(tmp_path):
    """覆盖 + 判据一起证明：三个资源都被扫到，仓库真实写点全绿，注入裸写立刻红。"""
    inventory = scan.money_write_inventory()
    for resource in scan.BALANCE_WRITE_FILES:
        assert inventory.get(resource), f"{resource} 没有被扫描到任何资金写点"
    kinds = {
        (resource, site.kind)
        for resource, sites in inventory.items()
        for site in sites
    }
    assert ("qb-banking", scan.BALANCE_KIND_MUTATION) in kinds
    assert ("custom-industry", scan.BALANCE_KIND_MUTATION) in kinds
    assert ("custom-phone", scan.PLAYER_KIND) in kinds
    assert ("custom-phone", scan.OFFLINE_KIND) in kinds

    for resource, sites in inventory.items():
        counts = {}
        for site in sites:
            counts[site.kind] = counts.get(site.kind, 0) + 1
        print(f"money-write inventory {resource}: {len(sites)} sites {sorted(counts.items())}")

    violations, allowlisted, problems = scan.judge_balance_writes()
    detail = [
        f"{violation.where} {violation.site.table}.{violation.site.column}"
        for violation in violations
    ]
    assert not problems, "\n".join(problems)
    assert not detail, "同一函数内没有先过金额校验的余额写点：\n" + "\n".join(detail)
    assert allowlisted == len(scan.BALANCE_WRITE_ALLOWLIST), (
        f"allowlist 应该是 {len(scan.BALANCE_WRITE_ALLOWLIST)} 条被用到的例外，"
        f"实际 {allowlisted} 条（多/少都说明清单和代码脱节）"
    )

    # 注入：与 qb-banking/server.lua:334 同形状，但删掉 ValidateAmount。
    injected = _lua(tmp_path, "server.lua", BAD_BALANCE_WRITE)
    injected_violations, _, _ = scan.judge_balance_writes([("qb-banking", injected)])
    assert injected_violations, "直接改 account_balance 而不过校验的样例没被拦住"
