#!/usr/bin/env bash
# mutation-debt.sh — files the session edited that have a mutation engine but no fresh receipt.
#   mutation_debt_files <journal.jsonl> <edits.list> → "missing<TAB>path" (no receipt),
#     "stale<TAB>path" (the source or the receipt's test was edited after it) and
#     "notok<TAB>path<TAB>verdict" (the last receipt is SURVIVED or BASELINE_RED)
#   mutation_debt_line <sid> → "mutation-debt: no receipt repo/a.sh; receipt stale repo/c.sh;
#     verdict not OK repo/d.sh (SURVIVED)" or nothing
# Consumers: scripts/tdd-shadow-report.sh (the missing counter), stop-handoff-control.sh (a fact for
# the turn's judge).
# The engine matches language() in bin/mutation-check. Outside git, and when gitignored, the sandbox
# copy does not carry the file — it is not counted.
# Only the last MUTATION_OK receipt for the current source settles the debt; NA with a reason in the
# file and EMPTY (only comments, `fi`, TS types changed — nothing to mutate) do too, while the source
# and the test stay the same.
# Escape hatch: touch $HANDOFF_CTL_HOME/skip-mutation-debt (TTL 30 min) — it silences the judge's fact only.

HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"

mutation_engine() {
  # evals/fixtures are skill eval inputs (code with a planted bug), not a source under tests
  case "$1" in */__tests__/*|*/evals/fixtures/*|*.bats|*.spec.*|*.test.*) return 1 ;; esac
  case "$1" in *.sh|*.bash|*.ts|*.tsx|*.mts|*.cts|*.js|*.jsx|*.mjs|*.cjs) return 0 ;; esac
  head -n 1 "$1" 2>/dev/null | command grep -qE '^#!.*\b(bash|sh)\b'
}

# the receipt's test is in place and byte for byte the same: a test weakened after OK no longer holds the source
tests_fresh() {
  local top="$1" pair t pairs
  IFS=$'\x1e' read -ra pairs <<< "$2"
  # ${a[@]+…}: an empty array under set -u in the system bash 3.2 is an unbound variable, and the debt would vanish silently
  for pair in ${pairs[@]+"${pairs[@]}"}; do
    t="$top/${pair%=*}"
    [ -f "$t" ] && [ "$(shasum -a 256 "$t" | cut -c1-64)" = "${pair##*=}" ] || return 1
  done
}

mutation_debt_files() {
  local jf="$1" list="$2" receipts f d p last sum verdict top tests
  [ -f "$list" ] || return 0
  # line by line: a broken line from a truncated record drops alone instead of zeroing the session's
  # receipts. Without src_sha256 a line is not a receipt: an old NA without a sha would settle the debt forever.
  receipts=$(jq -Rr 'fromjson? | objects | select(.kind == "mutation" and .top and .file and .src_sha256)
    | [.top + "/" + .file, .src_sha256, (.verdict // "-"), .top,
       (.tests // {} | to_entries | map(.key + "=" + .value) | join("\u001e"))] | @tsv' "$jf" 2>/dev/null)
  while IFS= read -r f; do
    [ -f "$f" ] && mutation_engine "$f" || continue
    d=$(cd "$(dirname "$f")" && pwd -P) && git -C "$d" rev-parse --git-dir >/dev/null 2>&1 || continue
    p="$d/$(basename "$f")"
    git -C "$d" check-ignore -q "$p" && continue
    last=$(printf '%s\n' "$receipts" | awk -F'\t' -v p="$p" '$1 == p { s = $2 "\t" $3 "\t" $4 "\t" $5 } END { print s }')
    IFS=$'\t' read -r sum verdict top tests <<< "$last"
    if [ -z "$last" ]; then
      printf 'missing\t%s\n' "$p"
    elif [ "$verdict" != MUTATION_OK ] && [ "$verdict" != MUTATION_NA ] && [ "$verdict" != MUTATION_EMPTY ]; then
      printf 'notok\t%s\t%s\n' "$p" "$verdict"
    elif [ "$sum" != "$(shasum -a 256 "$p" | cut -c1-64)" ] || ! tests_fresh "$top" "$tests"; then
      printf 'stale\t%s\n' "$p"
    fi
  done < <(sort -u "$list")
}

mutation_debt_line() {
  local sid="$1" skip="${MUTATION_DEBT_SKIP:-$HANDOFF_CTL_HOME/skip-mutation-debt}" out kind p v top names miss="" stl="" bad=""
  [ -n "$sid" ] || return 0
  [ -n "$(find "$skip" -mmin -30 2>/dev/null)" ] && return 0
  out=$(mutation_debt_files "${TDD_JOURNAL_DIR:-$HANDOFF_CTL_HOME/state/tdd-journal}/$sid.jsonl" \
    "${SESSION_EDITS_DIR:-$HANDOFF_CTL_HOME/state/session-edits}/$sid.list")
  [ -n "$out" ] || return 0
  while IFS=$'\t' read -r kind p v; do
    # the name is relative to the repo root: a full path would eat the 160 characters of the fact line
    top=$(git -C "$(dirname "$p")" rev-parse --show-toplevel 2>/dev/null)
    top=$(cd "$top" && pwd -P)
    names="$(basename "$top")/${p#"$top"/}"
    case "$kind" in
      missing) miss="${miss:+$miss, }$names" ;;
      stale) stl="${stl:+$stl, }$names" ;;
      *) bad="${bad:+$bad, }$names (${v#MUTATION_})" ;;
    esac
  done <<< "$out"
  out="${miss:+no receipt $miss}"
  [ -n "$stl" ] && out="${out:+$out; }receipt stale $stl"
  [ -n "$bad" ] && out="${out:+$out; }verdict not OK $bad"
  printf 'mutation-debt: %s\n' "$out"
}
