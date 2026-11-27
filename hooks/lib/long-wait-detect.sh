#!/usr/bin/env bash
# The longest pause in seconds from `sleep N[.N][smhd]` in a command text.
# `timeout N` does not count: it is a ceiling, not a pause — a probe under `timeout 40` ends at once.
# Read by stop-handoff-control.sh.
long_wait_seconds() {
  local n
  # `timeout N` right before `sleep` is the pause ceiling; `-k`/`-s` take a value, which is not a ceiling.
  n=$(printf '%s' "$1" \
      | command grep -oE '(^|[^[:alnum:]_-])(timeout[[:space:]]+((-[ks][[:space:]]+[^[:space:]]+|--[a-z-]+(=[^[:space:]]+)?|-[[:alpha:]]+)[[:space:]]+)*[0-9]+(\.[0-9]+)?[smhd]?[[:space:]]+)?sleep[[:space:]]+[0-9]+(\.[0-9]+)?[smhd]?' \
      | awk 'function sec(v,  u, s) { u = substr(v, length(v)); s = v + 0
               if (u == "m") s *= 60; else if (u == "h") s *= 3600; else if (u == "d") s *= 86400
               return s }
             { s = sec($NF); i = ($1 ~ /timeout$/) ? 2 : 0
               while (i && i < NF - 1) {
                 if ($i ~ /^-[ks]$/) i += 2
                 else if ($i ~ /^-/) i++
                 else { c = sec($i); if (c < s) s = c; break }
               }
               printf "%d\n", s }' \
      | sort -n | tail -1)
  echo "${n:-0}"
}
