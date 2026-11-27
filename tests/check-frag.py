#!/usr/bin/env python3
"""Development tool: verify a translated fragment against the hook it was ported from.

The package is a public extraction of a private hook tree. When the private hook moves on, the port
is redone in line ranges so the code stays byte-identical and only comments and human-readable
strings change. This script proves that: it strips comments and the contents of quoted strings from
both sides and compares the rest token for token. Nested command substitutions carry their own
quoting, so the scanner keeps a context stack: a string inside `$( ... )` is still a string.

Usage: tests/check-frag.py <source-hook> <fragment> <start-line> [<end-line>]
Exit code 0 — the code matches, 1 — it does not (the differing lines are printed).
Covered by tests/check-frag.bats.
"""
import re
import sys


class Ctx:
    __slots__ = ('quote', 'comment')

    def __init__(self):
        self.quote = None      # None | '"' | "'"
        self.comment = False   # rest of the line is a comment


def scan(lines):
    """Return one code string per line: strings and comments removed, punctuation kept."""
    out = []
    stack = [Ctx()]
    cur = []
    prev_blank = True
    i = 0
    for line in lines:
        cur = []
        prev_blank = True
        n = len(line)
        while i < n:
            ch = line[i]
            ctx = stack[-1]
            if ctx.quote == "'":
                if ch == "'":
                    ctx.quote = None
                i += 1
                continue
            if ctx.quote == '"':
                if ch == '\\':
                    i += 2
                    continue
                if ch == '"':
                    ctx.quote = None
                    i += 1
                    continue
                if ch == '$' and i + 1 < n and line[i + 1] == '(':
                    stack.append(Ctx())
                    cur.append('$(')
                    i += 2
                    continue
                if ch == '`':
                    i += 1
                    while i < n and line[i] != '`':
                        i += 2 if line[i] == '\\' else 1
                    i += 1
                    continue
                i += 1
                continue
            if ctx.comment:
                if ch == '\\' and i + 1 < n:
                    i += 2
                    continue
                i += 1
                continue
            # unquoted
            if ch == '#' and prev_blank:
                ctx.comment = True
                i += 1
                continue
            if ch == '\\':
                cur.append(ch)
                if i + 1 < n:
                    cur.append(line[i + 1])
                i += 2
                prev_blank = False
                continue
            if ch == '"':
                ctx.quote = '"'
                cur.append('S')
                prev_blank = False
                i += 1
                continue
            if ch == "'":
                ctx.quote = "'"
                cur.append('S')
                prev_blank = False
                i += 1
                continue
            if ch == '`':
                i += 1
                while i < n and line[i] != '`':
                    i += 2 if line[i] == '\\' else 1
                i += 1
                prev_blank = False
                continue
            if ch == '$' and i + 1 < n and line[i + 1] == '(':
                stack.append(Ctx())
                cur.append('$(')
                prev_blank = False
                i += 2
                continue
            if ch == ')' and len(stack) > 1:
                stack.pop()
                cur.append(')')
                prev_blank = False
                i += 1
                continue
            cur.append(ch)
            prev_blank = ch in ' \t;|&('
            i += 1
        out.append(re.sub(r'S+', 'S', ''.join(cur).strip()))
        # a newline ends a comment, not a string
        for ctx in stack:
            ctx.comment = False
        i = 0
    return out, stack[-1].quote


def main():
    src_path, frag_path, start = sys.argv[1], sys.argv[2], int(sys.argv[3])
    end = int(sys.argv[4]) if len(sys.argv) > 4 else None
    src = open(src_path, encoding='utf-8').read().split('\n')
    frag = open(frag_path, encoding='utf-8').read().split('\n')
    if frag and frag[-1] == '':
        frag.pop()
    if src and src[-1] == '':
        src.pop()
    if end is None:
        end = start + len(frag) - 1
    chunk = src[start - 1:end]
    if len(chunk) != len(frag):
        print(f"LINES {len(frag)} != {len(chunk)}")
        return 1
    a, _ = scan(chunk)
    b, quote = scan(frag)
    bad = 0
    for i, (x, y) in enumerate(zip(a, b)):
        if x != y:
            bad += 1
            if bad <= 10:
                print(f"L{start + i}: code differs\n  src: {x!r}\n  frag: {y!r}")
    if quote:
        print(f"UNBALANCED QUOTE at end of fragment: {quote}")
        bad += 1
    print("OK" if bad == 0 else f"DIFF {bad}")
    return 0 if bad == 0 else 1


if __name__ == '__main__':
    sys.exit(main())
