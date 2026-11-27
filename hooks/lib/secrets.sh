#!/usr/bin/env bash
# secrets.sh — keys for hooks that are not started from a login shell.
# DSH strips names carrying KEY/TOKEN/SECRET from child processes (dsh-subprocess:
# SENSITIVE_ENV_PATTERN), so a hook that needs a key reads it itself instead of trusting the
# launcher's environment. Same source as the shell's _load_secret: the environment file.

HANDOFF_CTL_HOME="${HANDOFF_CTL_HOME:-$HOME/.claude/handoff-control}"

# need_secret NAME — exports NAME when it is not set yet and the file has it.
# The line is evaluated in a subshell with `set +u`: a broken record or a reference to an unset
# variable kills the subshell, not the hook — a hook can be a gate, and its silent death would
# switch the check off entirely. Both `NAME=` and `export NAME=` records are accepted.
need_secret() {
  local name="$1" file line value
  [ -n "${!name:-}" ] && return 0
  # The shell's own key file first (the live convention), then the package env file. Both are tried
  # by name, not "first readable": a home file without this key must not hide the package one.
  for file in "${ENV_SECRETS_FILE:-$HOME/.env_secrets}" "$HOME/.env_secrets" "$HANDOFF_CTL_HOME/env"; do
    [ -r "$file" ] || continue
    line=$(command grep -m1 -E "^[[:space:]]*(export[[:space:]]+)?${name}=" "$file" 2>/dev/null) || continue
    value=$( set +u; eval "$line" >/dev/null 2>&1; eval "printf '%s' \"\${$name:-}\"" 2>/dev/null ) || continue
    [ -n "$value" ] || continue
    export "$name=$value"
    return 0
  done
  return 1
}
