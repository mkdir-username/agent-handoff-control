#!/usr/bin/env bash
# shellcheck shell=bash
# telemetry-log.sh — sourceable, do not run directly.
# API: telemetry_log <rule_id> <outcome> <evidence> [hook_name] [exit_code]
# outcome ∈ {blocked, advised, passed, skipped, bypassed}
#
# Caller pattern:
#   telemetry_log "RULE_ID" "blocked" "evidence" "$(basename "$0")" 2 || true
#   echo "⛔ message" >&2
#   exit 2
#
# G.3: telemetry_log MUST NOT mask the hook's intended exit. Always pipe || true.

HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"
HOOK_DIR="${HOOK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# Under bats with a real HOME — into the run's temp dir: test "blocks" inflated the production
# statistics (hook review 2026-10-03). A test that overrides HOME writes under it.
if [[ -z "${TELEMETRY_LOG_DIR:-}" && -n "${BATS_RUN_TMPDIR:-}" ]]; then
  case "$HOME" in
    "$BATS_RUN_TMPDIR"*|"${TMPDIR:-/tmp}"*|/tmp/*|/private/*|/var/folders/*) ;;
    *) TELEMETRY_LOG_DIR="$BATS_RUN_TMPDIR/rule-telemetry" ;;
  esac
fi
TELEMETRY_LOG_DIR="${TELEMETRY_LOG_DIR:-$HANDOFF_CTL_HOME/state/rule-telemetry}"
TELEMETRY_LOG_FILE="${TELEMETRY_LOG_FILE:-$TELEMETRY_LOG_DIR/events.jsonl}"

telemetry_log() {
  local rule_id="${1:?rule_id required}"
  local outcome="${2:?outcome required}"
  local evidence="${3:-}"
  local hook_name="${4:-${BASH_SOURCE[1]##*/}}"
  local exit_code="${5:-$?}"

  mkdir -p "$TELEMETRY_LOG_DIR" 2>/dev/null

  local session
  if [[ -f "$HOOK_DIR/lib/session-id.sh" ]]; then
    # shellcheck source=/dev/null
    source "$HOOK_DIR/lib/session-id.sh" 2>/dev/null
    session="$(get_session_id 2>/dev/null || echo unknown)"
  else
    session="unknown"
  fi

  local ts; ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  local run_id_field='null'
  local task_id_field='null'
  [[ -n "${TELEMETRY_RUN_ID:-}" ]] && run_id_field="\"$TELEMETRY_RUN_ID\""
  [[ -n "${TELEMETRY_TASK_ID:-}" ]] && task_id_field="\"$TELEMETRY_TASK_ID\""

  # Cut the raw text, not the finished JSON line: a cut after encoding lost the closing quote and
  # the log line stopped parsing with jq.
  if [[ ${#evidence} -gt 2000 ]]; then
    evidence="${evidence:0:2000}+"
  fi

  local evidence_json
  if command -v jq >/dev/null 2>&1; then
    evidence_json="$(printf '%s' "$evidence" | jq -Rs .)"
  else
    evidence_json="\"$(printf '%s' "$evidence" | sed 's/"/\\"/g')\""
  fi

  printf '{"ts":"%s","session":"%s","run_id":%s,"task_id":%s,"rule_id":"%s","source":"hook","outcome":"%s","evidence":%s,"metadata":{"hook":"%s","exit_code":%s}}\n' \
    "$ts" "$session" "$run_id_field" "$task_id_field" \
    "$rule_id" "$outcome" "$evidence_json" "$hook_name" "$exit_code" \
    >> "$TELEMETRY_LOG_FILE" 2>/dev/null || true
}
