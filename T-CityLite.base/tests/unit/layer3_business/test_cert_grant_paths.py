"""S4a（#542 前半）：证书授予路径堵漏。

三个可利用缺口（设计稿 §1.4）：

1. **先授权后扣费**：`qb-cityhall:server:requestId` 原来先 `GrantLicense` 再 `RemoveMoney`，
   扣费失败不回滚 —— 没现金也能拿到飞行执照。
2. **吊销后可自助买回**：`GrantLicense` 只拒绝 `held`，`suspended/revoked` 会被直接写成 `held`。
3. **发证失败不回滚**：实体物品已发但授权失败时，钱和物都留在玩家身上。

探针都是真加载资源源码（config + server/main.lua），不是复刻逻辑。
"""

from __future__ import annotations

import subprocess
from pathlib import Path

BASE = Path(__file__).resolve().parents[3]
FIXTURES = Path(__file__).resolve().parent / "fixtures"


def _run(probe: str, resource_path: str) -> dict[str, str]:
    proc = subprocess.run(
        ["lua5.4", (FIXTURES / probe).as_posix(), (BASE / "resources" / resource_path).as_posix()],
        capture_output=True,
        text=True,
        timeout=90,
    )
    assert proc.returncode == 0, f"probe 失败：{proc.stderr} / {proc.stdout}"
    data: dict[str, str] = {}
    for line in proc.stdout.splitlines():
        if "|" not in line:
            continue
        key, _, value = line.partition("|")
        data.setdefault(key, value)
    assert "HANDLER_ERROR" not in data, f"handler 抛错：{data.get('HANDLER_ERROR')}"
    return data


# ══════════════════════════════════════════════════════════════════
# qb-cityhall：钱 → 物 → 证（先扣费后授权）
# ══════════════════════════════════════════════════════════════════


def test_cityhall_cert_purchase_charges_before_granting():
    """没钱不能先拿授权；有钱时 money 必须早于 license 事件，且只授权一次。"""
    data = _run("cityhall_probe.lua", "[qb]/qb-cityhall")
    assert data["PILOT_NO_MONEY_NO_LICENCE"] == "true", (
        "拒付后仍然发生了授权/发物（先授权后扣费漏洞）"
    )
    assert data["PILOT_PAID_THEN_GRANTED_ONCE"] == "true", (
        "正常购买不是「先扣费、再发物、最后授权」或授权调用了不止一次"
    )
    assert data["HELD_REISSUE_NO_REGRANT"] == "true", (
        "held 补办不该再次 GrantLicense（必然 already_held），补办被误回滚"
    )


def test_cityhall_cert_purchase_rolls_back_every_failure():
    """发物失败要退款；授权失败要退物 + 退款，玩家回到钱没少、物没多、证没变。"""
    data = _run("cityhall_probe.lua", "[qb]/qb-cityhall")
    assert data["PILOT_ADD_ITEM_FAIL_REFUNDED"] == "true", (
        "AddItem 失败后没有退款，或仍然发生了授权"
    )
    assert data["PILOT_GRANT_FAIL_ROLLED_BACK"] == "true", (
        "GrantLicense 失败后没有 RemoveItem 退物 / 退款，状态被改动"
    )


def test_cityhall_rejects_revoked_and_suspended_before_charge():
    """revoked / suspended 在扣费之前就拒绝，且状态保持原样（吊销不可自助买回）。"""
    data = _run("cityhall_probe.lua", "[qb]/qb-cityhall")
    assert data["REVOKED_REJECTED_BEFORE_CHARGE"] == "true", (
        "revoked 仍然进入了扣费/发物/授权路径"
    )
    assert data["REVOKED_STILL_REVOKED"] == "true", "revoked 被市政厅改回了 held"
    assert data["SUSPENDED_REJECTED_BEFORE_CHARGE"] == "true", (
        "suspended 仍然进入了扣费/发物/授权路径"
    )
    assert data["SUSPENDED_STILL_SUSPENDED"] == "true", "suspended 被市政厅改回了 held"


# ══════════════════════════════════════════════════════════════════
# custom-certificates：permit 状态机（唯一写者）
# ══════════════════════════════════════════════════════════════════


def test_grant_license_rejects_suspended_and_revoked():
    """GrantLicense 只负责 unclaimed → held；suspended/revoked 只能走 reinstate。"""
    data = _run("cert_grant_probe.lua", "[custom]/custom-certificates")
    assert data["GRANT_REVOKED_BLOCKED"] == "true", "GrantLicense 把 revoked 授予成了 held"
    assert data["GRANT_REVOKED_STATUS"] == "revoked", "revoked 状态被 GrantLicense 改写"
    assert data["GRANT_REVOKED_MSG"] == "license_revoked_use_reinstate", (
        f"revoked 的拒绝原因不明确：{data.get('GRANT_REVOKED_MSG')}"
    )
    assert data["GRANT_SUSPENDED_BLOCKED"] == "true", "GrantLicense 把 suspended 授予成了 held"
    assert data["GRANT_SUSPENDED_STATUS"] == "suspended", "suspended 状态被 GrantLicense 改写"
    assert data["GRANT_SUSPENDED_MSG"] == "license_suspended_use_reinstate", (
        f"suspended 的拒绝原因不明确：{data.get('GRANT_SUSPENDED_MSG')}"
    )


def test_grant_license_unclaimed_and_held():
    """unclaimed/缺失 → held；held 重复授予必须拒绝且不改变状态。"""
    data = _run("cert_grant_probe.lua", "[custom]/custom-certificates")
    assert data["GRANT_UNCLAIMED_OK"] == "true", "unclaimed 反而授不了证（过度收紧）"
    assert data["GRANT_UNCLAIMED_STATUS"] == "held", "unclaimed 授予后状态不是 held"
    assert data["GRANT_UNCLAIMED_LICENCE"] == "true", "授予后 licences 布尔没有同步"
    assert data["GRANT_HELD_BLOCKED"] == "true", "held 可以重复授予"
    assert data["GRANT_HELD_STATUS"] == "held", "重复授予把 held 改坏了"
    assert data["GRANT_HELD_MSG"] == "already_held", (
        f"held 的拒绝原因不明确：{data.get('GRANT_HELD_MSG')}"
    )


def test_reinstate_is_the_only_route_back_from_revoke():
    """恢复只允许 ReinstateLicense；revoked 的 reinstate 语义保持现状（允许）。"""
    data = _run("cert_grant_probe.lua", "[custom]/custom-certificates")
    assert data["REINSTATE_SUSPENDED_OK"] == "true", "suspended 无法恢复（过度收紧）"
    assert data["REINSTATE_SUSPENDED_STATUS"] == "held", "suspended 恢复后状态不是 held"
    # 现有代码允许 revoked → held；S4a 不改这条语义，只堵住 GrantLicense 自助通道。
    assert data["REINSTATE_REVOKED_OK"] == "true", "revoked 的 reinstate 语义被意外改动"
    assert data["REINSTATE_REVOKED_STATUS"] == "held"
    assert data["REINSTATE_HELD_BLOCKED"] == "true", "held 不该需要 reinstate"
    assert data["REVOKE_OK"] == "true", "吊销本身失败（探针/实现异常）"
    assert data["REVOKE_THEN_GRANT_BLOCKED"] == "true", "吊销后仍能用 GrantLicense 买回"
    assert data["REVOKE_THEN_GRANT_STATUS"] == "revoked", "吊销后状态被改回 held"
