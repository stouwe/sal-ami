#!/usr/bin/env python3
"""Puts this run's promoted images on a GitHub Release, to download, with release notes (doc/releases.md).

Usage: publish/release.py
       publish/release.py notes <changes.json> [tag]      prints the notes of a release, from its changes.json
Env:   GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_SHA, GH_TOKEN (contents: write; actions and checks: read)
       KEEP_IMAGES (default 4), RETRY_DELAY (seconds, default 10), IMAGE_TIME (seconds, default 38 minutes)
Needs gh and zstd.

Every run makes a release of its own, and a published release is never changed, except that old image files are
deleted. Until all files are there it is a draft with the tag draft-<run id>. What was promoted, and with which sha256,
comes from the promote jobs' annotations, which no other job can write. The artifacts are untrusted data: the image file
is checked against that sha256, but the manifest only for its form and for being of this image and run, and the SBOM only
for being the one the manifest names, a JSON object with a limited number of packages, and of this image (doc/releases.md).
"""
import calendar
import contextlib
import hashlib
import itertools
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "metrics"))
import changes  # noqa: E402

# Files kept per image, one per day: about 1.6 GB per day's release. With the weekly runs that is four weeks: enough to
# go back to an image from before a problem somebody found late. GitHub sets no limit on the total.
KEEP_IMAGES = int(os.environ.get("KEEP_IMAGES") or 4)

TAG = re.compile(r"(20[0-9]{2}-[01][0-9]-[0-3][0-9])(?:\.([1-9][0-9]*))?")   # 2026-12-28, then 2026-12-28.2
# The files are named after the AMI. Groups: AMI name, image, build date, kind.
FILE = re.compile(r"(sal-ami-([a-z0-9.-]+)-([0-9]{8})-[0-9]{6}-[0-9a-f]{12})\.(raw\.zst|manifest\.json|spdx\.json)")
MAX_IMAGE = 4 << 30   # bytes, unpacked
MAX_ZIP = 1 << 30     # bytes of an image's artifact; they are about 200 MB
IMAGE_TIME = int(os.environ.get("IMAGE_TIME") or 38 * 60)   # seconds for all images together, each an equal part; the job in build.yml has 45 minutes
CLOCKS = 600          # seconds that the clocks of two runners may differ
MAX_BODY = 100_000    # characters; GitHub's limit is 125,000
LEVEL = ["-12", "--long=27"]   # -19 makes files 5% smaller in three times the time; 27: the most that zstd unpacks without an extra option


def log(message):
    print(message, flush=True)


class GhError(Exception):
    pass


class OutOfTime(Exception):
    pass


def out_of_time(*_):
    raise OutOfTime("it took too long")


def gh(*args, output=None, tries=3):
    """gh's output, or None after writing it to the file `output`. Retries, so only for calls that can be repeated."""
    for attempt in range(1, tries + 1):
        with open(output, "wb") if output else tempfile.TemporaryFile() as f:
            try:
                done = subprocess.run(["gh", *args], stdout=f, timeout=600).returncode == 0
            except subprocess.TimeoutExpired:
                done = False
            if done:
                if output:
                    return None
                f.seek(0)
                return f.read().decode()
        if attempt < tries:
            time.sleep(attempt * int(os.environ.get("RETRY_DELAY") or 10))
    raise GhError(f"gh {args[0]} {args[1]} failed")


def json_lines(*args):
    return [json.loads(line) for line in gh(*args).splitlines()]


def problem(e):
    """An exception as one line that is safe to print."""
    return str(e) if isinstance(e, (GhError, OutOfTime)) else changes.problem(e)


# --- Notes ---

def mib(n):
    return f"{n / 1048576:.0f} MiB"


def cve_link(cve, distro):
    site = "security-tracker.debian.org/tracker" if distro.startswith("debian") else "ubuntu.com/security"
    return f"[{cve}](https://{site}/{cve})"


def upgrade_line(u, distro, max_cves):
    old = f"{u['from_source']} {u['from']}" if "from_source" in u else u["from"]
    new = f"{u['source']} {u['to']}" if "from_source" in u else u["to"]
    line = f"- `{u['source']}` `{old}` → `{new}`"   # in code spans, or GitHub makes links of names like www.example.com
    cves = u["cves"]
    if cves is None:
        return line + ": CVEs unknown"
    if not cves:
        return line + ": names no CVEs"
    shown = [cve_link(c, distro) for c in cves[:max_cves]]
    if len(cves) > len(shown):
        shown.append(f"{len(cves) - len(shown)} {'more ' if shown else ''}CVEs, listed in `changes.json`")
    return line + ": " + ", ".join(shown)


def change_lines(r, max_cves):
    if r["previous"] is None:
        return ["The first release of this image."]
    lines = [upgrade_line(u, r["distro"], max_cves) for u in r["upgraded"]]
    lines += [f"- {word}: " + ", ".join(f"`{p['package']} {p['version']}`" for p in r[key])
              for word, key in (("Added", "added"), ("Removed", "removed")) if r[key]]
    return lines or ["No package changes."]


def title_case(name):
    return " ".join(w.capitalize() for w in name.split("-"))


def notes(data, repo, tag, max_cves=10):
    url = f"https://github.com/{repo}"
    images = data["images"]
    out = [f"""\
Small Ubuntu and Debian server images for AWS EC2, by [sal-ami]({url}#readme). They fit on a 1 GiB volume; the official
images need 8 GiB. They have the distribution's own kernel and packages, `apt`, systemd and SSH, and leave out what a
server on EC2 can do without ([what is missing]({url}#readme)).

Each image has the newest packages of the time it was built. It booted on a real EC2 instance and passed its tests there
before it was released, by [this run]({url}/actions/runs/{data["run"]}).

| Image | Built (UTC) | File, named after the AMI | Size | Unpacked | Disk used | Packages |
|---|---|---|---|---|---|---|"""]
    for r in images:
        out.append(f"| {title_case(r['distro'])} {r['release']} {r['arch']} | {r['time'][:16].replace('T', ' ')} | `{r['name']}.raw.zst` "
                   f"| {mib(r['download_bytes'])} | {mib(r['image_bytes'])} | {mib(r['used_bytes'])} | {r['package_count']} |")
    out.append(f"""
`arm64` is for Graviton instances. The `.manifest.json` files list the packages of each image.
The `.spdx.json` files list them in the format of other tools: an SBOM in SPDX 2.3, with a package URL for each package,
and also the parts of the image that are not an installed package ([more]({url}/blob/main/doc/releases.md#the-sbom)).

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
    image, name = changes.image_of(r), r["name"]
    out.append(f"""
## Use an image

The AMIs are private to the AWS account that builds them. To get one in your own account, download the image and
register it as an AMI there. That needs AWS credentials, `gh`, `zstd`, `jq` and
[coldsnap](https://github.com/awslabs/coldsnap). For {title_case(r['distro'])} {r['release']} on {r['arch']}:

    git clone {url} && cd {repo.split("/")[1]}
    gh release download {tag} --repo {repo} --pattern '{name}.*' --pattern SHA256SUMS
    sha256sum --check --ignore-missing SHA256SUMS
    mkdir -p out/{image}
    zstd -d {name}.raw.zst -o out/{image}/image.raw
    cp {name}.manifest.json out/{image}/manifest.json
    AWS_REGION=<region> publish/publish.sh {r['distro']} {r['release']} {r['arch']}

The last command prints the AMI id. The images are for Nitro instance types, not for Xen ones. How to log in, and what
else to know: [README]({url}#get-an-ami).

In the account that builds the AMIs, the newest one of an image is in an SSM parameter:

    aws ssm get-parameter --name /sal-ami/{r['distro']}/{r['release']}/{r['arch']}/latest --query Parameter.Value --output text

Of each image, the files of the newest {KEEP_IMAGES} days on which it was built are kept, and of a day only the newest. The
notes, manifests, SBOMs and checksums of older releases stay.""")
    # GitHub shows a line break in a release's text as one: undo those inside the paragraphs above.
    text = re.sub(r"(?<=[^\n|])\n(?=[\w`(\[])", " ", "\n".join(out)) + "\n"
    if len(text) <= MAX_BODY:
        return text
    if max_cves:
        return notes(data, repo, tag, max_cves // 4)   # 10, 2, 0
    return text[:MAX_BODY].rsplit("\n", 1)[0] + "\n\nThe rest didn't fit here; `changes.json` has everything.\n"


# --- Release ---

def promoted_images(repo, run):
    """What promote.sh says it promoted in this run, per image of images.json, and whether something was wrong.
    It says so in an annotation of its job. An artifact could come from any job of the run: a name is all it has."""
    # per_page: GitHub is slow to list the jobs of a re-run, and a page of 100 times out (publish/upstream-leg.sh).
    jobs = json_lines("api", "--paginate", f"repos/{repo}/actions/runs/{run}/jobs?per_page=20&filter=all", "--jq",
                      '.jobs[] | select(.conclusion == "success") | {id, name}')   # all attempts of the run
    found, bad = [], False
    for i in json.loads(Path(os.environ.get("IMAGES") or ROOT / "images.json").read_text()):
        image, title = changes.image_of(i), f"{i['distro']} {i['release']} {i['arch']}"
        try:
            ids = [j["id"] for j in jobs if j["name"] == f"promote {title}"]
            said = [a for job in ids for a in json_lines("api", "--paginate", f"repos/{repo}/check-runs/{job}/annotations?per_page=100",
                                                         "--jq", ".[] | {title, message}")]
            if ids and not said:   # it always says something: also when it did nothing, or main moved on
                raise changes.Invalid("its promote job succeeded without saying what it did")
            names = {}
            for a in said:
                if a["title"] == f"Promoted {title}":
                    m = re.fullmatch(rf"ami-[0-9a-f]{{8,17}} (sal-ami-{re.escape(image)}-[0-9]{{8}}-[0-9]{{6}}-([0-9a-f]{{12}})) sha256 (\2[0-9a-f]{{52}})", a["message"])
                    changes.need(m, "promotion", a["message"])
                    names[m[1]] = m[3]
            if names:
                name = max(names)   # they sort by build time; more than one if the whole run was run again
                found.append(i | {"name": name, "image_sha256": names[name]})
            else:
                log(f"{image}: not promoted in this run")
        except Exception as e:
            log(f"::error title=Not released: {image}::{problem(e)}")
            bad = True
    return found, bad


def releases(repo):
    """Our releases and drafts."""
    rows = json_lines("api", "--paginate", f"repos/{repo}/releases?per_page=100", "--jq", """.[] | {id, tag: .tag_name, draft,
        run: ([.body // "" | scan("/actions/runs/([0-9]+)\\\\)")] | first // [] | first // ""),
        assets: [.assets[] | {id, name, uploaded: (.state == "uploaded")}]}""")
    return [r for r in rows if TAG.fullmatch(r["tag"]) or r["draft"] and r["tag"].startswith("draft-")]


def newest_build(files):
    """When the newest image of a release's files was built, e.g. 20261228-052000; "" if it has none."""
    return max(("-".join(m[1].split("-")[-3:-1]) for f in files if (m := FILE.fullmatch(f))), default="")


def timestamp(value):
    """Seconds since 1970, of a time such as 2026-12-28T05:20:00Z"""
    return calendar.timegm(time.strptime(value, "%Y-%m-%dT%H:%M:%SZ"))


def tag_key(tag):
    m = TAG.fullmatch(tag)
    return (m[1], int(m[2] or 1)) if m else ("", 0)


def sha256(stream):
    return hashlib.file_digest(stream, "sha256").hexdigest()


def download_artifact(repo, run, name, max_bytes, path):
    """The run's artifact as a zip file."""
    found = json_lines("api", f"repos/{repo}/actions/runs/{run}/artifacts?per_page=100&name={name}", "--jq",
                       f".artifacts[] | select(.name == \"{name}\" and (.expired | not)) | {{id, size: .size_in_bytes}}")
    if not found:
        raise changes.Invalid(f"no artifact {name}, or it expired")
    # A re-run may have left more than one: the newest. Whether it is the right one is for the caller to check.
    newest = max(found, key=lambda a: a["id"])
    if newest["size"] > max_bytes:
        raise changes.Invalid(f"the artifact {name} is too large: {newest['size']} bytes")
    gh("api", f"repos/{repo}/actions/artifacts/{newest['id']}/zip", output=path)


@contextlib.contextmanager
def child(*args, **kwargs):
    """A process that is killed if its block is left by an exception. Popen alone waits for it then, without a limit."""
    with subprocess.Popen(*args, **kwargs) as p:
        try:
            yield p
        except BaseException:
            p.kill()
            raise


def check_sbom(path, manifest, image):
    """Is this the SBOM that the manifest names, a JSON object with at most MAX_PACKAGES packages, and does the one it describes
    have the promoted image's sha256? Not whether it is valid SPDX, or what it lists is true."""
    with open(path, "rb") as stream:
        digest = sha256(stream)
    changes.need(manifest.get("sbom_sha256") == digest, "SBOM: its sha256 is not the manifest's", digest)
    sbom = changes.load(path)
    packages = sbom.get("packages")
    changes.need(isinstance(packages, list) and len(packages) <= changes.MAX_PACKAGES, "packages in the SBOM", packages)
    main = [p for p in packages if isinstance(p, dict) and [p.get("SPDXID")] == sbom.get("documentDescribes")]
    want = [{"algorithm": "SHA256", "checksumValue": image["image_sha256"]}]
    changes.need([p.get("checksums") for p in main] == [want], "image in the SBOM", [p.get("checksums") for p in main])


def image_files(repo, run, started, image, work):
    """Downloads the image's artifact, checks that it is the promoted image and writes the files to release for it.
    Returns its manifest and those files. More files per image belong in that list, with names that start with the AMI's:
    everything in it is uploaded and gets a line in SHA256SUMS."""
    archive = work / "artifact.zip"
    packed, manifest_file, sbom_file = (work / f"{image['name']}.{kind}" for kind in ("raw.zst", "manifest.json", "spdx.json"))
    download_artifact(repo, run, f"image-{changes.image_of(image)}", MAX_ZIP, archive)
    with zipfile.ZipFile(archive) as z:
        size = z.getinfo("image.raw").file_size
        if max(z.getinfo(f).file_size for f in ("manifest.json", "sbom.spdx.json")) > changes.MAX_BYTES or size > MAX_IMAGE:
            raise changes.Invalid("the artifact's files are too large")
        manifest_file.write_bytes(z.read("manifest.json"))
        manifest = changes.load(manifest_file)
        want = {k: image[k] for k in ("distro", "release", "arch", "image_sha256")} | {"source_commit": os.environ["GITHUB_SHA"]}
        for key, value in want.items():
            changes.need(manifest.get(key) == value, f"{key} in the manifest", manifest.get(key))
        built_at = "{}{}{}-{}{}{}".format(*re.findall("[0-9]+", changes.text(manifest.get("built_at"), changes.TIME, "built_at")))
        changes.need(f"-{built_at}-" in image["name"], "built_at in the manifest", manifest["built_at"])
        # It decides the release's tag, whether it is the latest and which files are kept.
        changes.need(started - CLOCKS <= timestamp(manifest["built_at"]) <= time.time() + CLOCKS,
                     "built_at, outside the time of this run", manifest["built_at"])
        sbom_file.write_bytes(z.read("sbom.spdx.json"))
        check_sbom(sbom_file, manifest, image)
        with z.open("image.raw") as raw, \
             child(["zstd", "-q", "-f", "-T0", *LEVEL, f"--stream-size={size}", "-o", packed], stdin=subprocess.PIPE) as p:
            shutil.copyfileobj(raw, p.stdin, 1 << 20)
        if p.returncode:
            raise changes.Invalid("zstd failed")
    archive.unlink()
    # Of what people will unpack, so this also covers the compression.
    with child(["zstd", "-q", "-d", "-c", packed], stdout=subprocess.PIPE) as p:
        unpacked = sha256(p.stdout)
    if p.returncode or unpacked != image["image_sha256"]:
        raise changes.Invalid(f"image.raw is not the promoted AMI's image: its sha256 is {unpacked}")
    return manifest, [packed, manifest_file, sbom_file]


def since_last(repo, image, new, published, work):
    """The tag of the release with the image's newest build before this one, and what changed since."""
    found = [(m[1], a["id"], r["tag"]) for r in published for a in r["assets"]
             if (m := FILE.fullmatch(a["name"])) and m[2] == changes.image_of(image) and m[4] == "manifest.json" and m[1] < image["name"]]
    if not found:
        return {"previous": None}
    # Not only the last one: if that is odd, it must not stop every release after it.
    for _, asset, tag in sorted(found, reverse=True)[:3]:
        try:
            gh("api", "-H", "Accept: application/octet-stream", f"repos/{repo}/releases/assets/{asset}", output=work / "baseline.json")
            old = changes.state(changes.load(work / "baseline.json"))
            return {"previous": tag} | changes.diff(changes.need(old, "manifest: no source packages", old), new)
        except changes.Invalid as e:
            log(f"::warning title=No comparison with {tag}: {changes.image_of(image)}::{e}")
    raise changes.Invalid("can't be compared with the releases before it")


def describe(image, manifest, files, repo, published, work):
    """The image's entry in changes.json."""
    new = changes.state(manifest)
    if new is None:
        raise changes.Invalid("the manifest has no source packages")
    return image | {
        "commit": os.environ["GITHUB_SHA"], "time": new["time"],
        "image_bytes": changes.integer(manifest.get("image_bytes"), MAX_IMAGE, "image_bytes"),
        "download_bytes": files[0].stat().st_size, "used_bytes": new["used_bytes"],
        "package_count": changes.integer(manifest.get("package_count"), 10**5, "package_count"),
    } | since_last(repo, image, new, published, work)


def publish(repo, run, draft, data, sums, work):
    """Completes the draft and publishes it. Returns its tag."""
    (work / "changes.json").write_text(json.dumps(data, indent=1) + "\n")
    with open(work / "changes.json", "rb") as stream:
        sums["changes.json"] = sha256(stream)
    (work / "SHA256SUMS").write_text("".join(f"{sums[f]}  {f}\n" for f in sorted(sums)))
    gh("release", "upload", draft, "--repo", repo, "--clobber", str(work / "changes.json"), str(work / "SHA256SUMS"))

    # Exactly the files that belong there: an image that failed may have left one.
    mine = next(r for r in releases(repo) if r["draft"] and r["tag"] == draft)
    for a in mine["assets"]:
        if a["name"] not in [*sums, "SHA256SUMS"]:
            gh("api", "-X", "DELETE", f"repos/{repo}/releases/assets/{a['id']}")
    if missing := {*sums, "SHA256SUMS"} - {a["name"] for a in mine["assets"] if a["uploaded"]}:
        raise changes.Invalid(f"files missing on the draft: {', '.join(sorted(missing))}")

    # The date of the newest image, not of today: a run can be re-run days later. The second release of a day gets .2.
    day = max(r["time"] for r in data["images"])[:10]
    for attempt in range(1, 6):
        published = [r for r in releases(repo) if not r["draft"]]
        if done := next((r for r in published if r["run"] == run), None):   # it worked, but the answer got lost
            return done["tag"]
        used = {tag_key(r["tag"]) for r in published}
        number = next(n for n in itertools.count(1) if (day, n) not in used)
        tag = day if number == 1 else f"{day}.{number}"
        (work / "notes.md").write_text(notes(data, repo, tag))
        # By build time, as in delete_old_images: an older run can finish later, also on the same day.
        newest = all(newest_build(sums) > newest_build(a["name"] for a in r["assets"]) for r in published)
        try:
            # GitHub refuses a tag that another run's release took in the meantime.
            gh("release", "edit", draft, "--repo", repo, "--tag", tag, "--draft=false", f"--latest={str(newest).lower()}",
               "--title", f"Images of {tag}", "--notes-file", str(work / "notes.md"), tries=1)
            return tag
        except GhError as e:
            log(f"publishing as {tag}, attempt {attempt}: {e}")
            time.sleep(attempt * int(os.environ.get("RETRY_DELAY") or 10))
    raise GhError("could not publish the release")


def mark_latest(repo):
    """Gives the release with the newest build GitHub's "latest". Two runs that publish at the same time can both take
    theirs for the newest, and the older one may be last. Looks again after each change: another may be published meanwhile."""
    for _ in range(5):
        published = [r for r in releases(repo) if not r["draft"]]   # before asking for the latest, not after
        newest = max(published, key=lambda r: newest_build(a["name"] for a in r["assets"]))["tag"]
        if gh("api", f"repos/{repo}/releases/latest", "--jq", ".tag_name").strip() == newest:
            return
        log(f"marking {newest} as the latest release")
        gh("release", "edit", newest, "--repo", repo, "--latest")


def delete_old_images(repo):
    """Keeps, of each image, the files of the newest KEEP_IMAGES days, and of a day only the newest."""
    files = [(m[2], m[1], m[3], a["id"], r["tag"]) for r in releases(repo) if not r["draft"] for a in r["assets"]
             if (m := FILE.fullmatch(a["name"])) and m[4] == "raw.zst"]
    days = {}
    for image, name, day, asset, tag in sorted(files, reverse=True):
        kept = days.setdefault(image, set())
        if day not in kept and len(kept) < KEEP_IMAGES:
            kept.add(day)
        else:
            log(f"{tag}: deleting {name}.raw.zst")
            gh("api", "-X", "DELETE", f"repos/{repo}/releases/assets/{asset}")


def delete_drafts(repo, draft):
    for r in releases(repo):
        if r["draft"] and r["tag"] == draft:
            gh("api", "-X", "DELETE", f"repos/{repo}/releases/{r['id']}")


def release_images(work):
    """Whether everything went well."""
    repo, run = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_RUN_ID"]
    promoted, failed = promoted_images(repo, run)
    if not promoted:
        log("::notice title=No release::No image was promoted in this run")
        return not failed

    published = [r for r in releases(repo) if not r["draft"]]
    if done := next((r for r in published if r["run"] == run), None):
        have = {a["name"] for a in done["assets"]}
        left_out = [i["name"] for i in promoted if f"{i['name']}.manifest.json" not in have]
        log(f"::{'warning' if left_out else 'notice'} title=Already released::This run's release is {done['tag']}, and a published release is not changed."
            + (f" Not in it, and left for the next run: {', '.join(left_out)}" if left_out else ""))
        return not failed

    started = timestamp(gh("api", f"repos/{repo}/actions/runs/{run}", "--jq", ".created_at").strip())   # of the first attempt
    draft = f"draft-{run}"
    delete_drafts(repo, draft)   # of an earlier attempt: start again rather than find out what is missing
    # Not retried: it could make two.
    gh("release", "create", draft, "--repo", repo, "--draft", "--target", os.environ["GITHUB_SHA"],
       "--title", f"Unfinished release of run {run}", "--notes", "The files are being uploaded.", tries=1)
    entries, sums = [], {}
    signal.signal(signal.SIGALRM, out_of_time)
    for image in promoted:
        try:
            signal.alarm(IMAGE_TIME // len(promoted))
            manifest, files = image_files(repo, run, started, image, work)
            entry = describe(image, manifest, files, repo, published, work)
            log(f"{changes.image_of(image)}: uploading {image['name']}, {mib(entry['download_bytes'])}")
            gh("release", "upload", draft, "--repo", repo, "--clobber", *map(str, files))
            hashes = {}
            for f in files:
                with open(f, "rb") as stream:
                    hashes[f.name] = sha256(stream)
            signal.alarm(0)   # both of these or neither: publish() keeps the files that are in sums
            sums.update(hashes)
            entries.append(entry)
        except Exception as e:   # whatever it is, the other images still go on
            log(f"::error title=Not released: {changes.image_of(image)}::{problem(e)}")
            failed = True
        finally:
            signal.alarm(0)
        for f in work.iterdir():
            f.unlink()
    if entries:
        tag = publish(repo, run, draft, {"run": int(run), "images": entries}, sums, work)
        log(f"::notice title=Released::https://github.com/{repo}/releases/tag/{tag}")
        mark_latest(repo)
        delete_old_images(repo)
    else:
        delete_drafts(repo, draft)
    return not failed


def main():
    match sys.argv[1:]:
        case ["notes", path, *tag]:
            print(notes(json.loads(Path(path).read_text()), os.environ.get("GITHUB_REPOSITORY") or "stouwe/sal-ami", *(tag or ["<tag>"])), end="")
        case []:
            with tempfile.TemporaryDirectory(dir=os.environ.get("RUNNER_TEMP")) as work:
                try:
                    ok = release_images(Path(work))
                except Exception as e:
                    sys.exit(f"::error title=Release failed::{problem(e)}")
            sys.exit(0 if ok else 1)
        case _:
            sys.exit(__doc__)


if __name__ == "__main__":
    main()
