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
- **Added and removed packages**, by the name you install them with, and with the package's own version. That can differ from
  its source package's, which the upgrades show: Debian's rebuild `1.0-1+b1` is of source `1.0-1`.
- **The CVEs each upgrade fixes**, and the change in disk use.

### Where the CVEs come from

From the package's own changelog, where Ubuntu's and Debian's maintainers name the CVEs of a security update. The images
leave the changelogs out, but the `.deb` files that the build downloads have them. The build
([lib/sources.py](../lib/sources.py)) writes the newest 20 entries of each source package's changelog to `manifest.json`,
under `sources`: only their versions and CVE ids, in the order of the changelog. That is about 125 KB per manifest. It takes
a build 3 seconds and no extra downloads. The distributions' changelog servers were no alternative: on 2026-12-24, Debian's had
no changelog for the versions of `sudo` and the kernel that were in that day's image.

An upgrade's CVEs are those of the entries above the old version's entry. The order of the changelog counts, not that of the
versions: `2.9.0-1` sorts above its rebuild for Debian stable, `2.9.0-1~deb13u1`, but came before it.

If the old version has no entry there, the notes say **"CVEs unknown"**: the changelog was cut off before it, by Ubuntu at 10
entries or by us at 20, or it never had one, or there is no changelog at all. Weekly builds are almost always one or two
entries apart.

The CVEs are also unknown if a package now comes from **another source package**. Ubuntu's kernel for 24.04 does that when it moves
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

To compare two builds yourself:

    metrics/changes.py diff old/manifest.json new/manifest.json

The size of a manifest and the number of its packages and CVEs are limited (`metrics/changes.py`), and so is that of the
changes: 100 KB per image and build. The images stay far below that. If one doesn't, only that image is left out: its changes
are not recorded on the page, or it isn't released.

## A release

The `release` job in `build.yml` runs after promotion, in weekly and manual runs on `main`, not for every push. It runs
[publish/release.py](../publish/release.py). Every run makes a release of its own. Its tag is the date of its newest image,
such as `2026-12-28`, and `2026-12-28.2` for the second release of that date. Each image has three files, named after its AMI:

- `sal-ami-<distro>-<release>-<arch>-<build time>-<start of its sha256>.raw.zst`: the disk image, about 150 MiB. `zstd -d`
  makes it 1 GiB again;
- the same name with `.manifest.json`: its packages, versions, source commit and sha256;
- the same name with `.spdx.json`: its [SBOM](#the-sbom).

`SHA256SUMS` covers all files. `changes.json` has the data that the notes were made from, with every CVE; the notes
themselves show 10 per package. An image is compared with its newest build before this one that has been released, also if that
was in a run on the same day, or if the last release didn't have the image.

### The SBOM

`sal-ami-<...>.spdx.json` is a list of what is in the image that other tools can read: SPDX 2.3, as JSON. To get those of the latest release, and list the
package URLs of one image:

    gh release download --repo stouwe/sal-ami --pattern '*.spdx.json' --pattern SHA256SUMS
    sha256sum --check --ignore-missing SHA256SUMS
    jq -r '.packages[].externalRefs[]?.referenceLocator' sal-ami-ubuntu-noble-arm64-*.spdx.json

It has every installed package with its version, architecture and source package; the GRUB that is in the image without being an installed package; and
the inputs of the build. It has no licenses, no list of files and no vulnerabilities ([what is in it, and what isn't](building.md#sbom)), but [a scanner can read it](building.md#with-a-scanner).
It is a plain file: nothing signs it. The manifest, next to it in the release, has its sha256, and names the source commit, which the SBOM doesn't.

### What is checked

Only images that this run promoted are released, so each has booted and passed its tests on EC2. `promote.sh` reads the
image's sha256 from the tags of the AMI it promotes, and puts it in an annotation of its own job. Writing there takes
`checks: write`, which no job in `build.yml` has a token for; the runner does it for the job itself. So code that runs in another
job, such as a package's install script in a build, can't pass its own image off as promoted. An artifact would not do for this:
any job of a run can upload one with any name.

The image itself is an artifact, so it is treated as untrusted data. The job compares the sha256 with the file after
compressing and unpacking it. An image that doesn't match, or that anything else goes wrong with, is left out, and the run ends
red. The others are still released: each image has an equal part of the job's 45 minutes, and can't use up more. Only if GitHub
is so slow that the job as a whole runs out of time, there is no release, and a re-run makes it.

So the image file is the one that became the AMI. What is **not** checked yet:

- **The manifest and the SBOM, and so the notes.** They come from the build job's artifact. The job checks that the manifest names this image,
  sha256 and commit and a build time within this run, and that each field that the notes use has a valid form, and that the SBOM is
  the one that the manifest names, a JSON object with at most 2000 packages, and describes an image with this sha256. It does not check that the
  packages, versions and CVEs in them are true. Another job of the same run that is compromised could replace that artifact by one
  with the same image and another manifest and SBOM. `SHA256SUMS` then has the sha256 of those, and the next release is compared
  with it.
- **The build.** The same job could have replaced the image before it became an AMI, and a malicious package in the build
  can put anything in it. Such an image only has to pass the tests.
- **That only a job itself can write its annotations.** The permissions say so, but GitHub's documentation doesn't promise it.

The job has `contents: write` and may read the run's jobs, artifacts and annotations. It has no AWS credentials and no OIDC
token. A fork needs no setup, other than promotion ([pipeline.md](pipeline.md#set-it-up-in-your-own-account)).

### What a second build proves

CI [builds every image twice](pipeline.md#second-build), and [anyone can do so](building.md#repeat-a-build) from a released manifest. The same sha256 means that the
image is what this repository's build files make of the packages in that snapshot, and that neither machine added anything of its own. In CI both
are GitHub's; a build of your own adds one that isn't. It does not mean:

- that **the packages are good**. A malicious package is in both builds;
- that **the release was checked for it**. The release job doesn't look at the result, and publishes an image whose second build differed or
  couldn't be made. Look at the `rebuild` jobs of the run that the release names, or build it yourself;
- that **the released file is the image that was compared**. The second build compares its sha256 with the one that the first build's manifest claims,
  and downloads the first image only if they differ. So a compromised build leg could put one sha256 in its manifest and ship another image. To
  check that, compare the sha256 in the run's "Second build" notice with that of the released image itself: `zstd -dc <name>.raw.zst | sha256sum`.
  `SHA256SUMS` can't tell, because it has the sha256 of the compressed file;
- that **the rest of the manifest is true**. Nothing else in it is compared, except the sha256 of the SBOM. If you built the image yourself, your own manifest has the packages;
- anything about **who** built it: there is no signature or attestation.

### Re-runs

**A published release is never changed**, except that old image files are deleted. Until all its files are there, a release is
a draft with the tag `draft-<run id>`. A re-run deletes its own run's draft and starts again. If the run's release is published
already, a re-run does nothing. If it built or promoted other images than those, it says which are left for the next run.

A draft of a run that nobody re-runs stays. Only people who can write to the repository see it, and they can delete it.

### Latest

GitHub's "latest" is the release with the newest build, not the one that was published last. An older run that finishes
later, also on the same day, doesn't become "latest". If newer files of the same day are there, its own image files are
deleted at once: the build time decides that too. Two runs that publish at the same time can both take theirs for the newest,
so each checks afterwards which release GitHub has as the latest, and corrects that. If a run is stopped just before that check, the
next run's corrects it. The latest release can lack an image: one that failed in that run.

### Storage

Of each image, the files of the newest 4 days on which it was built are kept (`KEEP_IMAGES` in `publish/release.py`), and of
each day only the newest. With only the weekly runs that is four weeks. Several manual runs on one day count as one, but
runs on four days of a week push out the older weeks. An image that wasn't released for a while keeps its last files. All images of one day are about 1.6 GB. The notes, manifests, SBOMs, `changes.json` and checksums of all releases stay.

### More files per image

Another file per image belongs in the list that `image_files()` in `publish/release.py` returns, as the SBOM does. Those files are uploaded
and get their line in `SHA256SUMS`.

To see the notes of a release as Markdown again, for example after changing how they look:

    gh release download <tag> --pattern changes.json && publish/release.py notes changes.json <tag>
