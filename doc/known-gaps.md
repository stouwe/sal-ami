# Known gaps

- **The AMIs are private, and in one region.** The images are [public downloads](releases.md) that others can register. Public AMIs and regional copies come later (principle 13 in
  [project_principles.md](project_principles.md)).
- **Amazon Linux 2023 can be built, but CI doesn't build, test or publish it**, and it never ran on EC2. There is no arm64 image and no upgrade test, and
  upgrades with 512 MiB of memory depend on a dnf plugin of ours ([its known gaps](amazon-linux.md#known-gaps)).
- **IPv6-only subnets: the standard images need the metadata service's IPv6 endpoint**, or every boot takes 4 minutes
  longer. That is a fault in cloud-init, which the images can't fix. Hosts without an IPv6 address can't be reached, and on
  Ubuntu EC2 Instance Connect's upload of the host keys fails ([what happens and what works](ipv6-only.md)).
- **On Debian 12 a second network interface doesn't work by itself**: its cloud-init sets up no policy routing for it
  ([more](debian.md#debian-12-and-13-compared)).
- **Never launched on an encrypted volume.** That the images work there is proven only by static checks and in QEMU
  ([more](pipeline.md#publish-ci)).
- **Bare metal is tested by hand, not in CI** ([how](pipeline.md#bare-metal), and [which image on which type](pipeline.md#tested-by-legacy-bios-and-on-bare-metal)): on x86 every
  amd64 image ran there once, as a trial image or as the build of the pull request that added the BIOS boot, and none that `main` published. No virtualized type that boots only by BIOS (p4d, trn1, u-*) was tried. The boot by legacy BIOS, which all x86 bare metal
  uses, is tested in QEMU for every amd64 image, after upgrades too. On EC2 it is not repeated for new images, and there it was never tested
  after an upgrade.
- **Changing an instance from a type with UEFI to one that boots only by BIOS, or back, was not tested on EC2.** In QEMU, CI
  boots every upgraded amd64 image by UEFI first and then by BIOS. BIOS first and UEFI after was only done by hand, on Ubuntu 24.04, Debian 12 and 13 and
  `debian-nano`, after GRUB had been replaced or its packages reinstalled (2026-12-24 and 25).
- **Upgrades on a system that booted by BIOS are not in CI**: the upgrade test boots by UEFI until its last boot.
  By hand in QEMU, once each (2026-12-24 and 25):
  - Ubuntu 24.04 and Debian 13, booted by BIOS: all GRUB packages reinstalled, and `update-grub`. No errors; GRUB for BIOS was unchanged, the UEFI binary
    was rewritten, and the system then booted by BIOS and by UEFI.
  - Trial images of Ubuntu 24.04, `ubuntu-nano` 24.04 and Debian 13, booted by BIOS: one upgrade of all packages with a new kernel, which then booted by BIOS.
- **On Intel bare metal some of the host's functions have no driver** ([which](#intel-bare-metal)).
- **No CPU microcode in the images.** That matters only on bare metal, and [there it can be installed](#cpu-microcode).
- **No update reaches GRUB for legacy BIOS** on an existing instance ([what that means](#grub-for-legacy-bios)).
- **Xen instance types are not supported**, although EC2 lets you launch the amd64 images on them ([what happens](#xen-instance-types)).
- **arm64 boots in CI are emulated**: GitHub's arm runners have no KVM. The QEMU test also doesn't cover ENA, on either
  architecture. Only the EC2 smoke test covers both, so a pull request from a fork, which gets none, is tested less.
- **The wait for udev in Debian's initrd is tested on amd64 only** ([what it is for](debian.md#the-handover-from-the-initrd)): the test is
  written for amd64's QEMU machine and partition names. On arm64 only the static check looks whether the initrd runs the script. The panic it prevents was
  seen once in 178 launches of Debian 12 on EC2. That it is gone was shown in QEMU, not with a series of launches there.
- **Upgrades are tested in QEMU only**, not on EC2 ([limits](upgrade-test.md#limits)).
- **The release notes don't name every fixed CVE**, and of the kernel's only a part
  ([how many](releases.md#where-the-cves-come-from)).
- **A released manifest is not verified**, and so neither are the release notes and the page's list of changes. The image file is the one
  that became the AMI, but its manifest is what the build job's artifact says, and another job of the same run could have
  replaced that ([what is and isn't checked](releases.md#what-is-checked)). The [second build](pipeline.md#second-build) compares its image with
  the sha256 in that manifest, not with the image that is shipped ([how to check that one](releases.md#what-a-second-build-proves)), and the release
  doesn't look at its result. There is no attestation either.
- **Not every image can be built again**: one that was built from the live mirror, because the snapshot service failed
  or was too slow, or in a re-run of an old run, can't
  ([when](pipeline.md#the-package-snapshot)). For the others it depends on the snapshot services keeping the packages, and on having e2fsprogs 1.47.2
  ([more](building.md#repeat-a-build)).
- **That a stopped build cleans up is tested by hand, not in CI.** A build leg stops a build from the snapshot that takes too long
  ([when](pipeline.md#the-package-snapshot)). The script test for it uses a fake build. With real builds it was done by hand: 25 builds stopped
  at different moments left no mount, loop device or process behind.
- **A smoke test that couldn't run is not tried again by itself.** The image keeps its previous "latest" until a later
  run on `main` promotes a new one: a push, the weekly run or a manual one. The untested AMI stays a candidate until
  three newer ones of the same image were left unpromoted too, or for a day if somebody disabled it
  ([retention](pipeline.md#scheduled-rebuilds-and-retention-ci)).

## CPU microcode

On a virtualized instance the host loads the microcode, and a guest can't. On bare metal the CPU has what the platform's firmware loaded,
and that can be old. Seen on 2026-12-24 with Ubuntu 24.04:

| Type | Firmware's microcode |
|---|---|
| c5n.metal | 0x2006f05, older than the 0x2007006 in `intel-microcode`. Without the package, `/sys/devices/system/cpu/vulnerabilities` says `gather_data_sampling: Vulnerable: No microcode` and `old_microcode: Vulnerable` |
| c7i.metal-24xl, m8a.metal-24xl | current: Canonical's image, which has the packages, loaded nothing newer, and there are no such reports |

The images leave it out because the Intel package takes about 22 MiB, and for all other instances it does nothing. To install it
on bare metal, on Ubuntu:

    sudo apt-get update
    sudo apt-get install intel-microcode     # AMD: amd64-microcode
    sudo reboot

On Debian the packages are in `non-free-firmware`, so first:

    sudo sed -i 's/ main$/ main non-free-firmware/' /etc/apt/sources.list

- Tested in QEMU on Ubuntu 24.04 and Debian 13: the packages install, the new initrd starts with the microcode of the CPU it was made on, and the
  system boots by BIOS.
- Tested on c5n.metal with Ubuntu 24.04 (2026-12-25): after the install and the reboot the kernel says `microcode: Updated early from: 0x02006f05` and
  `Current revision: 0x02007006`. After it 21 MiB more of the disk was in use, the package lists of `apt-get update` included. What the `vulnerabilities` files say after it was not recorded. Not tested on bare metal: Debian 13, and
  `amd64-microcode`. Check with `journalctl -k -g microcode`.
- Only the microcode for the CPU of the running instance goes into the initrd (0.2 to 0.3 MB). After a change to another type, run `sudo update-initramfs -u`
  and reboot.
- On Ubuntu the empty package `sal-ami-no-microcode`, which the kernel package needs in its place, can stay. It doesn't get in the way.
- **Debian 12**: installing it has no effect, because its cloud kernel can't load microcode (`CONFIG_MICROCODE` is off).
- **ubuntu-nano and debian-nano** have no initrd to carry it, and their kernels can't load it later: `CONFIG_MICROCODE_LATE_LOADING` is off in
  7.0.0-1021-aws, both 24.04's and 26.04's, and in Debian 13's 6.12.122 cloud kernel. Use the standard image on such types.

## Intel bare metal

The Ubuntu images leave out some drivers that only bare metal can use. Compared on 2026-12-24, Ubuntu 24.04 with Canonical's image, which has all of them:

| Type | Missing in ours |
|---|---|
| c7i.metal-24xl | A driver for three parts: speed select (Intel SST), telemetry and On Demand, the chipset's GPIO pins. Also in-field scan (`intel_ifs`, a self-test of the CPU) and control of the uncore frequency |
| c5n.metal | Control of the uncore frequency |

On both, memory error reporting, power limits (RAPL), CPU frequency scaling and temperatures work; `ubuntu-nano` has no temperature sensors at all.

**Power limits on newer Xeons**: `intel_rapl_tpmi` is in the image but can't load, because `intel_vsec` and its TPMI module are left out. A Xeon whose power
limits can only be reached that way has no driver for power limits or energy readings. No such type was measured; probably these are the c8i, m8i and
r8i families and their variants.

[size.md](size.md#kernel-modules) has the devices and how to get all modules back. Debian's cloud kernels lack more than this ([debian.md](debian.md)).

## GRUB for legacy BIOS

The amd64 images have a second GRUB, for the types that have no UEFI ([disk layout](building.md#disk-layout)). It is made at build time and
stays as it is:

- **Updates of the GRUB packages change the UEFI binary only**, and an upgrade to a new release too. GRUB for BIOS has only to load `grub.cfg`, a kernel
  and an initrd. New images have the current one. Its security fixes nearly all concern Secure Boot, which BIOS doesn't have.
- **It reads `/boot/grub` from an ext4 root on partition 2**, or on nano the ESP. If you move the root to XFS, Btrfs, LVM or a second disk, the instance
  boots by UEFI only.
- A `grub.cfg` that needs a module it doesn't have gives an error on the console. CI checks for that after upgrades.

To replace it on a standard image by one that GRUB's own tools maintain:

    sudo apt-get update
    sudo apt-get install grub-pc-bin
    disk=/dev/$(lsblk -no PKNAME "$(findmnt -no SOURCE /)")   # the disk the root is on: not always nvme0n1
    sudo grub-install --target=i386-pc "$disk"

It takes about 6 MiB. It warns that the BIOS boot partition is under 1 MiB; the image fits all the same. Repeat the last two lines after an update of `grub-pc-bin`.
Tested in QEMU on Ubuntu 24.04, Debian 12 and 13: the system then boots by BIOS, and still by UEFI. For nano, see
[nano.md](nano.md#kernel-and-bootloader).

## Xen instance types

EC2 starts the amd64 images on Xen types (t2, m4, i3, ...) by BIOS. Nothing tests that, and it is not supported
([issue #39](https://github.com/stouwe/sal-ami/issues/39)). What happens:

| Image | On Xen |
|---|---|
| Ubuntu, `ubuntu-nano` | Boots. Tried once: 24.04 of both passed the smoke test on `i3.large` (2026-12-24) |
| Debian | Doesn't come up: the driver for Xen disks is a module, and it isn't in the initrd. Tried once, with Debian 13 on `i3.large` |
| `debian-nano` | Can't come up, for the same reason: it has no initrd. Not tried |

arm64 images are not concerned: no Graviton type is a Xen type.
