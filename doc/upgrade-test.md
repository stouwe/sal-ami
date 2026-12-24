# Upgrade test

**The promise** (principle 1): on a 1 GiB volume, a user who only ever runs `apt-get update` and
`apt-get dist-upgrade` can install one kernel upgrade after another, without `clean` or `autoremove`, whether or not
they reboot in between.

**Tested**: three kernel upgrades in a row with a full journal, in QEMU, for all images (2026-12-23 and 24). CI repeats
that on every run that builds them, with as many new kernels as came out in the 12 weeks it covers; it warns when that
is fewer than three.

**It does not hold back a release.** A slow emulated test, an unreachable mirror or a kernel that grew upstream must not
stop the weekly security updates. So an image can become latest while its upgrade test fails: see
[When it fails on main](#when-it-fails-on-main). What does stop a release is [the static check](#the-static-check).

**What it costs**:
- `apt` commands that read the package lists take 2.5 to 4 times as long (4 to 6 seconds instead of 1 to 2 for a
  small install on one vCPU), because apt rebuilds its cache in memory each time.
- `apt-get` doesn't keep downloaded packages, and an `apt-get update` deletes any that are left.
- `apt-get` removes old kernels by itself, **also in commands that have nothing to do with kernels**: see
  [Removal of old kernels](#removal-of-old-kernels).
- `apt-cache --no-generate` fails, because there is no cache file. bash-completion uses it to complete package names, so
  that finds none.
- The journal of a 1 GiB volume holds 16 to 24 MiB instead of up to 97.

**The limit**: it holds for the image as shipped. **On a 1 GiB volume there is no room to count on for data of your
own**: it comes out of the last column of the table below, which is 26 MiB on Ubuntu 26.04 arm64. (Debian and nano have
more to spare.) `df` doesn't show that: it says 280 MiB free there between upgrades, because an upgrade needs about 220
of them for a while. If you store anything, use a larger volume. 2 GiB is plenty.

## Results

Lowest free space of the root filesystem during each upgrade, in MiB as `df` shows it. 1 GiB disk, 512 MiB of
memory, a journal filled to its limit first. The images are built from packages of 2026-09-30 and upgraded to
2026-10-28, 2026-11-25 and 2026-12-23 (bookworm: a day later each), each time with a new kernel. This is what CI runs: no
reboot until the end.

| Image | 1st | 2nd | 3rd | Free after the 3rd | After autoremove | Lowest, worst month |
|---|---|---|---|---|---|---|
| noble amd64 | 268 | 168 | 167 | 349 | 471 | 131 |
| noble arm64 | 220 | 119 | 109 | 309 | 433 | 73 |
| resolute amd64 | 225 | 161 | 112 | 311 | 442 | 62 |
| resolute arm64 | 185 | 124 | **76** | 280 | 407 | **26** |
| trixie amd64 | 525 | 428 | 436 | 491 | 558 | 371 |
| trixie arm64 | 459 | 360 | 362 | 417 | 494 | 303 |
| bookworm amd64 | 338 | 245 | 231 | 289 | 413 | 170 |
| nano noble amd64 | 430 | 340 | 327 | 507 | 614 | 291 |
| nano noble arm64 | 385 | 294 | 277 | 469 | 575 | 241 |
| nano resolute amd64 | 405 | 328 | 281 | 487 | 600 | 231 |
| nano resolute arm64 | 369 | 295 | 250 | 460 | 569 | 200 |
| nano trixie amd64 | 681 | 615 | 610 | 656 | 714 | 553 |

With a reboot after each upgrade (amd64 only, run locally; not done for bookworm):

| Image | 1st | 2nd | 3rd | Free after the 3rd | After autoremove |
|---|---|---|---|---|---|
| noble | 268 | 177 | 183 | 366 | 474 |
| resolute | 225 | 176 | 130 | 329 | 441 |
| trixie | 524 | 436 | 448 | 503 | 554 |
| nano noble | 430 | 350 | 342 | 522 | 612 |
| nano resolute | 405 | 344 | 301 | 506 | 600 |
| nano trixie | 681 | 615 | 622 | 668 | 714 |

Before the settings below, both Ubuntu images ran out of space in their first kernel upgrade (289 and 303 MiB free
before it, 0 during it). trixie passed one upgrade, down to 300. The failed instance still booted its old
kernel; `apt-get clean` and `dpkg --configure -a` repaired it.

### Steady state

| Kernels installed | after the 1st | after the 2nd | after the 3rd |
|---|---|---|---|
| With the settings below | 2 | 3 | 3 |
| Without `AutomaticRemove::Kernels` (noble) | 2 | 3 | 4 |

That is right after an upgrade, with nothing else installed in between. From the second one on it stays at three: apt
removes the oldest kernel that isn't running before it unpacks the new one, and always keeps the running one, the newest
one and at least two. Any other `apt-get` command that changes packages, or `autoremove`, brings it to two. So from
then on only the size of the month's updates changes the lowest point, not the number of upgrades.

### Margin

The third upgrade is the largest: a month of updates plus a kernel. About 25 to 28 MiB of its download is other
packages. If all of them were updated at once, that would be 61 (noble), 70 (resolute) and 74 MiB (trixie), so
the worst month takes 36, 42 and 49 MiB more. nano has fewer packages, so its distro's numbers are an upper bound for it.
On bookworm it was 14 of 75 MiB, so 61 more, and the journal had its maximum already.
The journal took 25 MiB, its maximum here, in the noble runs of both flavours, and 17 in the others, where it can take 8
more. The last column is the lowest value minus both: computed, not measured. Root, and so dpkg, has 10 MiB beyond
what `df` shows.

`tests/check-image.sh` keeps a reserve of 50 MiB free on top of the measured peak. For an image that just passes, that is
about what the worst month takes: 14 MiB are left on noble, 0 on resolute, and on trixie it is 7 short, which root's extra
10 just cover. So the reserve is no margin beyond that month. The images as built now have more free than that: the last
column of the table. This test fails below 50 MiB free, so on resolute arm64 it would fail in such a month although the
upgrade still fits. That is the moment to look for more room.

resolute arm64 is the tight one. What could still be saved there was not worth its price:

- `/boot/System.map-*` of superseded kernels, 8 MiB each: installing a separate modules package for a kernel
  that still runs would then fail ([size.md](size.md)).
- One kernel fewer: apt keeps two at least, the running and the newest, and can't be told otherwise. The third is
  the one being installed.
- A smaller ext4 journal than 16 MiB: it doesn't grow with the volume, so larger ones would pay for it.

## What makes room

All in `bootstrap_upgrade_space` ([lib/bootstrap.sh](../lib/bootstrap.sh)), except the initrd
([lib/bootloader.sh](../lib/bootloader.sh)). Debian gets the same: it needs them less, but nothing measured
argues for a difference.

The tables in this section compare the steps with each other. They are from the first version of this test: two
upgrades, or three with a reboot after each, from images of 2026-10-28, without a full journal.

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

Added after that: a hook that deletes the kernel's own packages (170 of the 190 MiB of downloads) once they are
unpacked, before its initrd is built.

**The journal** may grow to 10% of the volume by default, 97 MiB. `SystemKeepFree=800M` makes it rotate at journald's minimum
of 16 on 1 GiB, where less than that is always free: 787 MiB at most, on debian-nano. (With 700M, ubuntu-nano's journal grew to 49 MiB.)
Measured by writing 146 MiB to it, all of which arrived: 17 or 25 MiB on disk with the setting (files are 8 MiB, and the
newest comes on top), 94 without. On a 4 GiB volume it grew to 229. Good to know when testing this:

- journald drops most of a flood (10,000 lines per 30 seconds and service here, more with more free space). Only
  `RateLimitIntervalSec=0` for journald turns that off, not `LogRateLimitIntervalSec=0` for the service.
- It looks at the size and the free space of the filesystem at boot, and at the free space again later. On a larger volume
  the first boot starts before the filesystem is grown, so the journal starts with the 1 GiB limits.
- The limit stops growth. It doesn't shrink a journal that is already larger.

**nano** has no initrd and no `update-grub`: a hook points `/boot/vmlinuz` at the new kernel ([nano.md](nano.md#kernel-and-bootloader)).
The test checks those links after every upgrade, and after the reboot that nothing brought in GRUB or an initrd.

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

### Removal of old kernels

`APT::Get::AutomaticRemove::Kernels "true"` in `/etc/apt/apt.conf.d/60sal-ami` is what removes them. It never removes the
running or the newest one, and never a kernel installed by hand. But it applies to every `apt-get` command that
changes packages, not only to upgrades. When an upgrade leaves three kernels, the next such command removes one. No reboot
is needed for that: of 1013 (running), 1014 and 1018 it removes 1014. After a reboot into the newest it is the oldest.

    # apt-get install tree
    The following packages will be REMOVED:
      linux-image-7.0.0-1014-aws linux-main-modules-zfs-7.0.0-1014-aws linux-modules-7.0.0-1014-aws
    The following NEW packages will be installed:
      tree
    Do you want to continue? [Y/n]

- Without that removal `apt-get install tree` would not have asked. **Scripts need `-y`**; without a terminal the
  command aborts.
- With `--no-remove` it fails: `E: Packages need to be removed but remove is disabled.` Run `apt-get autoremove` first,
  or add `-o APT::Get::AutomaticRemove::Kernels=false`.
- `apt-get upgrade`, which otherwise never removes a package, does it too.
- After that two kernels are left: the running one and the newest, or if those are the same, one older one to go back to.

On a volume with room for it (110 MiB each on Ubuntu, 55 on trixie, 125 on bookworm), to have

- one specific kernel stay, mark all its packages, not only the image (on Ubuntu 26.04, `linux-main-modules-zfs-<version>`
  is removed otherwise). For the running one:

      sudo apt-mark manual $(dpkg-query -Wf '${Package}\n' "linux-*-$(uname -r)")

  It also names packages you don't have, and says so; that is harmless. Undo it with `apt-mark auto`;
- all of them stay: put `APT::Get::AutomaticRemove::Kernels "false";` in a file that sorts later, such as
  `/etc/apt/apt.conf.d/90local`. `apt-get autoremove` then still removes them when you run it.

To get apt's defaults back on a larger volume, delete `/etc/apt/apt.conf.d/60sal-ami`; for the journal,
`/etc/systemd/journald.conf.d/60-sal-ami.conf`.

## The static check

`tests/check-image.sh` used to demand 300 MiB free "for apt upgrade". The images had twice that and still failed,
so the number said nothing. It now demands what the measured series took at its peak (489 on resolute arm64)
plus a reserve of 50, per image, in the `size-budgets` files. That stops an image from growing into the space
upgrades need, also when someone raises its size budget. It also checks the settings of
[What makes room](#what-makes-room), as apt and systemd read them, and that the kernel hooks are there.

It can't see that an upgrade itself got heavier, or that an estimate was wrong. This test does: it computes what
the upgrades took at their peak and prints it next to the number in `size-budgets`. When it is more, it warns; when it is
more than that plus the reserve, or free space drops below 50 MiB, it fails. A number with a `~`
there is an estimate, for a new image; the test fails if the upgrades take more.

## When it fails on main

The image of that run may be latest already. Look at the job's summary and log:

- `COULD NOT RUN`, or a download that failed: says nothing about the image. Run the job again.
- `the upgrades took ... more than` or `down to ... MiB`: upgrades got heavier. New instances still boot and work, and
  existing ones get the same packages whatever image they came from. If the upgrades still fitted, find out what grew,
  and make room or raise the number in `size-budgets`. If they didn't, 1 GiB instances fail in an upgrade: tell their
  users to grow the volume first.
- The upgraded system doesn't boot, or fails its checks: treat it as urgent. It concerns every running instance that
  upgrades, not only the new image.

Going back to an older image doesn't help against the last two: they come from the packages in the mirror. It does when a
change in this repository caused the failure. Revert that, and the next run on `main` replaces latest. Until then, point
the SSM parameter at the image before it (the newest three are kept):

    aws ssm put-parameter --name /sal-ami/<distro>/<release>/<arch>/latest --type String \
      --data-type aws:ec2:image --overwrite --value <ami id>

## What it does

`UPGRADE=1 tests/boot.sh` is the normal boot test with extra steps ([tests/guest-upgrade.sh](../tests/guest-upgrade.sh)):

1. Boots the image on a 1 GiB disk with 512 MiB of memory, writes 146 MiB to the journal and checks that it stays
   small. Then runs the usual first-boot checks, including that the root filesystem fills its partition.
2. Runs `apt-get update` and `apt-get -y dist-upgrade`, first against the snapshots in `UPGRADE_VIA`, last against
   the live mirror. No other apt or dpkg options, so recommended packages are installed as on a user's system, and
   a changed configuration file that would prompt an admin fails the test.
3. Samples free space every 0.05 s, and fails below 50 MiB (`UPGRADE_MIN_FREE_MIB`). Fails if the running kernel
   was removed, if a fourth kernel was added to three, or if downloads are left.
4. Reboots (in CI only after the last upgrade: files still in use stay on the disk, so that takes the most space) and
   runs the usual second-boot checks. The newest installed kernel must be running and pass the module,
   data file and initrd checks of `tests/check-image.sh` ([tests/content-checks.sh](../tests/content-checks.sh)).
   Another upgrade must find nothing left to do, with the package lists the upgrade used; updates that Ubuntu
   phases in and doesn't offer this machine yet are listed, not failed, and so are packages that reached the
   mirror after the upgrade.
5. After the last upgrade, runs `apt-get autoremove --purge` and reports free space again.
6. On amd64, powers the guest off and starts it once more by legacy BIOS, with the usual second-boot checks. No upgrade updates GRUB for BIOS
   ([more](known-gaps.md#grub-for-legacy-bios)), and this one has to work with the `grub.cfg` that the new packages wrote. It fails if GRUB prints an error.

The result says how many of the upgrades had a new kernel, as in `Kernel upgrades tested: 3 of 3`. With fewer than
planned, CI adds a warning to the run, and the rest still has to pass. The test doesn't install some other kernel to
fill the gap: that would measure an upgrade no user gets.

## Running it

In CI it is the `upgrade-test` job, one leg per image: built from packages of 84 days ago, upgraded to 56 and 28 days
ago and then to today. The same locally:

    ago() { date -u -d "$1 days ago" +%Y%m%dT000000Z; }
    export OUT_DIR=$PWD/out/upgrade-test
    SNAPSHOT=$(ago 84) ./build.sh ubuntu resolute amd64
    UPGRADE=1 UPGRADE_VIA="$(ago 56) $(ago 28)" UPGRADE_REBOOT=last tests/boot.sh ubuntu resolute amd64

`OUT_DIR` keeps the normal build in `out/<distro>-<release>-<arch>` intact. Expect about 4 minutes for the build and
5 for the upgrades, and 2 GB of disk space in `OUT_DIR`. `UPGRADE_SUMMARY=<file>` appends the result as a Markdown
table. `DISK_SIZE=4G` shows whether a failure is about space; the peak isn't compared with `size-budgets` then, because the
journal takes more on a larger volume (150 MiB in that test). Without `UPGRADE_REBOOT=last` it reboots and checks
after every upgrade; run that too after changing any of this.

To change a number in the `upgrade` column of `size-budgets`, take the one after "Taken from the image's free space at the
lowest point" from a run that tested three kernels. Take the highest you have seen: the journal alone makes 8 MiB
difference between runs. arm64 numbers come from the log of its CI job.

Exit status 0 is passed and 1 failed. 2 means the test **could not run**, which says nothing about the image: a mirror
or snapshot service that couldn't be reached during the build or the upgrade steps, or no space left on the host.

## Limits

- QEMU, not EC2. By legacy BIOS only the upgraded system's last boot, and only with SeaBIOS.
- CI's arm64 runners have no KVM. The test takes 25 minutes (trixie, nano noble) to an hour (resolute) there and takes fewer samples of
  the free space.
- The result depends on what is pending that day. A mirror that changes during `apt-get dist-upgrade` or fails
  during the run can fail it.
- Very short dips in free space can fall between two samples.
- A reboot can hang in QEMU's firmware, before anything of the image runs: the last line in the serial log is
  `reboot: machine restart` and one CPU stays busy. Seen on one machine, with OVMF 2025.11 and KVM, in 4 of about 35
  reboots after an upgrade, in bursts, and in none of 128 reboots without one. Two hung guests were examined. One
  looped in OVMF's PCI host bridge driver over a memory window at an impossible address (0x9fe24a9800000000), the
  other waited for the other CPUs. Why is not known. CI's Ubuntu 26.04 runners have the same OVMF. With `UPGRADE=1`,
  `tests/boot.sh` recognises it after 2 minutes, warns, and starts QEMU again on the same disk, so the upgraded system
  still has to boot. A kernel that can't reset the machine looks the same, so take that warning seriously if it comes
  back. The normal boot test, which publishing waits for, has no such second chance and fails. So does this test on
  arm64, where a hang can't be told from a broken boot loader.
