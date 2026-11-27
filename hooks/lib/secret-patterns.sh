#!/usr/bin/env bash
# secret-patterns.sh — sourceable. Shared secret patterns for two consumers:
#   post-secret-sanitizer.sh     — detection in Bash output (ERE, `command grep -E`)
#   post-dev-chronicle-commit.sh — masking before the .dev history is written (perl)
#
# A pattern is written so that one line works in both ERE and perl: no \d, no POSIX classes.
# sk-ant allows a dash and an underscore — OAuth tokens like sk-ant-oat01-… were passed by the old
# [a-zA-Z0-9]{20,} pattern: the run broke at the first dash.

SECRET_TOKEN_PATTERNS=(
  'Anthropic API key|sk-ant-[A-Za-z0-9_-]{20,}'
  'GitHub token|gh[pousr]_[A-Za-z0-9]{36,}'
  'GitHub fine-grained token|github_pat_[A-Za-z0-9_]{22,}'
  'JWT token|eyJ[A-Za-z0-9+/_-]{10,}\.[A-Za-z0-9+/._-]{10,}\.[A-Za-z0-9+/_-]{10,}'
  'Slack token|xox[baprs]-[0-9A-Za-z-]{10,}'
  'AWS access key|AKIA[0-9A-Z]{16}'
)

# The value after a key name: the name stays so the history remains readable, the value goes.
# Only `=` and the JSON form: a colon in prose ("OAuth token: expires") would eat words instead.
# Name prefix (USER_TOKEN): \b before TOKEN does not fire, `_` is a word character. `$VAR` after `=`
# is a variable reference, not a value: the mask would erase the command itself from the history.
read -r -d '' _SECRET_KV_PERL <<'PERL' || true
s#(Bearer\s+)[A-Za-z0-9._~+/-]{16,}=*#${1}***#gi;
s#\b((?:[A-Za-z0-9]+_)*(?:password|passwd|secret|token|api[_-]?key|access[_-]?key|client[_-]?secret)\s*=\s*["']?)(?!\$)[^\s"'&,;]{6,}#${1}***#gi;
s#("(?:password|passwd|secret|token|api[_-]?key|access[_-]?key|client[_-]?secret)"\s*:\s*")[^"]{6,}"#${1}***"#gi;
PERL

# stdin → stdout
mask_secrets() {
  local prog="" entry
  for entry in "${SECRET_TOKEN_PATTERNS[@]}"; do
    prog+="s#${entry#*|}#***#g;"
  done
  perl -pe "${prog}${_SECRET_KV_PERL}"
}
