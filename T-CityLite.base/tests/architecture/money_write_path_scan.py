"""扫描「金额写路径」是否仍然收敛 —— 四条静态判据。

为什么需要它：金额校验曾经散落在三个入口（`AddMoney` / `RemoveMoney` / `SetMoney`），
`SetMoney` 有阈值熔断、另外两个没有；`player.lua` 里 `Bus.EconomyService` 缺失时还有一份
直接写表的 fallback。结果是**同一个非法输入在不同路径得到不同答复**（NaN 能进账、
5000001 能进账）。收敛之后，任何"再写一份"的改动都必须让闸门变红。

判据：

1. `PlayerData.money[...]` 的**赋值**只允许出现在 `[qb]/qb-core/server/player.lua`
   （收敛层自己那 6 处）。
2. 单笔阈值 `MONEY_MAX_SINGLE_TRANSACTION` 全仓**只定义一次**。
3 三个写入口的函数体里都必须出现 `ValidateAmount(`。
4. **账户余额表**（`bank_accounts.account_balance` / `org_treasury.balance`）的
   `UPDATE ... SET col = col ± ?` 必须在**同一函数内、写之前**调用统一金额校验
   （`ValidateAmount(` / `validAmount(`）。S6 / #437：qb-banking、custom-phone、
   custom-industry 是真实写点，以前这些目录不在任何资金闸门的扫描范围内。

扫描跑在**去掉注释与字符串**的代码上：`-- PlayerData.money['cash'] = 5` 这种注释不算命中，
而 `print("PlayerData.money[x] = 1")` 也不会。第 4 条反过来要读字符串里的 SQL，但
`ValidateAmount(` 的匹配仍在去字符串后的代码视图上做，避免注释/文案里的调用点骗过闸门。
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import date
from pathlib import Path

import lua_source

BASE = Path(__file__).resolve().parents[2]
RESOURCES = BASE / "resources"

# 只认真正的赋值：`money[x] = ` / `money[x] = money[x] + 1` / `+=`
# 不认比较（`==`）、也不认 `local money = player.PlayerData.money` 这种取引用。
MONEY_ASSIGN = re.compile(r"PlayerData\.money\s*\[[^\]\n]+\]\s*(?:\+|-|\*|/)?=(?!=)")
THRESHOLD_DEF = re.compile(r"MONEY_MAX_SINGLE_TRANSACTION\s*=(?!=)")
# 两个形状都要认：`function EconomyService.AddMoney(` 与 `function self.Functions.AddMoney(`
ENTRY_DEF = re.compile(
    r"function\s+(?:(?:self|EconomyService)(?:\.Functions)?\.)?(AddMoney|RemoveMoney|SetMoney)\s*\("
)
VALIDATOR_CALL = "ValidateAmount("

# 收敛层：只有这个文件允许直接写 money 表
MONEY_OWNER = "[qb]/qb-core/server/player.lua"
# 三个写入口所在文件（player.lua 的 fallback + economy_service 的实现）
ENTRY_FILES = ("[qb]/qb-core/server/player.lua", "[qb]/qb-core/server/services/economy_service.lua")


def strip_noise(source: str) -> str:
    """去注释与字符串，保留行结构。"""
    source = re.sub(r"--\[(=*)\[.*?\]\1\]", lambda m: "\n" * m.group(0).count("\n"), source, flags=re.S)
    source = re.sub(r"--[^\n]*", "", source)
    spans = lua_source.string_spans(source)
    out = []
    index = 0
    for start, end in spans:
        out.append(source[index:start])
        out.append(re.sub(r"[^\n]", " ", source[start:end]))
        index = end
    out.append(source[index:])
    return "".join(out)


def money_assignments(rel: str, source: str) -> list[int]:
    """返回命中行号（1-based）。"""
    code = strip_noise(source)
    lines = code.splitlines()
    return [number for number, line in enumerate(lines, start=1) if MONEY_ASSIGN.search(line)]


def threshold_definitions(rel: str, source: str) -> list[int]:
    code = strip_noise(source)
    return [n for n, line in enumerate(code.splitlines(), start=1) if THRESHOLD_DEF.search(line)]


def entry_bodies(source: str) -> dict[str, str]:
    """按括号配平切出三个写入口的函数体（`function X.Y(...) ... end`）。"""
    code = strip_noise(source)
    bodies: dict[str, str] = {}
    for match in ENTRY_DEF.finditer(code):
        name = match.group(1)
        open_paren = code.find("(", match.start())
        close_paren = lua_source.match_paren(code, open_paren)
        if close_paren is None:
            continue
        # 函数体到**下一个函数定义**（缩进任意）或文件尾 —— 只在「缩进 4 格」处切会把两个相邻的
        # `function EconomyService.X(` 连成一段，于是没校验的函数可能借着下一个函数的 ValidateAmount 通过。
        tail = code[close_paren:]
        next_def = re.search(r"\n[ \t]*function[ \t]", tail)
        bodies[name] = tail[: next_def.start()] if next_def else tail
    return bodies


def iter_lua_files(resources: Path):
    for path in sorted(resources.rglob("*.lua")):
        rel = path.relative_to(resources).as_posix()
        if rel.startswith("archive/"):
            continue
        yield rel, path


def scan_repo(resources: Path = RESOURCES) -> dict:
    assignments: dict[str, list[int]] = {}
    thresholds: dict[str, list[int]] = {}
    entries_with_validator: dict[str, bool] = {}
    for rel, path in iter_lua_files(resources):
        try:
            source = path.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        hits = money_assignments(rel, source)
        if hits:
            assignments[rel] = hits
        defs = threshold_definitions(rel, source)
        if defs:
            thresholds[rel] = defs
        if rel in ENTRY_FILES:
            for name, body in entry_bodies(source).items():
                entries_with_validator[f"{rel}:{name}"] = VALIDATOR_CALL in body
    return {
        "assignments": assignments,
        "thresholds": thresholds,
        "entries": entries_with_validator,
    }


# ══════════════════════════════════════════════════════════════════
# S6 / #437 — 账户余额写点（bank_accounts.account_balance / org_treasury.balance）
# ══════════════════════════════════════════════════════════════════
#
# 为什么单独列这三份文件：`players.money` 已有 owner 闸门，但两套**直接写 SQL** 的
# 账户余额（qb-banking 的 bank_accounts、custom-industry 的 org_treasury）不在
# `query_discipline` / `table_owners` 的资金判据里；custom-phone 不直接写余额，但它
# 是 Player.Functions 与离线 owner 出口的主要调用方，必须一起进入覆盖清单。

BALANCE_KIND_MUTATION = "balance_mutation"   # SET col = col ± ? 或 SET col = ?  → 判据 4
BALANCE_KIND_RESET = "balance_reset"         # SET col = <字面量>（结算清零）→ 只计数
BALANCE_KIND_INSERT = "balance_insert"       # INSERT ... (col) VALUES ... → 只计数
PLAYER_KIND = "player_money"                 # Player.Functions.Add/Remove/SetMoney
OFFLINE_KIND = "offline_credit"              # EconomyAddMoneyOffline

#: 资源 → 真实资金写点文件（相对 resources/）
BALANCE_WRITE_FILES = {
    "qb-banking": "[qb]/qb-banking/server.lua",
    "custom-phone": "[custom]/custom-phone/server/banking.lua",
    "custom-industry": "[custom]/custom-industry/server/treasury.lua",
}
BALANCE_TABLES = ("bank_accounts", "org_treasury", "city_treasury")
BALANCE_COLUMNS = ("account_balance", "balance")

#: 统一金额校验。qb-banking 走 qb-core 的 SecurityService.ValidateAmount，
#: custom-industry 走本资源的 validAmount()（同一拒绝语义：非数字/NaN/非正/超上限）。
VALIDATOR_CALLS = ("ValidateAmount(", "validAmount(")

UPDATE_SQL = re.compile(
    r"\bUPDATE\s+[`\"']?(?P<table>[A-Za-z_]\w*)[`\"']?\s+SET\b"
    r"(?P<set>.*?)(?:\bWHERE\b|;|$)",
    re.I | re.S,
)
BALANCE_ASSIGN = re.compile(r"\b(account_balance|balance)\s*=\s*([^,]+)", re.I)
INSERT_SQL = re.compile(
    r"\bINSERT(?:\s+IGNORE)?\s+INTO\s+[`\"']?(?P<table>[A-Za-z_]\w*)[`\"']?\s*"
    r"\((?P<cols>[^)]*)\)",
    re.I | re.S,
)
PLAYER_MONEY_CALL = re.compile(r"\.Functions\.(AddMoney|RemoveMoney|SetMoney)\s*\(")
OFFLINE_CREDIT_CALL = re.compile(r"\bEconomyAddMoneyOffline\s*\(")
FUNCTION_DEF = re.compile(
    r"^[ \t]*(?:local[ \t]+)?function(?:[ \t]+([A-Za-z_][\w.:]*))?[ \t]*\(",
    re.M,
)
LONG_LITERAL = re.compile(r"^\[(=*)\[(.*)\]\1\]$", re.S)

#: 规则看不清但确实安全的写点。它是债务登记，不是静音键：过期 / 失效都会让闸门红。
BALANCE_WRITE_ALLOWLIST = (
    {
        "id": "industry-treasury-compensate",
        "resource": "custom-industry",
        "file": "[custom]/custom-industry/server/treasury.lua",
        "function": "compensate",
        "column": "balance",
        "reason": (
            "compensate() 只把 apply() 已经过 validAmount() 的 delta 减回去，"
            "自身没有外部输入；同一函数内没有再校验一次属于纵深防御缺口，"
            "不是可被玩家触发的绕过。"
        ),
        "owner": "custom-industry",
        "expires": "2027-03-31",
    },
)
REQUIRED_ALLOWLIST_FIELDS = ("id", "resource", "file", "function", "column", "reason", "owner", "expires")


@dataclass(frozen=True)
class MoneyWriteSite:
    resource: str
    path: Path
    line: int
    kind: str
    table: str | None = None
    column: str | None = None
    detail: str = ""

    @property
    def where(self) -> str:
        try:
            return f"{self.path.relative_to(RESOURCES).as_posix()}:{self.line}"
        except ValueError:
            return f"{self.path.as_posix()}:{self.line}"


@dataclass(frozen=True)
class BalanceViolation:
    site: MoneyWriteSite
    function: str | None

    @property
    def where(self) -> str:
        return f"{self.site.where} [{self.function or '<top-level>'}]"


def _literal_content(raw: str) -> str:
    long_match = LONG_LITERAL.match(raw)
    if long_match:
        return long_match.group(2)
    if len(raw) >= 2 and raw[0] in "'\"" and raw[-1] == raw[0]:
        return raw[1:-1]
    return raw


def iter_sql_literals(source: str):
    """产出 ``(offset, sql_text)``：注释抹掉，相邻的 ``'a' .. 'b'`` 拼成一条。

    只用于读 SQL；判定 ``ValidateAmount(`` 时仍回到去字符串的代码视图。
    """
    masked = lua_source.blank_noise(source, keep_strings=True)
    groups: list[tuple[int, int, list[str]]] = []
    for start, end in lua_source.string_spans(masked):
        content = _literal_content(masked[start:end])
        if groups:
            prev_start, prev_end, parts = groups[-1]
            if re.fullmatch(r"\s*\.\.\s*", masked[prev_end:start]):
                parts.append(content)
                groups[-1] = (prev_start, end, parts)
                continue
        groups.append((start, end, [content]))
    for start, _, parts in groups:
        yield start, " ".join(part.strip() for part in parts)


def _balance_kind(column: str, rhs: str) -> str:
    """增量 / 参数绝对值 → mutation；纯字面量（结算清零）→ reset。"""
    compact = " ".join(rhs.split())
    if re.fullmatch(r"\?", compact):
        return BALANCE_KIND_MUTATION
    if re.fullmatch(rf"{re.escape(column)}\s*[+\-]\s*\?", compact, re.I):
        return BALANCE_KIND_MUTATION
    if re.fullmatch(r"[+-]?\d+(?:\.\d+)?", compact):
        return BALANCE_KIND_RESET
    # 认不出的表达式按最严格处理：它也可能是金额写。
    return BALANCE_KIND_MUTATION


def balance_sites(resource: str, path: Path, source: str) -> list[MoneyWriteSite]:
    """列出文件里所有账户余额 SQL 写点（含 INSERT / 清零，供覆盖统计）。"""
    sites: list[MoneyWriteSite] = []
    for offset, sql in iter_sql_literals(source):
        base_line = lua_source.line_of(source, offset)
        for match in UPDATE_SQL.finditer(sql):
            table = match.group("table").lower()
            if table not in BALANCE_TABLES:
                continue
            set_clause = match.group("set")
            for assign in BALANCE_ASSIGN.finditer(set_clause):
                column = assign.group(1).lower()
                line = base_line + sql[: match.start("set")].count("\n") \
                    + set_clause[: assign.start()].count("\n")
                sites.append(MoneyWriteSite(
                    resource=resource,
                    path=path,
                    line=line,
                    kind=_balance_kind(column, assign.group(2)),
                    table=table,
                    column=column,
                    detail=" ".join(match.group(0).split())[:160],
                ))
        for match in INSERT_SQL.finditer(sql):
            table = match.group("table").lower()
            if table not in BALANCE_TABLES:
                continue
            columns = [item.strip().strip("`\"'").lower() for item in match.group("cols").split(",")]
            for column in BALANCE_COLUMNS:
                if column in columns:
                    line = base_line + sql[: match.start()].count("\n")
                    sites.append(MoneyWriteSite(
                        resource=resource,
                        path=path,
                        line=line,
                        kind=BALANCE_KIND_INSERT,
                        table=table,
                        column=column,
                        detail=" ".join(match.group(0).split())[:160],
                    ))
                    break
    sites.sort(key=lambda site: (site.line, site.kind, site.table or "", site.column or ""))
    return sites


def money_call_sites(resource: str, path: Path, source: str) -> list[MoneyWriteSite]:
    """代码视图（去注释/字符串）里的资金调用点：玩家 money API + 离线 owner 出口。"""
    code = lua_source.blank_noise(source)
    sites: list[MoneyWriteSite] = []
    for match in PLAYER_MONEY_CALL.finditer(code):
        sites.append(MoneyWriteSite(
            resource=resource,
            path=path,
            line=lua_source.line_of(code, match.start()),
            kind=PLAYER_KIND,
            detail=f"Player.Functions.{match.group(1)}",
        ))
    for match in OFFLINE_CREDIT_CALL.finditer(code):
        sites.append(MoneyWriteSite(
            resource=resource,
            path=path,
            line=lua_source.line_of(code, match.start()),
            kind=OFFLINE_KIND,
            detail="EconomyAddMoneyOffline",
        ))
    return sites


def money_write_inventory(resources: Path = RESOURCES) -> dict[str, list[MoneyWriteSite]]:
    """按资源列出所有真实资金写点（SQL 余额写 + 玩家 money 调用 + 离线入账）。"""
    inventory: dict[str, list[MoneyWriteSite]] = {}
    for resource, relative in BALANCE_WRITE_FILES.items():
        path = resources / relative
        if not path.is_file():
            continue
        source = path.read_text(encoding="utf-8", errors="ignore")
        sites = balance_sites(resource, path, source) + money_call_sites(resource, path, source)
        sites.sort(key=lambda site: (site.line, site.kind))
        inventory[resource] = sites
    return inventory


def _offset_of_line(source: str, line: int) -> int:
    offset = 0
    for _ in range(max(line - 1, 0)):
        newline = source.find("\n", offset)
        if newline < 0:
            return len(source)
        offset = newline + 1
    return offset


BLOCK_TOKENS = re.compile(r"\b(function|if|do|repeat|end|until)\b")


def _block_end(code: str, start: int) -> int:
    """从 ``function`` 起点做块配平，返回函数 ``end`` 之后的位置。

    Lua 的块开词只数 ``function`` / ``if`` / ``do`` / ``repeat``：``for … do`` 与
    ``while … do`` 的 do 就是那一个开词，``elseif`` / ``else`` 不开块。字符串与注释
    已被 ``blank_noise`` 抹掉，所以文案里的 ``end`` 不会被当关键字。
    """
    depth = 0
    for match in BLOCK_TOKENS.finditer(code, start):
        word = match.group(1)
        if word in ("function", "if", "do", "repeat"):
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                return match.end()
    return len(code)


def function_before(code: str, line: int) -> tuple[str | None, int, int]:
    """返回**包含** ``line`` 的最近函数 ``(名字, 起点, 终点)``。

    不在任何函数里时返回 ``(None, 行偏移, 行偏移)`` —— 顶层写点没有「同一函数」，
    判据 4 一律不放行。
    """
    offset = _offset_of_line(code, line)
    latest: tuple[str | None, int, int] = (None, offset, offset)
    for match in FUNCTION_DEF.finditer(code):
        if match.start() > offset:
            break
        end = _block_end(code, match.start())
        if end > offset:
            latest = (match.group(1), match.start(), end)
    return latest


def _validated_before(code: str, line: int) -> tuple[bool, str | None]:
    name, start, _ = function_before(code, line)
    body_before = code[start: _offset_of_line(code, line)]
    return any(call in body_before for call in VALIDATOR_CALLS), name


def _resource_relative(path: Path) -> str:
    try:
        return path.relative_to(RESOURCES).as_posix()
    except ValueError:
        return path.as_posix()


def _allowlist_problems(entries, used: set[str] | None = None) -> list[str]:
    problems: list[str] = []
    today = date.today()
    for entry in entries:
        missing = [field for field in REQUIRED_ALLOWLIST_FIELDS if not entry.get(field)]
        if missing:
            problems.append(f"{entry.get('id', '?')}: missing fields {missing}")
            continue
        try:
            expires = date.fromisoformat(entry["expires"])
        except ValueError:
            problems.append(f"{entry['id']}: invalid expires {entry['expires']!r}")
            continue
        if expires < today:
            problems.append(f"{entry['id']}: expired on {expires.isoformat()} (today {today})")
        if used is not None and entry["id"] not in used:
            problems.append(f"{entry['id']}: allowlist entry matches no violation (delete it)")
    return problems


def judge_balance_writes(
    targets: list[tuple[str, Path]] | None = None,
) -> tuple[list[BalanceViolation], int, list[str]]:
    """判据 4：账户余额的增量写必须「同一函数内、写之前」调过统一金额校验。

    返回 ``(违规, 被 allowlist 接住的写点数量, allowlist 问题)``。``targets`` 为
    ``None`` 时扫仓库真实写点并校验 allowlist 的过期/失效；传入样例列表时只跑样例，
    不影响 allowlist 状态。
    """
    check_allowlist = targets is None
    if targets is None:
        targets = [
            (resource, RESOURCES / relative)
            for resource, relative in BALANCE_WRITE_FILES.items()
        ]
    used: set[str] | None = set() if check_allowlist else None
    violations: list[BalanceViolation] = []
    allowlisted = 0
    for resource, path in targets:
        if not path.is_file():
            continue
        source = path.read_text(encoding="utf-8", errors="ignore")
        code = lua_source.blank_noise(source)
        for site in balance_sites(resource, path, source):
            if site.kind != BALANCE_KIND_MUTATION:
                continue
            validated, function = _validated_before(code, site.line)
            if validated:
                continue
            matched = None
            for entry in BALANCE_WRITE_ALLOWLIST:
                if (entry.get("resource"), entry.get("function"), entry.get("column")) != (
                        resource, function, site.column):
                    continue
                if entry.get("file") != _resource_relative(path):
                    continue
                matched = entry
                break
            if matched is None:
                violations.append(BalanceViolation(site=site, function=function))
            else:
                allowlisted += 1
                if used is not None:
                    used.add(matched["id"])
    problems = _allowlist_problems(BALANCE_WRITE_ALLOWLIST, used) if check_allowlist else []
    return violations, allowlisted, problems
