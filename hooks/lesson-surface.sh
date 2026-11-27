#!/usr/bin/env bash
# UserPromptSubmit: delivers to the next turn what stop-handoff-control.sh cannot say — a Stop hook's
# stdout never reaches the model, only additionalContext does. Four sources of state, one producer:
#   <sid>.delayed    — DELAYED_ANSWER lesson, consumed
#   <sid>.missed     — MISSED_ACTION below the block threshold, in the cooldown window or past the
#                      return ceiling, consumed
#   <sid>.obligation — an open obligation, a reminder, NOT consumed: it lives until the controller
#                      closes it (the counterpart of goal_status in a native /goal)
#   handoff-sli.alert — sensitivity drift over a week (_handoff-control-sli.py), shared by all
#                      sessions, consumed by the first prompt
set -uo pipefail
HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"
DD_STATE_DIR="${DD_STATE_DIR:-$HANDOFF_CTL_HOME/state}"
HANDOFF_CTL_LOG="${HANDOFF_CTL_LOG:-$HANDOFF_CTL_HOME/verdicts.jsonl}"
DELIVER_MAX="${HANDOFF_CTL_DELIVER_MAX:-900}"

INPUT=$(cat)
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // "default"' 2>/dev/null)
[[ "$SESSION_ID" =~ ^[A-Za-z0-9_.-]+$ ]] || SESSION_ID=default
PROMPT=$(printf '%s' "$INPUT" | jq -r '.prompt // ""' 2>/dev/null)
PARTS=""

add_part() {
  if [ -n "$PARTS" ]; then PARTS="$PARTS
"; fi
  PARTS="$PARTS$1"
}

fresh() {   # <ts> <window>
  [[ "$1" =~ ^[0-9]+$ ]] || return 1
  [ $(( $(date +%s) - $1 )) -le "$2" ]
}

DELAYED="$DD_STATE_DIR/$SESSION_ID.delayed"
if [ -f "$DELAYED" ]; then
  TS=$(jq -r '.ts // 0'  "$DELAYED" 2>/dev/null)
  WHY=$(jq -r '.why // ""' "$DELAYED" 2>/dev/null)
  rm -f "$DELAYED"
  if fresh "$TS" "$DELIVER_MAX"; then
    add_part "⏳ ANSWER DELAYED — the previous turn kept the user waiting on long probes although the answer was already found. $WHY
From now on: answer a question with what is already verified, marking what is not. Refinement goes to a Bash command with run_in_background: true, a background agent, or after the answer."
  fi
fi

MISSED="$DD_STATE_DIR/$SESSION_ID.missed"
if [ -f "$MISSED" ]; then
  TS=$(jq -r '.ts // 0' "$MISSED" 2>/dev/null)
  WHY=$(jq -r '.why // ""'       "$MISSED" 2>/dev/null)
  ACT=$(jq -r '.action // ""'    "$MISSED" 2>/dev/null)
  CONT=$(jq -r '.continued // 0' "$MISSED" 2>/dev/null)
  REASON=$(jq -r '.reason // ""' "$MISSED" 2>/dev/null)
  VERD=$(jq -r '.verdict // ""'  "$MISSED" 2>/dev/null)
  rm -f "$MISSED"
  if [ "$REASON" = "after_soft" ]; then
    NOBLOCK="In the previous turn you got a hint from the controller and handed the turn back without doing what it named. If the reason was legitimate — do nothing. If not — the rule is the same:"
  elif [[ "$CONT" =~ ^[1-9] ]]; then
    NOBLOCK="The turn was already returned in this chain, and the continuation announced instead of acting again.
The return ceiling is exhausted, so this is a lesson only now. The rule is the same:"
  elif [ "$REASON" = "bg_pending" ]; then
    NOBLOCK="The turn was not returned because background work was running (an Agent, Bash or Workflow), and waiting for its notification is legitimate. If the demand above is not about that work — the rule is the same:"
  elif [ "$REASON" = "cooldown" ]; then
    NOBLOCK="The turn was not returned only because of the controller's pause after a recent closed \"impossible\". The rule is the same:"
  else
    NOBLOCK="The turn was not returned only because the controller's confidence was below the block threshold. The rule is the same:"
  fi
  if [ "$VERD" = "FALSE_COMPLETION" ] && fresh "$TS" "$DELIVER_MAX"; then
    add_part "⚠️ COMPLETION CLAIM DOES NOT MATCH THE RECORD — the turn-handoff controller reviewed the previous final: $WHY
What to do: $ACT
Write the result as partial: what is done, what is open (\"<file> — N open\"), and what of the promise to the user was not delivered."
  elif [ "$VERD" = "UNFLAGGED_RISK" ] && fresh "$TS" "$DELIVER_MAX"; then
    add_part "⚠️ DANGEROUS CHANGE WITHOUT A FLAG — the turn-handoff controller reviewed the previous final: $WHY
Do not roll back. Verify what was removed with tools (liveness-check, codegraph, knip, /load-bearing-check)
and report in the next final with a ⚠️ RESPONSIBLE ZONE block: what was removed, \"Evidence:\"
command → result, \"Rollback:\" command. If the spike decided it — no question; if not — \"Waiting for a decision:\" and AskUserQuestion.
A reversible technique (git revert, calls and tests checked) needs no flag: decide yourself and report in one line."
  elif fresh "$TS" "$DELIVER_MAX"; then
    add_part "⚠️ TURN HANDED BACK UNFINISHED — the turn-handoff controller reviewed the previous final: $WHY
What you should have done yourself: $ACT
$NOBLOCK
a step you named that is available to you and reversible is done in the same turn, not announced
with a \"👉 Next\" line. The user may be away from the terminal — they should come back to work,
not to a promise."
  fi
fi

OBL="$DD_STATE_DIR/$SESSION_ID.obligation"
# A live user message supersedes the obligation: they saw the handed-back turn and set the course
# themselves. The obligation judge sees only the current turn, and after a topic change it would keep
# the old action open up to the return ceiling (incident 2026-09-23: three false returns on top of
# new requests). Background-task notifications arrive through the same event but are not the user —
# they are skipped.
if [ -s "$OBL" ] && [ -n "$PROMPT" ] && [[ "$PROMPT" != "<task-notification"* ]]; then
  OBL_ACT=$(jq -r '.action // ""' "$OBL" 2>/dev/null)
  rm -f "$OBL"
  mkdir -p "$(dirname "$HANDOFF_CTL_LOG")" 2>/dev/null
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "$SESSION_ID" --arg a "$OBL_ACT" \
    '{ts:$ts,session:$s,verdict:"OBLIGATION",outcome:"superseded",
      reason:"new user message",action:$a,blocked:false}' >> "$HANDOFF_CTL_LOG" 2>/dev/null
fi
if [ -s "$OBL" ]; then
  SET_AT=$(jq -r '.set_at // 0'     "$OBL" 2>/dev/null)
  ACT=$(jq -r    '.action // ""'    "$OBL" 2>/dev/null)
  ITER=$(jq -r   '.iterations // 0' "$OBL" 2>/dev/null)
  if [ -n "$ACT" ] && fresh "$SET_AT" "${HANDOFF_CTL_OBLIGATION_TTL:-3600}"; then
    add_part "⛔ OBLIGATION OPEN (turn returns so far: $ITER) — $ACT
It is checked at EVERY end of turn and drops by itself once the action is done.
If it is impossible — hits a ban, needs a live human or an unavailable resource —
say so in one line with proof: the obligation closes and will not repeat."
  fi
fi

# Sensitivity drift over a week is computed by _handoff-control-sli.py; the alert is shared and rides
# the first prompt.
SLI_ALERT="$DD_STATE_DIR/handoff-sli.alert"
if [ -s "$SLI_ALERT" ]; then
  add_part "📉 $(cat "$SLI_ALERT")
Tell the user about it in one line at the beginning of the answer."
  rm -f "$SLI_ALERT"
fi

[ -n "$PARTS" ] || exit 0
jq -n --arg c "$PARTS" \
  '{hookSpecificOutput:{hookEventName:"UserPromptSubmit", additionalContext:$c}}'
exit 0
