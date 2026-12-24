# Bootloader steps. Sourced by build.sh; uses DISTRO, GRUB_PKG, GRUB_TARGET, MNT, ROOT_UUID, EFI_UUID,
# ROOT_PARTUUID and the distro config's STATIC_BOOT (1: no GRUB packages and no initramfs in the image), and with
# that STATIC_BOOT_CONF (settings of static-boot-links.sh) and STATIC_BOOT_ARGS (more kernel arguments).
# bootloader_install sets GRUB_VERSION, the version of the GRUB binary on the ESP, for the manifest.

# Must run before bootstrap_packages.
# grub's postinst hooks run during kernel install; give them a sane config first.
bootloader_defaults() {
  [[ ${STATIC_BOOT:-0} == 0 ]] || return 0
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
  if [[ ${STATIC_BOOT:-0} == 1 ]]; then bootloader_install_static; return; fi
  chroot "$MNT" update-initramfs -u -k all
  chroot "$MNT" update-grub
  # grub-mkconfig probes the *host* for the root device; force our UUID, drop device paths.
  sed -i "s|root=UUID=[A-Fa-f0-9-]*|root=UUID=$ROOT_UUID|g; s| root=/dev/[^ \"]*||g" "$MNT/boot/grub/grub.cfg"
  chroot "$MNT" grub-install --target="$GRUB_TARGET" --efi-directory=/boot/efi --no-nvram --removable
  # shellcheck disable=SC2016  # dpkg-query's own syntax
  GRUB_VERSION=$(chroot "$MNT" dpkg-query -W -f '${Version}' "$GRUB_PKG")

  # Locate the ESP by UUID so the image boots regardless of disk enumeration order.
  cat > "$MNT/boot/efi/EFI/BOOT/grub.cfg" <<EOT
search --no-floppy --fs-uuid --set=root $EFI_UUID
set prefix=(\$root)/grub
configfile \$prefix/grub.cfg
EOT
  grep -q "$ROOT_UUID" "$MNT/boot/grub/grub.cfg" || { echo "grub.cfg lacks root UUID" >&2; exit 1; }
}

# One GRUB binary and a fixed grub.cfg on the ESP, instead of GRUB packages that write a new config for
# every kernel. It boots the links /boot/vmlinuz and /boot/vmlinuz.old, so it never has to change;
# static-boot-links.sh keeps those on the latest kernels that boot without an initramfs.
bootloader_install_static() {
  local d dir=/run/grub deb modules bin serial=
  # linux-base made the links while the kernel was installed. From here on they are the hook's.
  echo "do_symlinks = no   # /etc/kernel/postinst.d/00-sal-ami-boot-links makes them" > "$MNT/etc/kernel-img.conf"
  for d in postinst.d postrm.d; do
    install -D -m 755 "$ROOT_DIR/lib/static-boot-links.sh" "$MNT/etc/kernel/$d/00-sal-ami-boot-links"
  done
  if [[ -n ${STATIC_BOOT_CONF:-} ]]; then echo "$STATIC_BOOT_CONF" > "$MNT/etc/kernel/sal-ami-boot-links.conf"; fi
  # Ubuntu's linux-base puts its links in /boot, Debian's in /.
  rm -f "$MNT"/boot/initrd.img{,.old} "$MNT"/{vmlinuz,initrd.img}{,.old}
  d=$(chroot "$MNT" find /boot -name 'vmlinuz-*' -type f -printf '%f\n')   # one: the build installs a single kernel
  chroot "$MNT" /etc/kernel/postinst.d/00-sal-ami-boot-links "${d#vmlinuz-}"

  # The release's own GRUB, never the build host's. Downloaded with every dependency the image lacks and
  # unpacked in the chroot's /run (a tmpfs), not installed: nothing of it stays behind.
  mkdir -p "$MNT$dir/debs/partial" "$MNT$dir/root"
  chroot "$MNT" apt-get install -y -q --no-install-recommends --download-only -o "Dir::Cache::archives=$dir/debs" "$GRUB_PKG"
  for deb in "$MNT$dir"/debs/*.deb; do chroot "$MNT" dpkg-deb -x "${deb#"$MNT"}" "$dir/root"; done
  GRUB_VERSION=$(dpkg-deb -f "$MNT$dir/debs/$GRUB_PKG"_*.deb Version)

  # gzio: arm64 kernels are gzip files. The other modules read the disk (GPT, ESP, ext4), run the config,
  # or are for whoever has to fix a boot at the GRUB prompt.
  modules="normal part_gpt fat ext2 search search_fs_uuid linux gzio echo ls cat test reboot halt"
  case "$ARCH" in amd64) bin=BOOTX64.EFI ;; arm64) bin=BOOTAA64.EFI ;; esac
  # GRUB's serial terminal is x86 only, see bootloader_defaults.
  if [[ $ARCH == amd64 ]]; then
    modules+=" serial terminal"
    serial="serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1
terminal_input console serial
terminal_output console serial"
  fi
  mkdir -p "$MNT/boot/efi/EFI/BOOT"
  # The prefix has no device, so it is on the partition the binary was loaded from: GRUB reads
  # EFI/BOOT/grub.cfg next to itself.
  # shellcheck disable=SC2086  # a word list
  chroot "$MNT" env LD_LIBRARY_PATH="$dir/root/usr/lib/$(uname -m)-linux-gnu:$dir/root/lib/$(uname -m)-linux-gnu" \
    "$dir/root/usr/bin/grub-mkimage" -d "$dir/root/usr/lib/grub/$GRUB_TARGET" -O "$GRUB_TARGET" \
    -p /EFI/BOOT -o "/boot/efi/EFI/BOOT/$bin" $modules
  rm -rf "${MNT:?}$dir"

  # In a file, not embedded in the binary: kernel arguments can be changed on an instance without GRUB's tools.
  # root=: without an initramfs the kernel only knows partition GUIDs, not filesystem UUIDs. rootwait:
  # nothing else waits for the disk to appear.
  local args="root=PARTUUID=$ROOT_PARTUUID ro rootwait console=tty0 console=ttyS0,115200n8 nvme_core.io_timeout=4294967295${STATIC_BOOT_ARGS:+ $STATIC_BOOT_ARGS}"
  cat > "$MNT/boot/efi/EFI/BOOT/grub.cfg" <<EOT
# Written at build time and never regenerated; edit it to change kernel arguments. GRUB $GRUB_VERSION.
$serial
set timeout=0
# To boot the previous kernel, set this to 1. GRUB does so by itself if it can't load the first one.
set default=0
set fallback=1
search --no-floppy --fs-uuid --set=root $ROOT_UUID
menuentry "Linux" {
  linux /boot/vmlinuz $args
}
menuentry "Linux, previous kernel" {
  linux /boot/vmlinuz.old $args
}
EOT
}
