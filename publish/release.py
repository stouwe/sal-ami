#!/usr/bin/env python3
"""Puts this run's promoted images on a GitHub Release, to download, with release notes (doc/releases.md).

Usage: publish/release.py <directory with promote-<image>/promote.json>
       publish/release.py notes <changes.json>      prints the notes of a release, from its changes.json
Env:   GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_SHA, GH_TOKEN (contents: write, actions: read)
       KEEP_IMAGES (default 4), RETRY_DELAY (seconds, default 10)
Needs gh, zstd and dpkg.

One release per day, tagged with the date the run started. It is a draft until all files are there. A re-run, or
another run on that day, only replaces images that are older than its own. The artifacts are untrusted data: an image
is released only if its file has the sha256 that promote.sh read from the promoted AMI's tags.
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "metrics"))
import changes  # noqa: E402

# Releases that keep their image files, about 1.6 GB each; older ones keep the notes, manifests and checksums. Four weeks:
# enough to go back to an image from before a problem somebody found late. GitHub sets no limit on the total.
KEEP_IMAGES = int(os.environ.get("KEEP_IMAGES") or 4)

TAG = re.compile(r"20[0-9]{2}-[01][0-9]-[0-3][0-9]")
SHA256 = re.compile(r"[0-9a-f]{64}")
AMI = re.compile(r"ami-[0-9a-f]{8,17}")
MAX_IMAGE = 4 << 30   # bytes, unpacked
MAX_BODY = 100_000    # characters; GitHub's limit is 125,000
LEVEL = ["-12", "--long=27"]   # -19 makes files 5% smaller in three times the time; 27: the most that zstd unpacks without an extra option


def log(message):
    print(message, flush=True)


def gh(*args, output=None, tries=3):
    """gh's output, or None after writing it to the file `output`. Retries, so only for calls that can be repeated."""
    for attempt in range(1, tries + 1):
        with open(output, "wb") if output else tempfile.TemporaryFile() as f:
            if subprocess.run(["gh", *args], stdout=f).returncode == 0:
                if output:
                    return None
                f.seek(0)
                return f.read().decode()
        if attempt == tries:
            sys.exit(f"::error::gh {args[0]} {args[1]} failed")
        time.sleep(attempt * int(os.environ.get("RETRY_DELAY") or 10))


def json_lines(*args):
    return [json.loads(line) for line in gh(*args).splitlines()]


# --- Notes ---

def mib(n):
    return f"{n / 1048576:.0f} MiB"


def cve_link(cve, distro):
    site = "security-tracker.debian.org/tracker" if distro.startswith("debian") else "ubuntu.com/security"
    return f"[{cve}](https://{site}/{cve})"


def upgrade_line(u, distro, max_cves):
    old = f"{u['from_source']} {u['from']}" if "from_source" in u else u["from"]
    new = f"{u['source']} {u['to']}" if "from_source" in u else u["to"]
    line = f"- **{u['source']}** `{old}` → `{new}`"
    cves = u["cves"]
    if u.get("downgraded"):
        return line + " (an older version)"
    if cves is None:
        return line + ": CVEs unknown"
    if not cves:
        return line + ": names no CVEs"
    shown = [cve_link(c, distro) for c in cves[:max_cves]]
    if len(cves) > len(shown):
        shown.append(f"{len(cves) - len(shown)} {'more ' if shown else ''}CVEs, listed in `changes.json`")
    return line + ": " + ", ".join(shown) + (" and possibly more" if u.get("more") else "")


def change_lines(r, max_cves):
    if r["previous"] is None:
        return ["The first release of this image."]
    lines = [upgrade_line(u, r["distro"], max_cves) for u in r["upgraded"]]
    lines += [f"- {word}: " + ", ".join(f"{p['package']} `{p['version']}`" for p in r[key])
              for word, key in (("Added", "added"), ("Removed", "removed")) if r[key]]
    return lines or ["No package changes."]


def title_case(name):
    return " ".join(w.capitalize() for w in name.split("-"))


def notes(data, repo, max_cves=10):
    url = f"https://github.com/{repo}"
    images = data["images"]
    out = [f"""\
Small Ubuntu and Debian server images for AWS EC2, by [sal-ami]({url}#readme). They fit on a 1 GiB volume; the official
images need 8 GiB. They have the distribution's own kernel and packages, `apt`, systemd and SSH, and leave out what a
server on EC2 can do without ([what is missing]({url}#readme)).

These were built on {data["tag"]} with the packages of that day. Each one booted on a real EC2 instance and passed its
tests there before it was released.

| Image | Download | Unpacked, disk used | Packages | AMI |
|---|---|---|---|---|"""]
    for r in images:
        out.append(f"| {title_case(r['distro'])} {r['release']} {r['arch']} | `{file_prefix(r, data['tag'])}.raw.zst`, {mib(r['download_bytes'])} "
                   f"| {mib(r['image_bytes'])}, {mib(r['used_bytes'])} | {r['package_count']} | `{r['name']}` |")
    out.append("""
`arm64` is for Graviton instances. The `.manifest.json` files list the packages of each image.

## What changed

Since the last release that has the same image. The CVEs are the ones that the distribution's changelog names for the
new versions. One that is fixed without being named is missing here; kernels fix many more than their changelogs name.""")

    families = {}
    for r in images:
        families.setdefault((r["distro"], r["release"]), []).append(r)
    for (distro, release), records in families.items():
        out.append(f"\n### {title_case(distro)} {release}")
        groups = {}   # images with the same changes, e.g. amd64 and arm64, only once
        for r in records:
            groups.setdefault("\n".join(change_lines(r, max_cves)), []).append(r)
        for text, group in groups.items():
            sizes = ", ".join(f"{r['arch']} (since {r['previous']}, disk used {r['used_bytes_change'] / 1048576:+.1f} MiB)"
                              if r["previous"] else r["arch"] for r in group)
            out.append(f"\n{sizes}:\n\n{text}")

    r = images[0]
    image, prefix = changes.image_of(r), file_prefix(r, data["tag"])
    out.append(f"""
## Use an image

The AMIs are private to the AWS account that builds them. To get one in your own account, download the image and
register it as an AMI there. That needs AWS credentials, `gh`, `zstd`, `jq` and
[coldsnap](https://github.com/awslabs/coldsnap). For {title_case(r['distro'])} {r['release']} on {r['arch']}:

    git clone {url} && cd {repo.split("/")[1]}
    gh release download {data["tag"]} --repo {repo} --pattern '{prefix}.*' --pattern SHA256SUMS
    sha256sum --check --ignore-missing SHA256SUMS
    mkdir -p out/{image}
    zstd -d {prefix}.raw.zst -o out/{image}/image.raw
    cp {prefix}.manifest.json out/{image}/manifest.json
    AWS_REGION=<region> publish/publish.sh {r['distro']} {r['release']} {r['arch']}

The last command prints the AMI id. The images boot with UEFI only, on Nitro instance types. How to log in, and what
else to know: [README]({url}#get-an-ami).

In the account that builds the AMIs, the newest one of an image is in an SSM parameter:

    aws ssm get-parameter --name /sal-ami/{r['distro']}/{r['release']}/{r['arch']}/latest --query Parameter.Value --output text

Only the newest {KEEP_IMAGES} releases keep their image files. The notes, manifests and checksums stay.""")
    # GitHub shows a line break in a release's text as one: undo those inside the paragraphs above.
    text = re.sub(r"(?<=[^\n|])\n(?=[\w`(\[])", " ", "\n".join(out)) + "\n"
    if len(text) <= MAX_BODY:
        return text
    if max_cves:
        return notes(data, repo, max_cves // 4)   # 10, 2, 0
    return text[:MAX_BODY].rsplit("\n", 1)[0] + "\n\nThe rest didn't fit here; `changes.json` has everything.\n"


# --- Release ---

def file_prefix(r, tag):
    return f"sal-ami-{changes.image_of(r)}-{tag}"


def promoted_images(directory):
    """What promote.sh says it promoted in this run, per image of images.json."""
    found, bad = [], False
    for i in json.loads(Path(os.environ.get("IMAGES") or ROOT / "images.json").read_text()):
        image = changes.image_of(i)
        path = Path(directory) / f"promote-{image}/promote.json"
        if not path.exists():
            log(f"{image}: not promoted in this run")
            continue
        try:
            p = changes.load(path)
            changes.text(p.get("image_id"), AMI, "image_id")
            if p.get("status") != "promoted":   # superseded: main moved on
                log(f"{image}: status {json.dumps(p.get('status'))[:80]}, not promoted")
                continue
            sha = changes.text(p.get("image_sha256"), SHA256, "image_sha256")
            name = re.compile(rf"sal-ami-{re.escape(image)}-[0-9]{{8}}-[0-9]{{6}}-{sha[:12]}")
            found.append(i | {"name": changes.text(p.get("name"), name, "AMI name"), "image_sha256": sha})
        except (changes.Invalid, OSError) as e:
            log(f"::error title=Not released: {image}::promote.json: {e}")
            bad = True
    return found, bad


def releases(repo):
    """Our releases, drafts too, newest first."""
    rows = json_lines("api", "--paginate", f"repos/{repo}/releases?per_page=100", "--jq",
                      ".[] | {tag: .tag_name, draft, assets: [.assets[] | {id, name, uploaded: (.state == \"uploaded\")}]}")
    return sorted((r for r in rows if TAG.fullmatch(r["tag"])), key=lambda r: r["tag"], reverse=True)


def asset(release, name):
    return next((a["id"] for a in release["assets"] if a["name"] == name and a["uploaded"]), None)


def download_asset(repo, asset_id, path):
    gh("api", "-H", "Accept: application/octet-stream", f"repos/{repo}/releases/assets/{asset_id}", output=path)
    return path


def sha256(stream):
    return hashlib.file_digest(stream, "sha256").hexdigest()


def image_files(repo, run, image, prefix, work):
    """Downloads the image's artifact, checks that it is the promoted image and writes the files to release for it.
    Returns its manifest and those files. More files per image (an SBOM, provenance) belong in that list: everything
    in it is uploaded and gets a line in SHA256SUMS."""
    name = f"image-{changes.image_of(image)}"
    artifacts = json_lines("api", f"repos/{repo}/actions/runs/{run}/artifacts?per_page=100&name={name}", "--jq",
                           f".artifacts[] | select(.name == \"{name}\" and (.expired | not)) | {{id}}")
    if not artifacts:
        raise changes.Invalid(f"no artifact {name}, or it expired")
    archive, packed, manifest_file = work / "artifact.zip", work / f"{prefix}.raw.zst", work / f"{prefix}.manifest.json"
    # A re-run of the build may have left more than one: the newest. The checks below find out if it is another image.
    gh("api", f"repos/{repo}/actions/artifacts/{max(a['id'] for a in artifacts)}/zip", output=archive)
    try:
        with zipfile.ZipFile(archive) as z:
            if z.getinfo("manifest.json").file_size > changes.MAX_BYTES or z.getinfo("image.raw").file_size > MAX_IMAGE:
                raise changes.Invalid("the artifact's files are too large")
            manifest_file.write_bytes(z.read("manifest.json"))
            manifest = changes.load(manifest_file)
            want = {k: image[k] for k in ("distro", "release", "arch", "image_sha256")} | {"source_commit": os.environ["GITHUB_SHA"]}
            for key, value in want.items():
                changes.need(manifest.get(key) == value, f"{key} in the manifest", manifest.get(key))
            size = z.getinfo("image.raw").file_size
            with z.open("image.raw") as raw, \
                 subprocess.Popen(["zstd", "-q", "-f", "-T0", *LEVEL, f"--stream-size={size}", "-o", packed], stdin=subprocess.PIPE) as p:
                shutil.copyfileobj(raw, p.stdin, 1 << 20)
            if p.returncode:
                raise OSError("zstd failed")
    except (zipfile.BadZipFile, KeyError) as e:
        raise changes.Invalid(f"unexpected artifact: {json.dumps(str(e))[:80]}") from None
    archive.unlink()
    # Of what people will unpack, so this also covers the compression.
    with subprocess.Popen(["zstd", "-q", "-d", "-c", packed], stdout=subprocess.PIPE) as p:
        unpacked = sha256(p.stdout)
    if p.returncode or unpacked != image["image_sha256"]:
        raise changes.Invalid(f"image.raw is not the promoted AMI's image: its sha256 is {unpacked}")
    return manifest, [packed, manifest_file]


def baseline(repo, image, earlier, work):
    """(tag, state) of the last release before this one that has the image, or (None, None)."""
    for release in earlier:
        if a := asset(release, f"{file_prefix(image, release['tag'])}.manifest.json"):
            try:
                if s := changes.state(changes.load(download_asset(repo, a, work / "baseline.json"))):
                    return release["tag"], s
            except changes.Invalid as e:
                log(f"::warning title=No comparison with {release['tag']}: {changes.image_of(image)}::{e}")
    return None, None


def describe(image, manifest, files, repo, earlier, work):
    """The image's entry in changes.json."""
    new = changes.state(manifest)
    if new is None:
        raise changes.Invalid("the manifest has no source packages")
    previous, old = baseline(repo, image, earlier, work)
    return image | {
        "commit": os.environ["GITHUB_SHA"], "run": int(os.environ["GITHUB_RUN_ID"]), "time": new["time"],
        "image_bytes": changes.integer(manifest.get("image_bytes"), MAX_IMAGE, "image_bytes"),
        "download_bytes": files[0].stat().st_size, "used_bytes": new["used_bytes"],
        "package_count": changes.integer(manifest.get("package_count"), 10**5, "package_count"),
        "previous": previous,
    } | (changes.diff(old, new) if old else {})


def release_images(directory, work):
    repo, run = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_RUN_ID"]
    promoted, failed = promoted_images(directory)
    if not promoted:
        log("::notice title=No release::No image was promoted in this run")
        return failed
    # From GitHub, not from an artifact, and the same in every attempt of the run.
    tag = changes.text(gh("api", f"repos/{repo}/actions/runs/{run}", "--jq", ".created_at").strip()[:10], TAG, "run date")
    all_releases = releases(repo)
    current = next((r for r in all_releases if r["tag"] == tag), None)
    earlier = [r for r in all_releases if r["tag"] < tag and not r["draft"]]

    entries, sums = {}, {}
    if current and (a := asset(current, "changes.json")) and (b := asset(current, "SHA256SUMS")):
        entries = {changes.image_of(e): e for e in json.loads(download_asset(repo, a, work / "changes.json").read_text())["images"]}
        sums = {name: digest for digest, name in (line.split() for line in download_asset(repo, b, work / "SHA256SUMS").read_text().splitlines())}

    new = False
    for image in promoted:
        name, prefix = changes.image_of(image), file_prefix(image, tag)
        # AMI names sort by build time.
        if name in entries and entries[name]["name"] >= image["name"] and all(asset(current, f) for f in sums if f.startswith(f"{prefix}.")):
            log(f"{name}: {entries[name]['name']} is on release {tag} already")
            continue
        try:
            manifest, files = image_files(repo, run, image, prefix, work)
            entry = describe(image, manifest, files, repo, earlier, work)
        except (changes.Invalid, OSError) as e:   # the other images still go on
            log(f"::error title=Not released: {name}::{e}")
            failed = True
            continue
        if not current:
            current = {"tag": tag, "draft": True, "assets": []}
            # Not retried: if it was created after all, a re-run of the job finds it.
            gh("release", "create", tag, "--repo", repo, "--draft", "--target", os.environ["GITHUB_SHA"],
               "--title", f"Images of {tag}", "--notes", "Not complete yet.", tries=1)
        log(f"{name}: uploading {image['name']}, {mib(entry['download_bytes'])}")
        gh("release", "upload", tag, "--repo", repo, "--clobber", *map(str, files))
        for f in files:
            with open(f, "rb") as stream:
                sums[f.name] = sha256(stream)
            f.unlink()
        entries[name] = entry
        new = True

    # A draft with everything in it: the job stopped just before publishing.
    if new or (entries and current["draft"]):
        data = {"tag": tag, "images": [entries[k] for k in sorted(entries)]}
        (work / "changes.json").write_text(json.dumps(data, indent=1) + "\n")
        with open(work / "changes.json", "rb") as stream:
            sums["changes.json"] = sha256(stream)
        (work / "SHA256SUMS").write_text("".join(f"{sums[f]}  {f}\n" for f in sorted(sums)))
        (work / "notes.md").write_text(notes(data, repo))
        gh("release", "upload", tag, "--repo", repo, "--clobber", str(work / "changes.json"), str(work / "SHA256SUMS"))
        newest = not any(r["tag"] > tag and not r["draft"] for r in all_releases)
        gh("release", "edit", tag, "--repo", repo, "--draft=false", f"--latest={str(newest).lower()}",
           "--title", f"Images of {tag}", "--notes-file", str(work / "notes.md"))
        log(f"::notice title=Released::https://github.com/{repo}/releases/tag/{tag}")

    for release in releases(repo)[KEEP_IMAGES:]:
        for a in release["assets"]:
            if a["name"].startswith("sal-ami-") and a["name"].endswith(f"-{release['tag']}.raw.zst"):
                log(f"{release['tag']}: deleting {a['name']}")
                gh("api", "-X", "DELETE", f"repos/{repo}/releases/assets/{a['id']}")
    return failed


def main():
    match sys.argv[1:]:
        case ["notes", path]:
            print(notes(changes.load(path), os.environ.get("GITHUB_REPOSITORY") or "stouwe/sal-ami"), end="")
        case [directory]:
            with tempfile.TemporaryDirectory(dir=os.environ.get("RUNNER_TEMP")) as work:
                if release_images(directory, Path(work)):
                    sys.exit(1)
        case _:
            sys.exit(__doc__)


if __name__ == "__main__":
    main()
