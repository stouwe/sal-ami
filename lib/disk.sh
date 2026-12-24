# Disk steps. Sourced by build.sh; uses IMG, IMG_SIZE, ESP_SIZE, ARCH, MNT, LOOP.
# Sets LOOP, ROOT_UUID, ROOT_PARTUUID, EFI_UUID.

# Create the sparse image, partition it (ESP + root, on amd64 also BIOS boot), format and mount under $MNT.
disk_create() {
  local end
  truncate -s "$IMG_SIZE" "$IMG"
  LOOP=$(losetup --find --show --partscan "$IMG")
  sgdisk --zap-all "$LOOP" >/dev/null
  sgdisk -n "1:0:+$ESP_SIZE" -t 1:ef00 -c 1:ESP  "$LOOP" >/dev/null
  # Up to the last whole 4 KiB block (sgdisk's own default is the last sector before the backup GPT, 33 sectors).
  # On a volume of the image's size, resolute's systemd-repart fails if the partition ends within a block: it
  # rounds the size up, and that doesn't fit.
  end=$(( ($(blockdev --getsz "$LOOP") - 33) / 8 * 8 - 1 ))
  sgdisk -n "2:0:$end"       -t 2:8300 -c 2:root "$LOOP" >/dev/null
  # amd64: a place for GRUB's BIOS core image (bootloader_install_bios), in the gap before the ESP that is unused
  # otherwise. Numbered last, so that the ESP and the root are 1 and 2 on both architectures. Up to sector 1023, not
  # 2047: then all of it is in the first 512 KiB block, which is never all zeros (tests/check-sparse.py).
  if [[ $ARCH == amd64 ]]; then sgdisk -a 1 -n 3:34:1023 -t 3:ef02 -c 3:BIOS "$LOOP" >/dev/null; fi
  partprobe "$LOOP"; udevadm settle

  ROOT_UUID=$(uuidgen)
  mkfs.vfat -F16 -n ESP "${LOOP}p1" >/dev/null
  # The published snapshot omits all-zero blocks, which read as random data if the volume is
  # encrypted (publish/publish.sh; tests/check-sparse.py proves none is in use). So don't mark the
  # inode tables as zeroed (nodiscard, lazy_itable_init, and noinit_itable below). This is needed:
  # the proof can't pass otherwise, and the mark over random data would be a false promise for the
  # life of the filesystem. The kernel only uses it to decide whether to zero a table, so never-used
  # inodes would stay random, and e.g. a stale NFS file handle into one would log "EXT4-fs error
  # ... iget: bad extra_isize" every time. Unmarked, the first boot's lazy init zeroes them.
  # -O: Ubuntu 26.04 turns these two on by default, 24.04 does not, so the build host would decide. Off, because
  # e2fsck before 1.47.0 (Amazon Linux 2023, Ubuntu 22.04) refuses orphan_file: a rescue instance could not repair it.
  mkfs.ext4 -q -m 1 -O ^orphan_file,^metadata_csum_seed -E nodiscard,lazy_itable_init=1 -L root -U "$ROOT_UUID" "${LOOP}p2"
  ROOT_PARTUUID=$(blkid -s PARTUUID -o value "${LOOP}p2")
  EFI_UUID=$(blkid -s UUID -o value "${LOOP}p1")

  mount -o noinit_itable "${LOOP}p2" "$MNT"
  mkdir -p "$MNT/boot/efi"
  mount "${LOOP}p1" "$MNT/boot/efi"
}
