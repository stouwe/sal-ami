#!/bin/sh
# Kernel hook of images without an initramfs (STATIC_BOOT, lib/bootloader.sh): keeps /boot/vmlinuz and
# /boot/vmlinuz.old, which GRUB boots, on kernels that can mount the root filesystem by themselves. Installed as
# /etc/kernel/{postinst,postrm}.d/00-sal-ami-boot-links; run with the kernel version as $1 after a kernel was
# installed, upgraded or removed.
#
# This replaces linux-base's links (do_symlinks = no in /etc/kernel-img.conf): those point at the kernel
# installed last, whatever it is. Nothing else changes the links, so if this doesn't run, the old ones stay.
# 00: before other hooks, because the first one that fails stops the rest. Never fails itself, for the same reason.

# What has to be built in to get from GRUB to the first module on the root filesystem. tests/check-image.sh reads
# this list too.
NEEDED="EFI_STUB PCI ACPI BLK_DEV_NVME VIRTIO_PCI VIRTIO_BLK EFI_PARTITION EXT4_FS DEVTMPFS DEVTMPFS_MOUNT"
# Overridable for tests/boot-links-test.sh.
BOOT=${SAL_AMI_BOOT:-/boot}
CONF=${SAL_AMI_CONF:-/etc/kernel/sal-ami-boot-links.conf}
# What an image may set in that file (STATIC_BOOT_CONF in its config.sh; tests/check-image.sh compares the two).
setting() { sed -n "s/^$1=//p" "$CONF" 2>/dev/null; }
WITHOUT=$(setting WITHOUT)   # options of NEEDED it does without. Not set: none, all are needed
KERNEL=$(setting KERNEL)     # a package with a kernel that boots here, for the warning at the end

say() { echo "$*" >&2; logger -t sal-ami-boot-links -- "$*" 2>/dev/null; }
lacks() {  # lacks <version>: what this kernel is missing, or nothing
  [ -f "$BOOT/config-$1" ] || { printf ' a readable %s' "$BOOT/config-$1"; return; }
  for o in $NEEDED; do
    case " $WITHOUT " in *" $o "*) continue ;; esac
    grep -qx "CONFIG_$o=y" "$BOOT/config-$1" || printf ' CONFIG_%s=y' "$o"
  done
}
boots() { [ -n "$1" ] && [ -f "$BOOT/vmlinuz-$1" ] && [ -z "$(lacks "$1")" ]; }
linked() { readlink "$BOOT/$1" | sed 's/.*vmlinuz-//'; }
point() {  # point <link> <version>, in one step
  [ "$(readlink "$BOOT/$1")" != "vmlinuz-$2" ] || return 0
  ln -sfn "vmlinuz-$2" "$BOOT/$1.new" && mv -fT "$BOOT/$1.new" "$BOOT/$1" && echo "I: $BOOT/$1 is now vmlinuz-$2"
}

# By priority: a kernel that was just installed, the two of before, all others from new to old. The first two boot.
current=$(linked vmlinuz); previous=$(linked vmlinuz.old)
new=${1:-}; case $new in "$current"|"$previous") new='' ;; esac
first='' second=''
for v in "$new" "$current" "$previous" $(for f in "$BOOT"/vmlinuz-*; do echo "${f##*/vmlinuz-}"; done | sort -rV); do
  boots "$v" || continue
  if [ -z "$first" ]; then first=$v; elif [ "$v" != "$first" ]; then second=$v; break; fi
done

if [ -n "$first" ]; then
  # In this order, GRUB finds a kernel that boots at any moment.
  point vmlinuz.old "${second:-$first}"; point vmlinuz "$first"
fi
if [ -n "${1:-}" ] && [ -f "$BOOT/vmlinuz-$1" ] && ! boots "$1"; then
  say "W: kernel $1 can't boot on this image and will not be used. There is no initrd, and the kernel lacks:$(lacks "$1")"
  modules=" linux-modules-$1"; [ -e "/var/lib/dpkg/info/linux-modules-$1.list" ] || modules=''   # Ubuntu has these apart
  [ -z "$first" ] || say "W: the next boot uses $first. To remove the other one: apt purge linux-image-$1$modules"
fi
[ -n "$first" ] ||
  say "W: THIS INSTANCE CAN'T BOOT AGAIN: no installed kernel has the drivers for it built in. Before a reboot: install one, such as ${KERNEL:-linux-image-aws}"
exit 0
