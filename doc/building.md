# Build and test locally

[images.json](../images.json) lists the images CI builds: one distro, release and arch per entry, and the last
day upstream supports the release (`eol`).

Host needs, as packages on Ubuntu or Debian: `debootstrap ubuntu-keyring debian-archive-keyring distro-info-data
qemu-system-x86 qemu-utils ovmf gdisk parted dosfstools e2fsprogs uuid-runtime zstd python3 jq openssh-client kmod
initramfs-tools-core`, and sudo. An up-to-date `distro-info-data` tells an older host's debootstrap about new releases
(26.04 on a 24.04 host). e2fsprogs must be 1.47.0 or newer (Ubuntu 24.04, Debian 12): older ones don't know a feature
the build turns off. CI builds on Ubuntu 26.04 ([versions](pipeline.md#runners)). With `git`, the manifest records
the source commit.
arm64 images are built on an arm64 host, with `qemu-system-arm qemu-efi-aarch64` instead of `qemu-system-x86 ovmf`.
Each keyring is needed only for that distro's images; without it, the build refuses to start.
Read/write access to `/dev/kvm` makes the boot test fast; without it QEMU falls back to TCG.

    ./build.sh ubuntu noble amd64              # -> out/ubuntu-noble-amd64/{image.raw,manifest.json,packages.tsv}
    tests/check-image.sh ubuntu noble amd64    # static checks, no boot (uses sudo)
    tests/boot.sh ubuntu noble amd64           # boots in QEMU/OVMF, NVMe root disk
    DISK=grow tests/boot.sh ubuntu noble amd64 # the same on a 4 GiB disk (virtio, if the image boots from that)
    FIRMWARE=bios DISK_SIZE=4G tests/boot.sh ubuntu noble amd64   # by legacy BIOS, as x86 bare metal does (amd64 only)

Set `SNAPSHOT=<YYYYMMDDTHHMMSSZ>` (e.g. `SNAPSHOT=20261201T000000Z ./build.sh ubuntu noble amd64`) to build
from the distro's snapshot service (snapshot.ubuntu.com or snapshot.debian.org) for reproducible package versions. The image's own
`sources.list` still points at the live mirror, so instances keep getting updates. `manifest.json` records
the snapshot (or `null`), every installed package version, the version of the GRUB binary on the ESP (`esp_grub_version`), and on amd64 that of GRUB for
legacy BIOS (`bios_grub_version`; `null` on arm64).

## Disk layout

A GPT disk of 1 GiB:

| Partition | Sectors | What |
|---|---|---|
| (MBR) | 0 | amd64: GRUB's boot code for legacy BIOS, in the first 440 bytes |
| 3, BIOS boot (`EF02`), amd64 only | 34-1023 | GRUB's core image for legacy BIOS |
| 1, ESP | from 2048 | `EFI/BOOT/BOOT*.EFI` |
| 2, root | the rest | ext4; grows to the volume on the first boot |

A BIOS starts the boot code, that loads the core image, and that reads `grub.cfg`: the same file as under UEFI, `/boot/grub/grub.cfg` on the
root filesystem, or on the ESP on nano. [lib/bootloader.sh](../lib/bootloader.sh) makes the core image from the
release's `grub-pc-bin`, which it doesn't install, with every module it needs built in: 171 to 182 kB, 335 to 357 of the 990 sectors.
So BIOS boot adds nothing to the root filesystem or the ESP, and [no update on an instance reaches it](known-gaps.md#grub-for-legacy-bios).
Partition 3 lies in the gap before the ESP that would be empty otherwise. It is numbered last so that the other two have the same number on both
architectures. It ends at 1023 because the first 512 KiB of a disk are always uploaded ([why that matters](pipeline.md#publish-ci)).

## Static checks

`tests/check-image.sh` attaches the image read-only and checks:
- boot config: GPT/ESP, fstab and grub.cfg by UUID, removable EFI loader, `console=ttyS0`; on amd64 GRUB for legacy BIOS (partition 3, the boot
  code in the MBR, and that each part points at the next), on arm64 that there are only two partitions;
- kernel modules: what servers use is there, no module needs one that is missing (except those listed in
  [kernel-modules-dangling](../distros/ubuntu/kernel-modules-dangling)), and on Ubuntu a sample of the
  [excluded ones](size.md#kernel-modules) is not there;
- build leftovers: no SSH host keys, machine-id, passwords, authorized_keys, logs, apt caches or cloud-init state;
- all-zero blocks: that none is in use, so that the upload can leave them out. If it can't prove that, it warns and
  every block is uploaded ([more](pipeline.md#publish-ci));
- size budget: root used <= the image's line in `distros/<distro>/size-budgets` (`MAX_USED_MIB` overrides it);
- the apt, journal and kernel hook settings that keep upgrades within 1 GiB, as apt and systemd read them;
- free space for repeated kernel upgrades: what they took at their peak when measured, from the same line, plus 50 MiB
  (`MIN_FREE_MIB` overrides the sum; [why](upgrade-test.md#the-static-check)).

In CI the job summary also shows what changed in size since the last `main` build of the same image: root MiB,
package count and the packages added, removed or resized ([tests/size-diff-main.sh](../tests/size-diff-main.sh)).
It is informational and never fails the build. To compare two build directories locally:
`tests/size-diff.py <baseline-dir> <new-dir>`.

## Boot test

`tests/boot.sh` fakes EC2: SMBIOS identifies the VM as Amazon EC2 and `tests/imds.py` serves an
IMDSv2 (token-required) metadata service on 169.254.169.254. The guest boots from a qcow2 overlay
(the image itself is never modified): 1 GiB on NVMe (the default), as large as the image, or 4 GiB with
`DISK=grow`, where the first boot must grow the root filesystem. That disk is virtio-blk, which `DISK=virtio` also gives,
or NVMe for an image that boots only from that (`debian-nano`). If `check-image.sh` ran before and
proved that the all-zero blocks are unused, the overlay is on a copy with random data in them. The firmware is UEFI, or with `FIRMWARE=bios`
QEMU's SeaBIOS; CI does both for every amd64 image. Over SSH,
`tests/guest-checks.sh` then checks:
- systemd reports `running` (no failed units), and the firmware that booted it is the one asked for;
- the first-boot system finished without errors: `cloud-init status`, or `sal-init.service` on nano;
- it got the instance id, region and hostname from IMDS and user-data;
- `sudo`, locked passwords, key-only sshd, generated host keys and machine-id;
- the root device and filesystem, and that the root fs fills the volume;
- no filesystem errors after reading every file, and packaged files unchanged;
- the settings that keep the boot short, and, for information, where its time went ([boot-time.md](boot-time.md));
- networking from IMDS metadata, a default route, DNS via systemd-resolved, NTP sync from the expected server, `apt-get update`.
  The image syncs from Amazon Time Sync (169.254.169.123), which QEMU can't provide, so this test's user-data
  switches the guest to ntp.ubuntu.com; the EC2 smoke test checks the real server.

The guest then reboots, must come back with the same SSH host keys and pass the checks again, and
powers off. Finally the test fails if any IMDS request was made without a token (IMDSv1), if there
was no kernel output on `ttyS0`, or if GRUB printed an error there (amd64: after an error GRUB may go on by itself, 10 s later).

Exit status 1 means the image failed. 2 means the test could not run: the host's disk is full, or, with `UPGRADE=1`, a mirror the upgrade needs was
unreachable. (In the normal boot test an unreachable mirror fails the `apt-get update` check, after three tries.)

## Upgrade test

`UPGRADE=1 tests/boot.sh` does the same on a 1 GiB disk with 512 MiB of memory, and upgrades all packages between the two
boots, new kernels included. It fails if free space drops below 50 MiB, or if the upgraded system doesn't boot its
newest kernel and pass the checks again. On amd64 it then also has to boot by legacy BIOS. CI's `upgrade-test` job does that for every image, with one built from old
packages (`SNAPSHOT`) and three upgrades in a row; publishing doesn't wait for it. [upgrade-test.md](upgrade-test.md) has the results, the commands to run it
locally, and its limits.

`OUT_DIR=<dir>` makes `build.sh`, `check-image.sh` and `boot.sh` use another directory than
`out/<distro>-<release>-<arch>`.

## Lint

`tests/lint.sh` runs CI's `lint` job: shellcheck on every `*.sh` (settings in `.shellcheckrc`), actionlint on
the workflow (a pinned container image), syntax checks of `publish/iam/*.json` and every `*.py`, the
`images.json` check, whether the benchmark docs match [bench/results](../bench/README.md), and the script tests (`images.json` and end-of-life dates, size diff, upstream leg, publish retries, smoke-test skip and launch, nano's boot links, metrics). It needs
`jq`, `python3` and `docker` (shellcheck runs from a pinned container image too). The job also runs `tests/sal-init-test.sh`.

## Add a release or distro

A release of a distro that is already here:

1. Add it to [images.json](../images.json), one entry per arch. All CI jobs and the metrics take their images from there.
   `eol` is the last day upstream supports it for free ([sources](pipeline.md#when-an-image-reaches-its-end-of-life)); after it, CI
   stops building the image.
2. Add a line per arch to `distros/<distro>/size-budgets`; the comments in Ubuntu's file explain the numbers. Start with an
   estimate (`~`) for the upgrade column, and replace it with what the upgrade test reports. `ubuntu-nano` and `debian-nano` have their own
   entries and budgets.
3. Build and test it as above. The host's debootstrap must know the release. If a package differs per release, use
   `$RELEASE` in `config.sh`, as [ubuntu-nano's](../distros/ubuntu-nano/config.sh) does. If a new Ubuntu kernel fails the
   `module-deps` check, its message says which of the two module lists to change.

The AMI names, the SSM parameter and the IAM policies need no change. Add the new name to the README. To benchmark it,
add its official counterpart to `OFFICIAL` in [bench/report.py](../bench/report.py), and both images to the list in
[bench/README.md](../bench/README.md).

`main`'s ruleset requires `lint` and the build job of every image (`<distro> <release> <arch>`). Add a new image's job to
it once the image is on `main`. Take an image's job out before a pull request removes the image: that pull request
would wait for a check that never runs. The same happens to every pull request
[after an image's end of life](pipeline.md#when-an-image-reaches-its-end-of-life).

For a new distro, also write `distros/<distro>/config.sh`. [Debian's](../distros/debian/config.sh) is the example. It gets
`RELEASE`, `ARCH` and `SNAPSHOT`, and sets:

| Name | What |
|---|---|
| `MIRROR`, `BUILD_MIRROR` | the mirror the image uses, and the one the build reads (differs with `SNAPSHOT`) |
| `BOOTSTRAP_VARIANT`, `BOOTSTRAP_EXTRA` | debootstrap's variant, and an array of extra options |
| `PACKAGES`, `SERVICES` | what to install and enable; every package needs a reason (principle 11) |
| `GRUB_PKG`, `GRUB_TARGET` | per arch |
| `TEST_*` | what the tests expect: login user, kernel name, first-boot system, ... |
| `distro_sources_list` | function that prints `sources.list` |
| `distro_pre_install` | optional function that runs before the packages are installed. `install_stand_in` ([lib/bootstrap.sh](../lib/bootstrap.sh)) makes an empty package for a dependency the image leaves out |

Next to it: `dpkg-nodoc.conf`, `dpkg-unused-data.conf` and `dpkg-kernel-modules.conf`, the files dpkg leaves out. The
build works without them, but `tests/check-image.sh` fails an image that has man pages, locales or package changelogs,
so copy `dpkg-nodoc.conf` from an existing distro.

A nano flavour is its own distro too, whose `config.sh` sources the standard one's, as [debian-nano's](../distros/debian-nano/config.sh) does. It also sets:

| Name | What |
|---|---|
| `NANO_DIR` | its own directory, with `dpkg-nano.conf`. `DISTRO_DIR` points at the standard distro's |
| `STATIC_BOOT=1` | no GRUB packages and no initramfs ([lib/bootloader.sh](../lib/bootloader.sh)) |
| `STATIC_BOOT_CONF` | optional: which of the built-in drivers in [lib/static-boot-links.sh](../lib/static-boot-links.sh) its kernel does without |
| `STATIC_BOOT_ARGS` | optional: more kernel arguments |
| `TEST_NVME_ONLY=1` | if it can't boot from virtio-blk |

and its `distro_pre_install` calls `nano_setup` ([lib/nano.sh](../lib/nano.sh)), which adds sal-init and the login user.

The shared steps expect debootstrap, apt, systemd and GRUB, and the tests know two first-boot systems: cloud-init and
nano's `sal-init`. The distro's archive keyring must be on the build host: add its package to the list at the top of this
page, to the README's and to [build.yml](../.github/workflows/build.yml).
