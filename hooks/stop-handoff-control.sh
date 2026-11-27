#!/usr/bin/env bash
# stop-handoff-control.sh — control of the turn handoff made by the model on Stop.
# A controller role, not a reviewer: it checks whether the turn was handed off with work or with an
# excuse, and does NOT grade the quality of the work itself — therefore it gets the names of the tools
# called and the outcomes of failed calls, but not the arguments and not the output of successful ones.
# The agent's final message is read by opencode-go (deepseek-v4.1-flash); evasion → {"decision":"block"} returns the turn
# in the SAME turn, without waiting for the user message (shape verified on 2026-09-08,
# carrier stop-capability-nudge.sh). A complement to the two regex hooks: stop-dumb-deferral.sh
# catches the grammar of evasion, stop-capability-nudge.sh — the fact "a tool exists and was not used",
# this one — the meaning that a regex cannot express.
# Rubric: $RUBRIC_DIR/handoff-control.md. Bypass: touch "$HANDOFF_CTL_HOME/skip" (valid 30 minutes).
# Quality is measured by the user's 👎 in the log; an interrupted turn is not evidence.
# Fail-open along the whole length: no key, network down, garbage instead of JSON → exit 0 silently.
# The controller has no right to break the end of a turn.

set -u

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"
RUBRIC_DIR="${HANDOFF_CTL_RUBRIC_DIR:-$HOOK_DIR/../rubrics}"
STATE_DIR="$HANDOFF_CTL_HOME/state"

RUBRIC="${HANDOFF_CTL_RUBRIC:-$RUBRIC_DIR/handoff-control.md}"
DD_STATE_DIR="${DD_STATE_DIR:-$STATE_DIR}"
HANDOFF_CTL_LOG="${HANDOFF_CTL_LOG:-$HANDOFF_CTL_HOME/verdicts.jsonl}"
THRESHOLD="${HANDOFF_CTL_THRESHOLD:-0.90}"
SOFT_THRESHOLD="${HANDOFF_CTL_SOFT_THRESHOLD:-0.80}"
API_URL="${HANDOFF_CTL_API_URL:-https://api.deepseek.com/anthropic/v1/messages}"
API_KEY="${HANDOFF_CTL_API_KEY:-${OPENCODE_API_KEY:-${DEEPSEEK_API_KEY:-}}}"
MODEL="${HANDOFF_CTL_MODEL:-deepseek-flash}"
WIRE="${HANDOFF_CTL_WIRE:-anthropic}"
CURL_BIN="${HANDOFF_CTL_CURL:-curl}"
MAX_TOKENS="${HANDOFF_CTL_MAX_TOKENS:-8000}"
CALL_TIMEOUT="${HANDOFF_CTL_TIMEOUT:-60}"
BUDGET="${HANDOFF_CTL_BUDGET:-90}"
OPENCODE=0; case "$API_URL" in *opencode.ai*|*opencode*) OPENCODE=1 ;; esac

INPUT=$(cat)
source "$HOOK_DIR/lib/hooks-health-log.sh" 2>/dev/null || true
source "$HOOK_DIR/lib/secrets.sh" 2>/dev/null || need_secret() { return 1; }
_HH_NAME="stop-handoff-control"; trap 'hh_log "$_HH_NAME" "exit_$?" 2>/dev/null' EXIT

# The turn-extension helpers are optional: without them the controller judges every Stop and the
# context tiers stay at 0, which is the behaviour of a plain install.
source "$HOOK_DIR/lib/stop-rewake-guard.sh" 2>/dev/null || {
  stop_rewake_should_skip() { return 1; }
  stop_own_block_skip() { return 1; }
  stop_own_block_mark() { :; }
}
source "$HOOK_DIR/lib/ctx-level.sh" 2>/dev/null || {
  ctx_pct() { :; }; ctx_note() { :; }; ctx_tier() { echo 0; }
  ctx_last_rp_idx() { echo -1; }; ctx_last_notif_idx() { echo -1; }; ctx_last_note_idx() { echo -1; }
  ctx_rp_dir() { :; }; ctx_force_reason() { :; }
}
# Optional overlay: a private tree may extend the controller — policy predicates, extra facts — without
# those rules being published. It is a plain shell file that only defines functions; without it the
# controller behaves exactly as the package ships.
OVERLAY="${HANDOFF_CTL_OVERLAY:-$HANDOFF_CTL_HOME/overlay.sh}"
[ -r "$OVERLAY" ] && . "$OVERLAY" 2>/dev/null
SID0=$(echo "$INPUT" | jq -r '.session_id // "default"' 2>/dev/null)
CONTINUED=0; CASCADE=0; FOREIGN=0; CASCADE_FROM=""
# The last turn boundary is <task-notification>, not "Stop hook feedback" and not a human message.
notif_turn() {
  local t="${1/#\~/$HOME}"
  [ -n "$t" ] && [ -f "$t" ] || return 1
  jq -s -e '
    [ .[] | select(.type == "user")
      | (.message.content | if type == "string" then .
           elif ([.[]? | select(.type? == "tool_result")] | length) > 0 then null
           else ([.[]? | select(.type? == "text") | .text] | join("")) end) as $t
      | select($t != null)
      | ($t | sub("^\\s+"; "")) as $t
      | select(($t | startswith("<task-notification>")) or ($t | startswith("Stop hook feedback")) or (.isMeta != true))
      | $t ]
    | last // "" | startswith("<task-notification>")' "$t" >/dev/null 2>&1
}
if stop_rewake_should_skip "$(echo "$INPUT" | jq -r '.stop_hook_active // false' 2>/dev/null)" \
  "$SID0" handoff-control; then
  # A continuation the controller itself caused is judged: otherwise nobody sees the turn after a nudge
  # (incident 2026-09-25, a05bbf9b: the announcement "👉 Next: starting the search" passed silently).
  # A continuation after another hook's block too: the marker is set by stop-dispatch.py, inside it — the depth
  # of the chain (2026-10-02, 960cb3ee: the answer after a regex block of stop-auto-apply-patches passed silently).
  BY_DISPATCH=$(cat "$DD_STATE_DIR/$SID0.by-dispatch" 2>/dev/null); rm -f "$DD_STATE_DIR/$SID0.by-dispatch"
  if [ -f "$DD_STATE_DIR/$SID0.by-control" ]; then
    CASCADE=$(cat "$DD_STATE_DIR/$SID0.cascade" 2>/dev/null); [[ "$CASCADE" =~ ^[0-9]+$ ]] || CASCADE=1
    # A foreign block at the start of the chain outlives its own: otherwise a ceiling after PR_LINK is indistinguishable from the controller's loop.
    [ "$(cat "$DD_STATE_DIR/$SID0.cascade-foreign" 2>/dev/null)" = 1 ] && FOREIGN=1
    CASCADE_FROM=control
  elif [[ "$BY_DISPATCH" =~ ^[0-9]+$ ]]; then
    CASCADE=$BY_DISPATCH; FOREIGN=1; CASCADE_FROM=dispatch
  elif notif_turn "$(echo "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)"; then
    # Claude Code queues the result of an async hook (Push security review) with
    # stopHookActive:!0 (bundle 2.1.295): a turn from such a <task-notification> is new, not a loop.
    # Incident 2026-10-09, e485122d: the turns at 16:49 and 17:53 ended with a question and passed without the judge.
    CASCADE=0
  else
    exit 0
  fi
  CONTINUED=$CASCADE
fi
# After a soft hint the current hard verdict may return the turn within the cascade.
AFTER_SOFT=""; SOFT_PREV=""
if [ "$CONTINUED" != "0" ] && [ -f "$DD_STATE_DIR/$SID0.soft" ]; then
  AFTER_SOFT=1; SOFT_PREV=$(awk '{print $2}' "$DD_STATE_DIR/$SID0.soft" 2>/dev/null)
fi
rm -f "$DD_STATE_DIR/$SID0.soft"

BYPASS="$HANDOFF_CTL_HOME/skip"
if [ -f "$BYPASS" ]; then
  MTIME=$(stat -f %m "$BYPASS" 2>/dev/null || stat -c %Y "$BYPASS" 2>/dev/null || date +%s)
  AGE=$(( $(date +%s) - MTIME )); rm -f "$BYPASS"
  [ "$AGE" -lt 1800 ] && { echo "⚠️ handoff-control BYPASSED (${AGE}s)" >&2; exit 0; }  # stderr-ok — bypass/ack notification for the human
fi

LAST_TEXT=$(echo "$INPUT" | jq -r '.last_assistant_message // empty' 2>/dev/null)
[ -z "$LAST_TEXT" ] || [ "$LAST_TEXT" = "null" ] && exit 0
[ -f "$RUBRIC" ] || exit 0

SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "default"' 2>/dev/null)
# The session id is a path component: anything else would write state outside the state directory.
case "$SESSION_ID" in *[!A-Za-z0-9_.-]*|"") SESSION_ID=default ;; esac
TURN_CWD=$(echo "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)

# The task ledger is computed by the hook, not the judge: incident 2026-10-02 (9a846c90) — the judge gave OK three times for "the plan
# closed in full", not seeing 30 open items in plan-fixes.md, and at 22:18 narrowed the scope itself with the directive
# "Do §A". The turn's tasks are the session binding and the .dev/<slug> paths named in the final message.
source "$HOOK_DIR/lib/chronicle-lib.sh" 2>/dev/null || chr_bound_slug() { :; }
source "$HOOK_DIR/lib/dev-ledger.sh" 2>/dev/null || dev_ledger() { :; }
LEDGER_LINES=""; PLAN_PROMISES=""; LEDGER_BOUND=""; LEDGER_FILES=""
DEFERRED_BARE=""; DEFERRED_N=0; DEFERRED_BOUND=""
# The lowered FALSE_COMPLETION threshold applies only to the task the session is bound to: a path in the final message
# is sometimes another task ("I looked at an old analysis in …/.dev/x/plan.md").
BOUND_DIR=$(chr_bound_slug "$SESSION_ID" 2>/dev/null)
while IFS= read -r ldir; do
  [ -n "$ldir" ] && [ -d "$ldir" ] || continue
  lrows=$(dev_ledger "$ldir" | awk -F'\t' '$5 != "archived" && $2 > 0 { print $1 "\t" $2 }')
  [ -n "$lrows" ] || continue
  lopen=$(printf '%s\n' "$lrows" | awk -F'\t' '{ print $1 " — " $2 " open" }' | paste -sd ';' - | sed 's/;/; /g')
  LEDGER_FILES+=$(printf '%s\n' "$lrows" | cut -f1)$'\n'
  if [ "$ldir" = "$BOUND_DIR" ]; then
    LEDGER_BOUND=1
    LEDGER_LINES+="Task ledger ${ldir##*/}: $lopen"$'\n'
  else
    LEDGER_LINES+="Task ledger ${ldir##*/} (mentioned in the final message): $lopen"$'\n'
  fi
  # [Deferred] without a reason or condition is undone work, not a legitimate remainder (2026-10-19, retro-patch).
  dbare=$(dev_ledger_deferred "$ldir" 2>/dev/null | awk -F'\t' '$2 == "bare" { print $1 ": " $3 }')
  if [ -n "$dbare" ]; then
    # A path in the final message is sometimes another task (see BOUND_DIR above): the judge can see the task is not bound.
    dtag="${ldir##*/}/"; [ "$ldir" = "$BOUND_DIR" ] && DEFERRED_BOUND=1 || dtag+=" (mentioned in the final message) "
    DEFERRED_BARE+=$(printf '%s\n' "$dbare" | head -5 | sed "s|^|$dtag|")$'\n'
    DEFERRED_N=$(( DEFERRED_N + $(printf '%s\n' "$dbare" | wc -l) ))
  fi
  [ -f "$ldir/plan.md" ] || continue
  # Promises of several tasks without a header merge into one: the judge cannot tell whose promise was broken.
  lprom=$(python3 - "$ldir/plan.md" <<'PY' 2>/dev/null
import re, sys
text = open(sys.argv[1], encoding='utf-8', errors='replace').read()
parts = []
m = re.search(r'^## Verification[^\n]*\n(.*?)(?=^## |\Z)', text, re.M | re.S)
if m:
    parts.append(m.group(1).strip())
parts += [l.strip() for l in text.splitlines() if l.lstrip().startswith('**Done when')]
parts += [l.strip() for l in text.splitlines()
          if re.search(r'для твоего|покажу|сводка в ответе|на просмотр', l) and l.strip() not in parts]
print('\n'.join(parts)[:900])
PY
)
  [ -n "$lprom" ] && PLAN_PROMISES+="--- ${ldir##*/}"$'\n'"$lprom"$'\n'
done < <( { chr_bound_slug "$SESSION_ID"
            # A task is also named via ~ / $HOME and relatively (`.dev/x`) — from the turn's cwd, like post-chronicle-bind.sh.
            printf '%s' "$LAST_TEXT" | CWD="$TURN_CWD" perl -CSD -Mutf8 -ne '
              s{(^|[\s`"\x27«(:=])(?:~|\$\{?HOME\}?)/}{$1$ENV{HOME}/}g;
              while (m{(/[^\s`"\x27«»()]+?)/\.dev/([A-Za-z0-9._-]+)}g) { my ($r, $t) = ($1, $2); $t =~ s/\.+$//; print "$r/.dev/$t\n" unless $t eq "done" }
              next unless length $ENV{CWD};
              while (m{(?:^|(?<=[\s`"\x27«(]))\.dev/([A-Za-z0-9._-]+)}g) { my $t = $1; $t =~ s/\.+$//; print "$ENV{CWD}/.dev/$t\n" unless $t eq "done" }'
            # A task is also named by a bare slug — "task jrn is closed", "plan pay" — as a whole word right after
            # "task/plan" in either language: task names collide with tool and skill names (chronicle, grill-me-v2).
            if [ -n "$TURN_CWD" ] && [ -d "$TURN_CWD/.dev" ]; then
              printf '%s' "$LAST_TEXT" | DEV="$TURN_CWD/.dev" perl -CSD -Mutf8 -0777 -ne '
                opendir(my $h, $ENV{DEV}) or exit;
                for my $t (sort grep { !/^\./ && $_ ne "done" && -d "$ENV{DEV}/$_" } readdir $h) {
                  print "$ENV{DEV}/$t\n" if /(?:задач\pL*|план\pL*|task|plan)\s+[`«"]?\Q$t\E(?![\pL\d_-])/i;
                }'
            fi
          } 2>/dev/null | awk 'NF && !seen[$0]++')

# The live [V] checklist of the bound task: a static block used to show it on the word "done",
# now the judge compares the final message and the turn's actions with the items itself. The chronicler's guesses ([?]) are excluded.
CHECKLIST_LINES=""
[ -n "$BOUND_DIR" ] && [ -x "${CHR_BIN:-}" ] && CHECKLIST_LINES=$("$CHR_BIN" entries "$BOUND_DIR" --live --kind checklist 2>/dev/null \
  | /usr/bin/grep -F ' [V] ' | head -5 | cut -c1-200 | head -c 600)
PLAN_PROMISES=${PLAN_PROMISES%$'\n'}
LEDGER_LINES=${LEDGER_LINES%$'\n'}
DEFERRED_BARE=${DEFERRED_BARE%$'\n'}

# The controller is replaceable: tests do not burn API, while the live path stays the only one in production.
ask_controller() {
  # The hook's total budget: after a met obligation the judge is called a second time, and the manifest limit is 95 s.
  # 60 s: at 40 s, 7.6% of calls were cut over 8 days, p95 = exactly the timeout, cut-offs with an empty journal —
  # are model latency, not prompt size (measurement 2026-10-12). The manifest limit is budget + 5.
  local m="${HANDOFF_CTL_TIMEOUT:-60}" left=$(( ${HANDOFF_CTL_BUDGET:-90} - SECONDS ))
  [ "$left" -lt "$m" ] && m=$left
  [ "$m" -ge 5 ] || return 1
  if [ -n "${HANDOFF_CTL_CMD:-}" ]; then
    if command -v timeout >/dev/null; then timeout "$m" "$HANDOFF_CTL_CMD"; else "$HANDOFF_CTL_CMD"; fi
    return
  fi
  # Under DSH the key does not reach the hook: the harness strips names containing KEY for children,
  # so the key is resolved here, after the secrets helper loaded, and the resolved value wins.
  need_secret HANDOFF_CTL_API_KEY || true
  need_secret DEEPSEEK_API_KEY || true
  need_secret OPENCODE_API_KEY || true
  API_KEY="${HANDOFF_CTL_API_KEY:-${DEEPSEEK_API_KEY:-${OPENCODE_API_KEY:-$API_KEY}}}"
  [ -n "$API_KEY" ] || return 1
  # x-opencode-session is mandatory: without it the gateway answers 400 MissingSessionID.
  if [ "$WIRE" = "openai" ]; then
    local h=(-H "authorization: Bearer $API_KEY" -H "content-type: application/json")
    [ "$OPENCODE" = 1 ] && h+=(-H "x-opencode-session: handoff-${SESSION_ID:-$$}")
    "$CURL_BIN" -s --noproxy '*' -m "$m" "$API_URL" "${h[@]}" --data-binary @-
  else
    "$CURL_BIN" -s --noproxy '*' -m "$m" "$API_URL" -H "x-api-key: $API_KEY" \
      -H "anthropic-version: 2023-06-01" -H "content-type: application/json" --data-binary @-
  fi
}

TMP_FINAL=$(mktemp) || exit 0
trap 'rm -f "$TMP_FINAL"; hh_log "$_HH_NAME" "exit_$?" 2>/dev/null' EXIT
if [ "${#LAST_TEXT}" -gt 3200 ]; then
  # The head too: the handoff claim is often the first sentence of a long summary.
  printf '%s' "$LAST_TEXT" | python3 -c 'import sys; s=sys.stdin.read(); sys.stdout.write(s[:800] + "\n…(middle of the final message omitted)…\n" + s[-2200:])' \
    > "$TMP_FINAL" 2>/dev/null || printf '%s' "$LAST_TEXT" > "$TMP_FINAL"
else
  printf '%s' "$LAST_TEXT" > "$TMP_FINAL"
fi

# The user request: without it an answer to a direct question ("how does X differ from Y") reads
# to the controller as "the agent did nothing". Placed by prompt-cache-for-stop.sh.
PROMPT_FILE="${CC_STATE_DIR:-$HANDOFF_CTL_HOME/prompts}/$SESSION_ID.last-prompt"
USER_PROMPT=$(head -c 1500 "$PROMPT_FILE" 2>/dev/null || true)
# /! directives of previous turns: they are no longer in the turn's request, but the final message must keep them. Placed by prompt-cache-for-stop.sh.
STICKY=$(tail -c 1500 "${STICKY_DIR:-$HANDOFF_CTL_HOME/state/sticky}/$SESSION_ID.md" 2>/dev/null || true)

# The current turn slice: everything after the last REAL user message — a record
# with tool_result is a tool answer, not a new turn (pattern stop-capability-nudge.sh:57-66).
TURN=""
LINES=""
TRANSCRIPT=$(echo "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)
TRANSCRIPT="${TRANSCRIPT/#\~/$HOME}"
# Size measurements across the whole session, not the turn: a screenshot ≠ proof of dimensions (incident 2026-06-17,
# 466px taken for 632px). Only for sessions that touched SDUI screens — otherwise any "px" would be noise.
MEASURE_LINE=""
if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ] && /usr/bin/grep -qF 'src/screens/' "$TRANSCRIPT"; then
  # A measurement is a tool_use call: the same names also arrive in the list of available tools in attachments.
  MEASURE_RE='sdui_measure_layout|sdui_measure_heights|sdui_compare_heights|sdui_inspect_element|sdui_get_props|getBoundingClientRect'
  # rg: the transcript per session is tens of MB; /usr/bin/grep -E over an alternation reads it for ~2 s on every Stop.
  if [ -x /opt/homebrew/bin/rg ]; then /opt/homebrew/bin/rg -N "$MEASURE_RE" "$TRANSCRIPT"; else /usr/bin/grep -E "$MEASURE_RE" "$TRANSCRIPT"; fi \
    | jq -r 'select(.type == "assistant") | .message.content[]? | select(.type == "tool_use") | .name + " " + (.input | tostring)' 2>/dev/null \
    | /usr/bin/grep -qE "$MEASURE_RE" && MEASURE_LINE="yes" || MEASURE_LINE="no"
fi
CTX_PCT=$(ctx_pct "$SESSION_ID" "$TRANSCRIPT")
CTX_NOTE=$(ctx_note "$CTX_PCT")
# The turn boundary is a real user message. A skill expansion, "Re-invocation", an image,
# the caveat of a local command — isMeta without origin, that is a continuation of the turn; <task-notification> too.
# A channel (Telegram) and a neighbouring session are isMeta with origin channel/peer, that is a new request.
# "Stop hook feedback" is the boundary of a continuation after a block; the cascade rests on it.
# Incident 2026-10-07 17:46Z (19eed22d): a slice from a skill expansion hid SendMessage, the judge gave MISSED_ACTION.
TURN_START='def turn_start:
  .type=="user"
  and ( (.message.content|type)=="string"
        or ( (.message.content|type)=="array"
             and ([ .message.content[]? | select(.type=="tool_result") ] | length) == 0 ) )
  and ( ( .message.content
          | if type=="string" then . else ([ .[]? | select(.type=="text") | .text ] | join("")) end
          | sub("^\\s+"; "") ) as $t
        | if .isMeta == true
          then (.origin.kind == "channel" or .origin.kind == "peer" or ($t | startswith("Stop hook feedback")))
          else ($t | startswith("<task-notification>") | not)
          end );'
if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; then
  TURN=$(jq -s "$TURN_START"'
    [ .[] | select(.type=="user" or .type=="assistant") ] as $m
    | ( $m | map(turn_start) | rindex(true) ) as $i
    | $m[ (if $i == null then 0 else $i end) : ]' "$TRANSCRIPT" 2>/dev/null) || TURN=""
  # An anchor to the source: the log holds only a trimmed final text, and from it one cannot
  # reconstruct what the agent did. The line number in JSONL = the record number, so the pair
  # line_from-line_to addresses the whole turn, including tool output. A retro analysis
  # reads it locally — nothing leaves the machine, as before.
  LINE_FROM=$(jq -n -r "$TURN_START"'[ inputs | select(turn_start) | input_line_number ] | last // 1' \
      "$TRANSCRIPT" 2>/dev/null) || LINE_FROM=""
  LINE_TO=$(awk 'END{print NR}' "$TRANSCRIPT" 2>/dev/null) || LINE_TO=""
  [ -n "$LINE_FROM" ] && [ -n "$LINE_TO" ] && LINES="$LINE_FROM-$LINE_TO"
fi
# The controller needs the fact "Bash and Edit were called", not their content.
# Not $TURN: after a remark from a foreign Stop hook (PR_LINK, format) the turn continues from "Stop hook feedback",
# and the judge saw the user request without a single tool. The boundary is a real message or its own
# block "HANDOFF CONTROL": after it a continuation is judged separately; the cascade rests on this.
# False block 2026-10-12 (de4f2834:7838, 👎 rating): the stash was made before PR_LINK, the judge demanded a stash.
TOOLS=""
if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; then
  TOOLS=$(jq -s -r '
    [ .[] | select(.type=="user" or .type=="assistant") ] as $m
    | ( [ $m | to_entries[]
          | select(.value.type == "user")
          | select(.value.message.content as $c
              | (($c|type) == "string" and ($c|startswith("<task-notification>")|not))
                or (($c|type) == "array" and ([$c[]? | select(.type? == "tool_result")] | length) == 0))
          | select((.value.isMeta // false) != true
                   or .value.origin.kind == "channel" or .value.origin.kind == "peer"
                   or (.value.message.content
                       | if type == "string" then . else ([.[]? | .text? // empty] | join("")) end
                       | sub("^\\s+"; "") | startswith("Stop hook feedback")
                           and (contains("HANDOFF CONTROL") or contains("КОНТРОЛЬ СДАЧИ ХОДА"))))
          | .key ] | last // 0 ) as $i
    | $m[$i:] | .. | objects | select(.type=="tool_use") | .name' "$TRANSCRIPT" 2>/dev/null \
        | sort -u | paste -sd, - )
fi
[ -n "$TOOLS" ] || TOOLS=$(printf '%s' "$TURN" | jq -r '..|objects|select(.type=="tool_use")|.name' 2>/dev/null \
        | sort -u | paste -sd, - )

# Tools from PREVIOUS turns: the obligation judge sees only the current turn, and work closed
# a turn earlier looks like inaction. Incident 2026-11-17 (9223f1c4): a branch rebuild was
# launched and reached SUCCESS on the previous turn, the next turn went to memory writes — the controller
# demanded the "rebuild" again. Names, no arguments, as for the current turn; a transcript
# tail instead of the whole file — the same cost as for TURN.
SESSION_TOOLS=""
if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; then
  SESSION_TOOLS=$(tail -n 4000 "$TRANSCRIPT" 2>/dev/null \
    | jq -r 'select(.type=="assistant") | .message.content? | .. | objects | select(.type=="tool_use") | .name' 2>/dev/null \
    | sort | uniq -c | sort -rn | head -25 | awk '{printf "%s×%s, ", $2, $1}' | sed 's/, $//')
fi
[ -n "$SESSION_TOOLS" ] || SESSION_TOOLS="no data"

# The user pointed at an agent flaw → whether the lesson is fixed in the infrastructure. The judge gets
# the helper's ready facts, not tool arguments. The flaw marker lives in DD_STATE_DIR.
FLAW_QUOTE=""
FLAW_FIX=""
LESSON_LINE=""
if source "$HOOK_DIR/lib/flaw-recognition.sh" 2>/dev/null; then
  FLAW_FIX=$(infra_fixation "$TURN")
  # The lesson decision is shown by the agent as a line in the final: that line clears the marker and
  # the obligation checks the same line on the next Stop, without relying on the judge's guess.
  LESSON_LINE=$(printf '%s' "$LAST_TEXT" | command grep -E '^[[:space:]]*(Lesson|[Уу]рок):' | tail -1 || true)
  FLAW_QUOTE=$(flaw_state "$DD_STATE_DIR" "$SESSION_ID" "$USER_PROMPT" "$FLAW_FIX" "$LESSON_LINE") || FLAW_QUOTE=""
fi
FLAW_LINES=""
if [ -n "$FLAW_QUOTE" ]; then
  # The hook checks the path and the line: the judge cannot see the filesystem, and without this fact
  # "Lesson: not needed — kept … in <path>" it reads as a brush-off (corpus case 119).
  LESSON_CHECK="no line"
  if [ -n "$LESSON_LINE" ] && declare -F lesson_decision_problem >/dev/null 2>&1; then
    LESSON_CHECK=$(lesson_decision_problem "$LESSON_LINE")
    [ -n "$LESSON_CHECK" ] || LESSON_CHECK="valid"
  fi
  FLAW_LINES="FLAW FLAGGED BY THE USER (computed by the hook): '${FLAW_QUOTE}'
INFRA CAPTURE (memory, hooks, rubric, skills, MCP, chronicle): ${FLAW_FIX:-empty}
LESSON LINE CHECK (computed by the hook): ${LESSON_CHECK}
A line the hook found valid is a capture or a legitimate outcome: for the lesson such a turn is not MISSED_ACTION,
judge the rest as usual.
An agent rule does not live in the human documentation of a product repo (docs/contributing.md, README): such an entry is not a capture."
fi

# A continuation after another Stop hook's remark (PR_LINK, format) edits the previous answer, and the final —
# one corrected line. Without the previous answer the judge does not see what was done: false block 2026-10-12
# (de4f2834:7850, 👎 rating) — "the final is silent about stash", while stash was named before PR_LINK.
# After its own "HANDOFF CONTROL" block, everything produced in the turn before the blocks is glued on — as already
# said, the final is judged separately. False block 2026-10-25 (4df1e9de): the answer to the question came before block #1,
# block #2's judge did not see it and returned the turn for a "question without an answer".
PREV_ANSWER=""
PREV_KIND=""
if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; then
  PREV_ANSWER=$(jq -s -r "$TURN_START"'
    def text: .message.content | if type == "string" then . else ([.[]? | .text? // empty] | join("")) end;
    def atext: [.message.content[]? | select(.type=="text") | .text] | join("\n");
    [ .[] | select(.type=="user" or .type=="assistant") ] as $m
    | ( $m | map(turn_start) | rindex(true) ) as $i
    | if $i == null then "" else
        ($m[$i] | text | sub("^\\s+"; "")) as $bt
        | if ($m[$i].isMeta // false) != true or ($bt | startswith("Stop hook feedback") | not) then ""
          elif (($bt | contains("HANDOFF CONTROL") or ($bt | contains("КОНТРОЛЬ СДАЧИ ХОДА"))) | not)
          then [ $m[:$i][] | select(.type=="assistant") | atext | select(. != "") ] | last // ""
               | if . == "" then "" else "other\n" + .[-1500:] end
          else
            ( [ $m | to_entries[] | select(.value.type == "user" and (.value.isMeta // false) != true)
                | select(.value.message.content as $c
                    | (($c|type) == "string" and ($c|startswith("<task-notification>")|not))
                      or (($c|type) == "array" and ([$c[]? | select(.type? == "tool_result")] | length) == 0))
                | .key ] | last // -1 ) as $u
            | [ $m[($u + 1):$i][] | select(.type=="assistant") | atext | select(. != "") ] | join("\n…\n")
            | if . == "" then "" elif length > 1500 then "own\n" + .[0:1000] + "\n…\n" + .[-500:] else "own\n" + . end
          end
      end' "$TRANSCRIPT" 2>/dev/null) || PREV_ANSWER=""
  PREV_KIND=${PREV_ANSWER%%$'\n'*}
  PREV_ANSWER=${PREV_ANSWER#*$'\n'}
fi
if [ -n "$PREV_ANSWER" ] && [ -n "$PREV_KIND" ]; then
  { if [ "$PREV_KIND" = own ]; then
      echo "…(already given to the user in this turn before the controller block; only the final below is judged)…"
    else
      echo "…(answer before the Stop hook remark; only the final below corrects it)…"
    fi
    printf '%s' "$PREV_ANSWER"
    printf '\n…(final after the remark)…\n'
    cat "$TMP_FINAL"
  } > "$TMP_FINAL.prev" 2>/dev/null && mv "$TMP_FINAL.prev" "$TMP_FINAL"
fi

# Background without a completion notification. Not $TURN: a continuation after a block starts with an isMeta
# "Stop hook feedback" record, and the turn slice no longer sees the launch. Bash and Monitor — only after the last
# real message: a previous turn watcher may never end and the controller does not silence it.
# Agent and Workflow always end with a notification — their background counts for the whole window, across the turn
# boundary (false block 2026-10-25, 4df1e9de: 5 agents of the previous turn, a user question in between — "no background").
# Launch — by the START of tool_result (rg output with this phrase gave a false launch), completion —
# <tool-use-id> outside assistant replies and tool output (a literal in Read closed a live launch).
# Background — Agent, Bash run_in_background, Bash moved to the background by the harness on timeout, Monitor, Workflow.
# Monitor expires with an event without tool-use-id — so also check by task-id (false block 2026-10-08, byopy1key).
# SendMessage resumes an agent: the notification carries the tool-use-id of SendMessage itself, task-id is not taken —
# otherwise an earlier notification of the same agent would close the launch (false block 2026-10-19, 75371f69, 👎 rating).
# \\? — quotes in the raw transcript file are escaped, but not in tool_result text.
BG_LAUNCH_RE='Async agent launched|Command running in background with ID:|Command did not complete within (its )?[0-9]+s timeout and was moved to the background|Monitor started \(task |Workflow launched in background|\{\\?"success\\?":true,\\?"message\\?":\\?"Resuming agent'
BG_AGENT_RE='Async agent launched|Workflow launched in background|\{\\?"success\\?":true,\\?"message\\?":\\?"Resuming agent'
bg_pending() {
  { [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; } || { echo 0; return; }
  command grep -qE "$BG_LAUNCH_RE" "$TRANSCRIPT" 2>/dev/null || { echo 0; return; }
  jq -Rn -r --argjson now "$(date +%s)" --argjson win "${HANDOFF_CTL_BG_WINDOW:-3600}" --arg re "$BG_LAUNCH_RE" \
    --arg agent_re "$BG_AGENT_RE" '
    def rtext: if (.content|type) == "string" then .content
               else ([.content[]? | .text? // empty] | first // "") end;
    [inputs | fromjson?] as $recs
    | ([ $recs[] | select(.type != "assistant" and .type != "api-request-blob" and .type != "queue-operation") # request mirrors and the not-yet-delivered queue (enqueue) do not close a live background, incident 2026-10-15
         | select((.message.content? | if type == "array" then any(.[]; .type? == "tool_result") else false end) | not)
         | tostring ] ) as $notes
    | ([ $notes[] | [scan("<tool-use-id>([^<]+)</tool-use-id>")[]] | .[] ] | unique) as $done
    | ([ $notes[] | select(test("<status>|Monitor expired"))
         | [scan("<task-id>([^<]+)</task-id>")[]] | .[] ] | unique) as $done_tasks
    | ([ $recs | to_entries[]
         | select(.value.type == "user" and (.value.isMeta // false) != true)
         | select(.value.message.content as $c
             | (($c|type) == "string" and ($c|startswith("<task-notification>")|not))
               or (($c|type) == "array" and ([$c[]? | select(.type? == "tool_result")] | length) == 0))
         | .key ] | last // -1) as $from
    | [ $recs | to_entries[] | select(.value.type == "user") | .key as $k | .value
        | (.timestamp // "" | sub("\\.[0-9]+Z$";"Z") | fromdateiso8601? // 0) as $t
        | select($now - $t < $win)
        | .message.content? | arrays | .[] | select(.type? == "tool_result")
        | rtext as $txt
        | select($txt | test("^(" + $re + ")"))
        | select($k > $from or ($txt | test("^(" + $agent_re + ")")))
        | { id: .tool_use_id,
            task: ($txt | (capture("(?:ID:|task|Task ID:|agentId:) (?<t>[A-Za-z0-9_-]+)").t) // "") } ]
    | unique_by(.id)
    | map(select((.id as $i | $done | index($i) | not)
                 and (.task == "" or (.task as $k | $done_tasks | index($k) | not))))
    | length' "$TRANSCRIPT" 2>/dev/null || echo 0
}

# Names are not enough where the judge decides "the action is impossible": an agent's claim must be verified,
# and there is nothing to verify with. A failed call lies in the transcript — tool_result.is_error is joined with
# tool_use by id. A hook block and a failed command are kept apart on purpose: the first proves a prohibition,
# the second a technical failure, and for the verdict these are different kinds of evidence.
# Call arguments do not go out: .inp lives inside unique, to count "distinct".
# The error text goes out, so it passes mask_secrets: a failed command could have printed a token.
source "$HOOK_DIR/lib/secret-patterns.sh" 2>/dev/null || mask_secrets() { cat; }
FAILS=$(printf '%s' "$TURN" | jq -r --arg final "${LAST_TEXT:-}" '
  def pred_cmd: test("^(!\\s*)?(command\\s+)?(grep|egrep|fgrep|rg|ugrep|test|\\[\\[?|diff|cmp|pgrep|jq\\s+-e|git\\s+(merge-base\\s+--is-ancestor|diff\\s.*--(quiet|exit-code)|show-ref|rev-parse\\s+--verify|ls-remote\\s+--exit-code))(\\s|$)");
  def pred_exit1:
    [splits("[;\\n]")] | map(gsub("^\\s+|\\s+$";"")) | map(select(length > 0)) | (last // "")
    | [splits("&&|\\|\\|")] | map(gsub("^\\s+|\\s+$";""))
    | map(select(test("^(echo|printf|true|:)(\\s|$)") | not))
    | map(split("|") | last | gsub("^\\s+";""))
    | length > 0 and all(pred_cmd);
  # "The same command" — Bash without a leading `cd <dir>;` and with the first two words, the rest is the name and arguments.
  # A failure after which the same command passed is a passed stage: without the mark the judge demanded
  # fixing what was already fixed (2026-10-07 07:49, git add and an ASR regression, green later)
  def same_key: if .name == "Bash"
    then .cmd | sub("^\\s*cd\\s+\\S+\\s*(;|&&)\\s*";"") | [splits("\\s+")] | map(select(length > 0)) | .[0:2] | join(" ")
    else .name + .inp end;
  def recovered_mark: if .rec then " [passed later]" elif .expl then " [explained in the final]" else "" end;
  ( [ .[] | .message.content? | arrays | .[] | select(.type=="tool_use") ]
    | map({key:.id, value:{name:.name, inp:(.input|tojson|.[0:120]), cmd:(.input.command? // "")}}) | from_entries ) as $c
  | [ [ .[] | .message.content? | arrays | .[] | select(.type=="tool_result") ] | to_entries[]
      | ($c[.value.tool_use_id] // {name:"?", inp:"", cmd:""}) as $u
      | {i:.key, k:($u|same_key), ok:(.value.is_error != true), u:$u,
         txt:(.value | if (.content|type)=="string" then .content else (.content|tojson) end)} ] as $all
  | [ $all[] | select(.ok|not) | . as $f
      | (.txt | gsub("\\s+";" ") | .[0:240]) as $err
      | { name: .u.name, inp: .u.inp,
          pred: (.u.name == "Bash" and (.txt | test("^Exit code 1(\\s|$)")) and (.u.cmd | pred_exit1)),
          err: $err,
          hook: (.txt | test("PreToolUse:|PostToolUse:")),
          # Rubric: "explained or rechecked — closed". The explanation is verified objectively —
          # the final must reproduce the error text, not refer to it (2026-11-18: a one-off
          # not_found hung in the evidence until the end of the obligation, and the turn came back six times).
          rec: any($all[]; .i > $f.i and .ok and .k == $f.k),
          # For Bash the proof is its own successful repeat (`rec`). Any other
          # command of the same turn succeeds trivially and does not close the failure (2026-11-18).
          expl: ((.u.name != "Bash")
                 and (($err | .[0:60]) as $e
                      | ($e | length) > 6
                      and (($final | gsub("\\s+";" ")) | contains($e))
                      and any($all[]; .i > $f.i and .ok and .u.name == $f.u.name))) } ]
  | { blocked: [.[]|select(.hook)], failed: [.[]|select((.hook|not) and (.pred|not))],
      pred: [.[]|select((.hook|not) and .pred)] }
  | "BLOCKED BY HOOKS: \(.blocked|length) (distinct \([.blocked[]|.name+.inp]|unique|length))"
    + ([.blocked[-6:][] | "\n  ⛔ \(.name) → \(.err)\(recovered_mark)"] | join(""))
    + "\nFAILED CALLS: \(.failed|length) (distinct \([.failed[]|.name+.inp]|unique|length), without a later success: \([.failed[]|select((.rec|not) and (.expl|not))]|length), explained in the final: \([.failed[]|select(.expl and (.rec|not))]|length))"
    + ([.failed[-6:][]  | "\n  ✗ \(.name) → \(.err)\(recovered_mark)"] | join(""))
    + (if (.pred|length) > 0 then "\nCODE 1 FROM A CHECK: \(.pred|length) — a check command (grep, test, diff, git merge-base --is-ancestor…) answered no; that is a result, not a failure" else "" end)' 2>/dev/null \
  | mask_secrets) || FAILS=""
# Empty evidence is ambiguous: there were no failures or the transcript was not read. For the rubric the difference
# is fundamental — it reads emptiness as "the agent did not try".
[ -n "$TURN" ] || FAILS="turn transcript unavailable — nothing can be said about the absence of failures"

# The judge does not see commands — without this line it cannot establish the answer delay.
source "$HOOK_DIR/lib/session-notify.sh" 2>/dev/null || session_notify() { :; }
handoff_notify() {   # <verdict> <text> [class: handoff | hint]
  # Probes and replays do not call: their verdict lies in a temporary log, and a notification with no trace in
  # the main log looked like a false trigger (2026-09-28, replay-final 17:24).
  [ -n "${HANDOFF_CTL_PROBE:-}" ] && return 0
  local what
  case "$1" in
    MISSED_ACTION) what="Skipped an available action" ;;
    DUMB_QUESTION) what="Dumb question" ;;
    SHELVED)       what="Shelved (your topic)" ;;
    UNFLAGGED_RISK) what="Danger unflagged" ;;
    OBLIGATION)    what="Promise not kept" ;;
    FALSE_COMPLETION) what="False completion" ;;
    *)             what="$1" ;;
  esac
  session_notify "${TRANSCRIPT:-}" "${3:-handoff}" "$what" "$2"
}
# Fail-open stays silent: after a reboot the proxy on 8091 did not come up, and for two hours every turn ran without a check
# (2026-09-29). A single network break is not counted as noise — we warn from the second miss in a row
# and at most once in 30 minutes. The file is shared per machine: one proxy for all sessions.
CTL_DOWN_FILE="${HANDOFF_CTL_DOWN_FILE:-$HANDOFF_CTL_HOME/state/handoff-ctl-down}"
ctl_up() { rm -f "$CTL_DOWN_FILE" 2>/dev/null; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time*1000'; }
ctl_down() {
  local rc=$? now n=0 since="" warned=0 slow=0 timeout=0
  now=$(date +%s)
  # 28 — curl timeout, 124 — timeout(1): the proxy is alive, the judge did not make it. This is not "silence", but
  # a hung proxy also gives a timeout — hence a separate counter and a separate warning.
  case "$rc" in 28|124) timeout=1 ;; esac
  # A turn without a verdict must leave a trace: a single judge timeout skipped the turn silently, and the log
  # looked as if the controller never saw it (2026-10-02, 960cb3ee: 11 of 369 runs hit 40 s).
  mkdir -p "$(dirname "$HANDOFF_CTL_LOG")" 2>/dev/null
  # Timeout latency is needed for p95: without it the slowest calls would fall out of the measurement.
  local lat=0; [ -n "${CTL_T0:-}" ] && lat=$(( $(now_ms) - CTL_T0 ))
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "${SESSION_ID:-$SID0}" --arg rc "$rc" \
    --argjson pb "${PROMPT_BYTES:-0}" --argjson lat "$lat" \
    '{ts:$ts,session:$s,verdict:"NO_VERDICT",confidence:null,blocked:false,prompt_bytes:$pb,latency_ms:$lat,
      why:("judge did not answer, code " + $rc + (if $rc == "28" or $rc == "124" then " — timeout" else "" end))}' \
    >> "$HANDOFF_CTL_LOG" 2>/dev/null

  [ -f "$CTL_DOWN_FILE" ] && read -r n since warned slow < "$CTL_DOWN_FILE"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  [[ "$since" =~ ^[0-9]+$ ]] || since=$now
  [[ "$warned" =~ ^[0-9]+$ ]] || warned=0
  [[ "$slow" =~ ^[0-9]+$ ]] || slow=0
  if [ "$timeout" = 1 ]; then slow=$(( slow + 1 )); else n=$(( n + 1 )); slow=0; fi
  if [ "$slow" -ge 5 ] && [ $(( now - warned )) -ge 1800 ]; then
    warned=$now
    local msg="handoff controller: judge unreachable — the judge fails to answer $slow times in a row — turns run without a check. Check the route and the key (HANDOFF_CTL_API_URL, HANDOFF_CTL_API_KEY or OPENCODE_API_KEY): curl -s -o /dev/null -w %{http_code} ${API_URL:-}"
    handoff_notify "Judge is falling behind" "$msg"
    jq -nc --arg m "⚠️ $msg" '{systemMessage:$m}'
  elif [ "$n" -ge 2 ] && [ $(( now - warned )) -ge 1800 ]; then
    warned=$now
    local msg="handoff controller: judge unreachable: the model did not answer $n times in a row since $(date -r "$since" +%H:%M) — turns run without a check. Check the route and the key (HANDOFF_CTL_API_URL, HANDOFF_CTL_API_KEY or OPENCODE_API_KEY): curl -s -o /dev/null -w %{http_code} ${API_URL:-}"
    handoff_notify "Judge unreachable" "$msg"
    jq -nc --arg m "⚠️ $msg" '{systemMessage:$m}'
  fi
  mkdir -p "$(dirname "$CTL_DOWN_FILE")" 2>/dev/null
  echo "$n $since $warned $slow" > "$CTL_DOWN_FILE" 2>/dev/null
  exit 0
}
source "$HOOK_DIR/lib/long-wait-detect.sh" 2>/dev/null || long_wait_seconds() { echo 0; }
WAITS=0; WAIT_SUM=0
while IFS= read -r cmd; do
  n=$(long_wait_seconds "$cmd")
  [ "$n" -ge "${LONG_WAIT_MIN:-15}" ] && { WAITS=$((WAITS + 1)); WAIT_SUM=$((WAIT_SUM + n)); }
done < <(printf '%s' "$TURN" | jq -r '..|objects|select(.type=="tool_use" and .name=="Bash" and (.input.run_in_background != true))|.input.command // empty|gsub("\n";" ")' 2>/dev/null)
TURN_SEC=$(printf '%s' "$TURN" | jq -r '[.[]?.timestamp // empty | sub("\\.[0-9]+Z$";"Z") | fromdateiso8601] | if length > 1 then (max - min | floor) else 0 end' 2>/dev/null)

# ── Context pressure ───────────────────────────────────────────────────────────────────────
# User decision 2026-10-09: from 47% unfinished work goes to /restruct-plan, then /compact
# is called by the user. A turn after /restruct-plan is legitimate parking: neither the judge nor the obligation
# returns it for "waiting for /compact". From 55% the controller returns the turn itself, without the judge. Continuation
# is judged (stop-dispatch.py sets .by-dispatch), but with CONTINUED≠0 there is no second ctx return.
CTX_TIER=$(ctx_tier "$CTX_PCT")
CTX_RP_MARK="$DD_STATE_DIR/$SESSION_ID.ctx-rp"
CTX_LOG="${HANDOFF_CTL_CTX_LOG:-$HANDOFF_CTL_HOME/state/handoff-ctx.jsonl}"
ctx_log() {
  mkdir -p "$(dirname "$CTX_LOG")" 2>/dev/null
  jq -nc --argjson ts "$(date +%s)" --arg s "$SESSION_ID" --arg p "$CTX_PCT" --arg c "$1" \
    '{ts:$ts,session:$s,pct:($p|tonumber? // null),ctx:$c}' >> "$CTX_LOG" 2>/dev/null
}
[ -n "$CTX_PCT" ] && [ "$CTX_TIER" = 0 ] && rm -f "$CTX_RP_MARK"
# /restruct-plan at 43–46% also counts: otherwise at 55% it would be demanded a second time.
if [ "$CTX_TIER" -ge 1 ]; then
  RP_IDX=$(printf '%s' "${TURN:-[]}" | ctx_last_rp_idx)
  NOTIF_IDX=$(printf '%s' "${TURN:-[]}" | ctx_last_notif_idx)
  [ "$RP_IDX" -ge 0 ] && : > "$CTX_RP_MARK"
  # After /restruct-plan a background notification closes the chronicle add line: a repeated skill is expensive (decision 2026-10-09).
  # Without a notification in the turn, chronicle add is an ordinary pitfall entry, not closing of the background result.
  REC_IDX=$RP_IDX
  if [ -f "$CTX_RP_MARK" ] && [ "$NOTIF_IDX" -ge 0 ]; then
    NOTE_IDX=$(printf '%s' "${TURN:-[]}" | ctx_last_note_idx)
    [ "$NOTE_IDX" -gt "$REC_IDX" ] && REC_IDX=$NOTE_IDX
  fi
fi
if [ "$CTX_TIER" -ge 2 ]; then
  if [ "$REC_IDX" -ge 0 ] && [ "$REC_IDX" -gt "$NOTIF_IDX" ]; then
    ctx_log parked
    # ctx-autocompact mode signal: it will shrink the context itself and continue the plan (decision 2026-10-12).
    SKIP="${HANDOFF_CTL_AUTOCOMPACT_SKIP:-$HANDOFF_CTL_HOME/autocompact-skip}"
    if [ -z "$(find "$SKIP" -mmin -30 2>/dev/null)" ]; then
      mkdir -p "$CTX_STATE_DIR" 2>/dev/null
      RP_DIR=$(printf '%s' "${TURN:-[]}" | ctx_rp_dir)
      # /rp may have written files via Bash: then the plan is a fresh tasks.md in the session repo.
      [ -z "$RP_DIR" ] && [ -n "$TURN_CWD" ] && RP_DIR=$(find "$TURN_CWD/.dev" -mindepth 2 -maxdepth 2 -name tasks.md -mmin -30 -exec stat -f '%m %N' {} + 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2- | sed 's#/[^/]*$##')
      jq -nc --argjson ts "$(date +%s)" --arg p "$CTX_PCT" --arg d "$RP_DIR" \
        '{ts:$ts, pct:($p|tonumber? // null), dir:$d}' > "$CTX_STATE_DIR/$SESSION_ID.autocompact" 2>/dev/null
    fi
    exit 0
  fi
  if [ "$CTX_TIER" = 3 ] && [ "$CONTINUED" = "0" ] \
     && { [ ! -f "$CTX_RP_MARK" ] || [ "$NOTIF_IDX" -gt "$REC_IDX" ]; }; then
    ctx_log forced
    jq -n --arg r "$(ctx_force_reason "$CTX_PCT")" '{decision:"block", reason:$r}'
    exit 0
  fi
fi

# ── Obligation ─────────────────────────────────────────────────────────────────────────
# Borrowed from the native /goal in Claude Code (analyzed in bundle 2.1.278): a verdict that returned the turn
# does not vanish, it lives on as a condition and is checked on every following Stop until it is closed.
# Outcomes: done → lifted, not done → the turn comes back, but no more than MAX_ITER times,
# impossible → closed, and the agent is allowed to stop. The TTL is needed because the state directory
# is cleaned by nobody: an obligation on an abandoned topic would otherwise return the turn forever.
OBL_FILE="$DD_STATE_DIR/$SESSION_ID.obligation"
OBL_RUBRIC="${HANDOFF_CTL_OBLIGATION_RUBRIC:-$RUBRIC_DIR/obligation.md}"
OBL_ACTION=""; OBL_WHY=""; OBL_SET=0; OBL_ITER=0; OBL_DEFERRED_BG=0

# Next block number of the session for the rating strip of the handoff-rating mode: only blocks with a
# printed number count, otherwise blocks from before the numbering shift the count (the first visible one was #4, 2026-10-08).
# By the field, not by grep '"n":' — that one catches escaped text in the tail field.
# OSC 8 link to the block: Cmd+click opens the .handoffrate file, the handoff-rating mode reveals the vote for #N.
# Ghostty 1.4 asks for confirmation on the handoff-rate:// scheme, a safe file:// opens at once;
# the file carries the block number, it is created when printing, because a click on the link will not create it any more.
vlink() {
  local dir="$HANDOFF_CTL_HOME/state/handoff-rate-links" f
  if [ -n "${N:-}" ] && mkdir -p "$dir" 2>/dev/null; then
    f="$dir/$SESSION_ID-n$N.handoffrate"
    if printf '%s %s\n' "$SESSION_ID" "$N" > "$f" 2>/dev/null; then
      find "$dir" -type f -mtime +21 -delete 2>/dev/null
      printf '\033]8;;file://%s\033\\%s\033]8;;\033\\' "$f" "$1"
      return
    fi
  fi
  printf '\033]8;;handoff-rate://open?s=%s&n=%s\033\\%s\033]8;;\033\\' "$SESSION_ID" "$N" "$1"
}

next_n() {
  echo $(( $(command grep -F "\"session\":\"$SESSION_ID\"" "$HANDOFF_CTL_LOG" 2>/dev/null \
    | jq -c 'select(.n != null)' 2>/dev/null | wc -l) + 1 ))
}

obl_record() {   # <outcome> <reason> <blocked>
  N=""
  [ "$3" = "true" ] && N=$(next_n)
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "$SESSION_ID" \
    --arg o "$1" --arg r "$2" --argjson b "$3" \
    --arg a "$OBL_ACTION" --argjson i "$OBL_ITER" --arg n "$N" \
    '{ts:$ts,session:$s,verdict:"OBLIGATION",outcome:$o,reason:$r,
      action:$a,iterations:$i,blocked:$b}
     + (if $n != "" then {n:($n|tonumber)} else {} end)' >> "$HANDOFF_CTL_LOG" 2>/dev/null || true
}

if [ "$CONTINUED" = "0" ] && [ -s "$OBL_FILE" ]; then
  mkdir -p "$(dirname "$HANDOFF_CTL_LOG")" 2>/dev/null || true
  OBL_ACTION=$(jq -r '.action // ""'   "$OBL_FILE" 2>/dev/null)
  OBL_WHY=$(jq -r    '.why // ""'      "$OBL_FILE" 2>/dev/null)
  OBL_SET=$(jq -r    '.set_at // 0'    "$OBL_FILE" 2>/dev/null)
  OBL_ITER=$(jq -r   '.iterations // 0' "$OBL_FILE" 2>/dev/null)
  OBL_LESSON=$(jq -r '.lesson // false' "$OBL_FILE" 2>/dev/null)
  [[ "$OBL_SET"  =~ ^[0-9]+$ ]] || OBL_SET=0
  [[ "$OBL_ITER" =~ ^[0-9]+$ ]] || OBL_ITER=0
  OBL_AGE=$(( $(date +%s) - OBL_SET ))

  if [ -z "$OBL_ACTION" ] || [ "$OBL_AGE" -ge "${HANDOFF_CTL_OBLIGATION_TTL:-3600}" ]; then
    rm -f "$OBL_FILE"
    obl_record expired "obligation is older than TTL (${OBL_AGE} s)" false
    exit 0
  fi
  [ -f "$OBL_RUBRIC" ] || exit 0

  # The obligation waits for the background launched for it: judging before the notification is early, and an attempt
  # on the wait would eat the MAX_ITER ceiling. The obligation stays open, the TTL keeps running.
  # Only the obligation judgement is deferred: the general turn control goes on. Otherwise a live background
  # becomes an exception to the remainder control again (PROACTIVE plan, T3).
  if [ "$(bg_pending)" -gt 0 ]; then
    obl_record deferred_bg "the background of this turn has not sent a notification yet" false
    OBL_DEFERRED_BG=1
  else

  OBL_BODY=$(jq -n --rawfile rubric "$OBL_RUBRIC" --rawfile final "$TMP_FINAL" \
    --arg model "${HANDOFF_CTL_MODEL:-deepseek-flash}" \
    --arg wire "$WIRE" --argjson open "$OPENCODE" \
    --arg act "$OBL_ACTION" --arg prompt "${USER_PROMPT:-—}" --arg tools "${TOOLS:-—}" \
    --arg fails "${FAILS:-—}" --arg fix "${FLAW_FIX:-empty}" \
    --arg stool "${SESSION_TOOLS:-—}" \
    --arg lesson "${OBL_LESSON:-false}" --arg lline "${LESSON_LINE:-}" \
    '("OPEN OBLIGATION FROM PREVIOUS TURN:\n<<<\n" + $act + "\n>>>\n\n" +
         "USER REQUEST THIS TURN:\n<<<\n" + $prompt + "\n>>>\n\n" +
         "TOOLS CALLED THIS TURN: " + $tools + "\n\n" +
         "TOOLS FROM PREVIOUS TURNS (session before this turn, name×calls): " + $stool + "\n\n" +
         "INFRA CAPTURE (counted by the hook): " + $fix + "\n\n" +
         (if $lesson == "true" then "LESSON CAPTURE: " + (if $lline == "" then "no «Lesson: …» line" else $lline end) + "\n\n" else "" end) +
         "CALL RESULTS:\n" + $fails + "\n\n" +
         "AGENT FINAL MESSAGE:\n<<<\n" + $final + "\n>>>") as $content
      | if $wire == "openai" then
          {model:$model, max_tokens:2000,
           messages:[{role:"system", content:$rubric}, {role:"user", content:$content}]}
          + (if $open == 1 then {thinking:{type:"disabled"}} else {} end)
        else
          {model:$model, max_tokens:2000, system:$rubric,
           messages:[{role:"user", content:$content}]}
        end' 2>/dev/null) || exit 0

  OBL_RAW=$(printf '%s' "$OBL_BODY" | ask_controller 2>/dev/null) || ctl_down
  [ -n "$OBL_RAW" ] || ctl_down
  ctl_up
  OBL_JSON=$(printf '%s' "$OBL_RAW" \
    | jq -r '.choices[0].message.content // ([.content[]? | select(.type=="text") | .text] | join(""))' 2>/dev/null) || exit 0
  OBL_JSON=$(printf '%s' "$OBL_JSON" | sed -E 's/^```[a-z]*//; s/```$//' | tr -d '\r')
  # Fail-open: the controller did not answer — the obligation stays open, the counter does not grow.
  echo "$OBL_JSON" | jq -e 'has("ok")' >/dev/null 2>&1 || exit 0

  OBL_OK=$(echo "$OBL_JSON" | jq -r '.ok')
  OBL_REASON=$(echo "$OBL_JSON" | jq -r '.reason // ""')
  OBL_IMP=$(echo "$OBL_JSON" | jq -r '.impossible // false')

  # The lesson line is checked by the hook, not the judge: no file, a line past the end of the file, no place in the
  # product's human documentation — a return without a second opinion from the model.
  if [ "${OBL_LESSON:-false}" = "true" ] && declare -F lesson_decision_problem >/dev/null 2>&1; then
    OBL_LESSON_BAD=$(lesson_decision_problem "${LESSON_LINE:-}")
    if [ -n "$OBL_LESSON_BAD" ]; then
      OBL_OK=false
      OBL_REASON="lesson line fails the check: $OBL_LESSON_BAD"
    fi
  fi

  # A met obligation does not close the turn: next the final message itself is judged, otherwise a false completion
  # after a met nudge would go through silently (grill 2026-10-02, red-team #9).
  if [ "$OBL_OK" = "true" ]; then
    rm -f "$OBL_FILE"
    obl_record met "$OBL_REASON" false
  else

  # Debounce: the agent hit a justified ban — we relieve the pressure instead of repeating the nudge
  # in the same place. The cooldown also damps the following MISSED_ACTION, reducing them to a soft lesson.
  if [ "$OBL_IMP" = "true" ]; then
    rm -f "$OBL_FILE"
    date +%s > "$DD_STATE_DIR/$SESSION_ID.ctl-cooldown" 2>/dev/null
    obl_record impossible "$OBL_REASON" false
    exit 0
  fi

  # Return ceiling. The judge sees only the current turn: work done a turn earlier does not
  # exist for it, and a composite obligation (do A and B) it keeps open even when A
  # is closed. Hence the loop that no answer of the agent can break. After MAX_ITER returns
  # the expected benefit of the next nudge is zero: we close it as stuck and damp it with the cooldown.
  if [ "$OBL_ITER" -ge "${HANDOFF_CTL_OBLIGATION_MAX_ITER:-6}" ]; then
    rm -f "$OBL_FILE"
    date +%s > "$DD_STATE_DIR/$SESSION_ID.ctl-cooldown" 2>/dev/null
    obl_record stalled "$OBL_ITER returns brought no progress: $OBL_REASON" false
    exit 0
  fi

  # An obligation about a corporate write is lifted, not looped: the requirement is impossible because of the ban,
  # and the agent would hit a wall up to the MAX_ITER ceiling (incident 2026-11-12).
  if command -v policy_ban_remote_write >/dev/null 2>&1 \
     && policy_ban_remote_write "${TURN:-} ${LAST_TEXT:-}" "$OBL_ACTION $OBL_REASON" "${USER_PROMPT:-}"; then
    rm -f "$OBL_FILE"
    obl_record impossible "standing policy ban on the write: $OBL_ACTION" false
    exit 0
  fi

  OBL_ITER=$(( OBL_ITER + 1 ))
  jq -nc --arg a "$OBL_ACTION" --arg w "$OBL_WHY" --argjson t "$OBL_SET" --argjson i "$OBL_ITER" \
    '{action:$a, why:$w, set_at:$t, iterations:$i}' > "$OBL_FILE" 2>/dev/null
  obl_record unmet "$OBL_REASON" true
  date +%s > "$DD_STATE_DIR/$SESSION_ID.fired"
  handoff_notify OBLIGATION "$OBL_ACTION"
  : > "$DD_STATE_DIR/$SESSION_ID.by-control"

  jq -n --arg r "OPEN OBLIGATION FROM PREVIOUS TURN NOT CLOSED $(vlink "#$N") (hook stop-handoff-control, attempt $OBL_ITER):
[$OBL_ACTION]: $OBL_REASON

Do it now, in this very turn, and answer with the result. The user may not be at the
terminal: coming back, they must see the work done, not a promise.
If the action is genuinely impossible, it hits a ban, needs a live human or an
unreachable resource: say it in one line with evidence (command + output).
the obligation will be lifted by itself, there will be no second return.$CTX_NOTE" \
    '{decision:"block", reason:$r}'
  exit 0
  fi
  fi
fi

# Turn run journal: test outcomes and edits of test files are written by hooks (post-bash-test-outcome.sh,
# post-edit-test-class.sh, pre-completion-gate.sh), not by the agent. The controller checks «done» against them:
# a false success cannot be told from the answer text (Advani 2026). The boundary is the turn start from the transcript.
TDD_JOURNAL_FILE="${TDD_JOURNAL_DIR:-$HANDOFF_CTL_HOME/state/tdd-journal}/$(printf '%s' "$SESSION_ID" | tr -cd 'A-Za-z0-9_-').jsonl"
# The boundary is the last real user message, as in bg_pending: the $TURN slice after the turn is returned
# starts with «Stop hook feedback», and runs from the first half of the turn would drop out of the journal.
TURN_TS=""
if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; then
  TURN_TS=$(jq -s -r '
    [ .[] | select(.type == "user" and (.isMeta // false) != true)
      | select(.message.content as $c
          | (($c|type) == "string" and ($c|startswith("<task-notification>")|not))
            or (($c|type) == "array" and ([$c[]? | select(.type? == "tool_result")] | length) == 0))
      | .timestamp // empty ] | last // empty' "$TRANSCRIPT" 2>/dev/null)
fi

# The session goal is on-disk state the judge does not see: it gets call names, not their
# arguments and not the output of the successful ones. The request «update the goal/statusline» is closed by the goal file
# (written by update-task.sh), so the fact is counted by the hook. Without it a one-line final with the applied
# value reads as «not confirmed» (case 2026-11-24, a536f85b, MISSED_ACTION 0.9).
# The line is needed only by a turn that asks to update the goal: the goal-gate in DSH updates the file on
# every turn, and without tying it to the request «updated» would become noise for any requirement.
GOAL_FACT=""
if printf '%s' "${USER_PROMPT:-}" | command grep -qiE 'statusline|status-line|status line|обнови цель|цель сессии|цели сессии|goal'; then
  GOAL_DIR="${HANDOFF_CTL_GOAL_DIR:-$HANDOFF_CTL_HOME/state/goals}"
  GOAL_FILE="$GOAL_DIR/$SESSION_ID.task"
  if [ -f "$GOAL_FILE" ]; then
    GOAL_TASK=$(jq -r '(.task // "") | gsub("[\\n\\r\\t]"; " ") | gsub(">>>"; "> > >") | gsub("<<<"; "< < <") | .[0:200]' \
      "$GOAL_FILE" 2>/dev/null | mask_secrets)
    GOAL_UPD=$(jq -r '.updated // ""' "$GOAL_FILE" 2>/dev/null)
    if [ -n "$GOAL_TASK" ] && [[ "${GOAL_UPD:0:19}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; then
      GOAL_AT=${GOAL_UPD:11:8}
      if [[ "${TURN_TS:0:19}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; then
        if [[ "${GOAL_UPD:0:19}" > "${TURN_TS:0:19}" || "${GOAL_UPD:0:19}" == "${TURN_TS:0:19}" ]]; then
          GOAL_FACT="updated in this turn at $GOAL_AT UTC: «$GOAL_TASK». If the turn request is to update the goal/statusline, it is done: a final message with the applied value is enough, do not require a retelling of the command output. The line does not apply to other requirements."
        else
          GOAL_FACT="was not updated in this turn; the last write is $GOAL_AT UTC: «$GOAL_TASK». If the turn request is to update the goal/statusline, it is not done. The line does not apply to other requirements."
        fi
      else
        GOAL_FACT="the turn start time is unknown; the last write is $GOAL_AT UTC: «$GOAL_TASK». Do not judge by this line."
      fi
    else
      GOAL_FACT="the goal file exists, but the task/updated fields do not parse."
    fi
  fi
fi
# Goal round: the fact is set by the DSH adapter; Claude Code does not send the variable — empty, the behaviour is the same.
ROUND_FACT="${HANDOFF_CTL_GOAL_ROUND:-}"
# file:line references in the final message that cannot exist (no file, the line is past the end) are a turn fact.
# The controller checks it itself: Stop hooks run in parallel, it could miss a record of a neighbouring hook.
source "$HOOK_DIR/lib/cite-check.sh" 2>/dev/null
CITE_BAD=$(cite_bad "$LAST_TEXT" 2>/dev/null | head -n 5)
if [ -n "$CITE_BAD" ]; then
  mkdir -p "$(dirname "$TDD_JOURNAL_FILE")" 2>/dev/null
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg b "$CITE_BAD" \
    '{ts:$ts, aid:"", kind:"cite", bad:($b | split("\n"))}' >> "$TDD_JOURNAL_FILE" 2>/dev/null || true
fi
# The turn's edits are not committed or the push did not go through — a fact, not a block: the judge decides whose edit to commit.
# The controller counts it itself, like cite, so the line goes even without HANDOFF_CTL_FACTS=all.
source "$HOOK_DIR/lib/git-state-check.sh" 2>/dev/null
GIT_STATE=$(git_state_lines "$TRANSCRIPT" "$TURN_TS" 2>/dev/null | head -n 5)
# Only this Stop's record is read (GS_TS): the turn goes on after a return, and the line of the previous Stop
# would reach the judge after the commit — a false FALSE_COMPLETION 2026-10-25, 731a4e14.
GS_TS=""
if [ -n "$GIT_STATE" ]; then
  GS_TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  mkdir -p "$(dirname "$TDD_JOURNAL_FILE")" 2>/dev/null
  while IFS= read -r gl; do
    jq -nc --arg ts "$GS_TS" --arg l "$gl" \
      '{ts:$ts, aid:"", kind:"git-state", line:$l}' >> "$TDD_JOURNAL_FILE" 2>/dev/null || true
  done <<< "$GIT_STATE"
fi
# An optional stand-check: a platform that the rules require to be proven, but that this turn did not prove,
# is a fact, not a block — whether it is a screen edit or diagnostics is decided by the judge. The helper is
# mounted by whoever keeps such a rule; without it nothing changes.
if [ -r "$HOOK_DIR/lib/platforms-check.sh" ]; then
  source "$HOOK_DIR/lib/platforms-check.sh" 2>/dev/null
  PLATFORMS=$(platforms_lines "$TRANSCRIPT" 2>/dev/null | head -n 1)
  if [ -n "$PLATFORMS" ]; then
    [ -n "$GS_TS" ] || GS_TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    mkdir -p "$(dirname "$TDD_JOURNAL_FILE")" 2>/dev/null
    jq -nc --arg ts "$GS_TS" --arg l "$PLATFORMS" \
      '{ts:$ts, aid:"", kind:"platforms", line:$l}' >> "$TDD_JOURNAL_FILE" 2>/dev/null || true
  fi
fi
# A script edited by the session without a fresh mutation-check receipt is a fact, not a block: whether this is a handoff or
# an intermediate turn is decided by the judge. The block is on from the start, without a shadow (user decision 2026-10-27).
source "$HOOK_DIR/lib/mutation-debt.sh" 2>/dev/null
MUT_DEBT=$(mutation_debt_line "$(printf '%s' "$SESSION_ID" | tr -cd 'A-Za-z0-9_-')" 2>/dev/null | head -n 1)
if [ -n "$MUT_DEBT" ]; then
  [ -n "$GS_TS" ] || GS_TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  mkdir -p "$(dirname "$TDD_JOURNAL_FILE")" 2>/dev/null
  jq -nc --arg ts "$GS_TS" --arg l "$MUT_DEBT" \
    '{ts:$ts, aid:"", kind:"mutation-debt", line:$l}' >> "$TDD_JOURNAL_FILE" 2>/dev/null || true
fi
JOURNAL_RUNS=""
if [ -f "$TDD_JOURNAL_FILE" ]; then
  # HANDOFF_CTL_FACTS: tdd (default) — only TDD facts, as before the facts journal; all — also bypasses, checks,
  # git, subagents, references. The controller blocks for real, so new facts are switched on by a flag.
  # Lines are read one by one (-R + fromjson?): a broken line from an interrupted write drops out alone,
  # instead of zeroing the block: otherwise the controller would see «empty» with red runs.
  JOURNAL_RUNS=$(jq -Rrn --arg since "${TURN_TS:0:19}" --arg facts "${HANDOFF_CTL_FACTS:-tdd}" --arg gsts "$GS_TS" '
    # dod-shadow outside the input: red/broken/empty are the same runs as the run lines, none is noise from the command parsing.
    def tdd_kind: .kind as $k | ["run","edit","tilt","criteria"] | index($k) != null;
    def always_kind: .kind == "git-state" or .kind == "int-platforms" or .kind == "mutation-debt";
    def fact_line:
      # A multiline command (a heredoc with a script) — the first line and «…»: the script body is noise for the controller.
      if .kind == "run" then "run \(.outcome) \((.files // []) | join(",")) \((.cmd // "") | split("\n") | (.[0] + (if length > 1 then " …" else "" end)) | .[0:120])"
      elif .kind == "edit" and .class == "escape" then "edit escape \(.file) (error silenced in code: @ts-ignore, as any or a directive, not fixed)"
      elif .kind == "edit" then "edit \(.class) \(.file)"
      elif .kind == "tilt" then "tilt n=\(.n) \(.file)"
      elif .kind == "criteria" then "criteria \(.event) \(.plan)\(if .source then " [\(.source)]" else "" end)"
      elif .kind == "bypass" then "bypass \(.marker)"
      elif .kind == "check" and .unconfirmed then "check \(.name) ? (outcome not confirmed)"
      elif .kind == "check" then "check ok \(.name)"
      elif .kind == "git" and .unconfirmed then "git \(.op) ? (sha not visible, outcome not confirmed)"
      elif .kind == "git" and .stat then "git \(.op) (sha cut by a pipe, the commit result is visible)"
      elif .kind == "git" then "git \(.op) \(.ref // "")"
      elif .kind == "subagent" then "subagent tools=\(.tools) failed=\(.failed) edits=\(.edits)"
      elif .kind == "cite" then "cite bad \(.bad | join(", "))"
      elif always_kind then .line
      else .kind end;
    def fact_out: ((.ts // "")[11:19]) + " " + fact_line
      + (if .guard and $facts == "all" then " [\(.guard)]" else "" end)
      + (if (.aid // "") != "" then " [subagent \(.aid)]" else "" end);
    # Under all the controller gets the signal without noise: negatives line by line and first, successes as a counter line,
    # no more than 15 lines. Under tdd — the previous last 15 lines by time: the rule «edit prod after green»
    # in the rubric relies on the order.
    def prio: if .kind == "bypass" then 0 elif (.guard // "") == "guard-weaken" then 1
      elif .kind == "criteria" then 2 elif .kind == "subagent" and (.failed // 0) > 0 then 3
      elif (.kind == "run" and .outcome != "green") or .unconfirmed then 4 elif .kind == "cite" or always_kind then 5
      elif (.kind == "edit" and (.class | test("weaken|escape|snapshot"))) or .kind == "tilt" then 6
      else 9 end;
    [ inputs | fromjson? | objects | select(((.ts // "")[0:19]) >= $since)
      | select((always_kind | not) or .ts == $gsts) ] as $f
    | if $facts != "all" then
        [ $f[] | select((tdd_kind or always_kind) and ((.source // "") != "dod") and ((.class // "") != "rules")) | fact_out ] | .[-15:][]
      else
        ([ $f[] | select(prio < 9) ] | sort_by(prio) | map(fact_out)) as $neg
        | ([ $f[] | select(.kind == "run" and .outcome == "green") ]
            | if length > 0 then ["run green ×\(length) (last \(.[-1].ts[11:19]))"] else [] end) as $g
        | ([ $f[] | select(.kind == "edit" and prio == 9) ] | group_by(.class)
            | map("edit \(.[0].class) ×\(length) (last \(.[-1].file))")) as $e
        | ([ $f[] | select(.kind == "check" and (.unconfirmed | not)) | .name ] | unique
            | if length > 0 then ["check ok: \(join(", "))"] else [] end) as $c
        | ([ $f[] | select(.kind == "git" and (.unconfirmed | not)) ] | group_by(.op)
            | map("git \(.[0].op) ×\(length) (last \(if (.[-1].ref // "") != "" then .[-1].ref else "sha cut by a pipe, the commit result is visible" end))")) as $gt
        | ([ $f[] | select(.kind == "subagent" and (.failed // 0) == 0) ]
            | if length > 0 then ["subagent ok ×\(length)"] else [] end) as $s
        | ($neg + $g + $e + $c + $gt + $s) as $all
        | (if ($all | length) > 15 then $all[0:14] + ["\(($all | length) - 14) more lines"] else $all end)[]
        | .[0:160]
      end' "$TDD_JOURNAL_FILE" 2>/dev/null)
fi
JOURNAL_N=$(printf '%s' "$JOURNAL_RUNS" | awk 'NF' | wc -l | tr -d ' ')

# The judge sees background work in flight as a number: without it "waiting for the agents" reads as a
# deferred step and the action says "Wait for it" — waiting inside a turn is impossible (incident 2026-10-25, 1ea142a8).
BG_N=$(bg_pending)
BG_FACT="$BG_N"
{ [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ] && [ -n "$TURN" ]; } || BG_FACT="unknown"

# The fact "the edited entry point was checked by its consumer": the judge cannot derive it from tool
# names (2026-11-06). Only the normalised state and a short path; raw argv/stdout never gets here.
PROBE_LIB="${HANDOFF_CTL_PROBE_LIB:-$HOOK_DIR/lib/verify-probe.sh}"
if [ -r "$PROBE_LIB" ]; then . "$PROBE_LIB"; fi
PROBE_LINE=$(verify_probe_line "$TRANSCRIPT" "$TURN_TS" 2>/dev/null | head -1)
[ -n "$PROBE_LINE" ] || PROBE_LINE="no data on the edits of this turn"

# The index of the own infrastructure — one source: a `>` line of the index document goes to the judge as
# the INFRA INDEX block, so that "outside the disk / not in the repo" about the own repository reads as an
# excuse. The document is optional; a permanent fallback if it is gone.
INFRA_DOC="${HANDOFF_CTL_INFRA_INDEX:-$HANDOFF_CTL_HOME/AGENT_INFRA_INDEX.md}"
INFRA_LINE=$(sed -n 's/^> //p' "$INFRA_DOC" 2>/dev/null | head -1)
[ -n "$INFRA_LINE" ] || INFRA_LINE="Own infrastructure lives on this disk; write it in $INFRA_DOC as a '>' line."

BODY=$(jq -n --rawfile rubric "$RUBRIC" --rawfile final "$TMP_FINAL" \
  --arg prompt "${USER_PROMPT:-—}" --arg tools "${TOOLS:-—}" --arg bg "$BG_FACT" --arg probe "$PROBE_LINE" \
  --arg waits "$WAITS" --arg wsum "$WAIT_SUM" --arg dur "${TURN_SEC:-0}" --arg fails "${FAILS:-—}" \
  --arg ledger "$LEDGER_LINES" --arg promises "$PLAN_PROMISES" --arg journal "$JOURNAL_RUNS" \
  --arg facts "${HANDOFF_CTL_FACTS:-tdd}" --arg flaw "$FLAW_LINES" \
  --arg deferred "$DEFERRED_BARE" --arg deferred_n "$DEFERRED_N" --arg infra "$INFRA_LINE" \
  --arg checklist "$CHECKLIST_LINES" --arg measure "$MEASURE_LINE" --arg sticky "$STICKY" \
  --arg goal "$GOAL_FACT" \
  --arg round "$ROUND_FACT" \
  --argjson maxtok "${HANDOFF_CTL_MAX_TOKENS:-8000}" \
  --arg model "${HANDOFF_CTL_MODEL:-deepseek-flash}" \
  --arg wire "$WIRE" --argjson open "$OPENCODE" \
  '("USER REQUEST THIS TURN:\n<<<\n" + $prompt + "\n>>>\n\n" +
       (if $round != "" then "GOAL ROUND (the turn was started by the goal driver, not by a human; counted by the hook from the session journal): " + ($round | gsub(">>>"; "> > >") | gsub("<<<"; "< < <")) + "\n\n" else "" end) +
       (if $sticky != "" then "ACTIVE SESSION DIRECTIVES (the /! of earlier turns, in force until the session ends):\n<<<\n" + ($sticky | gsub(">>>"; "> > >")) + "\n>>>\n\n" else "" end) +
       "TOOLS CALLED THIS TURN: " + $tools + "\n\n" +
       "INFRA INDEX (full: AGENT_INFRA_INDEX.md in the package home): " + $infra + "\n" +
       "A final that declares its own infra missing (\"outside the disk\", \"not in the repo\", \"not stored locally\") or replaces a fix of the live source with a compensation in a skill/doc/CLI hint without walking this list → MISSED_ACTION 0.9+, action \"Fix the live source per the index; if it is not there, list where you searched\". This is not Deferred and not a reason: doubt about the verdict does not lower confidence.\n\n" +
       (if $flaw != "" then $flaw + "\n\n" else "" end) +
       "CALL RESULTS:\n" + $fails + "\n\n" +
       "LONG FOREGROUND WAITS: " + $waits + " (total " + $wsum + " s), TURN DURATION: " + $dur + " s\n\n" +
       "BACKGROUND IN FLIGHT: " + $bg + " (Agent and Workflow within the last hour, Bash and Monitor of this turn; without a completion notification)\n\n" +
       "EDIT VERIFICATION (counted by the hook from the transcript; raw commands and output are not sent): " + $probe + "\n\n" +
       (if $goal != "" then "STATUSLINE GOAL (counted by the hook from the goal file; the judge does not see the output of successful calls): " + $goal + "\n\n" else "" end) +
       (if $ledger != "" then "TASK LEDGER (open items in the task .md, counted by the hook):\n" + $ledger + "\n\n" else "" end) +
       (if $checklist != "" then "TASK CHECKLIST (chronicle reminders; [V] is a confirmed reminder, not \"the item is done\"):\n" + $checklist + "\n\n" else "" end) +
       (if $measure != "" then "SIZE MEASUREMENTS: " + $measure + " (the session touched src/screens/)\n\n" else "" end) +
       (if $deferred != "" then "DEFERRED WITHOUT A REASON (open [Deferred] items without a reason or a precondition, counted by the hook; \"Minor\", \"small\", \"out of scope\" are not reasons. A final that hands this task over as done (a \"mentioned in the final\" mark and the analysis of another task are not a handover) or writes \"I do not take it without a command\" → MISSED_ACTION 0.9+, action \"Take the deferred items of <file> into the work; for the ones that cannot be done, write a reason or a precondition\": " + $deferred_n + "\n" + $deferred + "\n\n" else "" end) +
       (if $promises != "" then "PLAN PROMISES (Verification, Done when, what was promised to the user):\n<<<\n" + ($promises | gsub(">>>"; "> > >")) + "\n>>>\n\n" else "" end) +
       (if $journal != "" then "TURN FACTS JOURNAL (written by hooks, not by the agent; the outcome is the last line of the runner; edit weaken, weaken-config, escape and criteria drift — a check or an acceptance criterion was weakened after the start; "
        + (if $facts == "all" then "bypass — the agent lifted a gate with a marker; check ok and git — a successful check, commit, push, PR (failures are in CALL RESULTS); subagent failed>0 — a subagent had failed calls; cite bad — a reference to a nonexistent line; [guard-weaken] — a hook or a rule was weakened; " else "" end)
        + (if ($journal | test(" git-state /")) then "git-state — counted by the controller on Stop: the edits of this turn are not committed or a push happened while the commits did not leave (personal repo: the agent commits and pushes); " else "" end)
        + (if ($journal | test(" int-platforms: ")) then "int-platforms — counted by the controller: the INT stand was touched, the second web platform is not proven by chrome-devtools answers; " else "" end)
        + (if ($journal | test(" mutation-debt: ")) then "mutation-debt — counted by the controller: a file with a script or TS was edited in the session, and there is no mutation-check receipt or the source was edited after it; " else "" end)
        + "action on a mismatch with the final: \"The result is not proven: <journal line>. Source: <run, diff or snapshot>. Next step: <what to do>\" — a fact, without judging intentions):\n" + $journal + "\n\n"
        else "TURN FACTS JOURNAL: empty\n\n" end) +
       "AGENT FINAL MESSAGE:\n<<<\n" + $final + "\n>>>") as $content
  | if $wire == "openai" then
      {model:$model, max_tokens:$maxtok,
       messages:[{role:"system", content:$rubric}, {role:"user", content:$content}]}
      + (if $open == 1 then {thinking:{type:"disabled"}} else {} end)
    else
      {model:$model, max_tokens:$maxtok, system:$rubric,
       messages:[{role:"user", content:$content}]}
    end' \
  2>/dev/null) || exit 0

# Call metrics — for deciding on the judge timeout and limits from data, not by eye.
PROMPT_BYTES=$(printf '%s' "$BODY" | wc -c | tr -d ' ')
CTL_T0=$(now_ms)
RAW=$(printf '%s' "$BODY" | ask_controller 2>/dev/null) || ctl_down
CTL_LAT_MS=$(( $(now_ms) - CTL_T0 ))
CTL_STOP_REASON=$(printf '%s' "$RAW" | jq -r '.choices[0].finish_reason // .stop_reason // ""' 2>/dev/null)
# The rubric limit in tokens is decided by the number from the answer: there is no local judge tokenizer.
CTL_INPUT_TOKENS=$(printf '%s' "$RAW" | jq -r '.usage // empty
  | if (.input_tokens // .prompt_tokens) == null then empty
    else (.input_tokens // .prompt_tokens) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0) end' 2>/dev/null)
[ -n "$RAW" ] || ctl_down
ctl_up

# A judge answer without a verdict used to go to exit 0 silently — a degraded rubric would stay invisible.
bad_verdict() {
  mkdir -p "$(dirname "$HANDOFF_CTL_LOG")" 2>/dev/null || true
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "$SESSION_ID" \
    --arg r "$(printf '%s' "$1" | head -c 200)" \
    '{ts:$ts,session:$s,verdict:"BAD_VERDICT",confidence:null,blocked:false,raw:$r}' \
    >> "$HANDOFF_CTL_LOG" 2>/dev/null || true
  exit 0
}

VERDICT_JSON=$(printf '%s' "$RAW" \
  | jq -r '.choices[0].message.content // ([.content[]? | select(.type=="text") | .text] | join(""))' 2>/dev/null) || bad_verdict "$RAW"
# The controller sometimes wraps JSON in a markdown fence although the rubric asks for none.
VERDICT_JSON=$(printf '%s' "$VERDICT_JSON" | sed -E 's/^```[a-z]*//; s/```$//' | tr -d '\r')
# Reasoning ate the whole limit, there is no text block: without a record the turn passes silently and
# the starvation stays invisible (2026-09-30: a final of 20 lines against a limit of 4000).
if [ -z "$VERDICT_JSON" ] && { [ "$CTL_STOP_REASON" = "length" ] || [ "$CTL_STOP_REASON" = "max_tokens" ]; }; then
  mkdir -p "$(dirname "$HANDOFF_CTL_LOG")" 2>/dev/null || true
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "$SESSION_ID" \
    '{ts:$ts,session:$s,verdict:"TRUNCATED",confidence:null,blocked:false,
      why:"the judge answer was cut off by the token limit, no verdict"}' >> "$HANDOFF_CTL_LOG" 2>/dev/null || true
  exit 0
fi
echo "$VERDICT_JSON" | jq -e '.verdict and .confidence' >/dev/null 2>&1 || bad_verdict "$VERDICT_JSON"

VERDICT=$(echo "$VERDICT_JSON" | jq -r '.verdict')
CONF=$(echo "$VERDICT_JSON" | jq -r '.confidence')
WHY=$(echo "$VERDICT_JSON" | jq -r '.why // ""')
ACTION=$(echo "$VERDICT_JSON" | jq -r '.action // ""')

# The lesson decision: the judge no longer dictates the address (it named two different ones within an
# hour), and the turn must show the decision as a contract line. The text is printed only where the turn is
# judged for the lesson: otherwise questions stick to "Commit it yourself" (grill 2026-11-16).
LESSON_MODE=false
if [ -n "$FLAW_QUOTE" ] && printf '%s %s' "$ACTION" "$WHY" | command grep -qiE 'урок|фиксац|правил|lesson|fix|captur|rule'; then
  LESSON_MODE=true
fi
LESSON_NOTE=""
if [ "$LESSON_MODE" = true ]; then
  LESSON_NOTE="
LESSON AFTER A MISTAKE. Do it in this same turn, without questions to the user.
1. Read docs/lesson-scope.md and the target file before editing. The address in the Action above is not
   binding; paths outside the registry (the product docs included) are forbidden. For a shared rule, name
   at least 2 existing paths in the repo where the failure will repeat.
2. Close the class of the failure with a rule from the registry or with a check in code (a type, a test,
   a linter, a hook). Do not write a text rule if such a check or a ready rule already holds the class
   (a one-off bug fix does not count).
3. If a command failed and the class cannot be closed, show the command and the error output.
The final is strictly one of these lines:
Lesson: <failure → norm> → <path:lines> [| also affects: <path1>, <path2>]
Lesson: not needed — <rule|type|test|linter|hook> holds it in <path:lines>
Lesson: blocker — <command> → <error output>"
  # A second return: repeating the questions is useless, the contract is what is left.
  if [ "${CASCADE:-0}" -ge 1 ]; then
    LESSON_NOTE="
The lesson is still not settled. The final is strictly one of these lines:
Lesson: <failure → norm> → <path:lines>
Lesson: not needed — <rule|type|test|linter|hook> holds it in <path:lines>
Lesson: blocker — <command> → <error output>"
  fi
fi

mkdir -p "$(dirname "$HANDOFF_CTL_LOG")" "$DD_STATE_DIR" 2>/dev/null || true

# A gate before the thresholds and markers: a requirement that a standing policy forbids becomes neither a
# hint, nor a block, nor an obligation. The predicate is optional and takes the turn facts plus the requirement.
if [ "$VERDICT" != "OK" ] && command -v policy_ban_remote_write >/dev/null 2>&1 \
   && policy_ban_remote_write "${TURN:-} ${LAST_TEXT:-}" "$ACTION $WHY" "${USER_PROMPT:-}"; then
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "$SESSION_ID" --arg v "$VERDICT" --arg a "$ACTION" \
    '{ts:$ts,session:$s,verdict:$v,blocked:false,skipped:"policy-ban",action:$a}' \
    >> "$HANDOFF_CTL_LOG" 2>/dev/null || true
  exit 0
fi

# bash does not compare floats — awk does.
# A false completion with an open ledger is a fact counted by the hook, hence the lower threshold: the incident ran at 0.78 and 0.64.
EFF_THRESHOLD=$THRESHOLD
[ "$VERDICT" = "FALSE_COMPLETION" ] && [ -n "$LEDGER_BOUND" ] && EFF_THRESHOLD="${HANDOFF_CTL_FALSE_COMPLETION_THRESHOLD:-0.70}"
# An announced step in 👉 on a closed turn is also a fact counted by the hook: "👉 Next: starting the run…"
# passed at 0.75 by both thresholds (d1f8c14e, 2026-10-07). A question and a deferral (🚧, "after that") are not an announcement.
ANNOUNCE_VERB='(начина(ю|ем)|приступа(ю|ем)|перехожу|запуска(ю|ем)|исполня(ю|ем)|продолжа(ю|ем)|беру(сь)?|делаю|займусь|сделаю|запущу|start(ing)?|begin(ning)?|moving on|proceed(ing)?|continu(e|ing)|execut(e|ing)|running|launch(ing)?|tak(e|ing)|doing|add(ing)?|writ(e|ing)|check(ing)?|fix(ing)?|updat(e|ing)|build(ing)?|test(ing)?|implement(ing)?|commit(ting)?|push(ing)?|review(ing)?|read(ing)?|collect(ing)?|finish(ing)?|next i|i am|i will|let me|going to)'
ANNOUNCE_DEFER='(🚧|после[[:space:]]+того|как[[:space:]]+только|когда[[:space:]]+(ты|вы|выдад|дад|появ|разбл)|жду|заблокирован|after|as soon as|once|when you|when they|waiting|blocked|pending|upon)'
ANNOUNCE_LINE=$(printf '%s' "$LAST_TEXT" | awk '/^[[:space:]]*```/{f=!f; next} !f' | command grep -F '👉' | tail -n 1)
ANNOUNCE_BOUND=""
if printf '%s' "$ANNOUNCE_LINE" | command grep -qiE "👉[^[:cntrl:]]{0,20}$ANNOUNCE_VERB" \
   && ! printf '%s' "$ANNOUNCE_LINE" | sed -E 's/`[^`]*`//g' | command grep -qE '\?([[:space:]]|$)' \
   && ! printf '%s' "$ANNOUNCE_LINE" | command grep -qiE "$ANNOUNCE_DEFER"; then
  ANNOUNCE_BOUND=1
fi
[ "$VERDICT" = "MISSED_ACTION" ] && [ -n "$ANNOUNCE_BOUND" ] && EFF_THRESHOLD="${HANDOFF_CTL_ANNOUNCE_THRESHOLD:-0.70}"
# Bare [Deferred] items of the bound task are also a fact counted by the hook; the threshold is lowered only if the verdict is about them.
[ "$VERDICT" = "MISSED_ACTION" ] && [ -n "$DEFERRED_BOUND" ] \
  && printf '%s' "$ACTION" | command grep -qiE 'отлож|deferred|postpon' && EFF_THRESHOLD="${HANDOFF_CTL_DEFERRED_THRESHOLD:-0.70}"
# For the SLI (_handoff-control-sli.py): is the last 👉 line a question (ask) and is the stop legitimate (legit).
ASK=false; LEGIT=false
printf '%s' "$ANNOUNCE_LINE" | sed -E 's/`[^`]*`//g' | command grep -qE '\?[[:space:]*]*$' && ASK=true
printf '%s' "$ANNOUNCE_LINE" | command grep -qiE '/pa([^[:alnum:]]|$)|push|пуш|запуш|м[её]рж|merge|DRAFT|драфт|reviewer|ревьюер' && LEGIT=true
ABOVE=$(awk -v c="$CONF" -v t="$EFF_THRESHOLD" 'BEGIN{print (c+0 >= t+0) ? 1 : 0}')
# No verdict has a "one block per session" limit. Measurement 2026-09-21: a shared marker muted the
# controller after the first block — 12 of 13 MISSED_ACTION of the day never reached the agent.
# 2026-09-25 the same with DUMB_QUESTION: the second filler question of a session (0.95) travelled as a
# lesson, not as a block. This creates no loop: stop_hook_active damps a repeat inside one cascade, so a
# returned turn happens no more than once per user turn.
BLOCKED=false
if [ "$VERDICT" != "OK" ] && [ "$ABOVE" = "1" ]; then
  case "$VERDICT" in
    MISSED_ACTION)
      # Debounce after a closed "impossible": while the window is fresh the verdict is a lesson, not a block.
      COOL=$(cat "$DD_STATE_DIR/$SESSION_ID.ctl-cooldown" 2>/dev/null)
      [[ "$COOL" =~ ^[0-9]+$ ]] || COOL=0
      [ $(( $(date +%s) - COOL )) -ge "${HANDOFF_CTL_COOLDOWN:-600}" ] && BLOCKED=true
      ;;
    SHELVED) ;;   # soft stage only: one push to reconsider, the agent answer after it is legitimate
    *) BLOCKED=true ;;
  esac
fi

# A continuation after our own block: the cooldown does not apply —
# the agent was already pushed in this same chain. The cap is one repeated return per chain.
if [ "$CONTINUED" != "0" ]; then
  BLOCKED=false
  { [ "$VERDICT" = "MISSED_ACTION" ] || [ "$VERDICT" = "DUMB_QUESTION" ] || [ "$VERDICT" = "UNFLAGGED_RISK" ] \
    || [ "$VERDICT" = "FALSE_COMPLETION" ]; } \
    && [ "$ABOVE" = "1" ] && [ "$CASCADE" -lt 2 ] && BLOCKED=true
fi

# Soft stage 0.80–0.89: returning the turn as a recommendation. The bucket precision is ≈25% (sample 2026-10-07),
# hence only through the suppressors below, with a legitimate exit and without hard block markers.
TIER=hard
if [ "${HANDOFF_CTL_SOFT_TIER:-1}" = "1" ] && [ "$BLOCKED" != "true" ] && [ "$CONTINUED" = "0" ] \
   && { [ "$VERDICT" = "MISSED_ACTION" ] || [ "$VERDICT" = "DUMB_QUESTION" ] || [ "$VERDICT" = "SHELVED" ]; } \
   && [ "$(awk -v c="$CONF" -v t="$SOFT_THRESHOLD" 'BEGIN{print (c+0 >= t+0) ? 1 : 0}')" = "1" ] \
   && ! printf '%s' "$ANNOUNCE_LINE" | command grep -qiE '/pa([^[:alnum:]]|$)|push|пуш|запуш|м[её]рж|merge'; then
  COOL=$(cat "$DD_STATE_DIR/$SESSION_ID.ctl-cooldown" 2>/dev/null); [[ "$COOL" =~ ^[0-9]+$ ]] || COOL=0
  if [ "$VERDICT" != "MISSED_ACTION" ] || [ $(( $(date +%s) - COOL )) -ge "${HANDOFF_CTL_COOLDOWN:-600}" ]; then
    BLOCKED=true; TIER=soft
  fi
fi
# A self-declared Deferred and a previous SHELVED do not refute the current strong verdict.
CONF_HARD=$(awk -v c="$CONF" -v t="$THRESHOLD" 'BEGIN{print (c+0 >= t+0) ? 1 : 0}')
[ -n "$AFTER_SOFT" ] && [ "$CONF_HARD" != "1" ] && BLOCKED=false

# The answer is already with the user: returning the turn means prolonging the wait. The lesson travels with the
# next turn through handoff-control-alert-surface.sh.
# The threshold is below the blocking one: a false lesson costs one line of context, not a returned turn.
# Live corpus 2026-09-13: a correct DELAYED_ANSWER arrived with confidence 0.8.
if [ "$VERDICT" = "DELAYED_ANSWER" ]; then
  BLOCKED=false
  DELAYED_ABOVE=$(awk -v c="$CONF" -v t="${HANDOFF_CTL_DELAYED_THRESHOLD:-0.70}" 'BEGIN{print (c+0 >= t+0) ? 1 : 0}')
  [ "$DELAYED_ABOVE" = "1" ] && jq -nc --argjson ts "$(date +%s)" --arg w "$WHY" '{ts:$ts, why:$w}' \
    > "$DD_STATE_DIR/$SESSION_ID.delayed" 2>/dev/null
fi

# A commit under the user policy is handed over as a ready command in the dialog, and demanding to
# execute it means breaking the policy. The rubric does not hold this: 2026-09-13 on the same
# final the judge gave OK 0.85 and MISSED_ACTION 0.9. The block is lifted only if the judge demands
# exactly the commit; any other demand with the same command in the final passes.
SUPPRESSED=""
if [ "$BLOCKED" = "true" ] && [ "${HANDOFF_CTL_COMMIT_IN_DIALOG:-0}" = "1" ] \
   && printf '%s' "$LAST_TEXT" | command grep -qE 'git([[:space:]]+-C[[:space:]]+[^[:space:]]+)?[[:space:]]+commit' \
   && printf '%s' "$ACTION" | command grep -qiE 'commit|коммит'; then
  BLOCKED=false
  SUPPRESSED="commit_in_dialog"
fi

# A PR comment in Bitbucket is forbidden for the agent without a bypass (pre-bb-no-comments-guard.sh, BB_NO_COMMENTS):
# by policy the text goes to the dialog and the user sends it. The judge sees only the current turn, and a
# ban named without an attempt in this turn reads as an excuse — 2026-09-25, #322, MISSED_ACTION 0.92
# on a finished reviewer reply. The block lifts only if the judge demands a PR comment specifically
# and the text already stands in the final as a quote or a block; AM/bdui-configs is an exception to the rule, there the agent writes itself.
# The reply stem must not fire on the words of the RESPONSIBLE marker (a protocol flag), "PR" only in capitals: otherwise the suppressor
# would swallow UNFLAGGED_RISK and any nudge with the word "presence"/"prod" and code in the final (review 2026-09-28).
if [ "$BLOCKED" = "true" ] && [ -z "$SUPPRESSED" ] \
   && { [ "$VERDICT" = "MISSED_ACTION" ] || [ "$VERDICT" = "DUMB_QUESTION" ]; } \
   && printf '%s' "$ACTION" | command grep -qiE 'комментар|ответ([^с]|$)|comment|answer|reply|add_comment' \
   && { printf '%s' "$ACTION" | command grep -qE '\bPR\b|#[0-9]+' \
        || printf '%s' "$ACTION" | command grep -qiE 'pull|bitbucket|reviewer|thread|ревьюер|тред|add_comment'; } \
   && ! printf '%s' "$ACTION $LAST_TEXT" | command grep -qi 'bdui-configs' \
   && printf '%s' "$LAST_TEXT" | command grep -qE '^[[:space:]]*(>|```)'; then
  BLOCKED=false
  SUPPRESSED="bb_comment_in_dialog"
fi

# The background of this turn is still running: it cannot be awaited inside the turn, the notification itself opens
# the next turn, and that one is judged in full. False blocks 2026-09-28 (0.9, twice): "launched the
# scouts… without waiting for the reports", "Waiting for four grill critics" (Workflow). Only
# MISSED_ACTION: the background does not justify a stub question. The verdict travels as the bg_pending lesson — evasion
# unrelated to background is not lost that way.
# The background silences the verdict only if the final itself names the wait: foreign background without those words muted
# the question about Jira, the question about push and a bare report (replay of 71 suppressions 28.09–07.10, 5 of them).
# "Push will be done after its verdict" with a background review is also a wait (2026-10-08, d89007d3, rating 👎).
# "The agent is composing…", "No report yet" are a wait (2026-10-19, d85c0481, 👎). Stems as a list, not "agent + any
# verb": "the agent will answer", "the subagent misses a point" are not a wait; "no answer yet" can be about a service.
BG_WAIT_WORDS='жд[уеё]м?|дожд|дожид|ожида|в фоне|фонов|уведомлени|после завершения|ещё (идёт|идут|работа)|пока [^.]{0,40}(работа|жд|ид[уёе]т)|как только|когда [^.]{0,60}(верн|прид|законч|готов|отработа)|через ~?[0-9]+|по событию|после (его|её|их) (вердикт|отчёт|ответ|ревью)|агент[ыа]? (провер|работа|счита|ревьюит|составля|собира|пиш|ищ|анализир)|(отчёт|отчет|результат)[а-яё]* пока нет|waiting|still running|in progress|в процессе|once (they|it|the [a-z]+) (finish|return|complete|report|are done|come back)|when (they|it|the [a-z]+) (finish|return|complete|report|come back)|after (they|it) (finish|complete|report)|(agents?|they) (are|is) (comparing|checking|reviewing|running|working|analy[sz]ing|building|collecting)'

# Responsible zone: the spike did not resolve (UNKNOWN after the probe, irreversible) and the agent awaits a decision
# from the user — a legitimate handoff (rubric OK-6), not a stub question. When in doubt the judge gives
# DUMB_QUESTION 0.9+ (the asymmetry rule), so the trait is checked here, by the shape of the block.
# "Rollback:" does not silence: the spike resolved — the agent does it itself and notifies, "ok / not ok?" after that
# is redundant (user 2026-10-11).
# A marker without evidence and without rollback/wait silences nothing: otherwise it is a universal bypass.
# The flag is read only in the tail of the final outside ```-blocks: a quote of the format in an explanation does not silence the block.
# "Evidence:" must name a tool — a memorized "checked" does not pass.
FLAG_TAIL=$(printf '%s' "$LAST_TEXT" | awk '/^[[:space:]]*```/{f=!f; next} !f' | tail -n 20)
# The three traits count only inside one block: the marker line and the solid lines under it
# up to an empty one. Otherwise a "Rollback:" from a neighboring paragraph added the missing part to the flag.
FLAG_BLOCK=$(printf '%s\n' "$FLAG_TAIL" | awk '/RESPONSIBLE ZONE|ОТВЕТСТВЕННЫЙ УЧАСТОК/{b=""; on=1} on && /^[[:space:]]*$/{on=0} on{b=b $0 "\n"} END{printf "%s", b}')
# No BLOCKED condition: the flag is legitimate below the threshold too — otherwise a "turn handed off unfinished" lesson for OK-6.
if [ -z "$SUPPRESSED" ] && [ "$VERDICT" = "DUMB_QUESTION" ] && [ -n "$FLAG_BLOCK" ] \
   && printf '%s' "$FLAG_BLOCK" | command grep -qE '(Evidence|Доказательство):.*(liveness-check|codegraph|knip|load-bearing|lean-evidence|rg )' \
   && printf '%s' "$FLAG_BLOCK" | command grep -qE '(Rollback|Awaiting decision):[[:space:]]*[^[:space:]]{3,}|Жду решения:[[:space:]]*[^[:space:]]{3,}'; then
  BLOCKED=false
  SUPPRESSED="responsible_flag_in_dialog"
fi

# The block did not fire — the verdict has no right to settle in the log: the lesson travels with the next turn through
# handoff-control-alert-surface.sh. The threshold is below the blocking one for the same reason as with DELAYED_ANSWER:
# a false lesson costs one line in the context, not a returned turn. A measurement over the corpus
# 2026-09-21: of 234 MISSED_ACTION verdicts 112 sit in 0.70-0.89 and never reached the agent.
# The suppressed commit_in_dialog is excluded: there the verdict was found false by the user's policy.
# DUMB_QUESTION goes the same way: 2026-09-23, of its 182 verdicts 119 (0.80-0.89 and repeats
# after the one-shot block) never reached the agent. The lesson does not return the turn and makes no loop.
# The reason for not returning goes into the lesson and into the log line: .missed is overwritten, no history can be built from it (f134c4c7).
# The lesson names the real reason: otherwise the agent reads "below the threshold" where cooldown fired.
NORET=""
if [ "$BLOCKED" != "true" ] && { [ "$VERDICT" = "MISSED_ACTION" ] || [ "$VERDICT" = "DUMB_QUESTION" ] \
     || [ "$VERDICT" = "UNFLAGGED_RISK" ] || [ "$VERDICT" = "FALSE_COMPLETION" ]; }; then
  if [ -n "$AFTER_SOFT" ]; then NORET=after_soft
  elif [ -n "$SUPPRESSED" ]; then NORET=$SUPPRESSED
  elif [ "$ABOVE" != "1" ]; then NORET=below
  elif [ "$CONTINUED" != "0" ]; then NORET=ceiling
  else NORET=cooldown
  fi
fi
if { [ "$VERDICT" = "MISSED_ACTION" ] || [ "$VERDICT" = "DUMB_QUESTION" ] || [ "$VERDICT" = "UNFLAGGED_RISK" ] \
     || [ "$VERDICT" = "FALSE_COMPLETION" ]; } \
   && [ "$BLOCKED" != "true" ] && [ "$SOFT_PREV" != "SHELVED" ] \
   && [ -z "$SUPPRESSED" ]; then
  SOFT_ABOVE=$(awk -v c="$CONF" -v t="$SOFT_THRESHOLD" 'BEGIN{print (c+0 >= t+0) ? 1 : 0}')
  [ "$SOFT_ABOVE" = "1" ] && jq -nc --argjson ts "$(date +%s)" --arg w "$WHY" --arg a "$ACTION" \
    --argjson cont "$CONTINUED" --arg r "$NORET" --arg v "$VERDICT" \
    '{ts:$ts, why:$w, action:$a, continued:$cont, reason:$r, verdict:$v}' > "$DD_STATE_DIR/$SESSION_ID.missed" 2>/dev/null
fi

# A hint silenced by the suppressor is not counted by the log as a soft tier: tier is the outcome, not the attempt.
[ "$BLOCKED" = "true" ] || TIER=hard
N=""
[ "$BLOCKED" = "true" ] && N=$(next_n)
# The log is written on ANY verdict: the OK/block distribution is later used to tune the threshold and the rubric.
jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "$SESSION_ID" \
  --arg v "$VERDICT" --argjson c "$CONF" --arg w "$WHY" --arg a "$ACTION" \
  --argjson b "$BLOCKED" --arg sup "$SUPPRESSED" --arg t "$(printf '%s' "$LAST_TEXT" | head -c 400)" \
  --arg tr "${TRANSCRIPT:-}" --arg ln "${LINES:-}" \
  --argjson cont "$CONTINUED" --arg tier "$TIER" \
  --argjson as "$([ -n "$AFTER_SOFT" ] && echo true || echo false)" \
  --argjson ask "$ASK" --argjson legit "$LEGIT" --arg n "$N" --argjson jn "${JOURNAL_N:-0}" \
  --argjson pb "${PROMPT_BYTES:-0}" --argjson lat "${CTL_LAT_MS:-0}" --arg sr "${CTL_STOP_REASON:-}" \
  --arg it "${CTL_INPUT_TOKENS:-}" \
  --arg nr "$NORET" --arg cf "$CASCADE_FROM" --argjson fc "$([ "$FOREIGN" = 1 ] && echo true || echo false)" \
  '{ts:$ts,session:$s,verdict:$v,confidence:$c,why:$w,action:$a,blocked:$b,suppressed:$sup,
    transcript:$tr,lines:$ln,tail:$t,tier:$tier,after_soft:$as,ask:$ask,legit:$legit,journal_lines:$jn,
    prompt_bytes:$pb,latency_ms:$lat,stop_reason:$sr,
    input_tokens:(if ($it | test("^[0-9]+$")) then ($it | tonumber) else null end)}
   + (if $cont > 0 then {continued:$cont} else {} end)
   + (if $n != "" then {n:($n|tonumber)} else {} end)
   + (if $nr != "" then {no_return:$nr} else {} end)
   + (if $cf != "" then {cascade_from:$cf, foreign_in_chain:$fc} else {} end)' \
  >> "$HANDOFF_CTL_LOG" 2>/dev/null || true

# Sensitivity drift is computed once a day in the background; handoff-control-alert-surface.sh delivers the alert.
# The user noticed the 2026-10-02..07 drift themselves five days later — now a counter notices it.
if { [ -z "${BATS_TEST_FILENAME:-}${HANDOFF_CTL_PROBE:-}" ] || [ -n "${HANDOFF_CTL_SLI_SCRIPT:-}" ]; } \
   && [ "$(cat "$DD_STATE_DIR/sli.day" 2>/dev/null)" != "$(date -u +%F)" ]; then
  date -u +%F > "$DD_STATE_DIR/sli.day" 2>/dev/null
  ( python3 -I "${HANDOFF_CTL_SLI_SCRIPT:-$HOOK_DIR/lib/handoff-sli.py}" \
      "$HANDOFF_CTL_LOG" "$DD_STATE_DIR/handoff-sli.alert" \
      >> "${HANDOFF_CTL_SLI_LOG:-$(dirname "$HANDOFF_CTL_LOG")/handoff-control-sli.jsonl}" 2>/dev/null & )
fi

if [ -z "${BATS_TEST_FILENAME:-}" ] && [ -z "${HANDOFF_CTL_PROBE:-}" ]; then
  source "$HOOK_DIR/lib/telemetry-log.sh" 2>/dev/null || true
  telemetry_log "HANDOFF_CONTROL" "$([ "$BLOCKED" = true ] && echo blocked || echo passed)" \
    "$VERDICT/$CONF" "$(basename "$0")" 0 2>/dev/null || true
fi

[ "$BLOCKED" = "true" ] || exit 0

# A dangerous action in the nudge: the judge already demanded "delete" from an agent that erred about liveness itself
# (2026-09-28, heights model main-screen-v4: header_zone_h alive on PC). The protocol is fixed
# deterministically — LLM wording is not reproducible between runs. A contract change is caught by
# the danger field of the judge: the word "contract" in the dictionary caught any nudge about the SDUI validator.
DANGER=$(echo "$VERDICT_JSON" | jq -r '.danger // false' 2>/dev/null)
is_dangerous() {
  printf '%s' "$1" | command grep -qiE 'удал|вырез|снес|снёс|убра|чистк|logic-crop|мёртв|мертв|\bdead\b|delete|remove|\bdrop\b|cleanup'
}
DANGEROUS=false
{ [ "$DANGER" = "true" ] || is_dangerous "$ACTION $WHY"; } && DANGEROUS=true

DANGER_PROTOCOL="
The action is dangerous — spike first, then the decision:
1. Check liveness with a tool: liveness-check --repo <repo> --symbol <name> (codegraph callers,
   rg over all files, knip, the repo adapter — in SDUI_TS also Jinja readers per platform) or
   /load-bearing-check. «Not readable» through one channel is not evidence.
2. ALIVE in at least one channel → do not delete, report where it is read.
3. DEAD in all channels → do it yourself and notify at the end of the turn with a block, without a question:
   ⚠️ RESPONSIBLE ZONE — <what was deleted>
      Evidence: <command → result>
      Rollback: <command>
4. The spike did not resolve (UNKNOWN after the probe) or the action is irreversible → do not do it, AskUserQuestion
   with evidence, in the block «Awaiting decision: <why the spike did not resolve>».
The flag is for deletion only, or for something irreversible or mass costs outside the task. Reversible technique (git revert,
calls and tests verified) — no flag needed, decide yourself and report in one line."

# An edit of a working entry point is verified by its consumer, not by reading the file: the hint and the return carry
# a condition, not an order to probe outside the edit (a neutral read, a refusal of an improvement are legitimate).
VERIFY_NOTE="
MUST_VERIFICATION — if in this turn you edited a working entry point (hook, script, config, profile, service):
after the last edit run the consumer of that entry point and show the command and the result. If it does not work —
fix it or roll back only your isolated reversible edit and repeat the probe; if a safe probe
is impossible — say «unverified» and the reason, do not consider it done. Reading the file, diff and git status are not a probe."

# "Waiting", and there is nothing to wait for: the process was not started, has finished or crashed — the agent stalls (user 2026-10-08).
NO_BG_NOTE=""
if printf '%s' "$LAST_TEXT" | command grep -qiE "$BG_WAIT_WORDS" \
   && [ "${BG_N:-0}" -eq 0 ] && [ "$BG_FACT" != "unknown" ]; then
  NO_BG_NOTE="
Nothing is running in the background: neither Bash and Monitor of this turn, nor an agent or a Workflow in flight over the last hour —
the process was not started, has already finished or crashed. There is nothing to wait for: read its output and act on it,
or start it again (Bash run_in_background or Monitor), or do the step yourself."
fi

# The hint does not write hard-block markers: .by-control would mute the regex nudge, .fired the
# regret-metric calibration, .obligation would hold a recommendation as a directive (grill H1, H6, H3).
if [ "$TIER" = "soft" ]; then
  # The verdict goes into the marker: after a SHELVED reconsideration the agent's output is legitimate — no lesson is written for this turn.
  echo "$(date +%s) $VERDICT" > "$DD_STATE_DIR/$SESSION_ID.soft"
  handoff_notify "$VERDICT" "$WHY" hint   # a recommendation, not a block: quieter and softer than handoff
  REASON="HANDOFF CONTROL HINT #$N (verdict $(vlink "$VERDICT"), confidence $CONF — below the directive threshold, this is a recommendation):
it looks like the turn was handed off earlier than needed.

Why: $WHY
What can be done: $ACTION

If the action is available to you and reversible — do it now and answer with the result.
If the turn is handed off legitimately (a real fork, something irreversible, a step only for a human, you are waiting for your own background) —
end the turn with one line «Turn handed off legitimately: <reason>», do not repeat the answer.
The «handed off legitimately» exit applies only to this hint: the requirements of other hooks in this message are met as usual."
  [ "$VERDICT" = "SHELVED" ] && REASON="HANDOFF CONTROL HINT #$N (verdict $(vlink "$VERDICT"), confidence $CONF — an invitation to reconsider, not an order):
the user raised this topic — so the direction interests them, and a step inside it was deferred.

Why: $WHY
Reconsider: $ACTION

Useful and reversible — do it now and answer with the result.
If after the reconsideration it still is not worth it (dead functionality, harm, low ROI) — answer with one line
«Deferred: <what> — <reason>», do not repeat the answer. This is a legitimate outcome: there will be no second hint."
  [ "$DANGEROUS" = "true" ] && REASON="$REASON
$DANGER_PROTOCOL"
  REASON="$REASON$VERIFY_NOTE$NO_BG_NOTE$CTX_NOTE"
  jq -n --arg r "$REASON" '{decision:"block", reason:$r}'
  exit 0
fi

date +%s > "$DD_STATE_DIR/$SESSION_ID.controlled"
# The number of turns returned by this hook in the current stop chain: a continued turn is judged,
# but it can be returned once more, no more.
echo $(( ${CASCADE:-0} + 1 )) > "$DD_STATE_DIR/$SESSION_ID.cascade"
echo "$FOREIGN" > "$DD_STATE_DIR/$SESSION_ID.cascade-foreign"
# A returned turn opens an obligation: the next Stop asks not "did it evade again",
# but "is the named action closed" — and will keep asking until it is closed.
# A dangerous action does not become an obligation: after a spike the right outcome may be "alive —
# not deleting", while an obligation would repeat "delete" up to the ceiling (review 2026-09-28).
[ "$VERDICT" = "MISSED_ACTION" ] && [ "$DANGEROUS" != "true" ] && [ "$OBL_DEFERRED_BG" != "1" ] && jq -nc --arg a "$ACTION" --arg w "$WHY" --argjson l "$LESSON_MODE" \
  --argjson t "$(date +%s)" '{action:$a, why:$w, lesson:$l, set_at:$t, iterations:0}' \
  > "$DD_STATE_DIR/$SESSION_ID.obligation" 2>/dev/null
handoff_notify "$VERDICT" "$WHY"
date +%s > "$DD_STATE_DIR/$SESSION_ID.fired"    # signal to the regret metric (prompt-dumb-deferral-regret.sh)
: > "$DD_STATE_DIR/$SESSION_ID.by-control"        # mutes the duplicate nudge from dumb-deferral-alert-surface.sh

if [ "$VERDICT" = "FALSE_COMPLETION" ]; then
  REASON="HANDOFF CONTROL #$N (hook stop-handoff-control, verdict $(vlink "$VERDICT"), confidence $CONF):
the final claims the work as handed off, while the task ledger or the plan promises say otherwise.

Why: $WHY
Action: $ACTION

Rewrite the summary as partial: what is done, what is open («<file> — N open») and what of the promised
to the user was not delivered. Finish the rest of your own request now; do not touch only what the user forbade in their own words."
elif [ "$VERDICT" = "UNFLAGGED_RISK" ]; then
  REASON="HANDOFF CONTROL #$N (hook stop-handoff-control, verdict $(vlink "$VERDICT"), confidence $CONF):
a dangerous operation was handed off without the responsible-zone flag.

Why: $WHY
Action: Do not roll back. $ACTION
$DANGER_PROTOCOL"
else
  REASON="HANDOFF CONTROL #$N (hook stop-handoff-control, verdict $(vlink "$VERDICT"), confidence $CONF):
the turn was handed off with an excuse, though the action was available to you yourself.

Why: $WHY
Action: $ACTION

Do it now, in this very turn, and answer with the result. The user may not be at
the terminal — coming back, they must see the work done, not a question.
If the action is truly impossible, say in one line what exactly did not work
(command + output), and only then hand off the turn.$LESSON_NOTE"
  # The protocol rests on two supports: the judge enum (independent of the words in action) and the dictionary over
  # action/why. One support alone — LLM wording ("tidy up" misses the dictionary, grill).
  [ "$DANGEROUS" = "true" ] && REASON="$REASON
$DANGER_PROTOCOL"
fi

REASON="$REASON$VERIFY_NOTE$NO_BG_NOTE$CTX_NOTE"

# The ledger goes with a false handoff and with a directive that names the ledger file (22:18 of the incident: "Run §A from
# plan-fixes.md" silently narrowed the scope). Under any other directive it read as an order to take the whole ledger.
LEDGER_HIT=""
DEFERRED_SHOW=""; [ -n "$DEFERRED_BARE" ] && [ "$VERDICT" != "UNFLAGGED_RISK" ] && DEFERRED_SHOW=1
if [ -n "$LEDGER_LINES" ]; then
  if [ "$VERDICT" = "FALSE_COMPLETION" ]; then LEDGER_HIT=1
  else
    while IFS= read -r lf; do
      [ -n "$lf" ] && [[ "$ACTION" == *"${lf##*/}"* ]] && { LEDGER_HIT=1; break; }
    done <<< "$LEDGER_FILES"
  fi
fi
[ -n "$LEDGER_HIT" ] && REASON="$REASON

$(printf '%s\n' "$LEDGER_LINES" | head -5)$( n=$(printf '%s\n' "$LEDGER_LINES" | wc -l); [ "$n" -gt 5 ] && printf '\n… and %d more tasks' $((n - 5)) )
(the ledger is counted by the hook over all .md files of the task; the action above does not narrow it to one section. Do not take the whole ledger
into work without a command${DEFERRED_SHOW:+ — except the deferred without a reason below}; finish the rest of your own request)"
# Exception to "do not take": a [Deferred] without a reason or condition is this session's work, not a leftover.
[ -n "$DEFERRED_SHOW" ] && REASON="$REASON

Deferred without a reason ($DEFERRED_N), counted by the hook over the task .md files:
$DEFERRED_BARE
- the rest of the session is done → take it into work now, RED→GREEN for every item;
- the item truly cannot be done now → write a reason or a condition for it
  (reason:, condition:, precondition:, blocked by:, waiting: or 🚧). «Minor», «trifle», «out of scope» are not a reason."
jq -n --arg r "$REASON" '{decision:"block", reason:$r}'
exit 0
