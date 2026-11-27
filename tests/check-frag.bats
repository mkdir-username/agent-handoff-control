#!/usr/bin/env bats
# tests/check-frag.py — the port checker. Proves the code of a translated fragment matches its source:
# comments and string contents may differ, everything else must not.

setup() {
  CHK="$BATS_TEST_DIRNAME/check-frag.py"
  D="$BATS_TEST_TMPDIR"
  cat > "$D/src.sh" <<'SH'
#!/usr/bin/env bash
set -u
name="original text"
run_it() {
  local n="$1"
  if [ "$n" -gt 0 ]; then
    echo "value is $n" >&2
  fi
}
SH
}

@test "an identical fragment passes" {
  cp "$D/src.sh" "$D/frag.sh"
  run python3 "$CHK" "$D/src.sh" "$D/frag.sh" 1
  [ "$status" -eq 0 ]
  [ "$output" = "OK" ]
}

@test "translated comments and strings pass" {
  sed -e 's/original text/переведённый текст/' \
      -e 's/^set -u$/set -u  # a translated comment/' "$D/src.sh" > "$D/frag.sh"
  run python3 "$CHK" "$D/src.sh" "$D/frag.sh" 1
  [ "$status" -eq 0 ]
}

@test "a changed operator fails and names the line" {
  sed 's/^set -u$/set -eu/' "$D/src.sh" > "$D/frag.sh"
  run python3 "$CHK" "$D/src.sh" "$D/frag.sh" 1
  [ "$status" -eq 1 ]
  [[ "$output" == *"L2: code differs"* ]]
  [[ "$output" == *"DIFF 1"* ]]
}

@test "a string inside a command substitution is still a string, not code" {
  # The regression this test exists for: $(vlink "№$N") — a quote nested in a substitution used to
  # be read as code, and a translated label was reported as a changed operator.
  cat > "$D/src2.sh" <<'SH'
line="prefix $(vlink "№$N") suffix $OBL_ITER"
SH
  cat > "$D/frag2.sh" <<'SH'
line="prefix $(vlink "#$N") suffix $OBL_ITER"
SH
  run python3 "$CHK" "$D/src2.sh" "$D/frag2.sh" 1
  [ "$status" -eq 0 ]
}

@test "a dropped line is reported as a line-count mismatch" {
  sed '2d' "$D/src.sh" > "$D/frag.sh"
  run python3 "$CHK" "$D/src.sh" "$D/frag.sh" 1 9
  [ "$status" -eq 1 ]
  [[ "$output" == *"LINES"* ]]
}
