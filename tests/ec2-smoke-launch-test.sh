#!/bin/bash
# What tests/ec2-smoke.sh launches, that IPV6_ONLY=1 never changes the image, and that trouble with the API or the instance doesn't fail (and delete) the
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
# $STATE: the instance's state; empty: that lookup fails. $STATUS: the image's at the start; $STATUS_LATER: after that.
# STATUS=gone: the image doesn't exist. $NO_IPV6: the instance has no IPv6 address. $BOOT_MODES: of $CHEAPEST and, unless
# $BOOT_MODES_C9 is set, of c9.medium; empty: the lookup doesn't return that type.
cat >"$TMP/bin/aws" <<'FAKE'
#!/bin/bash
echo "$*" >>"$FAKE/calls"
case "$2" in
  describe-images)
    [[ "${STATUS:-}" != gone ]] || { echo "InvalidAMIID.NotFound" >&2; exit 254; }
    if [[ "$*" == *Architecture* ]]; then printf 'available\tx86_64\t%s\tlocal\tsnap-1\tNone\tNone\n' "${STATUS:-candidate}"
    else echo "${STATUS_LATER:-candidate}"; fi ;;
  describe-subnets) printf 's\taz1\tvpc-1\t1\t%s\n' "${NATIVE:-False}" ;;
  describe-route-tables)
    if [[ -n "${NAT:-}" ]]; then echo '{"Routes": [{"State": "active", "DestinationCidrBlock": "0.0.0.0/0", "NatGatewayId": "n"}]}'
    else echo '{"Routes": [{"State": "active", "DestinationIpv6CidrBlock": "::/0", "EgressOnlyInternetGatewayId": "e"}]}'; fi ;;
  describe-instance-types)
    if [[ "$*" == *"--instance-types "* ]]; then
      modes=${BOOT_MODES-legacy-bios,uefi} c9=${BOOT_MODES_C9-${BOOT_MODES-legacy-bios,uefi}}
      [[ -z $modes ]] || printf '%s\t%s\n' "$CHEAPEST" "$modes"
      [[ -z $c9 ]] || printf 'c9.medium\t%s\n' "$c9"
    else echo "$CHEAPEST" c9.medium; fi ;;
  describe-spot-price-history) printf '0.02\tc9.medium\taz1\n0.01\t%s\taz1\n' "$CHEAPEST" ;;
  run-instances)
    n=$(grep -c 'ec2 run-instances' "$FAKE/calls")
    ((n > ${NO_CAPACITY:-0})) || { echo "InsufficientInstanceCapacity" >&2; exit 254; }
    echo i-1 ;;
  describe-instances)
    [[ "$*" == *smoke-run* ]] && exit 0   # by tag: none
    [[ -n "$STATE" ]] || { echo "InvalidInstanceID.NotFound" >&2; exit 254; }
    if [[ "$*" == *Ipv6Address* ]]; then [[ -n "${NO_IPV6:-}" ]] && echo None || echo 2001:db8::1
    else printf '%s\treason\n' "$STATE"; fi ;;
esac
FAKE
# Logins get a boot id; the guest checks exit with $CHECKS. $SSH_DOWN: no logins. $OLD_CLI: it refuses the tunnel.
cat >"$TMP/bin/ssh" <<'FAKE'
#!/bin/bash
[[ "$*" == *boot_id* ]] && echo "$*" >"$FAKE/login"
[[ -z "${OLD_CLI:-}" ]] || { printf 'aws: [ERROR]: An error occurred (ParamValidation): no IPv6\nConnection closed\n' >&2; exit 255; }
[[ -z "${SSH_DOWN:-}" ]] || { echo "timed out" >&2; exit 255; }
# A reboot changes the boot id.
if [[ "$*" == *boot_id* ]]; then echo "boot-$(grep -c 'systemctl reboot' "$FAKE/ssh-calls")"
else echo "$*" >>"$FAKE/ssh-calls"; [[ "$*" != *"bash -s"* ]] || exit "${CHECKS:-0}"; fi
FAKE
printf '#!/bin/bash\n' >"$TMP/bin/sleep"
chmod +x "$TMP/bin/"*

# run <name> <exit code> <launches: "type market", ...> <result in smoke-test.json>; settings from the environment
run() {
  local rc=0 launches result removed want changes
  rm -f "$TMP/out/d-r-amd64/"smoke-test*.json
  : >"$TMP/calls"; : >"$TMP/ssh-calls"; : >"$TMP/login"
  PATH="$TMP/bin:$PATH" FAKE=$TMP GITHUB_REF=local AWS_REGION=x SUBNET_IDS=s SECURITY_GROUP_IDS=g TIMEOUT=1 INSTANCE_CONNECT_ENDPOINT_ID="${EICE-eice-1}" \
    STATE="${STATE-running}" CHEAPEST="${CHEAPEST:-m9.medium}" "$TMP/tests/ec2-smoke.sh" d r amd64 >"$TMP/log" 2>&1 || rc=$?
  launches=$({ grep 'ec2 run-instances' "$TMP/calls" || true; } | while read -r call; do
    [[ $call =~ --instance-type\ ([^ ]+) ]]; type=${BASH_REMATCH[1]}
    credits=; [[ $call =~ CpuCredits=([a-z]+) ]] && credits=" ${BASH_REMATCH[1]}"
    [[ $call == *'"MarketType":"spot"'* ]] && market=spot || market=on-demand
    echo "$type $market$credits"
  done | paste -sd,)
  result=$(jq -r .result "$TMP/out/d-r-amd64/smoke-test${IPV6_ONLY:+-ipv6}.json" 2>/dev/null || echo none)
  # Only an image that failed the normal test is removed. IPV6_ONLY=1 changes nothing but its own instance.
  removed=; ! grep -q 'ec2 deregister-image' "$TMP/calls" || removed=" removed"
  want="$2|$3|$4"; [[ $4 != failed || -n "${IPV6_ONLY:-}${KEPT:-}" ]] || want+=" removed"
  if [[ -n "${IPV6_ONLY:-}" ]] && changes=$(grep -vE '^(ec2 (describe-|run-instances|terminate-instances|get-console-output)|--version)' "$TMP/calls"); then
    echo "FAIL $1: changed something: $changes"; FAILS=$((FAILS + 1))
  fi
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

# called <name> <yes|no> <text in the calls of aws or ssh, or in the output>
called() {
  local got=no
  if grep -qF -- "$3" "$TMP/calls" "$TMP/ssh-calls" "$TMP/login" "$TMP/log"; then got=yes; fi
  if [[ $got == "$2" ]]; then echo "PASS $1"; else echo "FAIL $1: '$3' called: $got"; FAILS=$((FAILS + 1)); fi
}
passed='--tags Key=sal-ami:smoke-test,Value=passed'
run "checks pass" 0 "m9.medium spot" passed
called "tagged as passed" yes "$passed"
called "no IPv6 metadata endpoint" no HttpProtocolIpv6
called "the guest checks expect IPv4" yes "SAL_IPV6_ONLY=0"
called "tunnel by instance id" yes "open-tunnel --instance-id i-1 "
called "the guest checks expect UEFI where the type has it" yes "SAL_FIRMWARE=uefi"
BOOT_MODES=legacy-bios run "a type without UEFI" 0 "m9.medium spot" passed
called "the guest checks expect BIOS" yes "SAL_FIRMWARE=bios"
BOOT_MODES_C9=legacy-bios NO_CAPACITY=1 run "the next offer is a type without UEFI" 0 "m9.medium spot,c9.medium spot" passed
called "the guest checks expect what the launched type has" yes "SAL_FIRMWARE=bios"
BOOT_MODES='' run "boot modes unknown: nothing launched" 2 "" none
BOOT_MODES_C9='' run "boot modes of a later offer unknown: nothing launched" 2 "" none
called "and says which" yes "cannot read the boot modes of c9.medium"

NATIVE=True run "IPv6-only subnet without IPV6_ONLY: refused" 2 "" none
NATIVE=True IPV6_ONLY=1 run "IPV6_ONLY: checks pass" 0 "m9.medium spot" passed
called "tunnel to the IPv6 address" yes \
  "open-tunnel --private-ip-address 2001:db8::1 --max-tunnel-duration 3600 --instance-connect-endpoint-id eice-1"
called "with the IPv6 metadata endpoint" yes "--metadata-options HttpTokens=required,HttpEndpoint=enabled,HttpProtocolIpv6=enabled"
called "no public IPv4 address, as the IAM policy requires" yes '"AssociatePublicIpAddress":false,"Ipv6AddressCount":1'
called "the guest checks know" yes "SAL_IPV6_ONLY=1"
IPV6_ONLY=1 run "IPV6_ONLY in another subnet: refused" 2 "" none
NATIVE=True IPV6_ONLY=1 NAT=1 run "IPV6_ONLY, only a NAT gateway: refused" 2 "" none
NATIVE=True IPV6_ONLY=1 SSH_DOWN=1 run "IPV6_ONLY, no login: AMI kept" 2 "m9.medium spot" error
NATIVE=True IPV6_ONLY=1 CHECKS=1 run "IPV6_ONLY, checks fail: AMI kept" 1 "m9.medium spot" failed
called "its instance is terminated" yes "ec2 terminate-instances --instance-ids i-1"
export NATIVE=True IPV6_ONLY=1
EICE='' run "IPV6_ONLY without an endpoint id: refused" 2 "" none
NO_IPV6=1 run "IPV6_ONLY, no IPv6 address" 2 "m9.medium spot" error
OLD_CLI=1 run "IPV6_ONLY, the CLI refuses the tunnel" 2 "m9.medium spot" error
called "and says why" yes "can't open the tunnel: aws: [ERROR]: An error occurred (ParamValidation): no IPv6"
STATUS=promoted run "IPV6_ONLY, already promoted: tested" 0 "m9.medium spot" passed
called "the instance's tags have no status: the organization protects what is tagged as promoted" no '"Key":"sal-ami:status"'
CHECKS=1 STATUS=promoted run "IPV6_ONLY, already promoted, checks fail" 1 "m9.medium spot" failed
STATUS=expired run "IPV6_ONLY, neither candidate nor promoted: refused" 2 "" none
NO_CAPACITY=1 run "IPV6_ONLY, no capacity: next offer" 0 "m9.medium spot,c9.medium spot" passed
STATUS_LATER=promoted run "IPV6_ONLY, promoted during the test, checks pass" 0 "m9.medium spot" passed
CHECKS=1 STATUS_LATER=promoted run "IPV6_ONLY, promoted during the test, checks fail" 1 "m9.medium spot" failed
STATUS=gone run "IPV6_ONLY, AMI deregistered before the launch" 2 "" none
unset NATIVE IPV6_ONLY
STATUS=promoted run "normal test, promoted: refused" 2 "" none
STATUS=promoted OBSERVE=1 run "OBSERVE, promoted: tested" 0 "m9.medium spot" passed
called "and not tagged" no "ec2 create-tags"
STATUS=promoted OBSERVE=1 CHECKS=1 KEPT=1 run "OBSERVE, promoted, checks fail: AMI kept" 1 "m9.medium spot" failed
called "and not tagged" no "ec2 create-tags"
STATUS_LATER=promoted CHECKS=1 KEPT=1 run "promoted during the normal test, checks fail: AMI kept" 1 "m9.medium spot" failed

# cloud-init's warnings that tests/guest-checks.sh accepts, with the script's own code: warnings <name> <1: IPv6-only> <left> <warning>
sed -n '/^ci_summary=.*python3/,/^EOF$/p' "$ROOT/tests/guest-checks.sh" | sed '1d;$d' >"$TMP/warnings.py"
warnings() {
  local got
  got=$(python3 "$TMP/warnings.py" "$(jq -n --arg w "$4" '{status: "done", recoverable_errors: {WARNING: [$w]}}')" "$2")
  local left=1; [[ $got != *'recoverable={}' ]] || left=0
  if [[ $left == "$3" ]]; then echo "PASS $1"
  else echo "FAIL $1: $got"; FAILS=$((FAILS + 1)); fi
}
token="Calling 'http://[fd00:ec2::254]/latest/api/token' failed [0/1s]: request error [[Errno 101] Network is unreachable]"
warnings "token warning, IPv6-only" 1 0 "$token"
warnings "token warning in other words, IPv6-only" 1 0 "No IMDS token from fd00:ec2::254 yet: no route to host"
warnings "token warning elsewhere" 0 1 "$token"
warnings "another warning, IPv6-only" 1 1 "Failed to run module ssh"

export CHECKS=1
run "checks fail: AMI removed" 1 "m9.medium spot" failed
STATE=shutting-down run "instance interrupted: AMI kept" 2 "m9.medium spot" error
STATE='' run "checks fail, instance state unknown: AMI kept" 2 "m9.medium spot" error

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
