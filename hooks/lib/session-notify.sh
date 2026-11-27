#!/usr/bin/env bash
# session-notify.sh — one sender of macOS notifications on behalf of a Claude Code session.
# There are many Ghostty tabs; a notification has to say WHAT happened and WHERE, and a click has to
# take you there. Banner skeleton — the status reads in a split second by its colour:
#   🟢 DONE  ·  Turn finished        ← class label + 2–3 words of status; macOS keeps the double spaces around "·"
#    ❯ <session title>              ← leading en space (U+2002): macOS strips a plain one. Same name as
#                                    the Ghostty tab: last /rename, else last ai-title, else the folder
#   ─────────────────────           ← 21 "─" fill ≥97% of the text field; 22 already wrap
#   <description, 1–2 lines>        ← only when given; longer is cut with an ellipsis
# The click runs lib/ghostty-focus-session <transcript> <tty>. The session id and title travel as
# GFS_* on the command line, because the sender's environment does not reach terminal-notifier's
# -execute, and a controller banner's transcript is temporary and already gone at click time.
# The class (error/warn/info/done/handoff/hint) sets label, icon and sound. Sound goes through
# afplay separately: a notification's own sound is muted by Notification Center settings, and a
# single system sound gets lost under music (measurement 2026-09-28).
# Test hook: $HANDOFF_CTL_NOTIFY_CMD receives <title> <class> <headline> <body>.
# Silent under bats unless that is set. Turn everything off: HANDOFF_CTL_NOTIFY=0.

HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"
_SESSION_NOTIFY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

session_title() {   # <transcript>
  local tr="$1" t=""
  # A DSH session has no Claude transcript: the tab name is known to the TUI, which passes it in.
  [ -n "${HANDOFF_CTL_NOTIFY_TITLE:-}" ] && { printf '%s' "$HANDOFF_CTL_NOTIFY_TITLE"; return 0; }
  if [ -n "$tr" ] && [ -f "$tr" ]; then
    t=$(command grep -F '"type":"custom-title"' "$tr" 2>/dev/null | tail -1 | jq -r '.customTitle // empty' 2>/dev/null)
    [ -n "$t" ] || t=$(command grep -F '"type":"ai-title"' "$tr" 2>/dev/null | tail -1 | jq -r '.aiTitle // empty' 2>/dev/null)
    # the session folder, not $PWD: the click calls this from a foreign cwd
    [ -n "$t" ] || t=$(command grep -m1 -o '"cwd":"[^"]*"' "$tr" 2>/dev/null | sed -E 's/.*"cwd":"([^"]*)"/\1/; s#.*/##')
  fi
  [ -n "$t" ] || t=$(basename "${PWD:-claude}")
  printf '%s' "$t"
}

# tty of the claude process that runs the hook: the click finds the tab by it even when the title
# is not unique (two sessions with one ai-title) or has not been assigned yet.
_session_tty() {
  [ -n "${HANDOFF_CTL_NOTIFY_TTY+x}" ] && { printf '%s' "$HANDOFF_CTL_NOTIFY_TTY"; return 0; }
  local p=$$ comm tty
  while [ "${p:-1}" -gt 1 ]; do
    read -r comm tty <<<"$(ps -o comm=,tty= -p "$p" 2>/dev/null)"
    case "${comm##*/}" in
      claude*) [ "${tty:-??}" != "??" ] && printf '%s' "$tty"; return 0 ;;
    esac
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
  done
  return 0
}

# The session tab is already in front of you — a "waiting for an answer" banner is just noise.
_session_tab_focused() {   # <title>
  [ "$(osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>/dev/null)" = "ghostty" ] \
    || return 1
  osascript -e 'on run argv' -e 'tell application "Ghostty"' \
    -e 'return (name of focused terminal of selected tab of front window) contains (item 1 of argv)' \
    -e 'end tell' -e 'end run' "$1" 2>/dev/null | command grep -qx true
}

# Class = priority. Sound only where you are needed: HANDOFF has its own signal, so the firing of
# stop-handoff-control is heard and recognised (the judge can be wrong — you should know when it acts).
#   handoff — only stop-handoff-control, Sosumi three times
#   hint    — a hint from the same controller below the threshold: a recommendation, one short Pop
#   error   — something broke, you are needed, Basso twice
#   warn    — work waits for your action, one quiet Tink
#   info    — for your information, silent
#   done    — turn finished, silent
_session_sound() {   # <class> → "<sound> <repeats> [step, s]"
  case "$1" in
    handoff) echo "${HANDOFF_CTL_NOTIFY_SOUND:-Sosumi} 3 0.5" ;;   # ~3 s: overlapping 0.18 played 1.9 s and got lost
    hint)    echo "Pop 1" ;;
    error)   echo "Basso 2" ;;
    warn)    echo "Tink 1" ;;
    *)       echo "" ;;
  esac
}

_session_label() {   # <class> → label at the start of the headline
  case "$1" in
    handoff) echo "🛑 HANDOFF" ;;
    hint)    echo "🟠 HINT" ;;
    error)   echo "🔴 ERROR" ;;
    warn)    echo "🟡 WARN" ;;
    done)    echo "🟢 DONE" ;;
    *)       echo "🔵 INFO" ;;
  esac
}

_session_icon() {   # <class>
  local r=/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources
  case "$1" in
    handoff|error) echo "$r/AlertStopIcon.icns" ;;
    warn|hint)     echo "$r/AlertCautionBadgeIcon.icns" ;;
    *)             echo "$r/ToolbarInfo.icns" ;;
  esac
}

# Emoji are stripped from the body: the banner carries one mark — the status colour. Anything past
# 90 characters is a third banner line already, so it is cut at a word with an ellipsis.
_session_body() {   # <text> → one line ≤90 characters, no emoji
  printf '%s' "$1" | tr '\n' ' ' \
    | perl -CSD -pe 's/[\p{Extended_Pictographic}\x{FE0F}\x{200D}\x{20E3}\x{1F1E6}-\x{1F1FF}]//g; s/ {2,}/ /g; s/^ +| +$//g;
                     if (length > 90) { $_ = substr($_, 0, 89); s/\s+\S*$//; $_ .= "\x{2026}" }'
}

_session_message() {   # <session title> <description> → text under the status headline
  printf ' ❯ %s' "$1"
  [ -n "$2" ] && printf '\n─────────────────────\n%s' "$2"
  return 0
}

# The click command. The session id travels as the VARIABLE NAME inside the command string, not just
# through the environment: terminal-notifier starts -execute as a separate process and the sender's
# environment does not reach it.
_session_focus_cmd() {   # <transcript> <tty> <sid> [title] → command for -execute
  local t="${4:-}"
  t=$(printf '%s' "$t" | tr '\n\r' '  ')
  printf 'GFS_SESSION=%s' "$(printf '%q' "${3:-none}")"
  [ -z "$t" ] || printf ' GFS_TITLE=%s' "$(printf '%q' "$t")"
  printf ' %s %s' "$_SESSION_NOTIFY_DIR/ghostty-focus-session" "$(printf '%q' "${1:-}")"
  [ -z "${2:-}" ] || printf ' %s' "$2"
}

session_notify() {   # <transcript> <class> <headline> <body>
  [ "${HANDOFF_CTL_NOTIFY:-1}" = "0" ] && return 0
  local tr="$1" kind="$2" head="$(_session_label "$2")  ·  $3" body title sid
  body=$(_session_body "$4")
  title=$(session_title "$tr")
  sid="${HANDOFF_CTL_NOTIFY_SID:-$(basename "${tr:-none}" .jsonl)}"
  # Log of what was sent: without it "a notification arrived" cannot be matched to a session or a hook.
  # Under bats only an explicitly set HANDOFF_CTL_NOTIFY_LOG is written.
  local nlog="${HANDOFF_CTL_NOTIFY_LOG:-}"
  [ -n "$nlog" ] || [ -n "${BATS_TEST_FILENAME:-}" ] || nlog="$HANDOFF_CTL_HOME/notify.jsonl"
  [ -n "$nlog" ] && mkdir -p "$(dirname "$nlog")" 2>/dev/null \
    && jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg k "$kind" --arg h "$head" \
    --arg b "$body" --arg t "$title" --arg s "$sid" --arg c "$(basename "${0:-?}")" \
    '{ts:$ts,kind:$k,head:$h,body:$b,title:$t,session:$s,caller:$c}' >> "$nlog" 2>/dev/null
  if [ -n "${HANDOFF_CTL_NOTIFY_CMD:-}" ]; then
    "$HANDOFF_CTL_NOTIFY_CMD" "$title" "$kind" "$head" "$body" >/dev/null 2>&1 &
    return 0
  fi
  [ -n "${BATS_TEST_FILENAME:-}" ] && return 0
  command -v osascript >/dev/null 2>&1 || return 0   # not macOS
  local tty; tty=$(_session_tty)
  # Everything in the background: the hook waits for neither AppleScript nor sound.
  (
    case "$kind" in
      warn|info|done) _session_tab_focused "$title" && exit 0 ;;
    esac
    local tn
    tn=$(command -v terminal-notifier 2>/dev/null || true)
    [ -n "$tn" ] || { [ -x /opt/homebrew/bin/terminal-notifier ] && tn=/opt/homebrew/bin/terminal-notifier; }
    if [ -n "$tn" ]; then
      # group: a repeat of the same class in the same session replaces the old banner instead of stacking.
      "$tn" -title "$head" -message "$(_session_message "$title" "$body")" \
        -contentImage "$(_session_icon "$kind")" -group "cc-$sid-$kind" \
        -execute "$(_session_focus_cmd "$tr" "$tty" "$sid" "$title")" >/dev/null 2>&1 &
    else
      # argv, not string substitution: quotes in the text would break the AppleScript. No click-to-focus.
      osascript -e 'on run argv' \
        -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
        -e 'end run' "$head" "$(_session_message "$title" "$body")" >/dev/null 2>&1 &
    fi
    set -- $(_session_sound "$kind")
    if [ -n "${1:-}" ]; then
      local snd="/System/Library/Sounds/$1.aiff" i
      for (( i = 0; i < ${2:-1}; i++ )); do afplay "$snd" & sleep "${3:-0.18}"; done
    fi
    wait
  ) >/dev/null 2>&1 &
  return 0
}

# A notification without a session — background scripts (reapers, launchd jobs): there is no click.
# The context is what stands on the "❯" line instead of a session: source and subject of the event.
plain_notify() {   # <class> <headline> <body> [context]
  [ "${HANDOFF_CTL_NOTIFY:-1}" = "0" ] && return 0
  local kind="$1" head="$(_session_label "$1")  ·  $2" body ctx="${4:-}" tn
  body=$(_session_body "$3")
  if [ -n "${HANDOFF_CTL_NOTIFY_CMD:-}" ]; then
    "$HANDOFF_CTL_NOTIFY_CMD" "$ctx" "$kind" "$head" "$body" >/dev/null 2>&1
    return 0
  fi
  command -v osascript >/dev/null 2>&1 || return 0   # not macOS
  [ -n "$ctx" ] && body=$(_session_message "$ctx" "$body")
  tn=$(command -v terminal-notifier 2>/dev/null || true)
  [ -n "$tn" ] || { [ -x /opt/homebrew/bin/terminal-notifier ] && tn=/opt/homebrew/bin/terminal-notifier; }
  if [ -n "$tn" ]; then
    "$tn" -title "$head" -message "$body" -contentImage "$(_session_icon "$kind")" >/dev/null 2>&1
  else
    osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
      -e 'end run' "$head" "$body" >/dev/null 2>&1
  fi
  set -- $(_session_sound "$kind")
  [ -n "${1:-}" ] && afplay "/System/Library/Sounds/$1.aiff" >/dev/null 2>&1 &
  return 0
}
