# Release notes and downloads

Two places say what changed in the images, from the same comparison ([metrics/changes.py](../metrics/changes.py)):

- [The metrics page](https://stouwe.github.io/sal-ami/), for every build of `main` that passed its EC2 test, compared with
  that image's build before it.
- [GitHub Releases](https://github.com/stouwe/sal-ami/releases), for every weekly or manual run, compared with the last
  release that has the same image. So a release also has what changed in the pushes since then. The images are there to
  download.

## What the notes say

- **Upgrades, per source package.** A kernel upgrade is one line, `linux-aws 7.0.0-1021.21 → 7.0.0-1022.22`, although its
  package names contain the version. Ubuntu's `linux-meta-*` and `linux-signed-*` are left out when they are for that same
  kernel.
- **Added and removed packages**, by the name you install them with.
- **The CVEs each upgrade fixes**, and the change in disk use.

### Where the CVEs come from

From the package's own changelog, where Ubuntu's and Debian's maintainers name the CVEs of a security update. The images
leave the changelogs out, but the `.deb` files that the build downloads have them. The build
([lib/sources.py](../lib/sources.py)) writes the newest 20 entries of each source package's changelog to `manifest.json`,
under `sources`: only their versions and CVE ids, in the order of the changelog. That is about 125 KB per manifest. It takes
a build 3 seconds and no extra downloads. The distributions' changelog servers were no alternative: on 2026-12-24, Debian's had
no changelog for the versions of `sudo` and the kernel that were in that day's image.

An upgrade's CVEs are those of the entries above the old version's entry. The order of the changelog counts, not that of the
versions: `2.9.0-1` sorts above its rebuild for Debian stable, `2.9.0-1~deb13u1`, but came before it. If the old version has
no entry there:

- **"and possibly more"**: the changelog was cut off before it, by Ubuntu at 10 entries or by us at 20. All entries that are
  there are newer than the old version, so their CVEs are listed.
- **"CVEs unknown"**: anything else, or no changelog at all.

If a package now comes from **another source package**, its CVEs are unknown too. Ubuntu's kernel for 24.04 does that when it moves
from `linux-aws-7.0` to `linux-aws-7.3`. The versions and changelogs of two source packages don't say what is new between them.

How complete this is, checked against Debian's security tracker for the upgrades of the Debian image between 2026-11-16 and
2026-12-24:

| | Fixed according to the tracker | Named in the notes |
|---|---|---|
| The kernel | 1775 | 299 |
| The 13 other packages | 77 | 75 |

- **Fixed but not named: missing.** Kernel uploads take over many upstream fixes at once, and their changelogs give a CVE id for only some.
- **Named but not fixed there: listed anyway.** An entry can mention a CVE for another reason, such as a correction of an earlier fix.
  This comparison found none.
- **"Names no CVEs"** means just that. It is not a promise that nothing was fixed.

To compare two builds yourself (it needs `dpkg`):

    metrics/changes.py diff old/manifest.json new/manifest.json

## A release

The `release` job in `build.yml` runs after promotion, in weekly and manual runs on `main`, not for every push. It runs
[publish/release.py](../publish/release.py). Every run makes a release of its own. Its tag is the date of its newest image,
such as `2026-12-28`, and `2026-12-28.2` for the second release of that date. Each image has two files, named after its AMI:

- `sal-ami-<distro>-<release>-<arch>-<build time>-<start of its sha256>.raw.zst`: the disk image, about 150 MiB. `zstd -d`
  makes it 1 GiB again;
- the same name with `.manifest.json`: its packages, versions, source commit and sha256.

`SHA256SUMS` covers all files. `changes.json` has the data that the notes were made from, with every CVE; the notes
themselves show 10 per package. An image is compared with its newest build before this one that has been released, also if that
was in a run on the same day, or if the last release didn't have the image.

### What is checked

Only images that this run promoted are released, so each has booted and passed its tests on EC2. `promote.sh` reads the
image's sha256 from the tags of the AMI it promotes, and puts it in an annotation of its own job. Writing there takes
`checks: write`, which no job in `build.yml` has a token for; the runner does it for the job itself. So code that runs in another
job, such as a package's install script in a build, can't pass its own image off as promoted. An artifact would not do for this:
any job of a run can upload one with any name.

The image itself is an artifact, so it is treated as untrusted data. The job compares the sha256 with the manifest, and with the
file after compressing and unpacking it. An image that doesn't match, or that anything else goes wrong with, is left out,
and the run ends red. The others are still released.

What this doesn't cover: a build whose own packages are malicious. That image would have to pass the tests like any other.

The job has `contents: write` and may read the run's jobs, artifacts and annotations. It has no AWS credentials and no OIDC
token. A fork needs no setup, other than promotion ([pipeline.md](pipeline.md#set-it-up-in-your-own-account)).

### Re-runs

**A published release is never changed**, except that old image files are deleted. Until all its files are there, a release is
a draft with the tag `draft-<run id>`. A re-run deletes its own run's draft and starts again. If the run's release is published
already, a re-run does nothing. If it built or promoted other images than those, it says which are left for the next run.

A draft of a run that nobody re-runs stays. Only people who can write to the repository see it, and they can delete it.

### Storage

Of each image, the files of the newest 4 days with a release are kept (`KEEP_IMAGES` in `publish/release.py`), and of each day
only the newest. So several manual runs in a week don't push out the older weeks, and an image that wasn't released for a
while keeps its last files. All images of one day are about 1.6 GB. The notes, manifests, `changes.json` and checksums of all releases stay.

### More files per image

An SBOM or provenance, for example, belongs in the list that `image_files()` in `publish/release.py` returns. Those files are uploaded
and get their line in `SHA256SUMS`.

To see the notes of a release as Markdown again, for example after changing how they look:

    gh release download <tag> --pattern changes.json && publish/release.py notes changes.json <tag>
