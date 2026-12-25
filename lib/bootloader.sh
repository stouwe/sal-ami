# Bootloader steps. Sourced by build.sh; uses DISTRO, ARCH, LOOP, OUT, ROOT_DIR, GRUB_PKG, GRUB_TARGET, MNT, ROOT_UUID, EFI_UUID,
# ROOT_PARTUUID and the distro config's STATIC_BOOT (1: no GRUB packages and no initramfs in the image), and with
# that STATIC_BOOT_CONF (settings of static-boot-links.sh) and STATIC_BOOT_ARGS (more kernel arguments).
# bootloader_install sets, for the manifest: GRUB_VERSION, the version of the GRUB binary on the ESP, and
# BIOS_GRUB_VERSION, that of the core image for BIOS boot (empty on arm64, which has none). For the SBOM it adds a line to
# $OUT/contents.tsv for each GRUB that is made of a package the image doesn't have (lib/sbom.py).
BIOS_GRUB_VERSION=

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

  [[ $ARCH == amd64 ]] || return 0
  grub_unpack grub-pc-bin
  # It reads the same grub.cfg, on the root filesystem. That is generated, so built in is all it asks for: loadenv
  # (load_env, save_env), all_video with the drivers that brings, gzio, serial, terminal. The rest reads the disk, boots,
  # or is for whoever has to fix a boot at the GRUB prompt.
  bootloader_install_bios '(,gpt2)/boot/grub' normal biosdisk part_gpt ext2 fat search search_fs_uuid linux gzio \
    configfile loadenv all_video serial terminal test echo ls cat reboot halt
  rm -rf "${MNT:?}$GRUB_DIR"
}

# Where grub_unpack puts GRUB's packages in the chroot: /run is a tmpfs, so nothing of them stays in the image.
GRUB_DIR=/run/grub

# grub_unpack <packages...>: the release's own GRUB, never the build host's. Downloaded with every dependency the
# image lacks and unpacked, not installed.
grub_unpack() {
  local deb
  # On bookworm systemd-resolved has made /etc/resolv.conf a link to a file in /run by now, which only a booted system
  # has. This puts the build host's there: the chroot's /run is a tmpfs, so that doesn't stay in the image either.
  if ! chroot "$MNT" test -e /etc/resolv.conf; then
    mkdir -p "$MNT/run/systemd/resolve"
    cp -L /etc/resolv.conf "$MNT/run/systemd/resolve/stub-resolv.conf"
  fi
  mkdir -p "$MNT$GRUB_DIR/debs/partial" "$MNT$GRUB_DIR/root"
  chroot "$MNT" apt-get install -y -q --no-install-recommends --download-only -o "Dir::Cache::archives=$GRUB_DIR/debs" "$@"
  for deb in "$MNT$GRUB_DIR"/debs/*.deb; do chroot "$MNT" dpkg-deb -x "${deb#"$MNT"}" "$GRUB_DIR/root"; done
}

# grub_mkimage <args...>: the image's own grub-mkimage, or the unpacked one if the image has none.
grub_mkimage() {
  local bin=/usr/bin/grub-mkimage lib
  [[ -x $MNT$bin ]] || bin=$GRUB_DIR/root$bin
  lib=$(uname -m)-linux-gnu
  chroot "$MNT" env LD_LIBRARY_PATH="$GRUB_DIR/root/usr/lib/$lib:$GRUB_DIR/root/lib/$lib" "$bin" "$@"
}

# bootloader_install_bios <prefix> <modules...>: GRUB for legacy BIOS, which is all that x86 bare metal and some
# virtualized types boot (doc/building.md, Disk layout). Boot code in the MBR, and a core image with every module it
# needs built in, in partition 3 (lib/disk.sh). So it takes nothing from the root filesystem or the ESP, and no
# package on an instance updates it. The prefix (",gpt2") is on the disk the BIOS started, so no disk is named.
# This does what grub-bios-setup does, which would look for the disk among the build host's devices.
bootloader_install_bios() {
  local prefix=$1 mods=$GRUB_DIR/root/usr/lib/grub/i386-pc; shift
  BIOS_GRUB_VERSION=$(dpkg-deb -f "$MNT$GRUB_DIR"/debs/grub-pc-bin_*.deb Version)
  python3 "$ROOT_DIR/lib/sbom.py" list "$MNT$GRUB_DIR"/debs/grub-pc-bin_*.deb grub-bios >> "$OUT/contents.tsv"
  grub_mkimage -d "$mods" -O i386-pc -p "$prefix" -o "$GRUB_DIR/core.img" "$@"
  bootloader_write_bios "$MNT$mods/boot.img" "$MNT$GRUB_DIR/core.img"
}

# bootloader_write_bios <boot.img> <core image>: puts them on the scratch disk.
bootloader_write_bios() {
  python3 - "$1" "$2" "$LOOP" <<'EOPY'
import os, struct, sys
boot, core, disk = sys.argv[1:]
FIRST, LAST = 34, 1023   # partition 3
boot, core = bytearray(open(boot, "rb").read()), bytearray(open(core, "rb").read())
sectors, room = -(-len(core) // 512), LAST - FIRST + 1

def need(ok, what):
    if not ok:
        sys.exit(f"GRUB for BIOS boot: {what}")

need(sectors <= room, f"the core image has {len(core)} bytes, too many for the BIOS boot partition")
# Offsets: include/grub/i386/pc/boot.h in GRUB. In boot.img: the sector of the core image, and, as grub-bios-setup does
# for a hard disk, no jump over the code that takes the first hard disk when a BIOS passes a floppy's drive number.
need(len(boot) == 512 and struct.unpack_from("<Q", boot, 0x5c)[0] == 1 and boot[0x64] == 0xff, "unknown boot.img layout")
struct.pack_into("<Q", boot, 0x5c, FIRST)
boot[0x66:0x68] = b"\x90\x90"
# The core image's first sector loads the others. Where they are is in a list at its end: start, length, segment.
start, length, segment = struct.unpack_from("<QHH", core, 500)
need(length == sectors - 1 and segment == 0x820, f"unknown block list in the core image: {start} {length} {segment:#x}")
struct.pack_into("<Q", core, 500, FIRST + 1)
with open(disk, "r+b") as f:
    f.write(boot[:440])   # behind it are the disk's signature and the protective MBR's partition entry
    f.seek(FIRST * 512)
    f.write(core)
    f.flush()
    os.fsync(f.fileno())
print(f"BIOS GRUB: core image of {len(core)} bytes, {sectors} of {room} sectors")
EOPY
}

# One GRUB binary and a fixed grub.cfg on the ESP, instead of GRUB packages that write a new config for
# every kernel. It boots the links /boot/vmlinuz and /boot/vmlinuz.old, so it never has to change;
# static-boot-links.sh keeps those on the latest kernels that boot without an initramfs.
bootloader_install_static() {
  local d packages modules bin serial=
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

  packages=("$GRUB_PKG"); [[ $ARCH != amd64 ]] || packages+=(grub-pc-bin)
  grub_unpack "${packages[@]}"
  # The -bin package has the code; $GRUB_PKG itself is what sets it up on a system.
  GRUB_VERSION=$(dpkg-deb -f "$MNT$GRUB_DIR/debs/$GRUB_PKG-bin"_*.deb Version)
  python3 "$ROOT_DIR/lib/sbom.py" list "$MNT$GRUB_DIR/debs/$GRUB_PKG-bin"_*.deb grub-efi >> "$OUT/contents.tsv"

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
  grub_mkimage -d "$GRUB_DIR/root/usr/lib/grub/$GRUB_TARGET" -O "$GRUB_TARGET" -p /EFI/BOOT -o "/boot/efi/EFI/BOOT/$bin" $modules
  # GRUB for BIOS boot reads the same grub.cfg on the ESP, and needs one module more to read a disk at all.
  # shellcheck disable=SC2086  # a word list
  [[ $ARCH != amd64 ]] || bootloader_install_bios '(,gpt1)/EFI/BOOT' biosdisk $modules
  rm -rf "${MNT:?}$GRUB_DIR"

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
