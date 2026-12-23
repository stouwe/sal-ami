#!/bin/bash
# Fixture tests for publish/upstream-leg.sh, with a fake `gh`. Usage: tests/upstream-leg-test.sh
set -euo pipefail

LEG="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/publish/upstream-leg.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0

# The fake `gh api ... --jq '.jobs[]'`: prints the fixture, or fails without one.
printf '#!/bin/sh\ncat "%s/jobs" 2>/dev/null\n' "$TMP" >"$TMP/gh"
chmod +x "$TMP/gh"

# job <name> <status> <conclusion> <step conclusion>, appended to the fixture
job() {
  jq -cn --arg n "$1" --arg s "$2" --arg c "$3" --arg step "$4" \
    '{name: $n, status: $s, conclusion: $c, steps: [{name: "work", conclusion: $step}]}' >>"$TMP/jobs"
}

# expect <test name> <true|false|error>
expect() {
  local got rc=0
  : >"$TMP/output"
  PATH="$TMP:$PATH" GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1 RETRY_DELAY=0 \
    GITHUB_OUTPUT="$TMP/output" GITHUB_STEP_SUMMARY="$TMP/summary" "$LEG" "leg a" work >"$TMP/log" 2>&1 || rc=$?
  if [[ $rc == 0 ]]; then got=$(sed -n 's/^ok=//p' "$TMP/output"); else got=error; fi
  if [[ "$got" == "$2" ]]; then echo "PASS $1"; else echo "FAIL $1: got $got, want $2"; cat "$TMP/log"; FAILS=$((FAILS + 1)); fi
  rm -f "$TMP/jobs"
}

job "leg a" completed success success;                                          expect "leg succeeded" true
job "leg a" completed success success; job "leg b" completed failure failure;   expect "another image's failure doesn't matter" true
job "leg a" completed failure failure;                                          expect "leg failed" false
job "leg a" completed cancelled cancelled;                                      expect "leg timed out or was cancelled" false
job "leg a" completed failure success;                                          expect "work step passed but the job failed" false
job "leg a" completed success skipped; job "upstream" completed failure failure; expect "leg skipped its work after a failure" false
job "leg a" completed success skipped;                                          expect "work skipped although nothing failed" error
job "leg a" completed success other; job "leg b" completed failure failure;     expect "unexpected step conclusion" error
job "leg b" completed success success;                                          expect "no such job" error
job "leg a" completed success success; job "leg a" completed success success;   expect "ambiguous job name" error
job "leg a" in_progress "" success;                                             expect "job not completed" error
job "leg a" completed success success; sed -i 's/"work"/"renamed"/' "$TMP/jobs"; expect "step renamed" error
expect "API failure" error

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
