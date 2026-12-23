# Bootloader steps. Sourced by build.sh; uses DISTRO, GRUB_TARGET, MNT, ROOT_UUID, ROOT_PARTUUID, EFI_UUID
# and the distro config's INITRAMFS (default 1; 0: the image boots without one).

# Sets ROOT_ARGS, the kernel's root= argument. Finding a filesystem by UUID is an initramfs's work;
# without one, the kernel itself only knows partition GUIDs. rootwait: then nothing else waits for the
# disk to appear either.
bootloader_root_args() {
  ROOT_ARGS="root=UUID=$ROOT_UUID"
  [[ ${INITRAMFS:-1} == 1 ]] || ROOT_ARGS="root=PARTUUID=$ROOT_PARTUUID rootwait"
}

# Must run before bootstrap_packages.
# grub's postinst hooks run during kernel install; give them a sane config first.
bootloader_defaults() {
  bootloader_root_args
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
GRUB_CMDLINE_LINUX="$ROOT_ARGS console=tty0 console=ttyS0,115200n8 nvme_core.io_timeout=4294967295"
GRUB_CMDLINE_LINUX_DEFAULT=""
GRUB_DISABLE_OS_PROBER=true
GRUB_DISABLE_RECOVERY=true
$grub_terminal
EOT
  # So that update-grub on a running instance writes root=PARTUUID= too, not a device name.
  [[ ${INITRAMFS:-1} == 1 ]] || echo GRUB_DISABLE_LINUX_PARTUUID=false >> "$MNT/etc/default/grub"
}

# Must run after bootstrap_packages.
bootloader_install() {
  [[ ${INITRAMFS:-1} == 0 ]] || chroot "$MNT" update-initramfs -u -k all
  chroot "$MNT" update-grub
  # grub-mkconfig probes the *host* for the root device; force ours, drop device paths.
  sed -i -E "s/root=(PART)?UUID=[A-Fa-f0-9-]*/${ROOT_ARGS%% *}/g; s| root=/dev/[^ \"]*||g" "$MNT/boot/grub/grub.cfg"
  chroot "$MNT" grub-install --target="$GRUB_TARGET" --efi-directory=/boot/efi --no-nvram --removable

  # Locate the ESP by UUID so the image boots regardless of disk enumeration order.
  cat > "$MNT/boot/efi/EFI/BOOT/grub.cfg" <<EOT
search --no-floppy --fs-uuid --set=root $EFI_UUID
set prefix=(\$root)/grub
configfile \$prefix/grub.cfg
EOT
  grep -qF "$ROOT_ARGS" "$MNT/boot/grub/grub.cfg" || { echo "grub.cfg lacks $ROOT_ARGS" >&2; exit 1; }
}
