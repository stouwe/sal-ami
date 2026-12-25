#!/bin/bash
# Tests tests/ci-build.sh with a fake build. Usage: tests/ci-build-test.sh
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0
mkdir -p "$TMP/repo/tests" "$TMP/bin"
cp "$REPO/tests/ci-build.sh" "$TMP/repo/tests"
# The fakes read what to do from files, because the real sudo passes on only the variables ci-build.sh names.
cat >"$TMP/repo/tests/check-snapshot.sh" <<'EOT'
#!/bin/bash
echo "check" >>"${0%/*}/log"; exit "$(cat "${0%/*}/check-rc")"
EOT
cat >"$TMP/repo/build.sh" <<'EOT'
#!/bin/bash
echo "building"; echo "build ${SNAPSHOT:-live}" >>"${0%/*}/tests/log"
[[ -z ${SNAPSHOT:-} ]] || { sleep "$(cat "${0%/*}/tests/build-sleep")"; exit "$(cat "${0%/*}/tests/build-rc")"; }
EOT
# shellcheck disable=SC2016  # for the fake's shell
printf '#!/bin/sh\nwhile [ "${1#-}" != "$1" ]; do shift; done\nexec "$@"\n' >"$TMP/bin/sudo"
printf '#!/bin/sh\ncat "%s/loops"\n' "$TMP" >"$TMP/bin/losetup"
chmod +x "$TMP/repo/build.sh" "$TMP/repo/tests"/*.sh "$TMP/bin"/*
export PATH="$TMP/bin:$PATH" OUT_DIR="$TMP/out"
NOW=$(date -u -d '6 hours ago' +%Y%m%dT%H%M%SZ)

# expect <name> <exit status, and the steps done> <text in the output> [<snapshot> <check's status> <build's> <seconds> <loop device>]
expect() {
  local rc=0 got
  echo "${5:-0}" >"$TMP/repo/tests/check-rc"; echo "${6:-0}" >"$TMP/repo/tests/build-rc"; echo "${7:-0}" >"$TMP/repo/tests/build-sleep"
  echo "${8:-}" >"$TMP/loops"; : >"$TMP/repo/tests/log"
  SNAPSHOT=${4:-$NOW} TIME_LIMIT=2 "$TMP/repo/tests/ci-build.sh" debian trixie amd64 >"$TMP/out.log" 2>&1 || rc=$?
  got="$rc $(paste -sd, "$TMP/repo/tests/log")"
  if [[ $got == "$2" ]] && grep -qF -- "$3" "$TMP/out.log"; then echo "PASS $1"; else
    printf 'FAIL %s\n  want: %s, and "%s"\n  got:  %s\n' "$1" "$2" "$3" "$got"; cat "$TMP/out.log"; FAILS=$((FAILS + 1)); fi
}

expect "from the snapshot" "0 check,build $NOW" building
expect "no snapshot service: live" "0 check,build live" "$NOW failed, so it is built from the live mirror" "$NOW" 1
expect "the build fails: live" "0 check,build $NOW,build live" "::warning title=Not reproducible: debian trixie amd64::" "$NOW" 0 1
expect "too slow: live" "0 check,build $NOW,build live" "took more than 2 seconds" "$NOW" 0 0 20
expect "an old run: live, without a try" "0 build live" "more than 24 hours old" "$(date -u -d '25 hours ago' +%Y%m%dT%H%M%SZ)"
expect "something left behind: no build" "1 check,build $NOW" "::error title=Not built" "$NOW" 0 1 0 "/dev/loop9 $TMP/out/work.raw"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
