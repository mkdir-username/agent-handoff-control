#!/bin/bash
# Sourceable hook health logger. One function: hh_log <hook> <outcome> [evidence]
# Outcomes: fire|pass|block|warn|error|timeout|skip
# JSONL: ${HOOKS_STATE_ROOT:-$HANDOFF_CTL_HOME/state}/hooks-health/events.jsonl (5MB);
# HOOKS_ROOT points at the hooks directory (default: the parent of this file's lib/).

HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"
HOOK_DIR="${HOOK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

_HH_DIR="${HOOKS_STATE_ROOT:-$HANDOFF_CTL_HOME/state}/hooks-health"
_HH_LOG="$_HH_DIR/events.jsonl"
_HH_MAX=5242880
_HH_TS=$(date +%s 2>/dev/null || echo 0)
# Environment snapshot — once per hook process, not inside hh_log: a measurement on 2026-09-07
# saw 5246 hh_log calls in an hour, so sourcing inside the function would cost as many again.
# A one-day TTL inside the helper leaves a single stat per process. Optional: not shipped, and
# without it the snapshot is skipped.
source "${HOOKS_ROOT:-$HOOK_DIR}/lib/hook-env-snapshot.sh" 2>/dev/null && hook_env_snapshot
# Resolution is lazy: at source time the calling hook has not read stdin yet, and hooks do not
# carry CLAUDE_SESSION_ID in their environment — because of that 98% of events went to the log
# with session="unknown".
_HH_SID=""
_hh_sid() {
  [ -n "$_HH_SID" ] && { printf '%s' "$_HH_SID"; return 0; }
  local sid="${CLAUDE_SESSION_ID:-${SESSION_ID:-}}"
  if [ -z "$sid" ]; then
    declare -F get_session_id >/dev/null 2>&1 \
      || source "${HOOKS_ROOT:-$HOOK_DIR}/lib/session-id.sh" 2>/dev/null || true
    if declare -F get_session_id >/dev/null 2>&1; then
      sid=$(get_session_id "${INPUT:-}" 2>/dev/null || echo unknown)
    else
      sid=$(printf '%s' "${INPUT:-}" | jq -r '.session_id // empty' 2>/dev/null)
    fi
  fi
  [ -n "$sid" ] || sid=unknown
  _HH_SID="${sid:0:8}"
  printf '%s' "$_HH_SID"
}

hh_log() {
  local hook="${1:-unknown}" outcome="${2:-fire}" evidence="${3:-}"
  [ -d "$_HH_DIR" ] || mkdir -p "$_HH_DIR" 2>/dev/null
  if [ -f "$_HH_LOG" ]; then
    local sz
    sz=$(stat -f %z "$_HH_LOG" 2>/dev/null || stat -c %s "$_HH_LOG" 2>/dev/null || echo 0)
    [ "$sz" -gt "$_HH_MAX" ] && mv -f "$_HH_LOG" "$_HH_LOG.old" 2>/dev/null
  fi
  evidence="${evidence:0:200}"
  printf '{"ts":%d,"hook":"%s","outcome":"%s","session":"%s","evidence":"%s"}\n' \
    "$_HH_TS" "$hook" "$outcome" "$(_hh_sid)" \
    "$(printf '%s' "$evidence" | tr '"\\' '..' | tr '\n' ' ')" >> "$_HH_LOG" 2>/dev/null
}
