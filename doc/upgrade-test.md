# Upgrade test

Principle 1 promises that `apt upgrade` works on an instance with the minimum 1 GiB volume. This test installs
a month of updates, normally with a new kernel, on such a disk and reboots into the result.

**Status, 2026-12-23: Debian passes, both Ubuntu images fail.** They run out of disk space while installing
the kernel.

## Results

Image built from packages of 2026-11-25, upgraded on 2026-12-23, amd64, on a 1 GiB disk. Free space of the
root filesystem in MiB, as `df` shows it:

| Image | Upgraded + new | Kernel | Before | Lowest | After | After autoremove | Result |
|---|---|---|---|---|---|---|---|
| ubuntu noble | 53 + 2 | 7.0.0-1018 -> 1021 | 289 | 0 | 52 | - | **failed**: disk full building the initrd |
| ubuntu resolute | 56 + 3 | 7.0.0-1018 -> 1021 | 303 | 0 | 63 | - | **failed**: disk full indexing the modules |
| debian trixie | 17 + 2 | 6.12.118 -> 6.12.122 | 458 | 300 | 345 | 354 | passed |

"Upgraded + new" is what apt set out to do. On Ubuntu it didn't finish.

### Where the space goes on Ubuntu

The images have about 600 MiB free when built. In MiB:

| | noble | resolute |
|---|---|---|
| Free in the image | 626 | 590 |
| Package indexes after the first `apt-get update` (`/var/lib/apt/lists`) | 205 | 160 |
| apt's binary caches of them (`/var/cache/apt/*.bin`) | 115 | 111 |
| Free before the upgrade | 289 | 303 |
| Needed by the upgrade at its peak (measured on a 4 GiB disk) | 350 | 379 |
| of which downloaded packages | 183 | 189 |

The `linux-modules` download alone is 149 MB: the package still contains the modules that dpkg then leaves out.

On a 4 GiB disk both Ubuntu images pass everything: the new kernel boots, its module tree has the same
exclusions (2,682 files, 60 to 62 MiB) and its initrd is as large as the old one. Space is the only problem.

### After the failure

Tried on both images: the instance still reboots, into the old kernel, and SSH works. The new kernel is
installed but not configured. This repairs it, and the new kernel then boots:

    sudo apt-get clean
    sudo dpkg --configure -a

### What would fix it

Not done here. Tried in the guest, before its first `apt-get update`:

    Acquire::GzipIndexes "true";
    Dir::Cache::pkgcache "";
    Dir::Cache::srcpkgcache "";

This keeps the indexes compressed and the binary caches off the disk, at the cost of apt rebuilding the cache
in memory on each run. Both images then pass on 1 GiB: lowest free 223 MiB (noble) and 165 MiB (resolute),
254 and 220 after autoremove.

That is enough for the first upgrade, not for the next. `apt-get` keeps the downloaded packages (183 and
189 MiB) until `apt-get clean`, and autoremove keeps the previous kernel. Estimated from the numbers above, a
second upgrade of the same size would run out of space without the clean, and with it get down to about 125
(noble) and 60 MiB (resolute). So the image should also stop `apt-get` from keeping packages
(`APT::Keep-Downloaded-Packages "false";`, not tried).

## What it does

`UPGRADE=1 tests/boot.sh` is the normal boot test with extra steps ([tests/guest-upgrade.sh](../tests/guest-upgrade.sh)):

1. Boots the image on a 1 GiB disk and runs the usual first-boot checks, including that the root filesystem
   fills its partition.
2. Runs `apt-get update` and `apt-get -y dist-upgrade` against the live mirror. No other apt or dpkg options, so
   recommended packages are installed as on a user's system, and a changed configuration file that would prompt
   an admin fails the test. `apt-get upgrade` would hold a new kernel back; `apt upgrade` would not.
3. Samples free space every 0.05 s during the upgrade.
4. Reboots and runs the usual second-boot checks. The newest installed kernel must be running, with the module
   and data file checks of `tests/check-image.sh` ([tests/content-checks.sh](../tests/content-checks.sh)) passing
   on it, and an initrd at most 20% larger than the old one. A second update must find nothing left to do;
   updates that Ubuntu phases in and doesn't offer this machine yet are listed, not failed.
5. Runs `apt-get autoremove --purge` and reports free space again.

It fails when free space drops below 50 MiB at any point (`UPGRADE_MIN_FREE_MIB`). The set of pending packages
differs by tens of MiB from month to month, so less than that means the next set may not fit.

The image is built from packages of 28 days ago. Ubuntu's AWS kernels come out about every four weeks and
Debian's more often, so a kernel is normally pending, while the image is still close to a weekly build. When
none is pending, the result says `KERNEL UPGRADE NOT TESTED` and the rest still has to pass. The test doesn't
install some other kernel to fill the gap: that would measure an upgrade no user gets.

## Running it

    export SNAPSHOT=$(date -u -d '28 days ago' +%Y%m%dT000000Z) OUT_DIR=$PWD/out/upgrade-test
    ./build.sh ubuntu noble amd64
    tests/check-image.sh ubuntu noble amd64
    UPGRADE=1 tests/boot.sh ubuntu noble amd64

`OUT_DIR` keeps the normal build in `out/<distro>-<release>-<arch>` intact. `UPGRADE_SUMMARY=<file>` appends the
result as a Markdown table. Add `DISK_SIZE=4G` to see whether a failure is about space. It takes 4 to 6 minutes,
most of it the build, and needs a few hundred MB in `TMPDIR`.

In CI it is the `upgrade-test` job, one leg per amd64 image. No other job waits for it.

## Limits

- QEMU, not EC2.
- amd64 only: CI's arm64 runners have no KVM. The arm64 images use more space, so expect less margin.
- One upgrade, not a series of them; see the estimate above.
- The result depends on what is pending that day. A mirror that changes or fails during the run can fail it.
- Very short dips in free space can fall between two samples.
