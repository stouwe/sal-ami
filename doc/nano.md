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
| Metadata unreachable | keeps trying for minutes | after at most 60 s sshd starts anyway |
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

An instance is new if its id differs from `/var/lib/sal-init/instance-id`, as on an AMI made from a nano
instance. That file is written last. If any step fails, the others still run and sshd still starts, but
user-data does not run, `sal-init.service` is left failed, and the next boot does everything again, new host
keys included.

If the metadata service can't be reached at all, sal-init creates only missing host keys and changes nothing
else. If you turn it off on a running instance, each boot is delayed by up to 60 s (not if it answers 403);
`systemctl disable sal-init` avoids that.

sshd waits for sal-init. On both releases systemd listens on port 22 earlier, so a client that connects
in between waits rather than being refused.

## Booting without an initramfs

NVMe, virtio, ext4 and GPT support are built into Ubuntu's aws kernels, and the kernel finds the root by its
partition GUID (`root=PARTUUID=`). `tests/check-image.sh` fails the build if a kernel makes one of them a module.
That protects new images, not running ones: a kernel upgrade on an instance has no such check. A root filesystem
on LVM, RAID, LUKS, or a type that is a module (xfs, btrfs) needs `initramfs-tools` installed first.

## Python

GRUB depends on Python, for one script that sorts kernel versions. The package `sal-ami-no-python` replaces the
script with a shell version and satisfies the dependency. The real `python3` installs normally next to it.
Don't remove `sal-ami-no-python` without installing `python3` and `python3-apt`: apt would remove GRUB with it.

One side effect: about 200 of the 7,000 Python packages in Ubuntu ask for `python3` without a version, so apt
takes the stand-in and doesn't install Python. Among them are `cifs-utils`, `nfs-common` (only their Python
helpers are affected) and `amazon-ec2-utils`. Run `apt install python3` as well for those.

## Also left out

`tzdata` (the clock is UTC), `less`, `ping`, `curl`, and the kernel modules for ZFS, sensors, CAN and `kheaders`.
All but the modules are one `apt install` away; [dpkg-nano.conf](../distros/ubuntu-nano/dpkg-nano.conf) says how to
restore those. [config.sh](../distros/ubuntu-nano/config.sh) has the size and reason for each package.

## Size

Kernel 7.0.0-1021-aws, 2026-12-23, amd64:

| Image | Root used (MiB) | Free (MiB) | Packages |
|---|---|---|---|
| ubuntu noble | 322 | 626 | 224 |
| ubuntu-nano noble | 221 | 726 | 155 |
| ubuntu resolute | 358 | 590 | 238 |
| ubuntu-nano resolute | 243 | 705 | 156 |

Where the difference comes from, in MiB of files on disk (the filesystem itself accounts for 2 more):

| Removed | noble | resolute |
|---|---|---|
| Python | 58.2 | 64.7 |
| cloud-init, netplan and their libraries | 9.2 | 9.5 |
| initrd, initramfs-tools, zstd | 12.1 | 15.7 |
| Kernel modules | 10.1 | 8.2 |
| ec2-instance-connect with curl | 2.6 | 2.5 |
| Everything else (tzdata, hwdb, package database, unused libraries, ...) | 6.4 | 11.9 |

On the same busy machine under QEMU/KVM, userspace took 3.5 to 7.7 s on nano's first boot and 8 to 14 s on the
standard image's. Not yet measured on EC2.

## Not tested

- arm64 has not been booted. Its kernel configuration has the same drivers built in.
- IPv6-only subnets: sal-init uses the metadata service's IPv4 address only.
