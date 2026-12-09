"""S3（#541）—— core-identity：组织实体与多归属。

分四层：

* 运行时探针（fixtures/identity_org_probe.lua）：真加载 `config.lua`、
  `config/orgs.lua`、`server/identity.lua`、`server/org.lua` 的纯函数部分，
  并真读 `custom-career/configs.lua` 逐条对比种子。覆盖 job/gang → org 匹配、
  `metadata.identity.orgs` 投影、成员状态机与确定性 ref。
* 迁移 / 资源静态契约：两张表的唯一键与 `active_primary` 生成列、只
  `CREATE TABLE IF NOT EXISTS`、manifest 顺序、Bus 三个新方法、事件监听、
  启动回填、控制台限定命令。
* 读者行为：用桩加载真实的 `custom-storage/server/main.lua` 与
  `custom-industry/server/access.lua`，证明 identity 命中时放行、未命中/调用
  失败时回退 legacy 且**不把 identity 的 deny 当硬拒绝**。
* 反向注入：删掉迁移唯一键 / 删一个 org 种子 / 把读者改成 identity deny
  直接拒绝，三种注入都必须红（前两种在内存/临时副本里跑，读者注入同时作为
  正式用例保留）。

D12 写的是「21 个组织」；2026-12-08 实测 `custom-career/configs.lua` 是
19 个 job 组织 + 6 个帮派组织 = 25 条，其中 19 个 job 组织覆盖 21 个 job 名
（lscustoms 有 mechanic / mechanic2 / mechanic3）。测试按实际配置锁死
「25 条组织 / 21 个 job 名 / 6 个帮派」，防止种子继续漂移。
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

import pytest

BASE = Path(__file__).resolve().parents[3]
REPO = BASE.parent
RESOURCE = BASE / "resources" / "[system]" / "core-identity"
ORGS_CONFIG = RESOURCE / "config" / "orgs.lua"
ORG_SERVER = RESOURCE / "server" / "org.lua"
ORG_COMMANDS = RESOURCE / "server" / "org_commands.lua"
MAIN = RESOURCE / "server" / "main.lua"
MIGRATION = BASE / "migrations" / "v4.11_identity_org.sql"
FIXTURE = BASE / "tests" / "fixtures" / "tcity_schema.sql"
CAREER_CONFIG = BASE / "resources" / "[custom]" / "custom-career" / "configs.lua"
STORAGE_MAIN = BASE / "resources" / "[custom]" / "custom-storage" / "server" / "main.lua"
STORAGE_CONFIG = BASE / "resources" / "[custom]" / "custom-storage" / "config.lua"
INDUSTRY_ACCESS = BASE / "resources" / "[custom]" / "custom-industry" / "server" / "access.lua"
INDUSTRY_CONFIG = BASE / "resources" / "[custom]" / "custom-industry" / "config.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "identity_org_probe.lua"

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_probe import (  # noqa: E402
    assert_probe_ok,
    failed_names,
    parse_probe,
    prepare_mutant,
    run_probe_process,
    write_mutant_file,
)

ORG_TABLES = ("identity_org", "identity_org_member")
IDENTITY_EXPORT = "service_identity_GetOrgMembership"


# ---------------------------------------------------------------------------
# 运行时探针
# ---------------------------------------------------------------------------

@pytest.fixture(scope="module")
def probe_data() -> dict:
    proc = run_probe_process(PROBE, RESOURCE, CAREER_CONFIG)
    return assert_probe_ok(proc, "core-identity org 纯函数探针")


REQUIRED_PROBE_CASES = {
    "seed_org_count",
    "seed_job_name_count",
    "seed_gang_count",
    "seed_job_mapping_is_unique",
    "seed_lspd_job_name",
    "seed_courthouse_job_name",
    "seed_pillbox_job_name",
    "seed_lscustoms_keeps_three_jobs",
    "seed_matches_career_config",
    "match_job_police_is_lspd",
    "match_job_mechanic2_is_lscustoms",
    "match_job_unknown_is_nil",
    "match_job_unemployed_is_nil",
    "match_job_nil_is_safe",
    "match_gang_cartel_is_cartel",
    "match_gang_none_is_nil",
    "match_gang_nil_is_safe",
    "projection_orgs_primary_first",
    "projection_orgs_fields",
    "projection_orgs_filters_non_active",
    "projection_orgs_empty_safe",
    "projection_orgs_nil_safe",
    "projection_orgs_ignores_broken_rows",
    "transition_nil_current_inserts",
    "transition_active_to_left_sets_left_at",
    "transition_left_to_active_same_ref_is_rejected",
    "transition_left_to_active_new_ref_reactivates",
    "transition_same_active_is_noop",
    "transition_rank_or_primary_change_updates",
    "transition_suspended_to_active_is_rejected",
    "transition_nil_desired_is_rejected",
    "member_ref_is_deterministic",
    "member_ref_changes_with_generation",
}


def test_probe_cases_are_all_green(probe_data):
    assert probe_data["ok"] is True and probe_data["failed"] == 0
    names = {row["name"] for row in probe_data["results"]}
    assert REQUIRED_PROBE_CASES <= names, (
        f"探针缺少用例：{sorted(REQUIRED_PROBE_CASES - names)}"
    )


# ---------------------------------------------------------------------------
# 迁移契约（含反向校验）
# ---------------------------------------------------------------------------

def table_block(sql: str, table: str) -> str | None:
    match = re.search(
        rf"CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+`{table}`\s*\((.*?)\)\s*ENGINE\s*=",
        sql,
        re.I | re.S,
    )
    return match.group(1) if match else None


def org_migration_problems(sql: str) -> list[str]:
    """返回 v4.11 迁移违反 S3 契约的地方（空 = 通过）。纯函数，供反向校验调用。"""
    problems: list[str] = []

    for table in ORG_TABLES:
        if table_block(sql, table) is None:
            problems.append(f"缺少 CREATE TABLE IF NOT EXISTS `{table}`")

    org = table_block(sql, "identity_org")
    if org is not None:
        if not re.search(r"PRIMARY\s+KEY\s*\(\s*`org_id`\s*\)", org, re.I):
            problems.append("identity_org 缺少 org_id 主键")
        for column in ("job_name", "gang_name"):
            if not re.search(
                rf"UNIQUE\s+KEY\s+`?\w+`?\s*\(\s*`{column}`\s*\)", org, re.I
            ):
                problems.append(f"identity_org.{column} 没有 UNIQUE 键（映射可能重号）")

    member = table_block(sql, "identity_org_member")
    if member is not None:
        if not re.search(r"UNIQUE\s+KEY\s+`?\w+`?\s*\(\s*`ref`\s*\)", member, re.I):
            problems.append("identity_org_member.ref 没有 UNIQUE 键（幂等 ref 无法兜底）")
        if not re.search(
            r"`active_primary`[^\n]*GENERATED\s+ALWAYS\s+AS[^\n]*"
            r"IF\s*\([^\n]*status[^\n]*active[^\n]*is_primary[^\n]*NULL[^\n]*\)"
            r"[^\n]*STORED",
            member,
            re.I,
        ):
            problems.append("identity_org_member.active_primary 不是 STORED 生成列")
        if not re.search(
            r"UNIQUE\s+KEY\s+`?\w+`?\s*\(\s*`citizenid`\s*,\s*`active_primary`\s*\)",
            member,
            re.I,
        ):
            problems.append("identity_org_member 缺少 (citizenid, active_primary) 唯一键")
        if not re.search(
            r"UNIQUE\s+KEY\s+`?\w+`?\s*\(\s*`org_id`\s*,\s*`citizenid`\s*\)",
            member,
            re.I,
        ):
            problems.append("identity_org_member 缺少 (org_id, citizenid) 唯一键")
        if not re.search(
            r"\bKEY\s+`?\w+`?\s*\(\s*`citizenid`\s*\)", member, re.I
        ):
            problems.append("identity_org_member 缺少 citizenid 索引")

    if re.search(r"\bDROP\s+(?:TABLE|DATABASE)\b", sql, re.I):
        problems.append("迁移包含 DROP：S3 只增不删")
    if re.search(r"\bALTER\s+TABLE\b", sql, re.I):
        problems.append("迁移包含 ALTER TABLE：S3 不改现有表")
    for match in re.finditer(r"\bCREATE\s+TABLE\s+(?!IF\s+NOT\s+EXISTS\b)", sql, re.I):
        problems.append(f"非幂等 CREATE TABLE：{match.group(0)!r}")
    for match in re.finditer(r"\bINSERT\s+(?:IGNORE\s+)?INTO\b.*?;", sql, re.I | re.S):
        statement = match.group(0)
        if "IGNORE" not in statement.upper().split("INTO", 1)[0] and (
            "ON DUPLICATE KEY UPDATE" not in statement.upper()
        ):
            problems.append("回填 INSERT 既不 IGNORE 也没有 ON DUPLICATE KEY UPDATE")

    return problems


def test_org_migration_contract():
    assert MIGRATION.is_file(), f"缺少迁移 {MIGRATION}"
    problems = org_migration_problems(MIGRATION.read_text(encoding="utf-8"))
    assert not problems, "v4.11 迁移违反 S3 契约：\n" + "\n".join(problems)


def test_reverse_migration_checker_detects_missing_active_primary_unique():
    """删掉主职唯一键后检查器必须报错（证明不是真空闸门）。"""
    original = MIGRATION.read_text(encoding="utf-8")
    target = "UNIQUE KEY `uq_member_primary` (`citizenid`, `active_primary`)"
    assert target in original, "迁移里没有主职唯一键，反向校验失去意义"
    mutated = original.replace(target, "KEY `uq_member_primary` (`citizenid`, `active_primary`)")
    problems = org_migration_problems(mutated)
    assert any("active_primary" in problem for problem in problems), (
        "删掉主职唯一键后检查器仍然全绿：" + repr(problems)
    )


def test_fixture_has_org_tables():
    fixture = FIXTURE.read_text(encoding="utf-8")
    for table in ORG_TABLES:
        assert re.search(
            rf"CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+`{table}`", fixture, re.I
        ), f"fixture 缺少 {table}"


# ---------------------------------------------------------------------------
# 反向注入：删一个 org 种子 → 种子一致性用例必须红
# ---------------------------------------------------------------------------

def test_probe_reverse_injection_missing_seed(tmp_path):
    root = prepare_mutant(
        tmp_path,
        [
            (RESOURCE / "config.lua", "config.lua"),
            (ORGS_CONFIG, "config/orgs.lua"),
            (RESOURCE / "server" / "identity.lua", "server/identity.lua"),
            (ORG_SERVER, "server/org.lua"),
        ],
        mutate_src=ORGS_CONFIG,
        mutate_relative="config/orgs.lua",
        old="org_id = 'courthouse'",
        new="org_id = 'courthouse_x'",
    )
    proc = run_probe_process(PROBE, root, CAREER_CONFIG)
    data = parse_probe(proc)
    assert data["ok"] is False, "删掉 courthouse 种子后探针仍然全绿"
    assert "seed_matches_career_config" in failed_names(data), (
        "种子一致性用例没有拦住漂移：" + json.dumps(failed_names(data), ensure_ascii=False)
    )


# ---------------------------------------------------------------------------
# 资源边界：Bus / 事件 / 启动回填 / 命令
# ---------------------------------------------------------------------------

def test_org_service_is_registered_on_the_bus():
    text = MAIN.read_text(encoding="utf-8")
    assert re.search(r"Bus\.RegisterService\(\s*'identity'", text), (
        "main.lua 没有注册 Bus.Identity"
    )
    for method in ("GetOrgMembership =", "ListMemberships =", "SyncMember ="):
        assert method in text, f"Bus.Identity 没有注册 {method.split('=')[0].strip()}"


def test_main_listens_to_job_and_gang_updates():
    text = MAIN.read_text(encoding="utf-8")
    for event in ("QBCore:Server:OnJobUpdate", "QBCore:Server:OnGangUpdate"):
        assert event in text, f"main.lua 没有监听 {event}"


def test_main_runs_org_backfill_on_startup():
    text = MAIN.read_text(encoding="utf-8")
    assert "IdentityOrg.BackfillOrgs()" in text, "启动没有回填 identity_org 种子"
    assert "IdentityOrg.BackfillMembers()" in text, "启动没有回填玩家成员行"


def test_org_resource_does_not_write_job_or_gang():
    hits = []
    for path in sorted(RESOURCE.rglob("*.lua")):
        text = path.read_text(encoding="utf-8")
        if re.search(r"\.SetJob\s*\(|\.SetGang\s*\(|\bSetJob\s*\(|\bSetGang\s*\(", text):
            hits.append(path.relative_to(REPO).as_posix())
    assert not hits, f"S3 不接管 job/gang 写入：{hits}"


def test_org_commands_are_console_only():
    text = ORG_COMMANDS.read_text(encoding="utf-8")
    for command in ("identity_org_add", "identity_org_remove", "identity_org_list"):
        assert f"RegisterCommand('{command}'" in text, f"缺少命令 {command}"
    assert text.count("source ~= 0") >= 3, "org 命令必须限制控制台（source=0）"


def test_org_lua_runtime_layer_is_guarded_for_the_probe():
    text = ORG_SERVER.read_text(encoding="utf-8")
    assert re.search(r"type\s*\(\s*MySQL\s*\)\s*[=~]=\s*'table'", text), (
        "server/org.lua 的 DB 服务层必须有运行时守卫，否则 lua5.4 探针无法加载"
    )


# ---------------------------------------------------------------------------
# 读者行为：真实加载 custom-storage / custom-industry
# ---------------------------------------------------------------------------

STORAGE_HARNESS = r"""
local SOURCE = arg[1]
local CONFIG = arg[2]
local SCENARIO = arg[3]

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = { name = name, ok = ok and true or false, detail = tostring(detail or '') }
end

local player = {
    PlayerData = {
        source = 5,
        job = { name = 'police', grade = { level = 2 } },
        gang = { name = 'none', grade = { level = 0 } },
    },
}
local QBCore = {
    Functions = {
        GetPlayer = function(src) if src == 5 then return player end return nil end,
        HasPermission = function() return false end,
    },
    Commands = { Add = function() end },
}
exports = setmetatable({}, { __index = function(_, name)
    if name == 'qb-core' then
        return { GetCoreObject = function() return QBCore end }
    end
    if name == 'core-identity' then
        return { service_identity_GetOrgMembership = function(_, source, orgId)
            if SCENARIO == 'identity_error' then error('service unavailable') end
            if SCENARIO == 'identity_hit' then
                return { member = true, rank = 'Captain', level = 4, post = 'police', is_primary = true }
            end
            return { member = false, rank = nil, level = 0 }
        end }
    end
    return {}
end })
Bus = { RegisterService = function() end }
TriggerClientEvent = function() end
RegisterCommand = function() end
RegisterNetEvent = function() end
AddEventHandler = function() end
GetConvar = function(_, default) return default end
MySQL = { ready = function() end }

assert(loadfile(CONFIG))()
assert(loadfile(SOURCE))()
assert(type(OrgStorage) == 'table', 'custom-storage main.lua 没有导出 OrgStorage')

if SCENARIO == 'identity_hit' then
    player.PlayerData.job = { name = 'mechanic', grade = { level = 0 } }
    local ok = OrgStorage.CanAccess(5, 'lspd')
    check('identity_hit_grants_even_when_legacy_says_no', ok == true, tostring(ok))
elseif SCENARIO == 'identity_miss' then
    player.PlayerData.job = { name = 'police', grade = { level = 2 } }
    local ok = OrgStorage.CanAccess(5, 'lspd')
    check('identity_miss_falls_back_to_legacy_allow', ok == true, tostring(ok))
    player.PlayerData.job = { name = 'mechanic', grade = { level = 0 } }
    local denied = OrgStorage.CanAccess(5, 'lspd')
    check('legacy_deny_still_denies', denied == false, tostring(denied))
elseif SCENARIO == 'identity_error' then
    player.PlayerData.job = { name = 'police', grade = { level = 2 } }
    local ok = OrgStorage.CanAccess(5, 'lspd')
    check('identity_error_falls_back_to_legacy_allow', ok == true, tostring(ok))
else
    error('unknown scenario ' .. tostring(SCENARIO))
end

local failures = 0
local encoded = {}
for _, row in ipairs(results) do
    if not row.ok then failures = failures + 1 end
    encoded[#encoded + 1] = ('{"name":%q,"ok":%s,"detail":%q}'):format(
        row.name, row.ok and 'true' or 'false', row.detail)
end
io.write(('{"ok":%s,"failed":%d,"results":[%s]}\n'):format(
    failures == 0 and 'true' or 'false', failures, table.concat(encoded, ',')))
os.exit(failures == 0 and 0 or 1)
"""

INDUSTRY_HARNESS = r"""
local SOURCE = arg[1]
local CONFIG = arg[2]
local SCENARIO = arg[3]

local results = {}
local function check(name, ok, detail)
    results[#results + 1] = { name = name, ok = ok and true or false, detail = tostring(detail or '') }
end

GetConvar = function(_, default) return default end
Config = {}
exports = setmetatable({}, { __index = function(_, name)
    if name == 'core-identity' then
        return { service_identity_GetOrgMembership = function(_, source, orgId)
            if SCENARIO == 'identity_error' then error('service unavailable') end
            if SCENARIO == 'identity_hit' then
                return { member = true, rank = 'Foreman', level = 3, post = 'miner', is_primary = true }
            end
            return { member = false, rank = nil, level = 0 }
        end }
    end
    return {}
end })

assert(loadfile(CONFIG))()
assert(loadfile(SOURCE))()
assert(type(IndustryAccess) == 'table', 'custom-industry access.lua 没有导出 IndustryAccess')

local player = {
    PlayerData = {
        source = 7,
        job = { name = 'miner', grade = { level = 4 } },
        gang = { name = 'none', grade = { level = 0 } },
    },
}

if SCENARIO == 'identity_hit' then
    player.PlayerData.job = { name = 'mechanic', grade = { level = 1 } }
    local member, level = IndustryAccess.OrgMembership(player, 'mining_co')
    check('industry_identity_hit_returns_identity_level',
        member == true and level == 3,
        ('member=%s level=%s'):format(tostring(member), tostring(level)))
elseif SCENARIO == 'identity_miss' then
    -- S5（#543，Q3=A）：mining_co 以 identity 的回答为准，identity 说不是成员
    -- 就不能靠 job=miner 拿回访问权。
    local member, level = IndustryAccess.OrgMembership(player, 'mining_co')
    check('industry_org_identity_miss_denies_even_for_miner_job',
        member == false and level == 0,
        ('member=%s level=%s'):format(tostring(member), tostring(level)))
    player.PlayerData.job = { name = 'taxi', grade = { level = 4 } }
    local denied = IndustryAccess.OrgMembership(player, 'mining_co')
    check('industry_legacy_deny_still_denies', denied == false, tostring(denied))
elseif SCENARIO == 'identity_error' then
    -- identity 服务不可用（未启动/重启中）没有可信回答，保留 S3 的 legacy 回退。
    local member, level = IndustryAccess.OrgMembership(player, 'mining_co')
    check('industry_identity_error_falls_back_to_legacy',
        member == true and level == 4,
        ('member=%s level=%s'):format(tostring(member), tostring(level)))
elseif SCENARIO == 'cartel_identity_miss' then
    -- cartel 保持 gang 兼容：identity 未命中时仍按 gang 回退。
    player.PlayerData.job = { name = 'unemployed', grade = { level = 0 } }
    player.PlayerData.gang = { name = 'cartel', grade = { level = 4 } }
    local member, level = IndustryAccess.OrgMembership(player, 'cartel')
    check('industry_cartel_identity_miss_falls_back_to_gang',
        member == true and level == 4,
        ('member=%s level=%s'):format(tostring(member), tostring(level)))
else
    error('unknown scenario ' .. tostring(SCENARIO))
end

local failures = 0
local encoded = {}
for _, row in ipairs(results) do
    if not row.ok then failures = failures + 1 end
    encoded[#encoded + 1] = ('{"name":%q,"ok":%s,"detail":%q}'):format(
        row.name, row.ok and 'true' or 'false', row.detail)
end
io.write(('{"ok":%s,"failed":%d,"results":[%s]}\n'):format(
    failures == 0 and 'true' or 'false', failures, table.concat(encoded, ',')))
os.exit(failures == 0 and 0 or 1)
"""


def _run_harness(tmp_path, name, text, source, config, scenario):
    harness = tmp_path / f"{name}_{scenario}.lua"
    harness.write_text(text, encoding="utf-8")
    proc = run_probe_process(harness, source, config, scenario)
    return assert_probe_ok(proc, f"{name} 读者探针（{scenario}）")


@pytest.mark.parametrize("scenario", ["identity_hit", "identity_miss", "identity_error"])
def test_storage_can_access_prefers_identity_and_falls_back(tmp_path, scenario):
    _run_harness(
        tmp_path, "storage", STORAGE_HARNESS, STORAGE_MAIN, STORAGE_CONFIG, scenario
    )


@pytest.mark.parametrize(
    "scenario",
    ["identity_hit", "identity_miss", "identity_error", "cartel_identity_miss"],
)
def test_industry_org_membership_prefers_identity_and_falls_back(tmp_path, scenario):
    _run_harness(
        tmp_path, "industry", INDUSTRY_HARNESS, INDUSTRY_ACCESS, INDUSTRY_CONFIG, scenario
    )


def test_storage_reverse_injection_identity_deny_breaks_legacy(tmp_path):
    """把 storage 改成「identity deny 直接拒绝」后，legacy 允许用例必须红。"""
    old = (
        "    if identityOk and type(identityMembership) == 'table' "
        "and identityMembership.member == true then\n"
        "        return true, nil\n"
        "    end"
    )
    new = (
        "    if identityOk and type(identityMembership) == 'table' then\n"
        "        return identityMembership.member == true, nil\n"
        "    end"
    )
    mutant = write_mutant_file(STORAGE_MAIN, tmp_path / "storage_mutant.lua", old, new)
    harness = tmp_path / "storage_reverse.lua"
    harness.write_text(STORAGE_HARNESS, encoding="utf-8")
    proc = run_probe_process(harness, mutant, STORAGE_CONFIG, "identity_miss")
    data = parse_probe(proc)
    assert data["ok"] is False, "identity deny 直接拒绝后 legacy 回退用例仍然绿"
    assert "identity_miss_falls_back_to_legacy_allow" in failed_names(data)


def test_industry_reverse_injection_identity_deny_breaks_gang_fallback(tmp_path):
    """把 cartel 的 identity deny 也当硬拒绝后，gang 回退用例必须红（S5 只收紧 org 型）。"""
    old = (
        "        if def.kind == 'org' then\n"
        "            return false, 0\n"
        "        end\n"
    )
    new = (
        "        if def.kind == 'org' or def.kind == 'gang' then\n"
        "            return false, 0\n"
        "        end\n"
    )
    mutant = write_mutant_file(INDUSTRY_ACCESS, tmp_path / "access_mutant.lua", old, new)
    harness = tmp_path / "industry_reverse.lua"
    harness.write_text(INDUSTRY_HARNESS, encoding="utf-8")
    proc = run_probe_process(harness, mutant, INDUSTRY_CONFIG, "cartel_identity_miss")
    data = parse_probe(proc)
    assert data["ok"] is False, "cartel 的 gang 回退被硬拒绝后，用例仍然绿"
    assert "industry_cartel_identity_miss_falls_back_to_gang" in failed_names(data)


# ---------------------------------------------------------------------------
# 读者静态契约（防止以后把 identity 调用删掉还假装双读）
# ---------------------------------------------------------------------------

def test_storage_reads_identity_and_keeps_legacy_fallback():
    text = STORAGE_MAIN.read_text(encoding="utf-8")
    assert IDENTITY_EXPORT in text, "custom-storage 没有调用 identity 成员判定"
    assert re.search(r"pcall\s*\(", text), "identity 调用必须 pcall 包裹（服务未就绪要回退）"
    assert "GetOrgConfig(orgId)" in text, "custom-storage 丢了 legacy 组织判定"
    assert "org.type == 'gang'" in text and "org.type == 'job'" in text, (
        "custom-storage 丢了 legacy job/gang 判定"
    )


def test_industry_reads_identity_and_keeps_legacy_fallback():
    text = INDUSTRY_ACCESS.read_text(encoding="utf-8")
    assert IDENTITY_EXPORT in text, "custom-industry 没有调用 identity 成员判定"
    assert re.search(r"pcall\s*\(", text), "identity 调用必须 pcall 包裹（服务未就绪要回退）"
    assert "def.kind == 'job'" in text and "def.kind == 'gang'" in text, (
        "custom-industry 丢了 legacy job/gang 判定"
    )
    assert "def.kind == 'org'" in text, (
        "custom-industry 缺少 org 型白名单的 identity 硬判定"
    )
