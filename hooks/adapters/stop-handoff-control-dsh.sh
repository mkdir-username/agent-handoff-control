#!/usr/bin/env bash
# stop-handoff-control-dsh.sh — DSH adapter for the turn-handoff controller.
#
# DSH sends a Stop payload without `last_assistant_message` and with an empty `transcript_path`, so
# the final, the request and the turn's ACTIONS are rebuilt from the session journal and handed to
# the regular stop-handoff-control.sh in its Claude shape. The transcript is mandatory: without it
# the judge sees "TOOLS: —", cannot verify that the turn did anything, and returns the turn again
# and again (2026-11-12: two obligations in a row over real work).
# Fail-open: no journal, no jq/zstd, no answer from the judge → exit 0 with no output.
#
# Opt-out: in Claude Code the request's trigger words are stripped before the hooks run, while DSH
# calls the adapter directly — so the same rule is read here from the shared helper (the parity of
# the three implementations is guarded by the stop-optout tests). The whole call is dropped,
# including the restart_session hint: the user asked for a turn without a push.
set -uo pipefail

# The profile mounts this adapter as a symlink under ~/.claude/hooks, so the dirname of the invoked
# path is the Claude hooks dir rather than the controller home: the core hook is resolved through the
# link. Without that, $HOOK_DIR/stop-handoff-control.sh is missing and the call dies before the judge
# — silently, because fail-open writes no log of its own (2026-11-28: five hours of unaudited turns).
_self="${BASH_SOURCE[0]}"
while [ -L "$_self" ]; do
  _link="$(readlink "$_self")"
  case "$_link" in
    /*) _self="$_link" ;;
    *) _self="$(dirname "$_self")/$_link" ;;
  esac
done
HOOK_DIR="$(cd "$(dirname "$_self")/.." && pwd)"
unset _self _link
HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"

# shellcheck source=../lib/stop-optout.sh
. "$HOOK_DIR/lib/stop-optout.sh" 2>/dev/null || true

# Fail-open stays silent about the verdict, not about itself: an early exit writes one line with the
# reason, so a controller that stopped judging is found in the log instead of an investigation
# (2026-11-28: five hours of unaudited turns from an exit nobody could see).
DISPATCH_LOG="${STOP_DISPATCH_LOG:-$HANDOFF_CTL_HOME/stop-dispatch.log}"
dispatch() {  # <reason>
  mkdir -p "$(dirname "$DISPATCH_LOG")" 2>/dev/null
  printf '%s %s rc=%s sid=%s\n' "$(date +%Y-%m-%dT%H:%M:%S)" stop-handoff-control-dsh \
    "$1" "${SID:-}" >>"$DISPATCH_LOG" 2>/dev/null || true
}

# A judged turn used to leave no trace at all: the log told only about the exits, so silence read the
# same whether the controller ran or was never called.
note() {  # <what happened>
  mkdir -p "$(dirname "$DISPATCH_LOG")" 2>/dev/null
  printf '%s %s %s sid=%s\n' "$(date +%Y-%m-%dT%H:%M:%S)" stop-handoff-control-dsh \
    "$1" "${SID:-}" >>"$DISPATCH_LOG" 2>/dev/null || true
}

SESSIONS="${HANDOFF_DSH_SESSIONS:-${DSH_HOME:-$HOME/.dsh}/sessions}"
ENV_FILE="${HANDOFF_CTL_ENV_FILE:-$HANDOFF_CTL_HOME/env}"
SETTLE="${HANDOFF_DSH_SETTLE:-0.6}"
RETRY_DELAY="${HANDOFF_DSH_RETRY_DELAY:-0.25}"
PROMPTS_DIR="${HANDOFF_PROMPT_DIR:-$HANDOFF_CTL_HOME/prompts}"

# DSH strips variables whose names look sensitive (KEY/TOKEN/SECRET) from child processes, so the
# judge's key comes from an env file the user owns. Never from the payload or a log.
if [ -f "$ENV_FILE" ]; then
  while IFS='=' read -r k v; do
    case "$k" in
      DEEPSEEK_API_KEY|OPENCODE_API_KEY|HANDOFF_CTL_*) export "$k=$v" ;;
    esac
  done < "$ENV_FILE"
fi

# The core hook is chosen after the env file: the same file that carries the judge key also picks the
# hook (HANDOFF_CTL_HOOK), so a machine can keep its tuned hook while the package ships its default.
HOOK="${HANDOFF_CTL_HOOK:-$HOOK_DIR/stop-handoff-control.sh}"

# The canary asks the adapter which hook it resolved; the answer must not depend on a payload.
if [ "${1:-}" = "--print-hook" ]; then printf '%s\n' "$HOOK"; exit 0; fi

INPUT=$(cat) || { dispatch no-input; exit 0; }
SID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null) || { dispatch no-jq; exit 0; }
[ -n "$SID" ] || { dispatch no-session-id; exit 0; }
case "$SID" in *[!A-Za-z0-9-]*) dispatch bad-session-id; exit 0 ;; esac

SESSION_FILE="${HANDOFF_DSH_SESSION_FILE:-}"
if [ -z "$SESSION_FILE" ]; then
  # The id form depends on when the session was created (`<uuid>` or `session-<uuid>`), while the
  # journal directory may keep the other form — every spelling is probed before giving up.
  for id in "$SID" "${SID#session-}" "session-${SID#session-}"; do
    found=""
    for f in "$SESSIONS"/*/"$id"/session.v4.jsonl.zstd; do
      [ -f "$f" ] && { found="$f"; break; }
    done
    [ -n "$found" ] && { SESSION_FILE="$found"; break; }
  done
fi
[ -n "$SESSION_FILE" ] && [ -f "$SESSION_FILE" ] || { dispatch no-journal; exit 0; }

TMP="$(mktemp)" || { dispatch no-temp; exit 0; }
# Empty until built: the trap removes the files on early exits too (unbound under set -u otherwise).
TR_FILE=""
FINAL_FILE=""
trap 'rm -f "$TMP"; [ -z "$FINAL_FILE" ] || rm -f "$FINAL_FILE"; [ -z "$TR_FILE" ] || rm -f "$TR_FILE"' EXIT
FINAL_FILE="$(mktemp)" || { dispatch no-temp; exit 0; }
# Journal snapshot: the file is appended by a compressed stream, so the same call at different moments
# gives different tails.
snapshot() {
  case "$SESSION_FILE" in
    *.zstd)
      # A half-written stream returns rc 1 and no output, and the turn passes without a verdict:
      # Stop fires 1 ms after the message is written (measurement 2026-11-06, 1 turn in 7).
      local try=0
      while [ "$try" -lt 4 ]; do
        zstd -dc "$SESSION_FILE" > "$TMP" 2>/dev/null && break
        try=$((try + 1)); sleep "$RETRY_DELAY"
      done
      [ "$try" -lt 4 ] || return 1
      ;;
    *) cp "$SESSION_FILE" "$TMP" 2>/dev/null || return 1 ;;
  esac
  # A subagent's final is a report to its parent, not a handover of the turn to a human.
  HEAD=$(head -1 "$TMP" | jq -r '[.parentSession // "", .origin // ""] | @tsv' 2>/dev/null)
  case "$HEAD" in *subagent*) return 2 ;; esac
  return 0
}
# rc 2 is a subagent journal: its final is a report to the parent, not a handover — skip in silence.
snapshot
case "$?" in
  0) ;;
  2) exit 0 ;;
  *) dispatch journal-unreadable; exit 0 ;;
esac

# Goal round: the LAST message that produced the request decides. A human steer and a user-stop
# (cancellation) reset the round: the judge judges the human's turn, not the autonomous round.
LAST_REQ=$(jq -rs '
  [ .[] | select(.type=="agent/inbox/spliced")
    | .data.inserted[]?
    | select((.source.kind // "") == "user" or (.source.kind // "") == "user-stop"
             or ((.source.kind // "") == "goal" and (.source.round // 0) > 0))
    | {kind:(.source.kind // ""), round:(.source.round // 0), goalId:(.source.goalId // "")} ] | last // {}' "$TMP" 2>/dev/null)
GOAL_ROUND=$(printf '%s' "$LAST_REQ" | jq -r 'if (.kind // "") == "goal" then (.round // 0) else 0 end' 2>/dev/null)
GOAL_ID=$(printf '%s' "$LAST_REQ" | jq -r '.goalId // ""' 2>/dev/null)
case "$GOAL_ROUND" in ''|*[!0-9]*) GOAL_ROUND=0 ;; esac

# The request is only source.kind=user: hook continuations arrive through the same event.
PROMPT=$(jq -rs '
  [ .[] | select(.type=="agent/inbox/spliced") | .data.inserted[]?
    | select((.source.kind // "") == "user")
    | .content[]? | select(.type=="text") | .text ] | last // ""' "$TMP" 2>/dev/null)

# " //" at the end of the request, /ss first, a bare //, /simple or /? as a separate word — the user
# waits for an answer without a push. The opt-out applies to the human's turn: "//" in an earlier
# message does not mute an autonomous round.
OPTOUT=0
if [ "$GOAL_ROUND" -eq 0 ] && declare -F stop_optout >/dev/null && stop_optout "$PROMPT"; then OPTOUT=1; fi
if [ "$OPTOUT" -eq 1 ]; then
  OPTOUT_LOG="${STOP_DISPATCH_LOG:-$HANDOFF_CTL_HOME/stop-dispatch.log}"
  mkdir -p "$(dirname "$OPTOUT_LOG")" 2>/dev/null
  printf '%s %s rc=skip-optout %sms\n' "$(date +%Y-%m-%dT%H:%M:%S)" stop-handoff-control-dsh 0 \
    >>"$OPTOUT_LOG" 2>/dev/null
  exit 0
fi

last_final() {
  jq -rs '
    [ .[] | select(.type=="assistant/message")
      | {t:(.data.turn // 0),
         x:([.data.message.content[]? | select(.type=="text") | .text] | join(""))}
      | select(.x != "") ] | last // {} | .x // ""' "$TMP" 2>/dev/null
}
FINAL=$(last_final)
[ -n "$FINAL" ] || { dispatch no-final; exit 0; }

# At Stop the journal tail is sometimes still in the compressor: a turn with real work and a report
# was judged by the previous step's ⏵ line (2026-11-06, MISSED_ACTION on a finished handover). A
# second snapshot after a pause takes the real final; if it does not arrive, the first one stays and
# fail-open is unchanged.
[ "$SETTLE" = "0" ] || sleep "$SETTLE"
if snapshot; then
  NEXT=$(last_final)
  [ -n "$NEXT" ] && FINAL="$NEXT"
fi

# A fact from the fresh snapshot: complete is written at the end of the round and may still be in the
# buffer of the first snapshot.
if [ "$GOAL_ROUND" -gt 0 ] && [ -n "$GOAL_ID" ]; then
  LAST_OP=$(jq -rs '[ .[] | select(.type=="goal/change") | .data.operation // "" ] | last // ""' "$TMP" 2>/dev/null)
  [ "$LAST_OP" = "clear" ] && GOAL_ROUND=0
fi
if [ "$GOAL_ROUND" -gt 0 ] && [ -n "$GOAL_ID" ]; then
  GOAL_LINES=$(jq -rs --arg id "$GOAL_ID" '
    ([ .[] | select(.type=="goal/change") | select((.data.goal.id // "") == $id) ] | last // {}) as $ch
    | ($ch.data.goal // {}) as $g
    | [ ($g.objective // "" | gsub("[\n\r\t]"; " ") | gsub(">>>"; "> > >") | gsub("<<<"; "< < <") | .[0:300]),
        ($g.maxGoalRounds // "" | tostring), ($g.phase // "") ][]' "$TMP" 2>/dev/null)
  GOAL_OBJECTIVE=""; GOAL_MAX=""; GOAL_PHASE=""
  { read -r GOAL_OBJECTIVE; read -r GOAL_MAX; read -r GOAL_PHASE; } <<<"$GOAL_LINES"
  if [ -n "$GOAL_OBJECTIVE" ] && [ -n "$GOAL_PHASE" ]; then
    export HANDOFF_CTL_GOAL_ROUND="round ${GOAL_ROUND}/${GOAL_MAX:-?} · phase ${GOAL_PHASE} · goal: ${GOAL_OBJECTIVE}"
  fi
fi

# prompt-cache.sh does not run in DSH: without the file the judge does not see the request.
mkdir -p "$PROMPTS_DIR" 2>/dev/null || true
{ printf '%s' "$PROMPT" > "$PROMPTS_DIR/$SID.last-prompt"; } 2>/dev/null || true

printf '%s' "$FINAL" > "$FINAL_FILE" || { dispatch no-temp; exit 0; }

# Claude shape of the journal: the judge and its helpers read type=user/assistant and tool_use.
build_transcript() {
  local out
  out=$(jq -rcs '
    # DSH writes tool names in lower case (write/edit/bash), the Claude shape knows them capitalised:
    # without the translation the helpers and the judge see "a turn without edits" (incident 2026-11-16).
    def canon:
      {"write":"Write","edit":"Edit","multiedit":"MultiEdit","read":"Read","bash":"Bash",
       "grep":"Grep","glob":"Glob","webfetch":"WebFetch","task":"Task","skill":"Skill"}[.] // .;
    # DSH carries time in .time (ms), a Claude transcript in .timestamp. Without the translation the
    # background window (3600 s) drops every record (t=0) and "BG IN FLIGHT" is always 0.
    def ts: if (.time? | type) == "number" then (.time / 1000 | todateiso8601) else null end;
    # DSH answers a subagent launch with "started subagent <id>", while the background counter in the
    # controller knows only the Claude Code wording. Without the translation "BG IN FLIGHT" is always
    # 0, and a legitimate wait for the report of an independent reviewer gets MISSED_ACTION (2026-11-23).
    def launched($t):
      ($t | try capture("started subagent (?<id>[A-Za-z0-9-]+)").id catch "") as $id
      | "Async agent launched successfully.\nagentId: \($id)\n\($t)";
    ([ .[] | select(.type=="tool/call")
       | {key:(.data.callId // ""), value:((.data.name // "") | ascii_downcase)} ]
      | from_entries) as $calls
    | [ .[] | . as $e
      | if $e.type=="agent/inbox/spliced" then
          ([ $e.data.inserted[]? | select((.source.kind // "") == "user"
                    or ((.source.kind // "") == "goal" and (.source.round // 0) > 0))
             | (.content[]? | select(.type == "text") | .text) ] | join("\n")) as $p
          | select($p != "") | {type:"user", timestamp:ts, message:{role:"user", content:$p}}
        # Subagent completion: the launch/complete pair closes the background. The <task-notification>
        # shape is shared with Claude Code — a record in it does not move the turn boundary (bg_pending,
        # TURN_TS).
        elif $e.type=="user/message" and (($e.data.source.kind // "") | test("^(subagent-settled|agent-message)$")) then
          "<task-notification><status>\($e.data.source.kind)</status><task-id>\($e.data.source.senderSessionId // "")</task-id></task-notification>" as $n
          | select(($n | test("<task-id></task-id>")) | not)
          | {type:"user", timestamp:ts, message:{role:"user", content:$n}}
        elif $e.type=="tool/call" then
          {type:"assistant", timestamp:ts, message:{content:[{type:"tool_use", id:($e.data.callId // ""),
            name:(($e.data.name // "") | canon),
            input:(($e.data.arguments // "{}")
                   | if type=="string" then (try fromjson catch {raw:.}) else . end)}]}}
        elif $e.type=="tool/result" then
          ([ $e.data.message.content[]? | select(.type == "text") | .text ] | join("\n")) as $t
          | {type:"user", timestamp:ts, message:{content:[{type:"tool_result",
            tool_use_id:($e.data.message.toolCallId // ""),
            is_error:($e.data.message.isError // false),
            content:[{type:"text",
              text:(if (($calls[$e.data.message.toolCallId // ""] // "") == "subagent")
                      and (($e.data.message.isError // false) | not) then launched($t) else $t end)}]}]}}
        elif $e.type=="assistant/message" then
          {type:"assistant", timestamp:ts, message:{content:[{type:"text",
            text:([ $e.message.content[]? | select(.type=="text") | .text ] | join("\n"))}]}}
        else empty end ] | .[]' "$TMP" 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  TR_FILE="$(mktemp)" || return 1
  printf '%s\n' "$out" > "$TR_FILE"
}
build_transcript || TR_FILE=""

PAYLOAD=$(printf '%s' "$INPUT" | jq -c --rawfile final "$FINAL_FILE" --arg tr "$TR_FILE" \
  '. + {last_assistant_message:$final, transcript_path:$tr, stop_hook_active:false}' 2>/dev/null) || { dispatch no-payload; exit 0; }

# DSH always sends stop_hook_active=false, so the hook's own cascade ceiling never engages: the
# returns for the current request are counted in the journal (the harness writes them, not a sandbox
# hook), otherwise the judge extends the turn forever (spike: 126 blocks).
MAX_BLOCKS="${HANDOFF_DSH_MAX_BLOCKS:-6}"
case "$MAX_BLOCKS" in ''|*[!0-9]*) MAX_BLOCKS=6 ;; esac
BLOCKS=$(jq -rs '
  . as $all
  | ([ range(0; length)
       | select($all[.] | .type=="agent/inbox/spliced"
                and ([.data.inserted[]? | select((.source.kind // "")=="user"
                      or ((.source.kind // "")=="goal" and (.source.round // 0) > 0))] | length) > 0) ]
     | last) as $i
  | [ $all[($i // 0):][] | select(.type=="agent/inbox/spliced")
      | .data.inserted[]? | select((.source.kind // "")=="hooks-claude-code") ] | length' "$TMP" 2>/dev/null)
case "$BLOCKS" in ''|*[!0-9]*) BLOCKS=0 ;; esac
[ "$BLOCKS" -lt "$MAX_BLOCKS" ] || { dispatch max-blocks; exit 0; }

# The controller's banner used to arrive without a transcript: the session name fell back to the
# account name, there was no tty, and the click looked for a tab with that name and did not find it
# (2026-11-06). The name comes from the journal, the id from the Stop payload, the tty from the TUI
# process. The id is the authority for a click: the focus helper finds the owner of session.lock and
# its tab by it even when the ancestor walk gave no tty (2026-11-25); the tty stays a hint.
dsh_session_tty() {
  local p=$PPID comm tty
  while [ "${p:-1}" -gt 1 ]; do
    read -r comm tty <<<"$(ps -o comm=,tty= -p "$p" 2>/dev/null)"
    case "${comm##*/}" in
      node*|bun*|dsh*) [ "${tty:-??}" != "??" ] && { printf '%s' "$tty"; return 0; } ;;
    esac
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
  done
  return 0
}

HANDOFF_CTL_NOTIFY_TITLE=$(jq -rs '[ .[] | select(.type=="session/title") | .data.title ] | last // ""' "$TMP" 2>/dev/null)
[ -z "${HANDOFF_CTL_NOTIFY_TITLE:-}" ] || export HANDOFF_CTL_NOTIFY_TITLE
HANDOFF_CTL_NOTIFY_TTY=$(dsh_session_tty)
[ -z "${HANDOFF_CTL_NOTIFY_TTY:-}" ] || export HANDOFF_CTL_NOTIFY_TTY
HANDOFF_CTL_NOTIFY_SID="$SID"
export HANDOFF_CTL_NOTIFY_SID

# The key is already exported from the env file above, so the judge runs as a plain child process.
ctl_run() { bash "$HOOK"; }

OUT=$(printf '%s' "$PAYLOAD" | ctl_run 2>/dev/null) || { dispatch judge-failed; exit 0; }
# DSH renders a Stop hook's message as plain text: an OSC 8 link to .handoffrate and ANSI colours only
# litter the agent's context and hide the verdict word between ESC bytes. If the answer does not parse,
# it is passed through as is: losing the block is worse than losing the strip.
CLEAN=$(printf '%s' "$OUT" | jq -c '
  (.reason? // empty) as $r
  | .reason = ($r | gsub("\u001b\\]8;;[^\u001b]*\u001b\\\\"; "")
                   | gsub("\u001b\\[[0-9;]*m"; ""))' 2>/dev/null)
[ -n "$CLEAN" ] || CLEAN="$OUT"
note "judged ${#CLEAN}b"

# A restart of its own: an edit that takes effect only from the next TUI start (a vendor patch, a
# profile line, a plugin) requires a restart_session call. Without it the turn is "handed over" with a
# promise that the human will restart — that is postponed work. The return ceiling is shared
# (HANDOFF_DSH_MAX_BLOCKS), so there is no loop here.
RESTART_HINT=$(jq -rs '
  select((env.DSH_RUNTIME_BOOT_ID // "")=="")
  | . as $all
  | ([ range(0; length)
       | select($all[.] | .type=="agent/inbox/spliced"
                and ([.data.inserted[]? | select((.source.kind // "")=="user")] | length) > 0) ]
     | last) as $i
  | [ $all[($i // 0):][] | select(.type=="tool/call") | .data ] as $calls
  | [ $calls[] | select(.name=="restart_session") | . as $call
      | select(any($all[]; .type=="tool/result" and .data.message.toolCallId==$call.callId
          and .data.message.isError==false
          and any(.data.message.content[]?; .type=="text" and ((.text // "") | startswith("restart scheduled:"))))) ] as $restarts
  | [ $calls[]
      | select((.name // "" | ascii_downcase) | test("^(bash|write|edit|multiedit|str_replace_editor|write_file|edit_file)$"))
      | . as $call
      | (.arguments | if type=="string" then (try fromjson catch {}) else . end) as $args
      | select(if (.name | ascii_downcase)=="bash" then
          ($args.command // "" | test("(^|[\n;&|][[:space:]]*)([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]+[[:space:]]+)*(node|bash|sh)[[:space:]]+([^[:space:]]*/)?patch-dsh-[^[:space:];|&]+"; "m"))
        elif (.name | ascii_downcase)=="str_replace_editor" then ($args.command // "")!="view"
        else true end)
      | select(any($all[]; .type=="tool/result" and .data.message.toolCallId==$call.callId and .data.message.isError==false))
      # The FILE NAME is measured, not the whole argument text: a mention of patch-dsh-*.mjs in the
      # body of a note or a manifest is not a runtime edit (false restart 2026-11-17).
      | (if (.name | ascii_downcase) == "bash" then ($args.command // "")
         else (($args.file_path // $args.path // $args.filePath // "") | tostring) end)
      | select(test("patch-dsh-|/profiles/dsh-tui/|/\\.dsh/plugins/|dotfiles/dsh/plugins/")) ] as $touched
  | if ($restarts | length) == 0 and ($touched | length) > 0 then "hint" else "" end
' "$TMP" 2>/dev/null)
# The hint is appended to the judge's verdict, and with an empty verdict it becomes the block itself:
# a DSH Stop hook has no other place to put the text.
append_hint() {
  if [ -n "$CLEAN" ]; then
    MERGED=$(printf '%s' "$CLEAN" | jq -c --arg h "$1" '.reason = (((.reason // "") + "\n") + $h)' 2>/dev/null)
    [ -n "$MERGED" ] && CLEAN="$MERGED"
  else
    CLEAN=$(jq -nc --arg h "$1" '{decision:"block", reason:$h}')
  fi
}

if [ "$RESTART_HINT" = "hint" ]; then
  HINT=$(cat <<'TXT'
STOP: the turn edited something that takes effect only after a TUI restart (a vendor patch,
a dsh profile or a plugin), and restart_session was not called. Restart the session yourself:
call the restart_session tool with reason (why) and note (what to continue after the restart).
Handing the restart to a human is not needed.
TXT
)
  HINT="$HINT
If the restart_session tool is not in this process yet (the plugin is mounted at startup),
ask the human to run /restart once — after that the agent restarts itself."
  append_hint "$HINT"
fi

# Leaving plan mode is the agent's own call: the plan approval IS the permission to execute. A
# controller without this line demands work the mode forbids, and never names the exit tool
# (2026-11-15: three turns in a row).
PLAN_HINT=$(jq -rs '
  . as $all
  | ([ range(0; length) | select($all[.] | .type=="plan/mode") ] | last) as $i
  | select($i != null and (($all[$i].data.active // false) == true))
  | ([ $all[($i + 1):][] | select(.type=="tool/call") | .data.name ] | map(select(. == "exit_plan_mode")) | length) as $done
  | if $done == 0 then "hint" else "" end
' "$TMP" 2>/dev/null)
if [ "$PLAN_HINT" = "hint" ]; then
  HINT=$(cat <<'TXT'
STOP: the session is in plan mode and the turn was handed over as a wait. Leaving the mode is your
own call: call exit_plan_mode with the full plan — the approval is the permission to execute.
Postponing work onto the human is not needed.
TXT
)
  append_hint "$HINT"
fi
printf '%s' "$CLEAN"
exit 0
