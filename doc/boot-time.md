# Boot time

What the standard images (Ubuntu and Debian) change to boot faster, what it saves, and how to find out where a boot's
time goes. `ubuntu-nano` only gets the changes for duplicate address detection and `ldconfig`; its gain was not
measured. The comparison with the official images is in [benchmarks.md](benchmarks.md).

## Result

Seconds from the launch call or the reboot command, on EC2, before → after. "Finished" is when the user-data scripts are done.

| Image | First boot: SSH login | First boot: finished | Reboot: SSH login | Reboot: finished |
|---|---|---|---|---|
| Ubuntu 24.04 | 16.0 → 12.8 | 20.5 → 12.9 | 10.1 → 8.2 | 14.3 → 7.6 |
| Ubuntu 26.04 | 14.0 → 13.3 | 18.5 → 13.1 | 10.3 → 9.5 | 14.3 → 9.2 |
| Debian 13 | 21.1 → 12.3 | 19.9 → 10.9 | 16.1 → 8.3 | 15.3 → 7.6 |

Of a first boot, the first 5.5 to 6 s are EC2's: the time until the kernel starts. The SSH column includes 1 to 2 s of the
measurement itself (the tunnel, and one login attempt after the other), so it can be later than "finished".

Medians of 4 runs of `tests/ec2-bench.sh`, old and new images interleaved, amd64 on c7a.medium in eu-north-1, 2026-12-24. The old ones
are the AMIs of 2026-12-23. In a session just before it the new AMIs had never been launched, and their kernels started
1.6 to 2.9 s later (medians): that is the snapshot (see the comment in [tests/ec2-bench.sh](../tests/ec2-bench.sh)), not the image, and it
happens to every new AMI. Not measured: arm64, and a subnet where the instance reaches the internet over IPv4. There, the
host keys didn't have to time out, so Ubuntu gains less.

## What was waiting for what

None of these did anything useful on EC2. The settings are in `bootstrap_boot_time` in
[lib/bootstrap.sh](../lib/bootstrap.sh), except where noted.

| Wait | Images | Time per boot | Now |
|---|---|---|---|
| EC2 Instance Connect sends the SSH host keys to an address that is IPv4 only. Without IPv4 access to the internet it gives up after 5 s. cloud-init's last stage, with the user-data scripts, came after that | Ubuntu | 5.4 s, not before SSH | it still sends them, in the background |
| LLMNR: `systemd-resolved` asks the local network for names without a dot. cloud-init looks up two of those while it searches for the metadata service | Debian | 5 s | off, as on Ubuntu ([config.sh](../distros/debian/config.sh)) |
| IPv6 duplicate address detection, before `systemd-networkd` calls the network up | all | 1.1 to 2 s | off for `en*` interfaces |
| `dhcpcd`, which cloud-init uses to reach the metadata service, waits a random time before its first request | all | 0 to 2 s | off |
| `ldconfig` and the journal's message catalog, which the build had already done | all | 0.2 s, first boot only | done at build time (`finalize_cleanup` in [lib/finalize.sh](../lib/finalize.sh)) |

Measured on c7a.medium (1 vCPU) by changing one setting at a time on a running instance and rebooting it, two reboots per
setting. Seconds in userspace, medians:

| Changed | 24.04: SSH / user-data done | 26.04 | Debian 13 |
|---|---|---|---|
| nothing | 5.7 / 11.5 | 3.9 / 9.5 | 12.1 / 12.2 |
| host keys in the background | 5.1 / 5.9 | 4.7 / 6.1 | |
| no LLMNR | | | 5.5 / 5.6 |
| no DHCP delay | 4.3 / 10.0 | 3.8 / 9.4 | 10.1 / 10.3 |
| no duplicate address detection | 3.7 / 9.4 | 5.1 / 10.6 | 12.0 / 12.1 |
| all of them (8 reboots) | 2.7 / 3.5 | 3.9 / 4.4 | 3.0 / 3.1 |

With only two reboots each and a random delay of up to 2 s in most rows, look at the last row and not at small differences.

## What this changes for you

- **The host keys may reach EC2 Instance Connect a moment after the boot has finished.** Nothing in the image waits for them.
- **LLMNR names don't resolve on Debian.** A VPC doesn't carry the multicast it needs. To turn it on, delete
  `/etc/systemd/resolved.conf.d/60-sal-ami.conf`.
- **No duplicate address detection on interfaces named `en*`.** AWS assigns the addresses in a VPC, so there are no duplicates to
  find. If you make up IPv6 addresses yourself on such an interface, a duplicate goes unnoticed. Bridges, containers and VPNs keep the
  kernel's default. To turn it on, delete `/etc/sysctl.d/60-sal-ami.conf`.
- **`/etc/dhcpcd.conf` differs from the package's** by the line `nodelay`: there is no other place to set it. If an update changes that
  file too, `dpkg` asks which one to keep. Either is fine.

## Network interfaces attached while the instance runs

cloud-init configures those through a udev rule and a socket. At boot, udev announces the interfaces that were there
already. If the socket was open by then, cloud-init took the primary interface for a new one and ran `netplan apply` every
5 s for half a minute, which also drops and renews its DHCP lease. The 26.04 image did that whenever the random DHCP delay was
short; without the delay it would on most reboots. So the socket now opens when udev has handled
those events. Interfaces attached later are configured as before.

## What is left

About 1 s before cloud-init starts, for udev and for Python to start next to it on one vCPU, and then cloud-init itself.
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
