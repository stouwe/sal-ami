#!/bin/bash
# What tests/ec2-smoke.sh launches, and that trouble with the API or the instance doesn't fail (and delete) the
# image. Fake `aws` and `ssh`. Usage: tests/ec2-smoke-launch-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0

mkdir -p "$TMP/tests" "$TMP/bin" "$TMP/out/d-r-amd64" "$TMP/distros/d"
cp "$ROOT"/tests/{ec2-smoke,ec2-smoke-cleanup,guest-checks}.sh "$TMP/tests/"
printf 'TEST_USER=u TEST_KERNEL=k TEST_APT_HOST=h TEST_INIT=cloud-init\n' >"$TMP/distros/d/config.sh"
echo '{"image_id": "ami-1", "region": "x", "name": "n"}' >"$TMP/out/d-r-amd64/ami.json"

# Logs its calls. Two offers, $CHEAPEST the cheapest. run-instances fails for the first $NO_CAPACITY calls.
# $STATE: the instance's state; empty: that lookup fails.
cat >"$TMP/bin/aws" <<'FAKE'
#!/bin/bash
echo "$*" >>"$FAKE/calls"
case "$2" in
  describe-images)
    if [[ "$*" == *Architecture* ]]; then printf 'available\tx86_64\tcandidate\tlocal\tsnap-1\tNone\tNone\n'; else echo candidate; fi ;;
  describe-subnets) printf 's\taz1\tvpc-1\t1\n' ;;
  describe-route-tables)
    echo '{"Routes": [{"State": "active", "DestinationIpv6CidrBlock": "::/0", "EgressOnlyInternetGatewayId": "e"}]}' ;;
  describe-instance-types) echo "$CHEAPEST" c9.medium ;;
  describe-spot-price-history) printf '0.02\tc9.medium\taz1\n0.01\t%s\taz1\n' "$CHEAPEST" ;;
  run-instances)
    n=$(grep -c 'ec2 run-instances' "$FAKE/calls")
    ((n > ${NO_CAPACITY:-0})) || { echo "InsufficientInstanceCapacity" >&2; exit 254; }
    echo i-1 ;;
  describe-instances)
    [[ "$*" == *smoke-run* ]] && exit 0   # by tag: none
    [[ -n "$STATE" ]] || { echo "InvalidInstanceID.NotFound" >&2; exit 254; }
    printf '%s\treason\n' "$STATE" ;;
esac
FAKE
# Logins get a boot id; the guest checks exit with $CHECKS. $SSH_DOWN: no logins.
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
[[ -z "${SSH_DOWN:-}" ]] || { echo "timed out" >&2; exit 255; }
if [[ "$*" == *boot_id* ]]; then echo boot-1; else exit "${CHECKS:-0}"; fi
FAKE
printf '#!/bin/bash\n' >"$TMP/bin/sleep"
chmod +x "$TMP/bin/"*

# run <name> <exit code> <launches: "type market", ...> <result in smoke-test.json>; settings from the environment
run() {
  local rc=0 launches result removed want
  rm -f "$TMP/calls" "$TMP/out/d-r-amd64/smoke-test.json"
  PATH="$TMP/bin:$PATH" FAKE=$TMP GITHUB_REF=local AWS_REGION=x SUBNET_IDS=s SECURITY_GROUP_IDS=g TIMEOUT=1 \
    STATE="${STATE-running}" CHEAPEST="${CHEAPEST:-m9.medium}" "$TMP/tests/ec2-smoke.sh" d r amd64 >"$TMP/log" 2>&1 || rc=$?
  launches=$(grep 'ec2 run-instances' "$TMP/calls" | while read -r call; do
    [[ $call =~ --instance-type\ ([^ ]+) ]]; type=${BASH_REMATCH[1]}
    credits=; [[ $call =~ CpuCredits=([a-z]+) ]] && credits=" ${BASH_REMATCH[1]}"
    [[ $call == *'"MarketType":"spot"'* ]] && market=spot || market=on-demand
    echo "$type $market$credits"
  done | paste -sd,)
  result=$(jq -r .result "$TMP/out/d-r-amd64/smoke-test.json" 2>/dev/null || echo none)
  # Only a failed image is removed.
  removed=; ! grep -q 'ec2 deregister-image' "$TMP/calls" || removed=" removed"
  want="$2|$3|$4"; [[ $4 != failed ]] || want+=" removed"
  if [[ "$rc|$launches|$result$removed" == "$want" ]]; then echo "PASS $1"
  else echo "FAIL $1: got '$rc|$launches|$result$removed', want '$want'"; cat "$TMP/log"; FAILS=$((FAILS + 1)); fi
}

SSH_DOWN=1 run "cheapest offer first, on Spot" 2 "m9.medium spot" error
if grep 'describe-instance-types' "$TMP/calls" | grep -F 'Name=burstable-performance-supported,Values=false' |
  grep -qF 'Name=instance-storage-supported,Values=false'; then echo "PASS no burstable or instance store types"
else echo "FAIL no burstable or instance store types"; FAILS=$((FAILS + 1)); fi
NO_CAPACITY=1 SSH_DOWN=1 run "no capacity: next offer" 2 "m9.medium spot,c9.medium spot" error
NO_CAPACITY=3 SSH_DOWN=1 run "no Spot capacity: every offer On-Demand" 2 \
  "m9.medium spot,c9.medium spot,m9.medium on-demand,c9.medium on-demand" error
NO_CAPACITY=9 ON_DEMAND_FALLBACK=0 run "no On-Demand fallback" 2 "m9.medium spot,c9.medium spot" none
CHEAPEST=t9.nano INSTANCE_TYPES=t9.nano SSH_DOWN=1 run "requested burstable type: unlimited credits" 2 "t9.nano spot unlimited" error

export CHECKS=1
run "checks fail: AMI removed" 1 "m9.medium spot" failed
STATE=shutting-down run "instance interrupted: AMI kept" 2 "m9.medium spot" error
STATE='' run "checks fail, instance state unknown: AMI kept" 2 "m9.medium spot" error

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
