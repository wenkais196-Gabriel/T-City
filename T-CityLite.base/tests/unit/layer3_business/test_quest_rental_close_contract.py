"""#495: closeRentalFor 必须接住 QuestRental.Close 的两返回值 (ok, receipt)。

真机日志（2026-12-05）::

    SCRIPT ERROR: @custom-quest/server/quest_manager.lua:70:
    attempt to index a boolean value (local 'result')

``local ok, result = pcall(QuestRental.Close, ...)`` 只拿到 pcall 的第一个返回值
``true``；``QuestRental.Close`` 的真实契约是 ``(true, receipt)``，于是
``result.idempotent`` 把布尔当地址索引。完成/失败/放弃三条路径都走这个 helper，
所以押金退款与租金结算从来没真正完成过。

本闸用**真实源码**（探针把 quest_manager.lua 与测试 body 拼进同一个 chunk，
否则看不见 file-local 的 closeRentalFor）逐个喂四种契约形状，并自带反向控制：
把签名改回两返回，normal 形状必须报出同一个 ``attempt to index a boolean value``。
"""

from __future__ import annotations

import shutil
import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_probe import parse_output  # noqa: E402

BASE = Path(__file__).resolve().parents[3]
MANAGER = BASE / "resources/[custom]/custom-quest/server/quest_manager.lua"
PROBE = Path(__file__).resolve().parent / "fixtures" / "rental_close_probe.lua"
LUA = shutil.which("lua5.4")

pytestmark = pytest.mark.skipif(LUA is None, reason="需要 lua5.4 真跑 closeRentalFor")


def _run(shape: str, source: Path = MANAGER) -> dict[str, str]:
    proc = subprocess.run(
        [LUA, str(PROBE), str(source), shape],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=60,
    )
    assert proc.returncode == 0, f"探针自身失败：\n{proc.stdout}\n{proc.stderr}"
    return parse_output(proc.stdout)


def test_idempotent_close_is_swallowed_without_paying_or_warning():
    """ok=true, success=true, {idempotent=true} —— 会话已关，不重复退钱也不打 warn。"""
    data = _run("idempotent")
    assert data["THROWN"] == "0", f"幂等形状把异常抛给了调用方：{data.get('ERR')}"
    assert data["RET"] == "nil", "幂等路径不该返回一张可结算的 receipt"
    assert data["ADDS"] == "0", "幂等路径又动了一次钱"
    prints = data.get("PRINTS", "")
    assert "rental close failed" not in prints, "幂等不是失败，不该打 warn"
    assert "\U0001F3C1" not in prints, "幂等路径不该打「rental closed」结算行"


def test_settled_close_returns_the_receipt_and_logs_the_amounts():
    """ok=true, success=true, {refund,rent,minutes} —— 正常结算，钱数不能被吞。"""
    data = _run("normal")
    assert data["THROWN"] == "0", f"正常结算抛错了：{data.get('ERR')}"
    assert data["RET"] == "table", "正常结算的 receipt 没有回到调用方（账单会全是 0）"
    assert (data["REFUND"], data["RENT"], data["MINUTES"]) == ("196", "54", "9"), (
        "receipt 的 refund/rent/minutes 与 QuestRental.Close 返回的不一致")
    assert data["ADDS"] == "1", "正常结算没有发生押金退款"
    assert data["ADDED"] == "196", "退款金额被吞了"
    assert "🏁 rental closed (returned): refund=$196 rent=$54 9min" in data.get("PRINTS", ""), (
        "结算成功没有留下可 grep 的日志行")


def test_business_failure_returns_nil_with_a_readable_warning():
    """ok=true, success=false, {reason=...} —— 业务失败要打可读原因并返回 nil。"""
    data = _run("business")
    assert data["THROWN"] == "0", f"业务失败被当成异常抛出去了：{data.get('ERR')}"
    assert data["RET"] == "nil"
    prints = data.get("PRINTS", "")
    assert "rental close failed" in prints, "业务失败没有任何可读 warn"
    assert "no_player_contract" in prints, "warn 里没有带上 receipt.reason"
    assert "\U0001F3C1" not in prints, "业务失败却打了结算成功的日志"


def test_close_exception_returns_nil_and_logs_the_error_string():
    """ok=false, success=<错误串> —— 真异常只打 error，不再向外抛。"""
    data = _run("exception")
    assert data["THROWN"] == "0", f"pcall 已经接住的异常又漏给了调用方：{data.get('ERR')}"
    assert data["RET"] == "nil"
    prints = data.get("PRINTS", "")
    assert "rental close error" in prints, "真异常没有留下 error 日志"
    assert "boom-close-error" in prints, "error 日志里没有原始错误串"


#: #495 之前的原样写法：pcall 的三返回值只接两个，result 是布尔 true。
OLD_TWO_RETURN_BODY = (
    "    local ok, result = pcall(QuestRental.Close, Player, reason, os.time(), questId)\n"
    "    if ok and result and not result.idempotent then\n"
    "        print(('[quest-manager] 🏁 rental closed (%s): refund=$%s rent=$%s %smin'):format(\n"
    "            tostring(reason), tostring(result.refund), tostring(result.rent), tostring(result.minutes)))\n"
    "        return result\n"
    "    elseif not ok then\n"
    "        print(('[quest-manager] ⚠️ rental close failed: %s (%s)'):format(tostring(reason), tostring(result)))\n"
    "    end\n"
    "    return nil\n"
    "end\n"
)


def test_two_value_pcall_signature_must_go_red(tmp_path: Path):
    """反向控制：只接 pcall 两个返回值，normal 形状必须报出真机那条错误。"""
    src = MANAGER.read_text(encoding="utf-8")
    start = src.index("    local ok, success, receipt = pcall(QuestRental.Close")
    end = src.index("local function clearLogisticsFor", start)
    mutated = src[:start] + OLD_TWO_RETURN_BODY + src[end:]

    target = tmp_path / "quest_manager_two_returns.lua"
    target.write_text(mutated, encoding="utf-8")
    data = _run("normal", source=target)

    assert data["THROWN"] == "1", "两返回签名下 closeRentalFor 竟然没崩 —— 这条闸没钉住 #495"
    assert "attempt to index a boolean value" in data.get("ERR", ""), (
        f"红的原因不是 #495 的那条错误：{data.get('ERR')}")
    assert "local 'result'" in data.get("ERR", ""), "错误必须指向被误用的局部变量 result"
