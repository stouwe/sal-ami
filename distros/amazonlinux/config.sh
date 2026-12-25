# Per-distro config, sourced by build.sh. Inputs: RELEASE, ARCH, RELEASEVER (lib/dnf.sh).
# The tests source it too, for the TEST_* variables. amd64 only so far.
# shellcheck shell=bash disable=SC2034
[[ $RELEASE == 2023 ]] || { echo "unsupported release: $RELEASE" >&2; exit 1; }
[[ $ARCH == amd64 ]] || { echo "unsupported arch: $ARCH" >&2; exit 1; }
PACKAGE_FAMILY=dnf    # lib/dnf.sh instead of lib/bootstrap.sh
RPM_ARCH=x86_64
GRUB_PKG=grub2-efi-x64-ec2
MIRROR="${MIRROR:-https://cdn.amazonlinux.com/al2023}"

# Amazon's container root filesystem, whose dnf installs the packages (lib/dnf.sh). Only that: the packages are those of RELEASEVER.
# Bumped by hand, with the sha256 from SHA256SUMS in the same directory. Not one per RELEASEVER: some have none, the name of the others
# can't be derived, and it appears hours after the packages.
BUILDER_VERSION=2023.12.20261219.0
BUILDER_FILE=container/al2023-container-$BUILDER_VERSION-x86_64.tar.xz
BUILDER_SHA256=58ba397d988e18e621760411e99b8e4ef2b961f04a74129c252135b76e397644

PACKAGES=(
  # --- base ---
  system-release                          # os-release, and the release version that dnf upgrades within
  amazon-linux-repo-s3                    # the repository, in S3 in the instance's region
  dnf
  glibc-minimal-langpack                  # C.UTF-8 only; without it dnf takes the locales of all languages
  systemd                                 # init
  selinux-policy-targeted                 # as in Amazon's image; permissive (lib/dnf.sh)
  # --- boot ---
  kernel6.18                              # as Amazon's current minimal image; supported to the end of life of AL2023
  "$GRUB_PKG"                             # prebuilt GRUB for UEFI
  dracut-config-ec2 dracut-config-generic # an initramfs with EC2's drivers, and for every instance type
  e2fsprogs                               # fsck and resize2fs of the root filesystem
  # --- first boot and access ---
  cloud-init cloud-init-cfg-ec2
  cloud-utils-growpart                    # grows the root partition to the volume
  openssh-server
  ec2-instance-connect                    # SSH with a key pushed through the EC2 API
  sudo
  passwd
  # --- network and time ---
  systemd-networkd systemd-resolved
  amazon-ec2-net-utils                    # Amazon's network configuration, also for interfaces added later
  chrony amazon-chrony-config             # Amazon Time Sync
  ca-certificates                         # HTTPS
  # --- what an administrator expects to find ---
  iproute iputils                         # ip, ping
  less procps-ng                          # pager; ps, top, free
  tar                                     # neither rpm nor dnf brings it, and scripts expect it
)
SERVICES=(systemd-networkd systemd-resolved sshd chronyd cloud-init-local cloud-init cloud-config cloud-final)
# Home directories of systemd-homed and its user database, and updates of systemd-boot: none is used here.
NO_SERVICES=(systemd-homed.service systemd-homed-activate.service systemd-userdbd.socket systemd-boot-update.service)

TEST_USER=ec2-user                        # login user
TEST_KERNEL="\\.amzn2023\\.$RPM_ARCH\$"   # extended regex for uname -r
TEST_APT_HOST=cdn.amazonlinux.com         # host looked up in the DNS check
TEST_INIT=cloud-init                      # first-boot system
# In kernel6.18-modules-extra, which the image doesn't have (doc/amazon-linux.md):
TEST_NO_MODULES='virtio_scsi virtio_console ib_iser ipmi_si virtio_rng virtio_gpu ecc drm_ttm_helper drm_display_helper vhci_hcd ftdi_sio'
TEST_NO_MODULES+=' usbhid'                # is there, but all it needs is in that package
TEST_INITRD_MODULES='nvme virtio_pci virtio_blk ena ext4'   # what the root disk and filesystem need
