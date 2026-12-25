#!/bin/bash
# When tests/ec2-smoke.sh may skip the test: only for an AMI of this run's commit that is already
# tested and promoted; and that it refuses one that is tagged failed. Fake `aws`. Usage: tests/ec2-smoke-skip-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0

mkdir -p "$TMP/tests" "$TMP/bin" "$TMP/out/d-r-amd64" "$TMP/distros/d"
cp "$ROOT/tests/ec2-smoke.sh" "$TMP/tests/"
echo 'TEST_USER=u' >"$TMP/distros/d/config.sh"   # the script sources its distro's config for the TEST_* variables
echo '{"image_id": "ami-1", "region": "x", "name": "n"}' >"$TMP/out/d-r-amd64/ami.json"
# aws: describe-images prints $TMP/image; any further call means the test goes ahead, and fails here.
cat >"$TMP/bin/aws" <<'FAKE'
#!/bin/bash
if [[ "$2" == describe-images ]]; then
  # The columns the fixture lines below are in.
  [[ "$*" == *State,Architecture,*sal-ami:status*sal-ami:git-ref*SnapshotId*sal-ami:smoke-test*sal-ami:source-commit* ]] ||
    { echo "unexpected query: $*" >&2; exit 1; }
  cat "$FAKE/image"
else echo "$2" >>"$FAKE/calls"; exit 1; fi
FAKE
chmod +x "$TMP/bin/aws"
main=refs/heads/main

# run <name> <skip|tested|refused> <status> <smoke tag> <AMI's ref> <AMI's commit> <run's ref> <run's commit>
run() {
  local rc=0 got
  rm -f "$TMP/calls" "$TMP/out/d-r-amd64/smoke-test.json"
  printf 'available\tx86_64\t%s\t%s\tsnap-1\t%s\t%s\n' "$3" "$5" "$4" "$6" >"$TMP/image"
  PATH="$TMP/bin:$PATH" FAKE=$TMP GITHUB_ACTIONS='' GITHUB_REF=$7 GITHUB_SHA=$8 AWS_REGION=x SUBNET_IDS=s \
    SECURITY_GROUP_IDS=g INSTANCE_CONNECT_ENDPOINT_ID=e "$TMP/tests/ec2-smoke.sh" d r amd64 >"$TMP/log" 2>&1 || rc=$?
  if [[ $rc == 0 && ! -f "$TMP/calls" ]] &&
     [[ $(jq -r .result "$TMP/out/d-r-amd64/smoke-test.json") == already-promoted ]]; then got=skip
  elif [[ $rc != 0 && -s "$TMP/calls" ]]; then got=tested
  elif [[ $rc == 2 && ! -f "$TMP/calls" ]]; then got=refused
  else got="rc $rc"; fi
  if [[ $got == "$2" ]]; then echo "PASS $1"; else echo "FAIL $1: got $got, want $2"; cat "$TMP/log"; FAILS=$((FAILS + 1)); fi
}

run "promoted by this commit: skipped"      skip    promoted  passed $main c1 $main c1
IPV6_ONLY=1 run "promoted by this commit, IPV6_ONLY: tested" tested promoted passed $main c1 $main c1
OBSERVE=1 run "promoted by this commit, OBSERVE: tested" tested promoted passed $main c1 $main c1
run "candidate: tested"                     tested  candidate None   $main c1 $main c1
run "candidate already passed: tested"      tested  candidate passed $main c1 $main c1
run "candidate that failed: refused"         refused candidate failed $main c1 $main c1
KEEP_FAILED=1 run "candidate that failed, KEEP_FAILED: refused" refused candidate failed $main c1 $main c1
OBSERVE=1 run "candidate that failed, OBSERVE: tested" tested candidate failed $main c1 $main c1
IPV6_ONLY=1 run "candidate that failed, IPV6_ONLY: tested" tested candidate failed $main c1 $main c1
run "PR candidate: tested"                  tested  candidate None   refs/pull/1/merge c1 refs/pull/1/merge c2
run "promoted but never passed"             refused promoted  None   $main c1 $main c1
run "promoted, failed tag"                  refused promoted  failed $main c1 $main c1
run "promoted from another commit"          refused promoted  passed $main c0 $main c1
run "promoted, run has no commit"           refused promoted  passed $main None $main ""
run "promoted, asked for by a PR run"       refused promoted  passed $main c1 refs/pull/1/merge c1
run "promoted AMI tagged with a PR ref"     refused promoted  passed refs/pull/1/merge c1 refs/pull/1/merge c1

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
