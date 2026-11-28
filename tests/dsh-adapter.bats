#!/usr/bin/env bats
# DSH Stop adapter: DSH sends no last_assistant_message and an empty transcript_path, so the
# adapter rebuilds both from the session journal and calls the core hook with a Claude-shaped
# payload. All tests are offline: the core hook is a stub.

setup() {
  REPO="$BATS_TEST_DIRNAME/.."
  ADAPTER="$REPO/hooks/adapters/stop-handoff-control-dsh.sh"
  export HOME="$BATS_TEST_TMPDIR/home"
  export HANDOFF_CTL_HOME="$BATS_TEST_TMPDIR/ctl"
  export HANDOFF_DSH_SESSIONS="$BATS_TEST_TMPDIR/sessions"
  export HANDOFF_DSH_SETTLE=0
  export HANDOFF_DSH_RETRY_DELAY=0
  SID="session-abc"
  mkdir -p "$HANDOFF_CTL_HOME/state" "$HANDOFF_DSH_SESSIONS/--x--/$SID"
  JOURNAL="$HANDOFF_DSH_SESSIONS/--x--/$SID/session.v4.jsonl.zstd"
}

# journal <final> [extra jsonl lines...]
journal() {
  local f="$1"; shift || true
  {
    jq -nc '{type:"agent/inbox/spliced",data:{inserted:[{source:{kind:"user"},content:[{type:"text",text:"add retries"}]}]}}'
    local line
    for line in "$@"; do printf '%s\n' "$line"; done
    jq -nc --arg f "$f" '{type:"assistant/message",data:{message:{content:[{type:"text",text:$f}]}}}'
  } > "$BATS_TEST_TMPDIR/journal.jsonl"
  zstd -q -c "$BATS_TEST_TMPDIR/journal.jsonl" > "$JOURNAL"
}

# stub <answer-json>: records the payload and the key it received, answers with the JSON.
stub() {
  {
    echo '#!/bin/sh'
    echo "cat > \"$BATS_TEST_TMPDIR/payload.json\""
    echo "printf '%s\\n' \"\$DEEPSEEK_API_KEY\" > \"$BATS_TEST_TMPDIR/key.txt\""
    printf 'cat <<%s\n%s\n%s\n' "'JSONEOF'" "$1" "JSONEOF"
  } > "$BATS_TEST_TMPDIR/hook"
  chmod +x "$BATS_TEST_TMPDIR/hook"
  export HANDOFF_CTL_HOOK="$BATS_TEST_TMPDIR/hook"
}

fire() { printf '%s' '{"session_id":"session-abc"}' | bash "$ADAPTER"; }

@test "reconstructs the final and the prompt from the DSH journal" {
  journal 'Retries added.'
  stub '{"decision":"block","reason":"no"}'
  run fire
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.decision == "block"'
  jq -e '.last_assistant_message == "Retries added."' "$BATS_TEST_TMPDIR/payload.json"
  # DSH sends an empty transcript; the adapter rebuilds it into a temp file, points the hook at it
  # and removes the file on exit.
  jq -e '.transcript_path != "" and .stop_hook_active == false' "$BATS_TEST_TMPDIR/payload.json"
  [ "$(cat "$HANDOFF_CTL_HOME/prompts/session-abc.last-prompt")" = "add retries" ]
}

@test "a subagent journal is not judged as the parent's turn" {
  # The subagent marker sits on the first record; rebuild the head explicitly.
  {
    jq -nc '{parentSession:"s1",origin:"subagent",type:"agent/inbox/spliced",data:{inserted:[{source:{kind:"user"},content:[{type:"text",text:"add retries"}]}]}}'
    jq -nc '{type:"assistant/message",data:{message:{content:[{type:"text",text:"Done."}]}}}'
  } > "$BATS_TEST_TMPDIR/journal.jsonl"
  zstd -q -c "$BATS_TEST_TMPDIR/journal.jsonl" > "$JOURNAL"
  stub '{"decision":"block","reason":"no"}'
  run fire
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -f "$BATS_TEST_TMPDIR/payload.json" ]
}

@test "strips OSC 8 and ANSI from the judge reason" {
  journal 'Done.'
  local raw
  raw=$(jq -nc --arg r $'\033]8;;file://x\033\\VERDICT\033]8;;\033\\ \033[31mred\033[0m' '{decision:"block",reason:$r}')
  stub "$raw"
  run fire
  [ "$status" -eq 0 ]
  local reason
  reason=$(echo "$output" | jq -r .reason)
  [[ "$reason" == *VERDICT* ]]
  [[ "$reason" != *$'\033'* ]]
}

@test "a turn at the return ceiling is not judged again" {
  local splice='{"type":"agent/inbox/spliced","data":{"inserted":[{"source":{"kind":"hooks-claude-code"},"content":[{"type":"text","text":"x"}]}]}}'
  journal 'Done.' "$splice" "$splice" "$splice" "$splice" "$splice" "$splice"
  stub '{"decision":"block","reason":"no"}'
  run fire
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -f "$BATS_TEST_TMPDIR/payload.json" ]
}

@test "a corrupt journal fails open" {
  printf 'garbage' > "$JOURNAL"
  stub '{"decision":"block","reason":"no"}'
  run fire
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -f "$BATS_TEST_TMPDIR/payload.json" ]
}

@test "loads the judge key from the env file" {
  journal 'Done.'
  printf 'DEEPSEEK_API_KEY=secret\n' > "$HANDOFF_CTL_HOME/env"
  chmod 600 "$HANDOFF_CTL_HOME/env"
  stub '{"decision":"block","reason":"no"}'
  run fire
  [ "$(cat "$BATS_TEST_TMPDIR/key.txt")" = secret ]
}

@test "the env file picks the core hook over the package default" {
  # The local runtime keeps its own tuned hook. The env file is the only place that can say so, and
  # the hook path was resolved before it was read: the packaged hook won silently (2026-11-28).
  journal 'Done.'
  local ambient="$BATS_TEST_TMPDIR/hook-ambient" chosen="$BATS_TEST_TMPDIR/hook-from-env"
  printf '#!/bin/sh\ncat > "%s/ambient-payload.json"\nprintf "{}\\n"\n' "$BATS_TEST_TMPDIR" > "$ambient"
  printf '#!/bin/sh\ncat > "%s/envhook-payload.json"\nprintf "{}\\n"\n' "$BATS_TEST_TMPDIR" > "$chosen"
  chmod +x "$ambient" "$chosen"
  export HANDOFF_CTL_HOOK="$ambient"
  printf 'HANDOFF_CTL_HOOK=%s\n' "$chosen" > "$HANDOFF_CTL_HOME/env"
  chmod 600 "$HANDOFF_CTL_HOME/env"
  run fire
  [ "$status" -eq 0 ]
  [ -f "$BATS_TEST_TMPDIR/envhook-payload.json" ]
  [ ! -f "$BATS_TEST_TMPDIR/ambient-payload.json" ]
}

@test "--print-hook names the hook the env file picked, without a payload" {
  printf 'HANDOFF_CTL_HOOK=%s\n' "$BATS_TEST_TMPDIR/hook" > "$HANDOFF_CTL_HOME/env"
  chmod 600 "$HANDOFF_CTL_HOME/env"
  run bash "$ADAPTER" --print-hook
  [ "$status" -eq 0 ]
  [ "$output" = "$BATS_TEST_TMPDIR/hook" ]
}

@test "a judged turn leaves a line, so a success is not confused with silence" {
  journal 'Done.'
  stub '{"decision":"block","reason":"no"}'
  run fire
  grep -q ' judged ' "$HANDOFF_CTL_HOME/stop-dispatch.log"
}

@test "no journal — silent fail-open" {
  rm -f "$JOURNAL"
  stub '{"decision":"block","reason":"no"}'
  run fire
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -f "$BATS_TEST_TMPDIR/payload.json" ]
}

@test "the mounted symlink finds the core hook next to the real adapter, not next to the link" {
  # The profile mounts the adapter through ~/.claude/hooks/stop-handoff-control-dsh.sh: dirname of
  # that path is the Claude hooks dir, not the controller home, so $HOOK_DIR/stop-handoff-control.sh
  # must be resolved through the link — otherwise the whole call dies before the judge, silently.
  journal 'Done.'
  local home="$BATS_TEST_TMPDIR/ctlhome" link="$BATS_TEST_TMPDIR/link"
  mkdir -p "$home/hooks/adapters" "$link"
  cp "$ADAPTER" "$home/hooks/adapters/stop-handoff-control-dsh.sh"
  cp -r "$REPO/hooks/lib" "$home/hooks/lib"
  printf '#!/bin/sh\ncat > "%s/linked-payload.json"\nprintf "{}\\n"\n' "$BATS_TEST_TMPDIR" \
    > "$home/hooks/stop-handoff-control.sh"
  chmod +x "$home/hooks/stop-handoff-control.sh"
  ln -s "$home/hooks/adapters/stop-handoff-control-dsh.sh" "$link/stop-handoff-control-dsh.sh"
  run bash "$link/stop-handoff-control-dsh.sh" <<< '{"session_id":"session-abc"}'
  [ "$status" -eq 0 ]
  [ -f "$BATS_TEST_TMPDIR/linked-payload.json" ]
}

@test "a missing journal leaves a dispatch line instead of silence" {
  # Fail-open is right, but an invisible fail-open hides a dead controller: five hours of unaudited
  # turns on 2026-11-28 came from exactly this silence.
  rm -f "$JOURNAL"
  stub '{"decision":"block","reason":"no"}'
  run fire
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  grep -q 'rc=no-journal' "$HANDOFF_CTL_HOME/stop-dispatch.log"
}

@test "a session- prefixed id finds a journal directory without the prefix" {
  # The id form depends on when the session was created; the directory on disk keeps the other form,
  # so both spellings are probed.
  mv "$HANDOFF_DSH_SESSIONS/--x--/$SID" "$HANDOFF_DSH_SESSIONS/--x--/abc"
  JOURNAL="$HANDOFF_DSH_SESSIONS/--x--/abc/session.v4.jsonl.zstd"
  journal 'Retries added.'
  stub '{"decision":"block","reason":"no"}'
  run fire
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.decision == "block"'
}

@test "a failing judge leaves a dispatch line" {
  journal 'Done.'
  printf '#!/bin/sh\nexit 3\n' > "$BATS_TEST_TMPDIR/hook-fail"
  chmod +x "$BATS_TEST_TMPDIR/hook-fail"
  export HANDOFF_CTL_HOOK="$BATS_TEST_TMPDIR/hook-fail"
  run fire
  [ "$status" -eq 0 ]
  grep -q 'rc=judge-failed' "$HANDOFF_CTL_HOME/stop-dispatch.log"
}

@test "an empty final leaves a dispatch line" {
  journal ''
  stub '{"decision":"block","reason":"no"}'
  run fire
  [ "$status" -eq 0 ]
  grep -q 'rc=no-final' "$HANDOFF_CTL_HOME/stop-dispatch.log"
}
