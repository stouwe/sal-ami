#!/bin/bash
# What tests/ec2-smoke-sweep.sh makes of a volume it can't delete: one that is gone already is fine, any
# other failure fails the sweep. Fake `aws`. Usage: tests/ec2-smoke-sweep-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0

mkdir -p "$TMP/bin"
# aws: lists no instances and $VOLS; delete-volume answers by the volume's name.
cat >"$TMP/bin/aws" <<'FAKE'
#!/bin/bash
case "$2 $*" in
  describe-instances*) ;;
  describe-volumes*) [[ $VOLS != fail ]] || exit 254; echo "$VOLS" ;;
  delete-volume*vol-gone*)
    echo "aws: [ERROR]: An error occurred (InvalidVolume.NotFound) when calling the DeleteVolume operation: The volume 'vol-gone' does not exist." >&2
    exit 254 ;;
  delete-volume*vol-denied*)
    echo "aws: [ERROR]: An error occurred (UnauthorizedOperation) when calling the DeleteVolume operation" >&2; exit 254 ;;
  delete-volume*) ;;
  *) echo "unexpected call: $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$TMP/bin/aws"

# run <name> <exit status wanted> <volumes listed>
run() {
  local rc=0
  PATH="$TMP/bin:$PATH" VOLS=$3 AWS_REGION=x "$ROOT/tests/ec2-smoke-sweep.sh" >"$TMP/log" 2>&1 || rc=$?
  if [[ $rc == "$2" ]]; then echo "PASS $1"; else echo "FAIL $1: exit $rc, want $2"; cat "$TMP/log"; FAILS=$((FAILS + 1)); fi
}

run "nothing to delete"                      0 ""
run "volumes deleted"                        0 "vol-1 vol-2"
run "a volume EC2 deleted in the meantime"   0 "vol-1 vol-gone vol-2"
run "a volume that may not be deleted"       1 "vol-denied"
run "gone and denied together"               1 "vol-gone vol-denied vol-1"
run "the volumes can't be listed"            1 fail

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
