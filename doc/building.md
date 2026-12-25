# Build and test locally

[images.json](../images.json) lists the images CI builds: one distro, release and arch per entry, and the last
day upstream supports the release (`eol`).

Host needs, as packages on Ubuntu or Debian: `debootstrap ubuntu-keyring debian-archive-keyring distro-info-data
qemu-system-x86 qemu-utils ovmf gdisk dosfstools mtools e2fsprogs uuid-runtime zstd python3 jq openssh-client kmod
initramfs-tools-core`, and sudo. An up-to-date `distro-info-data` tells an older host's debootstrap about new releases
(26.04 on a 24.04 host). A [reproducible image](#repeat-a-build) needs e2fsprogs 1.47.1 or later, and the same
image as another build needs its version: 1.47.2 for CI's. CI builds on Ubuntu 26.04 ([versions](pipeline.md#runners)). With `git`, the manifest records
the source commit.
arm64 images are built on an arm64 host, with `qemu-system-arm qemu-efi-aarch64` instead of `qemu-system-x86 ovmf`.
Each keyring is needed only for that distro's images; without it, the build refuses to start.
[Amazon Linux 2023](amazon-linux.md), which CI doesn't build yet, needs no debootstrap or keyring, but `curl xz-utils`.
Read/write access to `/dev/kvm` makes the boot test fast; without it QEMU falls back to TCG.

    ./build.sh ubuntu noble amd64              # -> out/ubuntu-noble-amd64/{image.raw,manifest.json,packages.tsv,sbom.spdx.json}
    tests/check-image.sh ubuntu noble amd64    # static checks, no boot (uses sudo)
    tests/boot.sh ubuntu noble amd64           # boots in QEMU/OVMF, NVMe root disk
    DISK=grow tests/boot.sh ubuntu noble amd64 # the same on a 4 GiB disk (virtio, if the image boots from that)
    FIRMWARE=bios DISK_SIZE=4G tests/boot.sh ubuntu noble amd64   # by legacy BIOS, as x86 bare metal does (amd64 only)

Set `SNAPSHOT=<YYYYMMDDTHHMMSSZ>` (e.g. `SNAPSHOT=20261201T000000Z ./build.sh ubuntu noble amd64`) to build
from the distro's snapshot service (snapshot.ubuntu.com or snapshot.debian.org) for a [reproducible image](#repeat-a-build). The image's own
`sources.list` still points at the live mirror, so instances keep getting updates. Without `SNAPSHOT` the packages come from the live mirror
and the ids on the disk are random. A `MIRROR` of your own must have `InRelease` files.
Amazon Linux has no snapshots. Its input is a [release version](amazon-linux.md#build-it) (`RELEASEVER`), and every image is reproducible.

`manifest.json` records every installed package version, the version of the GRUB binary on the ESP (`esp_grub_version`), on amd64 that of GRUB for
legacy BIOS (`bios_grub_version`; `null` on arm64), and what it takes to build the image again:

| Field | What |
|---|---|
| `reproducible` | `true` if the packages came from a snapshot and the ids from the inputs, `false` if built from the live mirror or with an e2fsprogs before 1.47.1 |
| `snapshot`, `mirror`, `image_size`, `esp_size` | the inputs next to distro, release and arch; `snapshot` is `null` without one |
| `releasever` | Amazon Linux only: the release version. `snapshot` is then the time its repository was made |
| `build_id` | a hash of all inputs, and of the content of `build.sh`, `lib/` and `distros/`. All ids on the disk are derived from it. Random if the image isn't reproducible |
| `indexes` | the sha256 of each `InRelease` file that apt used, or of the `repomd.xml` that dnf used |
| `tools` | the versions of e2fsprogs, dosfstools, mtools, gdisk and debootstrap on the build host. Amazon Linux has, instead of debootstrap, `builder`, the version of the container whose dnf installed the packages |
| `sbom_sha256` | the sha256 of the image's [SBOM](#sbom) |

## SBOM

`sbom.spdx.json` lists what is in the image, for tools that read SBOMs (software bills of materials): [SPDX 2.3](https://spdx.github.io/spdx-spec/v2.3/)
as JSON. [lib/sbom.py](../lib/sbom.py) writes it at the end of the build, from the image's dpkg or rpm database and the manifest. Nothing of it is in the image.
The entries, which SPDX calls packages:

| SPDX id | What |
|---|---|
| `SPDXRef-Image` | the image itself, which the document describes: the sha256 of `image.raw`, and in `sourceInfo` the inputs of the build: snapshot, mirror, sizes and build id, and the release version if there is one |
| `SPDXRef-Package-<name>-<arch>` | each installed package: name, version, source package with its version (`sourceInfo`), and a [package URL](https://github.com/package-url/purl-spec) such as `pkg:deb/debian/login@1:4.16.0-2%2Breally2.41.5-0%2Bdeb13u1?arch=amd64&distro=debian-13&upstream=util-linux%402.41.5-0%2Bdeb13u1`. `upstream` is the source package if it has another name. The specification doesn't have it, but Syft and Grype read it. A `+` in the name is `PLUS` in the id. [Amazon Linux's](amazon-linux.md#sbom) are a bit different |
| `SPDXRef-Build-grub-bios` | amd64: GRUB for legacy BIOS, by the package it is made from, `grub-pc-bin` (Amazon Linux: `grub2-pc-modules`). It is in the boot sectors, and in no installed package |
| `SPDXRef-Build-grub-efi` | nano: the same for the GRUB binary on the ESP. On the other images the installed GRUB package makes that one |
| `SPDXRef-Build-sal-ami` | the files that the build adds from this repository: configuration, hooks for kernel packages, and on nano `sal-init`. Its version is the build id |

The empty stand-in packages of the build, such as `sal-ami-no-microcode`, have `sal-ami` as the vendor in their URL: neither Ubuntu nor Debian has them.

What it doesn't say:
- **Licenses**: they are all `NOASSERTION`. The packages' own copyright files are in the image, in `/usr/share/doc`.
- **Suppliers**: `NOASSERTION` too. dpkg knows a package's maintainer, but not whether that is a person or an organization, which SPDX wants to know.
- **Files**: it has no list of them. Those that packages' install scripts generate, such as the initrd, Python's bytecode and the bundle of CA certificates,
  come from the packages listed, and are not named.
- **What is left out of a package**: the images don't have all files of the packages they list. Man pages, translations, documentation and on Ubuntu many
  kernel modules [are not installed](size.md). So a listed package can have a vulnerability in a file that isn't there.
- **The source of a signed kernel**: Debian's and Ubuntu's kernel images are built from a source package that only signs them, such as `linux-signed-amd64`. That is the one listed,
  not the kernel's own source, which dpkg has in another field (`Built-Using`).
- **Vulnerabilities**: it has none. A scanner can look them up, see below.
- **What an instance has later**: it is of the image as built, not after an upgrade.

The same inputs give the same SBOM, byte for byte, like the image. Its time is the snapshot's, and it leaves out the time of the build and the versions of the
host's tools. It doesn't have the source commit either: another commit with the same build files gives the same image, and so the same SBOM. The commit is in
the manifest.

### With a scanner

    grype sbom:out/ubuntu-noble-amd64/sbom.spdx.json

Tried by hand on 2026-12-25 with Grype 0.124.0, on the SBOMs of Ubuntu 24.04, Debian 13 and `debian-nano`; nothing in CI does it. It needs no flags:
- It recognises the distribution and its version from the package URLs, and looks packages up by their source package.
- For `debian-nano` it found the same as when it read the dpkg database of the image itself, plus what concerns the two GRUBs that aren't installed packages.
- **It finds nothing for Debian's kernel**, from the SBOM or from the image: it looks for `linux-signed-amd64`, and Debian's data is about `linux`. For Ubuntu's kernel it does,
  by `linux-modules-*`, which comes from the kernel's own source.
- Its list says which packages have a known vulnerability, not whether it matters here: of Ubuntu 24.04's 3003 findings, 2724 are of the kernel. It compares versions only, so it also names those in drivers that the image leaves out.

## Repeat a build

    tests/reproduce.sh --container out/ubuntu-noble-amd64/manifest.json    # or a manifest.json from a release

builds the image again from the inputs in its manifest, and compares the sha256 of the image and of its [SBOM](#sbom). It needs a host of the image's architecture, the commit in
the manifest's `source_commit` checked out, `docker`, `jq`, `curl`, `uuid-runtime`, and 2 GB of disk. `--container` builds in Debian 13, pinned by digest,
with the right e2fsprogs. That and the other tools are not in the container's image: they are installed from snapshot.debian.org, always from the same
day (`REFERENCE_PACKAGES` in the script). The container is privileged: the build needs loop devices and mounts. Without `--container` it
builds on the host itself, with the packages listed above.

- **The same sha256** says that these inputs give this image. It says nothing about whether the packages are good
  ([what a second build proves](releases.md#what-a-second-build-proves)).
- **The same image, another SBOM**: also a defect, but of the list only. If each `sbom.spdx.json` is next to its manifest, the script says which fields differ.
- **Another sha256**: the script says which tools and packages differ. If each `image.raw` is next to its manifest, it also says which
  areas of the disk and which files differ.
- **"Could not be repeated"** says nothing about the image: it was built from the live mirror or with an old e2fsprogs, the checkout has other build files, or the
  snapshot service didn't have the packages or gave other indexes.

What it depends on:
- **e2fsprogs 1.47.2** (Debian 13, Ubuntu 26.04), and 1.47.1 at least. 1.47.0 (Ubuntu 24.04, Debian 12) doesn't lower the times of files to the
  snapshot's: with that the image gets random ids and `"reproducible": false`. 1.47.4 places directory entries differently. The build warns about
  another version than 1.47.2, and goes on. The result below is of `1.47.2-3ubuntu4` on the host and `1.47.2-3+b12` in the container.
- **The build files.** All files in `lib/` and `distros/`, except Python's bytecode, count in the build id, also ones that git doesn't track: a stray editor backup there gives
  other ids, and so another image.
- **mtools' settings.** The build ignores those of the user, but mtools always reads `/etc/mtools.conf`. The tested builds had the one of the distro's package.
- **The snapshot services keeping the packages.** Neither is ours.
- **The other tools** made no difference between Ubuntu 26.04 and Debian 13: debootstrap 1.0.142 and 1.0.141, mtools 4.0.49 and
  4.0.48, and in both dosfstools 4.2 and gdisk 1.0.10. Other versions were not tried.

Tested on 2026-12-25 with the packages of 2026-12-23: each of the seven amd64 images was the same from an Ubuntu 26.04 host and from the
container, with another checkout path, umask, locale, time zone and `PATH`. Both ran on one machine, so with one kernel. The same day, with the SBOMs added: the seven images
and their SBOMs were the same from that host and from the container. arm64 was not tested;
CI's [second build](pipeline.md#second-build) builds it twice.

How it works: the kernel never writes a filesystem the same way twice, so the build runs on a scratch disk, and [lib/disk.sh](../lib/disk.sh) then
writes the files to `image.raw` with `mke2fs -d`, mtools and `sgdisk`. No time in the image is later than the snapshot's.
It doesn't matter whether the filesystem of `OUT_DIR` can punch holes: a build in which `mke2fs` had to write all zeros itself gave the same image
(tested with its `UNIX_IO_NOZEROOUT=1`, not on such a filesystem).

What that changes in the image, compared with one that the kernel wrote:
- `/dev` is empty: 14 static device nodes of debootstrap are gone. The kernel mounts its own `/dev` over it.
- Files with whole blocks of zeros in them are stored with holes: 8 (`debian-nano`) to 101 (Debian 12) files, mostly programs and libraries, together
  0.4 to 3.3 MiB. They read the same.

The bytecode of Python packages (`.pyc`) is what a normal install makes: it has the time and size of its source file in it. The packages compile
it during the build, and with `SOURCE_DATE_EPOCH` set Python writes a hash of the source in it instead. To compare that, each start of a program reads
the source of every module it imports, and on a new EBS volume every block that is read first comes from the snapshot. So the build replaces the hash by
the time and size, after it has checked that the bytecode is of that source ([lib/bytecode.py](../lib/bytecode.py)). On 24.04, importing cloud-init
then reads 22 MiB from the disk instead of 30 (measured on 2026-12-25 with an empty cache). The code in the files is what the packages' own install
steps wrote: made again by those, without `SOURCE_DATE_EPOCH`, all 1,317 files of that image were the same.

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

**Images built before the [reproducible](#repeat-a-build) ones have the same partitions, but other contents of the disk**: the files were at other
places, the ids were random, and unused space still had parts of files that the build deleted, such as package manager logs. An existing instance
doesn't change, and an upgrade doesn't bring it to the new layout. In the new images directories have no hash index
([what that costs](size.md#directories-without-an-index)), and all access and change times are the snapshot's.

## Static checks

`tests/check-image.sh` attaches the image read-only and checks:
- boot config: GPT/ESP, fstab and grub.cfg by UUID, removable EFI loader, `console=ttyS0`; on amd64 GRUB for legacy BIOS (partition 3, the boot
  code in the MBR, and that each part points at the next), on arm64 that there are only two partitions;
- kernel modules: what servers use is there, no module needs one that is missing (except those listed in
  [kernel-modules-dangling](../distros/ubuntu/kernel-modules-dangling)), and on Ubuntu a sample of the
  [excluded ones](size.md#kernel-modules) is not there;
- build leftovers: no SSH host keys, machine-id, passwords, authorized_keys, logs, apt caches or cloud-init state;
- Python bytecode: that every `.pyc` file has the time and size of its source ([why](#repeat-a-build));
- all-zero blocks: that none is in use, so that the upload can leave them out. If it can't prove that, it warns and
  every block is uploaded ([more](pipeline.md#publish-ci));
- unused space: that it is all zeros, so no part of a deleted build file is in the image;
- if the image is [reproducible](#repeat-a-build): that the ids on the disk are those of its build id, and that no time in it is later than the snapshot;
- on Debian, that the initrd [waits for udev](debian.md#the-handover-from-the-initrd), after telling it to stop;
- the [SBOM](#sbom): that it is valid SPDX as far as [tests/check-sbom.py](../tests/check-sbom.py) can see, that its packages are exactly those of the
  image's dpkg or rpm database, and that its sha256 of the image is the manifest's;
- size budget: root used <= the image's line in `distros/<distro>/size-budgets` (`MAX_USED_MIB` overrides it);
- the apt or dnf, journal and kernel hook settings that keep upgrades within 1 GiB, as apt, dnf and systemd read them;
- free space for repeated kernel upgrades: what they took at their peak when measured, from the same line, plus 50 MiB
  (`MIN_FREE_MIB` overrides the sum; [why](upgrade-test.md#the-static-check));
- on Amazon Linux also the boot entries, the SELinux labels, and that dnf and rpm left nothing behind ([more](amazon-linux.md#what-is-tested)).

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

## Handover test

    tests/udev-handover.sh debian bookworm amd64    # about 10 s with KVM

boots the image's kernel and initrd five times while udev is made busy, and checks that no udev process is left when the initrd starts the
system ([why](debian.md#the-handover-from-the-initrd)). It stops there: the system itself doesn't start. amd64 only. It skips images that don't
need it: Ubuntu's, and nano's, which have no initrd.

Exit status 1 means that a udev process was left, or that the kernel panicked. 2 means the test could not run, for example because udev had nothing
to do in three tries: CI then shows a warning, and the image can still be published.

## Upgrade test

`UPGRADE=1 tests/boot.sh` does the same on a 1 GiB disk with 512 MiB of memory, and upgrades all packages between the two
boots, new kernels included. It fails if free space drops below 50 MiB, or if the upgraded system doesn't boot its
newest kernel and pass the checks again. There is none for Amazon Linux yet. On amd64 it then also has to boot by legacy BIOS. CI's `upgrade-test` job does that for every image, with one built from old
packages (`SNAPSHOT`) and three upgrades in a row; publishing doesn't wait for it. [upgrade-test.md](upgrade-test.md) has the results, the commands to run it
locally, and its limits.

`OUT_DIR=<dir>` makes `build.sh`, `check-image.sh` and `boot.sh` use another directory than
`out/<distro>-<release>-<arch>`.

## Lint

`tests/lint.sh` runs CI's `lint` job: shellcheck on every `*.sh` (settings in `.shellcheckrc`), actionlint on
the workflow (a pinned container image), syntax checks of `publish/iam/*.json` and every `*.py`, the
`images.json` check, whether the benchmark docs match [bench/results](../bench/README.md), and the script tests (`images.json` and end-of-life dates, repeating a build, SBOM, size diff, upstream leg, publish retries, smoke-test skip and launch, nano's boot links, Amazon Linux's kernel hooks, dnf plugin and scan for failed package scripts, metrics). It needs
`jq`, `python3`, `uuidgen` and `docker` (shellcheck runs from a pinned container image too). The job also runs `tests/sal-init-test.sh`.
It fails too if a test changed `build.sh`, `lib/` or `distros/`: every file there counts in the build id.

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

A distro with dnf sets `PACKAGE_FAMILY=dnf`: [lib/dnf.sh](../lib/dnf.sh) then takes the place of debootstrap and apt. It was written for Amazon Linux only, whose
[config.sh](../distros/amazonlinux/config.sh) is the example.

The other shared steps expect systemd and GRUB, and the tests know two first-boot systems: cloud-init and
nano's `sal-init`. The distro's archive keyring must be on the build host: add its package to the list at the top of this
page, to the README's and to [build.yml](../.github/workflows/build.yml).
