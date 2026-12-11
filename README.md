# sal-ami

**Thinly sliced Linux images.**

**sal** stands for **S**ize-**A**ware **L**inux. sal-ami builds minimal-size AMIs for popular Linux distros, starting with Ubuntu.

The goal is the smallest image that is still a normal server: a 1 GiB root volume (the EBS minimum) with enough free space left for `apt upgrade` to work on a running instance. Image size is measured, budgeted and enforced in CI, so it cannot creep up unnoticed.

Images are built to a raw disk image with a plain root shell script (no Packer, no AWS credentials, runs locally). They are published to EC2 only after they have booted and passed smoke tests on a real instance.

See [doc/project_principles.md](doc/project_principles.md) for the design rules.


## Build + boot test (local)

Host needs: `debootstrap qemu-system-x86 qemu-utils ovmf gdisk dosfstools e2fsprogs python3 openssh-client` and sudo.
Read/write access to `/dev/kvm` makes the boot test fast; without it QEMU falls back to TCG.

    ./build.sh ubuntu noble amd64              # -> out/ubuntu-noble-amd64/{image.raw,manifest.json,packages.tsv}
    tests/check-image.sh ubuntu noble amd64    # static checks, no boot (uses sudo)
    tests/boot.sh ubuntu noble amd64           # boots in QEMU/OVMF, NVMe root disk
    DISK=virtio tests/boot.sh ubuntu noble amd64

Set `SNAPSHOT=<YYYYMMDDTHHMMSSZ>` (e.g. `SNAPSHOT=20261201T000000Z ./build.sh ubuntu noble amd64`) to build
from Ubuntu's snapshot service (snapshot.ubuntu.com) for reproducible package versions. The image's own
`sources.list` still points at the live mirror, so instances keep getting updates. `manifest.json` records
the snapshot (or `null`) and every installed package version.

`tests/check-image.sh` attaches the image read-only and checks:
- boot config: GPT/ESP, fstab and grub.cfg by UUID, removable EFI loader, `console=ttyS0`;
- build leftovers: no SSH host keys, machine-id, passwords, authorized_keys, logs, apt caches or cloud-init state;
- size budget: root used <= `MAX_USED_MIB` (600) and free >= `MIN_FREE_MIB` (300).

`tests/boot.sh` fakes EC2: SMBIOS identifies the VM as Amazon EC2 and `tests/imds.py` serves an
IMDSv2 (token-required) metadata service on 169.254.169.254. The guest boots from a 4 GiB qcow2 overlay
(the image itself is never modified), so the first boot must grow the root filesystem. Over SSH,
`tests/guest-checks.sh` then checks:
- systemd reports `running` (no failed units);
- `cloud-init status` is done with no errors or warnings;
- the `aws` datasource, instance id, region and hostname from IMDS and user-data;
- `sudo`, locked passwords, key-only sshd, generated host keys and machine-id;
- the root device and filesystem, and that the root fs was grown;
- networking from IMDS metadata, a default route, DNS via systemd-resolved, NTP sync, `apt-get update`.

The guest then reboots, must come back with the same SSH host keys and pass the checks again, and
powers off. Finally the test fails if any IMDS request was made without a token (IMDSv1) or if there
was no kernel output on `ttyS0`.

Layout: `build.sh` (generic entry point), `lib/` (shared build steps), `distros/<distro>/` (packages, mirrors), `tests/`.
