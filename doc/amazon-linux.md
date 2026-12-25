# Amazon Linux 2023

**What exists now**: `./build.sh amazonlinux 2023 amd64` makes an image, and the tests on this page pass locally. **CI doesn't build, test or publish it yet**:
it isn't in [images.json](../images.json). So there is no AMI, no download, and no weekly rebuild. It never ran on EC2. arm64 doesn't exist yet.

It is Amazon Linux with Amazon's own packages, dnf, cloud-init, systemd and SSH, on a 1 GiB disk:

| | |
|---|---|
| Release version | 2023.12.20261219 |
| Root used | 362 MiB, 586 free |
| Packages | 248 |
| Kernel | `kernel6.18`, as in Amazon's current minimal image |
| Login user | `ec2-user` |
| SELinux | permissive, as in Amazon's image; all files are labelled |
| Boot | UEFI, and legacy BIOS |
| Amazon supports it until | 2029-06-30 |

`awscli-2` and the SSM agent are not in it. The reasons per package are comments in [config.sh](../distros/amazonlinux/config.sh).

## Build it

On an amd64 host with the [packages for the other images](building.md) (debootstrap and the keyrings are not needed for this one) and `curl xz-utils`:

    ./build.sh amazonlinux 2023 amd64                                  # the newest release version
    RELEASEVER=2023.12.20261219 ./build.sh amazonlinux 2023 amd64      # this one
    tests/check-image.sh amazonlinux 2023 amd64
    tests/boot.sh amazonlinux 2023 amd64

- **A release version is what a snapshot is for the other images.** Amazon doesn't change the packages of one after it is out, so the same version gives the
  same `image.raw` and SBOM. The manifest has it as `releasever`, and [tests/reproduce.sh](building.md#repeat-a-build) repeats the build from that.
  `SNAPSHOT` can't be set: the manifest's `snapshot` is the time the version's repository was made.
- **The host needs no dnf or rpm.** The build downloads Amazon's container (about the root filesystem only, no docker) and installs the packages with the dnf in that. The container's version and
  sha256 are in [config.sh](../distros/amazonlinux/config.sh), and are changed by hand. The packages are never the container's: they come from the release version.
- The packages' signatures are checked with the key in that container.
- dnf ends without an error when a package's install script fails. So the build reads its output, and stops at every message that looks like a failure and is not in
  [dnf-log-allowed](../distros/amazonlinux/dnf-log-allowed).

The steps are in [lib/dnf.sh](../lib/dnf.sh).

## What the image leaves out

rpm leaves these out on an instance too, also of packages you install later ([netsharedpath](../distros/amazonlinux/netsharedpath) has the list with the reasons):
man and info pages, translations, other documentation, console fonts and keyboard layouts, the locale data of `python3-babel`, vendor and model names of devices, CPU microcode, and GRUB's fonts.
Licence files stay. dnf doesn't install packages that others only recommend.

To get files back, for example `less`'s man page, and those of everything installed after it:

    sudo rm /etc/rpm/macros.sal-ami
    sudo sed -i '/^tsflags=nodocs$/d' /etc/dnf/dnf.conf
    sudo dnf reinstall less

Tried with `less` and `python3-babel`. To read man pages, also install `man-db`. A 1 GiB volume has no room for the files of all packages and an upgrade after it.

### Drivers

Amazon splits the kernel in packages, and the image has only the main one. **The drivers in `kernel6.18-modules-extra` are missing**, among them `virtio_scsi`, `virtio_console`,
`virtio_gpu`, `ib_iser`, `ipmi_si`, and everything for USB: `usbcore` is in the main package, but can't load without `usb-common`, which isn't. As far as we know no virtualized instance type needs any of
them. That was not checked on EC2. Bare metal has a USB keyboard and IPMI. To install the package that belongs to the running kernel:

    v=$(uname -r)
    sudo dnf install "kernel6.18-modules-extra-${v%.*}"

Tried in QEMU: `usbhid` and `virtio_console` then load.

## dnf on 1 GiB and 512 MiB

Four things make upgrades fit:

- **A dnf plugin of ours**, [dnf-plugin.py](../distros/amazonlinux/dnf-plugin.py). It keeps dnf from loading the list of all files in the repository, and empties dnf's cache after each transaction. Without it an
  upgrade takes 550 MiB of memory, with it about 210.
- **Two kernels at most** (`installonly_limit=2`), so dnf removes the oldest one by itself.
- **A [hook for new kernels](../distros/amazonlinux/30-sal-ami.install)** that stores the kernel in `/boot` and in `/lib/modules` once instead of twice.
- **A small journal**: it leaves 800 MiB of the disk free if it can, which on 1 GiB means it stays at its minimum.

What it costs:

- **`dnf provides <path>` and `dnf repoquery -l` are incomplete, and don't say so.** They know only some paths, such as those in `/usr/bin` and `/etc`. For a complete answer, on an instance with 1 GiB of memory or more:
  `sudo dnf --disableplugin=sal_ami provides <path>`, and then `sudo dnf clean all`, because that leaves about 210 MiB in the cache.
- **A package that requires a file by another path** can't be installed without that option. In the repository two were found, `krb5-server` and `postgresql-odbc-tests`. The newest `krb5-server` does install; the other was not tried.
- **Each command after a transaction downloads the package lists again.**
- **`dnf check-update` leaves up to 125 MiB in `/var/cache/dnf`** until the next transaction. 89 of them are the list of all files, which dnf downloads although it isn't loaded.
  An upgrade needs the same files, so this takes no extra room from it. To free the space at once: `sudo dnf clean all`.

**If an update of dnf breaks the plugin, dnf goes on without it.** That is enough with 1 GiB of memory. **With 512 MiB dnf is then killed for lack of memory**, for installing one package too: the instance keeps running, but can't
be updated. The images have no swap. To get out of it, change to an instance type with 1 GiB or more.

**If the disk is full during a kernel upgrade**, dnf fails, and the instance still boots the old kernel: the second half of the hook hides the boot entry of a kernel that has no initramfs. Tried once in QEMU. After making room, finish the upgrade with
the version that `rpm -q kernel6.18` shows, without `kernel6.18-`:

    v=6.18.65-135.196.amzn2023.x86_64
    sudo kernel-install add $v /lib/modules/$v/vmlinuz

### Upgrades measured

By hand in QEMU on 2026-12-25, with a 1 GiB disk, 512 MiB of memory, and a journal filled to its limit first. Every row has a new kernel. All upgrades succeeded, and the instances booted the new kernel after the last one. In MiB; free disk and memory
are the lowest during the upgrade:

| Image of | Upgraded to | dnf's memory at most | Free disk | Available memory |
|---|---|---|---|---|
| 2023.12.20260928 | 2023.12.20261219 (three runs) | 206 | 113, 113, 101 | 18, 18, 15 |
| 2023.12.20260928 | 2023.12.20261109 | 206 | 160 | 37 |
| | then 2023.12.20261219 | 176 | 123 | 36 |
| 2023.12.20260917 | 2023.12.20261109 | 207 | 63 | 34 |
| | then 2023.12.20261219 | 176 | **45** | 37 |

The image of 2023.12.20260917 has an older kernel package that is about 85 MiB larger, because its modules weren't compressed. Such an image has not been published, but a kernel package of that size could come back.
There is little room left for data of your own: with any, take 2 GiB or more. No test repeats these upgrades yet, so the number in [size-budgets](../distros/amazonlinux/size-budgets) is an estimate from the first row.

An instance stays at its release version, as Amazon's own do: `dnf check-update` and `dnf upgrade` alone say that there is nothing to do, also when there are security updates. Name the version to go to:

    sudo dnf upgrade --releasever=2023.12.20261219      # or: latest

## SBOM

The [SBOM](building.md#sbom) is made from the image's rpm database. What differs from the other images:

- The package URLs are like `pkg:rpm/amzn/grub2-pc-modules@2.06-61.amzn2023.0.25?arch=noarch&distro=amzn-2023&epoch=1&upstream=grub2-2.06-61.amzn2023.0.25.src.rpm`. The epoch is a field of its own, as the
  specification wants. `upstream` is the file name of the source package, as Syft writes it.
- An `_` in the name is `UNDERSCORE` in the id, because SPDX doesn't allow it there.
- Licences and suppliers are `NOASSERTION` here too, although rpm has a field for both.

Tried with Grype 0.124.0 on 2026-12-25, without flags: it recognises Amazon Linux 2023. For the image of 2023.12.20261219 it found nothing. For that of 2023.12.20260917 it found 110 matches, such as
`ALAS2023-2026-3334` in `libbrotli`, and exactly the same 110 when it read the rpm database of the image itself.

## What is tested

Locally, by hand, for 2023.12.20261219 on 2026-12-25:

- **Two builds are the same**: `tests/reproduce.sh --container`, an Ubuntu 26.04 host against the container, image and SBOM.
- **`tests/check-image.sh`** passes. For this image it also checks that the only boot entry has our kernel arguments and nothing of the build host, that every file has the SELinux label that the policy says, and that dnf and rpm left no cache, logs or copies of
  configuration files.
- **`tests/boot.sh`** passes by UEFI from NVMe and from virtio-blk, and by legacy BIOS. For this image it also looks for updates, installs and removes a package, checks that the plugin works with the image's own dnf, and that dnf goes on
  with three kinds of broken plugins.

`tests/lint.sh`, which CI runs, has tests of the plugin, the kernel hook and the scan of dnf's output, with made-up data.

## Known gaps

- **Not tested**: EC2, bare metal, encrypted volumes, IPv6-only subnets, SELinux in enforcing mode.
- **No automated upgrade test.** `UPGRADE=1 tests/boot.sh` refuses this image.
- **With 512 MiB of memory, updates depend on our plugin** ([above](#dnf-on-1-gib-and-512-mib)).
- **The host name** is the full name from the instance metadata, such as `ip-10-0-0-1.ec2.internal`, also if user-data sets only `hostname`. Set `fqdn` instead. That is how this cloud-init (22.2) works, not a change of ours.
- **Building an old version again** needs Amazon to keep that version's packages, and the container that the checkout names. Amazon removes old containers.
- [No update reaches GRUB for legacy BIOS](known-gaps.md#grub-for-legacy-bios), as on the other images. The commands there to replace it are not for this one.
