# Release notes and downloads

Two places say what changed in the images, from the same comparison ([metrics/changes.py](../metrics/changes.py)):

- [The metrics page](https://stouwe.github.io/sal-ami/), for every build of `main` that passed its EC2 test, compared with
  that image's build before it.
- [GitHub Releases](https://github.com/stouwe/sal-ami/releases), for every weekly or manual run, compared with the last
  release that has the same image. So a release also has what changed in the pushes since then. The images are there to
  download.

## What the notes say

- **Upgrades, per source package.** A kernel upgrade is one line, `linux-aws 7.0.0-1021.21 → 7.0.0-1022.22`, although its
  package names contain the version. Ubuntu's `linux-meta-*` and `linux-signed-*` are left out if they only follow it.
- **Added and removed packages**, by the name you install them with.
- **The CVEs each upgrade fixes**, and the change in disk use.

### Where the CVEs come from

From the package's own changelog, where Ubuntu's and Debian's maintainers name the CVEs of a security update. The images
leave the changelogs out, but the `.deb` files that the build downloads have them. The build
([lib/sources.py](../lib/sources.py)) writes the CVE ids of each source package's newest 20 changelog entries to
`manifest.json`, under `sources`. The notes list those of the entries after the old version. This takes a build 3 seconds
and no extra downloads. The distributions' changelog servers were no alternative: on 2026-12-24, Debian's had no changelog for
the versions of `sudo` and the kernel that were in that day's image.

How complete that is, checked against Debian's security tracker for the upgrades of the Debian image between 2026-11-16 and
2026-12-24:

| | Fixed according to the tracker | Named in the notes |
|---|---|---|
| The kernel | 1775 | 299 |
| The 13 other packages | 77 | 75 |

- **Fixed but not named: missing.** Kernel uploads take over many upstream fixes at once, and their changelogs give a CVE id for only some.
- **Named but not fixed there: listed anyway.** An entry can mention a CVE for another reason, such as a correction of an earlier fix.
  This comparison found none.
- **"CVEs unknown"** means that there was no changelog, or that it doesn't go back to the old version. Ubuntu cuts them at
  10 entries. If the part that is there names CVEs, those are listed, "and possibly more".
- **"Names no CVEs"** means just that. It is not a promise that nothing was fixed.

To compare two builds yourself (it needs `dpkg`):

    metrics/changes.py diff old/manifest.json new/manifest.json

## A release

The `release` job in `build.yml` runs after promotion, in weekly and manual runs on `main`, not for every push. It runs
[publish/release.py](../publish/release.py). The tag is the date the run started, such as `2026-12-28`. Each image has two files:

- `sal-ami-<distro>-<release>-<arch>-<date>.raw.zst`: the disk image, about 150 MiB. `zstd -d` makes it 1 GiB again;
- `sal-ami-<distro>-<release>-<arch>-<date>.manifest.json`: its packages, versions, source commit and sha256.

`SHA256SUMS` covers all files. `changes.json` has the data that the notes were made from, with every CVE; the notes
themselves show 10 per package.

**What is checked.** Only images that this run promoted are released, so each has booted and passed its tests on EC2. The job
treats the other jobs' artifacts as untrusted data. `promote.sh` reads the image's sha256 from the tags of the AMI it
promotes and hands it over in `promote.json`. The job compares it with the manifest, and with the file after compressing
and unpacking it. An image that doesn't match is left out, and the run ends red. The others are still released.

**Re-runs.** The release is a draft until all its files are there. If the job stops halfway, re-running it completes the
draft. An image that is on the release already is skipped. A second run on the same day replaces the images
it has newer builds of, and never puts an older one back.

**Storage.** The newest 4 releases (`KEEP_IMAGES` in `publish/release.py`) keep their image files, about 1.6 GB each. Older
ones keep the notes, manifests, `changes.json` and checksums.

**More files per image**, such as an SBOM, belong in the list that `image_files()` in `publish/release.py` returns. They are
then uploaded and get their line in `SHA256SUMS`.

The job has `contents: write`, no AWS credentials and no OIDC token. A fork needs no setup, other than promotion
([pipeline.md](pipeline.md#set-it-up-in-your-own-account)).

To see the notes of a release as Markdown again, for example after changing how they look:

    gh release download <tag> --pattern changes.json && publish/release.py notes changes.json
