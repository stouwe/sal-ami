# Per-distro config, sourced by build.sh. Inputs: RELEASE, ARCH (amd64|arm64).
# Outputs: variables below, plus the distro_* hooks. The tests source it too, for the TEST_* variables.

case "$ARCH" in
  amd64) GRUB_PKG=grub-efi-amd64; GRUB_TARGET=x86_64-efi ;;
  arm64) GRUB_PKG=grub-efi-arm64; GRUB_TARGET=arm64-efi ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 1 ;;
esac
MIRROR="${MIRROR:-http://deb.debian.org/debian}"

BOOTSTRAP_VARIANT=minbase

# MIRROR is what the finished image uses (Debian's cloud-init config leaves sources.list alone). With
# SNAPSHOT=<YYYYMMDDTHHMMSSZ> the build itself (debootstrap, apt) reads from snapshot.debian.org
# instead, for reproducible package versions; the service picks the last snapshot before that time.
BUILD_MIRROR="$MIRROR"
BOOTSTRAP_EXTRA=()
if [[ -n "${SNAPSHOT:-}" ]]; then
  BUILD_MIRROR="http://snapshot.debian.org/archive/debian/$SNAPSHOT"
fi

# Everything beyond minbase must be listed; --no-install-recommends is used.
#  linux-image-cloud-*    Debian's kernel for cloud VMs (ENA, NVMe, virtio), as in its official EC2 images;
#                         35 MB installed instead of 106 on trixie, 106 instead of 401 on bookworm, whose
#                         modules are not compressed
#  systemd-sysv           provides /sbin/init
#  netplan.io             renderer cloud-init drives (-> systemd-networkd). cloud-init could write networkd
#                         files itself (~6 MB less), but calls that renderer experimental and only sets up
#                         EC2's policy routing for secondary network interfaces through netplan; without it
#                         replies from those interfaces' addresses leave through the wrong one. bookworm's
#                         cloud-init (22.4) doesn't set that up at all: doc/known-gaps.md
#  systemd-resolved       /etc/resolv.conf points at its stub
#  systemd-timesyncd      time sync (from Amazon Time Sync, see lib/bootstrap.sh)
#  cloud-guest-utils      growpart, so the root fs grows to the launched volume size
#  linux-sysctl-defaults  Debian's sysctl defaults: link/FIFO protection in /tmp, rp_filter, and
#                         ping_group_range, without which ping works only as root. New in trixie. On bookworm
#                         procps has the link/FIFO protection, ping has a file capability, and rp_filter stays
#                         off, as in Debian's own images
#  netbase                /etc/services and /etc/protocols: service names in configs and libraries. On trixie
#                         python3 brings it, on bookworm nothing does
#  zstd                   initramfs-tools COMPRESS=zstd (its default) needs the binary; without it
#                         mkinitramfs falls back to gzip
#  curl                   the Ubuntu images (through ec2-instance-connect) and Debian's own cloud image have it;
#                         without it, user-data that does "curl ... | sh" or queries IMDS fails (7 MB with
#                         its libraries)
#  dbus, sudo, iproute2, iputils-ping, less: basic admin usability
# Not here: ec2-instance-connect (not in Debian), lsb-release and ca-certificates (cloud-init depends
# on them), a microcode stand-in as on Ubuntu (Debian's kernel doesn't depend on microcode).
RELEASE_PACKAGES=(linux-sysctl-defaults); [[ $RELEASE != bookworm ]] || RELEASE_PACKAGES=(procps netbase)
PACKAGES=(
  "$GRUB_PKG" initramfs-tools "linux-image-cloud-$ARCH"
  cloud-init cloud-guest-utils openssh-server
  systemd-sysv systemd-resolved systemd-timesyncd netplan.io dbus sudo
  iproute2 iputils-ping less curl "${RELEASE_PACKAGES[@]}" zstd
)
SERVICES=(systemd-networkd systemd-networkd.socket systemd-resolved systemd-timesyncd)

# What the tests expect of the image (tests/*.sh; passed to tests/guest-checks.sh as SAL_*).
TEST_USER="admin"                  # login user
TEST_KERNEL="-cloud-$ARCH\$"       # extended regex for uname -r
TEST_APT_HOST=deb.debian.org       # host looked up in the DNS check
TEST_INIT=cloud-init               # first-boot system
# Modules the tests want that Debian's cloud kernel is built without: see doc/debian.md.
TEST_NO_MODULES="efa ib_iser ipmi_si"                                       # EFA, iSER and IPMI are off
TEST_NO_MODULES+=" virtio_gpu video drm_ttm_helper drm_display_helper"      # CONFIG_DRM is off
TEST_NO_MODULES+=" usbhid vhci_hcd ftdi_sio"                                # CONFIG_USB_SUPPORT is off
if [[ $ARCH == arm64 ]]; then TEST_NO_MODULES+=" hid_generic uhid"; fi      # CONFIG_HID is off on arm64 only

# $1: mirror (default: the live one)
distro_sources_list() {
  local m="${1:-$MIRROR}" security=http://deb.debian.org/debian-security
  local opts="signed-by=/usr/share/keyrings/debian-archive-keyring.gpg"
  if [[ "$m" == http://snapshot.debian.org/* ]]; then
    security="${m/archive\/debian/archive\/debian-security}"
    opts+=" check-valid-until=no"   # a snapshot's -updates and -security indexes expire after a week
  fi
  cat <<EOS
deb [$opts] $m $RELEASE main
deb [$opts] $m $RELEASE-updates main
deb [$opts] $security $RELEASE-security main
EOS
}

# LLMNR looks up names without a dot by asking the local network. Debian's systemd-resolved has it on, Ubuntu's
# doesn't. In a VPC nobody answers, so each such name costs seconds. cloud-init looks up two before the network
# is configured (in case the metadata service has another name), which held up SSH by 5 s on every boot of trixie.
# On bookworm it only just misses that: there it asks some 0.3 s before systemd-resolved is up (doc/boot-time.md).
# Its own function because debian-nano, which has its own distro_pre_install, needs it too.
debian_llmnr_off() {
  mkdir -p "$MNT/etc/systemd/resolved.conf.d"
  cat > "$MNT/etc/systemd/resolved.conf.d/60-sal-ami.conf" <<'EOT'
# sal-ami: no name lookups by multicast (LLMNR), which a VPC doesn't carry.
[Resolve]
LLMNR=no
EOT
}

# Called by lib/bootstrap.sh before the package install, with the chroot set up.
distro_pre_install() {
  # bookworm's udev package has its files in /lib, a symlink to /usr/lib. dpkg compares the excludes with the path in
  # the package, so it needs those in dpkg-unused-data.conf a second time.
  if [[ $RELEASE == bookworm ]]; then
    { echo "# The excludes of /usr/lib/udev in 02-unused-data, for packages that still install to /lib."
      sed -n 's|^path-exclude=/usr/lib/udev/|path-exclude=/lib/udev/|p' "$DISTRO_DIR/dpkg-unused-data.conf"
    } > "$MNT/etc/dpkg/dpkg.cfg.d/04-unused-data-lib"
  fi
  # cloud-init settings that differ from the Debian package's.
  install -D -m 644 "$DISTRO_DIR/cloud-init.cfg" "$MNT/etc/cloud/cloud.cfg.d/10_sal-ami.cfg"
  debian_llmnr_off
  # The initrd waits for udev before it hands over to the system, or the kernel can panic (doc/debian.md). In /etc, so the
  # initrds of later kernels have it too. Not for Ubuntu: its initrd has another run-init, which can't fail that way.
  install -D -m 755 "$DISTRO_DIR/initramfs-udev-exit" "$MNT/etc/initramfs-tools/scripts/init-bottom/sal-ami-udev-exit"
  # Let upgrades of the GRUB package update the fallback loader too; see bootloader_defaults in lib/bootloader.sh.
  echo "$GRUB_PKG grub2/force_efi_extra_removable boolean true" | chroot "$MNT" debconf-set-selections
}
