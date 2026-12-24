# Known gaps

- **The AMIs are private, and in one region.** The images are [public downloads](releases.md) that others can register. Public AMIs and regional copies come later (principle 13 in
  [project_principles.md](project_principles.md)).
- **IPv6-only subnets: the standard images need the metadata service's IPv6 endpoint**, or every boot takes 4 minutes
  longer. That is a fault in cloud-init, which the images can't fix. Hosts without an IPv6 address can't be reached, and on
  Ubuntu EC2 Instance Connect's upload of the host keys fails ([what happens and what works](ipv6-only.md)).
- **On Debian 12 a second network interface doesn't work by itself**: its cloud-init sets up no policy routing for it
  ([more](debian.md#debian-12-and-13-compared)).
- **Never launched on an encrypted volume.** That the images work there is proven only by static checks and in QEMU
  ([more](pipeline.md#publish-ci)).
- **Bare metal is tested by hand, not in CI** ([how, and on which types](pipeline.md#bare-metal)). The boot by legacy BIOS, which all x86 bare metal
  uses, is tested in QEMU for every amd64 image, after upgrades too. On EC2 it is not repeated for new images, and there it was never tested
  after an upgrade.
- **Changing an instance from a type with UEFI to one that boots only by BIOS, or back, was not tested on EC2.** In QEMU it works: CI
  boots every upgraded amd64 image by UEFI first and then by BIOS.
- **No CPU microcode in the images.** That matters only on bare metal, and [there it can be installed](#cpu-microcode).
- **No update reaches GRUB for legacy BIOS** on an existing instance ([what that means](#grub-for-legacy-bios)).
- **Xen instance types are not supported**, although EC2 lets you launch the amd64 images on them ([what happens](#xen-instance-types)).
- **arm64 boots in CI are emulated**: GitHub's arm runners have no KVM. The QEMU test also doesn't cover ENA, on either
  architecture. Only the EC2 smoke test covers both, so a pull request from a fork, which gets none, is tested less.
- **Upgrades are tested in QEMU only**, not on EC2 ([limits](upgrade-test.md#limits)).
- **The release notes don't name every fixed CVE**, and of the kernel's only a part
  ([how many](releases.md#where-the-cves-come-from)).
- **A released manifest is not verified**, and so neither are the release notes and the page's list of changes. The image file is the one
  that became the AMI, but its manifest is what the build job's artifact says, and another job of the same run could have
  replaced that ([what is and isn't checked](releases.md#what-is-checked)). A second build on another machine, whose
  manifest must be equal, and an attestation are to close this.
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
  system boots by BIOS. Not tested with these images: that a bare-metal CPU then loads it. Check with `journalctl -k -g microcode`.
- Only the microcode for the CPU of the running instance goes into the initrd (0.2 to 0.3 MB). After a change to another type, run `sudo update-initramfs -u`
  and reboot.
- On Ubuntu the empty package `sal-ami-no-microcode`, which the kernel package needs in its place, can stay. It doesn't get in the way.
- **Debian 12**: installing it has no effect, because its cloud kernel can't load microcode (`CONFIG_MICROCODE` is off).
- **ubuntu-nano and debian-nano** have no initrd to carry it, and a running kernel no longer loads it. Use the standard image on such types.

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
    sudo grub-install --target=i386-pc /dev/nvme0n1

It takes about 6 MiB. It warns that the BIOS boot partition is under 1 MiB; the image fits all the same. Repeat the last line after an update of `grub-pc-bin`.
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
