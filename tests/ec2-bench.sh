#!/bin/bash
# EC2 boot and size benchmark: launch each given AMI RUNS times on fresh On-Demand instances of one
# type, and report how long it takes until SSH works and until boot has finished, and how big it is.
# Unlike tests/ec2-smoke.sh it judges nothing and changes no AMI; any launchable AMI will do.
#
#  - Every run is a first boot of a new instance: a volume loads its blocks from the snapshot on first
#    use, so a reboot would measure something else. Runs are interleaved (every image once, then every
#    image again, ...) and at most PARALLEL are in progress at a time.
#    The first few launches of an AMI nobody launched recently are slower still, and get faster with
#    every launch: compare images with a similar launch history, or repeat the session.
#  - Burstable types run with unlimited CPU credits (AWS's default for T3 and T4g), unlike the smoke test.
#    With standard credits they start without any, and some boots (not all) get throttled to the baseline,
#    which can make them several times slower. "CPU steal" shows it. The surplus costs a fraction of a cent.
#  - Same subnet for all runs, one instance type per architecture, gp3 root volume at the AMI's own size
#    unless the image argument gives another.
#  - SSH is tried with one attempt at a time, never two, so that every image gets the same load. An attempt
#    that gets no SSH banner within BANNER_WAIT seconds is dropped. The login that succeeds stays open and
#    takes all first-boot measurements, so it is the only one the harness adds to the boot.
#  - Times start just before the run-instances call, on this machine's clock:
#      running        first describe-instances answer with state "running" (polled about once a second)
#      kernel start   the guest's /proc/uptime, mapped to this machine's clock (error: network latency)
#      SSH listening  when ssh.socket (if that is what listens) or else ssh.service became active, mapped
#                     like kernel start. A login may not work yet: no network, or no key.
#      login started  start of the attempt that succeeded, including 0.5-1 s for the AWS CLI and the tunnel
#      SSH ready      first output of a command run over that login. Attempts follow each other after about
#                     1 s when the port refuses and after BANNER_WAIT when nothing answers, so this can be
#                     that much late.
#      login          from the SSH banner to SSH ready: key exchange, authentication, PAM, shell
#      boot finished  systemd's FinishTimestamp (no startup jobs left, so including cloud-init), mapped
#                     like kernel start
#  - CPU time is /proc/stat for the whole boot: read first thing in the login, and again when the boot has
#    finished. It includes that login, and refused or dropped attempts as far as they reached sshd.
#  - Memory is read MEMORY_AFTER seconds after the first boot has finished, before the reboot, over a second
#    login. "Used" is MemTotal - MemAvailable: what a new program could not get without swapping.
#  - Then (unless REBOOT=0) the guest reboots, and the same is measured from the moment the guest runs
#    "systemctl reboot": until the new kernel starts (shutdown, firmware, GRUB), until SSH works with a new
#    boot id, and until boot has finished. If the guest doesn't confirm the command, or still answers from
#    the old boot after a minute, it is asked again and the times count from the last request.
#  - Network, SSH and tags as in tests/ec2-smoke.sh: private address only, an EC2 Instance Connect
#    Endpoint, a throwaway key, sal-ami:role=smoke-test. Each run's instance is terminated when it is
#    done; on exit, failure and INT/TERM every instance tagged with this session's sal-ami:bench-run is.
#    If this machine dies, only CI's hourly sweep (tests/ec2-smoke-sweep.sh) terminates what is left, once
#    it is older than 90 minutes. The script prints the command to do it by hand when it starts.
#
# Usage: tests/ec2-bench.sh <label>,<image>[,<user>[,<key mode>[,<volume GiB>]]]...
#        tests/ec2-bench.sh --report <json>      prints the tables again, computed from the raw runs in <json>
#   image:    an AMI id, or the name of an SSM parameter that holds one
#   user:     login user (default ubuntu; Debian's AMIs use admin)
#   key mode: how the login key gets in:
#             user-data  (default) cloud-config, needs cloud-init
#             script     a shell script as user-data, for images without cloud-init (ubuntu-nano). Images may
#                        run it after sshd has started, so SSH ready can be later than with an EC2 key pair.
#             eic        EC2 Instance Connect's send-ssh-public-key, no user-data; needs ec2-instance-connect
#                        in the image
#   volume:   root volume size (default: the AMI's own)
# Example: RUNS=5 tests/ec2-bench.sh sal-ami,/sal-ami/ubuntu/noble/amd64/latest debian,ami-0123,admin
#          tests/ec2-bench.sh sal-ami-8gib,/sal-ami/ubuntu/noble/amd64/latest,,,8
# Output: in $BENCH_OUT: <run id>.json (every raw run and the summary, without ids or addresses of the
#         account), <run id>.md (tables, also printed), <run id>.diagnostics.json (instance ids,
#         systemd-analyze, package names, failed units; not for publication: it has journal excerpts), and for a failed run
#         its console log, <run id>-run-<run>-<image index>.console.log.
# Exit: 0; 1 if anything failed (listed below the tables); 2 if nothing could be measured;
#       3 if an instance may still be running.
# Env:    AWS_REGION, SUBNET_IDS (the first one whose AZ offers every instance type is used),
#         SECURITY_GROUP_IDS, INSTANCE_CONNECT_ENDPOINT_ID (all as for tests/ec2-smoke.sh),
#         optional: RUNS (3), REBOOT (1), MEMORY_AFTER (60; 0: skip), PARALLEL
#         (3, at most 4), TIMEOUT (seconds until SSH, 300), BANNER_WAIT (2),
#         INSTANCE_TYPE_AMD64 (t3.micro), INSTANCE_TYPE_ARM64 (t4g.micro), CPU_CREDITS (unlimited, or
#         standard; burstable types only), BENCH_OUT (out/bench), SAVE (1: also copy the JSON to
#         bench/results/, which doc/benchmarks.md and the README's table are made from; see bench/README.md).
set -euo pipefail
export LC_ALL=C AWS_PAGER=""      # LC_ALL: $EPOCHREALTIME with a decimal point

die() { echo "$*" >&2; exit 2; }

# --- Summary and tables ---------------------------------------------------------------------------

# From {runs_per_image, images, raw, ...} to the same with .summary. A run that failed halfway still counts
# for what it did measure; each statistic has its own n.
# shellcheck disable=SC2016  # jq variables
SUMMARY='
  def stat: map(select(. != null)) | sort | length as $l | if $l == 0 then null else
    {median: (if $l % 2 == 1 then .[($l - 1) / 2] else (.[$l / 2 - 1] + .[$l / 2]) / 2 end), min: .[0], max: .[-1], n: $l} end;
  . as $b | .summary = [range(.images | length) as $i | [$b.raw[] | select(.image_index == $i)] as $all
    | [$all[].reboot | select(. != null)] as $re
    | $b.images[$i] + {runs: $b.runs_per_image, no_ssh: ($b.runs_per_image - ([$all[] | select(.ssh_ready_s)] | length))}
      + (["running_s", "kernel_start_s", "ssh_listening_s", "login_started_s", "ssh_ready_s", "login_s", "boot_finished_s", "second_login_s"]
         | map(. as $k | {key: $k, value: ([$all[][$k]] | stat)}) | from_entries)
      + (["kernel_initrd_s", "userspace_s", "total_s", "cloud_init_s", "cpu_ssh_s", "cpu_busy_s", "cpu_steal_s",
          "disk_read_bytes", "root_size_bytes", "root_used_bytes", "disk_used_bytes", "packages", "snaps"]
         | map(. as $k | {key: $k, value: ([$all[].guest[$k]?] | stat)}) | from_entries)
      + {memory: (["total_bytes", "available_bytes", "used_bytes"]
           | map(. as $k | {key: $k, value: ([$all[].memory[$k]?] | stat)}) | from_entries),
         reboot: ((["kernel_start_s", "ssh_listening_s", "login_started_s", "ssh_ready_s", "login_s", "boot_finished_s"]
             | map(. as $k | {key: $k, value: ([$re[][$k]] | stat)}) | from_entries)
           + (["userspace_s", "cpu_steal_s"] | map(. as $k | {key: $k, value: ([$re[].guest[$k]?] | stat)}) | from_entries)
           + {no_ssh: ($b.runs_per_image - ([$re[] | select(.ssh_ready_s)] | length))}),
         kernels: ([$all[].guest.kernel? | values] | unique), system_states: ([$all[].guest.system_state? | values] | unique)}]
  | .failures = [($b.raw | sort_by(.image_index, .run)[] | {label, run}
        + ({what: "first boot", error: .error}, {what: "memory", error: .memory_error}, {what: "reboot", error: .reboot.error?})
        | select(.error)),
      (range($b.images | length) as $i | range(1; $b.runs_per_image + 1) as $r
        | select(any($b.raw[]; .image_index == $i and .run == $r) | not)
        | {label: $b.images[$i].label, run: $r, what: "run", error: "no result"})]'

# shellcheck disable=SC2016
TABLES='
  def f1: if . == null then "-" else . * 10 | round | tostring | if length == 1 then "0" + . else . end | "\(.[:-1]).\(.[-1:])" end;
  def s: if . == null then "-" else "\(.median | f1) (\(.min | f1)-\(.max | f1))" end;
  def m: .median | f1;
  def mib: if . == null then "-" else . / 1048576 | round | tostring end;
  def ms: if . == null then "-" else "\(.median | mib) (\(.min | mib)-\(.max | mib))" end;
  def row: "| " + join(" | ") + " |";
  def table($head): ($head | row), ($head | map("---") | row), (.[] | row), "";
  . as $b | ([.summary[] | .instance_type] | unique | reverse)[] as $t | [$b.summary[] | select(.instance_type == $t)] as $rows
  | "### \($rows[0].arch), \($t), \($b.cpu_credits) CPU credits, session \($b.run_id)", "",
    "Medians. No SSH: runs (first boot, reboot) without a login; they are in no median.", "",
    ($rows | map([.label, "\(.no_ssh), \(if $b.reboot then .reboot.no_ssh else "-" end) of \(.runs)", (.ssh_ready_s | m), (.boot_finished_s | m), (.reboot.ssh_ready_s | m), (.cpu_busy_s | m),
        (.memory.used_bytes.median | mib), (.disk_used_bytes.median | mib), "\(.packages.median // "-")", "\(.min_volume_gib // "-")"])
      | table(["Image", "No SSH", "SSH ready, s", "Boot finished, s", "Reboot to SSH, s", "First-boot CPU, s", "Memory used, MiB", "Disk used, MiB", "Packages", "Minimum volume, GiB"])),
    "First boot, seconds from the run-instances call, median (min-max). Login is a duration:", "",
    ($rows | map([.label, "\(.runs - .no_ssh)/\(.runs)"] + ([.running_s, .kernel_start_s, .ssh_listening_s, .login_started_s, .ssh_ready_s, .login_s, .boot_finished_s] | map(s)))
      | table(["Image", "Runs", "Running", "Kernel start", "SSH listening", "Login started", "SSH ready", "Login", "Boot finished"])),
    "Inside the guest, first boot, seconds, median (min-max). Later login: one after the boot has finished:", "",
    ($rows | map([.label] + ([.kernel_initrd_s, .userspace_s, .cloud_init_s, .cpu_ssh_s, .cpu_busy_s, .cpu_steal_s, .second_login_s] | map(s)))
      | table(["Image", "Kernel + initrd", "Userspace", "cloud-init total", "CPU until SSH", "CPU until finished", "CPU steal", "Later login"])),
    (if $b.reboot then
      "Reboot, seconds from the reboot command, median (min-max). Userspace and login are durations:", "",
      ($rows | map([.label, "\(.runs - .reboot.no_ssh)/\(.runs)"] + (.reboot | [.kernel_start_s, .ssh_listening_s, .ssh_ready_s, .login_s, .boot_finished_s, .userspace_s, .cpu_steal_s] | map(s)))
        | table(["Image", "Runs", "Kernel start", "SSH listening", "SSH ready", "Login", "Boot finished", "Userspace", "CPU steal"])) else empty end),
    (if any($rows[]; .memory.used_bytes) then
      "Memory \($b.memory_after_s) s after boot, MiB, median (min-max):", "",
      ($rows | map([.label, (.memory.used_bytes | ms), (.memory.available_bytes | ms), (.memory.total_bytes.median | mib)])
        | table(["Image", "Used", "Available", "Total"])) else empty end),
    "Size, medians, MiB unless noted. Disk used: all mounted filesystems of the root volume (/, /boot, /boot/efi):", "",
    ($rows | map([.label, "\(.volume_gib)", (.disk_used_bytes.median | mib), (.root_used_bytes.median | mib), (.root_size_bytes.median | mib), "\(.packages.median // "-")",
        "\(.snaps.median // "-")", (.disk_read_bytes.median | mib), (.snapshot_block_bytes // .snapshot_full_bytes | mib), (.kernels | join(", "))])
      | table(["Image", "Volume, GiB", "Disk used", "Of which /", "Size of /", "Packages", "Snaps", "Read during boot", "Full snapshot", "Kernel"])),
    "Every run, in launch order, seconds: kernel start / SSH ready:", "",
    ($rows | map(. as $r | [.label] + [range(1; $b.runs_per_image + 1) as $n | first($b.raw[] | select(.label == $r.label and .image_index == $r.index and .run == $n)) // {}
        | "\(.kernel_start_s | f1) / \(.ssh_ready_s | f1)"])
      | table(["Image"] + [range(1; $b.runs_per_image + 1) | "\(.)"])),
    (if $t == ([$b.summary[].instance_type] | unique | first) then
      if $b.failures == [] then "Nothing failed." else "Failures:", ($b.failures[] | "- \(.label) run \(.run), \(.what): \(.error)") end else empty end)'

if [[ "${1:-}" == --report ]]; then
  [[ -f "${2:-}" ]] || die "usage: $0 --report <json>"
  jq "$SUMMARY" "$2" | jq -r "$TABLES"
  exit
fi

[[ $# -gt 0 ]] || die "usage: $0 <label>,<ami-id|ssm-parameter>[,<user>[,user-data|script|eic[,<GiB>]]]... | --report <json>"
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
BANNER_WAIT=${BANNER_WAIT:-2}
# A run has one SSH connection open at a time, so this stays far below the 20 an endpoint takes.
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

# snapshot_blocks <snapshot id>: bytes in its allocated blocks. EBS refuses this for public snapshots.
snapshot_blocks() {
  local token='' page pages=''
  while :; do
    page=$(aws ebs list-snapshot-blocks --snapshot-id "$1" --output json ${token:+--next-token "$token"} 2>/dev/null) || return 1
    pages+=$page
    token=$(jq -r '.NextToken // empty' <<<"$page")
    [[ -n "$token" ]] || break
  done
  jq -s '([.[].Blocks | length] | add) * .[0].BlockSize' <<<"$pages"
}

declare -A TYPE_OF=([x86_64]=${INSTANCE_TYPE_AMD64:-t3.micro} [arm64]=${INSTANCE_TYPE_ARM64:-t4g.micro})
N=0
for entry in "$@"; do
  IFS=, read -r label source user mode size extra <<<"$entry"
  user=${user:-ubuntu} mode=${mode:-user-data}
  [[ "$label" =~ ^[A-Za-z0-9._-]+$ && -n "$source" && -z "$extra" ]] || die "bad image argument: $entry"
  [[ "$mode" =~ ^(user-data|script|eic)$ ]] || die "bad key mode in $entry"
  [[ "$size" =~ ^([1-9][0-9]*)?$ ]] || die "bad volume size in $entry"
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
  blocks=$(snapshot_blocks "$snap") || blocks=null
  jq -n --argjson image "$image" --argjson s "$s" --argjson blocks "$blocks" --arg label "$label" \
    --arg source "$source" --arg user "$user" --arg mode "$mode" --arg type "${TYPE_OF[$arch]}" \
    --argjson index "$N" --argjson size "${size:-null}" \
    '$image | .RootDeviceName as $r | {index: $index, label: $label, source: $source, image_id: .ImageId, name: .Name,
      created: .CreationDate, arch: .Architecture, instance_type: $type, user: $user, key_mode: $mode,
      root_device: $r, volume_gib: ($size // (.BlockDeviceMappings[] | select(.DeviceName == $r) | .Ebs.VolumeSize)),
      min_volume_gib: $s.VolumeSize, snapshot_full_bytes: $s.FullSnapshotSizeInBytes,
      snapshot_block_bytes: $blocks}' > "$WORK/image-$N.json"
  echo "$label: $ami ($arch, $(jq -r .Name <<<"$image")${size:+, $size GiB})"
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

# The SSH ProxyCommand. Gives up if the guest's SSH banner isn't there within BANNER_WAIT seconds; otherwise
# writes the time it came to $BANNER_FILE. The endpoint's DNS name and the private address spare the CLI two
# API calls per connection.
cat > "$WORK/proxy.sh" <<EOF
#!/bin/bash
mkfifo "\$BANNER_FILE.fifo"
aws ec2-instance-connect open-tunnel --private-ip-address "\$1" --max-tunnel-duration 900 \\
  --instance-connect-endpoint-id "$INSTANCE_CONNECT_ENDPOINT_ID" --instance-connect-endpoint-dns-name "$EICE_DNS" \\
  <&0 > "\$BANNER_FILE.fifo" &
tunnel=\$!
trap 'kill \$tunnel 2>/dev/null' EXIT
exec 4< "\$BANNER_FILE.fifo"
IFS= read -r -t "$BANNER_WAIT" -N 1 first <&4
rc=\$?
[[ \$rc -le 128 ]] || echo "no SSH banner within $BANNER_WAIT s" >&2
[[ \$rc -eq 0 ]] || exit 1
echo "\$EPOCHREALTIME" > "\$BANNER_FILE"
printf %s "\$first"
cat <&4
EOF
chmod +x "$WORK/proxy.sh"

# The guest scripts print "key value" lines, which are timestamped on arrival (see session).
# This one runs over the login that ends the wait for SSH, with the boot id of the previous boot as $1.
# Up to cpu_finished nothing but shell builtins and one waiting systemctl runs, to keep the CPU time clean.
cat > "$WORK/guest.sh" <<'EOF'
read -r id < /proc/sys/kernel/random/boot_id
[ "$id" != "$1" ] || { echo "old_boot 1"; exit 0; }
read -r cpu < /proc/stat
echo "ready 1"
read -r up _ < /proc/uptime; echo "uptime_s $up"
echo "boot_id $id"
echo "cpu_ssh $cpu"
state=$(timeout 300 systemctl is-system-running --wait 2>&1)
read -r cpu < /proc/stat; echo "cpu_finished $cpu"
echo "system_state ${state##*$'\n'}"
echo "hz $(getconf CLK_TCK)"
disk=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" | head -1)
awk '{print "disk_read_bytes", $3 * 512}' "/sys/block/$disk/stat"
# Microseconds since the kernel started; what systemd-analyze time computes its numbers from.
systemctl show -p InitRDTimestampMonotonic -p UserspaceTimestampMonotonic -p FinishTimestampMonotonic | sed 's/=/ /'
unit=ssh.service; [ "$(systemctl is-active ssh.socket)" != active ] || unit=ssh.socket
echo "listen_unit $unit"
echo "listen_us $(systemctl show -p ActiveEnterTimestampMonotonic --value "$unit")"
echo "systemd_analyze $(systemd-analyze time 2>&1 | head -1)"
# Works without cloud-init (cloud_init_s is then missing).
if command -v cloud-init >/dev/null; then
  timeout 30 cloud-init status --wait >/dev/null 2>&1
  echo "cloud_init_s $(cloud-init analyze show 2>/dev/null | awk '/^Total Time:/ {t = $3} END {print t}')"
fi
# Every mounted filesystem of the root volume: Canonical's images have a separate /boot, all have an ESP.
df -lB1 --output=target,source,size,used | awk -v disk="/dev/$disk" '$1 == "/" || index($2, disk) == 1 {print "fs", $1, $3, $4}'
echo "partitions $(lsblk -nro NAME,SIZE,FSTYPE,MOUNTPOINT "/dev/$disk" | paste -sd ';')"
echo "packages $(dpkg-query -W -f '${db:Status-Status}\n' | grep -c '^installed$')"
echo "snaps $(ls -d /snap/*/current 2>/dev/null | wc -l)"
echo "kernel $(uname -r)"
echo "guest_done 1"
EOF
# Waits until $1 seconds after the end of the boot, then prints meminfo in bytes.
cat > "$WORK/memory.sh" <<'EOF'
echo "ready 1"
read -r up _ < /proc/uptime
end=$(systemctl show -p FinishTimestampMonotonic --value)
wait=$(( $1 + end / 1000000 - ${up%.*} ))
[[ $wait -le 0 ]] || sleep "$wait"
awk '/ kB$/ {sub(":", "", $1); print $1, $2 * 1024}' /proc/meminfo
EOF
printf 'echo "rebooting 1"\nsudo -n systemctl reboot\n' > "$WORK/reboot.sh"
cat > "$WORK/diagnostics.sh" <<'EOF'
echo "== blame"; systemd-analyze blame --no-pager | head -25
echo "== critical-chain"; systemd-analyze critical-chain --no-pager
echo "== packages"; dpkg-query -W -f '${db:Status-Status} ${Package}\n' | sed -n 's/^installed //p' | paste -sd ' '
echo "== snaps"; ls /snap 2>/dev/null | paste -sd ' '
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

# session <dir> <name> <ip> <user> <arg>: runs the bash script on stdin in the guest over a new login. Writes
# <dir>/<name>.start, .banner (time of the SSH banner), .out (lines as "time line") and .err; returns ssh's status.
# A line "ready" also touches <dir>/up.
session() {
  local d=$1 f="$1/$2" line
  now > "$f.start"
  BANNER_FILE="$f.banner" timeout --foreground 900 ssh -i "$WORK/key" -o IdentitiesOnly=yes -o IdentityAgent=none -F none \
    -o BatchMode=yes -o ConnectTimeout=30 -o LogLevel=ERROR -o ServerAliveInterval=5 -o ServerAliveCountMax=6 \
    -o UserKnownHostsFile="$d/known_hosts" -o StrictHostKeyChecking=accept-new -o HostKeyAlias=bench \
    -o ProxyCommand="$WORK/proxy.sh $3" "$4@$3" bash -s "$5" 2>"$f.err" |
    while IFS= read -r line; do
      echo "$EPOCHREALTIME $line"
      [[ "$line" != "ready 1" ]] || : > "$d/up"
    done > "$f.out"
  return "${PIPESTATUS[0]}"
}

last_error() { grep -v '^$' "$1" | tail -1 | tr '\t\r' '  '; }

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

# ask_reboot <dir> <ip> <user>: reboots the guest; <dir>/t0 is when the guest confirmed the command.
ask_reboot() {
  local i rc t
  for i in 1 2 3; do
    session "$1" reboot "$2" "$3" - < "$WORK/reboot.sh"; rc=$?
    echo "$rc" >> "$1/requests"
    # The reboot may cut the connection (255) before the command returns; any other status is the command's.
    if t=$(awk '$2 == "rebooting" {print $1; found = 1} END {exit !found}' "$1/reboot.out") && [[ $rc -eq 0 || $rc -eq 255 ]]; then
      printf %s "$t" > "$1/t0"; return 0
    fi
    sleep 2
  done
  echo "the reboot command failed $i times (last: status $rc, $(last_error "$1/reboot.err"))" > "$1/error"
  return 1
}

# measure_boot <dir> <ip> <user> <old boot id or "-">: tries to log in, one attempt after the other, until one
# succeeds; that one runs guest.sh. <dir>/attempts gets "start banner end result" per attempt. Returns 1 with the
# reason in <dir>/error, and whatever was measured in place.
measure_boot() {
  local d=$1 n=0 start=$SECONDS asked=$SECONDS f t first at result
  while :; do
    n=$((n + 1)) f="$d/attempt-$n"
    session "$d" "attempt-$n" "$2" "$3" "$4" < "$WORK/guest.sh"
    at=$(now); read -r t first < "$f.out" || first=
    case "$first" in
      "ready 1") result=ok at=$t ;;
      "old_boot 1") result="still the old boot" at=$t ;;
      *) result=$(last_error "$f.err"); result=${result:-no answer} ;;
    esac
    printf '%s\t%s\t%s\t%s\n' "$(cat "$f.start")" "$(cat "$f.banner" 2>/dev/null)" "$at" "$result" >> "$d/attempts"
    [[ "$result" != ok ]] || break
    if (( SECONDS - start > TIMEOUT )); then
      echo "no SSH login within ${TIMEOUT}s (last: $result)" > "$d/error"; return 1
    fi
    # As in tests/ec2-smoke.sh: the command may not have had its effect. Harmless if a reboot is under way.
    if [[ "$result" == "still the old boot" ]] && (( SECONDS - asked >= 60 )); then
      ask_reboot "$d" "$2" "$3" || return 1
      asked=$SECONDS
    fi
    sleep 0.2
  done
  mv "$f.out" "$d/guest"
  grep -q ' guest_done 1$' "$d/guest" || { echo "guest script did not finish: $(last_error "$f.err")" > "$d/error"; return 1; }
  if grep -q ' FinishTimestampMonotonic 0$' "$d/guest"; then
    echo "boot did not finish within 300s of the login" > "$d/error"
  fi
  session "$d" diagnostics "$2" "$3" - < "$WORK/diagnostics.sh"
  cut -d' ' -f2- "$d/diagnostics.out" > "$d/diagnostics"
  [[ ! -e "$d/error" ]]
}

# bench_one <image index> <run>: fills <dir>, and <dir>/reboot with the same files for the reboot. Errors are
# in <dir>/error, <dir>/memory.error and <dir>/reboot/error.
bench_one() {
  local d="$WORK/run-$2-$1" img="$WORK/image-$1.json" label ami type user mode rootdev size nic bdm tags iid ip args=()
  read -r label ami type user mode rootdev size < <(jq -r '[.label, .image_id, .instance_type, .user, .key_mode, .root_device, .volume_gib] | @tsv' "$img")
  nic=$(jq -cn --arg s "$SUBNET" --argjson v6 "$V6" \
    '[{DeviceIndex: 0, SubnetId: $s, Groups: $ARGS.positional, AssociatePublicIpAddress: false}
      + (if $v6 > 0 then {Ipv6AddressCount: 1} else {} end)]' --args "${SGS[@]}")
  bdm=$(jq -cn --arg d "$rootdev" --argjson size "$size" '[{DeviceName: $d, Ebs: {VolumeSize: $size, VolumeType: "gp3", DeleteOnTermination: true}}]')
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
      --tag-specifications "$tags" "${args[@]}" > "$d/instance" 2>"$d/launch.err" </dev/null; then
    last_error "$d/launch.err" > "$d/error"
    touch "$WORK/unsure"; return        # it may have launched anyway; cleanup looks by tag
  fi
  read -r iid ip < "$d/instance"
  watch_state "$d" "$iid" "$user" "$mode" &
  measure_boot "$d" "$ip" "$user" - || return
  if [[ "$MEMORY_AFTER" -gt 0 ]]; then
    session "$d" memory "$ip" "$user" "$MEMORY_AFTER" < "$WORK/memory.sh" && grep -q ' MemAvailable ' "$d/memory.out" ||
      echo "memory measurement failed: $(last_error "$d/memory.err")" > "$d/memory.error"
  fi
  [[ "$REBOOT" == 1 ]] || return

  local r="$d/reboot"
  mkdir "$r"; cp "$d/known_hosts" "$r/"      # the host key must stay the same
  touch "$r/running"
  ask_reboot "$r" "$ip" "$user" || return
  rm -f "$r/up"
  watch_state "$r" "$iid" "$user" "$mode" &
  measure_boot "$r" "$ip" "$user" "$(awk '$2 == "boot_id" {print $3}' "$d/guest")"
}

worker() {  # worker <image index> <run> <order>
  local d="$WORK/run-$2-$1" iid='' f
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
  touch "$d"/{,reboot/}{attempts,guest,running,t0,error,diagnostics,requests} "$d"/memory.{out,banner,error}
  jq -n --slurpfile img "$WORK/image-$1.json" --argjson index "$1" --argjson run "$2" --argjson order "$3" \
    --rawfile t0 "$d/t0" --rawfile running "$d/running" --rawfile attempts "$d/attempts" --rawfile guest "$d/guest" \
    --rawfile error "$d/error" --rawfile memory "$d/memory.out" --rawfile mbanner "$d/memory.banner" --rawfile merror "$d/memory.error" \
    --rawfile rt0 "$d/reboot/t0" --rawfile rattempts "$d/reboot/attempts" --rawfile rguest "$d/reboot/guest" \
    --rawfile rerror "$d/reboot/error" --rawfile requests "$d/reboot/requests" '
    def round3: . * 1000 | round / 1000;
    def num: if type == "string" then rtrimstr("\n") | tonumber? // null else null end;
    def text: rtrimstr("\n") | if . == "" then null else . end;
    # The guest script'"'"'s lines, as [{t, k, v}].
    def lines: [split("\n")[] | capture("^(?<t>[0-9.]+) (?<k>[^ ]+) (?<v>.*)$")];
    def cpu: [splits(" +")];      # of /proc/stat: "cpu" user nice system idle iowait irq softirq steal ...
    def busy($hz): cpu | [.[1, 2, 3, 6, 7] | tonumber] | add / $hz;
    # Seconds of a systemd timestamp; 0 means it has not happened.
    def us: num | if . and . > 0 then . / 1e6 else null end;
    # The measurements of one boot, with times relative to $t0.
    def boot($t0; $attempts; $guest):
      def rel: if . then . - $t0 | round3 else null end;
      [$attempts | split("\n")[] | select(. != "") | split("\t")
         | {start_s: (.[0] | num | rel), banner_s: (.[1] | num | rel), end_s: (.[2] | num | rel), result: .[3]}] as $att
      | first(($att[] | select(.result == "ok")), null) as $ok
      | ($guest | lines) as $lines
      | ($lines | map({key: .k, value: .v}) | from_entries) as $g
      | first(($lines[] | select(.k == "uptime_s") | (.t | tonumber) - (.v | tonumber)), null) as $kernel
      | def mapped: if . and $kernel then . + $kernel | rel else null end;
        ($g.UserspaceTimestampMonotonic | us) as $user | ($g.FinishTimestampMonotonic | us) as $finish | ($g.hz | num) as $hz
      | [$lines[] | select(.k == "fs") | .v | split(" ") | {mount: .[0], size_bytes: (.[1] | tonumber), used_bytes: (.[2] | tonumber)}] as $fs
      | {kernel_start_s: ($kernel | rel), ssh_listening_s: ($g.listen_us | us | mapped),
         login_started_s: $ok.start_s, ssh_ready_s: $ok.end_s,
         login_s: (if $ok.banner_s then $ok.end_s - $ok.banner_s | round3 else null end),
         boot_finished_s: ($finish | mapped),
         guest: (if $g.guest_done then {
           # Up to the start of the real root'"'"'s systemd. systemd only knows when an initrd began if that ran systemd.
           kernel_initrd_s: ($user | round3), systemd_in_initrd: (($g.InitRDTimestampMonotonic | us) != null),
           userspace_s: (if $finish then $finish - $user | round3 else null end), total_s: (if $finish then $finish | round3 else null end),
           systemd_analyze: $g.systemd_analyze, system_state: $g.system_state, listen_unit: $g.listen_unit, cloud_init_s: ($g.cloud_init_s | num),
           cpu_ssh_s: ($g.cpu_ssh | busy($hz)), cpu_busy_s: ($g.cpu_finished | busy($hz)),
           cpu_steal_s: ($g.cpu_finished | cpu[8] | tonumber / $hz), disk_read_bytes: ($g.disk_read_bytes | num),
           root_size_bytes: first($fs[] | select(.mount == "/") | .size_bytes), root_used_bytes: first($fs[] | select(.mount == "/") | .used_bytes),
           disk_used_bytes: ([$fs[].used_bytes] | add), filesystems: $fs, partitions: $g.partitions,
           packages: ($g.packages | num), snaps: ($g.snaps | num), kernel: $g.kernel} else null end),
         ssh_attempts: $att};
    ($t0 | num) as $t0
    | {label: $img[0].label, image_index: $index, instance_type: $img[0].instance_type,
       run: $run, order: $order, launched_at: ($t0 | floor | todate), error: ($error | text), memory_error: ($merror | text),
       running_s: ($running | num | if . then . - $t0 | round3 else null end)}
      + boot($t0; $attempts; $guest)
      + ($memory | lines | {
          second_login_s: (first(.[] | select(.k == "ready") | .t | tonumber) // null
            | if . and ($mbanner | num) then . - ($mbanner | num) | round3 else null end),
          memory: (map(select(.k | test("^[A-Z]")) | {key: .k, value: (.v | tonumber)}) | from_entries
            | if .MemAvailable then {total_bytes: .MemTotal, available_bytes: .MemAvailable, used_bytes: (.MemTotal - .MemAvailable)} else null end)})
      + {reboot: (if $rt0 == "" and $rerror == "" then null else
          {error: ($rerror | text), requests: ($requests | split("\n") | length - 1)} + boot($rt0 | num // 0; $rattempts; $rguest) end)}
    ' > "$d/result.tmp" || return 1
  mv "$d/result.tmp" "$d/result.json"
  jq -n --arg label "$(jq -r .label "$d/result.json")" --argjson run "$2" --arg iid "$iid" \
    --rawfile first "$d/diagnostics" --rawfile second "$d/reboot/diagnostics" \
    '{label: $label, run: $run, instance_id: $iid, first_boot: $first, second_boot: $second}' > "$d/diagnostics.json"
  jq -r --arg iid "$iid" '"[\(.order)] \(.label) run \(.run) \($iid): " + (if .error then "FAILED: \(.error); " else "" end) +
    "running \(.running_s)s, kernel \(.kernel_start_s)s, SSH \(.ssh_ready_s)s (login \(.login_s)s), boot finished \(.boot_finished_s)s, \(.guest.system_state?), steal \(.guest.cpu_steal_s?)s"
    + (if .memory_error then "; MEMORY FAILED: \(.memory_error)" else "" end)
    + (.reboot | if . == null then "" else (if .error then "; REBOOT FAILED: \(.error)" else "" end)
       + "; reboot: kernel \(.kernel_start_s)s, SSH \(.ssh_ready_s)s, finished \(.boot_finished_s)s, steal \(.guest.cpu_steal_s?)s" end)' "$d/result.json"
}

# --- All runs, interleaved ------------------------------------------------------------------------

echo "Bench run $RUN_ID: $N images x $RUNS runs, ${TYPES[*]} in $AZ, $PARALLEL at a time"
echo "Should this machine die, this terminates every instance of the session:"
echo "  aws ec2 terminate-instances --region $AWS_REGION --instance-ids \$(aws ec2 describe-instances --region $AWS_REGION --filters Name=tag:sal-ami:bench-run,Values=$RUN_ID Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId' --output text)"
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

# --- Results --------------------------------------------------------------------------------------

compgen -G "$WORK/run-*/result.json" >/dev/null || die "no run produced a result"
# Compact, and without ids and addresses of the account, so that it can be committed.
jq -n --slurpfile images <(cat $(seq -f "$WORK/image-%g.json" 0 $((N - 1)))) --slurpfile raw <(cat "$WORK"/run-*/result.json) \
  --arg id "$RUN_ID" --arg region "$AWS_REGION" --arg credits "$CPU_CREDITS" --argjson n "$RUNS" \
  --argjson mem "$MEMORY_AFTER" --argjson par "$PARALLEL" --argjson wait "$BANNER_WAIT" --argjson reboot "$REBOOT" '
  {run_id: $id, region: $region, cpu_credits: $credits, runs_per_image: $n, parallel: $par, banner_wait_s: $wait,
   memory_after_s: $mem, reboot: ($reboot == 1), images: ($images | map(del(.image_id))), raw: ($raw | sort_by(.order))}
  | walk(if type == "string" then gsub("\\b(?<k>ami|i|snap|vol|eni|subnet|sg|eice|vpc)-[0-9a-f]{8,17}\\b"; "\(.k)-…")
      | gsub("\\b[0-9]{1,3}(\\.[0-9]{1,3}){3}\\b"; "<address>") else . end)' | jq -c "$SUMMARY" > "$BENCH_OUT/$RUN_ID.json"
cat "$WORK"/run-*/diagnostics.json | jq -s . > "$BENCH_OUT/$RUN_ID.diagnostics.json"
jq -r "$TABLES" "$BENCH_OUT/$RUN_ID.json" | tee "$BENCH_OUT/$RUN_ID.md"
echo "Raw data: $BENCH_OUT/$RUN_ID.json"
if [[ "${SAVE:-}" == 1 ]]; then
  mkdir -p "$ROOT_DIR/bench/results"
  cp "$BENCH_OUT/$RUN_ID.json" "$ROOT_DIR/bench/results/"
  echo "Saved in bench/results/; now run bench/report.py"
fi
failed=$(jq '.failures | length' "$BENCH_OUT/$RUN_ID.json")
if [[ "$failed" -gt 0 ]]; then echo "$failed failure(s), listed above" >&2; exit 1; fi
