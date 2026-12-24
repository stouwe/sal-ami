#!/bin/bash
# Tests tests/check-images.sh: the fields of images.json, and what happens before and after an image's end of life.
# Usage: tests/check-images-test.sh
set -euo pipefail

CHECK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/check-images.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0
unset GITHUB_ACTIONS

# check <name> <want> <got>
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS $1"; else
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; FAILS=$((FAILS + 1)); fi
}
# run <today> <file>: "rc=<status> build=<images> images=<images>"; the warnings are then in $TMP/err
run() {
  local rc=0
  TODAY=$1 "$CHECK" "$2" >"$TMP/out" 2>"$TMP/err" || rc=$?
  echo "rc=$rc $(sed -nE 's/^(build|images)=/\1 /p' "$TMP/out" | while read -r name json; do
    echo "$name=$(jq -r 'map(.release) | join(",")' <<<"$json")"; done | xargs)"
}

# "old" ends on 2028-06-30, "new" two years later.
jq -n '[["old", "2028-06-30"], ["new", "2030-06-30"]] | map({distro: "d", release: .[0], arch: "amd64", eol: .[1]})' >"$TMP/images.json"
both="rc=0 build=old,new images=old,new"

check "61 days before: built" "$both" "$(run 2028-04-30 "$TMP/images.json")"
check "61 days before: no warning" "" "$(cat "$TMP/err")"
check "60 days before: built" "$both" "$(run 2028-05-01 "$TMP/images.json")"
check "60 days before: one warning, with the image and the date" "1 1" \
  "$(wc -l <"$TMP/err") $(grep -c '^End of life: d old amd64: .* ends on 2028-06-30, in 60 days\.' "$TMP/err")"
check "last day: built" "$both" "$(run 2028-06-30 "$TMP/images.json")"
check "last day: warning" 1 "$(grep -c 'd old amd64.* in 0 days' "$TMP/err")"
check "day after: only the other image is built" "rc=0 build=new images=new" "$(run 2028-07-01 "$TMP/images.json")"
check "day after: warning" "1 1" "$(wc -l <"$TMP/err") $(grep -c 'd old amd64: .* ended on 2028-06-30, so it is no longer built' "$TMP/err")"
check "on GitHub: shown on the run's page" 1 \
  "$(GITHUB_ACTIONS=true run 2028-07-01 "$TMP/images.json" >/dev/null; grep -c '^::warning title=End of life: d old amd64::.*2028-06-30' "$TMP/err")"
check "no image left: fails" "rc=1 " "$(run 2030-07-01 "$TMP/images.json")"
check "matrices without the date" '["arch","distro","qemu","release","runner"] ["arch","distro","release"]' \
  "$(TODAY=2028-01-01 "$CHECK" "$TMP/images.json" | sed 's/^[a-z]*=//' | jq -c '.[0] | keys' | xargs -d '\n')"

# invalid <name> <jq edit>
invalid() {
  jq "$2" "$TMP/images.json" >"$TMP/bad.json"
  check "refused: $1" "rc=1  1" "$(run 2028-01-01 "$TMP/bad.json") $(grep -c '^images.json: ' "$TMP/err")"
}
invalid "no date" 'del(.[0].eol)'
invalid "date that doesn't exist" '.[0].eol = "2027-02-30"'
invalid "date in another format" '.[0].eol = "2028-6-30"'
invalid "trailing newline" '.[0].eol += "\n"'
invalid "date that is no string" '.[0].eol = 20280630'
invalid "unknown field" '.[0].x = "y"'
invalid "shell characters in a name" '.[0].release = "a;b"'
invalid "unknown architecture" '.[0].arch = "riscv64"'
invalid "duplicate image" '.[1] = .[0]'
invalid "no images" '[]'
invalid "two dates for one release" '. + [.[0] | .distro = "d-nano" | .eol = "2027-06-30"]'
check "refused: two dates for one release, both named" \
  "images.json: different eol dates for release old: d old amd64 2028-06-30, d-nano old amd64 2027-06-30" "$(cat "$TMP/err")"
check "refused: TODAY that is no date" "rc=1 " "$(run tomorrow "$TMP/images.json")"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
