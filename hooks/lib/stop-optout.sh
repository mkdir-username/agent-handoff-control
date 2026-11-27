#!/usr/bin/env bash
# stop-optout.sh — stop_optout <prompt text>: the user asked not to have the turn pushed back (rc 0).
#
# The rule lives in three places because there are three entry points: OPT_OUT in the Claude Code
# dispatcher (drops the push before the hooks run), this helper (DSH adapters call the hooks
# directly, bypassing the dispatcher) and opt_out inside the dumb-deferral DSH hook (checked in
# the same jq pass). A test watches the three implementations for drift.
#
# The alternatives mirror OPT_OUT one for one, without `$`/`\Z`: POSIX `$` also matches before a
# trailing newline, which would give a false opt-out on "x //\n".
#   1. \S //\Z                             — " //" strictly at the end
#   2. \A\s*/ss(?:\s|\Z)                   — /ss opens the request
#   3. \A\s*//\s*\Z                        — bare //
#   4. (?:\A|\s)/(?:simple|\?)(?:\s|\Z)    — /simple or /? as a standalone word

stop_optout() {
  local p=${1-}
  [ -n "$p" ] || return 1

  # 1. " //" at the end, preceded by a non-blank character.
  case $p in *[![:space:]]' //') return 0 ;; esac

  local lead=${p#"${p%%[![:space:]]*}"}
  # 3. Bare // (spaces and newlines around it are allowed).
  local core=${lead%"${lead##*[![:space:]]}"}
  [ "$core" = '//' ] && return 0

  # 2. /ss opens the request.
  case $lead in /ss|/ss[[:space:]]*) return 0 ;; esac

  # 4. /simple or /? as a standalone word anywhere. Globbing is off for the split:
  # a `*` in the text must not expand into file names.
  local globbed=0 rc=1 tok
  case $- in *f*) ;; *) set -f; globbed=1 ;; esac
  for tok in $p; do
    case $tok in /simple|/\?) rc=0; break ;; esac
  done
  [ "$globbed" -eq 1 ] && set +f
  return "$rc"
}
