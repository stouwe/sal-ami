#!/usr/bin/env python3
"""What changed between two builds of an image: packages, size, and the CVEs that upgrades fix (doc/releases.md).

Usage: metrics/changes.py record <artifacts dir> <records.jsonl> <data dir>
         For each new build in records.jsonl (metrics/record.sh): compares it with the image's last build in
         <data dir>/packages/<image>.json, adds a line to <data dir>/changes.jsonl and replaces that file.
       metrics/changes.py diff <old manifest.json> <new manifest.json>
         Prints the changes as JSON.

publish/release.py uses the same functions for the release notes. Manifests are untrusted data: state() checks
every field against a type, range or pattern, and nothing else gets out of it. The limits below also bound the time
that a comparison takes: seconds, also for the worst manifests that they let through.
"""
import json
import os
import re
import sys
import time

KEEP = 30             # change records per image in changes.jsonl; the page shows the newest 10
MAX_BYTES = 2 << 20   # of a manifest; they are about 140 KB
MAX_ITEMS = 1000      # source packages (the images have about 150), changelog entries of one
MAX_PACKAGES = 2000   # of an image; they have about 220
MAX_CVES = 20_000     # read for one comparison, with repeats
MAX_CHANGES = 100_000   # bytes of JSON for one comparison: the page loads 30 of each image. A new kernel takes 6 KB

# Debian's own character sets. None of these can break out of HTML, or out of a Markdown code span or table cell.
NAME = re.compile(r"[a-z0-9][a-z0-9+.-]{0,127}")
VERSION = re.compile(r"[A-Za-z0-9][A-Za-z0-9.+:~-]{0,127}")
AMI = re.compile(r"ami-[0-9a-f]{8,17}")
ENTRY = re.compile(rf"{VERSION.pattern}( CVE-[12][0-9]{{3}}-[0-9]{{4,7}})*")
TIME = re.compile(r"20[0-9]{2}-[01][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-6][0-9]Z")


class Invalid(Exception):
    """Unexpected content. The message is safe to print: it quotes the content as JSON, on one line."""


def need(ok, what, value):
    if not ok:
        raise Invalid(f"invalid {what}: {json.dumps(value)[:80]}")
    return value


def text(value, pattern, what):
    return need(isinstance(value, str) and pattern.fullmatch(value), what, value)


def integer(value, limit, what):
    return need(type(value) is int and 0 < value <= limit, what, value)


def items(value, kind, what):
    return need(isinstance(value, kind) and len(value) <= MAX_ITEMS, what, value)


def load(path):
    """An untrusted JSON file's object."""
    if os.path.getsize(path) > MAX_BYTES:
        raise Invalid("the file is too large")
    with open(path, encoding="utf-8") as f:
        try:
            return need(isinstance(value := json.load(f), dict), "JSON object", value)
        except (ValueError, RecursionError):
            raise Invalid("the file is not JSON") from None


def changelog(value):
    """[(version, [CVE ids])], newest entry first (lib/sources.py)"""
    if value is None:
        return None
    entries = [text(e, ENTRY, "changelog entry").split(" ") for e in items(value, list, "changelog")]
    return [(version, cves) for version, *cves in entries]


def state(manifest):
    """The checked part of a manifest that changes are computed from; without "sources" (an old build) None."""
    if manifest.get("sources") is None:
        return None
    checked = {"time": text(manifest.get("built_at"), TIME, "built_at"),
               "used_bytes": integer(manifest.get("root_used_bytes"), 10**12, "root_used_bytes"),
               "sources": [{"source": text(items(s, dict, "source").get("source"), NAME, "source name"),
                            "version": text(s.get("version"), VERSION, "version"),
                            "packages": [text(p, NAME, "package name") for p in items(s.get("packages"), list, "packages")],
                            "changelog": changelog(s.get("changelog"))}
                           for s in items(manifest["sources"], list, "sources")]}
    if (n := sum(len(s["packages"]) for s in checked["sources"])) > MAX_PACKAGES:
        raise Invalid(f"{n} packages, more than {MAX_PACKAGES}")
    # The packages whose own version is not their source package's, such as Debian's rebuilds: 1.0-1+b1 of 1.0-1.
    versions = need(isinstance(value := manifest.get("packages", {}), dict), "packages", value)
    checked["versions"] = {p: text(versions[p], VERSION, "version") for s in checked["sources"] for p in s["packages"]
                           if versions.get(p, s["version"]) != s["version"]}
    return checked


def cve_key(cve):
    _, year, number = cve.split("-")
    return -int(year), -int(number)


def fixed(log, old_version):
    """The CVE ids in the changelog above the entry of old_version, with repeats. None (unknown) if it has no such entry:
    the versions don't tell which entries are new, because they don't sort in the order of the uploads."""
    for position, (version, _) in enumerate(log or []):
        if version == old_version:
            return [cve for _, cves in log[:position] for cve in cves]
    return None


def plain(package):
    """The package's name without a kernel version, so that linux-image-7.0.0-1021-aws and ...-1022-aws are the same."""
    return re.sub(r"[0-9]+\.[0-9]+\.[0-9]+([-+][0-9a-z]+)?", "*", package) if package.startswith("linux-") else package


def kernel(version):
    return re.match(r"[0-9.]*(-[0-9]+)?", version)[0]


def diff(old, new):
    """The changes between two states; Invalid if they are too many to record. Upgrades are per source package; added and
    removed are packages of the image."""
    before, after = ({plain(p): (p, s) for s in x["sources"] for p in s["packages"]} for x in (old, new))
    upgrades = {}
    for name in before.keys() & after.keys():
        a, b = before[name][1], after[name][1]
        if (a["source"], a["version"]) != (b["source"], b["version"]):
            upgrades.setdefault((b["source"], b["version"], a["source"], a["version"]), b)
    kernels = {(k[0], kernel(k[1])) for k in upgrades}
    upgraded, read = [], 0
    for (source, to, old_source, version), s in sorted(upgrades.items()):
        # Ubuntu builds a kernel from three source packages (linux-aws, linux-meta-aws, linux-signed-aws): one line.
        # The other two are for the same kernel, 7.0.0-1022, but what follows can differ: 7.0.0-1022.22+1.
        main = re.sub("^linux-(meta|signed)-", "linux-", source)
        if main != source and (main, kernel(to)) in kernels:
            continue
        u = {"source": source, "from": version, "to": to}
        if old_source != source:
            # Ubuntu's kernel for 24.04 moves from linux-aws-7.0 to linux-aws-7.3, for example. Neither the versions
            # nor the changelogs of two source packages say what is new.
            u.update(from_source=old_source, cves=None)
        else:
            cves = fixed(s["changelog"], version)
            read += len(cves or [])
            if read > MAX_CVES:
                raise Invalid(f"the changelogs of the upgrades name more than {MAX_CVES} CVEs")
            u["cves"] = None if cves is None else sorted(set(cves), key=cve_key)
        upgraded.append(u)

    def only(a, b, versions):
        return [{"package": p, "version": versions.get(p, s["version"])}
                for p, s in sorted((v for n, v in a.items() if n not in b), key=lambda v: v[0])]
    changes = {"used_bytes_change": new["used_bytes"] - old["used_bytes"], "upgraded": upgraded,
               "added": only(after, before, new["versions"]), "removed": only(before, after, old["versions"])}
    if (size := len(json.dumps(changes))) > MAX_CHANGES:
        raise Invalid(f"the changes take {size} bytes, more than {MAX_CHANGES}")
    return changes


def image_of(record):
    return f"{record['distro']}-{record['release']}-{record['arch']}"


def problem(e):
    """An exception as one line that is safe to print."""
    return str(e) if isinstance(e, Invalid) else f"{type(e).__name__}: {json.dumps(str(e))[:200]}"


def warn(title, message):
    print(f"::warning title={title}::{message}", file=sys.stderr)


def read_changes(path):
    """The change records so far. A line that can't be read is dropped: it must not keep later builds from being recorded."""
    if not os.path.exists(path):
        return []
    records, bad = [], 0
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            try:
                image_of(r := json.loads(line))
                records.append(r)
            except (ValueError, KeyError, TypeError):
                bad += 1
    if bad:
        warn("Change records lost", f"{bad} line(s) of changes.jsonl can't be read")
    return records


def last_build(path, image):
    """What an earlier run wrote about the image's last build; None if there is nothing, or nothing usable."""
    if not os.path.exists(path):
        return None
    try:
        f = load(path)
        old = state({"built_at": f.get("time"), "root_used_bytes": f.get("used_bytes"), "sources": f.get("sources"),
                     "packages": f.get("packages", {})})
        return need(old, "file: no source packages", old) | {"image_id": text(f.get("image_id"), AMI, "image_id")}
    except Invalid as e:
        warn(f"No comparison: {image}", f"its last build can't be read, starting anew: {e}")
        return None


def write(path, content):
    """All or nothing: a file cut off halfway would be committed."""
    with open(f"{path}.tmp", "w", encoding="utf-8") as f:
        f.write(content)
    os.replace(f"{path}.tmp", path)


def record(artifacts, records, data):
    lines = read_changes(f"{data}/changes.jsonl")
    with open(records, encoding="utf-8") as f:
        builds = [json.loads(line) for line in f]   # checked by metrics/record.sh, except for the packages
    # Runners' clocks differ. A build from the future would keep all later ones from being recorded.
    latest = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 600))
    files = {}
    for build in builds:
        image = image_of(build)
        path = f"{data}/packages/{image}.json"
        try:
            new = state(load(f"{artifacts}/ami-{image}/manifest.json"))
            if new is None:
                print(f"{image}: its manifest has no source packages, no changes to record", file=sys.stderr)
                continue
            need(new["time"] <= latest, "built_at, in the future", new["time"])
            old = last_build(path, image)
            if old and new["time"] <= old["time"]:
                print(f"{image}: a build of {old['time']} is recorded already, not recording that of {new['time']}", file=sys.stderr)
                continue
            # One source per line, for readable commits; without the changelogs.
            sources = ",\n".join(json.dumps({k: s[k] for k in ("source", "version", "packages")}) for s in new["sources"])
            files[path] = (f'{{"image_id": "{build["image_id"]}", "time": "{new["time"]}", "used_bytes": {new["used_bytes"]}, '
                           f'"packages": {json.dumps(new["versions"])}, "sources": [\n{sources}\n]}}\n')
            line = {k: build[k] for k in ("time", "commit", "run", "distro", "release", "arch", "image_id")}
            line["previous"] = old["image_id"] if old else None   # null: nothing to compare with
            if old:
                # If the changes are too many, the next build is still compared with this one. Otherwise one odd build
                # would keep all later ones from being recorded.
                line.update(diff(old, new))
            if not any(r.get("image_id") == build["image_id"] for r in lines):
                lines.append(line)
        except Exception as e:   # whatever it is, the other images still go on
            warn(f"Changes not recorded: {image}", problem(e))
    if not files:
        return
    kept, count = [], {}
    for line in reversed(lines):
        count[image_of(line)] = n = count.get(image_of(line), 0) + 1
        if n <= KEEP:
            kept.append(line)
    os.makedirs(f"{data}/packages", exist_ok=True)
    write(f"{data}/changes.jsonl", "".join(json.dumps(line, separators=(",", ":")) + "\n" for line in reversed(kept)))
    for path, content in files.items():
        write(path, content)


def main():
    match sys.argv[1:]:
        case ["record", artifacts, records, data]:
            record(artifacts, records, data)
        case ["diff", old, new]:
            states = [state(load(p)) for p in (old, new)]
            if None in states:
                sys.exit("a manifest without source packages: built before they were recorded")
            print(json.dumps(diff(*states), indent=2))
        case _:
            sys.exit(__doc__)


if __name__ == "__main__":
    try:
        main()
    except (Invalid, OSError) as e:
        sys.exit(f"changes.py: {e}")
