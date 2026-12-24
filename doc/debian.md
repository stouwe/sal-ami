# Debian images

About the standard image, `debian`. The smaller `debian-nano`, without cloud-init and Python, uses 161 MiB on amd64:
[nano.md](nano.md#debian-nano).

Debian 13 (trixie), amd64 and arm64: `./build.sh debian trixie amd64`. The build host needs Debian's keyring
(package `debian-archive-keyring`) besides the packages the Ubuntu images need. Log in as `admin`.

## Size

| Image | Root used (MiB) | Packages |
|---|---|---|
| trixie amd64 | 297 | 231 |
| trixie arm64 | 345 | 231 |

arm64 is larger mostly because its kernel image is not compressed (30 MB against 12) and its libraries are
aligned to 64 KiB pages.

What was left out, in MiB on amd64: translations, docs and man pages of the packages debootstrap unpacks (about 40;
most Debian packages carry their own translations, Ubuntu has language packs for that), and the rest of
[dpkg-unused-data.conf](../distros/debian/dpkg-unused-data.conf) with the short initrd module list (45). On arm64
also the kernel's device trees (22), which only boards without ACPI use.

[size.md](size.md) is about the Ubuntu images. Its parts on the initrd, the udev database (`lsusb` shows no names)
and the GRUB files hold here too, and those files come back the same way.

There is no kernel module exclude list as on Ubuntu: all modules of the cloud kernel together are 25 MiB.

## What is in it, and what differs from the Ubuntu images

The reasons per package are comments in [config.sh](../distros/debian/config.sh). Everything in `lib/` is shared,
so boot setup, SSH and time sync defaults are the same.

- **Kernel**: `linux-image-cloud-*`. NVMe, virtio-pci and ext4 are built in; ENA and virtio-blk are modules, on both
  architectures. It is built without some drivers the Ubuntu kernel has:
  - `efa` (and IPoIB, iSER): **no Elastic Fabric Adapter RDMA**. This matters for HPC and multi-node ML; install AWS's EFA
    driver or `linux-image-amd64`/`linux-image-arm64` there. Normal networking on EFA-capable instances uses ENA.
  - `ipmi_si`: no IPMI. Only a Graviton `.metal` instance could use it; x86 `.metal` types boot legacy BIOS only, so
    they can't run this UEFI image at all.
  - The whole graphics layer (`CONFIG_DRM`), including the helpers NVIDIA's display module links against. On GPU
    instances, install the generic kernel (`linux-image-amd64`/`linux-image-arm64`) before NVIDIA's driver. Not tested.
  - USB, so also usbip (USB over the network), and on arm64 HID.
- **Network**: cloud-init, netplan, systemd-networkd, as on Ubuntu. cloud-init can write networkd files without
  netplan (about 6 MiB less), but calls that renderer experimental, and it sets up policy routing for secondary
  network interfaces only through netplan.
- **apt sources**: `deb.debian.org`, `main` only, without `deb-src` and backports. Debian's cloud-init leaves the
  image's `/etc/apt/sources.list` alone; for user-data to replace it, set `apt: {preserve_sources_list: false}`.
- **Not in Debian**: `ec2-instance-connect`. SSH keys come from the launch key pair or user-data. An EC2 Instance
  Connect *Endpoint* works; pushing a temporary key (`aws ec2-instance-connect ssh` without a key file) doesn't.
- **curl** is installed explicitly, because user-data scripts often need it. The Ubuntu images get it through
  `ec2-instance-connect`.
- **Microcode**: Debian's kernel doesn't depend on it, so no stand-in package is needed.
- `linux-sysctl-defaults` is listed explicitly: without it, only root can use `ping`.

`SNAPSHOT=<YYYYMMDDTHHMMSSZ>` builds from snapshot.debian.org, for both the main and the security archive.

## Compared to Debian's official EC2 image

Compared with the package manifest of `debian-13-ec2-amd64` version 20261217-2695, which has 337 packages.
Both use the cloud kernel, cloud-init, netplan, systemd-networkd and the user `admin`. The official image also has:

- `unattended-upgrades`: **this image does not install security updates by itself**, like our Ubuntu images;
- the signed shim and GRUB (UEFI Secure Boot) and BIOS GRUB (Xen and x86 `.metal` types): ours is UEFI only, without Secure Boot;
- `apparmor`, `polkitd` and `libpam-systemd`: without the last, SSH logins get no logind session, so
  `systemctl --user` and rootless containers need it installed;
- `awscli`, `amazon-ec2-utils` (`/dev/xvd*` and `/dev/sd*` names for NVMe volumes), editors (`vim`, `nano`),
  `man-db`, `wget`, `tcpdump` and other tools.
