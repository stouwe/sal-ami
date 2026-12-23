# Benchmarks: sal-ami against the official Ubuntu and Debian AMIs

Measured on 2026-12-23 in eu-north-1 with [tests/ec2-bench.sh](../tests/ec2-bench.sh). Medians of 5 launches per
image (Debian: see the label), with warm snapshots and `unlimited` CPU credits. Ranges, definitions and
caveats are below. SSH ready and Boot finished count from the launch request.

**The nano rows are not from a released image**: they were measured on candidate images of pull request #23, which is
not merged. `main` does not build nano.

x86_64, t3.micro:

| Image | SSH ready, s | Boot finished, s | Reboot to SSH, s | First-boot CPU, s | Memory used, MiB | Root used, MiB | Packages | Minimum volume, GiB |
|---|---|---|---|---|---|---|---|---|
| sal-ami 24.04 | 14.2 | 19.4 | 10.9 | 7.9 | 179 | 335 | 224 | 1 |
| sal-ami nano 24.04 | 10.6 | 10.1 | 6.3 | 3.7 | 163 | 212 | 143 | 1 |
| Canonical minimal 24.04 | 20.2 | 20.4 | 17.7 | 17.3 | 260 | 1372 | 361 | 8 |
| Canonical server 24.04 | 21.3 | 23.2 | 19.4 | 22.6 | 315 | 2023 | 651 | 8 |
| sal-ami 26.04 | 13.4 | 17.8 | 11.1 | 8.1 | 186 | 369 | 238 | 1 |
| sal-ami nano 26.04 | 11.7 | 10.9 | 8.0 | 4.1 | 183 | 229 | 143 | 1 |
| Canonical minimal 26.04 | 17.5 | 22.3 | 18.7 | 19.9 | 272 | 1305 | 361 | 8 |
| Canonical server 26.04 | 20.5 | 23.8 | 21.4 | 25.0 | 318 | 2035 | 673 | 8 |
| sal-ami Debian 13 (4 runs) | 19.6 | 19.0 | 17.0 | 6.4 | 197 | 306 | 218 | 1 |
| Debian official 13 | 23.5 | 22.6 | 23.8 | 9.8 | 241 | 763 | 337 | 8 |

arm64, t4g.micro:

| Image | SSH ready, s | Boot finished, s | Reboot to SSH, s | First-boot CPU, s | Memory used, MiB | Root used, MiB | Packages | Minimum volume, GiB |
|---|---|---|---|---|---|---|---|---|
| sal-ami 24.04 | 17.0 | 21.7 | 10.6 | 8.8 | 157 | 370 | 223 | 1 |
| sal-ami nano 24.04 | 11.3 | 11.0 | 6.2 | 4.7 | 146 | 243 | 142 | 1 |
| Canonical minimal 24.04 | 18.1 | 22.5 | 17.1 | 19.3 | 223 | 1352 | 349 | 8 |
| Canonical server 24.04 | 21.8 | 24.4 | 18.7 | 22.1 | 275 | 2054 | 636 | 8 |
| sal-ami 26.04 | 14.9 | 19.6 | 10.0 | 7.3 | 169 | 401 | 237 | 1 |
| sal-ami nano 26.04 | 11.9 | 11.1 | 7.4 | 4.6 | 167 | 256 | 142 | 1 |
| Canonical minimal 26.04 | 16.4 | 21.4 | 17.6 | 18.0 | 265 | 1275 | 351 | 8 |
| Canonical server 26.04 | 18.6 | 22.2 | 20.1 | 21.4 | 370 | 2037 | 657 | 8 |
| sal-ami Debian 13 (3 runs) | 19.9 | 19.0 | 17.0 | 5.7 | 140 | 353 | 218 | 1 |
| Debian official 13 | 23.6 | 22.8 | 21.1 | 7.8 | 167 | 838 | 336 | 8 |

In short:
- **Size**: every sal-ami image has a 1 GiB minimum volume, every official one 8 GiB. The standard Ubuntu images use 335-401 MiB
  of it, nano 212-256, against 1275-1372 for Canonical minimal and 2023-2054 for server. Debian: 306 and 353 against
  763 and 838.
- **Time to SSH, x86_64**: the standard image is 6.0 s (24.04) and 4.0 s (26.04) faster than Canonical minimal, and
  7.1 s faster than server (both releases).
- **Time to SSH, arm64**: 24.04 is a tie with Canonical minimal (1.2 s apart, overlapping ranges) and 26.04 is 1.5 s faster, with
  ranges that just overlap. Against server the lead is 4.9 s and 3.7 s.
- **Boot finished**: 24.04 is practically level with Canonical minimal (1.0 s earlier on x86_64, 0.9 s on arm64, there with
  overlapping ranges). 26.04 is 4.4 s and 1.9 s earlier.
- **nano** is 1.7-5.7 s faster to SSH than the standard image and boots with about half the CPU time. It uses only 2-16 MiB
  less memory, with ranges that overlap or touch.
- **Debian** is 3.9 s (x86_64) and 3.8 s (arm64) faster to SSH than the official image, but slower than sal-ami's Ubuntu images.
- **First launches of an AMI are slower**, and there official images win some: see "Cold snapshots".

## What was measured

- **sal-ami Ubuntu**: the images promoted at about 04:18 UTC that day. `main` has since promoted rebuilds with the same
  content, so their ids differ from today's `latest`.
- **sal-ami nano**: candidates of pull request #23, from before two rounds of fixes to its first-boot agent. The fixes
  are functional and not expected to change the timing, but the fixed images were not measured. nano 26.04 ended every
  boot `degraded`: `systemd-repart.service` failed with "Can't fit requested partitions into available free space
  (1004K)", because the volume was exactly the size of the image. That is fixed too, by aligning the end of the partition.
- **sal-ami Debian**: candidates from before `curl` was added (about 7 MiB and 13 packages) and before a fix to GRUB's debconf settings.
  The images promoted since use 297 MiB (amd64) and 345 MiB (arm64) in CI's measurement, taken on the image
  before it boots; the numbers here are from running instances. The candidates were deleted when the pull request merged, late in the
  session, so there are 4 runs on x86_64 and 3 on arm64. The other 3 launches failed because the AMI was gone.
- **Official**: Canonical's `server` and `server-minimal` and Debian's `debian-13` AMIs, current that day.

## Method

- Every run launches a new On-Demand instance in the same subnet. Images are interleaved, 3 runs at a time. The gp3
  root volume has each AMI's own default size, which for all of them is also the minimum.
- Times start just before the `run-instances` call, on the clock of the machine running the script:
  - **Running**: the first `describe-instances` answer with state `running` (polled about once a second).
  - **Kernel start**: when the guest's uptime counter started. Between Running and this are firmware, GRUB and
    loading the kernel from the volume.
  - **sshd started**: when `ssh.service` became active.
  - **SSH ready**: the end of the first successful SSH login that ran a command. A new attempt starts every
    second, so the resolution is about 1 s. An attempt takes 1-2 s itself (AWS CLI start, Instance
    Connect Endpoint tunnel, SSH handshake); that is included, and the same for every image.
  - **Boot finished**: systemd has no startup jobs left. This can be before SSH ready, which includes the login.
- **Memory** is read 60 s after the boot has finished. Used is `MemTotal - MemAvailable`. It includes the SSH session that reads it.
- Then the guest reboots, and the same times are taken from the `systemctl reboot` call, up to a login on the new boot.
- **CPU busy** is summed over both vCPUs, up to the moment the script reads it, right after boot.
- The login key comes from user-data: cloud-config, or for nano a shell script. nano runs that script after sshd has
  started, so with an EC2 key pair, which it installs earlier, SSH ready could be sooner. The gap from sshd
  started to SSH ready is up to 1.5 s on nano (x86_64, 26.04).
- **Warm** means that each AMI had been launched at least 4 times in the same zone in the hour before.
- Values below are median (min-max). Differences of 1-2 s are within the noise.

## Detail

### First boot, seconds

x86_64:

| Image | Running | Kernel start | sshd started | SSH ready | Boot finished |
|---|---|---|---|---|---|
| sal-ami 24.04 | 5.6 (4.9-5.9) | 6.1 (5.7-6.4) | 13.8 (13.1-14.2) | 14.2 (13.5-14.9) | 19.4 (18.8-19.9) |
| sal-ami nano 24.04 | 5.6 (4.9-6.5) | 5.7 (5.5-6.0) | 9.3 (9.0-10.6) | 10.6 (10.1-11.0) | 10.1 (9.3-10.7) |
| Canonical minimal 24.04 | 5.1 (4.6-5.5) | 6.2 (6.1-6.5) | 19.5 (19.3-20.9) | 20.2 (20.0-21.6) | 20.4 (20.3-21.6) |
| Canonical server 24.04 | 5.7 (5.2-6.0) | 6.4 (6.1-6.6) | 17.9 (17.4-21.9) | 21.3 (20.3-24.3) | 23.2 (22.6-24.3) |
| sal-ami 26.04 | 5.2 (5.0-6.3) | 6.1 (6.0-6.3) | 12.4 (11.9-13.5) | 13.4 (13.0-14.1) | 17.8 (17.4-19.0) |
| sal-ami nano 26.04 | 5.7 (4.7-6.4) | 5.7 (5.5-6.0) | 10.2 (9.7-10.3) | 11.7 (11.3-12.1) | 10.9 (10.8-11.1) |
| Canonical minimal 26.04 | 5.1 (4.7-5.6) | 6.2 (6.1-6.7) | 16.4 (15.7-17.0) | 17.5 (16.7-18.1) | 22.3 (21.8-22.9) |
| Canonical server 26.04 | 5.3 (5.3-7.8) | 6.6 (6.2-9.0) | 17.0 (16.5-19.4) | 20.5 (18.4-22.7) | 23.8 (23.1-25.6) |
| sal-ami Debian 13 (4 runs) | 5.0 (4.7-5.8) | 5.8 (5.5-6.0) | 18.8 (18.3-19.1) | 19.6 (18.8-20.3) | 19.0 (18.5-19.4) |
| Debian official 13 | 5.1 (4.8-6.5) | 7.9 (7.8-8.3) | 22.3 (21.1-24.7) | 23.5 (22.2-26.2) | 22.6 (21.4-25.0) |

arm64:

| Image | Running | Kernel start | sshd started | SSH ready | Boot finished |
|---|---|---|---|---|---|
| sal-ami 24.04 | 5.3 (4.9-6.9) | 6.7 (6.6-7.7) | 16.6 (16.5-17.5) | 17.0 (16.9-17.9) | 21.7 (21.5-22.7) |
| sal-ami nano 24.04 | 5.2 (5.1-6.2) | 6.7 (6.4-6.9) | 10.9 (10.1-12.1) | 11.3 (10.5-12.6) | 11.0 (10.2-12.2) |
| Canonical minimal 24.04 | 6.0 (5.0-6.4) | 7.1 (6.7-7.2) | 17.4 (15.3-20.6) | 18.1 (16.0-21.3) | 22.5 (20.8-23.2) |
| Canonical server 24.04 | 5.8 (5.4-6.3) | 7.0 (6.6-7.3) | 18.8 (16.4-19.7) | 21.8 (19.5-22.3) | 24.4 (21.7-25.1) |
| sal-ami 26.04 | 5.4 (5.0-6.3) | 7.2 (6.7-7.6) | 14.1 (13.1-14.9) | 14.9 (14.0-15.3) | 19.6 (18.5-20.3) |
| sal-ami nano 26.04 | 5.4 (4.9-7.0) | 6.8 (6.3-7.7) | 11.2 (10.6-12.6) | 11.9 (10.9-13.1) | 11.1 (10.6-12.7) |
| Canonical minimal 26.04 | 5.7 (5.3-6.9) | 7.1 (6.8-7.7) | 15.4 (14.3-16.7) | 16.4 (15.2-17.6) | 21.4 (20.8-26.9) |
| Canonical server 26.04 | 5.6 (5.0-6.3) | 6.7 (6.6-7.5) | 15.8 (14.9-16.2) | 18.6 (17.8-18.9) | 22.2 (21.5-29.6) |
| sal-ami Debian 13 (3 runs) | 5.1 (4.9-6.5) | 6.7 (6.6-6.7) | 18.8 (18.7-19.7) | 19.9 (19.5-20.9) | 19.0 (18.9-19.9) |
| Debian official 13 | 5.3 (5.0-6.4) | 7.9 (7.5-8.2) | 22.5 (22.1-23.4) | 23.6 (23.1-24.2) | 22.8 (22.3-23.7) |

### Inside the guest, first boot, seconds

x86_64:

| Image | Kernel | Userspace | cloud-init total | CPU busy |
|---|---|---|---|---|
| sal-ami 24.04 | 0.9 (0.9-1.0) | 12.4 (11.8-12.8) | 2.9 (2.5-3.8) | 7.9 (7.6-8.2) |
| sal-ami nano 24.04 | 1.0 (1.0-1.2) | 3.2 (2.6-4.1) | - | 3.7 (3.3-5.7) |
| Canonical minimal 24.04 | 1.0 (1.0-1.0) | 13.2 (13.0-14.5) | 2.8 (2.3-3.5) | 17.3 (15.9-17.8) |
| Canonical server 24.04 | 1.0 (1.0-1.3) | 15.6 (15.2-16.4) | 3.5 (3.1-3.9) | 22.6 (22.0-26.0) |
| sal-ami 26.04 | 1.0 (0.9-1.1) | 10.6 (10.4-11.8) | 3.9 (2.1-4.9) | 8.1 (7.8-8.3) |
| sal-ami nano 26.04 | 1.1 (0.9-1.1) | 4.2 (3.7-4.3) | - | 4.1 (4.0-4.3) |
| Canonical minimal 26.04 | 1.1 (1.1-1.3) | 14.9 (14.4-15.1) | 3.4 (2.8-4.4) | 19.9 (18.8-20.2) |
| Canonical server 26.04 | 1.1 (1.0-1.1) | 16.1 (15.6-16.3) | 4.7 (3.8-5.1) | 25.0 (23.8-27.0) |
| sal-ami Debian 13 (4 runs) | 1.0 (0.9-1.0) | 12.1 (11.6-12.9) | 7.7 (7.1-8.7) | 6.4 (6.1-6.5) |
| Debian official 13 | 2.0 (2.0-2.2) | 12.8 (11.6-15.1) | 8.0 (7.1-9.4) | 9.8 (9.6-11.2) |

arm64:

| Image | Kernel | Userspace | cloud-init total | CPU busy |
|---|---|---|---|---|
| sal-ami 24.04 | 0.8 (0.7-0.9) | 14.0 (13.6-14.2) | 4.4 (4.1-4.9) | 8.8 (8.5-9.6) |
| sal-ami nano 24.04 | 0.4 (0.3-0.5) | 3.6 (3.2-5.1) | - | 4.7 (4.2-6.2) |
| Canonical minimal 24.04 | 0.3 (0.3-0.3) | 15.1 (13.4-16.0) | 4.8 (2.9-5.6) | 19.3 (16.4-21.3) |
| Canonical server 24.04 | 0.3 (0.2-0.4) | 16.8 (14.4-17.9) | 5.5 (2.9-6.2) | 22.1 (19.7-23.5) |
| sal-ami 26.04 | 0.8 (0.7-0.9) | 11.2 (10.7-12.3) | 3.3 (2.9-4.6) | 7.3 (7.0-8.6) |
| sal-ami nano 26.04 | 0.4 (0.3-0.4) | 4.0 (3.8-4.7) | - | 4.6 (3.9-4.9) |
| Canonical minimal 26.04 | 0.4 (0.3-0.4) | 13.8 (13.6-19.5) | 4.2 (3.2-5.8) | 18.0 (17.2-19.4) |
| Canonical server 26.04 | 0.3 (0.3-0.3) | 15.2 (14.6-21.9) | 4.2 (3.8-5.3) | 21.4 (20.9-23.4) |
| sal-ami Debian 13 (3 runs) | 1.0 (1.0-1.1) | 11.2 (11.1-12.3) | 7.8 (7.4-8.1) | 5.7 (5.3-6.8) |
| Debian official 13 | 1.3 (1.3-1.3) | 13.5 (13.0-14.9) | 9.7 (9.1-10.9) | 7.8 (7.5-8.2) |

### Reboot, seconds

x86_64:

| Image | Kernel start | SSH ready | Boot finished | Userspace |
|---|---|---|---|---|
| sal-ami 24.04 | 3.5 (3.3-3.9) | 10.9 (9.4-11.2) | 15.6 (14.6-16.3) | 11.0 (10.3-12.0) |
| sal-ami nano 24.04 | 3.3 (3.1-3.5) | 6.3 (6.2-6.9) | 7.3 (6.7-7.7) | 2.9 (2.4-3.2) |
| Canonical minimal 24.04 | 11.1 (10.7-11.5) | 17.7 (17.0-18.7) | 22.4 (21.8-23.4) | 10.3 (10.0-11.6) |
| Canonical server 24.04 | 11.5 (11.1-12.2) | 19.4 (18.9-20.9) | 23.8 (23.2-25.2) | 11.4 (11.0-12.7) |
| sal-ami 26.04 | 3.9 (3.7-4.6) | 11.1 (9.9-11.4) | 15.7 (14.2-16.1) | 10.6 (9.5-10.9) |
| sal-ami nano 26.04 | 3.5 (3.4-3.7) | 8.0 (7.9-8.3) | 8.7 (8.3-9.0) | 4.2 (3.8-4.4) |
| Canonical minimal 26.04 | 10.9 (10.6-11.1) | 18.7 (17.8-19.3) | 23.2 (22.4-24.1) | 11.2 (10.6-11.9) |
| Canonical server 26.04 | 11.4 (11.3-11.6) | 21.4 (20.7-21.5) | 26.3 (25.5-26.4) | 14.0 (13.1-14.1) |
| sal-ami Debian 13 (4 runs) | 3.8 (3.7-4.2) | 17.0 (15.0-17.8) | 16.3 (14.8-16.7) | 11.5 (10.3-11.6) |
| Debian official 13 | 8.3 (8.2-8.9) | 23.8 (23.3-24.1) | 22.6 (22.3-23.3) | 12.2 (11.4-13.0) |

arm64:

| Image | Kernel start | SSH ready | Boot finished | Userspace |
|---|---|---|---|---|
| sal-ami 24.04 | 4.2 (4.0-4.6) | 10.6 (9.8-11.7) | 15.5 (14.7-17.0) | 10.9 (10.0-12.1) |
| sal-ami nano 24.04 | 3.9 (3.6-4.4) | 6.2 (6.1-6.9) | 6.9 (6.4-7.3) | 2.7 (2.3-3.3) |
| Canonical minimal 24.04 | 11.2 (11.0-11.4) | 17.1 (16.8-17.7) | 21.9 (21.5-22.4) | 10.2 (10.0-11.2) |
| Canonical server 24.04 | 11.8 (11.5-11.8) | 18.7 (18.4-19.3) | 23.2 (22.7-23.8) | 11.1 (11.0-11.8) |
| sal-ami 26.04 | 4.4 (4.3-4.6) | 10.0 (9.2-10.5) | 14.3 (14.1-15.2) | 9.1 (8.9-9.9) |
| sal-ami nano 26.04 | 4.1 (4.0-4.6) | 7.4 (7.2-8.2) | 8.1 (7.5-8.6) | 3.5 (3.3-4.4) |
| Canonical minimal 26.04 | 11.1 (11.0-11.4) | 17.6 (17.0-18.5) | 22.2 (21.7-23.0) | 10.6 (10.4-11.6) |
| Canonical server 26.04 | 12.0 (11.9-12.2) | 20.1 (19.6-20.8) | 24.7 (24.4-25.4) | 12.5 (12.1-13.1) |
| sal-ami Debian 13 (3 runs) | 4.1 (3.9-4.1) | 17.0 (16.5-17.1) | 15.8 (15.4-16.7) | 11.1 (10.4-11.8) |
| Debian official 13 | 7.3 (7.0-7.5) | 21.1 (19.1-22.3) | 20.2 (18.4-21.6) | 11.8 (9.9-12.9) |

SSH is back after 10.0-11.1 s on the standard images and 6.2-8.0 s on nano, against 17.1-21.4 s on Canonical's. Most of the
difference is before the new kernel starts: 3.3-4.4 s against 10.9-12.0 s. That is shutdown, firmware or GRUB; which one
was not investigated.

### Memory and size, MiB

x86_64:

| Image | Memory used | Memory available | Memory total | Root used | Root fs | Snaps | Read during boot | Full snapshot |
|---|---|---|---|---|---|---|---|---|
| sal-ami 24.04 | 179 (176-184) | 730 (725-733) | 909 | 335 | 973 | 0 | 94 | 1024 |
| sal-ami nano 24.04 | 163 (156-176) | 746 (733-753) | 909 | 212 | 973 | 0 | 49 | 1024 |
| Canonical minimal 24.04 | 260 (259-273) | 649 (636-651) | 909 | 1372 | 6870 | 3 | 163 | 8192 |
| Canonical server 24.04 | 315 (308-317) | 594 (593-601) | 909 | 2023 | 6870 | 3 | 287 | 8192 |
| sal-ami 26.04 | 186 (183-189) | 723 (719-726) | 909 | 369 | 973 | 0 | 109 | 1024 |
| sal-ami nano 26.04 | 183 (178-186) | 726 (723-731) | 909 | 229 | 973 | 0 | 57 | 1024 |
| Canonical minimal 26.04 | 272 (271-274) | 636 (635-638) | 909 | 1305 | 6769 | 3 | 186 | 8192 |
| Canonical server 26.04 | 318 (309-322) | 590 (587-600) | 909 | 2035 | 6769 | 3 | 268 | 8192 |
| sal-ami Debian 13 (4 runs) | 197 (193-213) | 724 (707-727) | 920 | 306 | 973 | 0 | 81 | 1024 |
| Debian official 13 | 241 (234-247) | 699 (692-705) | 940 | 763 | 7837 | 0 | 111 | 8192 |

arm64:

| Image | Memory used | Memory available | Memory total | Root used | Root fs | Snaps | Read during boot | Full snapshot |
|---|---|---|---|---|---|---|---|---|
| sal-ami 24.04 | 157 (150-158) | 747 (746-754) | 904 | 370 | 973 | 0 | 99 | 1024 |
| sal-ami nano 24.04 | 146 (142-151) | 758 (753-762) | 904 | 243 | 973 | 0 | 54 | 1024 |
| Canonical minimal 24.04 | 223 (216-226) | 681 (678-688) | 904 | 1352 | 6870 | 3 | 154 | 8192 |
| Canonical server 24.04 | 275 (272-277) | 629 (627-632) | 904 | 2054 | 6870 | 3 | 272 | 8192 |
| sal-ami 26.04 | 169 (159-174) | 735 (729-745) | 904 | 401 | 973 | 0 | 114 | 1024 |
| sal-ami nano 26.04 | 167 (161-170) | 736 (734-742) | 904 | 256 | 973 | 0 | 61 | 1024 |
| Canonical minimal 26.04 | 265 (262-277) | 638 (627-642) | 904 | 1275 | 6870 | 3 | 184 | 8192 |
| Canonical server 26.04 | 370 (359-378) | 534 (526-545) | 904 | 2037 | 6870 | 3 | 248 | 8192 |
| sal-ami Debian 13 (3 runs) | 140 (139-144) | 788 (784-789) | 928 | 353 | 973 | 0 | 86 | 1024 |
| Debian official 13 | 167 (161-173) | 761 (755-767) | 928 | 838 | 7837 | 0 | 116 | 8192 |

- Debian's official x86_64 image has 20 MiB more memory in total than sal-ami's; the reason was not investigated.
- Snaps are not in the package counts.
- Every sal-ami snapshot stores all 1024 MiB, also the empty blocks. For the official AMIs EC2 reports the full
  volume size too, but EBS refuses to list the blocks of public snapshots, so that is not verified.

### Where the boot time goes

- `ec2-instance-connect-harvest-hostkeys.service` takes 5.2-5.4 s on every boot of sal-ami's standard Ubuntu images and
  5.7-7.3 s on Canonical's (medians per image and boot, from `systemd-analyze blame`). It finishes after SSH is up, and
  accounts for most of the gap between SSH ready and Boot finished on sal-ami. nano and both Debian images don't have it.
- On both Debian images `cloud-init-local.service` takes 6.6-8.3 s, against 1.0-2.9 s on sal-ami's
  standard Ubuntu images, and SSH waits for it. That accounts for most of the time sal-ami's Debian image is slower. The cause was not investigated.

## Cold snapshots

A new volume loads its blocks from the snapshot on first use, and that gets faster after the first launches of an
AMI. An earlier session that day launched every image 4 times. One launch each, in seconds, next to the warm medians:

x86_64:

| Image | Kernel start, launch 1 | 2 | 3 | 4 | warm median | SSH ready, launch 1 | 2 | 3 | 4 | warm median |
|---|---|---|---|---|---|---|---|---|---|---|
| sal-ami 24.04 | 8.1 | 7.5 | 6.9 | 6.8 | 6.1 | 15.8 | 18.0 | 15.0 | 16.9 | 14.2 |
| sal-ami nano 24.04 | 6.3 | 6.4 | 6.2 | 5.9 | 5.7 | 11.0 | 10.6 | 10.5 | 13.3 | 10.6 |
| Canonical minimal 24.04 | 6.5 | 6.6 | 7.3 | 7.0 | 6.2 | 22.8 | 22.1 | 22.5 | 21.1 | 20.2 |
| Canonical server 24.04 | 6.7 | 6.7 | 6.5 | 6.7 | 6.4 | 21.1 | 21.9 | 23.9 | 21.8 | 21.3 |
| sal-ami 26.04 | 8.7 | 7.2 | 6.6 | 6.6 | 6.1 | 15.5 | 14.4 | 16.0 | 13.2 | 13.4 |
| sal-ami nano 26.04 | 7.9 | 6.4 | 6.2 | 6.0 | 5.7 | 13.6 | 11.8 | 12.4 | 10.8 | 11.7 |
| Canonical minimal 26.04 | 8.0 | 7.0 | 6.9 | 6.5 | 6.2 | 22.1 | 20.3 | 18.6 | 18.5 | 17.5 |
| Canonical server 26.04 | 6.6 | 7.3 | 6.4 | 6.5 | 6.6 | 20.5 | 22.2 | 21.2 | 20.7 | 20.5 |
| sal-ami Debian 13 | 7.9 | 6.7 | 7.2 | 6.5 | 5.8 | 25.9 | 20.3 | 20.4 | 20.5 | 19.6 |
| Debian official 13 | 8.2 | 8.1 | 8.6 | 7.9 | 7.9 | 24.4 | 25.4 | 24.5 | 26.8 | 23.5 |

arm64:

| Image | Kernel start, launch 1 | 2 | 3 | 4 | warm median | SSH ready, launch 1 | 2 | 3 | 4 | warm median |
|---|---|---|---|---|---|---|---|---|---|---|
| sal-ami 24.04 | 10.9 | 8.9 | 8.1 | 7.2 | 6.7 | 21.3 | 18.1 | 17.3 | 17.7 | 17.0 |
| sal-ami nano 24.04 | 7.7 | 7.5 | 10.9 | 6.8 | 6.7 | 12.6 | 14.1 | 16.9 | 11.0 | 11.3 |
| Canonical minimal 24.04 | 7.5 | 7.4 | 7.7 | 7.2 | 7.1 | 22.2 | 19.6 | 18.8 | 15.9 | 18.1 |
| Canonical server 24.04 | 6.8 | 7.8 | 8.7 | 7.4 | 7.0 | 20.2 | 22.7 | 20.5 | 74.4 | 21.8 |
| sal-ami 26.04 | 11.2 | 9.2 | 8.0 | 7.6 | 7.2 | 18.2 | 14.5 | 14.7 | 14.6 | 14.9 |
| sal-ami nano 26.04 | 10.4 | 8.1 | 7.4 | 7.2 | 6.8 | 15.6 | 13.1 | 13.2 | 12.4 | 11.9 |
| Canonical minimal 26.04 | 7.7 | 7.6 | 7.4 | 7.0 | 7.1 | 21.6 | 18.3 | 17.5 | 17.2 | 16.4 |
| Canonical server 26.04 | 7.1 | 7.1 | 7.1 | 7.0 | 6.7 | 18.7 | 20.4 | 18.6 | 18.5 | 18.6 |
| sal-ami Debian 13 | 10.4 | 8.9 | 7.7 | 6.6 | 6.7 | 25.5 | 22.9 | 25.2 | 20.4 | 19.9 |
| Debian official 13 | 8.3 | 8.6 | 8.2 | 8.4 | 7.9 | 23.5 | 23.7 | 22.5 | 23.6 | 23.6 |

Launch 1 was the first launch in this zone for four images: arm64 sal-ami 24.04, 26.04, nano 26.04 and Debian. CI had
launched those once in another zone. The x86_64 sal-ami images had been launched once in this zone by CI, and
nano 24.04 (both architectures) by a separate test minutes before, so their launch 1 may be flattered. How often
others launched the official AMIs is unknown.

In launch 1, official images were ahead of or level with sal-ami in these cases:
- arm64 24.04: Canonical server 20.2 s, sal-ami 21.3 s.
- arm64 26.04: Canonical server 18.7 s, sal-ami 18.2 s, a tie.
- Debian: official 24.4 s (x86_64) and 23.5 s (arm64), sal-ami 25.9 s and 25.5 s.

These are single launches. How long a snapshot stays warm was not measured. The 74.4 s of Canonical server 24.04 on arm64 is
`cloud-init-local.service` running for 55 s, without CPU steal; it happened once.

## CPU credits

With `unlimited` credits, AWS's default for these types, no run had more than 0.8 s of CPU steal. With `standard` credits T3 and T4g
[start without any](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/burstable-performance-instances-standard-mode-concepts.html),
and some boots are throttled. An earlier session on t3.nano and t4g.nano with `standard` credits, as in the EC2
smoke test, rebooted sal-ami's previous Ubuntu images 20 times:

| Reboots | Count | SSH ready | CPU busy | CPU steal |
|---|---|---|---|---|
| Steal under 10 s | 10 | 11.3 (10.3-13.3) | 6.6 (5.6-7.3) | 0.0 (0.0-10.0) |
| Steal over 40 s | 10 | 88.5 (25.7-105.8) | 7.0 (6.0-7.7) | 106.9 (43.3-167.0) |

The slow reboots used about the same CPU time but were held back. So reboots of a minute or more in the smoke test
point to CPU credits, not to the image.

## What the numbers don't show

- Anything after boot: performance, `apt` run times, or what the packages sal-ami leaves out are worth.
- Memory use under load, or after more than a minute.
- Other regions, zones, instance types and times of day.
- The effect of measuring: the SSH attempts (up to 5 open at a time) add some load to every boot.

## Reproduce

Needs AWS credentials, `jq` and the network of the [EC2 smoke test](pipeline.md#ec2-smoke-test-ci). Results go to
`out/bench/` (or `BENCH_OUT`). 100 runs take about an hour and cost a few cents.

    export AWS_REGION=eu-north-1 SUBNET_IDS=subnet-x SECURITY_GROUP_IDS=sg-x INSTANCE_CONNECT_ENDPOINT_ID=eice-x
    c=/aws/service/canonical/ubuntu h=hvm/ebs-gp3/ami-id images=()
    for arch in amd64 arm64; do
      for v in 24.04:noble 26.04:resolute; do
        images+=("sal-ami-${v%:*},/sal-ami/ubuntu/${v#*:}/$arch/latest"
                 "canonical-minimal-${v%:*},$c/server-minimal/${v%:*}/stable/current/$arch/$h"
                 "canonical-server-${v%:*},$c/server/${v%:*}/stable/current/$arch/$h")
      done
      images+=("sal-ami-debian-13,/sal-ami/debian/trixie/$arch/latest,admin"
               "debian-official-13,/aws/service/debian/release/13/latest/$arch,admin")
    done
    RUNS=4 REBOOT=0 MEMORY_AFTER=0 tests/ec2-bench.sh "${images[@]}"   # cold, and warms the snapshots
    RUNS=5 tests/ec2-bench.sh "${images[@]}"                           # the numbers above

For a nano image, pass its AMI id as `<label>,<ami-id>,ubuntu,script`.

Images measured:

- x86_64 sal-ami 24.04: `sal-ami-ubuntu-noble-amd64-20261223-040625-ed7642d5a7ff`
- x86_64 sal-ami nano 24.04: `sal-ami-ubuntu-nano-noble-amd64-20261223-031520-b24a3a734594`
- x86_64 Canonical minimal 24.04: `ubuntu-minimal/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-minimal-20261218`
- x86_64 Canonical server 24.04: `ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-20261218`
- x86_64 sal-ami 26.04: `sal-ami-ubuntu-resolute-amd64-20261223-040616-e110ae9fa061`
- x86_64 sal-ami nano 26.04: `sal-ami-ubuntu-nano-resolute-amd64-20261223-031529-fe403d4d74c9`
- x86_64 Canonical minimal 26.04: `ubuntu-minimal/images/hvm-ssd-gp3/ubuntu-resolute-26.04-amd64-minimal-20261210`
- x86_64 Canonical server 26.04: `ubuntu/images/hvm-ssd-gp3/ubuntu-resolute-26.04-amd64-server-20261218`
- x86_64 sal-ami Debian 13: `sal-ami-debian-trixie-amd64-20261223-034419-a3deebf32987`
- x86_64 Debian official 13: `debian-13-amd64-20261217-2695`
- arm64 sal-ami 24.04: `sal-ami-ubuntu-noble-arm64-20261223-040618-02d9a08f8506`
- arm64 sal-ami nano 24.04: `sal-ami-ubuntu-nano-noble-arm64-20261223-031514-893c0353ee6c`
- arm64 Canonical minimal 24.04: `ubuntu-minimal/images/hvm-ssd-gp3/ubuntu-noble-24.04-arm64-minimal-20261218`
- arm64 Canonical server 24.04: `ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-arm64-server-20261218`
- arm64 sal-ami 26.04: `sal-ami-ubuntu-resolute-arm64-20261223-040624-7332955b1eec`
- arm64 sal-ami nano 26.04: `sal-ami-ubuntu-nano-resolute-arm64-20261223-031517-27429f71001c`
- arm64 Canonical minimal 26.04: `ubuntu-minimal/images/hvm-ssd-gp3/ubuntu-resolute-26.04-arm64-minimal-20261210`
- arm64 Canonical server 26.04: `ubuntu/images/hvm-ssd-gp3/ubuntu-resolute-26.04-arm64-server-20261218`
- arm64 sal-ami Debian 13: `sal-ami-debian-trixie-arm64-20261223-034443-48b677d9ea7c`
- arm64 Debian official 13: `debian-13-arm64-20261217-2695`
