# ubuntu-nano

Ubuntu's kernel, userland and apt, without cloud-init, Python and an initramfs. A small agent, `sal-init`
([source](../distros/ubuntu-nano/sal-init/sal-init)), does the part of the first boot that every EC2 instance
needs. It is offered next to the standard image (`ubuntu`), not instead of it: `./build.sh ubuntu-nano noble amd64`.

**Use it** for instances you configure with a key pair and a shell script, or not at all.
**Use the standard image** if anything you use writes `#cloud-config`, or needs EC2 Instance Connect or several
network interfaces.

## First boot

| | Standard image (cloud-init) | nano (sal-init) |
|---|---|---|
| SSH host keys | generated per instance | same |
| EC2 key pair | added to `ubuntu`'s `authorized_keys` | same |
| Login user | created at boot, name configurable | `ubuntu`, in the image: locked password, sudo without one |
| Hostname | from instance metadata or user-data | short name from instance metadata; a script can change it |
| User-data script (`#!`) | runs once per instance, late | same; output in the journal |
| `#cloud-config`, `#include`, MIME multipart, gzip | supported | **ignored**, with a warning in the journal and the console output |
| Root partition and filesystem | grown to the volume on every boot | same, by systemd-repart and systemd-growfs |
| Several network interfaces | addresses, and policy routing from instance metadata | DHCP on each, **no policy routing** |
| Secondary private IP addresses | configured from instance metadata | not configured |
| EC2 Instance Connect | yes | no (an Instance Connect *Endpoint* works, with your own key) |
| apt mirror | Ubuntu's EC2 mirror in the region | `archive.ubuntu.com` / `ports.ubuntu.com` |
| Metadata unreachable | keeps trying for minutes | sshd starts anyway, after 60 s on the first boot and 10 s on later ones |
| Data sources | EC2 and many others | EC2, IMDSv2 only |

## User-data

- It must start with `#!`. It runs as root, once per instance, after sshd is up and the network is online.
- It is stored as is, binary content included, in `/var/lib/sal-init/user-data` (readable by root only).
- "Once" means at most once: it isn't run again if it fails or reboots the machine. A failure leaves
  `sal-init-user-data.service` failed.
- Anything else is never executed. The warning names the kind of document, not its content.
- Logs: `journalctl -u sal-init -u sal-init-user-data`.

`/run/sal-init/state` has `INSTANCE_ID`, `REGION` and `AVAILABILITY_ZONE` as `KEY=value` lines, for scripts.

## How sal-init decides

An instance is new if its id differs from the one in `/var/lib/sal-init/instance`, as on an AMI made from a nano
instance. That file is written last. If any step fails, the others still run and sshd still starts, but
user-data does not run, `sal-init.service` is left failed, and the next boot does everything again, new host
keys included.

If the metadata service can't be reached at all, sal-init creates only missing host keys and changes nothing
else. That is after 60 s on an instance that was never set up, and after 10 s on one that was: it continues as the
instance it was before, with a warning. (So a copy of an instance that can't reach the metadata service on its
first boot keeps the original's host keys until a later boot does reach it.)

sshd waits for sal-init. On both releases systemd listens on port 22 earlier, so a client that connects
in between waits rather than being refused.

## Kernel and bootloader

There is no initramfs and there are no GRUB packages. The EFI system partition holds one GRUB binary and a
fixed `grub.cfg`, both made at build time:

- `/boot/efi/EFI/BOOT/BOOTX64.EFI` (arm64: `BOOTAA64.EFI`), made from the release's own GRUB packages;
- `/boot/efi/EFI/BOOT/grub.cfg` boots `/boot/vmlinuz`, and has a second entry for `/boot/vmlinuz.old`.

Ubuntu's kernel packages keep those two links current themselves: the kernel installed last, and the one before
it. If GRUB can't load the first one, it boots the second by itself. To choose the second, set `default=1`
in `grub.cfg`. Kernel arguments are changed there too. Nothing overwrites the file.
Installing an *older* kernel makes that one the default.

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

NVMe, virtio, ext4 and GPT support are built into Ubuntu's aws kernels, and the kernel finds the root by its
partition GUID (`root=PARTUUID=`). `tests/check-image.sh` fails the build if a kernel makes one of them a module.
That protects new images, not running ones: a kernel upgrade on an instance has no such check. The root filesystem
can't be moved to LVM, RAID, LUKS, or a type that is a module (xfs, btrfs).

apt doesn't install recommended packages (`/etc/apt/apt.conf.d/90-nano`). The kernel packages recommend GRUB and
initramfs-tools, so the first kernel upgrade would otherwise bring them back. If a package misses a feature you
expect, install it with `--install-recommends`.

## Also left out

`tzdata` (the clock is UTC), `less`, `ping`, `curl`, and the kernel modules for ZFS, sensors, CAN and `kheaders`.
All but the modules are one `apt install` away; [dpkg-nano.conf](../distros/ubuntu-nano/dpkg-nano.conf) says how to
restore those. [config.sh](../distros/ubuntu-nano/config.sh) has the size and reason for each package.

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
standard image's. Not yet measured on EC2.

## Not tested

- arm64 has not been booted. Its kernel configuration has the same drivers built in, and its GRUB has the
  same modules.
- IPv6-only subnets: sal-init uses the metadata service's IPv4 address only.
