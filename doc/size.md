# Image size

What the image leaves out, how to get it back, what each reduction saves, and what was looked at and kept.
The reasons per item are comments in the config files.

## Result

Root filesystem used, in MiB, kernel 7.0.0-1021-aws, measured 2026-12-23 (`root_used_bytes` in `manifest.json`):

| Image | Before | After |
|---|---|---|
| noble amd64 | 473.3 | 321.3 |
| resolute amd64 | 523.3 | 357.0 |

Saved per item, in MiB (disk blocks, before and after):

| Item | noble amd64 | resolute amd64 | Where |
|---|---|---|---|
| Kernel modules, with their depmod index | 88.4 | 89.6 | `distros/ubuntu/dpkg-kernel-modules.conf` |
| initrd, because those modules are gone | 19.3 | 20.1 | same |
| initrd, `MODULES=list` instead of `most` | 8.0 | 9.1 | `initramfs_config` in `lib/bootloader.sh` |
| Device name database (udev hwdb) | 18.4 | 20.8 | `distros/ubuntu/dpkg-unused-data.conf` |
| initrd, copy of that database (estimated from its compressed size) | 2 | 2 | same |
| Prebuilt GRUB images | 7.0 | 7.3 | same |
| GRUB graphics font (three copies) | 6.9 | 6.9 | same |
| rust-coreutils translations | - | 6.8 | same |
| Man pages and docs of the debootstrap packages | 0.9 | 2.2 | `bootstrap_apply_excludes` in `lib/bootstrap.sh` |
| debconf and dpkg `*-old` backups | 1.2 | 1.2 | `lib/finalize.sh` |

A second kernel, as during an upgrade, takes about 100 MiB on resolute.

## Kernel modules

dpkg's `path-exclude` skips the files when it unpacks a kernel, so an upgrade installs the same reduced set.
Of about 6,050 modules on amd64, about 2,680 are installed. The excluded classes, in MiB:

| Class | amd64 | arm64 |
|---|---|---|
| Media and graphics: V4L, DVB, GPU and display drivers | 28.0 | 30.4 |
| Networking hardware: Wi-Fi, cellular, NFC, NICs other than ENA and mlx5, PHY and switch chips, RDMA other than EFA and mlx5 | 29.4 | 29.6 |
| Storage hardware: RAID, SAS and Fibre Channel adapters, raw flash, SD/eMMC, UFS | 6.5 | 6.9 |
| Sensors, input, USB, FireWire, Thunderbolt, ISDN, comedi, staging | 15.8 | 15.6 |
| Laptop and board drivers: hotkeys, batteries, SoC clocks, pins, regulators | 4.7 | 10.3 |

A few dozen modules at most are installed but depend on an excluded one, such as hwmon drivers for USB fan
controllers. They drive hardware EC2 doesn't have either. `tests/check-image.sh` lists what they miss.

This does affect:
- **g4ad instances** (AMD Radeon Pro V520): the in-kernel `amdgpu` driver is excluded. Restore the full set and
  install `linux-firmware`, or use AMD's own driver package.
- **v4l2loopback** (virtual camera): needs the V4L core. Restore the full set.

### Restoring the full set on an instance

    sudo rm /etc/dpkg/dpkg.cfg.d/03-kernel-modules
    sudo apt-get update
    sudo apt-get install --reinstall linux-modules-$(uname -r)

This needs about 90 MiB, applies to later kernels too, and rebuilds the module index and the initrd. To have
all storage and filesystem drivers in the initrd as well (about 30 MiB per kernel):

    sudo rm /etc/initramfs-tools/conf.d/sal-ami.conf
    sudo update-initramfs -u -k all

The other excluded files come back the same way: remove `/etc/dpkg/dpkg.cfg.d/02-unused-data` and reinstall
the package (`udev`, `grub-common`, ...).

`dpkg --verify` reports excluded files as missing. For the modules package that is about 3,400 lines.

## initrd

The drivers for the root disk (NVMe, virtio) and ext4 are built into the aws kernel on both architectures, so
the initrd needs hardly any modules. It has ENA, xfs and btrfs, plus the disk drivers by name in case a later
kernel makes them modules. It doesn't depend on the build host.

A root filesystem other than ext4, xfs or btrfs, or one on NFS, needs its module added to
`/etc/initramfs-tools/modules` before switching to it.

## Looked at and kept

| Candidate | Size (MiB) | Why it stays |
|---|---|---|
| `/boot/System.map-*` | 10 (arm64: 8) | The postinst of `linux-modules-*` (and of the zfs modules package) runs `depmod -F` on it. Without it that fails, prints FATAL on each kernel upgrade, and installing a separate modules package doesn't update the index. |
| `kheaders` module | 4.5 | BCC tools read kernel headers from it when `linux-headers` isn't installed. |
| zfs modules | 2 | ZFS on EC2 is common enough. noble has them inside the modules package. On resolute `linux-image-aws` depends on a separate package. |
| mlx5 modules | 1.5 | P6 instances expose their NVSwitches as ConnectX-7 devices. |
| gnu-coreutils next to rust-coreutils (resolute) | 7 | `coreutils-from-uutils` pre-depends on both. |
| libc-gconv-modules-extra (resolute) | 8 | `libc6` depends on it (noble has the files in `libc6`). Without them `iconv` loses character sets. |
| python3-passlib (resolute) | 4.5 | `cloud-init` depends on it. Only the Azure and NetBSD code uses it. Dropping it means installing `cloud-init-base` instead, on resolute only. |
| CAN bus modules | 0.8 | Virtual CAN (`vcan`) works without hardware and is used for automotive development. |
| hwmon, RTC, ATA modules | 1 to 3 each | A `.metal` instance may use them. |
| OCFS2, GFS2, Ceph and other filesystems | under 1 each | Usable on EC2, e.g. on multi-attach volumes. |
