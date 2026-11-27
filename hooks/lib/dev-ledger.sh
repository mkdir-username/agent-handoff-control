#!/usr/bin/env bash
# dev-ledger.sh — counts the open items of a .dev/<slug>/ task across all its .md files, not just tasks.md.
#
# Incident 2026-10-02 (9a846c90): tasks.md was all [x] while a neighbouring plan-fixes.md had 30 open
# items — the agent wrote "the plan is fully closed" three times, because every counter looked only
# at tasks.md.
#
# Roles: tasks — the top-level tasks.md; side — any other .md with checkboxes; archived — archive-*.md
# (not part of gate conditions, but items moving there show up in the delta). Template noise is not
# counted: plan.md, context.md, journal.md, verification*.md. Checkboxes inside fenced blocks do not
# count. Seam for tests: DEV_LEDGER_STATE_DIR.

HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"
DEV_LEDGER_STATE_DIR="${DEV_LEDGER_STATE_DIR:-$HANDOFF_CTL_HOME/state/dev-ledger}"

# dev_ledger <dir> → "path<TAB>open<TAB>done<TAB>dropped<TAB>role" for files that carry checkboxes
dev_ledger() {
  local dir="${1%/}"
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  python3 - "$dir" <<'PY' 2>/dev/null || return 0
import os, re, sys
root = sys.argv[1]
NOISE = {'plan.md', 'context.md', 'journal.md'}
OPEN = re.compile(r'^\s*(?:[-*+]|\d+\.)?\s*\[ \]')
DONE = re.compile(r'^\s*(?:[-*+]|\d+\.)?\s*\[[xX]\]')
rows = []
for base, dirs, files in os.walk(root):
    dirs[:] = sorted(d for d in dirs if not d.startswith('.'))
    for name in sorted(files):
        if not name.endswith('.md'):
            continue
        rel = os.path.relpath(os.path.join(base, name), root)
        if rel in NOISE or name.startswith('verification'):
            continue
        o = d = dr = 0
        fence = False
        try:
            lines = open(os.path.join(base, name), encoding='utf-8', errors='replace').read().splitlines()
        except OSError:
            continue
        for line in lines:
            if line.lstrip().startswith('```'):
                fence = not fence
                continue
            if fence:
                continue
            if OPEN.match(line):
                o += 1
            elif DONE.match(line):
                if '[Dropped' in line:
                    dr += 1
                else:
                    d += 1
        if o + d + dr == 0:
            continue
        role = 'tasks' if rel == 'tasks.md' else 'archived' if name.startswith('archive-') else 'side'
        rows.append(f'{rel}\t{o}\t{d}\t{dr}\t{role}')
print('\n'.join(rows))
PY
}

# dev_ledger_deferred <dir> → "path<TAB>bare|reason<TAB>line" for open [Deferred] items. A deferred
# item stays deferred only with a reason or a condition (a marker with a non-empty value or 🚧);
# "Minor", "out of scope" are not a reason.
dev_ledger_deferred() {
  local dir="${1%/}"
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  python3 - "$dir" <<'PY' 2>/dev/null || return 0
import os, re, sys
root = sys.argv[1]
NOISE = {'plan.md', 'context.md', 'journal.md'}
OPEN = re.compile(r'^\s*(?:[-*+]|\d+\.)?\s*\[ \]')
REASON = re.compile(r'(?:reason|condition|precondition|blocked by|reopen_if|waiting on|waiting for|trigger)\s*:\s*(?![—\-\s]*$|(?:none|n/a|minor|nothing)\W*$)\S|🚧', re.I)
ITEM = re.compile(r'^\s*(?:[-*+]|\d+\.)\s')
for base, dirs, files in os.walk(root):
    dirs[:] = sorted(d for d in dirs if not d.startswith('.'))
    for name in sorted(files):
        rel = os.path.relpath(os.path.join(base, name), root)
        if not name.endswith('.md') or rel in NOISE or name.startswith(('verification', 'archive-')):
            continue
        fence = False
        try:
            lines = open(os.path.join(base, name), encoding='utf-8', errors='replace').read().splitlines()
        except OSError:
            continue
        for i, line in enumerate(lines):
            if line.lstrip().startswith('```'):
                fence = not fence
                continue
            if fence or not OPEN.match(line) or '[deferred' not in line.lower():
                continue
            # The reason may sit on the item's continuation line: indented, not a new item, up to
            # a blank line.
            block = [line]
            for nxt in lines[i + 1:]:
                if not nxt.strip() or not nxt[:1].isspace() or ITEM.match(nxt):
                    break
                block.append(nxt)
            print(f"{rel}\t{'reason' if any(REASON.search(b) for b in block) else 'bare'}\t{line.strip()}")
PY
}

# dev_ledger_side_open <dir> → "file — N open" for side trackers with open>0
dev_ledger_side_open() {
  dev_ledger "$1" | awk -F'\t' '$5 == "side" && $2 > 0 { print $1 " — " $2 " open" }'
}

_dev_ledger_snapfile() {
  local key
  key=$(printf '%s' "${2%/}" | shasum | cut -c1-12)
  printf '%s/%s-%s.start\n' "$DEV_LEDGER_STATE_DIR" "${1:0:8}" "$key"
}

# dev_ledger_snapshot <sid> <dir> → the baseline on the session's first touch of the task (a repeat
# does not overwrite it)
dev_ledger_snapshot() {
  local file
  [ -n "${1:-}" ] && [ -d "${2:-}" ] || return 0
  file=$(_dev_ledger_snapfile "$1" "$2")
  [ -f "$file" ] && return 0
  mkdir -p "$DEV_LEDGER_STATE_DIR" 2>/dev/null || return 0
  dev_ledger "$2" > "$file" 2>/dev/null || true
  return 0
}

# dev_ledger_delta <sid> <dir> → "this session: closed N, dropped M, moved to archive K"; empty
# without a snapshot or when all are zero
dev_ledger_delta() {
  local file
  [ -n "${1:-}" ] && [ -d "${2:-}" ] || return 0
  file=$(_dev_ledger_snapfile "$1" "$2")
  [ -f "$file" ] || return 0
  { cat "$file"; echo '--NOW--'; dev_ledger "$2"; } | awk -F'\t' '
    $0 == "--NOW--" { now = 1; next }
    {
      sign = now ? 1 : -1
      # Closed counts across all roles: otherwise a rename to archive-* gives "closed" with a minus.
      done += sign * $3; drop += sign * $4
      if ($5 == "archived") arch += sign * $2
    }
    END {
      if (arch < 0) arch = 0
      if (done == 0 && drop == 0 && arch == 0) exit
      printf "this session: closed %d, dropped %d, moved to archive %d\n", done, drop, arch
    }'
}
