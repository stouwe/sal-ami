# Per-distro config, sourced by build.sh. Inputs: RELEASE, ARCH (amd64|arm64).
# Outputs: variables below, plus the distro_* hooks. The tests source it too, for the TEST_* variables.

case "$ARCH" in
  amd64) MIRROR="${MIRROR:-http://archive.ubuntu.com/ubuntu}";      GRUB_PKG=grub-efi-amd64; GRUB_TARGET=x86_64-efi ;;
  arm64) MIRROR="${MIRROR:-http://ports.ubuntu.com/ubuntu-ports}";  GRUB_PKG=grub-efi-arm64; GRUB_TARGET=arm64-efi ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 1 ;;
esac

BOOTSTRAP_VARIANT=minbase

# MIRROR is what the finished image uses (live, so instances get updates). With SNAPSHOT=<YYYYMMDDTHHMMSSZ>
# the build itself (debootstrap, apt) reads from Ubuntu's snapshot service instead, for reproducible
# package versions. One /ubuntu/ root serves all arches (there is no working /ubuntu-ports/ there).
# The service redirects http to https, so apt in the chroot needs ca-certificates from the start
# (the image ends up with it anyway, via cloud-init's dependencies).
BUILD_MIRROR="$MIRROR"
BOOTSTRAP_EXTRA=()
if [[ -n "${SNAPSHOT:-}" ]]; then
  BUILD_MIRROR="https://snapshot.ubuntu.com/ubuntu/$SNAPSHOT"
  BOOTSTRAP_EXTRA=(--include=ca-certificates)
fi

# Everything beyond minbase must be listed; --no-install-recommends is used.
#  systemd-sysv       provides /sbin/init
#  netplan.io         renderer cloud-init drives (-> systemd-networkd)
#  systemd-resolved   /etc/resolv.conf points at its stub
#  systemd-timesyncd  time sync (from Amazon Time Sync, see lib/bootstrap.sh)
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

# What the tests expect of the image (tests/*.sh; passed to tests/guest-checks.sh as SAL_*).
TEST_USER=ubuntu                   # login user
TEST_KERNEL='-aws$'                # extended regex for uname -r
TEST_APT_HOST=archive.ubuntu.com   # host looked up in the DNS check
TEST_INIT=cloud-init               # first-boot system
TEST_NO_MODULES=''                 # modules the tests want that this distro's kernel is built without
TEST_NO_PING=''                    # 1: the image has no ping

# $1: mirror (default: the live one)
distro_sources_list() {
  local m="${1:-$MIRROR}"
  cat <<EOS
deb $m $RELEASE main restricted universe multiverse
deb $m $RELEASE-updates main restricted universe multiverse
deb $m $RELEASE-security main restricted universe multiverse
EOS
}

# Guest microcode is dead weight on EC2: the hypervisor owns microcode loading. linux-image-aws
# hard-Depends on microcode-initrd, which hard-Depends on intel-microcode + amd64-microcode
# (~22 MB of packages, plus ~60 MB of early-microcode cpio in /boot and every initrd). apt cannot
# resolve without them, so install an empty package that Provides microcode-initrd; apt then
# never pulls the real one, on this build or on later upgrades. Called by lib/bootstrap.sh before the
# package install, with the chroot set up. amd64 only: arm64 kernels don't depend on it.
distro_pre_install() {
  [[ "$ARCH" == amd64 ]] || return 0
  local pkg="$MNT/tmp/no-microcode"
  mkdir -p "$pkg/DEBIAN"
  cat > "$pkg/DEBIAN/control" <<EOC
Package: sal-ami-no-microcode
Version: 1
Architecture: all
Maintainer: sal-ami
Provides: microcode-initrd
Description: empty stand-in for microcode-initrd (EC2 hypervisor loads microcode)
EOC
  dpkg-deb --root-owner-group -b "$pkg" "$MNT/tmp/no-microcode.deb" >/dev/null
  chroot "$MNT" dpkg -i /tmp/no-microcode.deb
  rm -rf "$pkg" "$MNT/tmp/no-microcode.deb"
}
