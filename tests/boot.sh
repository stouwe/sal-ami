#!/bin/bash
# Boot an image under QEMU/OVMF and wait for a cloud-init smoke marker on serial.
# Disk is presented as NVMe (like Nitro). Image is never modified (snapshot=on).
# Usage: tests/boot.sh <distro> <release> <arch>
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}; RELEASE=${2:?}; ARCH=${3:?}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH"
IMG="$OUT/image.raw"
TIMEOUT=${TIMEOUT:-240}
[[ -f "$IMG" ]] || { echo "missing $IMG; run build.sh first" >&2; exit 1; }

case "$ARCH" in
  amd64) QEMU=(qemu-system-x86_64 -machine q35)
         FW_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd; FW_VARS=/usr/share/OVMF/OVMF_VARS_4M.fd ;;
  arm64) QEMU=(qemu-system-aarch64 -machine virt -cpu max)
         FW_CODE=/usr/share/AAVMF/AAVMF_CODE.fd;  FW_VARS=/usr/share/AAVMF/AAVMF_VARS.fd ;;
esac
[[ -w /dev/kvm && "$(uname -m)" == "$([[ $ARCH == amd64 ]] && echo x86_64 || echo aarch64)" ]] \
  && ACCEL=(-enable-kvm -cpu host) || ACCEL=(-cpu max)

WORK=$(mktemp -d); QPID=; IPID=; trap 'rm -rf "$WORK"' EXIT
cp "$FW_VARS" "$WORK/vars.fd"

# EC2 IMDSv2 shim: guest reaches 169.254.169.254:80 via slirp guestfwd -> local python server.
ssh-keygen -q -t ed25519 -N '' -f "$WORK/key" -C smoke
cat > "$WORK/user-data" <<'EOT'
#cloud-config
hostname: smoke-host
runcmd:
  - |
    {
      echo "SMOKE: kernel=$(uname -r)"
      echo "SMOKE: root=$(findmnt -no SOURCE,SIZE /)"
      echo "SMOKE: datasource=$(cloud-init query v1.cloud_name 2>&1)"
      echo "SMOKE: instance-id=$(cloud-init query instance_id 2>&1)"
      echo "SMOKE: hostname=$(hostname)"
      echo "SMOKE: ssh-key=$(grep -c smoke /home/ubuntu/.ssh/authorized_keys 2>&1)"
      echo "SMOKE: failed-units=$(systemctl --failed --no-legend | wc -l)"
      echo "SMOKE: resolved=$(systemctl is-active systemd-resolved)"
      echo "SMOKE_OK"
    } > /run/smoke.txt
    for t in ttyS0 ttyAMA0; do cat /run/smoke.txt > /dev/$t 2>/dev/null || true; done
power_state: {mode: poweroff, timeout: 5}
EOT
python3 "$ROOT_DIR/tests/imds.py" "$WORK/port" "$WORK/user-data" "$WORK/key.pub" "$WORK/imds.log" &
IPID=$!
trap 'kill $QPID $IPID 2>/dev/null || true; rm -rf "$WORK"' EXIT
while [[ ! -s "$WORK/port" ]]; do sleep 0.1; done
IMDS_PORT=$(cat "$WORK/port")

"${QEMU[@]}" "${ACCEL[@]}" -m 1024 -smp 2 -nographic -serial "file:$WORK/serial.log" -monitor none \
  -drive if=pflash,format=raw,readonly=on,file="$FW_CODE" \
  -drive if=pflash,format=raw,file="$WORK/vars.fd" \
  -drive if=none,id=root,format=raw,file="$IMG",snapshot=on -device nvme,drive=root,serial=sal-root,bootindex=0 \
  -smbios "type=1,manufacturer=Amazon EC2,product=t3.micro,uuid=ec2e1916-9099-7caf-fd21-012345abcdef,serial=ec2e1916-9099-7caf-fd21-012345abcdef" \
  -netdev "user,id=n0,net=169.254.169.0/24,guestfwd=tcp:169.254.169.254:80-tcp:127.0.0.1:$IMDS_PORT" \
  -device virtio-net-pci,netdev=n0,romfile= &
QPID=$!

for ((i=0; i<TIMEOUT; i++)); do
  if grep -q '^SMOKE_OK' "$WORK/serial.log" 2>/dev/null; then
    [[ -n "${KEEP_LOG:-}" ]] && cp "$WORK/serial.log" "$KEEP_LOG"
    grep -a '^SMOKE' "$WORK/serial.log"
    echo "--- IMDS requests ---"; sort "$WORK/imds.log" | uniq -c
    grep -aq 'SMOKE: datasource=aws' "$WORK/serial.log" && grep -aq 'SMOKE: ssh-key=1' "$WORK/serial.log" \
      || { echo "BOOT OK but cloud-init did not use the EC2 datasource / apply keys" >&2; exit 1; }
    echo "BOOT TEST PASSED (${i}s)"; exit 0
  fi
  kill -0 $QPID 2>/dev/null || break
  sleep 1
done
[[ -n "${KEEP_LOG:-}" ]] && cp "$WORK/serial.log" "$KEEP_LOG"
echo "BOOT TEST FAILED; serial log tail:" >&2; tail -n 60 "$WORK/serial.log" >&2; exit 1
