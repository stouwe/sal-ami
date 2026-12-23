# Benchmarks: sal-ami against Canonical's Ubuntu AMIs

Measured on 2026-12-23 in eu-north-1 (one AZ) with [tests/ec2-bench.sh](../tests/ec2-bench.sh), on sal-ami's
promoted images and Canonical's current `server` and `server-minimal` AMIs at that moment.

## Method

- Every run launches a new On-Demand instance (t3.micro for x86_64, t4g.micro for arm64), 5 per image, in the
  same subnet. Images are interleaved, 3 runs at a time. The gp3 root volume has each AMI's own default size.
- CPU credits are `unlimited`, AWS's default for these types. With `standard` credits boots are throttled at
  random (see "CPU credits"), so those numbers are only a note.
- Times start just before the `run-instances` call, on the clock of the machine running the script:
  - **Running**: the first `describe-instances` answer with state `running` (polled about once a second).
  - **Kernel start**: when the guest's uptime counter started. Between Running and this are firmware, GRUB and
    loading the kernel from the volume.
  - **SSH ready**: the end of the first successful SSH login that ran a command. A new attempt starts every
    second, so the resolution is about 1 s. An attempt takes 1-2 s itself (AWS CLI start, Instance
    Connect Endpoint tunnel, SSH handshake); that is included, and the same for every image.
  - **Boot finished**: systemd has no startup jobs left, which includes cloud-init.
- Then the guest reboots once, and the same times are taken from the `systemctl reboot` call. SSH ready then means
  a login on the new boot (a different boot id).
- The guest numbers come from systemd's timestamps (what `systemd-analyze time` prints), `cloud-init analyze
  show` and `/proc/stat`. None of these images uses an initrd, and none reports firmware or loader times.
  CPU busy and steal are summed over both vCPUs, up to the moment the script reads them, right after boot.
- All values are median (min-max) in seconds over 5 runs, unless noted. Differences of 1-2 s are within the noise.
- All AMIs had been launched several times in the hour before, so their snapshots were warm (see "Cold snapshots").

## x86_64, t3.micro

First boot:

| Image | Running | Kernel start | SSH ready | Boot finished |
|---|---|---|---|---|
| sal-ami-24.04 | 5.5 (4.9-6.2) | 6.7 (6.6-7.1) | 15.3 (14.7-15.9) | 20.6 (19.2-20.8) |
| canonical-minimal-24.04 | 5.2 (4.7-6.1) | 6.3 (6.2-6.6) | 20.4 (17.4-22.0) | 22.2 (20.6-22.8) |
| canonical-server-24.04 | 5.2 (5.1-6.4) | 6.4 (5.9-7.0) | 20.7 (20.3-22.5) | 22.8 (22.2-24.2) |
| sal-ami-26.04 | 5.4 (5.0-10.9) | 6.7 (6.5-12.7) | 15.1 (12.9-18.9) | 19.7 (17.7-24.0) |
| canonical-minimal-26.04 | 5.3 (4.8-5.7) | 6.2 (6.0-7.0) | 17.5 (16.9-18.2) | 22.3 (21.6-23.2) |
| canonical-server-26.04 | 5.5 (4.7-5.9) | 6.4 (6.0-6.7) | 20.9 (20.5-21.4) | 24.0 (23.7-24.6) |

Reboot:

| Image | Kernel start | SSH ready | Boot finished | Userspace of the second boot |
|---|---|---|---|---|
| sal-ami-24.04 | 4.3 (4.1-4.4) | 11.5 (10.5-12.8) | 16.6 (15.5-17.3) | 11.2 (10.3-12.2) |
| canonical-minimal-24.04 | 10.7 (10.7-11.4) | 17.9 (16.8-19.6) | 22.7 (21.5-23.9) | 11.0 (9.7-11.5) |
| canonical-server-24.04 | 10.9 (10.7-11.0) | 19.4 (18.5-20.6) | 23.6 (22.6-24.9) | 11.6 (10.8-12.8) |
| sal-ami-26.04 | 4.5 (4.3-5.6) | 11.1 (10.0-12.0) | 16.0 (14.7-16.3) | 9.9 (9.3-11.0) |
| canonical-minimal-26.04 | 10.8 (10.6-10.9) | 18.1 (18.0-18.5) | 22.9 (22.6-57.1) | 11.1 (11.0-45.1) |
| canonical-server-26.04 | 11.1 (10.9-11.4) | 21.6 (20.4-22.4) | 26.0 (25.3-27.0) | 14.0 (13.5-14.6) |

Inside the guest, first boot:

| Image | Kernel | Userspace | cloud-init total | CPU busy | CPU steal |
|---|---|---|---|---|---|
| sal-ami-24.04 | 1.0 (0.9-1.0) | 12.5 (11.5-13.2) | 3.1 (2.5-4.0) | 8.0 (7.7-8.7) | 0.0 (0.0-0.0) |
| canonical-minimal-24.04 | 1.0 (1.0-1.0) | 15.0 (13.4-15.5) | 3.9 (3.1-4.5) | 16.9 (16.2-22.4) | 0.0 (0.0-0.6) |
| canonical-server-24.04 | 1.0 (1.0-1.0) | 15.4 (15.1-16.5) | 3.5 (3.2-3.9) | 23.1 (21.4-24.5) | 0.0 (0.0-0.2) |
| sal-ami-26.04 | 1.0 (1.0-1.1) | 11.1 (10.0-11.9) | 3.7 (2.7-5.0) | 8.1 (7.7-8.1) | 0.0 (0.0-0.0) |
| canonical-minimal-26.04 | 1.2 (1.1-1.2) | 14.9 (14.3-15.0) | 4.1 (3.0-4.8) | 20.1 (19.4-20.8) | 0.0 (0.0-0.1) |
| canonical-server-26.04 | 1.1 (1.1-1.1) | 16.5 (16.4-17.2) | 4.4 (3.5-4.4) | 26.7 (25.0-27.6) | 0.0 (0.0-1.7) |

Size (medians):

| Image | Volume = minimum, GiB | Root used, MiB | Root fs, MiB | Packages | Snaps | Read during boot, MiB | Full snapshot, MiB |
|---|---|---|---|---|---|---|---|
| sal-ami-24.04 | 1 | 482 | 973 | 224 | 0 | 98 | 1024 |
| canonical-minimal-24.04 | 8 | 1372 | 6870 | 361 | 3 | 163 | 8192 |
| canonical-server-24.04 | 8 | 2023 | 6870 | 651 | 3 | 287 | 8192 |
| sal-ami-26.04 | 1 | 540 | 973 | 238 | 0 | 115 | 1024 |
| canonical-minimal-26.04 | 8 | 1305 | 6769 | 361 | 3 | 187 | 8192 |
| canonical-server-26.04 | 8 | 2035 | 6769 | 673 | 3 | 270 | 8192 |

## arm64, t4g.micro

First boot:

| Image | Running | Kernel start | SSH ready | Boot finished |
|---|---|---|---|---|
| sal-ami-24.04 | 5.6 (5.1-6.0) | 7.7 (7.3-7.9) | 17.2 (17.0-21.2) | 22.3 (21.9-25.8) |
| canonical-minimal-24.04 | 5.7 (5.0-6.6) | 7.2 (6.4-8.1) | 17.6 (15.6-20.7) | 21.2 (20.3-22.3) |
| canonical-server-24.04 | 5.3 (5.1-6.0) | 7.0 (6.9-7.3) | 21.3 (19.2-23.4) | 23.2 (21.9-24.9) |
| sal-ami-26.04 | 5.3 (4.8-5.6) | 7.7 (7.5-8.3) | 14.1 (13.8-15.5) | 19.1 (18.9-19.6) |
| canonical-minimal-26.04 | 5.0 (4.8-6.6) | 6.8 (6.6-7.4) | 15.5 (15.4-17.1) | 21.7 (20.5-27.3) |
| canonical-server-26.04 | 5.3 (4.9-5.6) | 6.8 (6.4-6.9) | 17.9 (17.7-18.7) | 21.5 (21.1-22.0) |

Reboot:

| Image | Kernel start | SSH ready | Boot finished | Userspace of the second boot |
|---|---|---|---|---|
| sal-ami-24.04 | 5.1 (5.1-5.3) | 11.3 (11.1-13.2) | 16.5 (16.1-18.1) | 10.7 (10.3-12.2) |
| canonical-minimal-24.04 | 11.1 (11.0-11.1) | 17.0 (16.4-17.7) | 21.9 (20.9-22.6) | 10.5 (9.6-11.2) |
| canonical-server-24.04 | 11.2 (11.2-11.5) | 18.4 (17.5-19.4) | 22.7 (21.9-24.0) | 11.1 (10.5-12.5) |
| sal-ami-26.04 | 5.4 (5.0-6.2) | 11.9 (10.1-12.9) | 16.6 (15.1-17.5) | 10.4 (8.9-10.7) |
| canonical-minimal-26.04 | 11.0 (10.9-12.8) | 17.6 (16.7-19.9) | 22.4 (21.5-24.6) | 10.7 (10.3-11.5) |
| canonical-server-26.04 | 11.7 (11.4-12.1) | 20.0 (19.1-20.9) | 24.8 (23.3-25.9) | 12.8 (11.6-13.4) |

Inside the guest, first boot:

| Image | Kernel | Userspace | cloud-init total | CPU busy | CPU steal |
|---|---|---|---|---|---|
| sal-ami-24.04 | 0.8 (0.7-0.8) | 13.8 (13.2-17.4) | 4.3 (4.1-7.5) | 8.2 (8.2-12.8) | 0.0 (0.0-0.1) |
| canonical-minimal-24.04 | 0.3 (0.2-0.3) | 14.2 (12.9-14.5) | 3.9 (3.3-4.1) | 17.8 (16.6-19.8) | 0.0 (0.0-0.0) |
| canonical-server-24.04 | 0.3 (0.2-0.3) | 15.8 (14.8-17.7) | 3.9 (3.2-6.6) | 22.3 (20.1-23.6) | 0.0 (0.0-0.2) |
| sal-ami-26.04 | 0.9 (0.9-0.9) | 10.5 (10.0-11.2) | 2.4 (2.2-3.4) | 7.9 (7.3-8.1) | 0.0 (0.0-0.1) |
| canonical-minimal-26.04 | 0.4 (0.4-0.5) | 14.6 (13.5-20.1) | 3.9 (3.0-5.9) | 18.9 (17.6-19.9) | 0.0 (0.0-0.1) |
| canonical-server-26.04 | 0.3 (0.3-0.3) | 14.4 (13.9-15.0) | 3.5 (3.2-5.0) | 20.6 (19.2-23.7) | 0.0 (0.0-0.0) |

Size (medians):

| Image | Volume = minimum, GiB | Root used, MiB | Root fs, MiB | Packages | Snaps | Read during boot, MiB | Full snapshot, MiB |
|---|---|---|---|---|---|---|---|
| sal-ami-24.04 | 1 | 547 | 973 | 223 | 0 | 102 | 1024 |
| canonical-minimal-24.04 | 8 | 1352 | 6870 | 349 | 3 | 154 | 8192 |
| canonical-server-24.04 | 8 | 2054 | 6870 | 636 | 3 | 272 | 8192 |
| sal-ami-26.04 | 1 | 595 | 973 | 237 | 0 | 119 | 1024 |
| canonical-minimal-26.04 | 8 | 1275 | 6870 | 351 | 3 | 184 | 8192 |
| canonical-server-26.04 | 8 | 2037 | 6870 | 657 | 3 | 247 | 8192 |

## Reading

Where sal-ami is better:
- **Size**: a 1 GiB volume instead of 8 GiB; 482-595 MiB used against 1275-1372 MiB (minimal) and 2023-2054 MiB
  (server); 223-238 packages against 349-361 and 636-673, and no snaps against 3 (not in the package count).
- **CPU used while booting**: about 8 CPU-seconds, against 17-20 (minimal) and 21-27 (server).
- **SSH ready on x86_64**: 15 s against 17.5-20 s (minimal) and 21 s (server). One sal-ami-26.04 run took 19 s,
  because EC2 itself needed 11 s to get the instance running.
- **Reboot**: SSH is back after 11-12 s against 17-22 s. Nearly all of that is before the new kernel starts (4-5 s
  against 11 s), so in shutdown, firmware or GRUB; which one was not investigated.

Where it isn't, or not clearly:
- **SSH ready on arm64**: 24.04 is no faster than canonical-minimal (17.2 s against 17.6 s, overlapping ranges);
  26.04 leads by about 1.5 s. Against the server images the lead is about 4 s.
- **Boot finished**: 2-3 s earlier than canonical-minimal on x86_64 and with 26.04 on arm64, but 1 s later with 24.04
  on arm64.
- **Kernel start on the first boot**: no gain; sal-ami is 0.5-1 s later than Canonical's images.
- **Cold snapshots**: the first launches are much slower, see below.
- **Full snapshot size**: 1024 MiB is the whole volume. The snapshot stores every block, also the empty ones, so
  it is about twice the size of its contents.

On every image `ec2-instance-connect-harvest-hostkeys.service` takes 5-7 s on each boot (`systemd-analyze blame`). It
runs after SSH is up, and is most of sal-ami's gap between SSH ready and Boot finished.

What the numbers don't show:
- Anything after boot: performance, memory use, `apt` run times, or what the packages sal-ami leaves out are worth.
- Other regions, AZs, instance types and times of day.
- The effect of measuring: the SSH attempts (up to 5 open at a time) add some load to every boot.
- How much of Canonical's 8 GiB snapshots is data. EC2 reports 8192 MiB as full size, the whole volume, and EBS
  refuses to list the blocks of public snapshots.

One reboot of canonical-minimal-26.04 took 57 s to finish, without CPU steal: `cloud-init-hotplugd.service` ran for
34 s. SSH was up after 18 s, as usual. It happened once in this session's 10 reboots of that release.

## Cold snapshots

A new volume loads its blocks from the snapshot on first use, and that got faster with almost every launch of the
same AMI. An earlier arm64 session began with the first launches of these AMIs in this benchmark. Seconds
until **kernel start**, per run, about 2.5 minutes apart:

| Image | Run 1 | Run 2 | Run 3 | Run 4 | Run 5 |
|---|---|---|---|---|---|
| sal-ami-24.04 | 19.2 | 12.6 | 10.4 | 9.0 | 7.7 |
| canonical-minimal-24.04 | 12.4 | 10.1 | 8.9 | 7.4 | 6.8 |
| canonical-server-24.04 | 7.0 | 6.9 | 7.3 | 6.9 | 6.5 |
| sal-ami-26.04 | 18.4 | 12.7 | 10.1 | 12.6 | 8.8 |
| canonical-minimal-26.04 | 13.0 | 9.8 | 8.7 | 7.8 | 6.9 |
| canonical-server-26.04 | 6.9 | 6.9 | 6.6 | 7.0 | 6.9 |

Only Canonical's server AMIs were fast from the first run, presumably because other customers launch them all the
time. The first launch of sal-ami-26.04 on x86_64 showed the same: 19.2 s, against 6.7 s when warm. So launching an
AMI for the first time in a while takes 10 s or more longer than the tables above, and sal-ami is then not
faster than Canonical's server AMIs (on arm64: 25-27 s to SSH in run 1, against 22-23 s). How long a snapshot stays warm was not measured.

## CPU credits

T3 and T4g instances with `standard` credits
[start with no credits](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/burstable-performance-instances-standard-mode-concepts.html).
Some launches ran at full speed anyway; others were held back for part of the boot, which shows as CPU steal. An
earlier session with `standard` credits, 5 runs per image, first boot only:

t3.micro:

| Image | SSH ready | Boot finished | CPU steal | Runs with steal > 5 s |
|---|---|---|---|---|
| sal-ami-24.04 | 15.2 (14.0-17.2) | 20.4 (18.9-22.0) | 0.1 (0.0-0.5) | 0/5 |
| canonical-minimal-24.04 | 21.4 (17.6-37.2) | 22.4 (20.2-61.7) | 0.1 (0.0-91.2) | 1/5 |
| canonical-server-24.04 | 20.3 (18.7-82.2) | 22.7 (21.6-114.0) | 0.0 (0.0-173.6) | 2/5 |
| sal-ami-26.04 | 14.1 (13.2-14.9) | 18.5 (18.4-19.2) | 0.0 (0.0-0.2) | 0/5 |
| canonical-minimal-26.04 | 19.7 (18.5-38.0) | 30.8 (24.8-53.4) | 1.5 (0.0-76.2) | 2/5 |
| canonical-server-26.04 | 21.9 (20.8-72.1) | 25.2 (24.1-92.4) | 0.0 (0.0-153.3) | 2/5 |

t4g.micro (this session had cold snapshots):

| Image | SSH ready | Boot finished | CPU steal | Runs with steal > 5 s |
|---|---|---|---|---|
| sal-ami-24.04 | 23.7 (16.8-29.0) | 28.8 (22.1-35.2) | 0.0 (0.0-20.6) | 1/5 |
| canonical-minimal-24.04 | 26.8 (17.4-72.1) | 31.2 (26.1-97.1) | 20.3 (0.0-148.7) | 4/5 |
| canonical-server-24.04 | 19.5 (18.6-23.2) | 24.0 (21.6-25.1) | 0.2 (0.0-6.7) | 1/5 |
| sal-ami-26.04 | 19.9 (16.8-24.9) | 24.5 (21.2-29.4) | 0.1 (0.0-0.3) | 0/5 |
| canonical-minimal-26.04 | 30.5 (17.8-58.4) | 36.7 (22.0-76.8) | 0.1 (0.0-125.7) | 1/5 |
| canonical-server-26.04 | 19.9 (19.1-64.9) | 28.5 (21.7-83.7) | 0.1 (0.0-146.2) | 1/5 |

In a second arm64 session with `standard` credits, one canonical-minimal-26.04 instance never accepted an SSH
connection within 300 s. Its console log was empty, so the cause is unknown; it need not be the image.

With `unlimited` credits no run had more than 1.7 s of steal, on either boot. An image that uses more CPU is
slowed down more once throttled, but sal-ami's images are throttled too. On nano instances with `standard` credits
(as in the EC2 smoke test), 5 runs of each of the four sal-ami images gave these reboots, split by CPU steal:

| Reboots | Count | Kernel start | SSH ready | Userspace | CPU busy | CPU steal |
|---|---|---|---|---|---|---|
| Steal under 10 s | 10 | 4.8 (4.1-5.6) | 11.3 (10.3-13.3) | 10.7 (9.0-12.2) | 6.6 (5.6-7.3) | 0.0 (0.0-10.0) |
| Steal over 40 s | 10 | 30.7 (4.1-39.7) | 88.5 (25.7-105.8) | 52.5 (21.3-61.3) | 7.0 (6.0-7.7) | 106.9 (43.3-167.0) |

Every slow reboot was throttled, and used no more CPU than the fast ones. In the slowest, `systemd-analyze blame`
shows every unit stretched, not one that hangs, and the last 80 journal lines of the stopped boots show no stop job
timing out. In 6 of the 10, the new kernel also started 30 s or more after the reboot call instead of about 5 s.
With `unlimited` credits (on micro instances) all 20 sal-ami reboots had SSH back within 14 s. So slow
reboots in the smoke test point to CPU credits, not to the image.

## Reproduce

Needs AWS credentials, `jq` and the network of the [EC2 smoke test](../README.md#ec2-smoke-test-ci). Results go to
`out/bench/` (or `BENCH_OUT`). All 60 runs take about 18 minutes and cost a few cents.

    export AWS_REGION=eu-north-1 SUBNET_IDS=subnet-x SECURITY_GROUP_IDS=sg-x INSTANCE_CONNECT_ENDPOINT_ID=eice-x
    c=/aws/service/canonical/ubuntu h=hvm/ebs-gp3/ami-id images=()
    for arch in amd64 arm64; do
      for v in 24.04:noble 26.04:resolute; do
        images+=("sal-ami-${v%:*},/sal-ami/ubuntu/${v#*:}/$arch/latest"
                 "canonical-minimal-${v%:*},$c/server-minimal/${v%:*}/stable/current/$arch/$h"
                 "canonical-server-${v%:*},$c/server/${v%:*}/stable/current/$arch/$h")
      done
    done
    RUNS=5 tests/ec2-bench.sh "${images[@]}"

Run it twice and use the second session for warm snapshots. To compare other images, pass
`<label>,<ami-id or SSM parameter>[,<user>[,eic]]` for each, e.g.
`tests/ec2-bench.sh new,ami-0123 old,/sal-ami/ubuntu/noble/amd64/latest`.

Images measured (all with kernel 7.0.0-1021-aws):

- x86_64 sal-ami-24.04: `sal-ami-ubuntu-noble-amd64-20261221-130115-2a12c5270d66`
- x86_64 canonical-minimal-24.04: `ubuntu-minimal/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-minimal-20261218`
- x86_64 canonical-server-24.04: `ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-20261218`
- x86_64 sal-ami-26.04: `sal-ami-ubuntu-resolute-amd64-20261221-130038-e9763c698b68`
- x86_64 canonical-minimal-26.04: `ubuntu-minimal/images/hvm-ssd-gp3/ubuntu-resolute-26.04-amd64-minimal-20261210`
- x86_64 canonical-server-26.04: `ubuntu/images/hvm-ssd-gp3/ubuntu-resolute-26.04-amd64-server-20261218`
- arm64 sal-ami-24.04: `sal-ami-ubuntu-noble-arm64-20261221-130106-b8482d0dbbb8`
- arm64 canonical-minimal-24.04: `ubuntu-minimal/images/hvm-ssd-gp3/ubuntu-noble-24.04-arm64-minimal-20261218`
- arm64 canonical-server-24.04: `ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-arm64-server-20261218`
- arm64 sal-ami-26.04: `sal-ami-ubuntu-resolute-arm64-20261221-130104-ae881afe8ac2`
- arm64 canonical-minimal-26.04: `ubuntu-minimal/images/hvm-ssd-gp3/ubuntu-resolute-26.04-arm64-minimal-20261210`
- arm64 canonical-server-26.04: `ubuntu/images/hvm-ssd-gp3/ubuntu-resolute-26.04-arm64-server-20261218`
