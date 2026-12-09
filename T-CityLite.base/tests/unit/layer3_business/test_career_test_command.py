"""S9 bugfix — `/careertest` 不得改坏真实角色的飞行执照。

旧实现无条件 `AddPlayerCert('pilot_license')` 后再 `RemovePlayerCert('pilot_license')`：
任何管理员在自己的真实角色上跑一次，原本 active 的 ``air.fixed`` 都会被吊销
（真机案例 DXI50064，issuer=career）。修复后先读 identity 的原状态，再决定是否允许清理：

* ``active`` → Add 幂等验证后保留 active，跳过吊销并记录 ``skipped_restore``；
* 无行/``unclaimed`` → Add 产生的测试行用 identity revoke 清掉；
* ``suspended`` / ``revoked`` / ``expired`` → 不 grant、不 revoke，原样保留（不许“测试改活”）。

探针真加载 `configs.lua` + `server/main.lua`，捕获 `/careertest` handler，
用假 core-identity（含真实状态机语义）跑五种原状态。
"""

from __future__ import annotations

from pathlib import Path

from lua_probe import parse_output, prepare_mutant, run_probe_process

BASE = Path(__file__).resolve().parents[3]
CAREER = BASE / "resources" / "[custom]" / "custom-career"
CONFIGS = CAREER / "configs.lua"
MAIN = CAREER / "server" / "main.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "career_test_command_probe.lua"


def _run(resource: Path = CAREER) -> dict[str, str]:
    proc = run_probe_process(PROBE, resource)
    assert proc.returncode == 0, f"探针失败：{proc.stderr}\n{proc.stdout}"
    data = parse_output(proc.stdout)
    assert "HANDLER_ERROR" not in data, f"handler 抛错：{data.get('HANDLER_ERROR')}"
    return data


def test_active_license_is_not_revoked():
    """原本 active：Add 幂等通过即可，绝不调 revoke；必须留下 skipped_restore 证据。"""
    data = _run()
    assert data["ACTIVE_STATUS"] == "active", (
        f"/careertest 把原本 active 的执照改成了 {data.get('ACTIVE_STATUS')}"
    )
    assert "revoke:air.fixed" not in data["ACTIVE_CALLS"], (
        f"原本 active 仍然调用了吊销：{data.get('ACTIVE_CALLS')}"
    )
    assert "grant:air.fixed" in data["ACTIVE_CALLS"], (
        "没有验证 Add 适配器，测试覆盖不到授予路径"
    )
    assert "skipped_restore" in data["ACTIVE_NOTIFY"], (
        f"没有记录 skipped_restore：{data.get('ACTIVE_NOTIFY')}"
    )


def test_unclaimed_test_row_is_cleaned_up():
    """原本无行：测试行可以清理，必须走 identity revoke（状态落 revoked）。"""
    data = _run()
    assert data["UNCLAIMED_STATUS"] == "revoked", (
        f"unclaimed 场景测试后状态是 {data.get('UNCLAIMED_STATUS')}，期望 revoked"
    )
    assert data["UNCLAIMED_CALLS"] == "grant:air.fixed,revoke:air.fixed", (
        f"unclaimed 场景的适配器调用序列不对：{data.get('UNCLAIMED_CALLS')}"
    )


def test_terminal_states_are_left_untouched():
    """suspended/revoked/expired：不 grant（不改活）、不 revoke（不改坏），只跳过。"""
    data = _run()
    for state in ("SUSPENDED", "REVOKED", "EXPIRED"):
        assert data[f"{state}_STATUS"] == state.lower(), (
            f"{state} 被测试改成了 {data.get(f'{state}_STATUS')}"
        )
        assert data[f"{state}_CALLS"] == "", (
            f"{state} 场景仍然调用了适配器：{data.get(f'{state}_CALLS')}"
        )
        assert "跳过" in data[f"{state}_NOTIFY"], (
            f"{state} 场景没有打印跳过原因：{data.get(f'{state}_NOTIFY')}"
        )


def test_reverse_injection_without_active_guard_is_red(tmp_path):
    """把 active 保护改成 `if false`，原本 active 的场景必须被吊销（用例有区分度）。"""
    root = prepare_mutant(
        tmp_path,
        [(CONFIGS, "configs.lua"), (MAIN, "server/main.lua")],
        mutate_src=MAIN,
        mutate_relative="server/main.lua",
        old="        if originalStatus == 'active' then",
        new="        if false then",
        name="career-careertest-mutant",
    )
    data = _run(root)
    assert data["ACTIVE_STATUS"] == "revoked", (
        "删掉 active 保护后，原本 active 的执照没有被吊销——反向注入没有区分度"
    )
    assert "revoke:air.fixed" in data["ACTIVE_CALLS"], (
        f"删掉保护后仍没有吊销调用：{data.get('ACTIVE_CALLS')}"
    )
