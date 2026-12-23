# Disk steps. Sourced by build.sh; uses IMG, IMG_SIZE, ESP_SIZE, MNT, LOOP.
# Sets LOOP, ROOT_UUID, ROOT_PARTUUID, EFI_UUID.

# Create the sparse image, partition it (ESP + root), format and mount under $MNT.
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
  partprobe "$LOOP"; udevadm settle

  ROOT_UUID=$(uuidgen)
  mkfs.vfat -F16 -n ESP "${LOOP}p1" >/dev/null
  mkfs.ext4 -q -m 1 -L root -U "$ROOT_UUID" "${LOOP}p2"
  ROOT_PARTUUID=$(blkid -s PARTUUID -o value "${LOOP}p2")
  EFI_UUID=$(blkid -s UUID -o value "${LOOP}p1")

  mount "${LOOP}p2" "$MNT"
  mkdir -p "$MNT/boot/efi"
  mount "${LOOP}p1" "$MNT/boot/efi"
}
