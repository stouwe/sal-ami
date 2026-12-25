#!/bin/bash
# Does the initrd wait for udev before it hands over to the real system? Boots the image's own kernel and initrd in QEMU
# while udev is still handling events (doc/debian.md, "The handover from the initrd"). Without the wait, run-init
# sometimes fails and the kernel panics. That takes luck, so the test doesn't rely on it: it looks which udev processes
# are left after the last script of the initrd.
#
# To get there it adds files to a copy of the initrd: rules that make some events slow, and in the list of scripts
# (init-bottom/ORDER) a line that starts those events before the script "udev" stops the daemon, and two that look for udev
# processes, right after that script and at the end. Newer releases first wait until udev has nothing to do, in the script
# "udev". Here that is left out, because an event can also come right after it.
#
# Usage: tests/udev-handover.sh <distro> <release> <arch>
# Env:   BOOTS (default 5), KEEP (keep the consoles in this directory),
#        SLOW (seconds the longest event takes, default 0.3; more than 10 tests what happens when the wait is over),
#        OUT_DIR (build directory, default out/<distro>-<release>-<arch>)
# Exit:  0 passed, or the image doesn't need it; 1 a udev process was left, or the kernel panicked; 2 the test could not run
# amd64 only: the QEMU machine and the names of the partitions are those of amd64. The script it tests is the same on arm64.
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}; RELEASE=${2:?}; ARCH=${3:?}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMG=$(realpath -m "${OUT_DIR:-$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH}")/image.raw
[[ -f $IMG ]] || { echo "missing $IMG; run build.sh first" >&2; exit 1; }
[[ $ARCH == amd64 ]] || { echo "amd64 only" >&2; exit 1; }
# shellcheck source=/dev/null
source "$ROOT_DIR/distros/$DISTRO/config.sh"
if [[ ${STATIC_BOOT:-0} == 1 ]]; then echo "SKIP: $DISTRO has no initrd"; exit 0; fi

# From here on, a command that fails says nothing about how the initrd hands over.
trap 'echo "UDEV HANDOVER TEST COULD NOT RUN (line $LINENO)" >&2; exit 2' ERR
W=$(mktemp -d -p "${IMG%/*}"); trap 'rm -rf "$W"' EXIT   # next to the image: QEMU's temporary disks are not for /tmp
export TMPDIR=$W   # QEMU writes the guest's changes there (snapshot=on)
FS="$IMG?offset=$(( $(sgdisk -i 2 "$IMG" | awk '/^First sector/ {print $3}') * 512 ))"
fs() { debugfs -R "$1" "$FS" 2>/dev/null; }
KVER=$(fs 'ls -p /boot' | awk -F/ 'sub(/^vmlinuz-/, "", $6) {print $6}' | sort -V | tail -n 1)
fs "dump /boot/vmlinuz-$KVER $W/vmlinuz"; fs "dump /boot/initrd.img-$KVER $W/initrd"
UUID=$(fs 'stats -h' | awk '/^Filesystem UUID/ {print $3}')

unmkinitramfs "$W/initrd" "$W/unpacked"
# A run-init that is busybox (Ubuntu) ignores what it can't delete, so there it does no harm if udev is still busy.
bin=$(dirname "$(find "$W/unpacked" -path '*/bin/run-init')")
if cmp -s "$bin/run-init" "$bin/busybox"; then echo "SKIP: this initrd's run-init is busybox"; exit 0; fi
scripts=$(find "$W/unpacked" -type d -path '*/scripts/init-bottom')   # below main/ if there is microcode
new=$W/new; mkdir -p "$new/scripts/init-bottom" "$new/usr/lib/udev/rules.d"
cat > "$new/scripts/test-udev-left" <<'EOT'
#!/bin/sh
n=0
for p in /proc/[0-9]*; do [ "$p/exe" -ef /lib/systemd/systemd-udevd ] && n=$((n + 1)); done
echo "TEST $1: $n udev processes"
EOT
chmod +x "$new/scripts/test-udev-left"
sed -E 's/^udevadm settle.*/:/' "$scripts/udev" > "$new/scripts/init-bottom/udev"; chmod +x "$new/scripts/init-bottom/udev"
# shellcheck disable=SC2016  # for the initrd's shell
{ echo 'for d in block/nvme0n1p1 block/nvme0n1p2 block/nvme0n1p3 tty/tty0; do echo change > "/sys/class/$d/uevent"; done; sleep 0.02'
  sed 's|^/scripts/init-bottom/udev .*|&\n/scripts/test-udev-left after-udev|' "$scripts/ORDER"
  echo '/scripts/test-udev-left at-the-end'; } > "$new/scripts/init-bottom/ORDER"
# The partitions' events end around the time that run-init is at work (measured: some 45 ms after the start), and write some
# 20 files, directories and links: without the wait that sometimes gives the panic. The long event is still busy then in any
# case.
for n in 1 2 3; do
  echo "ACTION==\"change\", KERNEL==\"nvme0n1p$n\", PROGRAM=\"/usr/bin/sleep 0.0$((34 + 3 * n))\""
done > "$new/usr/lib/udev/rules.d/61-test-slow.rules"
echo "ACTION==\"change\", KERNEL==\"tty0\", PROGRAM=\"/usr/bin/sleep ${SLOW:-0.3}\"" >> "$new/usr/lib/udev/rules.d/61-test-slow.rules"
truncate -s %512 "$W/initrd"   # the kernel unpacks one archive after the other
(cd "$new" && find . -type f | sed 's|^\./||' | cpio -o -H newc --quiet) >> "$W/initrd"

accel=(-accel tcg -cpu max); if [[ -w /dev/kvm ]]; then accel=(-enable-kvm -cpu host); fi
boot() {  # boot <number>: one boot; prints a line, and sets result to ok, FAILED or COULD NOT RUN with the reason
  local log=$W/console-$1 left busy
  # In place of the system's init: say that we got there, and switch off.
  timeout 120 qemu-system-x86_64 -machine q35 "${accel[@]}" -m 1024 -smp 2 -display none -monitor none -nic none -no-reboot \
    -serial "file:$log" -kernel "$W/vmlinuz" -initrd "$W/initrd" \
    -drive "if=none,id=root,format=raw,snapshot=on,file=$IMG" -device nvme,drive=root,serial=sal-root \
    -append "root=UUID=$UUID ro console=ttyS0,115200n8 panic=-1 init=/bin/sh -- -c \"echo TEST handover done > /dev/kmsg; echo o > /proc/sysrq-trigger; sleep 9\"" || true
  touch "$log"   # not there if QEMU didn't start
  busy=$(sed -nE 's/.*TEST after-udev: ([0-9]+) .*/\1/p' "$log"); left=$(sed -nE 's/.*TEST at-the-end: ([0-9]+) .*/\1/p' "$log")
  if grep -aq 'Kernel panic' "$log"; then result="FAILED: kernel panic ($(grep -aoE 'run-init: .*' "$log" | tr -d '\r' | head -n 1 || true))"
  elif [[ ${left:-0} != 0 ]]; then result="FAILED: udev was not gone"
  elif ! grep -aq '[]] TEST handover done' "$log"; then result="COULD NOT RUN: the system's init did not start"
  elif [[ ${busy:-0} == 0 || -z $left ]]; then result="COULD NOT RUN: udev had nothing to do"
  else result=ok; fi
  echo "boot $1: $result; udev processes after the script \"udev\": ${busy:-?}, at the end: ${left:-?}"
}
failed=0 not_run=0
for ((n = 1; n <= ${BOOTS:-5}; n++)); do
  for _ in 1 2 3; do   # on a busy host the events can be over too soon
    boot "$n"
    [[ $result == *"nothing to do" ]] || break
  done
  if [[ -n ${KEEP:-} ]]; then mkdir -p "$KEEP"; cp "$W/console-$n" "$KEEP/"; fi
  [[ $result != ok ]] || continue
  if [[ $result == FAILED* ]]; then failed=$((failed + 1)); else not_run=$((not_run + 1)); fi
  if [[ $((failed + not_run)) == 1 ]]; then echo "--- its console ---"; tail -n 30 "$W/console-$n"; echo "---"; fi
done
if [[ $failed != 0 ]]; then echo "UDEV HANDOVER TEST FAILED: $failed of ${BOOTS:-5} boots"; exit 1; fi
if [[ $not_run != 0 ]]; then echo "UDEV HANDOVER TEST COULD NOT RUN: $not_run of ${BOOTS:-5} boots"; exit 2; fi
echo "UDEV HANDOVER TEST PASSED (${BOOTS:-5} boots)"
