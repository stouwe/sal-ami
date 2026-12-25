#!/bin/bash
# Boot an image under QEMU as a fake EC2 instance and smoke-test it over SSH.
#
#  - The image is never modified: the guest writes to a qcow2 overlay. With DISK=virtio or grow that is 4 GiB
#    by default, so the root fs must grow on first boot. With nvme it has the image's own size, 1 GiB, the
#    smallest volume people use: nothing to grow, and that must not fail either. The EC2 smoke test
#    (tests/ec2-smoke.sh, 4 GiB) covers growth on NVMe.
#  - If check-image.sh proved the image safe to upload without its zero blocks
#    (manifest.json: sparse_proof), the overlay is on a copy with random data in
#    those blocks, the worst case (an encrypted volume). The EC2 smoke test still
#    boots what was uploaded, so nothing is lost by not booting the plain image.
#  - SMBIOS says "Amazon EC2" and has the instance id, as on Nitro, and tests/imds.py serves IMDSv2 at 169.254.169.254.
#  - First boot: tests/guest-checks.sh runs over SSH (first-boot system, systemd, DNS,
#    time sync, apt, credentials, root growth, ...).
#  - Then the guest reboots; the second boot must come up with the same SSH host
#    keys and pass the checks again. Finally it is powered off.
#  - The firmware is UEFI (OVMF, AAVMF), or legacy BIOS (SeaBIOS) with FIRMWARE=bios. On amd64 the test fails if GRUB
#    printed an error: after one in a menu entry it goes on after 10 s, so it would only look like a slow boot.
#  - UPGRADE=1 upgrades all packages before the reboot, on a disk of the image's own size, and checks the
#    result after it; more than once with UPGRADE_VIA (tests/guest-upgrade.sh, doc/upgrade-test.md). On amd64 the
#    upgraded system then has to boot once more, by legacy BIOS: no upgrade updates that GRUB, and it has to work with
#    the grub.cfg of the new packages.
#
# Usage: tests/boot.sh <distro> <release> <arch>
# Env:   DISK=nvme|virtio|grow (root disk bus, default nvme. grow: virtio, or nvme for an image that boots only from that),
#        FIRMWARE=uefi|bios (default uefi; bios: amd64 only),
#        DISK_SIZE (overlay size, default 1G with nvme and 4G with virtio and grow),
#        TIMEOUT (seconds per boot, default 300), KEEP_LOG (copy serial log here),
#        SCRAMBLE (1/0: force the scrambled or the plain image), SCRAMBLE_SEED (default random),
#        OUT_DIR (build directory, default out/<distro>-<release>-<arch>),
#        MEM (MiB, default 1024), SMP (vCPUs, default up to 4),
#        UPGRADE=1 (default DISK_SIZE is then 1G and MEM 512), UPGRADE_VIA (snapshots to upgrade to, in
#        order, before the live mirror), UPGRADE_REBOOT=last (no reboot between upgrades), UPGRADE_MIN_FREE_MIB
#        (fail when free space drops below this during an upgrade, default 50), UPGRADE_SUMMARY (append a
#        Markdown result table here)
# Exit:  0 passed, 1 failed, 2 the test could not run (principle 8): a mirror that can't be reached, or no disk
#        space on the host
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}; RELEASE=${2:?}; ARCH=${3:?}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT=$(realpath -m "${OUT_DIR:-$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH}")
IMG="$OUT/image.raw"
UPGRADE=${UPGRADE:-}
DISK=${DISK:-nvme}
FIRMWARE=${FIRMWARE:-uefi}
case "$DISK$UPGRADE" in virtio | grow) DISK_SIZE=${DISK_SIZE:-4G} ;; *) DISK_SIZE=${DISK_SIZE:-1G} ;; esac
MEM=${MEM:-$([[ -n $UPGRADE ]] && echo 512 || echo 1024)}   # 512: the smallest instances (t3.nano, t4g.nano)
TIMEOUT=${TIMEOUT:-300}
IID="i-0123456789abcdef0"
MAC=02:00:00:00:00:01
[[ -f "$IMG" ]] || { echo "missing $IMG; run build.sh first" >&2; exit 1; }
DISTRO_DIR=$ROOT_DIR/distros/$DISTRO       # as in build.sh: a config may point it at the distro it builds on
# Sets TEST_*: what this distro's image is expected to look like.
# shellcheck source=/dev/null
source "$ROOT_DIR/distros/$DISTRO/config.sh"
if [[ $DISK == grow ]]; then DISK=virtio; [[ -z ${TEST_NVME_ONLY:-} ]] || DISK=nvme; fi
if [[ $DISK == virtio && -n ${TEST_NVME_ONLY:-} ]]; then echo "$DISTRO boots from NVMe only; DISK=grow tests the larger disk" >&2; exit 1; fi

if [[ -n $UPGRADE ]]; then
  [[ ${PACKAGE_FAMILY:-apt} == apt ]] || { echo "UPGRADE=1 is for distros with apt only (doc/amazon-linux.md)" >&2; exit 1; }
  # shellcheck disable=SC2206  # a list of timestamps
  UPGRADE_TO=(${UPGRADE_VIA:-} live)
  # What tests/check-image.sh reserves for upgrades; compared with what they take, at the end.
  # shellcheck source=tests/content-checks.sh
  source "$ROOT_DIR/tests/content-checks.sh"   # for UPGRADE_RESERVE_MIB
  UPGRADE_BUDGET=$(awk -v r="$RELEASE" -v a="$ARCH" '$1 == r && $2 == a {print $4}' "$ROOT_DIR/distros/$DISTRO/size-budgets")
  [[ $UPGRADE_BUDGET =~ ^~?[0-9]+$ ]] || { echo "no single number <upgrade-MiB> for $RELEASE $ARCH in distros/$DISTRO/size-budgets" >&2; exit 1; }
fi

case "$ARCH" in
  amd64) QEMU=(qemu-system-x86_64 -machine q35); TCG_CPU=max
         FW_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd; FW_VARS=/usr/share/OVMF/OVMF_VARS_4M.fd
         HOST_ARCH=x86_64 ;;
  # Under TCG, -cpu max emulates pointer auth with QARMA and boots ~4x slower
  # (247s vs 54s on a GitHub arm64 runner). Neoverse-N1 (= Graviton2) has no PAuth.
  arm64) QEMU=(qemu-system-aarch64 -machine virt); TCG_CPU=neoverse-n1
         FW_CODE=/usr/share/AAVMF/AAVMF_CODE.fd;  FW_VARS=/usr/share/AAVMF/AAVMF_VARS.fd
         HOST_ARCH=aarch64 ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 1 ;;
esac
case "$FIRMWARE-$ARCH" in
  uefi-* | bios-amd64) ;;
  *) echo "unsupported FIRMWARE for $ARCH: $FIRMWARE" >&2; exit 1 ;;
esac
case "$DISK" in
  nvme)   DISK_DEV=(-device "nvme,drive=root,serial=sal-root,bootindex=0"); ROOT_DEV=/dev/nvme0n1p2 ;;
  virtio) DISK_DEV=(-device "virtio-blk-pci,drive=root,bootindex=0");      ROOT_DEV=/dev/vda2 ;;
  *) echo "unsupported DISK: $DISK" >&2; exit 1 ;;
esac
if [[ -w /dev/kvm && "$(uname -m)" == "$HOST_ARCH" ]]; then ACCEL=(-enable-kvm -cpu host)
else ACCEL=(-accel tcg -cpu "${QEMU_CPU:-$TCG_CPU}"); echo "note: no KVM, using TCG (slow): $(ls -l /dev/kvm 2>&1)"; fi
SMP=${SMP:-$(( $(nproc) < 4 ? $(nproc) : 4 ))}   # MTTCG: more vCPUs parallelize boot
echo "boot.sh: ${ACCEL[*]} -smp $SMP"

SCRAMBLE=${SCRAMBLE:-$(jq -r 'if .sparse_proof then 1 else 0 end' "${IMG%/*}/manifest.json" 2>/dev/null || echo 0)}
SCRAMBLED=${IMG%/*}/scrambled-boot-$$.raw   # 1 GiB: next to the image, not on /tmp
OVERLAY=${IMG%/*}/boot-$$.qcow2             # an upgrade writes up to 1 GiB

WORK=$(mktemp -d); QPID=
cleanup() {
  local rc=$?
  set +e
  if [[ -n "$UPGRADE" ]]; then upgrade_summary "$rc"; fi
  if [[ -n "${KEEP_LOG:-}" ]]; then cat "$WORK"/firmware.log "$WORK"/serial.log.earlier "$WORK"/serial.log > "$KEEP_LOG" 2>/dev/null; fi
  if [[ -n "$QPID" ]]; then kill "$QPID" 2>/dev/null; wait "$QPID" 2>/dev/null; fi
  rm -rf "$WORK" "$SCRAMBLED" "$OVERLAY"
}
trap cleanup EXIT
# upgrade_summary <exit status>: the RESULT lines, one line per upgrade, and as a table in $UPGRADE_SUMMARY.
upgrade_summary() {
  local result=FAILED
  case $1 in 0) result=passed ;; 2) result='COULD NOT RUN' ;; esac
  python3 - "$OUT/manifest.json" "$WORK/upgrade.log" "$DISTRO $RELEASE $ARCH" "$result" "${UPGRADE_SUMMARY:-}" "${#UPGRADE_TO[@]}" <<'EOPY'
import collections, json, os, sys
manifest, log, image, result, summary, planned = sys.argv[1:]
steps, end = [], collections.defaultdict(lambda: "?")
for line in open(log) if os.path.exists(log) else []:
    if line.startswith("RESULT "):
        k, v = line[7:].rstrip("\n").split("=", 1)
        if k == "to":
            steps.append(collections.defaultdict(lambda: "?"))
        (end if k.endswith("autoremove") or k in ("peak", "journal_flood") else steps[-1])[k] = v
built = json.load(open(manifest)).get("snapshot") or "live mirror"
rows, tested = [], 0
for s in steps:
    kernel = f"{s['old_kernel']} -> {s['new_kernel']}"
    if s["old_kernel"] == s["new_kernel"]:
        kernel = f"{s['old_kernel']}, none pending"
    elif s["new_kernel"] != "?":
        tested += 1
    rows.append([s["to"], s["upgraded"], s["installed"], kernel, s["kernels"], s["kernels_removed"], s["free_before"], s["free_lowest"], s["free_after"]])
last = (f"After autoremove: {end['kernels_autoremove']} kernels, {end['free_autoremove']} MiB free. "
        f"Taken from the image's free space at the lowest point: {end['peak']}.")
count = f"Kernel upgrades tested: {tested} of {planned}."
if tested < int(planned):
    count += " The other upgrades had no new kernel, or didn't finish: the space numbers say nothing about the budget."
    if os.environ.get("GITHUB_ACTIONS"):
        print(f"::warning title=Upgrade test {image}::{count}")
print(f"UPGRADE {result}: {image}, built from {built}")
for r in rows:
    print("  to {}: {} upgraded, {} new; kernel {}; {} kernels installed, {} removed; free MiB: {} before, {} lowest, {} after".format(*r))
print(f"  {count}\n  {last}")
if summary:
    with open(summary, "a") as f:
        f.write(f"### Upgrade test: {image}, {result}\n\nBuilt from {built}. Free space in MiB.\n\n"
                "| Upgrade to | Upgraded | New | Kernel | Kernels installed | Removed | Free before | Lowest | After |\n"
                "|---|---|---|---|---|---|---|---|---|\n")
        f.writelines("| " + " | ".join(r) + " |\n" for r in rows)
        f.write(f"\n**{count}** {last}\n\n")
EOPY
}
fail() {
  local d
  # Without space for the disk overlay or the serial log, the guest gets I/O errors or seems to hang.
  for d in "$WORK" "${OVERLAY%/*}"; do
    head -c 1048576 /dev/zero 2>/dev/null > "$d/probe-$$" || { rm -f "$d/probe-$$"; cannot_run "no space left in $d on the host (seen as: $*)"; }
    rm -f "$d/probe-$$"
  done
  echo "BOOT TEST FAILED: $*" >&2
  [[ -s "$WORK/serial.log" ]] || { echo "--- firmware log tail ---" >&2; tail -n 30 "$WORK/firmware.log" >&2 2>/dev/null; }
  echo "--- serial log tail ---" >&2; tail -n 60 "$WORK/serial.log" >&2 2>/dev/null || true
  exit 1
}

# warn <text>: the test goes on, but somebody should look at this. Shown on the run's page in CI.
warn() { echo "${GITHUB_ACTIONS:+::warning title=Boot test $DISTRO $RELEASE $ARCH::}NOTE: $*"; }

# cannot_run <reason>: the test says nothing about the image
cannot_run() {
  echo "BOOT TEST COULD NOT RUN: $*" >&2
  echo "--- serial log tail ---" >&2; tail -n 10 "$WORK/serial.log" >&2 2>/dev/null || true
  exit 2
}

if [[ $SCRAMBLE == 1 ]]; then
  python3 -I "$ROOT_DIR/tests/check-sparse.py" --scramble "$IMG" "$SCRAMBLED" ${SCRAMBLE_SEED:+"$SCRAMBLE_SEED"}
  IMG=$SCRAMBLED
else
  echo "booting the image as built, not scrambled (SCRAMBLE=0, or no sparse proof: no blocks are omitted)"
fi
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$OVERLAY" "$DISK_SIZE"
# Root must end up >90% of the overlay: with one larger than the image, proves that partition and fs were grown.
# At the image's own size there is nothing to grow; the guest checks that the filesystem fills its partition.
# shellcheck disable=SC2017  # whole MiB first, then 90%
MIN_ROOT_MIB=$(( $(qemu-img info --output=json "$OVERLAY" | python3 -c 'import json,sys; print(json.load(sys.stdin)["virtual-size"])') / 1048576 * 9 / 10 ))

# The only way in: the image has to install it from the metadata service's public-keys, user-data doesn't have it.
ssh-keygen -q -t ed25519 -N '' -f "$WORK/key" -C smoke
# Amazon Time Sync (169.254.169.123) doesn't exist here, and slirp can't forward UDP to the host, so
# the guest replaces it with ntp.ubuntu.com (the host needs outbound UDP 123). The EC2 smoke test
# covers the image's own server.
case "$TEST_INIT" in
cloud-init) HOSTNAME_WANT=smoke-host   # from user-data
cat > "$WORK/user-data" <<EOT
#cloud-config
hostname: $HOSTNAME_WANT
write_files:
  - path: /etc/systemd/timesyncd.conf.d/90-qemu-test.conf
    content: |
      [Time]
      NTP=ntp.ubuntu.com
runcmd:
  - [systemctl, restart, systemd-timesyncd]
EOT
# Amazon Linux has chrony, with a public pool besides the link-local servers. Red Hat's cloud-init sets the FQDN as
# hostname, and takes it from the metadata if only `hostname` is given.
if [[ ${PACKAGE_FAMILY:-apt} == dnf ]]; then printf '#cloud-config\nfqdn: %s\n' "$HOSTNAME_WANT" > "$WORK/user-data"; fi
;;
sal-init) HOSTNAME_WANT=ip-10-0-0-1    # from tests/imds.py's local-hostname
cat > "$WORK/user-data" <<EOT
#!/bin/sh -e
printf '[Time]\\nNTP=ntp.ubuntu.com\\n' > /etc/systemd/timesyncd.conf.d/90-qemu-test.conf
systemctl restart systemd-timesyncd
# A unit that waits for the whole boot, as packages have. This fails, and the script with it, if that waits for the script.
printf '[Unit]\\nAfter=multi-user.target\\n[Service]\\nType=oneshot\\nExecStart=/bin/true\\n' > /run/systemd/system/after-boot.service
systemctl daemon-reload
timeout 60 systemctl start after-boot.service
EOT
;;
*) fail "no user-data for TEST_INIT=$TEST_INIT" ;;
esac
# EC2 IMDSv2 shim: guest reaches 169.254.169.254:80 via slirp (QEMU's user networking), which starts this command
# for each connection, with the connection as its stdin and stdout. The command serves one request, closes and
# exits, as EC2 does. Every connection must be closed on the host's side: slirp keeps one that isn't half open
# forever, also when the guest reboots, and a new connection from the same source port then gets no answer
# (cloud-init waited for a minute or more on second boots). That rules out guestfwd's "tcp:" form, which shares one
# host connection between all of the guest's, and a relay that only passes data on.
printf '#!/bin/bash\nexec python3 %q - %q %q %q %q %q\n' "$ROOT_DIR/tests/imds.py" "$WORK/user-data" "$WORK/key.pub" \
  "$WORK/imds.log" "$ARCH" "$MAC" > "$WORK/imds"
chmod +x "$WORK/imds"
SSH_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')

# The kernel console must be ttyS0 (a 16550), as on EC2 (Nitro and Graviton). QEMU's arm64
# "virt" board only has a PL011 (ttyAMA0, firmware/GRUB output here), so add a PCI 16550.
case "$ARCH" in
  amd64) SERIAL=(-serial "file:$WORK/serial.log") ;;
  arm64) SERIAL=(-serial "file:$WORK/firmware.log"
                 -chardev "file,id=ttyS0,path=$WORK/serial.log" -device "pci-serial,chardev=ttyS0") ;;
esac

# cache=unsafe: the guest's flushes don't wait for the host's disk. The overlay is thrown away, and an upgrade flushes
# after every package and writes 1 GiB or more.
start_qemu() {
local fw=()   # QEMU's own default on amd64 is SeaBIOS
if [[ $FIRMWARE == uefi ]]; then
  [[ -f $WORK/vars.fd ]] || cp "$FW_VARS" "$WORK/vars.fd"
  fw=(-drive "if=pflash,format=raw,readonly=on,file=$FW_CODE" -drive "if=pflash,format=raw,file=$WORK/vars.fd")
fi
"${QEMU[@]}" "${ACCEL[@]}" -m "$MEM" -smp "$SMP" -nographic "${SERIAL[@]}" -monitor none "${fw[@]}" \
  -drive if=none,id=root,format=qcow2,cache=unsafe,file="$OVERLAY" "${DISK_DEV[@]}" \
  -smbios "type=1,manufacturer=Amazon EC2,product=t3.micro,uuid=ec2e1916-9099-7caf-fd21-012345abcdef,serial=ec2e1916-9099-7caf-fd21-012345abcdef" \
  -smbios "type=2,manufacturer=Amazon EC2,asset=$IID" \
  -netdev "user,id=n0,net=169.254.169.0/24,guestfwd=tcp:169.254.169.254:80-cmd:$WORK/imds,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" \
  -device virtio-net-pci,netdev=n0,mac=$MAC,romfile= &
QPID=$!
}
start_qemu

# First boot: accept and pin the host key; later connections require the same key.
# Keepalives + a hard timeout per call: a session opened just before a reboot must not hang
# (slirp keeps the host side of the TCP connection open after the guest goes away).
SSH_OPTS=(-i "$WORK/key" -p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=30 -o LogLevel=ERROR
          -o ServerAliveInterval=5 -o ServerAliveCountMax=6
          -o UserKnownHostsFile="$WORK/known_hosts" -o StrictHostKeyChecking=accept-new)
gssh() { local t=$1; shift; timeout "$t" ssh "${SSH_OPTS[@]}" "$TEST_USER@127.0.0.1" "$@"; }  # gssh <secs> <cmd...>

# firmware_hung: the guest shut down for a reboot, and nothing has started since. It happens in OVMF, before anything
# of the image runs (doc/upgrade-test.md, Limits). amd64 only (no firmware.log): there the firmware writes to the
# serial log too, before it starts the boot loader. So a broken boot loader does not look like this. A kernel that can't
# reset the machine does. So only the upgrade test starts again: the normal boot test, which publishing waits for, fails.
firmware_hung() { [[ ! -e "$WORK/firmware.log" && $(grep -a . "$WORK/serial.log" | tail -n 1) == *"reboot: "* ]]; }

# wait_boot <previous boot id or ""> -> prints the new boot id. Exit status 3: firmware_hung for 2 minutes (UPGRADE only).
wait_boot() {
  local id start=$SECONDS
  while (( SECONDS - start < TIMEOUT )); do
    kill -0 "$QPID" 2>/dev/null || fail "QEMU exited before SSH came up"
    if id=$(gssh 60 cat /proc/sys/kernel/random/boot_id 2>"$WORK/ssh.err") && [[ -n "$id" && "$id" != "$1" ]]; then
      echo "$id"; return 0
    fi
    grep -q 'REMOTE HOST IDENTIFICATION HAS CHANGED' "$WORK/ssh.err" && fail "SSH host key changed across reboot"
    if [[ -n $UPGRADE && -n $1 ]] && (( SECONDS - start >= 120 )) && firmware_hung; then return 3; fi
    sleep 2
  done
  fail "no SSH login within ${TIMEOUT}s (last error: $(tail -1 "$WORK/ssh.err"))"
}

GUEST_ENV=$(printf '%s=%q ' SAL_FAMILY "${PACKAGE_FAMILY:-apt}" SAL_USER "$TEST_USER" SAL_KERNEL "$TEST_KERNEL" \
  SAL_APT_HOST "$TEST_APT_HOST" SAL_INIT "$TEST_INIT" SAL_NO_MODULES "${TEST_NO_MODULES:-}" SAL_NO_PING "${TEST_NO_PING:-}")   # quoted for the guest's shell
guest_checks() {  # guest_checks <first|second>
  gssh 900 "$GUEST_ENV SAL_FIRMWARE=$FIRMWARE" bash -s -- "$1" "$HOSTNAME_WANT" "$IID" "$ROOT_DEV" "$MIN_ROOT_MIB" us-east-1 ntp.ubuntu.com \
    < "$ROOT_DIR/tests/guest-checks.sh" || fail "guest checks failed on $1 boot"
}

guest_upgrade() {  # guest_upgrade <step> <args...>
  local rc=0
  cat "$ROOT_DIR/tests/content-checks.sh" "$ROOT_DIR/tests/guest-upgrade.sh" \
    | gssh 1800 "sudo -n STATIC_BOOT=${STATIC_BOOT:-0} bash -s -- $(printf '%q ' "$@")" | tee -a "$WORK/upgrade.log" || rc=${PIPESTATUS[1]}
  case $rc in
    0) ;;
    2) cannot_run "upgrade step '$1': $(grep '^COULD NOT RUN: ' "$WORK/upgrade.log" | tail -n 1)" ;;
    *) fail "upgrade step '$1' failed (exit $rc)" ;;
  esac
}

# check_upgrade_budget: compare what the upgrades took at their peak with the "upgrade" column of size-budgets, on
# which tests/check-image.sh relies. An estimate (~) that is too low fails; a measured value has the reserve.
# On a larger disk than the images' 1 GiB the journal takes more, so the numbers can't be compared.
check_upgrade_budget() {
  local total used low peak need=$UPGRADE_BUDGET
  total=$(gssh 60 df -m --output=used,avail / | awk 'NR == 2 {print $1 + $2}')
  used=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["root_used_bytes"] // 1048576)' "$OUT/manifest.json")
  low=$(sed -n 's/^RESULT free_lowest=//p' "$WORK/upgrade.log" | sort -n | head -1)
  peak=$((total - used - low))
  [[ -n $total && -n $used && -n $low ]] || fail "could not compute what the upgrades took (total '$total', used '$used', lowest '$low')"
  echo "RESULT peak=$peak MiB, size-budgets says $need" | tee -a "$WORK/upgrade.log"   # the summary says if that counts
  if [[ $total -gt 1100 ]]; then echo "NOTE: not compared, size-budgets is for a 1 GiB disk"; return 0; fi
  [[ $peak -gt ${need#\~} ]] || return 0
  [[ $need != \~* ]] || fail "the upgrades took $peak MiB at their peak, more than the estimate $need in distros/$DISTRO/size-budgets: set it to a measured value"
  [[ $peak -le $((need + UPGRADE_RESERVE_MIB)) ]] || fail "the upgrades took $peak MiB at their peak, more than the $need in distros/$DISTRO/size-budgets plus the reserve of $UPGRADE_RESERVE_MIB (doc/upgrade-test.md)"
  warn "The upgrades took $peak MiB at their peak, more than the $need in distros/$DISTRO/size-budgets. The reserve of $UPGRADE_RESERVE_MIB still covers it. Measure the full series and update the number (doc/upgrade-test.md)."
}

# power_off: shut the guest down and wait for its QEMU to end.
power_off() {
  gssh 30 sudo -n systemctl poweroff || true
  for ((i=0; i<60; i++)); do kill -0 "$QPID" 2>/dev/null || break; sleep 1; done
  kill -0 "$QPID" 2>/dev/null && fail "guest did not power off within 60s"
  wait "$QPID" || true; QPID=
}

T0=$SECONDS
BOOT1=$(wait_boot "")
echo "=== first boot: SSH up after $((SECONDS - T0))s ($FIRMWARE, $DISK root disk) ==="
[[ -z $UPGRADE ]] || guest_upgrade flood
guest_checks first

BOOT2=$BOOT1
# reboot_and_check [firmware]: with one, a power-off and a start by that firmware instead of a reboot.
reboot_and_check() {
  local previous=$BOOT2 rc=0 requests; T0=$SECONDS
  requests=$(wc -l < "$WORK/imds.log")
  if [[ -n ${1:-} ]]; then
    power_off
    cat "$WORK/serial.log" >> "$WORK/serial.log.earlier"
    FIRMWARE=$1
    start_qemu
  else
    gssh 30 sudo -n systemctl reboot || true
  fi
  BOOT2=$(wait_boot "$previous") || rc=$?
  if [[ $rc -eq 3 ]]; then
    warn "Nothing started after the guest shut down for a reboot: QEMU's firmware hung, or this kernel can't reset the machine. Starting QEMU again on the same disk (doc/upgrade-test.md, Limits)."
    kill "$QPID"; wait "$QPID" || true
    cat "$WORK/serial.log" >> "$WORK/serial.log.earlier"
    start_qemu
    BOOT2=$(wait_boot "")
  elif [[ $rc -ne 0 ]]; then
    exit "$rc"
  fi
  requests=$(( $(wc -l < "$WORK/imds.log") - requests ))
  echo "=== ${1:+powered off and }rebooted ($FIRMWARE): SSH up after $((SECONDS - T0))s, host key unchanged ==="
  guest_checks second
  pgrep -f "imds.py - $WORK/" >/dev/null && fail "IMDS connections of the guest were left open"
  # sal-init knows the instance by its SMBIOS id, so an instance that is set up needs nothing from IMDS.
  [[ $TEST_INIT != sal-init || $requests -eq 0 ]] || fail "sal-init made $requests IMDS request(s) after a reboot"
}
if [[ -z "$UPGRADE" ]]; then
  reboot_and_check
else
  for to in "${UPGRADE_TO[@]}"; do
    echo "=== upgrade to $to, on a $DISK_SIZE disk with $MEM MiB of memory ==="
    guest_upgrade upgrade "$to" "${UPGRADE_MIN_FREE_MIB:-50}"
    [[ $to == live || "${UPGRADE_REBOOT:-each}" != last ]] || continue
    reboot_and_check
    # content_checks reads these; /run, so gone at the next boot.
    tar -C "$ROOT_DIR" -c tests/module-deps.sh "distros/${DISTRO_DIR##*/}" \
      | gssh 60 "sudo -n mkdir -p /run/sal-ami-repo && sudo -n tar -C /run/sal-ami-repo -x"
    guest_upgrade verify /run/sal-ami-repo "${DISTRO_DIR##*/}" "${TEST_NO_MODULES:-}"
  done
  guest_upgrade autoremove
  check_upgrade_budget
  if [[ $ARCH == amd64 && $FIRMWARE == uefi ]]; then
    echo "=== the upgraded system, by legacy BIOS ==="
    reboot_and_check bios
  fi
fi
power_off

# Host-side checks.
echo "--- IMDS requests ---"; sort "$WORK/imds.log" | uniq -c
grep -q ' 401$' "$WORK/imds.log" && fail "a client queried IMDS without a token (IMDSv1 fallback)"
# The user can check the host key we connected to against the console output.
FP=$(ssh-keygen -lf "$WORK/known_hosts" | awk 'NR == 1 {print $2}')
cat "$WORK"/serial.log* |   # and serial.log.earlier, from before QEMU was started again
  sed -n '/BEGIN SSH HOST KEY FINGERPRINTS/,/END SSH HOST KEY FINGERPRINTS/p' | grep -aF "$FP" >/dev/null ||
  fail "the host key's fingerprint ($FP) is not on the serial console"
# What the firmware and GRUB printed: from the start, or a reboot, to the kernel's first line. Not on arm64, where they
# have a console of their own (firmware.log).
if [[ $ARCH == amd64 ]]; then
  errors=$(for f in "$WORK"/serial.log.earlier "$WORK"/serial.log; do [[ ! -f $f ]] || cat "$f"; done |
    awk '/reboot: (Restarting|machine restart|Power down)/ {kernel = 0; next} /Linux version/ {kernel = 1} !kernel && /error: /' | tr -d '\r' | sort | uniq -c)
  [[ -z $errors ]] || fail "GRUB printed an error: $errors"
fi
grep -aq 'Linux version' "$WORK/serial.log" || fail "no kernel output on the serial console"
echo "BOOT TEST PASSED ($ARCH, ${UPGRADE:+last by }$FIRMWARE, $DISK $DISK_SIZE, boots $BOOT1 -> $BOOT2)"
