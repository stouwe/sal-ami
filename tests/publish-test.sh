#!/bin/bash
# publish/publish.sh's upload retries and snapshot cleanup, with a fake `aws` and `coldsnap`.
# Usage: tests/publish-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0

# A copy of the script with a tiny "image", so it doesn't touch out/.
mkdir -p "$TMP/publish" "$TMP/bin" "$TMP/out/d-r-amd64"
cp "$ROOT/publish/publish.sh" "$TMP/publish/"
echo image >"$TMP/out/d-r-amd64/image.raw"
printf '{"image_sha256": "%s", "source_commit": "0123456789abcdef", "built_at": "2026-01-02T03:04:05Z"}\n' \
  "$(sha256sum "$TMP/out/d-r-amd64/image.raw" | cut -d' ' -f1)" >"$TMP/out/d-r-amd64/manifest.json"

# coldsnap: the first $FAIL_UPLOADS calls fail; snapshot snap-<n> is left behind. With SILENT=1 the
# messages don't name it, so only the listing does.
cat >"$TMP/bin/coldsnap" <<'FAKE'
#!/bin/bash
n=$(($(cat "$STATE/n" 2>/dev/null || echo 0) + 1)); echo $n >"$STATE/n"
echo "snap-$n" >>"$STATE/snapshots"
if ((n <= FAIL_UPLOADS)); then
  if [[ $SILENT == 1 ]]; then echo "dispatch failure" >&2; else echo "Failed to put block 1 for snapshot 'snap-$n'" >&2; fi
  exit 1
fi
echo "snap-$n"
FAKE
# aws: the listing shows nothing for the first $LAG looks after an upload, like a real tag index.
cat >"$TMP/bin/aws" <<'FAKE'
#!/bin/bash
case "$2" in
  describe-images) echo None ;;
  describe-snapshots)
    [[ -s "$STATE/snapshots" ]] || exit 0
    l=$(($(cat "$STATE/looks" 2>/dev/null || echo 0) + 1)); echo $l >"$STATE/looks"
    ((l <= LAG)) || cat "$STATE/snapshots" ;;
  delete-snapshot) sed -i "/^$4\$/d" "$STATE/snapshots"; echo "$4" >>"$STATE/deleted" ;;
  register-image) [[ -z "${FAIL_REGISTER:-}" ]] || exit 1; echo ami-1 ;;
  wait) ;;
  *) echo "unexpected: aws $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$TMP/bin/aws" "$TMP/bin/coldsnap"

# run <test name> <FAIL_UPLOADS> <SILENT> <LAG> <want rc> <want snapshots left> <want deleted> [FAIL_REGISTER]
run() {
  local state="$TMP/state" rc=0 left deleted
  rm -rf "$state"; mkdir "$state"; : >"$state/snapshots"; : >"$state/deleted"
  PATH="$TMP/bin:$PATH" STATE=$state FAIL_UPLOADS=$2 SILENT=$3 LAG=$4 FAIL_REGISTER=${8:-} AWS_REGION=x \
    RETRY_DELAY=0 POLL_DELAY=0 "$TMP/publish/publish.sh" d r amd64 >"$TMP/log" 2>&1 || rc=$?
  left=$(paste -sd, "$state/snapshots"); deleted=$(paste -sd, "$state/deleted")
  if [[ "$rc/$left/$deleted" == "$5/$6/$7" ]]; then echo "PASS $1"
  else echo "FAIL $1: got rc/left/deleted $rc/$left/$deleted, want $5/$6/$7"; cat "$TMP/log"; FAILS=$((FAILS + 1)); fi
}

run "upload works"                                0 0 0 0 snap-1 ""
run "one failure, id from coldsnap"               1 0 99 0 snap-2 snap-1
run "one failure, id only in a lagging listing"   1 1 5 0 snap-2 snap-1
run "every attempt fails"                         3 0 99 1 "" snap-1,snap-2,snap-3
run "failure after the upload removes the snapshot" 0 0 99 1 "" snap-1 1

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
