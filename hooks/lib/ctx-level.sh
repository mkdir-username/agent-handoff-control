#!/usr/bin/env bash
# ctx-level.sh — session context fill for Stop hooks.
# The percentage is written by statusline.sh (a ready value from Claude Code); here it is only read.
# Tiers: 1 — a hint about 50%, 2 — "NOW /restruct-plan, then /compact", 3 — the same and wait for /compact.

HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"
CTX_STATE_DIR="${CTX_STATE_DIR:-$HANDOFF_CTL_HOME/state/ctx}"
CTX_T1="${HANDOFF_CTL_CTX_T1:-43}"
CTX_T2="${HANDOFF_CTL_CTX_T2:-47}"
CTX_T3="${HANDOFF_CTL_CTX_T3:-55}"
CTX_MAX_AGE="${HANDOFF_CTL_CTX_MAX_AGE:-1800}"

ctx_pct() {   # $1 = sid, $2 = transcript_path (optional)
  local f="$CTX_STATE_DIR/$1.pct" m v cb
  [ -f "$f" ] || return 0
  m=$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null) || return 0
  [ $(( $(date +%s) - m )) -le "$CTX_MAX_AGE" ] || return 0
  # After /compact the file keeps the old percentage until statusline redraws it: the first Stop
  # after compaction would otherwise force a return in an already freed session.
  if [ -n "${2:-}" ] && [ -f "$2" ]; then
    cb=$(rg -F --no-filename '"subtype":"compact_boundary"' "$2" 2>/dev/null | tail -1 \
         | jq -r '.timestamp // empty | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601' 2>/dev/null)
    [[ "$cb" =~ ^[0-9]+$ ]] && [ "$cb" -ge "$m" ] && return 0
  fi
  v=$(head -c 8 "$f")
  [[ "$v" =~ ^[0-9]{1,3}$ ]] && echo "$v"
  return 0
}

ctx_tier() {
  local p="${1:-}"
  [[ "$p" =~ ^[0-9]+$ ]] || { echo 0; return; }
  if   [ "$p" -ge "$CTX_T3" ]; then echo 3
  elif [ "$p" -ge "$CTX_T2" ]; then echo 2
  elif [ "$p" -ge "$CTX_T1" ]; then echo 1
  else echo 0; fi
}

ctx_note() {
  local p="$1"
  case "$(ctx_tier "$p")" in
    1) printf '\n\nCONTEXT: %s%% full. At the 50%% mark MUST run /restruct-plan.' "$p" ;;
    2) printf '\n\nCONTEXT: %s%% full. MUST DIRECTIVE: put what is unfinished from this return into the plan NOW via /restruct-plan, do not do it in this turn — the directive outranks any "do it now" in this message, including demands of other hooks: put their substance into the plan too. After /restruct-plan the context is compacted automatically (ctx-autocompact mod) and work continues in the freed context: end the turn with the line "Plan updated, waiting for autocompact". Do not stop background work. A background result that arrives after /restruct-plan goes in as one line: chronicle add checklist "<what arrived and what to do with it>" --slug <task slug>. Repeating /restruct-plan injects the skill again at ~10k tokens.' "$p" ;;
    3) printf '\n\nCONTEXT: %s%% full. MUST: run /restruct-plan now and WAIT for /compact — start no new work, the directive outranks any "do it now" in this message, including demands of other hooks: put their substance into the plan too. Let background work run. Every background notification that wakes you before /compact goes in as one line: chronicle add checklist "<what arrived and what to do with it>" --slug <task slug>. Do not repeat /restruct-plan: it injects the skill again at ~10k tokens. Then wait for /compact again.' "$p" ;;
  esac
}

ctx_force_reason() {
  printf 'CONTEXT FULL (hook stop-handoff-control): from 55%% every turn ends with a plan update.%s' "$(ctx_note "$1")"
}

# Text typed by the user or delivered by a notification; tool_result does not count — otherwise
# rg output carrying those lines produced a false notification or a false /rp.
_CTX_UTEXT='def utext: .message.content
  | if type=="string" then . else ([ .[]? | select(.type=="text") | .text ] | join("")) end;'

ctx_last_rp_idx() {
  jq -r "$_CTX_UTEXT"'[ to_entries[]
           | select( (.value.type=="assistant"
                      and any(.value.message.content[]?;
                              .type=="tool_use" and .name=="Skill"
                              and ((.input.skill // "") | test("^(restruct-plan|rp)$"))))
                  or (.value.type=="user"
                      and (.value | utext | test("<command-name>/?(rp|restruct-plan)</command-name>"))) )
           | .key ] | max // -1' 2>/dev/null || echo -1
}

ctx_last_note_idx() {
  jq -r '[ to_entries[]
           | select(.value.type=="assistant"
                    and any(.value.message.content[]?;
                            .type=="tool_use" and .name=="Bash"
                            and ((.input.command // "") | test("(^|[;&|\n])[[:space:]]*([^[:space:];&|]*/)?chronicle add "))))
           | .key ] | max // -1' 2>/dev/null || echo -1
}

ctx_last_notif_idx() {
  jq -r "$_CTX_UTEXT"'[ to_entries[]
           | select(.value.type=="user"
                    and (.value | utext | sub("^\\s+"; "") | startswith("<task-notification>")))
           | .key ] | max // -1' 2>/dev/null || echo -1
}

# The .dev/<slug> folder the turn last wrote context/tasks/plan into: the ctx-autocompact mod continues it.
ctx_rp_dir() {
  jq -r '[ .[] | select(.type=="assistant") | .message.content[]?
           | select(.type=="tool_use" and (.name=="Write" or .name=="Edit"))
           | .input.file_path // empty
           | select(test("/\\.dev/[^/]+/(context|tasks|plan)\\.md$")) | sub("/[^/]+$"; "") ] | last // ""' 2>/dev/null
}
