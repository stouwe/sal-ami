#!/bin/bash
# Boot an image under QEMU/OVMF as a fake EC2 instance and smoke-test it over SSH.
#
#  - The image is never modified: the guest writes to a qcow2 overlay. With virtio that is 4 GiB by
#    default, so the root fs must grow on first boot. With nvme it has the image's own size, 1 GiB, the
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
#
# Usage: tests/boot.sh <distro> <release> <arch>
# Env:   DISK=nvme|virtio (root disk bus, default nvme),
#        DISK_SIZE (overlay size, default 1G with nvme and 4G with virtio),
#        TIMEOUT (seconds per boot, default 300), KEEP_LOG (copy serial log here),
#        SCRAMBLE (1/0: force the scrambled or the plain image), SCRAMBLE_SEED (default random)
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}; RELEASE=${2:?}; ARCH=${3:?}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMG="$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH/image.raw"
DISK=${DISK:-nvme}
case "$DISK" in virtio) DISK_SIZE=${DISK_SIZE:-4G} ;; *) DISK_SIZE=${DISK_SIZE:-1G} ;; esac
TIMEOUT=${TIMEOUT:-300}
IID="i-0123456789abcdef0"
MAC=02:00:00:00:00:01
[[ -f "$IMG" ]] || { echo "missing $IMG; run build.sh first" >&2; exit 1; }
# Sets TEST_*: what this distro's image is expected to look like.
# shellcheck source=/dev/null
source "$ROOT_DIR/distros/$DISTRO/config.sh"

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

WORK=$(mktemp -d); QPID=
cleanup() {
  set +e
  if [[ -n "${KEEP_LOG:-}" ]]; then cat "$WORK"/firmware.log "$WORK"/serial.log > "$KEEP_LOG" 2>/dev/null; fi
  if [[ -n "$QPID" ]]; then kill "$QPID" 2>/dev/null; wait "$QPID" 2>/dev/null; fi
  rm -rf "$WORK" "$SCRAMBLED"
}
trap cleanup EXIT
fail() {
  echo "BOOT TEST FAILED: $*" >&2
  [[ -s "$WORK/serial.log" ]] || { echo "--- firmware log tail ---" >&2; tail -n 30 "$WORK/firmware.log" >&2 2>/dev/null; }
  echo "--- serial log tail ---" >&2; tail -n 60 "$WORK/serial.log" >&2 2>/dev/null || true
  exit 1
}

cp "$FW_VARS" "$WORK/vars.fd"
if [[ $SCRAMBLE == 1 ]]; then
  python3 -I "$ROOT_DIR/tests/check-sparse.py" --scramble "$IMG" "$SCRAMBLED" ${SCRAMBLE_SEED:+"$SCRAMBLE_SEED"}
  IMG=$SCRAMBLED
else
  echo "booting the image as built, not scrambled (SCRAMBLE=0, or no sparse proof: no blocks are omitted)"
fi
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$WORK/disk.qcow2" "$DISK_SIZE"
# Root must end up >90% of the overlay (the image itself is 1 GiB): proves that partition and fs were grown, if there was room.
# shellcheck disable=SC2017  # whole MiB first, then 90%
MIN_ROOT_MIB=$(( $(qemu-img info --output=json "$WORK/disk.qcow2" | python3 -c 'import json,sys; print(json.load(sys.stdin)["virtual-size"])') / 1048576 * 9 / 10 ))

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

"${QEMU[@]}" "${ACCEL[@]}" -m 1024 -smp "$SMP" -nographic "${SERIAL[@]}" -monitor none \
  -drive if=pflash,format=raw,readonly=on,file="$FW_CODE" \
  -drive if=pflash,format=raw,file="$WORK/vars.fd" \
  -drive if=none,id=root,format=qcow2,file="$WORK/disk.qcow2" "${DISK_DEV[@]}" \
  -smbios "type=1,manufacturer=Amazon EC2,product=t3.micro,uuid=ec2e1916-9099-7caf-fd21-012345abcdef,serial=ec2e1916-9099-7caf-fd21-012345abcdef" \
  -smbios "type=2,manufacturer=Amazon EC2,asset=$IID" \
  -netdev "user,id=n0,net=169.254.169.0/24,guestfwd=tcp:169.254.169.254:80-cmd:$WORK/imds,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" \
  -device virtio-net-pci,netdev=n0,mac=$MAC,romfile= &
QPID=$!

# First boot: accept and pin the host key; later connections require the same key.
# Keepalives + a hard timeout per call: a session opened just before a reboot must not hang
# (slirp keeps the host side of the TCP connection open after the guest goes away).
SSH_OPTS=(-i "$WORK/key" -p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=30 -o LogLevel=ERROR
          -o ServerAliveInterval=5 -o ServerAliveCountMax=6
          -o UserKnownHostsFile="$WORK/known_hosts" -o StrictHostKeyChecking=accept-new)
gssh() { local t=$1; shift; timeout "$t" ssh "${SSH_OPTS[@]}" "$TEST_USER@127.0.0.1" "$@"; }  # gssh <secs> <cmd...>

# wait_boot <previous boot id or ""> -> prints the new boot id
wait_boot() {
  local id start=$SECONDS
  while (( SECONDS - start < TIMEOUT )); do
    kill -0 "$QPID" 2>/dev/null || fail "QEMU exited before SSH came up"
    if id=$(gssh 60 cat /proc/sys/kernel/random/boot_id 2>"$WORK/ssh.err") && [[ -n "$id" && "$id" != "$1" ]]; then
      echo "$id"; return 0
    fi
    grep -q 'REMOTE HOST IDENTIFICATION HAS CHANGED' "$WORK/ssh.err" && fail "SSH host key changed across reboot"
    sleep 2
  done
  fail "no SSH login within ${TIMEOUT}s (last error: $(tail -1 "$WORK/ssh.err"))"
}

GUEST_ENV=$(printf '%s=%q ' SAL_USER "$TEST_USER" SAL_KERNEL "$TEST_KERNEL" \
  SAL_APT_HOST "$TEST_APT_HOST" SAL_INIT "$TEST_INIT" SAL_NO_MODULES "${TEST_NO_MODULES:-}" SAL_NO_PING "${TEST_NO_PING:-}")   # quoted for the guest's shell
guest_checks() {  # guest_checks <first|second>
  gssh 900 "$GUEST_ENV" bash -s -- "$1" "$HOSTNAME_WANT" "$IID" "$ROOT_DEV" "$MIN_ROOT_MIB" us-east-1 ntp.ubuntu.com \
    < "$ROOT_DIR/tests/guest-checks.sh" || fail "guest checks failed on $1 boot"
}

T0=$SECONDS
BOOT1=$(wait_boot "")
echo "=== first boot: SSH up after $((SECONDS - T0))s ($DISK root disk) ==="
guest_checks first

REQUESTS1=$(wc -l < "$WORK/imds.log")
T0=$SECONDS
gssh 30 sudo -n systemctl reboot || true
BOOT2=$(wait_boot "$BOOT1")
REQUESTS2=$(( $(wc -l < "$WORK/imds.log") - REQUESTS1 ))
echo "=== second boot: SSH up after $((SECONDS - T0))s, host key unchanged ==="
guest_checks second
pgrep -f "imds.py - $WORK/" >/dev/null && fail "IMDS connections of the guest were left open"

gssh 30 sudo -n systemctl poweroff || true
for ((i=0; i<60; i++)); do kill -0 "$QPID" 2>/dev/null || break; sleep 1; done
kill -0 "$QPID" 2>/dev/null && fail "guest did not power off within 60s"
wait "$QPID" || true; QPID=

# Host-side checks.
echo "--- IMDS requests ---"; sort "$WORK/imds.log" | uniq -c
grep -q ' 401$' "$WORK/imds.log" && fail "a client queried IMDS without a token (IMDSv1 fallback)"
# sal-init knows the instance by its SMBIOS id, so an instance that is set up needs nothing from IMDS.
[[ $TEST_INIT != sal-init || $REQUESTS2 -eq 0 ]] || fail "sal-init made $REQUESTS2 IMDS request(s) on the second boot"
# The user can check the host key we connected to against the console output.
FP=$(ssh-keygen -lf "$WORK/known_hosts" | awk 'NR == 1 {print $2}')
sed -n '/BEGIN SSH HOST KEY FINGERPRINTS/,/END SSH HOST KEY FINGERPRINTS/p' "$WORK/serial.log" | grep -aqF "$FP" ||
  fail "the host key's fingerprint ($FP) is not on the serial console"
grep -aq 'Linux version' "$WORK/serial.log" || fail "no kernel output on the serial console"
echo "BOOT TEST PASSED ($ARCH, $DISK, boots $BOOT1 -> $BOOT2)"
