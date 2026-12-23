# Bootloader steps. Sourced by build.sh; uses DISTRO, GRUB_PKG, GRUB_TARGET, MNT, ROOT_UUID, EFI_UUID.

# Must run before bootstrap_packages.
# grub's postinst hooks run during kernel install; give them a sane config first.
bootloader_defaults() {
  # GRUB's serial terminal: x86 only. GRUB's "serial" there means the 16550 port com0; arm64-efi
  # has no com0 ("serial port `com0' isn't found") and its firmware console (ConOut) already
  # includes the UART. The kernel console= args cover both arches.
  local grub_terminal=""
  if [[ $ARCH == amd64 ]]; then
    grub_terminal='GRUB_TERMINAL="console serial"
GRUB_SERIAL_COMMAND="serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1"'
  else
    grub_terminal='GRUB_TERMINAL=console'
  fi
  cat > "$MNT/etc/default/grub" <<EOT
GRUB_DEFAULT=0
GRUB_TIMEOUT=0
GRUB_DISTRIBUTOR=$DISTRO
GRUB_CMDLINE_LINUX="root=UUID=$ROOT_UUID console=tty0 console=ttyS0,115200n8 nvme_core.io_timeout=4294967295"
GRUB_CMDLINE_LINUX_DEFAULT=""
GRUB_DISABLE_OS_PROBER=true
GRUB_DISABLE_RECOVERY=true
$grub_terminal
EOT
  # A GRUB package upgrade on an instance runs grub-install by itself. It must not write NVRAM boot entries
  # either (principle 7). It does have to update the fallback loader, the one bootloader_install puts in
  # EFI/BOOT: a loader older than the modules in /boot/grub may not boot. Ubuntu's package does that by
  # default, Debian's needs a setting (distros/debian/config.sh). Both also write an unused copy to EFI/<distro>.
  echo "$GRUB_PKG grub2/update_nvram boolean false" | chroot "$MNT" debconf-set-selections
  initramfs_config
}

# Replace initramfs-tools' default MODULES=most, which copies every storage, network, HID and filesystem
# driver, with a short list: that is ~9 MB off every initrd, and a kernel upgrade writes a new one while
# the old one is still there. The drivers the root disk needs are listed even where they are built in
# (all of them in Ubuntu's aws kernel): in Debian's cloud kernel virtio_blk and virtio_scsi are modules, so
# without them in the initrd it can't boot from a virtio disk. MODULES=dep is not an option: it would copy
# what the build host has. The config is in /etc, so kernel upgrades use it too. Packages for a root on LVM, RAID or LUKS
# add their modules with hooks of their own.
initramfs_config() {
  mkdir -p "$MNT/etc/initramfs-tools/conf.d" "$MNT/etc/initramfs-tools/hooks"
  cat > "$MNT/etc/initramfs-tools/conf.d/sal-ami.conf" <<'EOT'
# Only what /etc/initramfs-tools/hooks/sal-ami lists; delete this file for all drivers.
MODULES=list
# Ubuntu's default is zstd level 1; 9 makes each initrd about 13% smaller for less than a second of work.
# Debian's default is 9 already.
COMPRESSLEVEL=9
EOT
  # A hook, not /etc/initramfs-tools/modules: modules named there are loaded on every boot, these only
  # when udev or mount asks for them.
  cat > "$MNT/etc/initramfs-tools/hooks/sal-ami" <<'EOT'
#!/bin/sh
[ "$1" = prereqs ] && exit 0
. /usr/share/initramfs-tools/hook-functions
# Root disk: EBS and instance store, QEMU/virtio. ena: for hooks that need the network early.
manual_add_modules nvme virtio_pci virtio_blk virtio_scsi ena
# Root filesystem: what people move the root to, not only the ext4 it ships with.
manual_add_modules ext4 xfs btrfs
EOT
  chmod +x "$MNT/etc/initramfs-tools/hooks/sal-ami"
}

# Must run after bootstrap_packages.
bootloader_install() {
  chroot "$MNT" update-initramfs -u -k all
  chroot "$MNT" update-grub
  # grub-mkconfig probes the *host* for the root device; force our UUID, drop device paths.
  sed -i "s|root=UUID=[A-Fa-f0-9-]*|root=UUID=$ROOT_UUID|g; s| root=/dev/[^ \"]*||g" "$MNT/boot/grub/grub.cfg"
  chroot "$MNT" grub-install --target="$GRUB_TARGET" --efi-directory=/boot/efi --no-nvram --removable

  # Locate the ESP by UUID so the image boots regardless of disk enumeration order.
  cat > "$MNT/boot/efi/EFI/BOOT/grub.cfg" <<EOT
search --no-floppy --fs-uuid --set=root $EFI_UUID
set prefix=(\$root)/grub
configfile \$prefix/grub.cfg
EOT
  grep -q "$ROOT_UUID" "$MNT/boot/grub/grub.cfg" || { echo "grub.cfg lacks root UUID" >&2; exit 1; }
}
