# ubuntu-nano

Ubuntu's kernel, userland and apt, without cloud-init, Python and an initramfs. A small agent, `sal-init`
([source](../distros/ubuntu-nano/sal-init/sal-init)), does the part of the first boot that every EC2 instance
needs. It is offered next to the standard image (`ubuntu`), not instead of it: `./build.sh ubuntu-nano noble amd64`.

**Use it** for instances you configure with a key pair and a shell script, or not at all.
**Use the standard image** if anything you use writes `#cloud-config`, or needs EC2 Instance Connect or several
network interfaces.

## Differences

| | Standard image (cloud-init) | nano (sal-init) |
|---|---|---|
| SSH host keys | generated per instance, with the fingerprints in the console output | same; the fingerprint lines lack cloud-init's log prefix |
| EC2 key pair | added to `ubuntu`'s `authorized_keys` | same |
| Login user | created at boot, name configurable | `ubuntu`, in the image: locked password, sudo without one |
| Hostname | from instance metadata or user-data | short name from instance metadata; a script can change it |
| User-data script (`#!`) | runs once per instance, late | same; output in the journal only, **not in the console output** |
| `#cloud-config`, `#include`, MIME multipart, gzip | supported | **ignored**, with a warning in the journal and the console output |
| Root partition and filesystem | grown to the volume on every boot | same, by systemd-repart and systemd-growfs |
| Network configuration | netplan, from `/etc/netplan` | systemd-networkd, from `/etc/systemd/network/80-sal-ami.network`; **no netplan** |
| Several network interfaces | addresses, and policy routing from instance metadata | DHCP on each, **no policy routing** |
| Secondary private IP addresses | configured from instance metadata | not configured |
| EC2 Instance Connect | yes | no (an Instance Connect *Endpoint* works, with your own key) |
| apt mirror | Ubuntu's EC2 mirror in the region | `archive.ubuntu.com` / `ports.ubuntu.com` |
| Metadata unreachable | keeps trying for minutes | sshd starts anyway, after 60 s on the first boot. Later boots don't need it |
| Data sources | EC2 and many others | EC2, IMDSv2 only, over IPv4 or [IPv6](#ipv6-only-subnets) |
| Kernels | any: an initrd has the drivers for the root disk | **only those with these drivers built in**, such as `linux-image-aws`, [not `linux-image-generic`](#kernel-and-bootloader) |
| Commands and data | | [several left out](#also-left-out) |

## User-data

- It must start with `#!`. It runs as root, once per instance, when the rest of the boot is done, as with
  cloud-init: after sal-init, `network-online.target` and `multi-user.target`. systemd stops waiting for the
  network after two minutes, and then the script runs without it.
- You can log in before the script starts and while it runs. Until it ends, `systemctl is-system-running` says
  `starting`.
- It can start any unit, also one that is ordered after `multi-user.target`. `ssh.service` may not be running yet:
  systemd listens on port 22 itself and starts sshd for the first connection. So `systemctl reload ssh` can fail;
  use `try-reload-or-restart`.
- It is stored as is, binary content included, in `/var/lib/sal-init/user-data` (readable by root only).
- "Once" means at most once: it isn't run again if it fails or reboots the machine. A failure leaves
  `sal-init-user-data.service` failed.
- Anything else is never executed. The warning names the kind of document and shows nothing of its content.
- At most 64 KiB is accepted. (EC2's own limit is 16 KiB.)
- Logs: `journalctl -u sal-init -u sal-init-user-data`.

`/run/sal-init/state` has `INSTANCE_ID`, `REGION` and `AVAILABILITY_ZONE` as `KEY=value` lines, for scripts.
Only `INSTANCE_ID` is certain. The other two are missing if the metadata service didn't give them in time, and empty
if what it gave is unusable. The user-data script runs all the same, and only once, so let it check for them.

## How sal-init decides

An instance is new if its id differs from the one in `/var/lib/sal-init/instance`, as on an AMI made from a nano
instance. On Nitro the id is in `/sys/class/dmi/id/board_asset_tag`, so this needs no network: a copy gets its own
host keys even if it can't reach the metadata service.

A new instance first gets its host keys, and is recorded as soon as it has them. Then come four steps: login
keys, user-data, region and Availability Zone, hostname. They don't depend on each other:

- **Not tried again**, with one warning: what can't work. That is no user `ubuntu`; a `~/.ssh` or `authorized_keys`
  that is a symbolic link, isn't a directory or file, or that `ubuntu` may not write; a listed key pair whose key
  the service doesn't have; a hostname that isn't one or has more than 63 characters before the first dot; an
  answer without one clear length (a script could be cut off halfway); and everything, if the metadata service is
  disabled for the instance. An AMI with your keys in it can so be launched with the metadata service disabled,
  without a failed unit.
- **Tried again on the next boot**: what could not be fetched in time or not be written. It stays in
  `/var/lib/sal-init/todo`, and `sal-init.service` is left failed for as long as something is in there. The next boot
  does only those steps. The host keys stay, and user-data still runs at most once.

A new instance waits up to 60 s for the metadata service to answer, and then up to 15 s per step. With nothing left
to do, later boots make no request at all; with steps left they wait 10 s. sshd starts in any case.

**A late step acts on the instance as it is then.** If the metadata service first answers weeks after the launch,
that boot runs the user-data script for the first time, and sets the metadata hostname over one you set by hand. If
one of several key pairs was missing, it also adds the others again, even if you removed them since. There is no time
limit on purpose: a new instance that could not get its login key has no other way in than a next boot. To cancel
what is left, empty the file (`sudo truncate -s 0 /var/lib/sal-init/todo`). That doesn't cancel a script that is
stored already and waits to be run: also remove that (`sudo rm -f /var/lib/sal-init/user-data.pending`).

To have a step done after all, for example after enabling the metadata service, add its name: `login-keys`,
`user-data`, `placement` or `hostname`. Any other name gets a warning. `user-data` does nothing, with a warning, if
this instance's script was started before; to run it again, also remove `/var/lib/sal-init/user-data`.

**Host keys** are made for a new instance, and on any boot that finds none at all. So you can delete them before
making an AMI and start the original again (it gets new ones). If you delete only some types, those stay away.

sal-init reads and writes `~/.ssh` as `ubuntu`, not as root, so nothing `ubuntu` puts there can lead it elsewhere.

Where the hardware has no instance id (other hypervisors), sal-init asks the metadata service on every boot, 10 s
at most on an instance that is set up. If there is no answer, it continues as the instance it was before, with a
warning. Only there, a copy that can't reach the service keeps the original's host keys until a later boot does.
A stored user-data script doesn't run on such a boot, as it may be the original's: `sal-init-user-data.service` fails
and the script waits for a boot that has the id. If the instance turns out to be a copy, the script is removed.

sshd waits for sal-init. On both releases systemd listens on port 22 earlier, so a client that connects
in between waits rather than being refused.

### IPv6-only subnets

The metadata service has an IPv4 address (169.254.169.254) and an IPv6 one (fd00:ec2::254). **EC2 turns the IPv6 one off
by default, also in an IPv6-only subnet.** Launch with
`--metadata-options "HttpEndpoint=enabled,HttpProtocolIpv6=enabled"` there (Nitro instances only).

sal-init tries IPv4 first. It tries IPv6 when IPv4 has failed for 1.5 s, or when an IPv4 request timed out (5 s), and
from then on in the pauses between the IPv4 tries. The time limits are the same as with one address. The first one that
answers is used for the rest of that boot. An error over IPv4 counts as an answer. Over IPv6 only a token does: a refusal
may just mean that the IPv6 address is off. If neither answers, the warning says what happened with each, and
`sal-init.service` fails and tries again on the next boot, also if the metadata service is disabled on purpose.

Not tested on EC2 yet.

## Kernel and bootloader

There is no initramfs and there are no GRUB packages. The EFI system partition holds one GRUB binary and a
fixed `grub.cfg`, both made at build time:

- `/boot/efi/EFI/BOOT/BOOTX64.EFI` (arm64: `BOOTAA64.EFI`), made from the release's own GRUB packages;
- `/boot/efi/EFI/BOOT/grub.cfg` boots `/boot/vmlinuz`, and has a second entry for `/boot/vmlinuz.old`.

The first link is the kernel installed last, also if that is an older one, and the second the one before it. If GRUB
can't load the first one, it boots the second by itself. To choose the second, set `default=1` in `grub.cfg`. Kernel
arguments are changed there too. Nothing overwrites the file.

**Only kernels with the drivers for the root disk built in boot here:** NVMe, virtio, GPT and ext4. Ubuntu's aws
kernels have them, and the kernel finds the root by its partition GUID (`root=PARTUUID=`). `linux-image-generic` has
NVMe as a module. The standard image has an initrd and takes any kernel.

A kernel hook ([source](../lib/static-boot-links.sh)) makes the two links, in place of Ubuntu's own tool. It checks
`/boot/config-<version>`, and never links a kernel that lacks a driver: that one can be installed, but isn't booted.
apt's output and the journal (`journalctl -t sal-ami-boot-links`) then say which driver is missing and which kernel
boots instead. If you remove the last kernel that boots here, it warns that the instance can't boot again; install
another one before you reboot. A kernel you build yourself needs its configuration in `/boot/config-<version>`.
`tests/check-image.sh` fails the build of an image whose kernel lacks a driver.

The root filesystem can't be moved to LVM, RAID, LUKS, or a type that is a module (xfs, btrfs).

Upgrades fit on a 1 GiB volume, one after another ([measured](upgrade-test.md)). As on the standard image, `apt-get`
[removes old kernels by itself](upgrade-test.md#removal-of-old-kernels), and always leaves the newest and one older one, so
the second entry has something to boot.

**Remove a kernel with its modules:** `apt purge linux-image-X linux-modules-X`. If you name only the image, apt
installs the unsigned build of the same kernel in its place.

**apt does not update the bootloader.** GRUB's security fixes nearly all protect Secure Boot, which these images
don't use, and this GRUB only reads files that root on the same instance wrote. New images get the current GRUB.
To rebuild it on an instance (amd64; for arm64 use `grub-efi-arm64-bin`, `arm64-efi`, `BOOTAA64.EFI`, and leave out
`serial terminal`):

    sudo apt-get update
    sudo apt-get install grub-efi-amd64-bin grub2-common
    sudo grub-mkimage -O x86_64-efi -p /EFI/BOOT -o /boot/efi/EFI/BOOT/BOOTX64.EFI \
      normal part_gpt fat ext2 search search_fs_uuid linux gzio echo ls cat test reboot halt serial terminal
    sudo apt-get purge --autoremove grub-efi-amd64-bin grub2-common grub-common

This also installs Python, which stays: `apt purge python3-minimal` and `apt autoremove` if nothing else needs it.

**Two volumes from the same image or snapshot on one instance**, for example to rescue one, have the same partition
GUID and filesystem UUID. GRUB and the kernel take the first one they find, which may be the wrong one. Attach the
second volume after booting, and detach it before a reboot. (The standard image has the same problem: it finds its
root by filesystem UUID.)

**To grow the root after enlarging the volume** without a reboot (there is no growpart):

    sudo systemd-repart --dry-run=no
    sudo /usr/lib/systemd/systemd-growfs /

apt doesn't install recommended packages (`/etc/apt/apt.conf.d/90-nano`). The kernel packages recommend GRUB and
initramfs-tools, so the first kernel upgrade would otherwise bring them back. If a package misses a feature you
expect, install it with `--install-recommends`.

## Also left out

Beyond cloud-init, Python, netplan, EC2 Instance Connect, GRUB's tools and initramfs-tools, compared with the standard
image:

| Missing | Package |
|---|---|
| `curl` | `curl` |
| `less`; journalctl and systemctl page with `more` | `less` |
| `ping` | `iputils-ping` |
| `ethtool` | `ethtool` |
| `nc` (resolute; the standard noble image has none either) | `netcat-openbsd` |
| `fdisk`, `sfdisk`, `cfdisk` | `fdisk` |
| `growpart` ([what to use instead](#kernel-and-bootloader)), `ec2metadata` | `cloud-guest-utils` (brings Python) |
| `lsb_release`; `/etc/os-release` has the same | `lsb-release` |
| `envsubst`, `gettext` | `gettext-base` |
| `cpio` (resolute: `3cpio`), `zstd` | the same |
| `dhcpcd`; networkd does DHCP | `dhcpcd-base` |
| Time zones: the clock is UTC, and `TZ=Europe/Amsterdam` has no effect | `tzdata` |
| `/etc/mime.types` | `media-types` |
| `/etc/inputrc`: some key bindings in bash | `readline-common` |
| Ubuntu's list of releases | `distro-info-data` |

`apt install` brings each one back. That is not so for two things excluded from packages that are installed: kernel
modules for ZFS, sensors and CAN and `kheaders`, and udev's hardware database;
[dpkg-nano.conf](../distros/ubuntu-nano/dpkg-nano.conf) says how to restore those. [config.sh](../distros/ubuntu-nano/config.sh) has the size and reason for each package.

## Size

Kernel 7.0.0-1021-aws, 2026-12-23, amd64:

| Image | Root used (MiB) | Free (MiB) | Packages |
|---|---|---|---|
| ubuntu noble | 318 | 630 | 224 |
| ubuntu-nano noble | 197 | 751 | 143 |
| ubuntu resolute | 353 | 594 | 238 |
| ubuntu-nano resolute | 213 | 734 | 143 |

Where the difference comes from, in MiB of files on disk (the filesystem itself accounts for 2 more):

| Removed | noble | resolute |
|---|---|---|
| Python | 58.2 | 64.7 |
| cloud-init, netplan and their libraries | 9.2 | 9.5 |
| initrd, initramfs-tools, zstd | 12.1 | 15.7 |
| GRUB packages and `/boot/grub` | 21.0 | 25.3 |
| Kernel modules | 10.2 | 8.3 |
| ec2-instance-connect with curl | 2.6 | 2.5 |
| Everything else (tzdata, hwdb, package database, unused libraries, ...) | 6.4 | 11.9 |

On the same busy machine under QEMU/KVM, userspace took 3.5 to 7.7 s on nano's first boot and 8 to 14 s on the
standard image's. On EC2, kernel and userspace together took 4.5 to 4.7 s on the first boot (t3.nano and t4g.nano).

## Tested on EC2

CI boots every image under QEMU and on EC2, amd64 and arm64. Its EC2 test can't create key pairs, so it logs in with a
key from user-data. The rest was checked by hand on 2026-12-23, on a t3.nano and a t4g.nano (noble) with a key pair and
no user-data:

- Logging in with the key pair's key works, and the hostname is the short metadata one (`ip-10-42-0-167`, from
  `local-hostname` `ip-10-42-0-167.eu-north-1.compute.internal`).
- `board_asset_tag` is the instance id.
- The metadata answers have a `Content-Length`.
- The console output has the host key fingerprints, and they match the key sshd presents. For this one the new
  sal-init was copied onto the instance, its record removed, and the instance rebooted.

Not tested on EC2: [IPv6-only subnets](#ipv6-only-subnets). In QEMU, on a network with IPv6 only and a fake metadata
service and time server on EC2's IPv6 addresses, the first boot installed the login key, ran the script and set the
clock (noble, amd64, 2026-12-24, by hand).
