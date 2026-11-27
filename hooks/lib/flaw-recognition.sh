#!/usr/bin/env bash
# flaw-recognition.sh — facts for stop-handoff-control.sh: the user pointed at a flaw of the agent,
# and whether agent infrastructure (memory, hooks, rubric, skills, MCP, chronicle) was edited in the
# turn. The judge decides from them whether the lesson was recorded; the helper blocks nothing.
# The pattern is the union of a correction signal and a doubt/profanity signal plus direct
# complaints. A false positive is absorbed by the rubric: a flaw counts only when the complaint is
# about the agent's own behaviour.
# Bypass: touch $HANDOFF_CTL_HOME/skip-flaw-capture (TTL 30 min). Fail-open: any error → empty output.

HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"
FLAW_TTL_SEC="${FLAW_TTL_SEC:-10800}"

flaw_flagged() {
  printf '%s' "${1:-}" | perl -CSD -Mutf8 -0777 -ne '
    s/\s+/ /g;
    my $re = qr{
        (?<!\p{L})не\s(?:так|надо|делай|пиши|пишешь|думай|трогай|нужно)(?!\p{L})
      | переделай | поправь | неправильно
      | (?<!\p{L})опять(?!\p{L})
      | я\sже\s(?:говорил|писал|просил)
      | протупил | туп(?:ишь|ите) | не\sсправил | косяк
      | ты\s(?:вообще\s)?уверен | (?<!\p{L})уверен[аы]?
      | нафиг | зачем\sты | почему\sты\sне
      | (?<!\p{L})not\s(?:what\s(?:i|we)\s(?:asked|meant)|like\s(?:that|this)|the\sright\sway)
      | \bredo\b | \brework\b | \bfix\s+(?:it|that|this)\b | \bincorrect\b | \bwrong\b
      | /fail\b
      | (?<!\p{L})again(?!\p{L})
      | i\s(?:already\s)?(?:said|asked|told)
      | (?:you\s)?(?:failed|messed\s+up|screwed\s+up|broke(?:\sit)?|missed\s(?:it|that))
      | your\s+fault
      | are\s+you\s+sure | (?<!\p{L})(?:sure|really)\?(?!\p{L})
      | what\s+the\s+(?:hell|heck)|why\s+(?:did|didn.t|don.t)\s+you
      | (?<!\p{L})wtf(?!\p{L}) | (?<!\p{L})(?:bs|bullshit|crap)(?!\p{L})
      | stop\sdoing | don.?t\sdo
    }xi;
    exit 1 unless /$re/;
    my $from = $-[0] - 50; $from = 0 if $from < 0;
    print substr($_, $from, 120);
  ' 2>/dev/null
}

# $1 — JSON array of the turn's messages ($TURN from the controller). Empty → "unknown": without a
# transcript the absence of a fixation is not proven, and the judge must not return the turn.
infra_fixation() {
  local turn="${1:-}"
  [ -n "$turn" ] || { echo "unknown"; return 0; }
  printf '%s' "$turn" | jq -r '
    [ .. | objects | select(.type? == "tool_use")
      | if (.name == "Write" or .name == "Edit" or .name == "MultiEdit" or .name == "NotebookEdit") then
          (.input.file_path // .input.notebook_path // "") as $p
          | select($p | test("/\\.claude/(?:handoff-control/)?(projects/[^/]+/memory/[^/]+\\.md$|hooks/|rubrics?/|skills/|commands/|docs/[^/]+\\.md$|bin/|mcp/[^/]+/src/|CLAUDE\\.md$)|/\\.dev/[^/]+/journal\\.md$|/CLAUDE\\.md$|/AGENTS\\.md$"))
          | "\(.name) \($p | sub("^(?:/Users|/home)/[^/]+/"; "~/"))"
        elif .name == "Bash" then
          (.input.command // "") as $c
          | ($c | [match("(chronicle|kit) add|playbook new"; "g").string] | unique | .[]) as $m
          | "Bash \($m)"
        elif .name == "Skill" then
          select((.input.skill // "") | test("^(fail(:.*)?|gotha|required)$"))
          | "Skill \(.input.skill)"
        else empty end ]
    | unique | join("; ")' 2>/dev/null
}

# lesson_decision_problem <"Lesson: …" line> → empty when the contract holds, else the reason.
# The judge does not decide where the lesson goes: the hook checks the line against the file system,
# not against prose.
lesson_decision_problem() {
  local line="${1:-}" p f ln total bad="" seen=0
  [ -n "$line" ] || { printf 'the final has no "Lesson: …" line'; return 0; }
  case "$line" in
    *" blocker "*) return 0 ;;
    *" not needed "*) ;;
    *"→"*) ;;
    *) printf 'the lesson line does not follow the template'; return 0 ;;
  esac
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    seen=1
    p="${p/#\~/$HOME}"
    f="${p%:*}"
    ln="${p##*:}"
    if [ ! -f "$f" ]; then
      bad="no such file ${p}"
      continue
    fi
    total=$(wc -l <"$f" 2>/dev/null | tr -d ' ')
    if ! [[ "$ln" =~ ^[0-9]+$ ]]; then
      bad="line \"${p}\" is not a number"
      continue
    fi
    if [ -n "$total" ] && [ "$ln" -gt "$total" ]; then
      bad="line ${p} is past the end of the file"
    fi
    case "$f" in
      */docs/contributing.md | */README.md) bad="product documentation for humans — not a place for an agent lesson" ;;
    esac
  done < <(printf '%s' "$line" | command grep -oE '[^[:space:]()|,<>]+:[0-9]+' || true)
  [ -n "$bad" ] && {
    printf '%s' "$bad"
    return 0
  }
  [ "$seen" = 1 ] || printf 'no "path:line"'
  return 0
}

# flaw_state <state_dir> <sid> <prompt> <fixation> <decision> → the quote of the flaw or nothing.
# The <sid>.flaw-open marker lives for a TTL: the lesson is often recorded a turn or two after the
# complaint. The agent's decision (a "Lesson: …" line in the final) clears it, not just any infra
# edit: otherwise an unrelated Edit under hooks/ silenced the lesson requirement (grill 2026-11-16).
flaw_state() {
  local dir="$1" sid="$2" prompt="$3" fix="$4" decision="${5:-}" marker q ts now
  local skip="${FLAW_SKIP_FILE:-$HANDOFF_CTL_HOME/skip-flaw-capture}"
  if [ -f "$skip" ]; then
    local age=$(( $(date +%s) - $(stat -f %m "$skip" 2>/dev/null || echo 0) ))
    [ "$age" -lt 1800 ] && return 0
  fi
  [ -n "$dir" ] && [ -n "$sid" ] || return 0
  marker="$dir/$sid.flaw-open"
  now=$(date +%s)
  # A continuation after another Stop hook's block carries the same prompt: the lesson is recorded.
  local closed="$dir/$sid.flaw-closed" h
  h=$(printf '%s' "$prompt" | cksum | cut -d' ' -f1)
  q=$(flaw_flagged "$prompt") || q=""
  [ -n "$q" ] && [ "$(cat "$closed" 2>/dev/null)" = "$h" ] && q=""
  if [ -n "$q" ]; then
    mkdir -p "$dir" 2>/dev/null
    printf '%s\t%s\n' "$now" "$q" > "$marker" 2>/dev/null
  elif [ -f "$marker" ]; then
    IFS=$'\t' read -r ts q < "$marker"
    if [ $(( now - ${ts:-0} )) -ge "$FLAW_TTL_SEC" ]; then
      rm -f "$marker"
      q=""
    fi
  fi
  [ -n "$q" ] || return 0
  if [ -n "$decision" ]; then
    rm -f "$marker"
    mkdir -p "$dir" 2>/dev/null
    printf '%s' "$h" > "$closed" 2>/dev/null
  fi
  printf '%s' "$q"
}
