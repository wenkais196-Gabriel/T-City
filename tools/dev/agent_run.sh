#!/usr/bin/env bash
# agent_run.sh — 起一个 Writer（CC print mode）在独立 worktree 上跑一份任务书。
#
# 为什么需要这个 shim：
#   1) HKCU\Environment 里的 ANTHROPIC_* 不会进入已经在跑的 shell（Hermes/CI/守护进程），
#      表现为 "Not logged in" 而 reg query 明明有值；
#   2) 本机模型名带 [1m] 之类的本地标签，网关会拒绝；
#   3) print mode 的 worktree 不会自动清理，会留 lock。
#
# 用法：
#   bash agent_run.sh <worktree名> <任务书路径> [额外提示]
# 产物：
#   <repo>/.agents/runs/<worktree名>/stream.jsonl   （全程事件，可审计）
#   <repo>/.agents/runs/<worktree名>/result.txt     （最终答复）
set -uo pipefail

REPO="${TCITY_REPO:-$(cd "$(dirname "$0")/../.." && pwd)}"
NAME="${1:?用法: agent_run.sh <worktree名> <任务书路径> [额外提示]}"
TASK="${2:?缺任务书路径}"
EXTRA="${3:-}"

[[ -f "$TASK" ]] || { echo "agent_run: 任务书不存在: $TASK" >&2; exit 2; }

ENVFILE=$(mktemp); trap 'rm -f "$ENVFILE"' EXIT
reg query 'HKCU\Environment' 2>/dev/null | tr -d '\r' \
  | sed -nE 's/^\s+(ANTHROPIC[A-Z_]*)\s+REG_SZ\s+(.*)$/\1|\2/p' > "$ENVFILE"
while IFS='|' read -r k v; do export "$k=$v"; done < "$ENVFILE"

MODEL="${CC_MODEL:-deepseek-chat}"
export ANTHROPIC_MODEL="$MODEL"
export ANTHROPIC_DEFAULT_SONNET_MODEL="$MODEL"
export ANTHROPIC_DEFAULT_OPUS_MODEL="$MODEL"
export ANTHROPIC_DEFAULT_HAIKU_MODEL="$MODEL"

[[ -n "${ANTHROPIC_BASE_URL:-}" && -n "${ANTHROPIC_AUTH_TOKEN:-}" ]] \
  || { echo "agent_run: ANTHROPIC_BASE_URL / AUTH_TOKEN 缺失" >&2; exit 2; }

RUNS="$REPO/.hermes/runs/$NAME"
mkdir -p "$RUNS" "$REPO/.hermes/worktrees"

cd "$REPO" || exit 2
# 工作树从当前 HEAD 切（含未推送改动用 baseRef=head；这里显式用当前分支）
if ! git worktree list | grep -qF ".hermes/worktrees/$NAME"; then
  git worktree add ".hermes/worktrees/$NAME" -b "wt/$NAME" 2>/dev/null \
    || git worktree add ".hermes/worktrees/$NAME" "wt/$NAME"
fi
WT="$REPO/.hermes/worktrees/$NAME"

PROMPT="$(cat "$TASK")"
[[ -n "$EXTRA" ]] && PROMPT="$PROMPT

## 本轮补充
$EXTRA"

cd "$WT" || exit 2
claude -p "$PROMPT" \
  --model "$MODEL" \
  --allowedTools "Read,Edit,Write,Bash" \
  --max-turns 60 \
  --output-format stream-json --verbose \
  > "$RUNS/stream.jsonl" 2> "$RUNS/err.log"
RC=$?

# 原生 python / git 不认 MSYS 路径（/e/T-City 会被当成 C:\e\T-City）：
# 交给它们的路径一律换成混合斜杠的 Windows 形式（E:/T-City/...）。
REPO_NATIVE="$(cygpath -m "$REPO" 2>/dev/null || printf '%s' "$REPO")"
RUNS_NATIVE="$(cygpath -m "$RUNS" 2>/dev/null || printf '%s' "$RUNS")"

python - "$RUNS_NATIVE/stream.jsonl" "$RUNS_NATIVE/result.txt" <<'PY'
import json, sys
src, dst = sys.argv[1], sys.argv[2]
res = None
for line in open(src, encoding="utf-8", errors="replace"):
    line = line.strip()
    if not line.startswith("{"):
        continue
    try:
        o = json.loads(line)
    except Exception:
        continue
    if o.get("type") == "result":
        res = o
if res:
    open(dst, "w", encoding="utf-8").write(res.get("result") or "")
    print(f"[agent_run] {res.get('subtype')} turns={res.get('num_turns')} -> {dst}")
else:
    print("[agent_run] 没有 result 事件：看 stream.jsonl 的 tool_use 直方图，通常是在循环")
PY

# print mode 不清理 worktree：留下给冷审看 diff，但要解锁，避免下轮建不出来
git -C "$REPO_NATIVE" worktree unlock ".hermes/worktrees/$NAME" 2>/dev/null || true
echo "[agent_run] worktree=$WT  branch=wt/$NAME  rc=$RC"
echo "[agent_run] 冷审：git -C $REPO diff $(git -C "$REPO_NATIVE" merge-base HEAD "wt/$NAME")...wt/$NAME"
