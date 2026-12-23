# sal-ami

**Thinly sliced Linux images.** Ubuntu 24.04, Ubuntu 26.04 and Debian 13 as AMIs that fit a **1 GiB** root volume, the
smallest EBS offers. The official images need 8 GiB. For amd64 and arm64 (Graviton).

They are still servers you know: the distro's own kernel and packages, `apt`, cloud-init, systemd and SSH.

**Fewer packages is the trade-off.** You don't get AppArmor, automatic security updates, `cron`, `logrotate`, an editor,
man pages, snaps and the SSM agent, logind sessions for SSH logins (`libpam-systemd`) or Secure Boot. Most are an
`apt install` away. Full lists: [Ubuntu](doc/size.md#packages-it-doesnt-have), [Debian](doc/debian.md#compared-to-debians-official-ec2-image).
Drivers for hardware EC2 doesn't have are gone too.

Every image has a size budget that CI enforces, and becomes "latest" only after it has booted and passed its tests on a
real EC2 instance. The build is a plain shell script: no Packer, no AWS credentials.
(**sal** stands for **S**ize-**A**ware **L**inux.)

## How they compare

| Image | Minimum volume | Root used | Packages | Launch to SSH, x86_64 | Launch to SSH, arm64 |
|---|---|---|---|---|---|
| **sal-ami Ubuntu 24.04** | **1 GiB** | **335 MiB** | **224** | **14.2 s** | **17.0 s** |
| Canonical minimal 24.04 | 8 GiB | 1372 MiB | 361 | 20.2 s | 18.1 s |
| Canonical server 24.04 | 8 GiB | 2023 MiB | 651 | 21.3 s | 21.8 s |
| **sal-ami Ubuntu 26.04** | **1 GiB** | **369 MiB** | **238** | **13.4 s** | **14.9 s** |
| Canonical minimal 26.04 | 8 GiB | 1305 MiB | 361 | 17.5 s | 16.4 s |
| Canonical server 26.04 | 8 GiB | 2035 MiB | 673 | 20.5 s | 18.6 s |
| **sal-ami Debian 13** | **1 GiB** | **306 MiB** | **218** | **19.6 s** | **19.9 s** |
| Debian official 13 | 8 GiB | 763 MiB | 337 | 23.5 s | 23.6 s |

Size and packages are for x86_64, on t3.micro; arm64 is t4g.micro. Medians of 5 launches (sal-ami Debian: 4 and 3) on
2026-12-23; differences of 1-2 s are noise. The Debian image has since gained `curl`: about 7 MiB and 13 packages.

**Where there is no lead:** on arm64, Canonical minimal is level with sal-ami on time to SSH, and in the first launches of
a new AMI so are several official images ([all results](doc/benchmarks.md)).

## Get an AMI

The AMIs are **not public yet**: these commands work in the AWS account and region that publish them. To have them in
yours, fork this repository and [set up the pipeline](doc/pipeline.md), or build an image locally (below) and register
it with [publish/publish.sh](publish/publish.sh), which needs AWS credentials and `coldsnap` ([how](doc/pipeline.md#publish-ci)).

The newest tested image is in the SSM parameter `/sal-ami/<distro>/<release>/<arch>/latest`, with `ubuntu/noble` (24.04),
`ubuntu/resolute` (26.04) or `debian/trixie` (13), and `amd64` or `arm64`:

    aws ssm get-parameter --name /sal-ami/ubuntu/noble/arm64/latest --query Parameter.Value --output text

Launch it on a 1 GiB volume:

    aws ec2 run-instances --image-id resolve:ssm:/sal-ami/ubuntu/noble/arm64/latest --instance-type t4g.nano \
      --key-name <key pair> --subnet-id <subnet> --security-group-ids <security group> \
      --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=1}'

- Log in as `ubuntu`, or `admin` on Debian.
- The root filesystem grows to the volume on first boot. **Take 2 GiB or more for an Ubuntu instance you will upgrade in
  place**: on 1 GiB, a kernel upgrade can run out of space.
- Security updates are not installed automatically. The images are rebuilt every week.
- UEFI only: Nitro instance types that support UEFI, so not t2 or m4.

## Build and test locally

No AWS account needed. On an amd64 Ubuntu or Debian host, with sudo:

    sudo apt-get install debootstrap ubuntu-keyring debian-archive-keyring distro-info-data gdisk parted dosfstools \
      e2fsprogs uuid-runtime zstd python3 openssh-client kmod initramfs-tools-core qemu-system-x86 qemu-utils ovmf

    ./build.sh ubuntu noble amd64              # -> out/ubuntu-noble-amd64/image.raw
    tests/check-image.sh ubuntu noble amd64    # static checks and size budget
    tests/boot.sh ubuntu noble amd64           # boots it in QEMU as a fake EC2 instance

arm64 hosts, reproducible builds and what is tested: [doc/building.md](doc/building.md).

## Documentation

- [Benchmarks](doc/benchmarks.md): all measurements, the method and its limits
- [Image size](doc/size.md): what the Ubuntu images leave out, what that affects, and how to get it back
- [Debian](doc/debian.md): how the Debian images differ from the Ubuntu ones and from Debian's own
- [Building and testing locally](doc/building.md)
- [Pipeline](doc/pipeline.md): publishing, EC2 smoke test, promotion, retention, and the AWS setup
- [Project principles](doc/project_principles.md): the design rules
