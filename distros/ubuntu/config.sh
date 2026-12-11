# Per-distro config, sourced by build.sh. Inputs: RELEASE, ARCH (amd64|arm64).
# Outputs: variables below, plus the distro_* hooks.

case "$ARCH" in
  amd64) MIRROR="${MIRROR:-http://archive.ubuntu.com/ubuntu}";      GRUB_PKG=grub-efi-amd64; GRUB_TARGET=x86_64-efi ;;
  arm64) MIRROR="${MIRROR:-http://ports.ubuntu.com/ubuntu-ports}";  GRUB_PKG=grub-efi-arm64; GRUB_TARGET=arm64-efi ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 1 ;;
esac

BOOTSTRAP_VARIANT=minbase

# Everything beyond minbase must be listed; --no-install-recommends is used.
#  systemd-sysv       provides /sbin/init
#  netplan.io         renderer cloud-init drives (-> systemd-networkd)
#  systemd-resolved   /etc/resolv.conf points at its stub
#  systemd-timesyncd  time sync
#  cloud-guest-utils  growpart, so the root fs grows to the launched volume size
#  lsb-release        cloud-init's apt module reads the codename from lsb_release; without it
#                     sources.list is written with "UNAVAILABLE" and apt-get update fails
#  zstd               initramfs-tools COMPRESS=zstd (its default) needs the binary; without it
#                     mkinitramfs silently falls back to gzip (zstd decompresses faster at
#                     boot, but is ~0.8 MB larger than gzip here)
#  dbus, sudo, iproute2, iputils-ping, less: basic admin usability
PACKAGES=(
  "$GRUB_PKG" initramfs-tools linux-image-aws
  cloud-init cloud-guest-utils lsb-release openssh-server ec2-instance-connect
  systemd-sysv systemd-resolved systemd-timesyncd netplan.io dbus sudo
  iproute2 iputils-ping less zstd
)
SERVICES=(systemd-networkd systemd-networkd.socket systemd-resolved systemd-timesyncd)

distro_sources_list() {
  cat <<EOS
deb $MIRROR $RELEASE main restricted universe multiverse
deb $MIRROR $RELEASE-updates main restricted universe multiverse
deb $MIRROR $RELEASE-security main restricted universe multiverse
EOS
}
