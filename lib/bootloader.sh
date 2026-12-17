# Bootloader steps. Sourced by build.sh; uses DISTRO, GRUB_TARGET, MNT, ROOT_UUID, EFI_UUID.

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
