#!/usr/bin/env bash
# git-state-check.sh — git_state_lines <transcript> <turn_ts>: the turn's git state, one line per repo.
#   "git-state <repo>: uncommitted turn edits: a,b" — files the turn edited with Edit/Write are not committed;
#   "git-state <repo>: push seen in the turn, N not sent" — push was called but commits did not reach upstream.
# Only the turn's own files: a dirty file from another session is not this turn's fact, and a block on
# it would be false. Only personal repos from GIT_STATE_ROOTS (default: $HOME): there the agent commits
# and pushes itself, while in a repo it does not own the commit is a command to the user.
# Consumer: stop-handoff-control.sh (journal kind:"git-state").
# No declare -A: hooks also run under /bin/bash 3.2.
# Incident 2026-10-25, 731a4e14: the controller guessed uncommitted and unsent work from prose twice.
git_state_lines() {
  local tr="$1" since="${2:-}" roots="${GIT_STATE_ROOTS:-$HOME}"
  [ -n "$tr" ] && [ -f "$tr" ] || return 0
  local calls
  calls=$(tail -n 4000 "$tr" | jq -R -c 'fromjson? // empty' 2>/dev/null | jq -r --arg since "$since" '
    def code: gsub("<<-?\\s*[\u0027\"]?(?<t>[A-Za-z_]+)[\u0027\"]?[^\\n]*\\n[\\s\\S]*?\\n\\k<t>(?=\\n|$)"; "<<H") | gsub("\u0027[^\u0027]*\u0027|\"(\\\\.|[^\"\\\\])*\""; "S");
    select(.type == "assistant" and (.timestamp // "") >= $since) | .message.content[]?
    | select(.type? == "tool_use")
    | if (.name | test("^(Edit|Write|NotebookEdit)$")) then "edit\t" + (.input.file_path // .input.notebook_path // "")
      elif .name == "Bash" and ((.input.command // "") | code | test("(^|[\\n;&|])\\s*git( -C \\S+)? push")) then
        "push\t" + (((.input.command // "") | capture("git -C [\"\u0027]?(?<d>[^\"\u0027 ]+)[\"\u0027]? push") | .d) // "-")
      else empty end' 2>/dev/null)
  [ -n "$calls" ] || return 0

  local kind path r in_root top prefix rel pairs="" push_tops="" push_bare=""
  while IFS=$'\t' read -r kind path; do
    [ -n "$path" ] || continue
    if [ "$kind" = push ] && [ "$path" = "-" ]; then push_bare=1; continue; fi
    path=${path/#\~/$HOME}
    in_root=""
    for r in $roots; do case "$path" in "$r"|"$r"/*) in_root=1; break ;; esac; done
    [ -n "$in_root" ] || continue
    # The root comes from the path itself via --show-prefix, not --show-toplevel: the latter resolves
    # symlinks (/var → /private/var) and the repo path in the line would differ from what the agent saw.
    if [ "$kind" = edit ]; then
      prefix=$(git -C "$(dirname "$path")" rev-parse --show-prefix 2>/dev/null) || continue
      rel="$prefix${path##*/}"
      top=${path%/"$rel"}
      pairs+="$top"$'\t'"$rel"$'\n'
    else
      prefix=$(git -C "$path" rev-parse --show-prefix 2>/dev/null) || continue
      top=${path%/}; [ -n "$prefix" ] && top=${top%/"${prefix%/}"}
      push_tops+="$top"$'\n'
    fi
  done <<< "$calls"

  local tops dirty ahead
  tops=$(printf '%s' "$pairs" | cut -f1 | sort -u)
  # A push without -C runs from the turn's cwd, which is not visible: the repos the turn edited are checked.
  [ -n "$push_bare" ] && push_tops+="$tops"$'\n'
  while IFS= read -r top; do
    [ -n "$top" ] || continue
    dirty=$(printf '%s' "$pairs" | awk -F'\t' -v t="$top" '$1 == t { print $2 }' | sort -u | tr '\n' '\0' \
      | xargs -0 git -c core.quotePath=false -C "$top" status --porcelain -- 2>/dev/null | cut -c4- | sort -u | paste -sd, -)
    [ -n "$dirty" ] && echo "git-state $top: uncommitted turn edits: $dirty"
  done <<< "$tops"
  while IFS= read -r top; do
    [ -n "$top" ] || continue
    ahead=$(git -C "$top" rev-list --count '@{u}..HEAD' 2>/dev/null) || continue
    [ "${ahead:-0}" -gt 0 ] && echo "git-state $top: push seen in the turn, $ahead not sent"
  done <<< "$(printf '%s' "$push_tops" | sort -u)"
  return 0
}
