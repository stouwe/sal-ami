#!/bin/bash
# Build a minimal raw disk image (GPT: ESP + ext4 root, UEFI/GRUB).
# Usage: ./build.sh <distro> <release> <arch>     e.g. ./build.sh ubuntu noble amd64
# Output: out/<distro>-<release>-<arch>/{image.raw,packages.tsv}
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}
RELEASE=${2:?}
ARCH=${3:?}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ $EUID -eq 0 ]] || exec sudo -E "$0" "$@"

DISTRO_DIR="$ROOT_DIR/distros/$DISTRO"
[[ -f "$DISTRO_DIR/config.sh" ]] || { echo "unknown distro: $DISTRO" >&2; exit 1; }
# shellcheck source=/dev/null
source "$DISTRO_DIR/config.sh"

IMG_SIZE=${IMG_SIZE:-1GiB}   # 1 GiB is the smallest EBS volume
ESP_SIZE=${ESP_SIZE:-16MiB}
OUT="$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH"
IMG="$OUT/image.raw"
MNT="$OUT/mnt"
LOOP=""

cleanup() {
  set +e
  mountpoint -q "$MNT" && umount -R "$MNT"
  [[ -n "$LOOP" ]] && losetup -d "$LOOP"
}
trap cleanup EXIT

mkdir -p "$OUT" "$MNT"
rm -f "$IMG"

# --- disk -------------------------------------------------------------------
truncate -s "$IMG_SIZE" "$IMG"
LOOP=$(losetup --find --show --partscan "$IMG")
sgdisk --zap-all "$LOOP" >/dev/null
sgdisk -n "1:0:+$ESP_SIZE" -t 1:ef00 -c 1:ESP  "$LOOP" >/dev/null
sgdisk -n "2:0:0"          -t 2:8300 -c 2:root "$LOOP" >/dev/null
partprobe "$LOOP"; udevadm settle

ROOT_UUID=$(uuidgen)
mkfs.vfat -F16 -n ESP "${LOOP}p1" >/dev/null
mkfs.ext4 -q -m 1 -L root -U "$ROOT_UUID" "${LOOP}p2"
EFI_UUID=$(blkid -s UUID -o value "${LOOP}p1")

mount "${LOOP}p2" "$MNT"
mkdir -p "$MNT/boot/efi"
mount "${LOOP}p1" "$MNT/boot/efi"

# --- bootstrap --------------------------------------------------------------
debootstrap --variant="$BOOTSTRAP_VARIANT" --arch="$ARCH" "$RELEASE" "$MNT" "$MIRROR"

mkdir -p "$MNT/etc/dpkg/dpkg.cfg.d"
cp "$DISTRO_DIR/dpkg-nodoc.conf" "$MNT/etc/dpkg/dpkg.cfg.d/01-nodoc"
distro_sources_list > "$MNT/etc/apt/sources.list"
rm -f "$MNT/etc/apt/sources.list.d/"*.sources   # noble+ ships deb822 sources; we use sources.list

cat > "$MNT/etc/fstab" <<EOT
UUID=$ROOT_UUID  /          ext4  defaults,noatime  0 1
UUID=$EFI_UUID   /boot/efi  vfat  umask=0077        0 2
EOT

# Don't let packages start services inside the chroot.
printf '#!/bin/sh\nexit 101\n' > "$MNT/usr/sbin/policy-rc.d"; chmod +x "$MNT/usr/sbin/policy-rc.d"

for d in dev dev/pts proc sys; do mount --bind "/$d" "$MNT/$d"; done
mount -t tmpfs tmpfs "$MNT/run"
# Keep apt downloads/indices off the (1 GiB) image while building.
mount -t tmpfs tmpfs "$MNT/var/cache/apt"
mount -t tmpfs tmpfs "$MNT/var/lib/apt/lists"

# grub's postinst hooks run during kernel install; give them a sane config first.
cat > "$MNT/etc/default/grub" <<EOT
GRUB_DEFAULT=0
GRUB_TIMEOUT=0
GRUB_DISTRIBUTOR=$DISTRO
GRUB_CMDLINE_LINUX="root=UUID=$ROOT_UUID console=tty0 console=ttyS0,115200n8 nvme_core.io_timeout=4294967295"
GRUB_CMDLINE_LINUX_DEFAULT=""
GRUB_DISABLE_OS_PROBER=true
GRUB_DISABLE_RECOVERY=true
GRUB_TERMINAL="console serial"
GRUB_SERIAL_COMMAND="serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1"
EOT

export DEBIAN_FRONTEND=noninteractive LC_ALL=C
chroot "$MNT" apt-get update -q
chroot "$MNT" apt-get upgrade -y -q
chroot "$MNT" apt-get install -y -q --no-install-recommends "${PACKAGES[@]}"
chroot "$MNT" systemctl enable "${SERVICES[@]}"

echo 'LANG=C.UTF-8' > "$MNT/etc/default/locale"

# Key-only SSH. cloud-init's 50-cloud-init.conf (written when user-data sets ssh_pwauth)
# sorts first and still overrides this.
cat > "$MNT/etc/ssh/sshd_config.d/60-sal-ami.conf" <<EOT
PasswordAuthentication no
KbdInteractiveAuthentication no
EOT

# --- bootloader -------------------------------------------------------------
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

# --- finalize ---------------------------------------------------------------
dpkg-query --root="$MNT" -Wf '${Installed-Size}\t${Package}\t${Version}\n' | sort -rn > "$OUT/packages.tsv"

umount "$MNT/var/cache/apt" "$MNT/var/lib/apt/lists"
# debootstrap's own downloads sit underneath the tmpfs mounts; keep only apt's partial/ dirs.
find "$MNT/var/cache/apt" "$MNT/var/lib/apt/lists" -mindepth 1 -not -path '*/partial' -not -path '*/partial/*' \
     -not -path "$MNT/var/cache/apt/archives" -delete 2>/dev/null || true
rm -rf "$MNT"/tmp/* "$MNT"/var/tmp/* \
       "$MNT"/etc/ssh/ssh_host_* "$MNT/usr/sbin/policy-rc.d"
find "$MNT/var/log" -type f -delete
: > "$MNT/etc/machine-id"          # regenerated on first boot
rm -f "$MNT/var/lib/dbus/machine-id"

umount "$MNT/run"
for d in dev/pts dev proc sys; do umount "$MNT/$d"; done

df -h "$MNT" | tail -1
USED_BYTES=$(( $(stat -f -c '%b - %f' "$MNT") ))
USED_BYTES=$(( USED_BYTES * $(stat -f -c %S "$MNT") ))
PKG_COUNT=$(wc -l < "$OUT/packages.tsv")
fstrim "$MNT"                      # punch holes so the backing file stays sparse
umount "$MNT/boot/efi"
umount "$MNT"
losetup -d "$LOOP"; LOOP=""
IMG_SHA=$(sha256sum "$IMG" | cut -d' ' -f1)
cat > "$OUT/manifest.json" <<EOT
{
  "distro": "$DISTRO",
  "release": "$RELEASE",
  "arch": "$ARCH",
  "image_bytes": $(stat -c %s "$IMG"),
  "root_used_bytes": $USED_BYTES,
  "package_count": $PKG_COUNT,
  "image_sha256": "$IMG_SHA",
  "source_commit": "$(git -C "$ROOT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)",
  "built_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOT
chown -R "${SUDO_UID:-0}:${SUDO_GID:-0}" "$OUT"

echo "Built $IMG (allocated: $(du -h "$IMG" | cut -f1))"
