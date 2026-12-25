#!/bin/bash
# publish/publish.sh's upload retries, snapshot cleanup, sparse upload and boot mode, with a fake `aws` and `coldsnap`.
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
NAME="sal-ami-d-r-amd64-20260102-030405-$(sha256sum "$TMP/out/d-r-amd64/image.raw" | cut -c1-12)"

# $FAKE/snapshots: one "<id> <Name> <number of listings that don't show it yet>" per line.
# coldsnap: call n makes snapshot id(n) and fails for the first $FAIL_UPLOADS calls, printing what
# $ERROR says: id (names the snapshot), silent (doesn't), refused (EC2 rejected StartSnapshot, so there
# is no snapshot), panic (a source path that looks a bit like an id). $FAKE/uploads: each call's blocks.
cat >"$TMP/bin/coldsnap" <<'FAKE'
#!/bin/bash
n=$(($(cat "$FAKE/n" 2>/dev/null || echo 0) + 1)); echo $n >"$FAKE/n"
id=snap-0000000000000000$n
if [[ " $* " == *" --omit-zero-blocks "* ]]; then echo sparse >>"$FAKE/uploads"; else echo full >>"$FAKE/uploads"; fi
if ((n <= FAIL_UPLOADS)) && [[ $ERROR == refused ]]; then
  echo "Failed to upload snapshot: Failed to start snapshot: service error: throttled" >&2; exit 1
fi
while [[ $1 == -* || $1 == upload ]]; do
  [[ $1 == --tag && $2 == Key=Name,* ]] && name=${2#*Value=}
  [[ $1 == --no-progress || $1 == --omit-zero-blocks || $1 == upload ]] && shift || shift 2
done
lag=$LAG; ((n <= FAIL_UPLOADS)) || lag=0
echo "$id $name $lag" >>"$FAKE/snapshots"
[[ -z "${HANG:-}" ]] || { [[ $ERROR == id ]] && echo "block 1 for snapshot '$id': retry" >&2; : >"$FAKE/hanging"; sleep 30; }
if ((n <= FAIL_UPLOADS)); then
  case $ERROR in
    id) echo "Failed to put block 1 for snapshot '$id': dispatch failure" >&2 ;;
    silent) echo "Failed to read 524288 bytes at offset 0 from 'image.raw'" >&2 ;;
    panic) echo "thread panicked at registry/coldsnap-0.12.0/src/upload.rs:1" >&2 ;;
  esac
  exit 1
fi
echo "$id"
FAKE
# aws. SNAPSHOT_ENCRYPTED: what EC2 says about an uploaded snapshot. STALE=1: the listing keeps showing deleted snapshots. LIST_FAILS=1: it fails once a snapshot
# exists. DELETE_FAILS=1: deleting fails.
cat >"$TMP/bin/aws" <<'FAKE'
#!/bin/bash
case "$2" in
  describe-images) if [[ -f "$FAKE/ami" ]]; then cat "$FAKE/ami"; else echo None; fi ;;
  describe-snapshots)
    [[ "$*" != *"--snapshot-ids"*"Snapshots[0].Encrypted"* ]] || { echo "${SNAPSHOT_ENCRYPTED:-False}"; exit; }
    # Only the query publish.sh is meant to send, applied to the Name tag.
    query=${*: -1}
    name=$(sed -n "s/^Snapshots\[?Tags\[?Key=='Name' && Value=='\([^']*\)'\]\]\.SnapshotId$/\1/p" <<<"$query")
    [[ -n "$name" && "$*" == *"--owner-ids self --output text --query"* ]] || { echo "unexpected: aws $*" >&2; exit 1; }
    [[ -z "${LIST_FAILS:-}" || ! -s "$FAKE/snapshots" ]] || { echo "RequestLimitExceeded" >&2; exit 255; }
    awk -v name="$name" '$2 == name && $3 == 0 { printf "%s\t", $1 }' "$FAKE/snapshots"
    [[ -z "${STALE:-}" ]] || awk '{ printf "%s\t", $1 }' "$FAKE/deleted"
    awk '{ if ($3 > 0) $3--; print }' "$FAKE/snapshots" >"$FAKE/next" && mv "$FAKE/next" "$FAKE/snapshots" ;;
  delete-snapshot)
    [[ -z "${DELETE_FAILS:-}" ]] || { echo "UnauthorizedOperation" >&2; exit 255; }
    grep -q "^$4 " "$FAKE/snapshots" || { echo "InvalidSnapshot.NotFound" >&2; exit 255; }
    sed -i "/^$4 /d" "$FAKE/snapshots"; echo "$4" >>"$FAKE/deleted" ;;
  register-image) echo "$*" >"$FAKE/registered"; [[ -z "${FAIL_REGISTER:-}" ]] || exit 1; echo ami-1 ;;
  wait) ;;
  *) echo "unexpected: aws $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$TMP/bin/aws" "$TMP/bin/coldsnap"

FAKE="$TMP/state"   # not STATE: publish.sh has a variable of that name
reset() {
  rm -rf "$FAKE"; mkdir "$FAKE"; : >"$FAKE/snapshots"; : >"$FAKE/deleted"
  export FAKE FAIL_UPLOADS=0 ERROR=id LAG=0 STALE="" LIST_FAILS="" DELETE_FAILS="" FAIL_REGISTER="" HANG="" SWEEP_ONLY="" SNAPSHOT_ENCRYPTED=""
}
publish() {
  PATH="$TMP/bin:$PATH" GITHUB_REF='' AWS_REGION=x RETRY_DELAY=0 POLL_DELAY=0 "$@" "$TMP/publish/publish.sh" d r "${ARCH:-amd64}"
}
# snapshot ids, shortened to their number
ids() { awk '{print $1}' "$1" | sed 's/snap-0*//' | sort | paste -sd,; }

# check <test name> <want rc> <snapshots left> <snapshots deleted> <warning: yes|no> [rc]
check() {
  local got warned=no
  grep -q '^::warning' "$TMP/log" && warned=yes
  got="$6/$(ids "$FAKE/snapshots")/$(ids "$FAKE/deleted")/$warned"
  if [[ "$got" == "$2/$3/$4/$5" ]]; then echo "PASS $1"
  else echo "FAIL $1: got rc/left/deleted/warning $got, want $2/$3/$4/$5"; cat "$TMP/log"; FAILS=$((FAILS + 1)); fi
}
# run <test name> <want rc> <left> <deleted> <warning>, after reset and the case's settings
run() { local rc=0; publish env >"$TMP/log" 2>&1 || rc=$?; check "$@" "$rc"; }

reset; run "upload works"                                  0 1 "" no
reset; FAIL_UPLOADS=1 LAG=99;  run "failure that names its snapshot"                    0 2 1 no
reset; FAIL_UPLOADS=1 LAG=99 ERROR=id STALE=1; run "stale listing of the deleted one"   0 2 1 no
reset; FAIL_UPLOADS=1 LAG=5 ERROR=silent; run "unnamed, listed late: found before exit" 0 2 1 no
reset; FAIL_UPLOADS=1 LAG=99 ERROR=silent; run "unnamed, never listed: warns"           0 1,2 "" yes
reset; FAIL_UPLOADS=2 LAG=4 ERROR=silent STALE=1; run "unnamed, twice, stale listing"   0 3 1,2 no
reset; FAIL_UPLOADS=1 LAG=4 ERROR=panic; run "a source path is not a snapshot id"       0 2 1 no
reset; FAIL_UPLOADS=3 LAG=99; run "every attempt fails"                                 1 "" 1,2,3 no
reset; FAIL_UPLOADS=3 ERROR=refused; run "StartSnapshot refused: nothing to look for"   1 "" "" no
reset; FAIL_UPLOADS=3 LAG=99 ERROR=silent; run "every attempt fails, never listed"      1 1,2,3 "" yes
reset; FAIL_UPLOADS=1 LAG=99 LIST_FAILS=1; run "listing fails: retries go on, warns"    0 2 1 yes
reset; FAIL_UPLOADS=1 DELETE_FAILS=1; run "delete fails: publish succeeds, warns"       0 1,2 "" yes
reset; FAIL_REGISTER=1; run "failure after the upload removes the snapshot"             1 "" 1 no
reset
echo "snap-00000000000000008 $NAME 0" >"$FAKE/snapshots"
echo "snap-00000000000000009 other-image 0" >>"$FAKE/snapshots"
run "leftover swept, other images' kept" 0 1,9 8 no

# Already published: the AMI's snapshot (7) stays, a leftover (8) goes.
published() {
  reset
  printf 'ami-7\tavailable\tsnap-00000000000000007\tlocal\n' >"$FAKE/ami"
  printf 'snap-0000000000000000%s %s 0\n' 7 "$NAME" 8 "$NAME" >"$FAKE/snapshots"
}
published; run "already published: leftover swept"     0 7 8 no
published; SWEEP_ONLY=1; run "sweep only keeps the AMI's snapshot" 0 7 8 no
reset; echo "snap-00000000000000001 $NAME 3" >"$FAKE/snapshots"; SWEEP_ONLY=1
run "sweep only waits for the listing" 0 "" 1 no
reset; echo "snap-00000000000000002 $NAME 3" >"$FAKE/snapshots"; echo "snap-00000000000000001" >"$FAKE/deleted"
SWEEP_ONLY=1 STALE=1; run "sweep only is not satisfied by a deleted one" 0 "" 1,2 no
reset; SWEEP_ONLY=1; run "sweep only with nothing to find" 0 "" "" no

# Sparse upload: only with check-image.sh's proof for this very image, the same on every attempt.
manifest="$TMP/out/d-r-amd64/manifest.json"
cp "$manifest" "$TMP/manifest.plain"
prove() { jq --arg s "$1" '.sparse_proof = $s' "$TMP/manifest.plain" >"$manifest"; }
# blocks <test name> <what each coldsnap call uploaded, comma-separated>
blocks() {
  local got; got=$(paste -sd, "$FAKE/uploads")
  if [[ "$got" == "$2" ]]; then echo "PASS $1"
  else echo "FAIL $1: uploads were $got, want $2"; cat "$TMP/log"; FAILS=$((FAILS + 1)); fi
}
sha=$(jq -r .image_sha256 "$manifest")
reset; run "no proof: upload works" 0 1 "" no
blocks "no proof: every block" full
prove "$sha"
reset; FAIL_UPLOADS=1 LAG=99; run "sparse: failed attempt is removed and retried" 0 2 1 no
blocks "sparse: the retry omits the same blocks" sparse,sparse
reset; FAIL_UPLOADS=3 LAG=99; run "sparse: every attempt fails" 1 "" 1,2,3 no
blocks "sparse: no attempt falls back to another selection" sparse,sparse,sparse
reset; SNAPSHOT_ENCRYPTED=True; run "sparse: encrypted snapshot is replaced" 0 2 1 no
blocks "sparse: encrypted snapshot is replaced by a full one" sparse,full
reset; FULL_UPLOAD=1; export FULL_UPLOAD; run "FULL_UPLOAD with a proof" 0 1 "" no
blocks "FULL_UPLOAD: every block" full
unset FULL_UPLOAD
prove "another image"; reset; run "proof of another image" 0 1 "" no
blocks "proof of another image: every block" full
cp "$TMP/manifest.plain" "$manifest"

# The boot mode comes from the image's first sectors: GRUB's boot code in the MBR and a BIOS boot partition.
# boot_mode <name> <arch> <text in the MBR> <type of partition 3> <boot mode>
boot_mode() {
  local dir=$TMP/out/d-r-$2 got
  mkdir -p "$dir"
  head -c 65536 /dev/zero >"$dir/image.raw"
  printf %s "$3" | dd of="$dir/image.raw" bs=1 seek=384 conv=notrunc status=none
  printf %s "$4" | dd of="$dir/image.raw" bs=1 seek=$((2 * 512 + 2 * 128)) conv=notrunc status=none   # the third entry
  jq --arg s "$(sha256sum "$dir/image.raw" | cut -d' ' -f1)" '.image_sha256 = $s' "$TMP/manifest.plain" >"$dir/manifest.json"
  reset
  ARCH=$2 publish env >"$TMP/log" 2>&1 || true
  got=$(sed -n 's/.* --boot-mode \([^ ]*\) .*/\1/p' "$FAKE/registered" 2>/dev/null)
  if [[ "$got" == "$5" ]]; then echo "PASS $1"
  else echo "FAIL $1: registered with '$got', want '$5'"; cat "$TMP/log"; FAILS=$((FAILS + 1)); fi
}
bios='Hah!IdontNeedEFI'   # the type GUID of a BIOS boot partition, as it is on the disk
boot_mode "amd64 with GRUB for BIOS boot" amd64 "GRUB " "$bios" uefi-preferred
boot_mode "amd64 without, as in older releases" amd64 "" "" uefi
boot_mode "amd64 with only the partition" amd64 "" "$bios" uefi
boot_mode "amd64 with only the boot code" amd64 "GRUB " "" uefi
boot_mode "arm64" arm64 "" "" uefi

# Cancelled mid-upload: the runner signals the whole process group.
for error in id silent; do
  reset; HANG=1 ERROR=$error
  PATH="$TMP/bin:$PATH" GITHUB_REF='' AWS_REGION=x RETRY_DELAY=0 POLL_DELAY=0 \
    setsid "$TMP/publish/publish.sh" d r amd64 >"$TMP/log" 2>&1 &
  pid=$!   # setsid execs the script here, so this is also its process group
  for _ in $(seq 100); do [[ -f "$FAKE/hanging" ]] && break; sleep 0.1; done
  kill -TERM -- "-$pid"
  rc=0; wait "$pid" || rc=$?
  check "cancelled mid-upload ($error)" 143 "" 1 no "$rc"
done

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
