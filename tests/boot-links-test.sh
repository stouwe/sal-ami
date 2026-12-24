#!/bin/bash
# Tests lib/static-boot-links.sh, the kernel hook of images without an initramfs, on an empty /boot.
# Usage: tests/boot-links-test.sh
set -euo pipefail
HOOK=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/static-boot-links.sh
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/bin"; printf '#!/bin/sh\n' > "$WORK/bin/logger"; chmod +x "$WORK/bin/logger"   # not into this host's log

FAILS=0
check() { if [[ "$3" == "$2" ]]; then echo "PASS $1"; else echo "FAIL $1: got '$3', want '$2'"; FAILS=$((FAILS + 1)); fi; }
new_case() { echo "--- $1 ---"; rm -rf "${WORK:?}/boot"; mkdir "$WORK/boot"; }
hook() { PATH=$WORK/bin:$PATH SAL_AMI_BOOT=$WORK/boot SAL_AMI_CONF=$WORK/conf sh "$HOOK" "$1" "/boot/vmlinuz-$1" > "$WORK/log" 2>&1 || check "hook $1: exit code" 0 $?; }
# add <version> [<option>...]: installs a kernel that has these options as modules
add() {
  local o v=$1 needed; shift
  touch "$WORK/boot/vmlinuz-$v"
  needed=$(sed -n 's/^NEEDED="\(.*\)"$/\1/p' "$HOOK")
  for o in $needed; do
    if [[ " $* " == *" $o "* ]]; then echo "CONFIG_$o=m"; else echo "CONFIG_$o=y"; fi
  done > "$WORK/boot/config-$v"
  hook "$v"
}
remove() { rm "$WORK/boot/vmlinuz-$1" "$WORK/boot/config-$1"; hook "$1"; }
links() { check "$1" "$2" "$(readlink "$WORK/boot/vmlinuz" "$WORK/boot/vmlinuz.old" | sed 's/^vmlinuz-//' | xargs)"; }
warned() { check "warns: $1" yes "$(grep -q -- "$1" "$WORK/log" && echo yes || cat "$WORK/log")"; }

new_case "kernels that boot"
add 7.0.0-9-aws;  links "the only one, twice" "7.0.0-9-aws 7.0.0-9-aws"
add 7.0.0-10-aws; links "a new one goes first" "7.0.0-10-aws 7.0.0-9-aws"
check "no warnings" "" "$(grep '^W:' "$WORK/log" || true)"
hook 7.0.0-9-aws; links "the previous one is configured again: no change" "7.0.0-10-aws 7.0.0-9-aws"
add 7.0.0-8-aws;  links "an older one installed last goes first" "7.0.0-8-aws 7.0.0-10-aws"
remove 7.0.0-8-aws; links "removed: the newest takes its place" "7.0.0-10-aws 7.0.0-9-aws"
remove 7.0.0-10-aws; links "removed: the one left, twice" "7.0.0-9-aws 7.0.0-9-aws"

add 7.0.0-8-aws; add 7.0.0-9-aws; add 7.0.0-10-aws; add 7.0.0-11-aws; remove 7.0.0-11-aws
links "four, the last one removed: the newest two" "7.0.0-10-aws 7.0.0-9-aws"

new_case "a kernel that doesn't"
add 7.0.0-9-aws; add 7.0.0-10-aws
add 7.0.0-50-generic BLK_DEV_NVME EXT4_FS; links "is not used" "7.0.0-10-aws 7.0.0-9-aws"
warned "kernel 7.0.0-50-generic can't boot"; warned "CONFIG_BLK_DEV_NVME=y CONFIG_EXT4_FS=y$"
warned "next boot uses 7.0.0-10-aws"
add 7.0.0-11-aws; links "a good one after it goes first" "7.0.0-11-aws 7.0.0-10-aws"
remove 7.0.0-11-aws; links "good ones removed" "7.0.0-10-aws 7.0.0-9-aws"
remove 7.0.0-9-aws; links "never takes the free place" "7.0.0-10-aws 7.0.0-10-aws"
remove 7.0.0-10-aws; warned "CAN'T BOOT AGAIN"
add 7.0.0-9-aws; links "a good one again" "7.0.0-9-aws 7.0.0-9-aws"
remove 7.0.0-50-generic; links "the bad one removed" "7.0.0-9-aws 7.0.0-9-aws"; check "no warnings" "" "$(grep '^W:' "$WORK/log" || true)"

new_case "links on a kernel that doesn't boot (made by hand, or by linux-base)"
add 7.0.0-9-aws; add 7.0.0-50-generic BLK_DEV_NVME
ln -sfn vmlinuz-7.0.0-50-generic "$WORK/boot/vmlinuz"; hook 7.0.0-50-generic
links "corrected" "7.0.0-9-aws 7.0.0-9-aws"

new_case "a kernel without its configuration"
add 7.0.0-9-aws; touch "$WORK/boot/vmlinuz-6.1"; hook 6.1
links "is not used" "7.0.0-9-aws 7.0.0-9-aws"; warned "lacks: a readable .*config-6.1"

new_case "an image that does without some of the drivers (debian-nano)"
printf "WITHOUT=VIRTIO_BLK VIRTIO_PCI DEVTMPFS_MOUNT\nKERNEL=linux-image-cloud-amd64\n" > "$WORK/conf"
add 6.12.1-cloud VIRTIO_BLK VIRTIO_PCI DEVTMPFS_MOUNT; links "a kernel without those is used" "6.12.1-cloud 6.12.1-cloud"
check "no warnings" "" "$(grep '^W:' "$WORK/log" || true)"
add 6.12.2 VIRTIO_BLK BLK_DEV_NVME; links "one that lacks another is not" "6.12.1-cloud 6.12.1-cloud"
warned "lacks: CONFIG_BLK_DEV_NVME=y$"
remove 6.12.1-cloud; warned "such as linux-image-cloud-amd64"
rm "$WORK/conf"; new_case "the same without that file"
add 6.12.1-cloud VIRTIO_BLK; warned "lacks: CONFIG_VIRTIO_BLK=y$"; warned "such as linux-image-aws"

[[ $FAILS -eq 0 ]] && echo "BOOT LINKS TESTS PASSED" || echo "BOOT LINKS TESTS FAILED: $FAILS"
exit $((FAILS > 0))
