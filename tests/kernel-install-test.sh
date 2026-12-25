#!/bin/bash
# Tests the kernel-install plugins of distros/amazonlinux on an empty /boot, with made-up ones in the place of Amazon's and dracut's.
# Usage: tests/kernel-install-test.sh
set -euo pipefail
export LC_ALL=C
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/distros/amazonlinux
R=$(mktemp -d); trap 'rm -rf "$R"' EXIT
mkdir "$R/bin"; printf '#!/bin/sh\necho "$@" >> "%s/restorecon.log"\nexit 1\n' "$R" > "$R/bin/restorecon"; chmod +x "$R/bin/restorecon"

FAILS=0
check() { if [[ "$3" == "$2" ]]; then echo "PASS $1"; else echo "FAIL $1: got '$3', want '$2'"; FAILS=$((FAILS + 1)); fi; }
entries() { (cd "$R/boot/loader/entries"; find . -type f -printf '%f\n' | sort | xargs); }
plugin() { PATH=$R/bin:$PATH SAL_AMI_ROOT=$R bash "$DIR/$1" "${@:2}" || check "$1 ${*:2}: exit code" 0 $?; }

# install <version> [full]: what "kernel-install add" does; with "full", dracut fails, and no plugin after it runs.
install() {
  local v=$1 f
  mkdir -p "$R/lib/modules/$v/kernel" "$R/boot/loader/entries"
  for f in vmlinuz System.map config; do echo "$f $v" > "$R/lib/modules/$v/$f"; done
  add "$@"
}
add() {
  local v=$1 f
  for f in vmlinuz System.map config; do rm -f "$R/boot/$f-$v"; cp "$R/lib/modules/$v/$f" "$R/boot/$f-$v"; done   # 20-grub.install
  echo "linux /boot/vmlinuz-$v" > "$R/boot/loader/entries/ffff-$v.conf"
  plugin 30-sal-ami.install add "$v" "/boot/ffff/$v" "/lib/modules/$v/vmlinuz"
  if [[ ${2:-} == full ]]; then [[ -s $R/boot/initramfs-$v.img ]] || : > "$R/boot/initramfs-$v.img"; return; fi   # 50-dracut.install
  echo initramfs > "$R/boot/initramfs-$v.img"
  plugin 99-sal-ami.install add "$v" "/boot/ffff/$v" "/lib/modules/$v/vmlinuz"
}
remove() {   # 20-grub.install removes the kernel and its entry, 50-dracut.install the initramfs
  local v=$1
  rm -f "$R/boot/loader/entries/ffff-$v.conf" "$R"/boot/*-"$v" "$R/boot/initramfs-$v.img"
  plugin 30-sal-ami.install remove "$v"; plugin 99-sal-ami.install remove "$v"
}

install 6.18.1
check "a kernel gets its entry" "ffff-6.18.1.conf" "$(entries)"
check "one file with two names" "2 2 2" "$(cd "$R/boot"; stat -c %h vmlinuz-6.18.1 System.map-6.18.1 config-6.18.1 | xargs)"
check "labelled by their names in /boot" "$R/boot/vmlinuz-6.18.1 $R/boot/System.map-6.18.1 $R/boot/config-6.18.1" "$(xargs < "$R/restorecon.log")"
check "of the right content" "vmlinuz 6.18.1" "$(cat "$R/boot/vmlinuz-6.18.1")"
install 6.18.2 full
check "no initramfs: GRUB doesn't see the entry, and still has the old one" "ffff-6.18.1.conf ffff-6.18.2.conf.pending" "$(entries)"
add 6.18.2 full
check "again, with an empty initramfs: still not" "ffff-6.18.1.conf ffff-6.18.2.conf.pending" "$(entries)"
remove 6.18.2
check "removed without ever having had an initramfs: nothing is left of it" "ffff-6.18.1.conf" "$(entries)"
install 6.18.2 full
plugin 99-sal-ami.install add 6.18.2
check "the last plugin runs, but there is still no initramfs" "ffff-6.18.1.conf ffff-6.18.2.conf.pending" "$(entries)"
add 6.18.2
check "kernel-install again: the entry is there" "ffff-6.18.1.conf ffff-6.18.2.conf" "$(entries)"
add 6.18.2 full
check "again, on a full disk: it has an initramfs, so it keeps the entry" "ffff-6.18.1.conf ffff-6.18.2.conf" "$(entries)"
remove 6.18.2
check "removed: nothing is left of it" "ffff-6.18.1.conf" "$(entries)"
install 6.18.10; install 6.18.1-1
check "versions that begin alike" "ffff-6.18.1-1.conf ffff-6.18.1.conf ffff-6.18.10.conf" "$(entries)"
remove 6.18.1
check "only its own entry" "ffff-6.18.1-1.conf ffff-6.18.10.conf" "$(entries)"
plugin 30-sal-ami.install add; plugin 99-sal-ami.install add; plugin 30-sal-ami.install add 9.9
check "without a version, or a kernel: nothing" "ffff-6.18.1-1.conf ffff-6.18.10.conf" "$(entries)"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
