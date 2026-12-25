# Metrics: size and boot time over time

Every image that `main` builds and that passes its EC2 smoke test leaves one line in `data/metrics.jsonl` on the
`gh-pages` branch. GitHub Pages serves that branch as [a page with charts](https://stouwe.github.io/sal-ami/).

## What is recorded

One JSON object per line, one line per AMI:

| Field | Meaning | From |
|---|---|---|
| `time` | when the image was built (UTC) | `manifest.json` |
| `commit`, `run` | source commit, GitHub Actions run id | the run |
| `distro`, `release`, `arch` | the image, as in `images.json` | `images.json` |
| `image_id` | the AMI id; also what keeps a re-run from recording an image twice | `ami.json` |
| `used_bytes`, `packages` | used space on the root filesystem, number of packages | `manifest.json` |
| `snapshot_bytes` | size of the blocks stored in the EBS snapshot; null if the lookup failed. It drops at the first build of the [new disk layout](size.md#the-disk-and-the-snapshot) | `ami.json` |
| `instance_type`, `market` | what the smoke test ran on: `spot` or `on-demand` | `smoke-test.json` |
| `boot.ssh_s` | seconds from the launch to the first SSH login | `smoke-test.json` |
| `boot.kernel_s`, `boot.userspace_s` | systemd's boot times (kernel includes the initrd, and leaves out EC2, the firmware and GRUB: [a longer one isn't always a slower boot](boot-time.md#the-very-first-launch-of-an-ami)) | `smoke-test.json` |
| `boot.login_possible_s` | seconds from the kernel's start until a login with the key of an EC2 key pair could work, as the guest saw it: sshd listens, logins are allowed, and cloud-init or sal-init has installed the keys. On the nano images the smoke test's own login comes later: it has no key pair, and its key comes with the user-data script, which runs when the boot is done | `smoke-test.json` |
| `reboot.*` | the same for the reboot; `ssh_s` counts from the reboot command | `smoke-test.json` |

`data/changes.jsonl` says what changed: one line per build with the packages it upgraded, added and removed, the CVEs that
fixes, and the change in used space ([releases.md](releases.md#what-the-notes-say)). `previous` is the AMI it was compared
with, null if there was nothing to compare with: an image's first record, or one after a damaged file. It keeps the newest 30 builds of each image. To compare with, `data/packages/<image>.json` has the packages of
the image's newest build only (14 KB); under `packages`, the versions of those whose version is not their source package's. These start with the first build whose manifest lists source packages.

Times that were not measured are null. Not recorded: account, subnet, instance ids, or anything else about the AWS setup.

**Boot times are noisy.** It is one boot per image, on the Spot type that is cheapest at that moment, and the smoke test
only tries to log in about every 5 seconds. Compare points of the same instance type, and look at the trend. `login_possible_s` has no
such steps, but leaves out what EC2 and the firmware need before the kernel starts. For a real comparison, see the
[benchmarks](benchmarks.md), which launch every image several times.

The records of 2026-12-11 to 2026-12-23 were made afterwards from artifacts and logs of old runs. `kernel_s` and
`userspace_s` start on 2026-12-23, `login_possible_s` on 2026-12-24.

## How it works

The `metrics` job in `build.yml` runs after the smoke tests of all images, on `main` only (push, manual, weekly):

1. `metrics/download.py` downloads the artifacts of the publish and smoke-test jobs, up to 2 MB each. `metrics/record.sh` checks each field's type, range or
   pattern and drops everything else. An image that failed is left out; so is one with unexpected content, with a warning.
2. `metrics/update.sh` adds the new lines, copies `site/index.html` and commits to `gh-pages`. If another run pushed
   first, it starts again from the new tip. It never force-pushes.
3. As part of that, `metrics/changes.py` compares each image's packages with those of its last recorded build, with the same kind
   of checks. A build that is not newer than that one, such as an older run that finished late, gets no change record. If an
   image's comparison fails, for example because it is over the [limits](releases.md#where-the-cves-come-from), that is a warning.
   The measurements and the other images are still recorded. If the script as a whole fails or takes over 2 minutes, none of its
   changes are committed, only the measurements; a re-run of the job records them, unless a newer build was recorded by then.

It has `actions: read` for the artifacts and `contents: write`, which only the [release job](releases.md#a-release) has too, and no AWS credentials.

If [bench/results](../bench/README.md) has benchmark sessions, the page also compares with the official images. It shows the
newest session that includes official images and has at least 3 launches per image, reduced to `data/bench.json`.

## The page

`site/index.html` on `main` is the source: one file, no build step, no dependencies. Every run of the job for `main`'s newest commit publishes
the current one. To try it, put data next to it and serve the directory:

    git fetch origin gh-pages
    mkdir -p out/site/data && cp site/index.html out/site/
    for f in metrics changes; do git show origin/gh-pages:data/$f.jsonl > out/site/data/$f.jsonl; done
    python3 -m http.server --directory out/site

## Adding a metric

1. Put the value in `manifest.json`, `ami.json` or `smoke-test.json`.
2. Add it, with a check, to `metrics/record.sh`, and to the expected record in `tests/metrics-test.sh`.
3. Add it to `SIZE` or `SPEED` (a chart) or `COLUMNS` (the tables) in `site/index.html`. Older records don't have
   it, so the page must accept a missing value.

## Enabling it in a fork

Without a `gh-pages` branch the job does nothing, and without the EC2 smoke test's setup it is skipped. To enable it,
create an empty branch and turn on Pages:

    commit=$(git commit-tree -m "Start of the metrics history" "$(git hash-object -t tree -w /dev/null)")
    git push origin "$commit:refs/heads/gh-pages"
    gh api -X POST 'repos/{owner}/{repo}/pages' -f 'source[branch]=gh-pages' -f 'source[path]=/'

The page then appears after the next run on `main`. A fork that copied all branches also has the original's data:
delete its `gh-pages` first.
