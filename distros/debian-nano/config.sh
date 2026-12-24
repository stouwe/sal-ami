# debian-nano: Debian without cloud-init, Python and an initramfs (doc/nano.md). Sourced like
# distros/debian/config.sh, which it builds on: only what differs is here. Needs ROOT_DIR.

NANO_DIR="$ROOT_DIR/distros/debian-nano"
DISTRO_DIR="$ROOT_DIR/distros/debian"   # lib/ takes its distro files (dpkg-*.conf) from Debian
# shellcheck source=/dev/null
source "$DISTRO_DIR/config.sh"

# trixie gives tzdata the priority "required", so debootstrap would install it. 1.8 MiB. The clock is UTC.
BOOTSTRAP_EXTRA+=(--exclude=tzdata)

# No initramfs and no GRUB packages, as on ubuntu-nano (lib/bootloader.sh, doc/nano.md).
STATIC_BOOT=1
# What the kernel hook (lib/static-boot-links.sh) demands on ubuntu-nano, and not here:
#  VIRTIO_BLK      is a module in Debian's cloud kernel. So this image boots from NVMe only, which is how every Nitro
#                  instance presents its disks
#  VIRTIO_PCI      is built in, but only a virtio root disk needs that. For QEMU's network card, udev can load it
#  DEVTMPFS_MOUNT  is off, but STATIC_BOOT_ARGS asks the kernel for the same: /dev is there before systemd starts
STATIC_BOOT_CONF="WITHOUT=VIRTIO_BLK VIRTIO_PCI DEVTMPFS_MOUNT
KERNEL=linux-image-cloud-$ARCH"
STATIC_BOOT_ARGS=devtmpfs.mount=1

# What it takes to log in, manage packages and run a service; replaces Debian's list. Sizes are MiB on disk
# on trixie amd64, with the dependencies nothing else needs.
# Kept:
#  udev                    1.1  loads the drivers of the network interface: ena on EC2, virtio-net in QEMU
#  e2fsprogs               2.0  fsck for the root filesystem at boot. minbase doesn't have it on trixie
#  systemd-repart          0.9  grows the root partition; growpart needs Python
#  dbus                     -   timedatectl, resolvectl, hostnamectl and networkctl talk to systemd over it.
#                               systemd-resolved depends on it anyway
#  libnss-myhostname       0.2  resolves the host's own name. Without it every sudo complains that it can't.
#                               systemd-resolved can do so too, but only with libidn2-0, which takes 2.4
#  iproute2                4.5  the only way to change addresses and routes by hand
#  ca-certificates         1.8  every AWS API and most apt repositories are HTTPS
#  netbase                 0.1  /etc/services and /etc/protocols: service names in configs and libraries
#  linux-sysctl-defaults  <0.1  link and FIFO protection in /tmp; and ping for all users, once that is installed
# Dropped, `apt install` brings each one back:
#  cloud-init, netplan.io, cloud-guest-utils and Python; with them locales, ethtool, lsb-release and others
#  initramfs-tools, zstd        no initramfs
#  grub-*                       see STATIC_BOOT
#  curl                    7.2  sal-init does without it
#  less                    0.3  journalctl and systemctl page with `more`
#  iputils-ping            0.2
PACKAGES=(
  "linux-image-cloud-$ARCH" udev e2fsprogs systemd-repart
  systemd-sysv systemd-resolved systemd-timesyncd dbus libnss-myhostname
  openssh-server sudo iproute2 ca-certificates netbase linux-sysctl-defaults
)
SERVICES+=(sal-init.service sal-init-user-data.service)

TEST_INIT=sal-init
TEST_NO_PING=1
TEST_NVME_ONLY=1   # see STATIC_BOOT_CONF

# Replaces Debian's, which configures cloud-init and the GRUB package.
distro_pre_install() {
  # Debian's kernels depend on "initramfs-tools | linux-initramfs-tool".
  install_stand_in sal-ami-no-initramfs linux-initramfs-tool \
    "empty stand-in for initramfs-tools (this image boots without an initramfs)"
  nano_setup Debian
  debian_llmnr_off
}
