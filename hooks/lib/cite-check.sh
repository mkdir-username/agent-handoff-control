#!/usr/bin/env bash
# cite-check.sh — cite_bad "<text>": path:N references from the text that cannot exist —
# the file is missing or line N is past the end of the file (a range :A-B counts by B). One per line.
# Only an absolute path at the start of a token: a relative one depends on an unknown cwd, `~/…` and
# URLs cannot be checked — a false alarm at the controller is worse than a miss. Code fences are skipped.
# Consumer: stop-handoff-control.sh (journal line kind:"cite").
cite_bad() {
  printf '%s\n' "$1" | awk '/^[[:space:]]*```/{f=!f; next} !f' \
    | command grep -oE "(^|[[:space:]\`\"'(])/[A-Za-z0-9_.@+-][A-Za-z0-9_./@+-]*:[0-9]+(-[0-9]+)?" \
    | sed -E "s/^[[:space:]\`\"'(]//" | sort -u | while IFS= read -r ref; do
      local p=${ref%:*} n=${ref##*:}
      n=${n##*-}
      # awk, not wc -l: a last line without a trailing newline is still a line.
      if [ ! -f "$p" ] || [ "$n" -gt "$(awk 'END{print NR}' "$p")" ]; then echo "$ref"; fi
    done
}
