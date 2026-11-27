#!/usr/bin/env bash
# stop-rewake-guard.sh — tells apart who extended the turn for Stop-hook controllers.
# stop_hook_active=true is set both by a controller's own block (a repeat would loop) and by an
# automatic wake-up after an API drop (Claude Code reports it as the same "Stop hook blocking error").
# Incident 2026-09-23: the final after a drop ended with a question, and both controllers silently
# skipped on stop_hook_active — the turn after the wake-up was invisible to them.
# A resumer leaves <sid>.rewake-pending; every controller counts it once, so its own block on the
# same marker cannot loop.

HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"

# stop_rewake_should_skip <stop_hook_active> <session_id> <consumer>
# 0 — skip (plain anti-loop), 1 — judge the turn: it was continued by a wake-up, not by a block.
stop_rewake_should_skip() {
  local dir="${CCW_STATE:-$HANDOFF_CTL_HOME/rewake}"
  local pending="$dir/$2.rewake-pending" seen="$dir/$2.rewake-seen-$3" t
  t=$(cat "$pending" 2>/dev/null)
  if [ "$1" != "true" ]; then
    # The marker is consumed by the first Stop after the wake-up: the woken turn may not have reached
    # Stop (the user interrupted it with a message), and a marker still alive by TTL would credit a
    # foreign block's continuation to the wake-up. Incident 2026-09-28, 2e16fdea: the marker at
    # 16:35:48 waited for a controller block at 16:49 and sent the continuation into an obligation.
    [[ "$t" =~ ^[0-9]+$ ]] && echo "$t" > "$seen" 2>/dev/null
    return 1
  fi
  [[ "$t" =~ ^[0-9]+$ ]] || return 0
  [ $(( $(date +%s) - t )) -lt "${STOP_REWAKE_TTL:-900}" ] || return 0
  [ "$(cat "$seen" 2>/dev/null)" = "$t" ] && return 0
  echo "$t" > "$seen" 2>/dev/null || return 0
  return 1
}

# Hooks that check the text of the answer (language, citations): stop_hook_active is also set by
# ANOTHER hook's block, and the continuation after it is a new answer that nobody would check.
# Incident 2026-10-25, 731a4e14: after a controller block the answer went out in English, and the
# language guard silently skipped on stop_hook_active.
# stop_own_block_skip <stop_hook_active> <session_id> <consumer>
# 0 — skip: the continuation follows this hook's own block (anti-loop, the marker is consumed),
# 1 — check.
stop_own_block_skip() {
  local own="${CCW_STATE:-$HANDOFF_CTL_HOME/rewake}/$2.own-block-$3"
  if [ "$1" = "true" ] && [ -f "$own" ]; then rm -f "$own"; return 0; fi
  rm -f "$own" 2>/dev/null
  return 1
}

# stop_own_block_mark <session_id> <consumer> — call before printing your own block.
stop_own_block_mark() {
  local dir="${CCW_STATE:-$HANDOFF_CTL_HOME/rewake}"
  mkdir -p "$dir" 2>/dev/null && : > "$dir/$1.own-block-$2"
}
