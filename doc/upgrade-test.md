# Upgrade test

Principle 1: on a 1 GiB volume, `apt-get update && apt-get dist-upgrade` keeps working, kernel after kernel, for
a user who never cleans up. This test installs real updates on such a disk and reboots into the result.

**Status, 2026-12-23: noble, resolute and trixie pass on amd64**, with three kernel upgrades in a row, with and
without reboots in between. resolute has the least room: 94 MiB free at the lowest point. arm64 is not tested.

## Results

Lowest free space of the root filesystem during each upgrade, in MiB as `df` shows it. 1 GiB disk, 512 MiB of
memory. The images are built from packages of 2026-10-28 and upgraded to 2026-11-18, 2026-11-25 and
2026-12-23, each time with a new kernel.

| Image | 1st | 2nd | 3rd | Free after the 3rd | After autoremove |
|---|---|---|---|---|---|
| noble, reboot after each | 283 | 192 | 160 | 366 | 474 |
| noble, no reboot in between | 283 | 188 | 151 | 357 | 474 |
| resolute, reboot after each | 239 | 158 | 99 | 329 | 441 |
| resolute, no reboot in between | 242 | 155 | **94** | 325 | 442 |
| trixie, reboot after each | 508 | 432 | 437 | 510 | 565 |
| trixie, no reboot in between | 509 | 432 | 428 | 499 | 565 |

Before the settings below, both Ubuntu images ran out of space in their first kernel upgrade (289 and 303 MiB free
before it, 0 during it). trixie passed one upgrade, down to 300. The failed instance still booted its old
kernel; `apt-get clean` and `dpkg --configure -a` repaired it.

### Steady state

| Kernels installed | after the 1st | after the 2nd | after the 3rd |
|---|---|---|---|
| With the settings below | 2 | 3 | 3 |
| Without `AutomaticRemove::Kernels` (noble) | 2 | 3 | 4 |

From the second upgrade on it stays at three: apt removes the oldest kernel that isn't running before it unpacks
the new one, and always keeps the running one, the newest one and at least two. `autoremove` would bring it to
two. So from then on only the size of the month's updates changes the lowest point, not the number of upgrades.

### Margin

The third upgrade is the largest: a month of updates plus a kernel. About 25 to 28 MiB of its download is other
packages. If all of them were updated at once, that would be 61 (noble), 70 (resolute) and 74 MiB (trixie), so
the worst month costs resolute about 42 MiB more and leaves it about 50. Root has 10 MiB beyond what `df` shows.

What a user installs or stores comes out of the same margin. On resolute, 50 to 90 MiB of it can make a
kernel upgrade fail. Instances that hold more than the image need a larger volume; 2 GiB takes away the problem.

arm64 is an estimate from package sizes: kernel downloads are 6 to 8 MiB larger, and the images use 31 to 47 MiB
more. Lowest free would be about 60 on resolute and 115 on noble. resolute arm64 is then only just above the
floor of `tests/check-image.sh`.

## What makes room

All in `bootstrap_upgrade_space` ([lib/bootstrap.sh](../lib/bootstrap.sh)), except the initrd
([lib/bootloader.sh](../lib/bootloader.sh)). Debian gets the same: it needs them less, but nothing measured
argues for a difference.

Lowest free MiB in the first and second upgrade, reboot in between (images of 2026-10-28, upgraded to
2026-11-25 and 2026-12-23). All rows delete the downloads after installing (`Keep-Downloaded-Packages "false"`);
keeping them costs about 190 per kernel upgrade.

| Indexes | Binary caches | noble | resolute |
|---|---|---|---|
| lz4 | without `pkgcache` | 181 / 66 | 155 / 10 |
| gzip | without `pkgcache` | 207 / 95 | 185 / 29 |
| lz4 | none | 240 / 126 | 217 / 61 |

The other steps, over three upgrades with a reboot after each:

| Added | noble | resolute |
|---|---|---|
| lz4, no caches | 251 / 155 / 26 | - |
| `APT::Get::AutomaticRemove::Kernels` | 251 / 153 / 120 | 212 / 122 / 57 |
| smaller initrd (zstd -9), journal limit, module index cleanup | 259 / 163 / 129 | 219 / 137 / 74 |
| gzip instead of lz4 | 283 / 192 / 160 | 239 / 158 / 99 |

The journal limit counts for more than this shows: an unlimited journal grows to 97 MiB on a 1 GiB volume within
weeks, and these guests are minutes old. With the limit it stayed at 8 to 16 MiB when flooded.

`Acquire::Languages "none"` wasn't needed, so package descriptions stay available.

### What it costs

One vCPU, 512 MiB, QEMU on a busy host, so compare the rows and don't rely on the seconds; the smallest
instances are likely slower. Median of three `apt-get install tree`, peak memory of apt, and the size of indexes
and caches on disk:

| Setting | noble | resolute | trixie |
|---|---|---|---|
| apt's defaults | 1.6 s, 159 MB, 320 MiB | 2.1 s, 161 MB, 271 MiB | 1.1 s, 128 MB, 182 MiB |
| lz4, no caches | 2.1 s, 102 MB, 73 MiB | 3.8 s, 114 MB, 63 MiB | 2.1 s, 85 MB, 34 MiB |
| **gzip, no caches** | 4.1 s, 98 MB, 46 MiB | 6.0 s, 114 MB, 40 MiB | 4.7 s, 85 MB, 22 MiB |
| xz, no caches | 11.3 s, 111 MB, 35 MiB | 11.6 s, 114 MB, 31 MiB | 6.4 s, 99 MB, 17 MiB |

`apt-get update` took 6 to 18 seconds with every setting, without a clear order. Nothing ran out of memory.

To get apt's defaults back on a larger volume, delete `/etc/apt/apt.conf.d/60sal-ami`; for the journal,
`/etc/systemd/journald.conf.d/60-sal-ami.conf`.

## The static check

`tests/check-image.sh` used to demand 300 MiB free "for apt upgrade". The images had twice that and still failed,
so the number said nothing. It now demands what the heaviest measured series took at its peak (resolute: 502)
plus a reserve of 50, per image, in the `size-budgets` files. That stops an image from growing into the space
upgrades need, also when someone raises its size budget. It can't see that an upgrade itself got heavier; this
test does.

## What it does

`UPGRADE=1 tests/boot.sh` is the normal boot test with extra steps ([tests/guest-upgrade.sh](../tests/guest-upgrade.sh)):

1. Boots the image on a 1 GiB disk with 512 MiB of memory and runs the usual first-boot checks, including that
   the root filesystem fills its partition.
2. Runs `apt-get update` and `apt-get -y dist-upgrade`, first against the snapshots in `UPGRADE_VIA`, last against
   the live mirror. No other apt or dpkg options, so recommended packages are installed as on a user's system, and
   a changed configuration file that would prompt an admin fails the test.
3. Samples free space every 0.05 s, and fails below 50 MiB (`UPGRADE_MIN_FREE_MIB`). Fails if the running kernel
   was removed.
4. Reboots and runs the usual second-boot checks. The newest installed kernel must be running and pass the module,
   data file and initrd checks of `tests/check-image.sh` ([tests/content-checks.sh](../tests/content-checks.sh)).
   Another update must find nothing left to do; updates that Ubuntu phases in and doesn't offer this machine
   yet are listed, not failed.
5. After the last upgrade, runs `apt-get autoremove --purge` and reports free space again.

When no kernel is pending, the result says `KERNEL UPGRADE NOT TESTED` and the rest still has to pass. The test
doesn't install some other kernel to fill the gap: that would measure an upgrade no user gets.

## Running it

In CI it is the `upgrade-test` job, one leg per amd64 image: built from packages of 56 days ago, upgraded to 28 days
ago and then to today. No other job waits for it. The same locally:

    export OUT_DIR=$PWD/out/upgrade-test
    SNAPSHOT=$(date -u -d '56 days ago' +%Y%m%dT000000Z) ./build.sh ubuntu resolute amd64
    UPGRADE=1 UPGRADE_VIA=$(date -u -d '28 days ago' +%Y%m%dT000000Z) tests/boot.sh ubuntu resolute amd64

`OUT_DIR` keeps the normal build in `out/<distro>-<release>-<arch>` intact. Expect about 4 minutes for the build and
4 to 7 for the upgrades, plus a few hundred MB in `TMPDIR`. `UPGRADE_SUMMARY=<file>` appends the result as a Markdown
table. `DISK_SIZE=4G` shows whether a failure is about space.

The full series, to run after changing any of this and before changing `size-budgets`. CI leaves it out because it
adds 2 to 4 minutes per image. Pick timestamps with a new kernel in each step:

    UPGRADE=1 UPGRADE_VIA="<timestamp> <timestamp>" tests/boot.sh ubuntu resolute amd64
    UPGRADE=1 UPGRADE_VIA="<timestamp> <timestamp>" UPGRADE_REBOOT=last tests/boot.sh ubuntu resolute amd64

## Limits

- QEMU, not EC2.
- amd64 only: CI's arm64 runners have no KVM.
- The result depends on what is pending that day. A mirror that changes or fails during the run can fail it.
- Very short dips in free space can fall between two samples.
- On an overloaded host a reboot can take longer than the boot test's `TIMEOUT` (300 s).
