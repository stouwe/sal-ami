# Build and test locally

[images.json](../images.json) lists the images CI builds: one distro, release and arch per entry.

Host needs, as packages on Ubuntu or Debian: `debootstrap ubuntu-keyring debian-archive-keyring distro-info-data
qemu-system-x86 qemu-utils ovmf gdisk parted dosfstools e2fsprogs uuid-runtime zstd python3 openssh-client kmod
initramfs-tools-core`, and sudo. An up-to-date `distro-info-data` tells an older host's debootstrap about new releases
(26.04 on a 24.04 host). With `git`, the manifest records the source commit.
arm64 images are built on an arm64 host, with `qemu-system-arm qemu-efi-aarch64` instead of `qemu-system-x86 ovmf`.
Each keyring is needed only for that distro's images; without it, the build refuses to start.
Read/write access to `/dev/kvm` makes the boot test fast; without it QEMU falls back to TCG.

    ./build.sh ubuntu noble amd64              # -> out/ubuntu-noble-amd64/{image.raw,manifest.json,packages.tsv}
    tests/check-image.sh ubuntu noble amd64    # static checks, no boot (uses sudo)
    tests/boot.sh ubuntu noble amd64           # boots in QEMU/OVMF, NVMe root disk
    DISK=virtio tests/boot.sh ubuntu noble amd64

Set `SNAPSHOT=<YYYYMMDDTHHMMSSZ>` (e.g. `SNAPSHOT=20261201T000000Z ./build.sh ubuntu noble amd64`) to build
from the distro's snapshot service (snapshot.ubuntu.com or snapshot.debian.org) for reproducible package versions. The image's own
`sources.list` still points at the live mirror, so instances keep getting updates. `manifest.json` records
the snapshot (or `null`), every installed package version and the version of the GRUB binary on the ESP.

## Static checks

`tests/check-image.sh` attaches the image read-only and checks:
- boot config: GPT/ESP, fstab and grub.cfg by UUID, removable EFI loader, `console=ttyS0`;
- build leftovers: no SSH host keys, machine-id, passwords, authorized_keys, logs, apt caches or cloud-init state;
- all-zero blocks: that none is in use, so that the upload can leave them out. If it can't prove that, it warns and
  every block is uploaded ([more](pipeline.md#publish-ci));
- size budget: root used <= the image's line in `distros/<distro>/size-budgets` (`MAX_USED_MIB` overrides it);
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
`DISK=virtio`, where the first boot must grow the root filesystem. If `check-image.sh` ran before and
proved that the all-zero blocks are unused, the overlay is on a copy with random data in them. Over SSH,
`tests/guest-checks.sh` then checks:
- systemd reports `running` (no failed units);
- `cloud-init status` is done with no errors or warnings;
- the `aws` datasource, instance id, region and hostname from IMDS and user-data;
- `sudo`, locked passwords, key-only sshd, generated host keys and machine-id;
- the root device and filesystem, and that the root fs fills the volume;
- no filesystem errors after reading every file, and packaged files unchanged;
- networking from IMDS metadata, a default route, DNS via systemd-resolved, NTP sync from the expected server, `apt-get update`.
  The image syncs from Amazon Time Sync (169.254.169.123), which QEMU can't provide, so this test's user-data
  switches the guest to ntp.ubuntu.com; the EC2 smoke test checks the real server.

The guest then reboots, must come back with the same SSH host keys and pass the checks again, and
powers off. Finally the test fails if any IMDS request was made without a token (IMDSv1) or if there
was no kernel output on `ttyS0`.

Exit status 1 means the image failed. 2 means the test could not run: a mirror it needs was unreachable, or the
host's disk is full.

## Upgrade test

`UPGRADE=1 tests/boot.sh` does the same on a 1 GiB disk with 512 MiB of memory, and upgrades all packages between the two
boots, new kernels included. It fails if free space drops below 50 MiB, or if the upgraded system doesn't boot its
newest kernel and pass the checks again. CI's `upgrade-test` job does that for every image, with one built from old
packages (`SNAPSHOT`) and three upgrades in a row. [upgrade-test.md](upgrade-test.md) has the results, the commands to run it
locally, and its limits.

`OUT_DIR=<dir>` makes `build.sh`, `check-image.sh` and `boot.sh` use another directory than
`out/<distro>-<release>-<arch>`.

## Lint

`tests/lint.sh` runs CI's `lint` job: shellcheck on every `*.sh` (settings in `.shellcheckrc`), actionlint on
the workflow (a pinned container image), syntax checks of `publish/iam/*.json` and every `*.py`, the
`images.json` check, whether the benchmark docs match [bench/results](../bench/README.md), and the script tests (size diff, upstream leg, publish retries, smoke-test skip and launch, nano's boot links, metrics). It needs
`jq`, `python3` and `docker` (shellcheck runs from a pinned container image too). The job also runs `tests/sal-init-test.sh`.

## Layout

`build.sh` (generic entry point), `lib/` (shared build steps), `distros/<distro>/` (packages, mirrors, excluded files, size budgets), `publish/` (snapshot, AMI, promotion, retention, IAM policies), `tests/`,
`bench/` (benchmark results and the script that makes the docs from them).
