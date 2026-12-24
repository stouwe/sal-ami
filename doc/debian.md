# Debian images

About the standard image, `debian`. The smaller `debian-nano` (Debian 13 only), without cloud-init and Python, uses
161 MiB on amd64: [nano.md](nano.md#debian-nano).

Debian 13 (trixie) and 12 (bookworm), amd64 and arm64: `./build.sh debian trixie amd64`. The build host needs Debian's
keyring (package `debian-archive-keyring`) besides the packages the Ubuntu images need. Log in as `admin`.

| Release | Regular support until | LTS until: the last day we build it |
|---|---|---|
| Debian 13 (trixie) | 2028-08-09 | 2030-06-30 |
| Debian 12 (bookworm) | 2026-07-11 | 2028-06-30 |

Debian LTS counts as support here: its updates are free and come through the same `<release>-security` archive.
[What happens after that](pipeline.md#when-an-image-reaches-its-end-of-life).

## Size

| Image | Root used (MiB) | Packages |
|---|---|---|
| trixie amd64 | 297 | 230 |
| trixie arm64 | 345 | 230 |
| bookworm amd64 | 372 | 229 |
| bookworm arm64 | 394 | 229 |

On trixie, arm64 is larger mostly because its kernel image is not compressed (30 MB against 12) and its libraries are
aligned to 64 KiB pages.

What was left out, in MiB on amd64: translations, docs and man pages of the packages debootstrap unpacks (about 40;
most Debian packages carry their own translations, Ubuntu has language packs for that), and the rest of
[dpkg-unused-data.conf](../distros/debian/dpkg-unused-data.conf) with the short initrd module list (45). On arm64
also the kernel's device trees (22), which only boards without ACPI use.

[size.md](size.md) is about the Ubuntu images. Its parts on the initrd, the udev database (`lsusb` shows no names)
and the GRUB files hold here too, and those files come back the same way.

There is no kernel module exclude list as on Ubuntu: all modules of the cloud kernel together are 25 MiB on trixie.
On bookworm they are 92, because its kernel packages don't compress them. It fits, so they all stay.

## Debian 12 and 13 compared

Both come from the same config and pass the same tests, which use one network interface. What differs on bookworm, and why:

- **A second network interface doesn't work by itself.** cloud-init 22.4 gives it an address but, unlike 25.1 on trixie, no
  policy routing: replies from its address leave through the first interface, and EC2 drops them. Use trixie for that, or
  add the routing rules yourself.
- **Kernel modules are not compressed** (Linux 6.1). That is nearly all of the difference in size, and it makes each extra
  kernel take 125 MiB instead of 55 during an upgrade ([upgrade-test.md](upgrade-test.md)).
- `virtio-pci` is a module too, not built in. It is in the initrd, like virtio-blk.
- `linux-sysctl-defaults` doesn't exist yet. `procps` has its link and FIFO protection for `/tmp`, and `ping` works without root
  through a file capability. Reverse path filtering (`rp_filter`) stays off, as in Debian's own bookworm images.
- `netbase` (`/etc/services`, `/etc/protocols`) is listed explicitly: on trixie Python brings it.
- udev's files are packaged under `/lib` instead of `/usr/lib`, so dpkg needs the excludes for the device name database in that
  form too. The build writes them to `/etc/dpkg/dpkg.cfg.d/04-unused-data-lib`.
- **cloud-init 22.4 doesn't configure interfaces that are attached while the instance runs**, unless user-data turns that on
  ([boot-time.md](boot-time.md#network-interfaces-attached-while-the-instance-runs)).
- **Boot time**: bookworm has the same settings as trixie, but what they gain on EC2 was not measured ([boot-time.md](boot-time.md#debian-12)).
- cloud-init 22.4 also lacks the user-data keys that newer versions added. It brings `isc-dhcp-client`; on trixie `dhcpcd-base`.

On both, the first kernel upgrade on an instance also installs `apparmor`, which the kernel package recommends, and on
bookworm `firmware-linux-free` (small).

## What is in it, and what differs from the Ubuntu images

The reasons per package are comments in [config.sh](../distros/debian/config.sh). Everything in `lib/` is shared,
so boot setup, SSH and time sync defaults are the same.

- **Kernel**: `linux-image-cloud-*`. NVMe, virtio-pci (on trixie) and ext4 are built in; ENA and virtio-blk are modules, on both
  architectures. It is built without some drivers the Ubuntu kernel has:
  - `efa` (and IPoIB, iSER): **no Elastic Fabric Adapter RDMA**. This matters for HPC and multi-node ML; install AWS's EFA
    driver or `linux-image-amd64`/`linux-image-arm64` there. Normal networking on EFA-capable instances uses ENA.
  - `ipmi_si`: no IPMI. Only bare metal could use it, and there none was found that works ([size.md](size.md#kernel-modules)).
  - EDAC and hwmon: on bare metal no reports of memory errors from the memory controller, and no temperature sensors. On c5n.metal
    the Ubuntu image has both. Power limits (RAPL) and thermal zones are there. On bookworm also no `intel_idle`, no machine-check
    handling (`CONFIG_X86_MCE`) and no loading of CPU microcode. The generic kernel (`linux-image-amd64`)
    was not tested on bare metal.
  - The whole graphics layer (`CONFIG_DRM`), including the helpers NVIDIA's display module links against. On GPU
    instances, install the generic kernel (`linux-image-amd64`/`linux-image-arm64`) before NVIDIA's driver. Not tested.
  - USB, so also usbip (USB over the network), and on arm64 HID.
- **Network**: cloud-init, netplan, systemd-networkd, as on Ubuntu. cloud-init can write networkd files without
  netplan (about 6 MiB less), but calls that renderer experimental, and it sets up policy routing for secondary
  network interfaces only through netplan, and only [on trixie](#debian-12-and-13-compared).
- **apt sources**: `deb.debian.org`, `main` only, without `deb-src` and backports. Debian's cloud-init leaves the
  image's `/etc/apt/sources.list` alone; for user-data to replace it, set `apt: {preserve_sources_list: false}`.
- **IPv6-only subnets**: as on Ubuntu, launch with the metadata service's IPv6 endpoint on ([how](ipv6-only.md)).
- **Not in Debian**: `ec2-instance-connect`. SSH keys come from the launch key pair or user-data. An EC2 Instance
  Connect *Endpoint* works; pushing a temporary key (`aws ec2-instance-connect ssh` without a key file) doesn't.
- **curl** is installed explicitly, because user-data scripts often need it. The Ubuntu images get it through
  `ec2-instance-connect`.
- **Microcode**: Debian's kernel doesn't depend on it, so no stand-in package is needed.
- **LLMNR is off** in `systemd-resolved`, as on Ubuntu: it delayed every boot of trixie by 5 s. On bookworm no such delay was found, but
  it makes looking up unknown short names slow there too ([boot-time.md](boot-time.md#debian-12)).
- `linux-sysctl-defaults` (trixie) is listed explicitly: without it, only root can use `ping`.

`SNAPSHOT=<YYYYMMDDTHHMMSSZ>` builds from snapshot.debian.org, for both the main and the security archive.

## Compared to Debian's official EC2 image

Compared with the package manifests of `debian-13-ec2-amd64` (337 packages) and `debian-12-ec2-amd64` (338), both version
20261217-2695. Ours and theirs use the cloud kernel, cloud-init, netplan, systemd-networkd and the user `admin`. The
official images also have:

- `unattended-upgrades`: **this image does not install security updates by itself**, like our Ubuntu images;
- the signed shim and GRUB (UEFI Secure Boot), and BIOS GRUB as an installed package. Ours boots by BIOS too, but
  [no update reaches that GRUB](known-gaps.md#grub-for-legacy-bios);
- `apparmor`, `polkitd` and `libpam-systemd`: without the last, SSH logins get no logind session, so
  `systemctl --user` and rootless containers need it installed;
- `awscli`, `amazon-ec2-utils` (`/dev/xvd*` and `/dev/sd*` names for NVMe volumes), editors (`vim`, `nano`),
  `man-db`, `wget`, `tcpdump` and other tools.
