#!/bin/bash
# EC2 smoke test: launch a candidate AMI on the cheapest Spot instance that can run it, on a private
# address only, and run tests/guest-checks.sh over SSH through an EC2 Instance Connect Endpoint.
#
#  - No public IPv4 address (no public IPv4 charge). SSH goes through an EC2 Instance Connect
#    Endpoint (free) in the subnet's VPC. The guest still needs outbound internet for DNS and apt
#    (time comes from Amazon Time Sync, which needs none): an IPv6 egress-only internet gateway is free, a NAT gateway works too. If the subnet has
#    an IPv6 CIDR, the instance gets an IPv6 address. It refuses to start if a subnet has no such
#    route, so a network gap can't fail (and delete) a good image.
#  - Instance type: every current Nitro type of the AMI's architecture that boots UEFI, supports Spot
#    and has MIN_MEMORY_MIB..MAX_MEMORY_MIB of memory (or INSTANCE_TYPES), ordered by the current
#    Spot price in the given subnets' AZs. The cheapest that launches wins; after MAX_ATTEMPTS Spot
#    failures (e.g. no capacity) it tries the same offers On-Demand, unless ON_DEMAND_FALLBACK=0.
#  - Not chosen automatically: burstable types (t3, t4g), whose CPU depends on credits (a new instance may
#    start without any and run at 5-20% of its CPU, which made this test flaky), and types with instance store
#    volumes, which are NVMe disks too: the root disk may then not be nvme0n1, which the guest checks expect.
#  - The guest checks also fail if the instance booted by the wrong firmware: UEFI where its type has that, else legacy
#    BIOS. Every type the test chooses has UEFI. So this notices an image that EC2 starts by BIOS where it need not.
#  - x86 bare metal and other types that only boot by BIOS: name one in INSTANCE_TYPES, by hand (doc/pipeline.md, Bare metal).
#  - The root volume is VOLUME_SIZE GiB, larger than the image, so the root fs must grow on first boot.
#  - ENCRYPTED=1 launches with an encrypted root volume (AWS-managed key aws/ebs), so the blocks a
#    sparse snapshot omits read as random data: the worst case for publish.sh's sparse upload. For a
#    manual run, with OBSERVE=1. Not run for real yet: in the account this was developed in, no
#    principal can launch an instance with an encrypted volume (kms:Decrypt is denied to EC2's
#    infrastructure role, also with administrator credentials and a stock AMI), most likely by an
#    organization policy.
#  - IPV6_ONLY=1 runs the same test in IPv6-only subnets (SUBNET_IDS then has to name such subnets, and without it
#    must not). It launches with the metadata service's IPv6 endpoint on, which cloud-init needs there. It only
#    reports, like OBSERVE=1: CI runs it after the normal test, on an AMI that may be promoted already, so it takes
#    those too. After the launch it doesn't use the AMI any more. Needs INSTANCE_CONNECT_ENDPOINT_ID. The output files
#    get the suffix -ipv6.
#  - OBSERVE=1 only reports: the AMI is not tagged, deregistered or deleted, whatever the result. So it takes promoted
#    AMIs too.
#  - First boot: guest checks. Then the guest reboots, must come back with the same SSH host keys
#    and pass the checks again.
#  - The instance is always terminated: on exit, on failure and on INT/TERM. In CI, a scheduled
#    sweep (tests/ec2-smoke-sweep.sh) terminates any left older than 90 minutes. Also, it
#    powers itself off (and so terminates) LIFETIME_MIN minutes after each boot (enabled late in
#    the first boot).
#
# An AMI of this very commit that is already promoted (which needs a passed test) is not tested again, unless OBSERVE=1 or IPV6_ONLY=1:
# "re-run failed jobs" on main re-runs every smoke-test leg, the promoted images' too.
#
# Result, as a tag on the AMI (sal-ami:status is left alone; only promotion changes it), unless
# OBSERVE=1 or IPV6_ONLY=1 (the exit codes are the same):
#  - checks pass:  sal-ami:smoke-test=passed
#  - checks fail:  sal-ami:smoke-test=failed, then the AMI is deregistered and its snapshot deleted
#                  (principle 8; KEEP_FAILED=1 keeps them for debugging). Exit 1.
#                  An AMI that is no longer a candidate by then is not tagged or removed.
#  - the test couldn't run (no instance launched, no SSH login on either boot, Spot interruption): no tag,
#    nothing deleted, exit 2. Also for an AMI that is already tagged failed. Such a failure may be the environment (subnet, security group,
#    endpoint), not the image, and must not delete it. The AMI stays untested.
#  - exit 3: whatever the result, cleanup did not finish: an instance may still run, or the failed
#    AMI or its snapshot may still exist. Check the run's resources (tag sal-ami:smoke-run).
#
# Usage: tests/ec2-smoke.sh <distro> <release> <arch>
# Input:  out/<distro>-<release>-<arch>/ami.json   (from publish/publish.sh)
# Output: out/<distro>-<release>-<arch>/{smoke-test.json,console.log}, with IPV6_ONLY=1 {smoke-test-ipv6.json,console-ipv6.log}
# Env:    AWS_REGION, SUBNET_IDS (one or more, space- or comma-separated; more AZs = more Spot
#         choices), SECURITY_GROUP_IDS (must allow SSH from the Instance Connect Endpoint),
#         optional: INSTANCE_CONNECT_ENDPOINT_ID (default: the CLI finds the VPC's endpoint; IPV6_ONLY=1 needs it),
#         INSTANCE_TYPES, MIN_MEMORY_MIB (512), MAX_MEMORY_MIB (4096), MAX_ATTEMPTS (5),
#         ENCRYPTED (0), OBSERVE (0), IPV6_ONLY (0), ON_DEMAND_FALLBACK (1), VOLUME_SIZE (4; the CI role allows up to 8), TIMEOUT (seconds per boot, 600),
#         LIFETIME_MIN (45), KEEP_FAILED (0), RUN_ID (default: random; tagged sal-ami:smoke-run on the
#         instance, so a launch whose response got lost can still be found and terminated).
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}; RELEASE=${2:?}; ARCH=${3:?}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH"
: "${AWS_REGION:?set AWS_REGION}"
: "${SUBNET_IDS:?set SUBNET_IDS}"
: "${SECURITY_GROUP_IDS:?set SECURITY_GROUP_IDS}"
INSTANCE_TYPES=${INSTANCE_TYPES:-}
MIN_MEMORY_MIB=${MIN_MEMORY_MIB:-512}
MAX_MEMORY_MIB=${MAX_MEMORY_MIB:-4096}
MAX_ATTEMPTS=${MAX_ATTEMPTS:-5}
ON_DEMAND_FALLBACK=${ON_DEMAND_FALLBACK:-1}
VOLUME_SIZE=${VOLUME_SIZE:-4}
TIMEOUT=${TIMEOUT:-600}
LIFETIME_MIN=${LIFETIME_MIN:-45}
KEEP_FAILED=${KEEP_FAILED:-0}
ENCRYPTED=${ENCRYPTED:-0}
OBSERVE=${OBSERVE:-0}
IPV6_ONLY=${IPV6_ONLY:-0}
SUFFIX=
if [[ "$IPV6_ONLY" == 1 ]]; then OBSERVE=1 SUFFIX=-ipv6; fi   # OBSERVE: never change the AMI
RESULT_JSON=$OUT/smoke-test$SUFFIX.json CONSOLE_LOG=$OUT/console$SUFFIX.log
GIT_REF=${GITHUB_REF:-local}
HOSTNAME_WANT=sal-ami-smoke
ROOT_DEV=/dev/nvme0n1p2      # EBS volumes are NVMe devices on Nitro
export AWS_PAGER=""

die()  { echo "$*" >&2; exit 2; }   # the test couldn't run; see the header
[[ -f "$OUT/ami.json" ]] || die "missing $OUT/ami.json; run publish/publish.sh first"
[[ "$IPV6_ONLY" != 1 || -n "${INSTANCE_CONNECT_ENDPOINT_ID:-}" ]] ||
  die "IPV6_ONLY=1 needs INSTANCE_CONNECT_ENDPOINT_ID (the CLI takes an IPv6 address only with it)"
# Sets TEST_*: what this distro's image is expected to look like.
# shellcheck source=/dev/null
source "$ROOT_DIR/distros/$DISTRO/config.sh"
# Read ami.json once (a new publish could replace it meanwhile); the snapshot to delete on failure
# comes from the AMI itself (below), not from the file.
read -r AMI AMI_REGION AMI_NAME < <(jq -er '[.image_id, .region, .name] | @tsv' "$OUT/ami.json") ||
  die "cannot read $OUT/ami.json"
[[ "$AMI_REGION" == "$AWS_REGION" ]] || die "$AMI is not in AWS_REGION=$AWS_REGION"
case "$ARCH" in
  amd64) EC2_ARCH=x86_64 ;;
  arm64) EC2_ARCH=arm64 ;;
  *) die "unsupported arch: $ARCH" ;;
esac
read -ra SUBNETS <<<"${SUBNET_IDS//,/ }"
read -ra SGS <<<"${SECURITY_GROUP_IDS//,/ }"

# Only AMIs published from this ref, and only candidates or, when nothing is done to the AMI (OBSERVE), promoted ones. The IAM policy lets
# the role launch both, but tag and delete candidates only.
tag() { printf "Tags[?Key=='sal-ami:%s'].Value|[0]" "$1"; }
read -r IMG_STATE IMG_ARCH IMG_STATUS IMG_REF SNAP IMG_SMOKE IMG_COMMIT < <(aws ec2 describe-images --image-ids "$AMI" --output text \
  --query "Images[0].[State,Architecture,$(tag status),$(tag git-ref),BlockDeviceMappings[0].Ebs.SnapshotId,$(tag smoke-test),$(tag source-commit)]") ||
  die "cannot describe $AMI"
[[ "$IMG_STATE" == available ]] || die "$AMI is $IMG_STATE, not available"
[[ "$IMG_ARCH" == "$EC2_ARCH" ]] || die "$AMI is $IMG_ARCH, not $EC2_ARCH"
[[ "$IMG_REF" == "$GIT_REF" ]] || die "$AMI was published from $IMG_REF, not $GIT_REF"
# Decided from the AMI's tags (only the AWS roles set them) and this run's ref and commit.
if [[ "$OBSERVE" != 1 && "$IMG_STATUS" == promoted && "$IMG_SMOKE" == passed && "$GIT_REF" == refs/heads/main &&
      -n "${GITHUB_SHA:-}" && "$IMG_COMMIT" == "$GITHUB_SHA" ]]; then
  detail="already tested and promoted for this commit; not tested again"
  echo "$AMI: $detail"
  [[ -z "${GITHUB_ACTIONS:-}" ]] || echo "::notice title=Already promoted: $DISTRO $RELEASE $ARCH::$AMI was $detail"
  jq -n --arg image_id "$AMI" --arg detail "$detail" '{image_id: $image_id, result: "already-promoted", detail: $detail}' \
    >"$RESULT_JSON"
  exit 0
fi
[[ "$IMG_STATUS" == candidate || ( "$OBSERVE" == 1 && "$IMG_STATUS" == promoted ) ]] ||
  die "$AMI has sal-ami:status=$IMG_STATUS, not candidate"
# A failure stays one: CI's comparison of the snapshot with the image (publish/verify-ami.sh) also sets this tag, and in a re-run it may
# be unable to run. Without this, the image would then be tagged passed.
[[ "$OBSERVE" == 1 || "$IMG_SMOKE" != failed ]] ||
  die "$AMI is already tagged sal-ami:smoke-test=failed: not tested again, and not deleted (OBSERVE=1 tests it without changing the tag)"
[[ "$SNAP" == snap-* ]] || die "$AMI has no EBS snapshot ($SNAP)"
# CI's hourly sweep (tests/ec2-smoke-sweep.sh) terminates smoke-test instances older than 90 minutes,
# whoever launched them: that is an account-wide limit.
(( 2 * TIMEOUT / 60 + 15 < 90 )) ||
  echo "warning: TIMEOUT=$TIMEOUT allows a run longer than 90 minutes; CI's sweep may terminate it" >&2

RUN_ID=${RUN_ID:-$(cat /proc/sys/kernel/random/uuid)}
WORK=$(mktemp -d); IID=; LAUNCHED=; UNSURE=; CLEANUP_FAILED=; DONE=; T_START=$SECONDS
# Terminates IID and every other instance tagged with this run. A launch whose response was lost
# (cancelled while run-instances was in flight, or an attempt that failed after EC2 created the
# instance) may take a while to show up, so then keep looking (tests/ec2-smoke-cleanup.sh).
cleanup() {
  local rc=$?
  [[ -n "$DONE" ]] && return
  DONE=1                           # run once (EXIT fires again after a signal trap exits)
  set +e
  if [[ -n "$IID" ]]; then
    echo "Terminating $IID" >&2
    aws ec2 terminate-instances --instance-ids "$IID" --output text --query 'TerminatingInstances[0].CurrentState.Name' >&2 ||
      CLEANUP_FAILED=1
  fi
  if [[ -n "$LAUNCHED" ]]; then
    "$ROOT_DIR/tests/ec2-smoke-cleanup.sh" "$RUN_ID" "$([[ -z "$IID" || -n "$UNSURE" ]] && echo 4 || echo 1)" ||
      CLEANUP_FAILED=1
  fi
  rm -rf "$WORK"
  # The trap's return value doesn't change the script's exit status; exit does. A passed test whose
  # instance may still run must not look like success (the workflow then runs its own cleanup).
  if [[ -n "$CLEANUP_FAILED" ]]; then
    echo "CLEANUP INCOMPLETE: resources of run $RUN_ID may remain" >&2
    exit 3
  fi
  exit $rc
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Pick the cheapest Spot offer -------------------------------------------------------------

declare -A SUBNET_AZ SUBNET_V6
while read -r s az vpc v6 native; do
  SUBNET_AZ[$s]=$az; SUBNET_V6[$s]=$v6
  # In the wrong kind of subnet the checks would fail (and the image be deleted), or prove nothing about IPv6-only.
  if [[ "$IPV6_ONLY" == 1 ]]; then [[ "$native" == True ]] || die "IPV6_ONLY=1, but subnet $s is not IPv6-only"
  else [[ "$native" != True ]] || die "subnet $s is IPv6-only: set IPV6_ONLY=1"; fi
  # The guest checks need outbound internet (DNS, apt). Without it they would fail, and the
  # image would be blamed and deleted; refuse to start instead. Without a public IPv4 address, IPv4
  # needs a NAT gateway (an internet gateway route doesn't count); IPv6 needs an internet gateway or
  # an egress-only one. Other targets (transit gateway, peering, appliance) may or may not reach the
  # internet; they are not accepted. Subnets without an explicit route table use the VPC's main one.
  rt=$(aws ec2 describe-route-tables --filters "Name=association.subnet-id,Values=$s" --output json --query 'RouteTables[0]')
  [[ "$rt" == null ]] && rt=$(aws ec2 describe-route-tables --output json --query 'RouteTables[0]' \
                               --filters "Name=vpc-id,Values=$vpc" "Name=association.main,Values=true")
  egress=$(jq -r --argjson v6 "$v6" --arg only "$IPV6_ONLY" '[.Routes[] | select(.State == "active") |
      select((.DestinationCidrBlock == "0.0.0.0/0" and .NatGatewayId != null and $only != "1")
             or (.DestinationIpv6CidrBlock == "::/0" and $v6 > 0 and
                 (.EgressOnlyInternetGatewayId != null or ((.GatewayId // "") | startswith("igw-")))))]
    | length' <<<"$rt")
  [[ "$egress" -gt 0 ]] || die "subnet $s has no outbound internet route for an instance without a public IPv4 address
  (needs ::/0 to an (egress-only) internet gateway with an IPv6 CIDR on the subnet, or, unless IPV6_ONLY=1, 0.0.0.0/0 to a NAT gateway)"
done < <(
  # shellcheck disable=SC2016  # JMESPath literal backticks
  aws ec2 describe-subnets --subnet-ids "${SUBNETS[@]}" --output text \
    --query 'Subnets[].[SubnetId,AvailabilityZone,VpcId,length(Ipv6CidrBlockAssociationSet[?Ipv6CidrBlockState.State==`associated`]),Ipv6Native]')

if [[ -z "$INSTANCE_TYPES" ]]; then
  # Nitro only: Xen types (t2, m4, ...) are not supported. Bare metal is never the cheapest, and takes minutes to reboot.
  INSTANCE_TYPES=$(aws ec2 describe-instance-types --output text \
    --filters "Name=processor-info.supported-architecture,Values=$EC2_ARCH" "Name=hypervisor,Values=nitro" \
              "Name=supported-usage-class,Values=spot" "Name=bare-metal,Values=false" "Name=current-generation,Values=true" \
              "Name=burstable-performance-supported,Values=false" "Name=instance-storage-supported,Values=false" \
    --query "InstanceTypes[?contains(SupportedBootModes, 'uefi') && MemoryInfo.SizeInMiB >= \`$MIN_MEMORY_MIB\` && MemoryInfo.SizeInMiB <= \`$MAX_MEMORY_MIB\`].InstanceType")
fi
read -ra TYPES <<<"$(tr -s ',\t\n' ' ' <<<"$INSTANCE_TYPES")"   # the CLI prints one line per page
[[ ${#TYPES[@]} -gt 0 ]] || die "no instance types match ($EC2_ARCH, UEFI, $MIN_MEMORY_MIB-$MAX_MEMORY_MIB MiB)"

# Current Spot price per type and AZ (a start time of now returns the latest price), mapped to
# the given subnets: "price type subnet", cheapest first, one line per type and subnet.
aws ec2 describe-spot-price-history --start-time "$(date -u +%FT%TZ)" --product-descriptions Linux/UNIX \
    --instance-types "${TYPES[@]}" --output text --query 'SpotPriceHistory[].[SpotPrice,InstanceType,AvailabilityZone]' |
  while read -r price type az; do
    for s in "${SUBNETS[@]}"; do if [[ ${SUBNET_AZ[$s]} == "$az" ]]; then echo "$price $type $s"; fi; done
  done | sort -k1,1g -k2,2 | awk '!seen[$2" "$3]++' > "$WORK/offers"
[[ -s "$WORK/offers" ]] || die "no Spot prices for ${TYPES[*]} in the AZs of ${SUBNETS[*]}"
echo "Cheapest Spot offers (USD/hour):"; head -n "$MAX_ATTEMPTS" "$WORK/offers" | sed 's/^/  /'

# What an instance of each type that may be launched must boot by. The AMI asks for UEFI or prefers it, so EC2 has to use
# that where the type has it. Read before the launch: without it the test can't be finished.
declare -A FIRMWARE
mapfile -t TYPES < <(head -n "$MAX_ATTEMPTS" "$WORK/offers" | awk '!seen[$2]++ {print $2}')
while read -r type modes; do
  case "$modes" in
    *uefi*) FIRMWARE[$type]=uefi ;;
    *legacy-bios*) FIRMWARE[$type]=bios ;;
  esac
done < <(aws ec2 describe-instance-types --instance-types "${TYPES[@]}" --output text \
  --query "InstanceTypes[].[InstanceType,join(',',SupportedBootModes)]")
for type in "${TYPES[@]}"; do [[ -n "${FIRMWARE[$type]:-}" ]] || die "cannot read the boot modes of $type"; done

# --- Launch -------------------------------------------------------------------------------------

ssh-keygen -q -t ed25519 -N '' -f "$WORK/key" -C sal-ami-smoke
# Backstop in case this script never terminates the instance: a timer powers it off LIFETIME_MIN
# minutes after each boot, and instance-initiated shutdown terminates it. runcmd enables it late in
# the first boot. Not systemd-run in bootcmd: that runs in cloud-init.service, ordered before
# sysinit.target, and hung the boot there (even with --no-block).
case "$TEST_INIT" in
cloud-init) cat > "$WORK/user-data" <<EOT
#cloud-config
hostname: $HOSTNAME_WANT
ssh_authorized_keys:
  - $(cat "$WORK/key.pub")
write_files:
  - path: /etc/systemd/system/sal-ami-smoke-deadline.timer
    content: |
      [Timer]
      OnBootSec=${LIFETIME_MIN}min
      [Install]
      WantedBy=timers.target
  - path: /etc/systemd/system/sal-ami-smoke-deadline.service
    content: |
      [Service]
      Type=oneshot
      ExecStart=/usr/bin/systemctl poweroff
runcmd:
  - [systemctl, enable, --now, sal-ami-smoke-deadline.timer]
EOT
;;
sal-init) cat > "$WORK/user-data" <<EOT
#!/bin/sh -e
cd /etc/systemd/system
printf '[Timer]\\nOnBootSec=${LIFETIME_MIN}min\\n[Install]\\nWantedBy=timers.target\\n' > sal-ami-smoke-deadline.timer
printf '[Service]\\nType=oneshot\\nExecStart=/usr/bin/systemctl poweroff\\n' > sal-ami-smoke-deadline.service
systemctl enable --now sal-ami-smoke-deadline.timer
echo $HOSTNAME_WANT > /etc/hostname
hostname $HOSTNAME_WANT
install -d -m 700 -o $TEST_USER -g $TEST_USER ~$TEST_USER/.ssh
echo '$(cat "$WORK/key.pub")' > ~$TEST_USER/.ssh/authorized_keys
chown $TEST_USER:$TEST_USER ~$TEST_USER/.ssh/authorized_keys
chmod 600 ~$TEST_USER/.ssh/authorized_keys
EOT
;;
*) die "no user-data for TEST_INIT=$TEST_INIT" ;;
esac

# Keep the keys in sync with publish/iam/smoke-test-policy.json.
tags=$(jq -cn --arg name "sal-ami-smoke-$AMI_NAME" --arg ami "$AMI" --arg ref "$GIT_REF" \
  --arg run "$RUN_ID" \
  '[{Key: "Name", Value: $name}, {Key: "sal-ami:role", Value: "smoke-test"}, {Key: "sal-ami:smoke-run", Value: $run},
    {Key: "sal-ami:smoke-test-of", Value: $ami}, {Key: "sal-ami:git-ref", Value: $ref}]')
tag_spec=$(jq -cn --argjson t "$tags" '[{ResourceType: "instance", Tags: $t}, {ResourceType: "volume", Tags: $t}]')
bdm=$(jq -cn --argjson size "$VOLUME_SIZE" --arg encrypted "$ENCRYPTED" \
  '[{DeviceName: "/dev/xvda", Ebs: ({VolumeSize: $size, VolumeType: "gp3", DeleteOnTermination: true}
     + (if $encrypted == "1" then {Encrypted: true, KmsKeyId: "alias/aws/ebs"} else {} end))}]')

metadata=HttpTokens=required,HttpEndpoint=enabled
[[ "$IPV6_ONLY" != 1 ]] || metadata+=,HttpProtocolIpv6=enabled

# launch <spot|on-demand> <type> <subnet>: prints the instance id
launch() {
  local market=$1 type=$2 subnet=$3 args=()
  local nic
  nic=$(jq -cn --arg s "$subnet" --argjson v6 "${SUBNET_V6[$subnet]}" \
    '[{DeviceIndex: 0, SubnetId: $s, Groups: $ARGS.positional, AssociatePublicIpAddress: false}
      + (if $v6 > 0 then {Ipv6AddressCount: 1} else {} end)]' --args "${SGS[@]}")
  [[ $market == spot ]] && args+=(--instance-market-options \
    '{"MarketType":"spot","SpotOptions":{"SpotInstanceType":"one-time","InstanceInterruptionBehavior":"terminate"}}')
  # Only from INSTANCE_TYPES. Never throttled; the surplus credits of one test cost about a cent at most.
  [[ $type =~ ^t[0-9] ]] && args+=(--credit-specification CpuCredits=unlimited)
  aws ec2 run-instances --output text --query 'Instances[0].InstanceId' \
    --image-id "$AMI" --instance-type "$type" --count 1 \
    --network-interfaces "$nic" --block-device-mappings "$bdm" \
    --metadata-options "$metadata" \
    --instance-initiated-shutdown-behavior terminate \
    --user-data "file://$WORK/user-data" --tag-specifications "$tag_spec" "${args[@]}" </dev/null
}

# The run id tags this run's instances, and cleanup terminates every live instance with it.
[[ -z $(aws ec2 describe-instances --output text \
  --query 'Reservations[].Instances[].InstanceId' --filters "Name=tag:sal-ami:smoke-run,Values=$RUN_ID" \
  "Name=instance-state-name,Values=pending,running,stopping,stopped") ]] ||
  die "instances tagged sal-ami:smoke-run=$RUN_ID are still running; use a new RUN_ID (or tests/ec2-smoke-cleanup.sh $RUN_ID)"
MARKET='' TYPE='' SUBNET='' PRICE=''
LAUNCHED=1   # from here on, cleanup also looks for this run's instances by tag
# On-Demand tries every offer too: the cheapest one's pool has just been found empty, and may be for On-Demand.
markets=(spot); [[ "$ON_DEMAND_FALLBACK" == 1 ]] && markets+=(on-demand)
for market in "${markets[@]}"; do
  while read -r price type subnet; do
    [[ $market == spot ]] || price=
    echo "Launching $type ($market${price:+, \$$price/h}) in $subnet (${SUBNET_AZ[$subnet]})"
    if IID=$(launch "$market" "$type" "$subnet" 2>"$WORK/launch.err"); then
      MARKET=$market TYPE=$type SUBNET=$subnet PRICE=$price; break 2
    fi
    IID=; UNSURE=1; sed 's/^/  /' "$WORK/launch.err" >&2   # it may have launched anyway
  done < <(head -n "$MAX_ATTEMPTS" "$WORK/offers")
done
[[ -n "$IID" ]] || die "could not launch an instance (tried: ${markets[*]})"
echo "Instance: $IID ($TYPE, $MARKET, ${SUBNET_AZ[$SUBNET]})"

BOOTS='{}'   # boot times for the metrics history: {first: {ssh_s, kernel_s, login_possible_s, userspace_s}, second: {...}}
# add_boot <first|second> <seconds until SSH>, after its guest_checks. Never fails the test: missing times are null.
add_boot() {
  local new
  new=$(jq -c --arg boot "$1" --argjson ssh "$2" --rawfile log "$WORK/guest-$1.log" '
    def usec(name): [$log | scan("(?m)^METRIC \(name)=([0-9]+)$")[0] | tonumber][0] // null;
    usec("UserspaceTimestampMonotonic") as $u | usec("FinishTimestampMonotonic") as $f
    | usec("LoginPossibleTimestampMonotonic") as $r
    | .[$boot] = {ssh_s: $ssh,
        kernel_s: (if $u then $u / 1000 | round / 1000 else null end),
        login_possible_s: (if $r then $r / 1000 | round / 1000 else null end),
        userspace_s: (if $u and $f then ($f - $u) / 1000 | round / 1000 else null end)}' <<<"$BOOTS") && BOOTS=$new ||
    echo "could not record the $1 boot's times" >&2
}

write_result() {  # write_result <passed|failed|error> <detail>
  jq -n --arg image_id "$AMI" --arg instance_id "$IID" --arg instance_type "$TYPE" --arg market "$MARKET" \
    --arg spot_price "$PRICE" --arg subnet "$SUBNET" --arg az "${SUBNET_AZ[$SUBNET]}" \
    --arg result "$1" --arg detail "$2" --argjson seconds $((SECONDS - T_START)) --argjson boots "$BOOTS" \
    '{image_id: $image_id, instance_id: $instance_id, instance_type: $instance_type, market: $market,
      spot_price: (if $spot_price == "" then null else $spot_price end), subnet: $subnet, az: $az,
      result: $result, detail: $detail, seconds: $seconds, boots: $boots}' > "$RESULT_JSON"
  cat "$RESULT_JSON" >&2
}

save_console() {
  # Nitro keeps the latest 64 KiB of serial output; it can lag the guest by a few minutes.
  aws ec2 get-console-output --instance-id "$IID" --latest --output text --query Output \
    > "$CONSOLE_LOG" 2>/dev/null || echo "(no console output)" > "$CONSOLE_LOG"
}

# error <detail>: the test couldn't run (exit 2, AMI untouched)
error() {
  echo "SMOKE TEST ERROR: $*" >&2
  save_console; echo "--- console tail ---" >&2; tail -n 60 "$CONSOLE_LOG" >&2
  write_result error "$*"
  exit 2
}

# Tags the AMI failed and removes it and its snapshot. Only a candidate, checked now: it may have
# been promoted since the start of the run.
remove_failed() {
  local status attempt
  if [[ "$OBSERVE" == 1 ]]; then
    echo "$AMI is not tagged, deregistered or deleted (OBSERVE=1 or IPV6_ONLY=1)" >&2; return
  fi
  status=$(aws ec2 describe-images --image-ids "$AMI" --output text \
             --query "Images[0].Tags[?Key=='sal-ami:status'].Value|[0]") ||
    { echo "cannot read the status of $AMI; leaving it alone" >&2; CLEANUP_FAILED=1; return; }
  [[ "$status" == candidate ]] ||
    { echo "$AMI has sal-ami:status=$status, not candidate; leaving it alone" >&2; return; }
  aws ec2 create-tags --resources "$AMI" --tags Key=sal-ami:smoke-test,Value=failed || CLEANUP_FAILED=1
  if [[ "$KEEP_FAILED" == 1 ]]; then
    echo "KEEP_FAILED=1: keeping $AMI and $SNAP" >&2; return
  fi
  echo "Deregistering $AMI and deleting $SNAP" >&2
  aws ec2 deregister-image --image-id "$AMI" >/dev/null ||
    { echo "could not deregister $AMI" >&2; CLEANUP_FAILED=1; return; }
  # A snapshot can stay "in use" for a moment after its AMI is deregistered.
  for attempt in 1 2 3 4 5 6; do
    aws ec2 delete-snapshot --snapshot-id "$SNAP" && break
    if [[ $attempt -eq 6 ]]; then echo "could not delete $SNAP" >&2; CLEANUP_FAILED=1; break; fi
    sleep 10
  done
}

# failed <detail>: the image failed its checks (exit 1, AMI tagged failed and removed)
failed() {
  echo "SMOKE TEST FAILED: $*" >&2
  save_console; echo "--- console tail ---" >&2; tail -n 60 "$CONSOLE_LOG" >&2
  write_result failed "$*"
  set +e   # try every step; a failed one makes the exit status 3 (see cleanup)
  remove_failed
  exit 1
}

# --- SSH over the Instance Connect Endpoint ------------------------------------------------------

if [[ "$IPV6_ONLY" == 1 ]]; then
  # Older versions of the CLI look up only the instance's IPv4 address, so give them the address.
  for _ in 1 2 3 4 5 6; do   # EC2 may not know the new instance everywhere yet
    IPV6=$(aws ec2 describe-instances --instance-ids "$IID" --output text \
      --query 'Reservations[0].Instances[0].Ipv6Address') && [[ "$IPV6" == *:* ]] && break
    IPV6=; sleep 5
  done
  [[ -n "$IPV6" ]] || error "cannot find the IPv6 address of $IID"
  to="--private-ip-address $IPV6"
else to="--instance-id $IID"; fi
tunnel="aws ec2-instance-connect open-tunnel $to --max-tunnel-duration 3600"
[[ -n "${INSTANCE_CONNECT_ENDPOINT_ID:-}" ]] && tunnel+=" --instance-connect-endpoint-id $INSTANCE_CONNECT_ENDPOINT_ID"
# First boot: accept and pin the host key; later connections require the same key.
SSH_OPTS=(-i "$WORK/key" -o BatchMode=yes -o ConnectTimeout=30 -o LogLevel=ERROR
          -o ServerAliveInterval=5 -o ServerAliveCountMax=6 -o "ProxyCommand=$tunnel"
          -o HostKeyAlias="$IID" -o UserKnownHostsFile="$WORK/known_hosts" -o StrictHostKeyChecking=accept-new)
gssh() { local t=$1; shift; timeout "$t" ssh "${SSH_OPTS[@]}" "$TEST_USER@$IID" "$@"; }  # gssh <secs> <cmd...>

# Ends the test (error) if the instance went away, e.g. a Spot interruption. Returns 1 if that is unknown: the
# API call failed, for instance because EC2 doesn't know a new instance everywhere yet.
check_alive() {
  local out state reason
  out=$(aws ec2 describe-instances --instance-ids "$IID" --output text \
    --query 'Reservations[0].Instances[0].[State.Name,StateReason.Message]') || return 1
  read -r state reason <<<"$out"
  [[ "$state" == pending || "$state" == running ]] || error "instance is $state: $reason"
}

# wait_boot <previous boot id or "">: sets BOOT_ID to the new boot id. Not run in $(...): its
# failed/error calls must exit the script itself.
wait_boot() {
  local id start=$SECONDS asked=$SECONDS
  while (( SECONDS - start < TIMEOUT )); do
    check_alive || echo "cannot read the state of $IID; going on" >&2
    if id=$(gssh 60 cat /proc/sys/kernel/random/boot_id 2>"$WORK/ssh.err" </dev/null) && [[ -n "$id" ]]; then
      if [[ "$id" != "$1" ]]; then BOOT_ID=$id; return 0; fi
      # Still the previous boot. The reboot command may never have arrived (a lost connection, or a login
      # slower than its timeout). Ask again; harmless if a reboot is under way.
      if (( SECONDS - asked >= 60 )); then
        echo "still the previous boot after $((SECONDS - start))s: asking for the reboot again"
        gssh 60 sudo -n systemctl reboot </dev/null || true; asked=$SECONDS
      fi
    fi
    # The CLI refuses the tunnel command itself; another try won't help.
    if grep -q 'ParamValidation\|Unknown options' "$WORK/ssh.err"; then
      error "$(aws --version 2>&1) can't open the tunnel: $(grep -m1 'ParamValidation\|Unknown options' "$WORK/ssh.err")"
    fi
    grep -q 'REMOTE HOST IDENTIFICATION HAS CHANGED' "$WORK/ssh.err" && failed "SSH host key changed across reboot"
    sleep 5
  done
  # Not conclusive even after reboot: the image may not have come back, or the endpoint path may have
  # gone away. An unreachable test deletes nothing (principle 8); the AMI stays untested.
  [[ -n "$1" ]] && error "no SSH login within ${TIMEOUT}s after reboot (last error: $(tail -1 "$WORK/ssh.err")); see the console log"
  error "no SSH login within ${TIMEOUT}s (last error: $(tail -1 "$WORK/ssh.err")); check the security group, the Instance Connect Endpoint and the console log"
}

GUEST_ENV=$(printf '%s=%q ' SAL_USER "$TEST_USER" SAL_KERNEL "$TEST_KERNEL" \
  SAL_APT_HOST "$TEST_APT_HOST" SAL_INIT "$TEST_INIT" SAL_NO_MODULES "${TEST_NO_MODULES:-}" SAL_NO_PING "${TEST_NO_PING:-}" SAL_IPV6_ONLY "$IPV6_ONLY" SAL_FIRMWARE "${FIRMWARE[$TYPE]}")   # quoted for the guest's shell
guest_checks() {  # guest_checks <first|second>
  local rc=0
  gssh 900 "$GUEST_ENV" bash -s -- "$1" "$HOSTNAME_WANT" "$IID" "$ROOT_DEV" "$((VOLUME_SIZE * 1024 * 9 / 10))" "$AWS_REGION" \
    < "$ROOT_DIR/tests/guest-checks.sh" | tee "$WORK/guest-$1.log" || rc=${PIPESTATUS[0]}   # ssh's status: a tee that can't write is not a failed check
  [[ $rc -eq 0 ]] && return
  # Interrupted: not the image's fault. If that can't be ruled out, don't delete the image.
  check_alive || error "guest checks did not pass on $1 boot (rc=$rc), and the state of $IID is unknown"
  [[ $rc -eq 1 ]] && failed "guest checks failed on $1 boot"
  error "guest checks did not complete on $1 boot (ssh rc=$rc)"   # 124: timeout, 255: ssh
}

T0=$SECONDS
wait_boot ""; BOOT1=$BOOT_ID
SSH_S=$((SECONDS - T0))
echo "=== first boot: SSH up ${SSH_S}s after launch ($TYPE) ==="
guest_checks first
add_boot first "$SSH_S"

T0=$SECONDS
gssh 30 sudo -n systemctl reboot </dev/null || true
wait_boot "$BOOT1"; BOOT2=$BOOT_ID
SSH_S=$((SECONDS - T0))
echo "=== second boot: SSH up after ${SSH_S}s, host key unchanged ==="
guest_checks second
add_boot second "$SSH_S"

save_console
grep -aq 'Linux version' "$CONSOLE_LOG" || echo "note: no kernel output in the console log yet (it can lag)"
[[ "$OBSERVE" == 1 ]] || aws ec2 create-tags --resources "$AMI" --tags Key=sal-ami:smoke-test,Value=passed || {
  echo "could not tag $AMI passed" >&2; CLEANUP_FAILED=1; }
write_result passed "boots $BOOT1 -> $BOOT2"
echo "EC2 SMOKE TEST PASSED$([[ "$IPV6_ONLY" != 1 ]] || echo ", IPv6-only") ($AMI on $TYPE $MARKET, ${SUBNET_AZ[$SUBNET]})"
