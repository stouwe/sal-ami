# Disk steps. Sourced by build.sh; uses WORK, IMG, IMG_SIZE, ESP_SIZE, ARCH, MNT, LOOP, OUT, ROOT_DIR and what
# lib/inputs.sh sets.
#
# The build runs on a scratch disk ($WORK, disk_create). The kernel never writes a filesystem the same way twice: blocks,
# inode numbers, journal and times differ. So disk_write puts the files in a new image, with tools that place everything
# in a fixed order. That image is never mounted writable. It also has nothing of the files the build deleted.

export MKE2FS_CONFIG="$ROOT_DIR/lib/mke2fs.conf"
export MTOOLSRC=/dev/null   # instead of root's ~/.mtoolsrc. mtools always reads /etc/mtools.conf too

# disk_partition <image file>: ESP + root, on amd64 also BIOS boot.
disk_partition() {
  local end
  sgdisk --zap-all "$1" >/dev/null
  sgdisk -U "$DISK_GUID" -n "1:0:+$ESP_SIZE" -t 1:ef00 -c 1:ESP -u "1:$ESP_PARTUUID" "$1" >/dev/null
  # Up to the last whole 4 KiB block (sgdisk's own default is the last sector before the backup GPT, 33 sectors).
  # On a volume of the image's size, resolute's systemd-repart fails if the partition ends within a block: it
  # rounds the size up, and that doesn't fit.
  end=$(( ($(stat -c %s "$1") / 512 - 33) / 8 * 8 - 1 ))
  sgdisk -n "2:0:$end"       -t 2:8300 -c 2:root -u "2:$ROOT_PARTUUID" "$1" >/dev/null
  # amd64: a place for GRUB's BIOS core image (bootloader_install_bios), in the gap before the ESP that is unused
  # otherwise. Numbered last, so that the ESP and the root are 1 and 2 on both architectures. Up to sector 1023, not
  # 2047: then all of it is in the first 512 KiB block, which is never all zeros (tests/check-sparse.py).
  if [[ $ARCH == amd64 ]]; then sgdisk -a 1 -n 3:34:1023 -t 3:ef02 -c 3:BIOS -u "3:$BIOS_PARTUUID" "$1" >/dev/null; fi
}

# disk_sectors <partition>: its first and last sector in $IMG.
disk_sectors() { sgdisk -i "$1" "$IMG" | awk '/^(First|Last) sector/ {print $3}' | xargs; }

# Create the scratch disk, with the ids of the image, and mount it under $MNT. Sets LOOP.
disk_create() {
  truncate -s "$IMG_SIZE" "$WORK"
  disk_partition "$WORK"
  LOOP=$(losetup --find --show --partscan "$WORK")
  udevadm settle
  mkfs.vfat -F16 -n ESP -i "${EFI_UUID/-/}" "${LOOP}p1" >/dev/null
  mkfs.ext4 -q -m 1 -L root -U "$ROOT_UUID" "${LOOP}p2"
  mount "${LOOP}p2" "$MNT"
  mkdir -p "$MNT/boot/efi"
  mount "${LOOP}p1" "$MNT/boot/efi"
}

# Write $IMG from the files under $MNT, and detach the scratch disk. Sets USED_BYTES.
disk_write() {
  local esp="$OUT/esp.img" first last f
  rm -f "$IMG" "$esp"
  truncate -s "$IMG_SIZE" "$IMG"
  disk_partition "$IMG"

  read -r first last < <(disk_sectors 1)
  truncate -s $(( (last - first + 1) * 512 )) "$esp"
  mkfs.vfat --invariant -F16 -n ESP -i "${EFI_UUID/-/}" -h "$first" "$esp" >/dev/null
  # One by one in a fixed order: mcopy -s takes them in the order of the directory.
  while read -r f; do
    if [[ -d "$MNT/boot/efi/$f" ]]; then mmd -i "$esp" "::$f"; else mcopy -i "$esp" "$MNT/boot/efi/$f" "::$f"; fi </dev/null
  done < <(cd "$MNT/boot/efi" && find . -mindepth 1 -printf '%P\n' | sort)
  dd if="$esp" of="$IMG" bs=512 seek="$first" conv=notrunc,sparse status=none
  rm -f "$esp"
  umount "$MNT/boot/efi"

  if [[ $ARCH == amd64 ]]; then   # what bootloader_install_bios wrote: the boot code in the MBR, and partition 3
    read -r first last < <(disk_sectors 3)
    dd if="$LOOP" of="$IMG" bs=440 count=1 conv=notrunc status=none
    dd if="$LOOP" of="$IMG" bs=512 skip="$first" seek="$first" count=$((last - first + 1)) conv=notrunc status=none
  fi

  # The device nodes debootstrap made depend on its version and on whether it ran in a container. The kernel mounts its
  # own /dev over them.
  if mountpoint -q "$MNT/dev"; then echo "$MNT/dev is still mounted" >&2; exit 1; fi
  find "$MNT/dev" -xdev -mindepth 1 -delete
  # mke2fs lowers every later time to SOURCE_DATE_EPOCH, but keeps earlier ones. Of a file those come from its package, of a
  # directory not always: that of /proc also depends on the container. The access time of a file is that of its package
  # until something reads it.
  find "$MNT" -xdev -type d -exec touch -d "@$SOURCE_DATE_EPOCH" {} +
  find "$MNT" -xdev ! -type d -exec touch -a -h -d "@$SOURCE_DATE_EPOCH" {} +

  # Now that the ESP isn't mounted over /boot/efi any more, so that this directory gets its SELinux label too.
  if [[ ${PACKAGE_FAMILY:-apt} == dnf ]]; then dnf_label; fi

  # The published snapshot omits all-zero blocks, which read as random data if the volume is
  # encrypted (publish/publish.sh; tests/check-sparse.py proves none is in use). So don't mark the
  # inode tables as zeroed (nodiscard, lazy_itable_init). This is needed:
  # the proof can't pass otherwise, and the mark over random data would be a false promise for the
  # life of the filesystem. The kernel only uses it to decide whether to zero a table, so never-used
  # inodes would stay random, and e.g. a stale NFS file handle into one would log "EXT4-fs error
  # ... iget: bad extra_isize" every time. Unmarked, the first boot's lazy init zeroes them.
  read -r first last < <(disk_sectors 2)
  mke2fs -q -t ext4 -m 1 -L root -U "$ROOT_UUID" -d "$MNT" \
    -E "offset=$((first * 512)),hash_seed=$HASH_SEED,nodiscard,lazy_itable_init=1,root_owner=0:0" \
    "$IMG" "$(( (last - first + 1) / 2 ))k"
  # The superblock counts what was written to the filesystem. That depends on where $OUT is: on one that can't punch holes
  # or zero a range, mke2fs writes zeros. From 0 on, debugfs doesn't count. -a: in the copies of the superblock too.
  # check-image.sh looks at the result, because debugfs has no exit status for it.
  debugfs -w -f /dev/stdin "$IMG?offset=$((first * 512))" <<<$'set_super_value kbytes_written 0\nclose_filesys -a'
  umount "$MNT"
  losetup -d "$LOOP"; LOOP=""

  mount -o "ro,noload,loop,offset=$((first * 512))" "$IMG" "$MNT"
  df -h "$MNT" | tail -1
  USED_BYTES=$(( $(stat -f -c '(%b - %f) * %S' "$MNT") ))
  umount "$MNT"
}
