#!/usr/bin/env bash
# chronicle-lib.sh — shared by the hooks that hand the task chronicle back to the agent.
#
# Only `chronicle entries` computes live state (refute, confirm): hooks do not recount it, or the
# rule "a refute kills the entry" would drift apart across five places. The model sees only
# additionalContext — stderr with exit 0 never reaches it.
# Seams for tests: CHRONICLE_STATE_DIR, CHRONICLE_BIN, CHRONICLE_KIT_DIR.

HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"

# Hooks start with a stripped PATH; jq lives in homebrew.
case ":$PATH:" in
  *:/opt/homebrew/bin:*) ;;
  *) PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" ;;
esac

CHR_STATE_DIR="${CHRONICLE_STATE_DIR:-$HANDOFF_CTL_HOME/state/chronicle}"
CHR_BIN="${CHRONICLE_BIN:-chronicle}"
CHR_KIT_DIR="${CHRONICLE_KIT_DIR:-$HANDOFF_CTL_HOME/kit}"

# chr_bound_slug <sid> → absolute path of the task the session is bound to
chr_bound_slug() {
  local file="$CHR_STATE_DIR/active/${1:-}" bound
  [ -n "${1:-}" ] && [ -f "$file" ] || return 0
  bound=$(head -1 "$file")
  if [ -n "$bound" ] && [ -d "$bound" ]; then
    printf '%s\n' "$bound"
  fi
  return 0
}

# chr_brief <abs-slug-dir> <max-lines> [--only-v] → brief text or nothing
chr_brief() {
  local dir="${1%/}" max="${2:-12}" only_v="${3:-}" rows
  rows=$("$CHR_BIN" entries "$dir" --live 2>/dev/null) || return 0
  [ -n "$rows" ] || return 0

  printf '%s\n' "$rows" | awk -v dir="$dir" -v slug="${dir##*/.dev/}" -v max="$max" -v onlyv="$only_v" '
    { line[NR] = $0; ids[NR] = $1; sts[NR] = $2; kinds[NR] = $3 }
    END {
      split("checklist gotcha dead-end", order, " ")
      n = 0
      for (p = 1; p <= 3; p++)
        for (i = 1; i <= NR; i++)
          if (sts[i] == "[V]" && kinds[i] == order[p]) item[++n] = line[i]

      unconf = 0
      for (i = 1; i <= NR; i++) if (sts[i] == "[?]") unconf++
      showunconf = (onlyv == "" && unconf > 0)

      avail = max - 2 - showunconf
      if (avail < 1) avail = 1
      shown = n; more = 0
      if (n > avail) { shown = avail - 1; more = n - shown }

      print "Task chronicle " slug " (" dir "/journal.md) — live verified entries:"
      if (n == 0) print "- no verified checklist, gotcha or dead-end entries yet"
      for (i = 1; i <= shown; i++) { s = item[i]; sub(/ \[V\] /, " ", s); print "- " s }
      if (more) print "- … and " more " more: chronicle entries " dir " --live"
      if (showunconf) print "Unconfirmed entries: " unconf " — chronicle entries " dir " --unconfirmed"

      recent = ""; c = 0
      for (i = NR; i >= 1 && c < 3; i--) {
        if (onlyv != "" && sts[i] != "[V]") continue
        recent = recent (c ? ", " : "") ids[i] " " kinds[i] (sts[i] == "[?]" ? " ?" : "")
        c++
      }
      if (c) print "Latest entries: " recent
    }'
}

# chr_emit <Event> <text> → JSON for the harness; empty text is silence
chr_emit() {
  [ -n "${2:-}" ] || return 0
  jq -n --arg e "$1" --arg c "$2" '{hookSpecificOutput:{hookEventName:$e, additionalContext:$c}}'
}

# chr_kit_paths → existing KIT parts, one per line (recipes, traps, INDEX.md)
chr_kit_paths() {
  local p
  for p in "$CHR_KIT_DIR/recipes" "$CHR_KIT_DIR/traps" "$CHR_KIT_DIR/INDEX.md"; do
    if [ -e "$p" ]; then printf '%s\n' "$p"; fi
  done
  return 0
}
