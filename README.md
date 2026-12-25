# sal-ami

**Thinly sliced Linux images.** Ubuntu 24.04 and 26.04, and Debian 12 and 13, as AMIs that fit a **1 GiB** root volume, the
smallest EBS offers. The official images need 8 GiB. For amd64 and arm64 (Graviton).

They are still servers you know: the distro's own kernel and packages, `apt`, cloud-init, systemd and SSH.
The smaller [ubuntu-nano and debian-nano](doc/nano.md) also leave out cloud-init and Python.

**Fewer packages is the trade-off.** You don't get AppArmor, automatic security updates, `cron`, `logrotate`, an editor,
man pages, snaps and the SSM agent, logind sessions for SSH logins (`libpam-systemd`) or Secure Boot. Most are an
`apt install` away. Full lists: [Ubuntu](doc/size.md#packages-it-doesnt-have), [Debian](doc/debian.md#compared-to-debians-official-ec2-image).
Drivers for hardware EC2 doesn't have are gone too.

Every image has a size budget that CI enforces, and becomes "latest" only after it has booted and passed its tests on a
real EC2 instance. The build is a plain shell script: no Packer, no AWS credentials.
(**sal** stands for **S**ize-**A**ware **L**inux.)

## How they compare

<!-- bench/report.py writes this part -->
| Image | Minimum volume | Disk used | Packages | Launch to SSH, x86_64 | Launch to SSH, arm64 |
| --- | --- | --- | --- | --- | --- |
| **sal-ami Ubuntu 24.04** | **1 GiB** | **327 MiB** | **224** | **14.9 s** | **18.7 s** |
| **sal-ami nano 24.04** | **1 GiB** | **205 MiB** | **143** | **10.6 s** | **13.1 s** |
| Canonical minimal 24.04 | 8 GiB | 1482 MiB | 361 | 21.7 s | 17.2 s |
| Canonical server 24.04 | 8 GiB | 2142 MiB | 651 | 20.4 s | 21.6 s |
| **sal-ami Ubuntu 26.04** | **1 GiB** | **362 MiB** | **238** | **12.8 s** | **14.7 s** |
| **sal-ami nano 26.04** | **1 GiB** | **222 MiB** | **143** | **11.6 s** | **12.1 s** |
| Canonical minimal 26.04 | 8 GiB | 1423 MiB | 361 | 17.6 s | 16.0 s (4 of 5) |
| Canonical server 26.04 | 8 GiB | 2139 MiB | 673 | 20.4 s | 18.5 s |
| **sal-ami Debian 13** | **1 GiB** | **305 MiB** | **231** | **20.5 s** | **22.9 s** |
| Debian official 13 | 8 GiB | 772 MiB | 337 | 24.6 s | 24.3 s |

Medians of 5 launches on 2026-12-23, t3.micro and t4g.micro. Disk used and packages are for x86_64.
[All results, method and limits](doc/benchmarks.md).
Where a number of launches is given, the others got no SSH login.

**Where sal-ami has no clear lead** on time to SSH:
- arm64, sal-ami Ubuntu 24.04: 1.5 s slower than Canonical minimal 24.04, within the noise
- arm64, sal-ami Ubuntu 24.04: 2.9 s faster than Canonical server 24.04, within the noise
- arm64, sal-ami Ubuntu 26.04: 1.3 s faster than Canonical minimal 26.04, within the noise
- arm64, sal-ami Debian 13: 1.4 s faster than Debian official 13, within the noise

So sal-ami is clearly faster in 14 of 18 comparisons with an official image, and in 10 of 18 during the [first launches
of an AMI](doc/benchmarks.md#first-launches-of-an-ami), which are usually slower.
<!-- end of that part -->

## Get an AMI

The AMIs are **not public yet**. To have one in your own AWS account, do one of these:

- **Download an image** from the [weekly releases](https://github.com/stouwe/sal-ami/releases), which also say what changed
  and which CVEs that fixes, and have an [SBOM](doc/releases.md#the-sbom) of each image. Register it as below.
- Build an image locally ([below](#build-and-test-locally)) and register it.
- Fork this repository and [set up the pipeline](doc/pipeline.md#set-it-up-in-your-own-account).

To register a downloaded image, with AWS credentials and [`coldsnap`](doc/pipeline.md#publish-ci), in a checkout of this repository:

    image=ubuntu-noble-arm64
    gh release download --repo stouwe/sal-ami --pattern "sal-ami-$image-*" --pattern SHA256SUMS    # the latest release
    sha256sum --check --ignore-missing SHA256SUMS
    mkdir -p out/$image
    zstd -d sal-ami-$image-*.raw.zst -o out/$image/image.raw
    cp sal-ami-$image-*.manifest.json out/$image/manifest.json
    AWS_REGION=<region> publish/publish.sh ubuntu noble arm64    # prints the AMI id to launch

If that downloads only `SHA256SUMS`, the latest release doesn't have this image, because it failed in that run. Look up the newest one that has it on the
[releases page](https://github.com/stouwe/sal-ami/releases) and use `gh release download <its tag> --clobber` with the same options.

The commands below work in the account and region of the pipeline. It puts the newest tested image in the SSM parameter
`/sal-ami/<distro>/<release>/<arch>/latest`, with
`amd64` or `arm64` as the arch and one of these:

| `<distro>/<release>` | Image | Supported until |
| --- | --- | --- |
| `ubuntu/noble`, `ubuntu-nano/noble` | Ubuntu 24.04 | 2029-05-31 |
| `ubuntu/resolute`, `ubuntu-nano/resolute` | Ubuntu 26.04 | 2031-05-29 |
| `debian/bookworm` | Debian 12 | 2028-06-30 (LTS) |
| `debian/trixie`, `debian-nano/trixie` | Debian 13 | 2030-06-30 (LTS) |

That is the last day upstream publishes free updates for the release (for Debian including LTS). After it there are no new
AMIs, and a maintainer [removes the "latest" parameter](doc/pipeline.md#when-an-image-reaches-its-end-of-life): launches
through `resolve:ssm:` then fail, so move to a newer release before that day.

    aws ssm get-parameter --name /sal-ami/ubuntu/noble/arm64/latest --query Parameter.Value --output text

Launch it on a 1 GiB volume:

    aws ec2 run-instances --image-id resolve:ssm:/sal-ami/ubuntu/noble/arm64/latest --instance-type t4g.nano \
      --key-name <key pair> --subnet-id <subnet> --security-group-ids <security group> \
      --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=1}'

- Log in as `ubuntu`, or `admin` on Debian.
- The root filesystem grows to the volume on first boot.
- Kernel upgrades fit on 1 GiB, one after another: [measured for every image](doc/upgrade-test.md), and repeated in CI, but
  a failure there doesn't stop a release. To make room, `apt-get` removes old kernels by itself. There is no room to count on for your own data: if you store any, take 2 GiB or more.
- Security updates are not installed automatically. The images are rebuilt every week.
- In an IPv6-only subnet, add `--metadata-options "HttpTokens=required,HttpEndpoint=enabled,HttpProtocolIpv6=enabled"`. Without it
  every boot of the images with cloud-init takes 4 minutes longer ([more](doc/ipv6-only.md)).
- They are built to boot on all Nitro instance types, bare metal included. CI tests them on virtualized types with UEFI only. On x86 bare
  metal every amd64 image ran the smoke test once by hand, on one to three types. No virtualized type that boots
  only by BIOS (p4d, trn1, u-*) was tried ([which image on which type](doc/pipeline.md#tested-by-legacy-bios-and-on-bare-metal)).
- Not on Xen types such as t2 and m4: EC2 accepts such a launch
  of the amd64 images, but it is not supported ([what happens](doc/known-gaps.md#xen-instance-types)).

## Build and test locally

No AWS account needed. On an amd64 Ubuntu or Debian host, with sudo:

    sudo apt-get install debootstrap ubuntu-keyring debian-archive-keyring distro-info-data gdisk dosfstools mtools \
      e2fsprogs uuid-runtime zstd python3 jq openssh-client kmod initramfs-tools-core qemu-system-x86 qemu-utils ovmf

    ./build.sh ubuntu noble amd64              # -> out/ubuntu-noble-amd64/image.raw
    tests/check-image.sh ubuntu noble amd64    # static checks and size budget
    tests/boot.sh ubuntu noble amd64           # boots it in QEMU as a fake EC2 instance

arm64 hosts, reproducible builds and what is tested: [doc/building.md](doc/building.md).

## Documentation

- [Benchmarks](doc/benchmarks.md): all measurements, the method and its limits ([raw data](bench/README.md))
- [Boot time](doc/boot-time.md): what the images change to boot faster, and what those settings cost
- [ubuntu-nano and debian-nano](doc/nano.md): how they differ from the standard images
- [Metrics](doc/metrics.md): size, boot time and package changes of every image built from `main`, [charted over time](https://stouwe.github.io/sal-ami/)
- [Release notes and downloads](doc/releases.md): what changed in each build, where the CVEs come from, and what is in a release, SBOMs included
- [Image size](doc/size.md): what the Ubuntu images leave out, what that affects, and how to get it back
- [Debian](doc/debian.md): how the Debian images differ from the Ubuntu ones and from Debian's own
- [Amazon Linux 2023](doc/amazon-linux.md): can be built locally for amd64. CI doesn't build or publish it yet
- [Upgrade test](doc/upgrade-test.md): kernel upgrades on 1 GiB, the settings that make them fit, and what those cost
- [IPv6-only subnets](doc/ipv6-only.md): how to launch there, and what doesn't work
- [Building and testing locally](doc/building.md), and adding a release or distro
- [Pipeline](doc/pipeline.md): publishing, EC2 smoke test, promotion, retention, and the AWS setup
- [Project principles](doc/project_principles.md): the design rules, and what is where in the repository
- [Known gaps](doc/known-gaps.md): what is not tested or not supported

## License

[MIT, with a note on AI-assisted work](LICENSE.md). The license covers this repository: the build, publish and test scripts. It does not cover the software inside the images, which stays under the licenses of its Ubuntu and Debian packages.
