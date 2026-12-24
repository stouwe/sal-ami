# ubuntu-nano: Ubuntu without cloud-init, Python and an initramfs (doc/nano.md). Sourced like
# distros/ubuntu/config.sh, which it builds on: only what differs is here. Needs ROOT_DIR.

NANO_DIR="$ROOT_DIR/distros/ubuntu-nano"
DISTRO_DIR="$ROOT_DIR/distros/ubuntu"   # lib/ takes its distro files (dpkg-*.conf) from Ubuntu
# shellcheck source=/dev/null
source "$DISTRO_DIR/config.sh"
# Keep Ubuntu's hook, to call it from the one below.
eval "ubuntu_$(declare -f distro_pre_install)"

# No initramfs: the aws kernels have the drivers to mount the root filesystem built in, and
# tests/check-image.sh checks that on every build. No GRUB packages either: they depend on Python, and
# without an initramfs a fixed GRUB config will do (lib/bootloader.sh, doc/nano.md).
STATIC_BOOT=1

# What it takes to log in, manage packages and run a service; replaces Ubuntu's list. Sizes are MB
# on noble amd64, with the dependencies nothing else needs.
# Kept:
#  udev              0.9 MB  loads the driver of EC2's network interface (ena is a module; QEMU's virtio-net
#                            is not, so tests/boot.sh would not notice). Ubuntu gets it via initramfs-tools
#  dbus              1.9 MB  timedatectl, resolvectl, hostnamectl and networkctl talk to systemd over it
#  ca-certificates   2.2 MB  every AWS API and most apt repositories are HTTPS; SNAPSHOT builds need it too
#  netbase          <0.1 MB  /etc/services and /etc/protocols: service names in configs and libraries
#  libidn2-0         2.3 MB  resolute's systemd-resolved loads it at run time and only recommends it; without
#                            it, it can't resolve the host's own name, and every sudo waits and complains
#  iproute2          3.0 MB  the only way to see or change addresses and routes
# Dropped, `apt install` brings each one back:
#  cloud-init, netplan.io, lsb-release and Python (with cloud-guest-utils' growpart, which needs Python too)
#  initramfs-tools, zstd      no initramfs
#  grub-*                     see STATIC_BOOT
#  ec2-instance-connect       2.6 MB, nearly all of it curl and its libraries. SSH keys come from the key pair
#                             or user-data; Instance Connect *Endpoints* work without it
#  tzdata                     1.9 MB, came with Python. The clock is UTC
#  less                       0.2 MB; journalctl and systemctl page with `more`
#  iputils-ping               0.1 MB
PACKAGES=(
  linux-image-aws udev
  systemd-sysv systemd-resolved systemd-timesyncd dbus
  openssh-server sudo iproute2 ca-certificates netbase libidn2-0
)
# systemd-repart grows the root partition. noble has it in its systemd package, resolute in one of its own
# (0.9 MB with libfdisk1). The alternative, growpart's sfdisk, costs about the same on resolute and more on noble.
[[ $RELEASE == noble ]] || PACKAGES+=(systemd-repart)
SERVICES+=(sal-init.service sal-init-user-data.service)

TEST_INIT=sal-init
TEST_NO_PING=1

distro_pre_install() {
  ubuntu_distro_pre_install
  nano_setup Ubuntu
}
