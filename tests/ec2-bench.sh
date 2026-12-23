#!/bin/bash
# EC2 boot and size benchmark: launch each given AMI RUNS times on fresh On-Demand instances of one
# type, and report how long it takes until SSH works and until boot has finished, and how big it is.
# Unlike tests/ec2-smoke.sh it judges nothing and changes no AMI; any launchable AMI will do.
#
#  - Memory is read MEMORY_AFTER seconds after the first boot has finished, before the reboot. "Used" is
#    MemTotal - MemAvailable: what a new program could not get without swapping.
#  - Every run is a first boot of a new instance: a volume loads its blocks from the snapshot on first
#    use, so a reboot would measure something else. Runs are interleaved (every image once, then every
#    image again, ...) and at most PARALLEL are in progress at a time.
#    The first few launches of an AMI nobody launched recently are slower still, and get faster with
#    every launch: compare images with a similar launch history, or repeat the session.
#  - Burstable types run with unlimited CPU credits (AWS's default for T3 and T4g), unlike the smoke test.
#    With standard credits they start without any, and some boots (not all) get throttled to the baseline,
#    which can make them several times slower. "CPU steal" shows it. The surplus costs a fraction of a cent.
#  - Same subnet for all runs, one instance type per architecture, gp3 root volume at the AMI's own size.
#  - Times start just before the run-instances call, on this machine's clock:
#      running        first describe-instances answer with state "running" (polled about once a second)
#      kernel start   the guest's /proc/uptime, mapped to this machine's clock (error: network latency)
#      SSH ready      end of the first successful SSH login that ran a command. A new attempt starts
#                     every second, also while earlier ones hang (up to 5), so the resolution is about
#                     1 s; each attempt itself takes 1-2 s (AWS CLI start, tunnel, SSH handshake).
#      sshd started   when ssh.service became active, mapped like kernel start. From then on a login works
#                     if the key is already there; see key mode "script".
#      boot finished  systemd's FinishTimestamp (no startup jobs left, so including cloud-init), mapped
#                     like kernel start
#  - Then (unless REBOOT=0) the guest reboots, and the same is measured from the "systemctl reboot" call:
#    until the new kernel starts (shutdown, firmware, GRUB), until SSH works with a new boot id, and until
#    boot has finished. systemd-analyze blame and critical-chain of both boots, failed units, the end of the first
#    boot's journal are in the JSON (.raw[].diagnostics), to see what a slow one waited for.
#  - Network, SSH and tags as in tests/ec2-smoke.sh: private address only, an EC2 Instance Connect
#    Endpoint, a throwaway key, sal-ami:role=smoke-test. Each run's instance is terminated when it is
#    done; on exit, failure and INT/TERM every instance tagged with this session's sal-ami:bench-run is.
#    CI's hourly sweep (tests/ec2-smoke-sweep.sh) terminates any left older than 90 minutes.
#
# Usage: tests/ec2-bench.sh <label>,<image>[,<user>[,<key mode>]]...
#   image:    an AMI id, or the name of an SSM parameter that holds one
#   user:     login user (default ubuntu; Debian's AMIs use admin)
#   key mode: how the login key gets in:
#             user-data  (default) cloud-config, needs cloud-init
#             script     a shell script as user-data, for images without cloud-init (ubuntu-nano). Images may
#                        run it after sshd has started, so SSH ready can be later than with an EC2 key pair.
#             eic        EC2 Instance Connect's send-ssh-public-key, no user-data; needs ec2-instance-connect
#                        in the image
# Example: RUNS=5 tests/ec2-bench.sh sal-ami,/sal-ami/ubuntu/noble/amd64/latest debian,ami-0123,admin
# Output: $BENCH_OUT/<run id>.json (every raw run and the summary) and <run id>.md (tables, also printed);
#         for a failed run also its console log, <run id>-run-<run>-<image index>.console.log.
# Exit: 0; 1 if a run failed (it is in the JSON, not in the summary); 2 if nothing could be measured;
#       3 if an instance may still be running.
# Env:    AWS_REGION, SUBNET_IDS (the first one whose AZ offers every instance type is used),
#         SECURITY_GROUP_IDS, INSTANCE_CONNECT_ENDPOINT_ID (all as for tests/ec2-smoke.sh),
#         optional: RUNS (3), REBOOT (1), MEMORY_AFTER (60; 0: skip), PARALLEL
#         (3, at most 4), TIMEOUT (seconds until SSH, 300),
#         INSTANCE_TYPE_AMD64 (t3.micro), INSTANCE_TYPE_ARM64 (t4g.micro), CPU_CREDITS (unlimited, or
#         standard; burstable types only), BENCH_OUT (out/bench).
set -euo pipefail
export LC_ALL=C AWS_PAGER=""      # LC_ALL: $EPOCHREALTIME with a decimal point

die() { echo "$*" >&2; exit 2; }
[[ $# -gt 0 ]] || die "usage: $0 <label>,<ami-id|ssm-parameter>[,<user>[,user-data|script|eic]]..."
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${AWS_REGION:?set AWS_REGION}"
SUBNET_IDS=${SUBNET_IDS:-${SUBNET_ID:-}}
: "${SUBNET_IDS:?set SUBNET_IDS}"
: "${SECURITY_GROUP_IDS:?set SECURITY_GROUP_IDS}"
: "${INSTANCE_CONNECT_ENDPOINT_ID:?set INSTANCE_CONNECT_ENDPOINT_ID}"
RUNS=${RUNS:-3}
REBOOT=${REBOOT:-1}
MEMORY_AFTER=${MEMORY_AFTER:-60}
PARALLEL=${PARALLEL:-3}
TIMEOUT=${TIMEOUT:-300}
CPU_CREDITS=${CPU_CREDITS:-unlimited}
BENCH_OUT=${BENCH_OUT:-$ROOT_DIR/out/bench}
MAX_OPEN=5    # SSH attempts per run; PARALLEL is at most 4: an Instance Connect Endpoint takes 20 connections
[[ "$RUNS" =~ ^[1-9][0-9]*$ && "$PARALLEL" =~ ^[1-4]$ ]] || die "RUNS must be >= 1 and PARALLEL 1-4"
read -ra SUBNETS <<<"${SUBNET_IDS//,/ }"
read -ra SGS <<<"${SECURITY_GROUP_IDS//,/ }"
mkdir -p "$BENCH_OUT" && [[ -w "$BENCH_OUT" ]] || die "cannot write to $BENCH_OUT; set BENCH_OUT"

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
WORK=$(mktemp -d); LAUNCHED=; COMPLETE=; DONE=
# Terminates every live instance of this session. If a launch may have been cut off or its response
# lost, EC2 may not list the instance yet, so then look again a few times.
cleanup() {
  local rc=$? attempts=1 delay=5 ids i failed=
  [[ -n "$DONE" ]] && return
  DONE=1
  trap '' INT TERM
  set +e
  for i in $(jobs -p); do kill -- "-$i" 2>/dev/null; done   # set -m: each worker is a process group
  if [[ -n "$LAUNCHED" ]]; then
    [[ -z "$COMPLETE" || -e "$WORK/unsure" ]] && attempts=4
    for ((i = 1; i <= attempts; i++)); do
      failed=
      if ids=$(aws ec2 describe-instances --output text --query 'Reservations[].Instances[].InstanceId' \
                 --filters "Name=tag:sal-ami:bench-run,Values=$RUN_ID" \
                           "Name=instance-state-name,Values=pending,running,stopping,stopped"); then
        for id in $ids; do
          echo "Terminating $id" >&2
          aws ec2 terminate-instances --instance-ids "$id" --output text \
            --query 'TerminatingInstances[0].CurrentState.Name' >&2 || failed=1
        done
      else
        failed=1
      fi
      (( i < attempts )) && { sleep "$delay"; delay=$((delay * 2)); }
    done
  fi
  rm -rf "$WORK"
  if [[ -n "$failed" ]]; then
    echo "CLEANUP INCOMPLETE: instances tagged sal-ami:bench-run=$RUN_ID may still run" >&2
    exit 3
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Resolve the images -------------------------------------------------------------------------

declare -A TYPE_OF=([x86_64]=${INSTANCE_TYPE_AMD64:-t3.micro} [arm64]=${INSTANCE_TYPE_ARM64:-t4g.micro})
N=0
for entry in "$@"; do
  IFS=, read -r label source user mode extra <<<"$entry"
  user=${user:-ubuntu} mode=${mode:-user-data}
  [[ "$label" =~ ^[A-Za-z0-9._-]+$ && -n "$source" && -z "$extra" ]] || die "bad image argument: $entry"
  [[ "$mode" =~ ^(user-data|script|eic)$ ]] || die "bad key mode in $entry"
  ami=$source
  [[ "$source" == ami-* ]] || ami=$(aws ssm get-parameter --name "$source" --query Parameter.Value --output text) ||
    die "cannot read SSM parameter $source"
  image=$(aws ec2 describe-images --image-ids "$ami" --output json --query 'Images[0]') || die "cannot describe $ami"
  arch=$(jq -r .Architecture <<<"$image")
  [[ -n "${TYPE_OF[$arch]:-}" ]] || die "$ami is $arch"
  snap=$(jq -r '.RootDeviceName as $r | .BlockDeviceMappings[] | select(.DeviceName == $r) | .Ebs.SnapshotId' <<<"$image")
  # The volume can't be smaller than the snapshot. Its full size (allocated blocks) is what a copy
  # would store. The block list is a second source for it; EBS refuses that for public snapshots.
  s=$(aws ec2 describe-snapshots --snapshot-ids "$snap" --output json --query 'Snapshots[0]' 2>/dev/null) || s='{}'
  blocks=$(aws ebs list-snapshot-blocks --snapshot-id "$snap" --output json 2>/dev/null |
    jq -s 'if length > 0 then ([.[].Blocks | length] | add) * .[0].BlockSize else null end') || blocks=null
  jq -n --argjson image "$image" --argjson s "$s" --argjson blocks "$blocks" --arg label "$label" \
    --arg source "$source" --arg user "$user" --arg mode "$mode" --arg type "${TYPE_OF[$arch]}" \
    '$image | .RootDeviceName as $r | {label: $label, source: $source, image_id: .ImageId, name: .Name,
      created: .CreationDate, arch: .Architecture, instance_type: $type, user: $user, key_mode: $mode,
      root_device: $r, volume_gib: (.BlockDeviceMappings[] | select(.DeviceName == $r) | .Ebs.VolumeSize),
      min_volume_gib: $s.VolumeSize, snapshot_full_bytes: $s.FullSnapshotSizeInBytes,
      snapshot_block_bytes: $blocks}' > "$WORK/image-$N.json"
  echo "$label: $ami ($arch, $(jq -r .Name <<<"$image"))"
  N=$((N + 1))
done
read -ra TYPES <<<"$(jq -r .instance_type "$WORK"/image-*.json | sort -u | tr '\n' ' ')"

SUBNET=
for s in "${SUBNETS[@]}"; do
  # shellcheck disable=SC2016  # JMESPath literal backticks
  read -r AZ V6 < <(aws ec2 describe-subnets --subnet-ids "$s" --output text --query \
    'Subnets[0].[AvailabilityZone,length(Ipv6CidrBlockAssociationSet[?Ipv6CidrBlockState.State==`associated`])]')
  n=$(aws ec2 describe-instance-type-offerings --location-type availability-zone --output text \
    --filters "Name=location,Values=$AZ" "Name=instance-type,Values=$(IFS=,; echo "${TYPES[*]}")" \
    --query 'length(InstanceTypeOfferings)')
  if [[ "$n" -eq ${#TYPES[@]} ]]; then SUBNET=$s; break; fi
done
[[ -n "$SUBNET" ]] || die "no given subnet offers ${TYPES[*]}"
EICE_DNS=$(aws ec2 describe-instance-connect-endpoints --output text \
  --instance-connect-endpoint-ids "$INSTANCE_CONNECT_ENDPOINT_ID" --query 'InstanceConnectEndpoints[0].DnsName')

ssh-keygen -q -t ed25519 -N '' -f "$WORK/key" -C sal-ami-bench
printf '#cloud-config\nssh_authorized_keys:\n  - %s\n' "$(cat "$WORK/key.pub")" > "$WORK/user-data"
# With the login user as @USER@ (filled in per image).
cat > "$WORK/user-data.script" <<EOF
#!/bin/sh -e
install -d -m 700 -o @USER@ -g @USER@ ~@USER@/.ssh
echo '$(cat "$WORK/key.pub")' > ~@USER@/.ssh/authorized_keys
chown @USER@:@USER@ ~@USER@/.ssh/authorized_keys
chmod 600 ~@USER@/.ssh/authorized_keys
EOF

# Runs in the guest: "key value" lines. The first one is timestamped on arrival (see bench_one).
# Works without cloud-init (cloud_init_s is then missing).
cat > "$WORK/guest.sh" <<'EOF'
read -r up _ < /proc/uptime; echo "uptime_s $up"
echo "system_state $(timeout 300 systemctl is-system-running --wait 2>&1 | tail -1)"
if command -v cloud-init >/dev/null; then
  timeout 300 cloud-init status --wait >/dev/null 2>&1
  echo "cloud_init_s $(cloud-init analyze show 2>/dev/null | awk '/^Total Time:/ {t = $3} END {print t}')"
fi
# Microseconds since the kernel started; what systemd-analyze time computes its numbers from.
systemctl show -p InitRDTimestampMonotonic -p UserspaceTimestampMonotonic -p FinishTimestampMonotonic \
  -p FirmwareTimestampMonotonic -p LoaderTimestampMonotonic | sed 's/=/ /'
echo "sshd_us $(systemctl show -p ActiveEnterTimestampMonotonic --value ssh.service)"
echo "systemd_analyze $(systemd-analyze time 2>&1 | head -1)"
# Whole boot so far, all CPUs. steal: time the hypervisor withheld (e.g. no CPU credits left).
awk -v hz="$(getconf CLK_TCK)" '/^cpu / {print "cpu_busy_s", ($2+$3+$4+$7+$8)/hz; print "cpu_steal_s", $9/hz}' /proc/stat
disk=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" | head -1)
awk '{print "disk_read_bytes", $3 * 512}' "/sys/block/$disk/stat"
df -B1 --output=size,used / | awk 'NR == 2 {print "root_size_bytes", $1; print "root_used_bytes", $2}'
# shellcheck disable=SC2016
echo "packages $(dpkg-query -W -f '${db:Status-Status}\n' | grep -c '^installed$')"
echo "snaps $(ls -d /snap/*/current 2>/dev/null | wc -l)"
echo "kernel $(uname -r)"
echo "boot_id $(cat /proc/sys/kernel/random/boot_id)"
echo "guest_done 1"
EOF
# Waits until <seconds> after the end of the boot, then prints meminfo as "key value" in bytes.
cat > "$WORK/memory.sh" <<'EOF'
read -r up _ < /proc/uptime
end=$(systemctl show -p FinishTimestampMonotonic --value)
wait=$(( $1 + end / 1000000 - ${up%.*} ))
[[ $wait -le 0 ]] || sleep "$wait"
awk '/ kB$/ {sub(":", "", $1); print $1, $2 * 1024}' /proc/meminfo
EOF
cat > "$WORK/diagnostics.sh" <<'EOF'
echo "== blame"; systemd-analyze blame --no-pager | head -25
echo "== critical-chain"; systemd-analyze critical-chain --no-pager
echo "== failed units"
for u in $(systemctl --failed --plain --no-legend | awk '{print $1}'); do
  echo "$u"; sudo -n journalctl -b -u "$u" -n 20 -o short-precise --no-pager
done
if sudo -n journalctl -b -1 -n 1 >/dev/null 2>&1; then
  echo "== end of the previous boot's journal"; sudo -n journalctl -b -1 -n 80 -o short-precise --no-pager
fi
EOF

# --- One run --------------------------------------------------------------------------------------

now() { printf %s "$EPOCHREALTIME"; }

ssh_guest() {  # ssh_guest <dir> <ip> <user> <cmd...>
  local d=$1 ip=$2 user=$3; shift 3
  # The endpoint's DNS name and the private address spare the CLI two API calls per connection.
  ssh -i "$WORK/key" -o IdentitiesOnly=yes -o IdentityAgent=none -F none -o BatchMode=yes -o ConnectTimeout=4 \
    -o LogLevel=ERROR -o ServerAliveInterval=5 -o ServerAliveCountMax=6 \
    -o UserKnownHostsFile="$d/known_hosts" -o StrictHostKeyChecking=accept-new -o HostKeyAlias=bench \
    -o "ProxyCommand=aws ec2-instance-connect open-tunnel --private-ip-address $ip --max-tunnel-duration 900 --instance-connect-endpoint-id $INSTANCE_CONNECT_ENDPOINT_ID --instance-connect-endpoint-dns-name $EICE_DNS" \
    "$user@$ip" "$@"
}

# attempt <dir> <ip> <user> <n> <old boot id or "">: one SSH login; <dir>/attempts gets "start end result".
attempt() {
  local d=$1 start end msg=ok id
  start=$(now)
  id=$(ssh_guest "$d" "$2" "$3" cat /proc/sys/kernel/random/boot_id </dev/null 2>"$d/err.$4") ||
    msg=$(grep -v '^$' "$d/err.$4" | tail -1 | tr '\t\r' '  ')
  end=$(now)
  [[ "$msg" == ok && "$id" == "$5" ]] && msg="still the old boot"
  printf '%s\t%s\t%s\n' "$start" "$end" "${msg:-no answer}" >> "$d/attempts"
  [[ "$msg" != ok ]] || touch "$d/up"
}

# Watches for state "running"; in eic mode, then offers the key every 20 s (it is valid for 60 s).
watch_state() {  # watch_state <dir> <instance id> <user> <mode>
  local d=$1 state
  until [[ -e "$d/running" || -e "$d/stop" ]]; do
    state=$(aws ec2 describe-instances --instance-ids "$2" --output text \
      --query 'Reservations[0].Instances[0].State.Name' 2>/dev/null) || state=
    if [[ "$state" == running ]]; then now > "$d/running"; else sleep 0.3; fi
  done
  while [[ "$4" == eic && ! -e "$d/up" && ! -e "$d/stop" ]]; do
    aws ec2-instance-connect send-ssh-public-key --instance-id "$2" --instance-os-user "$3" \
      --ssh-public-key "file://$WORK/key.pub" >/dev/null 2>>"$d/eic.err" || true
    for _ in {1..20}; do [[ -e "$d/up" || -e "$d/stop" ]] || sleep 1; done
  done
}

# wait_ssh <dir> <ip> <user> <old boot id or "">: starts an attempt every second until one succeeds.
wait_ssh() {
  local d=$1 n=0 p open pids=() start=$SECONDS
  while [[ ! -e "$d/up" ]]; do
    if (( SECONDS - start > TIMEOUT )); then
      echo "no SSH login within ${TIMEOUT}s (last: $(tail -1 "$d/attempts" | cut -f3))" > "$d/error"; return 1
    fi
    # At most MAX_OPEN attempts at a time: an attempt that gets no SSH banner gives up after 4 s, but one
    # that does waits for its login, and a pile of those would slow down the boot being measured.
    open=0; for p in "${pids[@]}"; do kill -0 "$p" 2>/dev/null && open=$((open + 1)); done
    if (( open < MAX_OPEN )); then n=$((n + 1)); attempt "$d" "$2" "$3" "$n" "$4" & pids+=($!); fi
    sleep 1
  done
}

read_guest() {  # read_guest <dir> <ip> <user>: waits for the boot to finish; <dir>/guest and diagnostics
  local d=$1
  ssh_guest "$d" "$2" "$3" timeout 700 bash -s < "$WORK/guest.sh" 2>"$d/error" |
    while IFS= read -r line; do echo "$EPOCHREALTIME $line"; done > "$d/guest"
  grep -q ' guest_done 1$' "$d/guest" || { echo "guest script did not finish" >> "$d/error"; return 1; }
  ssh_guest "$d" "$2" "$3" bash -s < "$WORK/diagnostics.sh" > "$d/diagnostics" 2>&1
  return 0
}

# bench_one <image index> <run>: writes <dir>/{t0,instance,running,attempts,guest}; returns 1 with
# the reason in <dir>/error if the run failed. The reboot has the same files in <dir>/reboot.
bench_one() {
  local d="$WORK/run-$2-$1" img="$WORK/image-$1.json" label ami type user mode rootdev nic bdm tags iid ip args=()
  read -r label ami type user mode rootdev < <(jq -r '[.label, .image_id, .instance_type, .user, .key_mode, .root_device] | @tsv' "$img")
  nic=$(jq -cn --arg s "$SUBNET" --argjson v6 "$V6" \
    '[{DeviceIndex: 0, SubnetId: $s, Groups: $ARGS.positional, AssociatePublicIpAddress: false}
      + (if $v6 > 0 then {Ipv6AddressCount: 1} else {} end)]' --args "${SGS[@]}")
  bdm=$(jq -cn --arg d "$rootdev" '[{DeviceName: $d, Ebs: {VolumeType: "gp3", DeleteOnTermination: true}}]')
  tags=$(jq -cn --arg name "sal-ami-bench-$label-$2" --arg run "$RUN_ID" \
    '[{Key: "Name", Value: $name}, {Key: "sal-ami:role", Value: "smoke-test"}, {Key: "sal-ami:bench-run", Value: $run}]
     | [{ResourceType: "instance", Tags: .}, {ResourceType: "volume", Tags: .}]')
  case "$mode" in
    user-data) args+=(--user-data "file://$WORK/user-data") ;;
    script) sed "s/@USER@/$user/g" "$WORK/user-data.script" > "$d/user-data"; args+=(--user-data "file://$d/user-data") ;;
  esac
  [[ "$type" == t* ]] && args+=(--credit-specification "CpuCredits=$CPU_CREDITS")
  now > "$d/t0"
  if ! aws ec2 run-instances --output text --query 'Instances[0].[InstanceId,PrivateIpAddress]' \
      --image-id "$ami" --instance-type "$type" --count 1 --network-interfaces "$nic" --block-device-mappings "$bdm" \
      --metadata-options HttpTokens=required,HttpEndpoint=enabled --instance-initiated-shutdown-behavior terminate \
      --tag-specifications "$tags" "${args[@]}" > "$d/instance" 2>"$d/error" </dev/null; then
    touch "$WORK/unsure"; return 1        # it may have launched anyway; cleanup looks by tag
  fi
  read -r iid ip < "$d/instance"
  watch_state "$d" "$iid" "$user" "$mode" &
  wait_ssh "$d" "$ip" "$user" "" || return 1
  read_guest "$d" "$ip" "$user" || return 1
  if [[ "$MEMORY_AFTER" -gt 0 ]] &&
     ! ssh_guest "$d" "$ip" "$user" bash -s "$MEMORY_AFTER" < "$WORK/memory.sh" > "$d/memory" 2>"$d/error"; then
    echo "memory measurement failed" >> "$d/error"; return 1
  fi
  rm -f "$d/error"
  [[ "$REBOOT" == 1 ]] || return 0

  local r="$d/reboot"
  mkdir "$r"; cp "$d/known_hosts" "$r/"      # the host key must stay the same
  touch "$r/running"
  now > "$r/t0"
  ssh_guest "$d" "$ip" "$user" sudo -n systemctl reboot </dev/null >/dev/null 2>&1
  watch_state "$r" "$iid" "$user" "$mode" &
  wait_ssh "$r" "$ip" "$user" "$(awk '$2 == "boot_id" {print $3}' "$d/guest")" || return 1
  read_guest "$r" "$ip" "$user" || return 1
  rm -f "$r/error"
}

worker() {  # worker <image index> <run> <order>
  local d="$WORK/run-$2-$1" iid=
  trap - EXIT INT TERM
  set +e
  mkdir "$d"
  bench_one "$1" "$2"
  touch "$d/stop"; [[ -d "$d/reboot" ]] && touch "$d/reboot/stop"
  read -r iid _ < "$d/instance"
  [[ -n "$iid" && -n "$(cat "$d/error" "$d/reboot/error" 2>/dev/null)" ]] && aws ec2 get-console-output --instance-id "$iid" --latest --output text \
    --query Output > "$BENCH_OUT/$RUN_ID-run-$2-$1.console.log"
  [[ -n "$iid" ]] && { aws ec2 terminate-instances --instance-ids "$iid" >/dev/null || touch "$WORK/unsure"; }
  wait
  mkdir -p "$d/reboot"
  touch "$d/memory" "$d"/{,reboot/}{attempts,guest,running,t0,diagnostics}
  jq -n --slurpfile img "$WORK/image-$1.json" --argjson index "$1" --argjson run "$2" --argjson order "$3" \
    --arg iid "$iid" --rawfile t0 "$d/t0" --rawfile running "$d/running" --rawfile attempts "$d/attempts" \
    --rawfile guest "$d/guest" --rawfile diag "$d/diagnostics" --arg error "$(cat "$d/error" 2>/dev/null)" \
    --rawfile memory "$d/memory" --rawfile rt0 "$d/reboot/t0" --rawfile rattempts "$d/reboot/attempts" --rawfile rguest "$d/reboot/guest" \
    --rawfile rdiag "$d/reboot/diagnostics" --arg rerror "$(cat "$d/reboot/error" 2>/dev/null)" '
    def round3: . * 1000 | round / 1000;
    def num: tonumber? // null;
    # The measurements of one boot, with times relative to $t0.
    def boot($t0; $attempts; $guest):
      [$attempts | split("\n")[] | select(. != "") | split("\t")
         | {start_s: (.[0] | tonumber - $t0 | round3), end_s: (.[1] | tonumber - $t0 | round3), result: .[2]}]
        | sort_by(.start_s) as $att
      | [$guest | split("\n")[] | capture("^(?<t>[0-9.]+) (?<k>[^ ]+) (?<v>.*)$")] as $lines
      | ($lines | map({key: .k, value: .v}) | from_entries) as $g
      | ($lines | map(select(.k == "uptime_s")) | if length > 0 then (.[0].t | tonumber) - (.[0].v | tonumber) - $t0 else null end) as $kernel
      | (($g.InitRDTimestampMonotonic | num) // 0 | . / 1e6) as $initrd
      | ($g.UserspaceTimestampMonotonic | num) as $user | ($g.FinishTimestampMonotonic | num) as $finish
      | {kernel_start_s: ($kernel | if . then round3 else null end),
         ssh_ready_s: ([$att[] | select(.result == "ok") | .end_s] | min),
         sshd_started_s: (($g.sshd_us | num) as $sshd | if $kernel and $sshd and $sshd > 0 then $kernel + $sshd / 1e6 | round3 else null end),
         boot_finished_s: (if $kernel and $finish then $kernel + $finish / 1e6 | round3 else null end),
         guest: (if $g.guest_done then {
           kernel_s: (if $initrd > 0 then $initrd else $user / 1e6 end | round3),
           initrd_s: (if $initrd > 0 then $user / 1e6 - $initrd | round3 else null end),
           userspace_s: (($finish - $user) / 1e6 | round3), total_s: ($finish / 1e6 | round3),
           systemd_analyze: $g.systemd_analyze, system_state: $g.system_state, cloud_init_s: ($g.cloud_init_s | num),
           cpu_busy_s: ($g.cpu_busy_s | num), cpu_steal_s: ($g.cpu_steal_s | num), disk_read_bytes: ($g.disk_read_bytes | num),
           root_size_bytes: ($g.root_size_bytes | num), root_used_bytes: ($g.root_used_bytes | num),
           packages: ($g.packages | num), snaps: ($g.snaps | num), kernel: $g.kernel} else null end),
         ssh_attempts: $att};
    ($t0 | num) as $t0
    | {label: $img[0].label, image_index: $index, image_id: $img[0].image_id, instance_type: $img[0].instance_type,
       run: $run, order: $order, instance_id: (if $iid == "" then null else $iid end), launched_at: ($t0 | floor | todate),
       error: (if $error == "" then null else ($error | ltrimstr("\n")) end),
       running_s: ($running | num | if . then . - $t0 | round3 else null end)}
      + boot($t0; $attempts; $guest)
      + {memory: ($memory | if . == "" then null else
           [split("\n")[] | select(. != "") | split(" ") | {key: .[0], value: (.[1] | tonumber)}] | from_entries
           | {total_bytes: .MemTotal, available_bytes: .MemAvailable, used_bytes: (.MemTotal - .MemAvailable), meminfo: .} end)}
      + {reboot: (if $rt0 == "" then null else
           {error: (if $rerror == "" then null else ($rerror | ltrimstr("\n")) end)} + boot($rt0 | tonumber; $rattempts; $rguest) end),
         diagnostics: {first_boot: $diag, second_boot: $rdiag}}' > "$d/result.json" || return 1
  jq -r '"[\(.order)] \(.label) run \(.run) \(.instance_id): " + if .error then "FAILED: \(.error)" else
    "running \(.running_s)s, kernel \(.kernel_start_s)s, SSH \(.ssh_ready_s)s, boot finished \(.boot_finished_s)s, \(.guest.system_state), steal \(.guest.cpu_steal_s)s"
    + (.reboot | if . == null then "" elif .error then "; REBOOT FAILED: \(.error)" else
       "; reboot: kernel \(.kernel_start_s)s, SSH \(.ssh_ready_s)s, finished \(.boot_finished_s)s, steal \(.guest.cpu_steal_s)s" end) end' "$d/result.json"
}

# --- All runs, interleaved ------------------------------------------------------------------------

echo "Bench run $RUN_ID: $N images x $RUNS runs, ${TYPES[*]} in $AZ, $PARALLEL at a time"
LAUNCHED=1 order=0
set -m      # each worker gets its own process group, so cleanup can stop it with its children
for ((run = 1; run <= RUNS; run++)); do
  for ((i = 0; i < N; i++)); do
    while [[ $(jobs -pr | wc -l) -ge $PARALLEL ]]; do wait -n || true; done
    order=$((order + 1))
    worker "$i" "$run" "$order" &
  done
done
while [[ -n $(jobs -pr) ]]; do wait -n || true; done
COMPLETE=1

# --- Summary --------------------------------------------------------------------------------------

compgen -G "$WORK/run-*/result.json" >/dev/null || die "no run produced a result"
jq -n --slurpfile images <(cat $(seq -f "$WORK/image-%g.json" 0 $((N - 1)))) --slurpfile runs <(cat "$WORK"/run-*/result.json) \
  --arg id "$RUN_ID" --arg region "$AWS_REGION" --arg az "$AZ" --arg credits "$CPU_CREDITS" --argjson n "$RUNS" --argjson mem "$MEMORY_AFTER" --argjson par "$PARALLEL" '
  def stat: map(select(. != null)) | sort | length as $l | if $l == 0 then null else
    {median: (if $l % 2 == 1 then .[($l - 1) / 2] else (.[$l / 2 - 1] + .[$l / 2]) / 2 end), min: .[0], max: .[-1], n: $l} end;
  ($runs | sort_by(.order)) as $runs
  | {run_id: $id, region: $region, az: $az, cpu_credits: $credits, runs_per_image: $n, parallel: $par,
     ssh_ready_resolution_s: 1, memory_after_s: $mem, images: $images,
     summary: [range($images | length) as $i | [$runs[] | select(.image_index == $i)] as $all
       | [$all[] | select(.error == null)] as $ok
       | [$ok[].reboot | select(. != null and .error == null)] as $re
       | $images[$i] + {runs: $n, failed: ($n - ($ok | length)),
         running_s: [$ok[].running_s] | stat, kernel_start_s: [$ok[].kernel_start_s] | stat,
         sshd_started_s: [$ok[].sshd_started_s] | stat,
         ssh_ready_s: [$ok[].ssh_ready_s] | stat, boot_finished_s: [$ok[].boot_finished_s] | stat,
         memory: {total_bytes: [$ok[].memory.total_bytes] | stat, available_bytes: [$ok[].memory.available_bytes] | stat,
           used_bytes: [$ok[].memory.used_bytes] | stat}}
       + (["kernel_s", "initrd_s", "userspace_s", "total_s", "cloud_init_s", "cpu_busy_s", "cpu_steal_s",
           "disk_read_bytes", "root_size_bytes", "root_used_bytes", "packages", "snaps"]
          | map(. as $k | {key: $k, value: ([$ok[].guest[$k]] | stat)}) | from_entries)
       + {reboot: {runs: ($re | length), failed: ([$ok[].reboot.error | select(. != null)] | length),
            kernel_start_s: [$re[].kernel_start_s] | stat, ssh_ready_s: [$re[].ssh_ready_s] | stat,
            boot_finished_s: [$re[].boot_finished_s] | stat, userspace_s: [$re[].guest.userspace_s] | stat,
            cpu_steal_s: [$re[].guest.cpu_steal_s] | stat}}
       + {kernels: ([$ok[].guest.kernel] | unique), system_states: ([$ok[].guest.system_state] | unique)}],
     raw: $runs}' > "$BENCH_OUT/$RUN_ID.json"

jq -r '
  def f1: if . == null then "-" else . * 10 | round | tostring | if length == 1 then "0" + . else . end | "\(.[:-1]).\(.[-1:])" end;
  def s: if . == null then "-" else "\(.median | f1) (\(.min | f1)-\(.max | f1))" end;
  def mib: if . == null then "-" else . / 1048576 | round | tostring end;
  def ms: if . == null then "-" else "\(.median | mib) (\(.min | mib)-\(.max | mib))" end;
  . as $b | [.summary[] | .instance_type] | unique[] as $t | [$b.summary[] | select(.instance_type == $t)] as $rows
  | "### \($t) (\($rows[0].arch)), \($b.az), \($b.cpu_credits) CPU credits, run \($b.run_id)", "",
    "Seconds from the run-instances call, median (min-max):", "",
    "| Image | Runs | Running | Kernel start | sshd started | SSH ready | Boot finished |", "|---|---|---|---|---|---|---|",
    ($rows[] | "| \(.label) | \(.runs - .failed)/\(.runs) | \(.running_s | s) | \(.kernel_start_s | s) | \(.sshd_started_s | s) | \(.ssh_ready_s | s) | \(.boot_finished_s | s) |"), "",
    "Inside the guest, seconds, median (min-max):", "",
    "| Image | Kernel | Initrd | Userspace | cloud-init total | CPU busy | CPU steal |", "|---|---|---|---|---|---|---|",
    ($rows[] | "| \(.label) | \(.kernel_s | s) | \(.initrd_s | s) | \(.userspace_s | s) | \(.cloud_init_s | s) | \(.cpu_busy_s | s) | \(.cpu_steal_s | s) |"), "",
    (if any($rows[]; .reboot.runs > 0) then
    "Reboot, seconds from the systemctl reboot call, median (min-max); userspace and steal are of the second boot:", "",
    "| Image | Runs | Kernel start | SSH ready | Boot finished | Userspace | CPU steal |", "|---|---|---|---|---|---|---|",
    ($rows[] | .label as $l | .reboot | "| \($l) | \(.runs)/\(.runs + .failed) | \(.kernel_start_s | s) | \(.ssh_ready_s | s) | \(.boot_finished_s | s) | \(.userspace_s | s) | \(.cpu_steal_s | s) |"), "" else empty end),
    (if any($rows[]; .memory.used_bytes) then
    "Memory \($b.memory_after_s) s after boot, MiB, median (min-max):", "",
    "| Image | Used | Available | Total |", "|---|---|---|---|",
    ($rows[] | "| \(.label) | \(.memory.used_bytes | ms) | \(.memory.available_bytes | ms) | \(.memory.total_bytes.median | mib) |"), "" else empty end),
    "Size (medians):", "",
    "| Image | AMI | Volume (min) GiB | Root used MiB | Root fs MiB | Packages | Snaps | Read at boot MiB | Full snapshot MiB | Kernel |", "|---|---|---|---|---|---|---|---|---|---|",
    ($rows[] | "| \(.label) | \(.image_id) | \(.volume_gib) (\(.min_volume_gib // "-")) | \(.root_used_bytes.median | mib) | \(.root_size_bytes.median | mib) | \(.packages.median // "-") | \(.snaps.median // "-") | \(.disk_read_bytes.median | mib) | \(.snapshot_block_bytes // .snapshot_full_bytes | mib) | \(.kernels | join(", ")) |"), ""
' "$BENCH_OUT/$RUN_ID.json" | tee "$BENCH_OUT/$RUN_ID.md"
echo "SSH-ready resolution: about 1 s (one attempt started per second). Raw data: $BENCH_OUT/$RUN_ID.json"
failed=$(jq '[.summary[] | .failed + .reboot.failed] | add' "$BENCH_OUT/$RUN_ID.json")
if [[ "$failed" -gt 0 ]]; then echo "$failed run(s) failed; see the JSON" >&2; exit 1; fi
