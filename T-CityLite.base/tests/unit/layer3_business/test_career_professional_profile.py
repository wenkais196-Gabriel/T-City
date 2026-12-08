"""CP-01 — custom-career 只读职业档案（阈值边界 / rep_gain 系数 / 门槛 / 可调用表）。

离线真跑 `custom-career/configs.lua` + `custom-career/server/main.lua`（lua5.4 + 最小桩）：
1. 阈值边界：rep = 0 / 249 / 250 / 999 / 1000 / 2499 / 2500 ->
   apprentice / apprentice / journeyman / journeyman / expert / expert / master；
2. rep_gain 系数生效：相同 rep、不同职业系数得出不同的 rep_effective 与档位；
3. professional 标志：rank >= expert 且 metadata['criminalrecord'].hasRecord == false；
4. 可调用表 GetRep（type == 'table'）不许被 type == 'function' 守卫跳过；
5. PlayerMatchesTags 的 rep / rep_rank 门控与 GetPlayerIdentity 附带档案快照。
"""
from __future__ import annotations

import subprocess
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
CONFIGS = BASE / "resources/[custom]/custom-career/configs.lua"
MAIN = BASE / "resources/[custom]/custom-career/server/main.lua"


def _run_career_lua(body: str) -> dict[str, str]:
    assert CONFIGS.is_file(), f"缺少配置文件: {CONFIGS}"
    assert MAIN.is_file(), f"缺少服务端模块: {MAIN}"
    cfg_path = str(CONFIGS).replace("\\", "/")
    main_path = str(MAIN).replace("\\", "/")
    harness = f"""
local exported = {{}}
exports = setmetatable({{}}, {{
    __call = function(_, name, fn)
        exported[name] = fn
    end,
    __index = function(_, res)
        if res == 'qb-core' then
            return {{ GetCoreObject = function() return QBCore end }}
        end
        return nil
    end,
}})

local Players = {{}}
QBCore = {{
    Functions = {{
        GetPlayer = function(src) return Players[src] end,
        GetQBPlayers = function() return Players end,
    }},
    Commands = {{
        Add = function() end,
    }},
}}

MySQL = {{
    single = function(_, _, _) end,
    Async = {{ execute = function() end }},
}}
json = {{
    decode = function() return {{}} end,
    encode = function() return '{{}}' end,
}}
function AddEventHandler() end
function Wait() end
function GetCurrentResourceName() return 'custom-career' end
function Player(src)
    return {{ state = {{ set = function() end }} }}
end
function _L(k) return tostring(k) end

local function makePlayer(src, jobName, jobLabel, rawRep, hasRecord, useCallableTable)
    local repTable = {{ [jobName] = rawRep }}
    local getRepFn = function(repKey)
        return repTable[repKey] or 0
    end
    if useCallableTable then
        getRepFn = setmetatable({{}}, {{
            __call = function(_, repKey)
                return repTable[repKey] or 0
            end,
        }})
    end
    Players[src] = {{
        PlayerData = {{
            source = src,
            citizenid = 'CID_' .. tostring(src),
            name = 'Tester_' .. tostring(src),
            job = {{
                name = jobName,
                label = jobLabel,
                isboss = false,
                grade = {{ name = 'Worker', level = 1 }},
            }},
            gang = {{ name = 'none', label = 'None', grade = {{ name = 'None', level = 0 }} }},
            metadata = {{
                rep = repTable,
                criminalrecord = {{ hasRecord = hasRecord }},
            }},
        }},
        Functions = {{
            GetRep = getRepFn,
        }},
    }}
end

dofile('{cfg_path}')
dofile('{main_path}')

{body}
"""
    proc = subprocess.run(["lua5.4", "-"], input=harness, capture_output=True, text=True, timeout=30)
    if proc.returncode != 0:
        raise AssertionError(f"Lua 执行失败:\n{proc.stdout}\n{proc.stderr}")
    out: dict[str, str] = {}
    for line in proc.stdout.strip().splitlines():
        k, _, v = line.partition("|")
        out[k] = v
    return out


def test_threshold_boundaries():
    got = _run_career_lua("""
local cases = { 0, 249, 250, 999, 1000, 2499, 2500 }
for i, rep in ipairs(cases) do
    makePlayer(i, 'taxi', 'Taxi', rep, false, false)
    local p = exported.GetProfessionalProfile(i)
    print(string.format('b_%d|%s:%s:%s', rep, p.rank, tostring(p.next_threshold), tostring(p.rep_effective)))
end
""")
    expected = [
        (0, "apprentice", "250"),
        (249, "apprentice", "250"),
        (250, "journeyman", "1000"),
        (999, "journeyman", "1000"),
        (1000, "expert", "2500"),
        (2499, "expert", "2500"),
        (2500, "master", "nil"),
    ]
    for rep, rank, nxt in expected:
        got_rank, got_nxt, _ = got[f"b_{rep}"].split(":")
        assert got_rank == rank, f"rep={rep} 期望档位 {rank}，实际 {got_rank}"
        assert got_nxt == nxt, f"rep={rep} 期望 next_threshold={nxt}，实际 {got_nxt}"


def test_rep_gain_multiplier_differentiates_jobs():
    got = _run_career_lua("""
makePlayer(1, 'garbage', 'Garbage', 150, false, false)
makePlayer(2, 'trucker', 'Trucker', 150, false, false)
local p1 = exported.GetProfessionalProfile(1)
local p2 = exported.GetProfessionalProfile(2)
print(string.format('garbage|%s:%s:%s', p1.rep, p1.rep_effective, p1.rank))
print(string.format('trucker|%s:%s:%s', p2.rep, p2.rep_effective, p2.rank))
""")
    g_rep, g_eff, g_rank = got["garbage"].split(":")
    t_rep, t_eff, t_rank = got["trucker"].split(":")
    assert g_rep == "150" and t_rep == "150"
    assert float(g_eff) == 300.0 and g_rank == "journeyman"
    assert float(t_eff) == 90.0 and t_rank == "apprentice"


def test_historical_trucking_rep_is_read_by_logistics_profile():
    """B1（#584）：历史数据写在 `trucking`，读取端按 trucker → trucking 回退。

    只认 trucker 的旧实现会把 450 点历史 rep 读成 0（apprentice），
    玩家跑完欧卡在职业档案里看不到档位。
    """
    got = _run_career_lua("""
makePlayer(1, 'trucker', 'Trucker', 0, false, false)
Players[1].PlayerData.metadata.rep = { trucking = 450 }
Players[1].Functions.GetRep = function(repKey)
    return Players[1].PlayerData.metadata.rep[repKey] or 0
end
local p = exported.GetProfessionalProfile(1)
print('legacy|' .. tostring(p.rep) .. ':' .. tostring(p.rep_effective) .. ':' .. p.rank)
""")
    rep, effective, rank = got["legacy"].split(":")
    assert rep == "450", f"历史 trucking rep 没被回退读到（读到 {rep}）"
    assert float(effective) == 270.0, "trucker 的 0.6 系数应继续生效"
    assert rank == "journeyman", f"450 × 0.6 = 270 应为 journeyman，实际 {rank}"


def test_trucker_key_precedence_rejects_the_legacy_override():
    """反向：两个键都存在时以 trucker 为准，不能被历史 trucking 覆盖。"""
    got = _run_career_lua("""
makePlayer(1, 'trucker', 'Trucker', 100, false, false)
Players[1].PlayerData.metadata.rep = { trucker = 100, trucking = 450 }
Players[1].Functions.GetRep = function(repKey)
    return Players[1].PlayerData.metadata.rep[repKey] or 0
end
local p = exported.GetProfessionalProfile(1)
print('both|' .. tostring(p.rep))
""")
    assert got["both"] == "100", "trucker 存在时不应再回退 trucking"


def test_professional_flag_and_callable_table_getrep():
    got = _run_career_lua("""
-- expert + clean record + callable-table GetRep -> professional = true
makePlayer(1, 'taxi', 'Taxi', 1200, false, true)
-- expert + criminal record -> professional = false
makePlayer(2, 'taxi', 'Taxi', 1200, true, true)
-- journeyman + clean record -> professional = false
makePlayer(3, 'taxi', 'Taxi', 500, false, true)

local p1 = exported.GetProfessionalProfile(1)
local p2 = exported.GetProfessionalProfile(2)
local p3 = exported.GetProfessionalProfile(3)
local id1 = exported.GetPlayerIdentity(1)

print('p1|' .. tostring(p1.rep) .. ':' .. p1.rank .. ':' .. tostring(p1.professional))
print('p2|' .. tostring(p2.rep) .. ':' .. p2.rank .. ':' .. tostring(p2.professional))
print('p3|' .. tostring(p3.rep) .. ':' .. p3.rank .. ':' .. tostring(p3.professional))
print('id1|' .. tostring(id1.professional_profile and id1.professional_profile.rank) .. ':' .. tostring(id1.professional_profile and id1.professional_profile.rep))
print('tag_rank_ok|' .. tostring(exported.PlayerMatchesTags(1, { rep_rank = 'journeyman' })))
print('tag_rank_fail|' .. tostring(exported.PlayerMatchesTags(3, { rep_rank = 'expert' })))
print('tag_rep_ok|' .. tostring(exported.PlayerMatchesTags(1, { rep = 1000 })))
print('tag_rep_fail|' .. tostring(exported.PlayerMatchesTags(3, { rep = 1000 })))
""")
    assert got["p1"] == "1200:expert:true"
    assert got["p2"] == "1200:expert:false"
    assert got["p3"] == "500:journeyman:false"
    assert got["id1"] == "expert:1200"
    assert got["tag_rank_ok"] == "true"
    assert got["tag_rank_fail"] == "false"
    assert got["tag_rep_ok"] == "true"
    assert got["tag_rep_fail"] == "false"
