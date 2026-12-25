# Image size

About the standard Ubuntu images; [nano.md](nano.md) and [debian.md](debian.md) say what differs in the others.
What the image leaves out, how to get it back, what each reduction saves, and what was looked at and kept.
The reasons per item are comments in the config files.

## Result

Root filesystem used, in MiB, kernel 7.0.0-1021-aws, measured 2026-12-23 (`root_used_bytes` in `manifest.json`).
Before is without the reductions in the second table. The "disk used" in the [benchmarks](benchmarks.md) is about 10 MiB
higher, because it is measured on an instance that has booted.

| Image | Before | After |
|---|---|---|
| noble amd64 | 473.3 | 317.6 |
| resolute amd64 | 523.3 | 352.7 |

Saved per item, in MiB (disk blocks, before and after):

| Item | noble amd64 | resolute amd64 | Where |
|---|---|---|---|
| Kernel modules, with their directories and depmod index | 91.0 | 92.2 | `distros/ubuntu/dpkg-kernel-modules.conf` |
| initrd, because those modules are gone | 19.3 | 20.1 | same |
| initrd, `MODULES=list` instead of `most` | 8.0 | 9.1 | `initramfs_config` in `lib/bootloader.sh` |
| Device name database (udev hwdb) | 18.4 | 20.8 | `distros/ubuntu/dpkg-unused-data.conf` |
| initrd, copy of that database (estimated from its compressed size) | 2 | 2 | same |
| Prebuilt GRUB images | 7.0 | 7.3 | same |
| GRUB graphics font (three copies) | 6.9 | 6.9 | same |
| rust-coreutils translations | - | 7.2 | same |
| Man pages, docs and locales: the debootstrap packages' files, and all empty directories and links | 1.8 | 3.2 | `distros/ubuntu/dpkg-nodoc.conf`, `bootstrap_apply_excludes` in `lib/bootstrap.sh` |
| debconf and dpkg `*-old` backups | 1.2 | 1.2 | `lib/finalize.sh` |

A second kernel, as during an upgrade, takes about 100 MiB on resolute. [upgrade-test.md](upgrade-test.md) has the
space upgrades need on 1 GiB, and the settings that keep apt, old kernels and the journal within it.

## The disk and the snapshot

Since `image.raw` is [written from the files](building.md#repeat-a-build) instead of being the disk that the build ran on, all images are laid out differently.
The unused space is now empty; before, it had parts of files that the build deleted, and an EBS snapshot stored those too. What is
stored is counted in blocks of 512 KiB with anything but zeros in them. Built twice from the packages of 2026-12-23, by the old and the new build:

| Image, amd64 | Root used, MiB, before | after | Stored, MiB, before | after |
|---|---|---|---|---|
| Ubuntu 24.04 | 316.4 | 314.4 | 438 | 323 |
| Ubuntu 26.04 | 351.1 | 349.3 | 475 | 358 |
| Debian 12 | 371.3 | 367.6 | 544 | 376 |
| Debian 13 | 296.1 | 294.3 | 462 | 303 |
| `ubuntu-nano` 24.04 | 195.9 | 195.4 | 309 | 204 |
| `ubuntu-nano` 26.04 | 212.8 | 212.2 | 342 | 220 |
| `debian-nano` | 160.1 | 159.6 | 312 | 167 |

### Directories without an index

ext4 normally keeps a hash index in a directory of more than one block. The tool that writes the image doesn't make one, and the
kernel adds it only to a directory that outgrows its first block. So the large directories of the image stay without. The largest is `/var/lib/dpkg/info`, with about 1,050 entries.
Compared on 2026-12-25 with a copy of the image to which `e2fsck -D` had added the indexes, in a chroot:

| | Without index | With index |
|---|---|---|
| `dpkg --verify` of all packages, 24.04, median of 5 | 1002 ms | 976 ms |
| `apt-get check`, 24.04, median of 5 | 36 ms | 36 ms |
| Reinstall one package, 24.04, median of 5 | 149 ms | 160 ms |
| Install 500 small packages at once, 26.04, 3 times | 7.6 to 8.0 s | 8.1 to 8.3 s |

So the index makes no measurable difference, also when the directory grows to 2,078 entries. For more than that nothing was measured that is precise enough to tell.

## Packages it doesn't have

The images start from debootstrap's `minbase` and add only what [config.sh](../distros/ubuntu/config.sh) lists, without
recommended packages. Compared with the package manifests of Canonical's cloud images (24.04 and 26.04, amd64, 2026-12-23),
this is missing that people may count on. `apt-get install` brings it back, except Secure Boot
and the man pages.

In Canonical's minimal and server images:

| Missing | What that means |
|---|---|
| `apparmor` | No AppArmor profiles are loaded: services that ship one run unconfined |
| `unattended-upgrades` | Security updates are not installed by themselves |
| `libpam-systemd`, `dbus-user-session` | SSH logins get no logind session: `systemctl --user` and rootless containers need them |
| `shim-signed`, signed GRUB | No Secure Boot |
| BIOS GRUB's packages | The amd64 images do boot by BIOS, but [no update reaches that GRUB](known-gaps.md#grub-for-legacy-bios) |
| `snapd` | No snaps, and so no SSM agent, which Canonical's EC2 images have as a snap: no Session Manager or Run Command |
| `ubuntu-pro-client` | No `pro` command, for Ubuntu Pro and Livepatch |
| `ubuntu-release-upgrader-core` | No `do-release-upgrade` |
| `apport`, `ssh-import-id`, `wget`, `xz-utils`, `parted`, `pciutils`, `usbutils`, `kbd` | Tools (`curl` and `growpart` are there) |

In Canonical's server images only:

| Missing | What that means |
|---|---|
| `cron` | Use systemd timers, or install it: files in `/etc/cron.d` do nothing |
| `logrotate`, `rsyslog` | Logs are in the journal, which limits its own size. Files that other software writes to `/var/log` keep growing |
| `vim`, `nano` | No editor at all (`less` is there) |
| `man-db` | No `man`, and dpkg skips the pages themselves (`distros/ubuntu/dpkg-nodoc.conf`) |
| `polkitd` | `systemctl` can't ask for authorization: use `sudo` |
| `ufw`, `iptables`, `nftables` | No firewall tools; security groups still apply |
| `lvm2`, `mdadm`, `cryptsetup`, `xfsprogs`, `btrfs-progs` | Needed before using such volumes |
| `git`, `rsync`, `tmux`, `jq`, `gnupg`, `strace`, `tcpdump`, `bash-completion`, `needrestart`, ... | Tools |

## Kernel modules

dpkg's `path-exclude` skips the files when it unpacks a kernel, so an upgrade installs the same reduced set.
Of about 6,050 modules on amd64, about 2,640 are installed. A kernel postinst hook
(`/etc/kernel/postinst.d/sal-ami-empty-dirs`) removes the directories this leaves empty. The excluded classes, in MiB:

| Class | amd64 | arm64 |
|---|---|---|
| Media and graphics: V4L, DVB, GPU and display drivers | 28.0 | 30.4 |
| Networking hardware: Wi-Fi, cellular, NFC, NICs other than ENA and mlx5, PHY and switch chips, RDMA other than EFA and mlx5 | 29.4 | 29.6 |
| Storage hardware: RAID, SAS and Fibre Channel adapters, raw flash, SD/eMMC, UFS | 6.5 | 6.9 |
| Sensors, input, USB, FireWire, Thunderbolt, ISDN, comedi, staging | 15.5 | 15.3 |
| Laptop and board drivers: hotkeys, batteries, SoC clocks, pins, regulators | 5.2 | 10.3 |

On bare metal the instance sees the whole host, so more hardware counts there. What the exclusions cost on it was compared by hand on
2026-12-24, with Canonical's Ubuntu 24.04 image, which has all modules, next to ours:

| Type | Devices without a driver in ours that have one in Canonical's |
|---|---|
| c5n.metal, m8a.metal-24xl | none |
| c7i.metal-24xl | Speed select (Intel SST: PCI 8086:3251, 8086:3259), Intel's vendor-specific functions (8086:09a7: telemetry, On Demand), the chipset's GPIO pins (ACPI INTC1071). No device, but also missing: in-field scan (`intel_ifs`) |

- The same on both images, on all three: the EDAC controllers (memory errors), RAPL (power limits), temperature sensors, CPU
  frequency drivers, thermal zones. No unit failed.
- Not tied to a device in that table, but Canonical's image loads them and ours doesn't: `intel_ifs` (in-field scan, a self-test of the CPU) on c7i.metal-24xl, and
  the driver that sets the uncore frequency on c5n.metal and c7i.metal-24xl.
- Missing without effect there: AMD's HSMP drivers. Canonical's image didn't load them on m8a.metal-24xl either.
- `intel_rapl_tpmi` is installed but can't load, because `intel_vsec` and its TPMI module are excluded. It does the power limits of Xeons that have the TPMI
  interface. No such type was tested ([more](known-gaps.md#intel-bare-metal)).
- m6g.metal (Graviton) has no device that lacks its driver. Other Graviton `.metal` types were not compared.
- Every Nitro type has ENA and NVMe disks, bare metal included. The GPUs are NVIDIA's. The one other entry is `trn3.48xlarge`, where the "GPU" is
  AWS's own accelerator (Annapurna, Trainium3), for which none of the excluded drivers is (`describe-instance-types` in 17 regions, 2026-12-24).

`tests/check-image.sh` fails if an installed module needs an excluded one. The exceptions are in `distros/ubuntu/kernel-modules-dangling`. The header of the exclusion list names
the kernels it was validated against, which are all aws kernel series noble and resolute offer.

This does affect:
- **v4l2loopback** (virtual camera): needs the V4L core. Restore the full set.
- **usbip**: HID devices (including security keys), storage, modems and FTDI, CP210x, CH341 and PL2303 serial
  adapters work with the installed modules; other USB devices need the full set. Not tested with a device.
- **lsusb** (`usbutils`, not installed): shows IDs without vendor and model names, which it reads from the
  excluded udev database. `lspci` has its own.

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

`dpkg --verify` reports excluded files as missing. For the modules package that is about
4,000 lines: 3,400 modules, and 640 directories that the postinst hook removed.

`/usr/share/man/man1` to `man8` exist, each with only a `.keep` file. Packages with man pages of their own elsewhere
(Java, PostgreSQL) link them there with `update-alternatives`, which fails if the directory is missing.

## initrd

The drivers for the root disk (NVMe, virtio) and ext4 are built into the aws kernel on both architectures, so
the initrd needs hardly any modules. It has ENA, xfs and btrfs, plus the disk drivers by name in case a later
kernel makes them modules. It doesn't depend on the build host. `tests/check-image.sh` checks that ENA, xfs and
btrfs are in it, because no boot test uses them there, and that it has no more than 50 modules.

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
| hwmon, RTC modules | up to 3 each | On bare metal the CPU, chipset and NVMe temperatures come from hwmon modules. The RTC ones are for real clock chips; not tested whether any `.metal` type needs one. |
| IPMI modules | up to 3 | Not found to be of use so far: c7i.metal-24xl and m8a.metal-24xl have no IPMI device, and on c5n.metal its detection fails. Other `.metal` types were not checked. |
| OCFS2, GFS2, Ceph and other filesystems | under 1 each | Usable on EC2, e.g. on multi-attach volumes. |
