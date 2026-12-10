# sal-ami

**Thinly sliced Linux images.**

**sal** stands for **S**ize-**A**ware **L**inux. sal-ami builds minimal-size AMIs for popular Linux distros, starting with Ubuntu.

The goal is the smallest image that is still a normal server: a 1 GiB root volume (the EBS minimum) with enough free space left for `apt upgrade` to work on a running instance. Image size is measured, budgeted and enforced in CI, so it cannot creep up unnoticed.

Images are built to a raw disk image with a plain root shell script (no Packer, no AWS credentials, runs locally). They are published to EC2 only after they have booted and passed smoke tests on a real instance.

See [doc/project_principles.md](doc/project_principles.md) for the design rules.


## Build + boot test (local)

Host needs: `debootstrap qemu-system-x86 qemu-utils ovmf gdisk dosfstools e2fsprogs python3` and sudo.

    ./build.sh ubuntu noble amd64        # -> out/ubuntu-noble-amd64/{image.raw,packages.tsv}
    tests/boot.sh ubuntu noble amd64      # boots in QEMU/OVMF, NVMe root disk

`tests/boot.sh` fakes EC2: SMBIOS identifies the VM as Amazon EC2 and `tests/imds.py` serves an
IMDSv2 (token-required) metadata service on 169.254.169.254. It passes only if cloud-init picks the
`aws` datasource, applies hostname/user-data/ssh key, and nothing fails.

Layout: `build.sh` (generic), `distros/<distro>/` (packages, mirrors), `tests/`.
