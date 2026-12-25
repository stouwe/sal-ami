#!/bin/bash
# publish/verify-ami.sh's exit codes, with a fake `aws` and `coldsnap`: only a real mismatch may be a 1.
# Usage: tests/verify-ami-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0
mkdir -p "$TMP/bin" "$TMP/work" "$TMP/wo\\rk"
SHA=$(echo image | sha256sum | cut -d' ' -f1)
OTHER=$(echo other | sha256sum | cut -d' ' -f1)

# aws: prints $IMAGES, or fails with $AWS_ERROR.
cat >"$TMP/bin/aws" <<'FAKE'
#!/bin/bash
[[ "$*" == "ec2 describe-images --owners self --image-ids ami-0123456789abcdef0 --output json" ]] ||
  { echo "unexpected: aws $*" >&2; exit 1; }
[[ -z "$AWS_ERROR" ]] || { echo "An error occurred ($AWS_ERROR) when calling the DescribeImages operation" >&2; exit 254; }
echo "$IMAGES"
FAKE
# coldsnap: writes $CONTENT, or fails with $EBS_ERROR after a part of it; "hang" takes too long.
cat >"$TMP/bin/coldsnap" <<'FAKE'
#!/bin/bash
[[ "$1 $2 $3 $#" == "download --no-progress snap-0123456789abcdef0 4" ]] || { echo "unexpected: coldsnap $*" >&2; exit 1; }
touch "$TMP/downloaded"
[[ "$EBS_ERROR" != hang ]] || exec sleep 30
[[ -z "$EBS_ERROR" ]] || { echo part >"$4"; echo "Failed to download snapshot: $EBS_ERROR" >&2; exit 1; }
echo "$CONTENT" >"$4"
FAKE
# rm: removes, and then fails with $RM_ERROR set.
cat >"$TMP/bin/rm" <<'FAKE'
#!/bin/bash
/bin/rm "$@"; [[ -z "$RM_ERROR" ]]
FAKE
chmod +x "$TMP/bin/aws" "$TMP/bin/coldsnap" "$TMP/bin/rm"
export TMP

# images <tags> <block devices>: what describe-images answers
images() { printf '{"Images": [{"Tags": [%s], "BlockDeviceMappings": [%s]}]}' "$1" "$2"; }
tag() { printf '{"Key": "sal-ami:distro", "Value": "d"}, {"Key": "sal-ami:image-sha256", "Value": "%s"}' "$1"; }
disk() { printf '{"DeviceName": "/dev/xvda", "Ebs": {"SnapshotId": "snap-0123456789abcdef0", "Encrypted": %s}}' "$1"; }
GOOD=$(images "$(tag "$SHA")" "$(disk false)")

# check <name> <exit status wanted> <text wanted in the output> [VAR=value...] [-- <arguments>]
check() {
  local name=$1 want=$2 text=$3 rc=0 vars=() args=(ami-0123456789abcdef0)
  shift 3
  while (($#)) && [[ $1 != -- ]]; do vars+=("$1"); shift; done
  if (($#)); then shift; args=("$@"); fi
  rm -f "$TMP/downloaded"
  env PATH="$TMP/bin:$PATH" TMPDIR="$TMP/work" AWS_REGION=x IMAGES="$GOOD" CONTENT=image AWS_ERROR='' EBS_ERROR='' RM_ERROR='' "${vars[@]}" \
    "$ROOT/publish/verify-ami.sh" "${args[@]}" >"$TMP/log" 2>&1 || rc=$?
  if [[ $rc == "$want" ]] && grep -qF -- "$text" "$TMP/log" && [[ -z $(ls -A "$TMP/work") ]]; then echo "PASS $name"; else
    echo "FAIL $name: exit $rc, want $want with '$text', and no files left in TMPDIR"; cat "$TMP/log"; FAILS=$((FAILS + 1)); fi
}

A=ami-0123456789abcdef0
check "the same bytes"                       0 "Verified in"
check "the manifest has the same sha256"     0 "Verified in" -- $A "$SHA"
check "other bytes"                          1 "has sha256 $OTHER" CONTENT=other
check "the manifest has another sha256"      1 "but the manifest has '$OTHER'" -- $A "$OTHER"
check "no sha256 tag"                        1 "no valid tag" IMAGES="$(images '' "$(disk false)")"
check "a malformed sha256 tag"               1 "no valid tag" IMAGES="$(images "$(tag "${SHA:0:12}")" "$(disk false)")"
check "two block devices"                    1 "has 2 block devices" IMAGES="$(images "$(tag "$SHA")" "$(disk false), $(disk false)")"
check "a temporary directory with a backslash" 0 "Verified in" TMPDIR="$TMP/wo\\rk"   # sha256sum then escapes the name
check "the cleanup fails after a match"      0 "Verified in" RM_ERROR=1
check "a block device without a snapshot"    1 "not an EBS snapshot" \
  IMAGES="$(images "$(tag "$SHA")" '{"DeviceName": "/dev/sdb", "VirtualName": "ephemeral0"}')"

check "encrypted snapshot"                   2 "is encrypted" IMAGES="$(images "$(tag "$SHA")" "$(disk true)")"
[[ ! -e "$TMP/downloaded" ]] || { echo "FAIL the encrypted snapshot was read"; FAILS=$((FAILS + 1)); }
check "Encrypted is null"                    2 "is encrypted" IMAGES="$(images "$(tag "$SHA")" "$(disk null)")"
check "Encrypted is missing"                 2 "is encrypted" \
  IMAGES="$(images "$(tag "$SHA")" '{"DeviceName": "/dev/xvda", "Ebs": {"SnapshotId": "snap-0123456789abcdef0"}}')"
check "the manifest has no sha256"           2 "of the manifest is not one: ''" -- $A ""
check "the manifest's sha256 is null"        2 "of the manifest is not one: 'null'" -- $A null
check "the manifest's sha256 is cut off"     2 "of the manifest is not one" -- $A "${SHA:0:63}"
check "EC2: no permission"                   2 "UnauthorizedOperation" AWS_ERROR=UnauthorizedOperation
check "EC2: no such AMI"                     2 "does not list" IMAGES='{"Images": []}'
check "EC2: two images"                      2 "does not list" IMAGES="$(jq -c '.Images += .Images' <<<"$GOOD")"
check "EC2: an answer that jq fails on later" 2 "jq: error" IMAGES="$(jq -c '.Images[0].BlockDeviceMappings = true' <<<"$GOOD")"
check "EC2: an answer that is not JSON"      2 "does not list" IMAGES=oops
check "EBS: no permission"                   2 "AccessDeniedException" EBS_ERROR=AccessDeniedException
check "EBS: throttled, and the cleanup fails" 2 "ThrottlingException" EBS_ERROR=ThrottlingException RM_ERROR=1
check "EBS: too slow"                        2 "more than 1 seconds" EBS_ERROR=hang TIME_LIMIT=1
mkdir "$TMP/broken"; printf '#!/bin/bash\necho "sha256sum: read error" >&2; exit 1\n' >"$TMP/broken/sha256sum"; chmod +x "$TMP/broken/sha256sum"
check "the downloaded image can't be read"   2 "cannot read the downloaded image" PATH="$TMP/broken:$TMP/bin:$PATH"
check "TMPDIR does not exist"                2 "temporary directory" TMPDIR="$TMP/missing"
check "no AMI id"                            2 "not an AMI id" -- null
check "no region"                            2 "set AWS_REGION" AWS_REGION=
mv "$TMP/bin/coldsnap" "$TMP/bin/gone"   # and no real one: a PATH with only what the script uses before that
for tool in bash env jq; do ln -s "$(command -v $tool)" "$TMP/bin/$tool"; done
check "coldsnap is not installed"            2 "coldsnap is not installed" PATH="$TMP/bin"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
