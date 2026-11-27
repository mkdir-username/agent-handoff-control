#!/usr/bin/env bash
# UserPromptSubmit: caches the user's last prompt for the Stop hooks that need it — the Stop event
# does not carry it, and without it a direct answer to a question reads as "the agent did nothing".
# Also keeps the "/!" directive: written by a hook rather than the model, so /compact cannot lose it.
# Non-blocking (exit 0).
HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"

INPUT=$(cat)
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null)
[[ "$SESSION_ID" =~ ^[A-Za-z0-9_.-]+$ ]] || SESSION_ID=default
PROMPT=$(printf '%s' "$INPUT" | jq -r '.prompt // empty' 2>/dev/null)
[ -z "$PROMPT" ] && exit 0
# A background-task notification is not a user request: otherwise the Stop judge reads it instead of the task.
[[ "$PROMPT" == "<task-notification"* ]] && exit 0
STATE_DIR="$HANDOFF_CTL_HOME/prompts"
mkdir -p "$STATE_DIR" 2>/dev/null || exit 0
# Optional helper, not shipped: without it a plain sweep of the same age does the job.
source "$HOOK_DIR/lib/state-ttl.sh" 2>/dev/null || state_ttl_sweep() {
  find "$1" -maxdepth 1 -type f -name "$2" -mtime "+$3" -delete 2>/dev/null
}
state_ttl_sweep "$STATE_DIR" '*.last-prompt' 2
printf '%s' "$PROMPT" > "$STATE_DIR/${SESSION_ID}.last-prompt" 2>/dev/null
# "/!" is a directive until the end of the session. It is written by the hook, not the model: after
# /compact it is restored by the session-start hook, and the turn's judge compares the final with it.
if [[ "$PROMPT" =~ ^(/!important|/!|!important)([[:space:]]|$) ]]; then
  D=$(printf '%s' "${PROMPT#"${BASH_REMATCH[1]}"}" | sed '1s/^[[:space:]]*//')
  if [ -n "$(printf '%s' "$D" | tr -d '[:space:]')" ]; then
    SD="${STICKY_DIR:-$HANDOFF_CTL_HOME/state/sticky}"
    mkdir -p "$SD" 2>/dev/null
    state_ttl_sweep "$SD" '*.md' 14 2>/dev/null
    printf '%s\n' "$D" | sed '1s/^/- /;2,$s/^/  /' >> "$SD/${SESSION_ID}.md"
  fi
fi
exit 0
