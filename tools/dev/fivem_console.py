#!/usr/bin/env python3
"""在真机上发控制台命令与按键 —— 通过 fivem-mcp-server 的 MCP stdio 接口。

为什么不用直连 RCON / 模拟键盘：
  * 本机 FXServer 的 RCON 在收到认证包后直接关连接（原始 socket 探到 0 字节 + FIN）；
  * Windows 控制台不吃管道输入（每条命令只回显 `+vstr` 这类碎片）；
  * PowerShell `keybd_event` / 桌面驱动的 foreground SendInput 到不了游戏进程，
    只有 MCP 的 `press_key` 能让 `phone.nav_edges` 真的出现边沿。
所以这里开一个 MCP 会话，走 fivem-mcp-server 内部那条通道。

用法：
    # 控制台命令
    python3 tools/dev/fivem_console.py "status"
    python3 tools/dev/fivem_console.py "restart custom-police" --wait 10

    # 确定性驱动 UI（配合 setr phone_ui_nav 1 + adc <src> phoneui <app>）
    python3 tools/dev/fivem_console.py --key Down
    python3 tools/dev/fivem_console.py --key Enter

环境变量：
    FIVEM_RCON_ADDRESS   默认 127.0.0.1:30130
    FIVEM_RCON_PASSWORD  必填（Rcon 密码在 server.cfg 里，不入库）
    FIVEM_NPX            npx 可执行文件路径；默认自动探测

退出码：0 成功、2 initialize 失败、3 工具调用失败、4 环境缺失、5 回执超时且未证实生效。
"""

from __future__ import annotations

import argparse
import json
import os
import queue
import re
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path

DEFAULT_NPX_CANDIDATES = [
    os.environ.get("FIVEM_NPX", ""),
    r"C:/Program Files/nodejs/npx.cmd",
    r"C:/Program Files (x86)/nodejs/npx.cmd",
]


class McpSession:
    """最小 MCP stdio 会话：initialize → initialized → tools/call。"""

    def __init__(self, argv: list[str], env: dict[str, str]) -> None:
        self.proc = subprocess.Popen(
            argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, encoding="utf-8", errors="replace", bufsize=1, env=env,
        )
        self._lines: queue.Queue[str] = queue.Queue()
        threading.Thread(target=self._pump, daemon=True).start()
        self._next_id = 0

    def _pump(self) -> None:
        assert self.proc.stdout is not None
        for line in self.proc.stdout:
            self._lines.put(line)
        self._lines.put("")

    def _send(self, payload: dict) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(payload) + "\n")
        self.proc.stdin.flush()

    def request(self, method: str, params: dict, timeout: float) -> dict:
        self._next_id += 1
        rid = self._next_id
        self._send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                line = self._lines.get(timeout=max(0.1, deadline - time.time()))
            except queue.Empty:
                break
            if not line:
                break
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                continue
            if message.get("id") == rid:
                return message
        raise TimeoutError(f"no response to {method}")

    def notify(self, method: str, params: dict) -> None:
        self._send({"jsonrpc": "2.0", "method": method, "params": params})

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:  # noqa: BLE001
            pass
        self.proc.terminate()


def find_npx() -> str:
    for candidate in DEFAULT_NPX_CANDIDATES:
        if candidate and os.path.exists(candidate):
            return candidate
    found = shutil.which("npx")
    if found:
        return found
    raise SystemExit("找不到 npx：设置 FIVEM_NPX 指向 npx.cmd")


# ── RCON 无回执 ≠ 命令没生效 ────────────────────────────────────────────────
# fivem-mcp-server 的 RCON 读超时是 5s，而 `restart <res>` 经常 5s 内回不了执。
# 2026-12-05 实测：每次 `restart custom-quest` 都打印
#   rcon command "restart custom-quest" timed out after 5000ms — is rcon_password set ...
# 而资源其实已经起来了 —— 假警报会让运维脚本（和看日志的人）误判成失败。
TIMEOUT_RE = re.compile(r"timed out after \d+ms")


def expected_markers(command: str) -> list[str]:
    """命令生效后控制台日志里应该出现的**整行**（用于无回执时复核）。"""
    parts = command.strip().split()
    if not parts:
        return []
    verb = parts[0].lower()
    target = parts[1] if len(parts) > 1 else ""
    if verb in ("restart", "ensure", "start") and target:
        return [f"Started resource {target}"]
    if verb == "stop" and target:
        return [f"Stopping resource {target}"]
    if verb == "quit":
        return ["Shutting down", "Shutting down server"]
    return []


ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")


def line_matches(line: str, marker: str) -> bool:
    """日志行是否**就是**这条效果行。

    真实形态（`cat -v` 实测，2026-12-05）：
        `\\x1b[38;5;125m[      rcon/resources] \\x1b[0m\\x1b[0mStarted resource custom-quest`
    —— 既有来源前缀，又有 **ANSI 颜色转义**，而且转义就夹在 `] ` 和正文之间。
    所以先剥 ANSI 再比：允许「整行相等」或「以 `] <marker>` 结尾」；
    **不做子串匹配** —— 否则 `Started resource custom-quest-old` 会误判成功。
    """
    text = ANSI_RE.sub("", line).strip()
    return text == marker or text.endswith("] " + marker)


def confirm_effect(command: str, log_path: str, wait_seconds: float = 20.0) -> bool:
    """轮询日志尾部，看命令的效果行是否出现。"""
    markers = expected_markers(command)
    if not markers:
        return False
    path = Path(log_path)
    deadline = time.time() + wait_seconds
    while time.time() < deadline:
        try:
            # 日志可能几 MB；只读尾部，避免每次轮询整份文件
            with path.open("r", encoding="utf-8", errors="ignore") as fh:
                tail = fh.readlines()[-400:]
        except OSError:
            tail = []
        if any(line_matches(line, marker) for line in tail for marker in markers):
            return True
        time.sleep(0.5)
    return False


# ── restart 连带停掉依赖资源 → 自动补回 ────────────────────────────────────
# FiveM 的 `restart X` 只重启 X；依赖 X 的资源会被**停掉且不自动拉起**，
# 控制台只留一句 `Stopping resource`、不报错。2026-12-08 两次实测：
# `restart custom-quest` 之后在线从 87 掉到 83（story-engine / custom-vehicles /
# custom-director / qb-mechanicjob 全停），玩家侧表现是「功能突然没了」。
# 规矩：只要发的是 restart/stop，就顺手按 boot.json 顺序把缺的补回来并打印补了哪些。
SWEEP_VERBS = ("restart", "stop")
SWEEP_ENV_GUARD = "TCITY_NO_AUTO_SWEEP"


def should_auto_sweep(command: str, environ: dict | None = None) -> bool:
    """这条命令之后要不要自动 restart_sweep。

    只认 restart/stop；`start` 不能再触发（restart_sweep 内部就是发 `start X`，
    否则无限递归）。环境变量 TCITY_NO_AUTO_SWEEP 是给嵌套调用留的保险。
    """
    env = os.environ if environ is None else environ
    if env.get(SWEEP_ENV_GUARD):
        return False
    parts = command.strip().split()
    if not parts:
        return False
    return parts[0].lower() in SWEEP_VERBS


def auto_sweep() -> None:
    """跑 restart_sweep.py，只回显结论行（在线数 / start 结果 / 补完之后）。"""
    sweep = Path(__file__).with_name("restart_sweep.py")
    if not sweep.is_file():
        return
    env = dict(os.environ)
    env[SWEEP_ENV_GUARD] = "1"
    try:
        proc = subprocess.run(
            [sys.executable, str(sweep)],
            capture_output=True, text=True, env=env, timeout=600,
        )
    except (OSError, subprocess.SubprocessError) as error:  # 补不上也不该让重启判失败
        print(f"[console] 自动补资源失败：{error}", file=sys.stderr)
        return
    output = ((proc.stdout or "") + (proc.stderr or "")).strip()
    for line in output.splitlines():
        if line.startswith(("在线", "  start", "补完之后")):
            print(f"[sweep] {line}")


def call_tool(tool: str, arguments: dict, timeout: float) -> str:
    address = os.environ.get("FIVEM_RCON_ADDRESS", "127.0.0.1:30130")
    password = os.environ.get("FIVEM_RCON_PASSWORD", "")
    if not password:
        raise SystemExit("缺少 FIVEM_RCON_PASSWORD（见 server.cfg 的 rcon_password）")

    env = dict(os.environ)
    env.update({"FIVEM_RCON_ADDRESS": address, "FIVEM_RCON_PASSWORD": password})
    session = McpSession([find_npx(), "-y", "fivem-mcp-server"], env)
    try:
        init = session.request("initialize", {
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": {"name": "tcity-console", "version": "0.1"},
        }, timeout=60)
        if "error" in init:
            raise SystemExit(f"initialize 失败：{init['error']}")
        session.notify("notifications/initialized", {})
        reply = session.request("tools/call", {"name": tool, "arguments": arguments}, timeout=timeout)
        if "error" in reply:
            raise SystemExit(f"工具调用失败：{reply['error']}")
        parts = [item.get("text", "") for item in (reply.get("result") or {}).get("content") or []
                 if item.get("type") == "text"]
        return "\n".join(parts).strip()
    finally:
        session.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="真机控制台/按键（经 MCP → RCON）")
    parser.add_argument("command", nargs="?", default="", help="控制台命令，如 status / restart custom-police")
    parser.add_argument("--key", default="", help="按键，如 Down / Enter / M")
    parser.add_argument("--hold-ms", type=int, default=80, help="按键保持毫秒（默认 80）")
    parser.add_argument("--wait", type=float, default=0.0, help="命令发出后再等几秒收输出")
    parser.add_argument("--timeout", type=float, default=60.0, help="单次工具调用超时")
    parser.add_argument("--verify-within", type=float, default=20.0,
                        help="回执超时后，最多等几秒在日志里找效果行（默认 20）")
    parser.add_argument("--require-ack", action="store_true",
                        help="强制要求 RCON 回执；超时即失败（默认会用日志复核效果）")
    args = parser.parse_args()

    if not args.command and not args.key:
        parser.error("要么给命令，要么给 --key")

    if args.key:
        output = call_tool("press_key", {"key": args.key, "holdMs": args.hold_ms}, args.timeout)
    else:
        output = call_tool("server_command", {"command": args.command}, args.timeout)

    if output:
        print(output)

    # MCP 的 RCON 读超时是 5s，短命命令（status）没问题，`restart`/`ensure` 却经常来不及回执。
    # 这里的规矩：**没回执不等于没生效** —— 去日志里找效果行；找不到才算失败（退出码 5）。
    if (not args.require_ack) and (not args.key) and TIMEOUT_RE.search(output or ""):
        log_path = os.path.join(os.environ.get("TEMP") or ".", "tcity_console.log")
        if confirm_effect(args.command, log_path, args.verify_within):
            print(f"[console] 回执超时，但日志已证实命令生效：{args.command}")
            if should_auto_sweep(args.command):
                auto_sweep()
            return 0
        print(f"[console] 回执超时，且日志里没看到效果：{args.command}", file=sys.stderr)
        return 5

    if args.wait:
        time.sleep(args.wait)
    if (not args.key) and should_auto_sweep(args.command):
        auto_sweep()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
