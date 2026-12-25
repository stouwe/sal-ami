# Boot time

What the images change to boot faster, what it saves, and how to find out where a boot's time goes. Most of it is about
the standard images; what applies to `ubuntu-nano` and `debian-nano` is marked. The comparison with the official images is in [benchmarks.md](benchmarks.md).

## Result

Seconds from the launch call or the reboot command, on EC2, before → after. "Finished" is when the user-data scripts are done.

| Image | First boot: SSH login | First boot: finished | Reboot: SSH login | Reboot: finished |
|---|---|---|---|---|
| Ubuntu 24.04 | 14.5 → 13.0 | 19.5 → 13.2 | 10.1 → 8.3 | 14.5 → 8.3 |
| Ubuntu 26.04 | 13.0 → 13.1 | 18.0 → 13.1 | 10.0 → 10.0 | 15.1 → 9.2 |
| Debian 13 | 19.2 → 13.1 | 18.8 → 12.7 | 16.6 → 8.8 | 15.9 → 8.4 |

On Ubuntu 26.04 only the user-data scripts are done sooner. SSH isn't.

**This is for instances without IPv4 access to the internet**, such as those in a subnet with only an IPv6 route out. On
Ubuntu, 5.4 s of the gain in "finished" is a timeout that only happens there. With a public IPv4 address or a NAT gateway, expect
what duplicate address detection gives (below): about 1.5 s on 24.04 and 0.8 s on 26.04. That case was not
measured. Debian's gain doesn't depend on it.

Medians of 6 runs of `tests/ec2-bench.sh`, old and new images interleaved, amd64 on c7a.medium in eu-north-1, 2026-12-24
([raw data](../bench/results/boot-time)). Of a first boot, the first 5 to 6 s are EC2's: the time until the kernel starts. The SSH column
includes about 1 s of the measurement itself (the tunnel, and one login attempt after the other), so it can be later than
"finished". The first launches of any new AMI are slower, because its snapshot is; four of each came before this. arm64 was not measured.
Nor were Debian 12 and `debian-nano` on EC2: see [Debian 12](#debian-12) and [debian-nano](#debian-nano).

## What was waiting for what

The settings are in `bootstrap_boot_time` in [lib/bootstrap.sh](../lib/bootstrap.sh), except where noted.

| Wait | Images | Time per boot | Now |
|---|---|---|---|
| EC2 Instance Connect sends the SSH host keys to an address that is IPv4 only. Without IPv4 access to the internet it gives up after 5 s. cloud-init's last stage, with the user-data scripts, came after that | Ubuntu | 5.4 s, not before SSH; only without IPv4 internet access | it still sends them, in the background |
| LLMNR: `systemd-resolved` asks the local network for names without a dot. cloud-init looks up two of those while it searches for the metadata service | Debian 13 | about 5 s | off, as on Ubuntu, and on Debian 12 and `debian-nano` too ([config.sh](../distros/debian/config.sh)) |
| IPv6 duplicate address detection, before `systemd-networkd` calls the network up | all, also nano | see below | off for EC2's network interfaces |
| `ldconfig` and the journal's message catalog, which the build had already done | all but Debian 12, also nano | 0.2 s, first boot only | done at build time (`finalize_cleanup` in [lib/finalize.sh](../lib/finalize.sh)) |

### Duplicate address detection

Measured by switching only this setting, on one instance per image, with the other settings of the table on: 12 reboots with
it and 12 without, alternating. Seconds of userspace, median (min-max):

| Image | SSH: on → off | Finished: on → off | Gain (mean) |
|---|---|---|---|
| Ubuntu 24.04 | 4.9 (3.9-6.6) → 3.4 (2.7-4.5) | 5.7 (4.8-7.4) → 4.2 (3.4-5.2) | 1.6 s for both |
| Ubuntu 26.04 | 4.6 (3.8-5.1) → 4.7 (4.1-5.4) | 5.8 (4.8-6.8) → 5.1 (4.6-5.8) | none for SSH, 0.8 s for finished |
| Debian 13 | 5.8 (4.3-6.9) → 3.7 (3.1-4.9) | 6.0 (4.4-7.0) → 3.9 (3.2-5.1) | 1.8 s for both |
| `ubuntu-nano` 24.04 | 1.7 (1.7-1.7) → 1.7 (1.6-1.7) | 3.2 (2.9-3.7) → 1.8 (1.7-1.8) | none for SSH, 1.5 s for the user-data script |

The spread is mostly `dhcpcd`, which waits a random time of up to 2 s before its first request.
`ubuntu-nano` 26.04 was not measured. Raw numbers: [bench/results/boot-time](../bench/results/boot-time).

### Debian 12

It has the same settings, but **no gain was measured on EC2**. In QEMU (amd64, 2 vCPUs, one instance, 8 reboots with and 8 without each
setting, alternating; medians of userspace):

- **LLMNR: no gain found.** SSH after 5.1 s with it on and 4.8 s with it off, which is within the noise. cloud-init does the same two lookups,
  but about 0.3 s before `systemd-resolved` is up, so they fail at once: in all of 24 boots. That is a matter of timing, and may
  differ on EC2. The same test on Debian 13 showed the wait clearly (15.2 → 7.3 s). After the boot the setting does help: looking up a short
  name that doesn't exist takes 3 ms instead of 4 s.
- **Duplicate address detection: 1.3 s sooner in QEMU**, for SSH (6.2 → 4.8 s) and for finished. Don't expect the same on EC2: on Debian 13, QEMU
  showed none and EC2 1.8 s.
- **The interface that is not new** (below): can't happen as the image is, because cloud-init 22.4 only looks for new
  interfaces if user-data turns that on. With it on, it didn't happen in 12 reboots with the setting, nor in 12 without.
- **`ldconfig` and the message catalog**: nothing to save. Debian 12's systemd doesn't have the units that redo them.

### debian-nano

It has no cloud-init and no EC2 Instance Connect, so only three of the settings apply. **They were not measured on EC2.** In QEMU
(KVM, amd64, 2 vCPUs, 2026-12-24): three instances side by side, 12 reboots as shipped and 12 with each setting undone, in turn.
Seconds of userspace, median (min-max):

| | SSH | Finished |
|---|---|---|
| As shipped | 2.6 (2.5-2.9) | 2.6 (2.5-2.9) |
| Duplicate address detection on | 2.6 (2.5-2.9) | 3.4 (2.8-3.9) |
| LLMNR on | 2.6 (2.3-2.8) | 2.6 (2.4-2.8) |
| `ldconfig` and the message catalog redone | 2.8 (2.5-3.0) | 2.8 (2.5-3.1) |

- **Duplicate address detection: 0.8 s** for finished, and so for the user-data script, which waits for the network. None for SSH, which
  doesn't wait for it. `ubuntu-nano` shows the same on EC2.
- **LLMNR: nothing at boot**, because sal-init looks up no names. It is off for what comes after: looking up a short name that doesn't
  exist takes 5 ms instead of 11 s (once on each instance).
- **`ldconfig` and the message catalog: up to 0.2 s**, within the spread. On the first boot, the only one where it matters, both were skipped.

## What this changes for you

- **The host keys may reach EC2 Instance Connect a moment after the boot has finished.** Nothing in the image waits for them.
- **LLMNR names don't resolve on Debian**, `debian-nano` included. A VPC doesn't carry the multicast it needs. To turn it on, delete
  `/etc/systemd/resolved.conf.d/60-sal-ami.conf` and reboot.
- **No duplicate address detection on interfaces named `ens*`, `enp*` or `enP*`**, the names of EC2's network interfaces. AWS assigns the
  addresses in a VPC, so there are no duplicates to find. If you make up IPv6 addresses yourself on such an interface, a
  duplicate goes unnoticed. Interfaces with other names keep the kernel's default: bridges, containers, VPNs, and the `eni*`
  interfaces that the VPC CNI of Kubernetes makes for its pods. To turn it on, delete `/etc/sysctl.d/60-sal-ami.conf`
  and reboot: deleting the file doesn't change the interfaces that are up.

## Network interfaces attached while the instance runs

cloud-init configures those through a udev rule and a socket. (On Debian 12 only if user-data turns it on, with
`updates: {network: {when: [boot-new-instance, hotplug]}}`.) At boot, udev also announces the interfaces that were there
already. If the socket is open by then, cloud-init takes the primary interface for a new one and applies the network
configuration again and again for half a minute. On 26.04 that happened in 8 of 24 reboots, and 7 of those took over 30 s longer
to finish. So the socket now opens when udev has handled those events. With that it happened in 0 of 24. (24.04: 0 of 24 with
and without.)

`tests/guest-checks.sh` fails when it happens on a reboot, in QEMU and on EC2. It only happens in some boots, so a test that
passes doesn't prove that the setting still works; `tests/check-image.sh` checks that it is there.

Tried by hand on 2026-12-24, on c7a.medium, with the images of Ubuntu 24.04, 26.04 and Debian 13 from before and after this change: after a
reboot, attach a second interface, then detach it. With it attached, addresses, routes, routing rules and netplan's file came out
the same on both, with IPv4 and IPv6. So they did after detaching it, compared on 24.04 and Debian only. No test repeats this.

## The very first launch of an AMI

Since `image.raw` is [written from the files](building.md#repeat-a-build), the first boot of a just-published AMI often shows a longer `kernel_s` (kernel and initrd, as
systemd reports it) than before. **From launch to login, the launches measured since were not slower: their medians are lower.** `kernel_s` starts when the kernel does, and leaves out what comes before: EC2, the firmware and GRUB.
From the logs of CI's EC2 smoke tests, seconds, medians (amd64 on c7a.medium, arm64 on c8gb.medium):

| Image | Launch to kernel: before → after | `kernel_s` | Launch to systemd | Launch to login possible |
|---|---|---|---|---|
| Debian 12 amd64 | 7.4 → 3.6 | 1.7 → 2.8 | 9.1 → 7.2 | 13.5 → 12.1 |
| Debian 13 amd64 | 8.1 → 5.0 | 1.6 → 1.8 | 9.7 → 7.2 | 14.1 → 11.7 |
| Ubuntu 24.04 amd64 | 8.1 → 5.0 | 1.7 → 1.7 | 9.7 → 6.7 | 15.0 → 12.6 |
| Ubuntu 26.04 amd64 | 8.1 → 4.8 | 1.9 → 2.0 | 10.0 → 7.0 | 16.6 → 14.5 |
| Debian 12 arm64 | 9.0 → 5.5 | 1.4 → 1.5 | 10.4 → 7.1 | 14.6 → 12.0 |
| Ubuntu 26.04 arm64 | 10.2 → 5.8 | 1.8 → 2.0 | 11.9 → 7.9 | 17.1 → 13.5 |
| `ubuntu-nano` 24.04 amd64 | 6.3 → 4.1 | 1.8 → 1.8 | 8.1 → 5.9 | 11.2 → 8.2 |
| `debian-nano` amd64 | 5.8 → 3.9 | 1.6 → 1.6 | 7.4 → 5.5 | 10.0 → 8.3 |

9 launches before (7 for the last column) and 6 to 8 after, one per CI run ([raw data](../bench/results/boot-time)). The kernel's start is known to about half a second.

**Don't read the gain as the layout's.** All launches before were on 2026-12-24 and in the night after it, all launches after on 2026-12-25 from 07:41 UTC. The kernel of the nano images is on
the ESP, which is where it was, and it starts about 2 s sooner too. So at least part of the gain may be EC2's.

Where the extra `kernel_s` is: between mounting the root filesystem and systemd's first line. On Debian 12 amd64 that took 0.1 s in most boots before, and 0.15 to 2.8 s after. In
that time systemd, its libraries and the index of the kernel modules are read, about 12 MiB, one file after the other. A new volume loads a block from the snapshot when it is
first read, so each read may have to wait.

Looked at in QEMU, on a disk that logs every read and can delay the first one in each 512 KiB (Debian 12 and Ubuntu 26.04, amd64, both layouts; two boots each with 50 ms of delay):

- **Both layouts need about as many pieces**: 59 with the new one against 62 on Debian 12, 65 against 62 on Ubuntu 26.04. Nearly every one is a wait of its own.
- **With the same delay for each piece, both layouts take as long** in that step: 3.1 to 3.4 s on Debian 12, 3.6 to 3.8 s on Ubuntu 26.04. Without a delay neither is slower.
- **Not the journal or the inode tables**: nothing is written in that step. The two filesystems have the same features and sizes.

So on EC2 the same reads were quick before, and sometimes slow after. The likely reason, **which was not tested**: EC2 loads the volume in the background too, and the boot now gets to
these files sooner. That fits with the wait being longest where the files are furthest into the disk (Debian 12 and Ubuntu 26.04 on amd64, at about 355 MiB), and with none in nearly all boots where they are near the
start (nano, before 220 MiB; one of `debian-nano` on arm64 had 2 s). It fits Ubuntu 24.04 on amd64 less well: 325 MiB, and little wait. AWS doesn't document such an order.

Nothing in the build was changed for it. Putting those files at the front of the disk could save up to about 1 s of the first launch, on the images that wait (an estimate). It needs
a list of files per image, and only a series of launches on EC2 can show whether it helps.

## What is left

- **DHCP: up to 2 s**, not on Debian 12, which has another DHCP client. cloud-init gets an address with `dhcpcd` on every boot, which first waits a random time. The only switch
  is a line in `/etc/dhcpcd.conf`. That file belongs to a package, so after a change `apt-get dist-upgrade` without a terminal fails
  as soon as an update changes it too.
- **The screen console under legacy BIOS: about 2 s of kernel time.** The kernel also prints to the VGA console (`console=tty0`), and under BIOS that
  is slow. On c7a.medium, registered as `legacy-bios` (2026-12-24): 3.5 s in the kernel against 1.8 s without it on Ubuntu, 4.0 against
  1.6 s on Debian. Under UEFI it costs nothing. It stays, because it is what EC2's instance screenshot shows, and bare metal is slow to start anyway:
  28.2 to 49.6 s from launch to SSH on the three x86 types measured. No virtualized type that boots only by BIOS was
  measured. In all, the same type took 3 to 4 s longer to boot by BIOS than by UEFI.
- About 1 s before cloud-init starts, for udev and for Python to start next to it on one vCPU, and then cloud-init itself.
- **On Debian, a short wait in the initrd** until its udev is gone: 15 to 20 ms in QEMU, on a local disk. On EC2 it lasts as long as the event
  that udev is handling, which was not measured. Without the wait a boot can
  [end in a kernel panic](debian.md#the-handover-from-the-initrd).

Looked at and left alone:

- **RSA host key**: 0.1 to 0.7 s of the first boot. Without it, clients that know neither ECDSA nor Ed25519 can't connect.
- **cloud-init's module and datasource lists**: a stage's modules together take 0.1 to 0.2 s, and finding the datasource 0.05 s. Shorter lists
  could break somebody's user-data for that.
- **Python's compiled files** are all there, for cloud-init and everything it imports.
- **`e2scrub_reap.service`** and others that `systemd-analyze blame` lists with 0.2 to 0.3 s: that is mostly waiting for the CPU. It uses 0.01 s.
- **Timers**: none fires during the boot.

## Where a boot's time went

[tests/guest-checks.sh](../tests/guest-checks.sh) prints it after each boot, so it is in the log of the boot test and of the EC2 smoke test: the
slowest units, what the end of the boot and SSH waited for, and cloud-init's slowest steps. `blame` counts time a unit spent
waiting too, so read it together with the chain of units. On an instance:

    systemd-analyze critical-chain
    systemd-analyze blame
    cloud-init analyze blame

In cloud-init's log, the clock may jump by seconds when time sync sets it. The durations it prints itself are right.
