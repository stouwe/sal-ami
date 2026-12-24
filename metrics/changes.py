#!/usr/bin/env python3
"""What changed between two builds of an image: packages, size, and the CVEs that upgrades fix (doc/releases.md).

Usage: metrics/changes.py record <artifacts dir> <records.jsonl> <data dir>
         For each new build in records.jsonl (metrics/record.sh): compares it with the image's last build in
         <data dir>/packages/<image>.json, adds a line to <data dir>/changes.jsonl and replaces that file.
       metrics/changes.py diff <old manifest.json> <new manifest.json>
         Prints the changes as JSON.

publish/release.py uses the same functions for the release notes. Manifests are untrusted data: state() checks
every field against a type, range or pattern, and nothing else gets out of it. Needs dpkg, to order versions: at most
twice per source package, so the limits below also bound the time this takes.
"""
import json
import os
import re
import subprocess
import sys

KEEP = 30             # change records per image in changes.jsonl; the page shows the newest 10
MAX_BYTES = 2 << 20   # of a manifest; they are about 200 KB
MAX_ITEMS = 1000      # source packages (the images have about 150), packages of one, changelog entries of one

# Debian's own character sets. None of these can break out of HTML, or out of a Markdown code span or table cell.
NAME = re.compile(r"[a-z0-9][a-z0-9+.-]{0,127}")
VERSION = re.compile(r"[A-Za-z0-9][A-Za-z0-9.+:~-]{0,127}")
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
    return {"time": text(manifest.get("built_at"), TIME, "built_at"),
            "used_bytes": integer(manifest.get("root_used_bytes"), 10**12, "root_used_bytes"),
            "sources": [{"source": text(items(s, dict, "source").get("source"), NAME, "source name"),
                         "version": text(s.get("version"), VERSION, "version"),
                         "packages": [text(p, NAME, "package name") for p in items(s.get("packages"), list, "packages")],
                         "changelog": changelog(s.get("changelog"))}
                        for s in items(manifest["sources"], list, "sources")]}


def newer(a, b):
    """Whether version a is newer than b; None if dpkg can't tell (such a version can't be in an image, only in a file)."""
    rc = subprocess.run(["dpkg", "--compare-versions", a, "gt", b], stderr=subprocess.DEVNULL).returncode
    return {0: True, 1: False}.get(rc)


def cve_key(cve):
    _, year, number = cve.split("-")
    return -int(year), -int(number)


def fixed(log, old_version):
    """(CVE ids that the changelog names above the entry of old_version, whether that entry is there).
    None instead of the ids if they are unknown."""
    if not log:
        return None, False
    position = next((i for i, (version, _) in enumerate(log) if version == old_version), None)
    if position is None:
        # Cut off before the old version: all of it is newer. Otherwise there is no telling which entries are.
        if not newer(log[-1][0], old_version):
            return None, False
    cves = {c for _, ids in log[:position] for c in ids}
    return (sorted(cves, key=cve_key) if cves or position is not None else None), position is not None


def plain(package):
    """The package's name without a kernel version, so that linux-image-7.0.0-1021-aws and ...-1022-aws are the same."""
    return re.sub(r"[0-9]+\.[0-9]+\.[0-9]+([-+][0-9a-z]+)?", "*", package) if package.startswith("linux-") else package


def kernel(version):
    return re.match(r"[0-9.]*(-[0-9]+)?", version)[0]


def diff(old, new):
    """The changes between two states. Upgrades are per source package; added and removed are packages of the image."""
    before, after = ({plain(p): (p, s) for s in x["sources"] for p in s["packages"]} for x in (old, new))
    upgrades = {}
    for name in before.keys() & after.keys():
        a, b = before[name][1], after[name][1]
        if (a["source"], a["version"]) != (b["source"], b["version"]):
            upgrades.setdefault((b["source"], b["version"], a["source"], a["version"]), b)
    upgraded = []
    for (source, to, old_source, version), s in sorted(upgrades.items()):
        # Ubuntu builds a kernel from three source packages (linux-aws, linux-meta-aws, linux-signed-aws): one line.
        # The other two are for the same kernel, 7.0.0-1022, but what follows can differ: 7.0.0-1022.22+1.
        main = re.sub("^linux-(meta|signed)-", "linux-", source)
        if main != source and any(k[0] == main and kernel(k[1]) == kernel(to) for k in upgrades):
            continue
        u = {"source": source, "from": version, "to": to}
        if old_source != source:
            # Ubuntu's kernel for 24.04 moves from linux-aws-7.0 to linux-aws-7.3, for example. Neither the versions
            # nor the changelogs of two source packages say what is new.
            u.update(from_source=old_source, cves=None)
        else:
            u["cves"], complete = fixed(s["changelog"], version)
            if not complete and newer(version, to):
                u.update(downgraded=True, cves=None)
            elif u["cves"] is not None and not complete:
                u["more"] = True   # the changelog doesn't go back to the old version
        upgraded.append(u)

    def only(a, b):
        return [{"package": p, "version": s["version"]} for p, s in sorted((v for n, v in a.items() if n not in b), key=lambda v: v[0])]
    return {"used_bytes_change": new["used_bytes"] - old["used_bytes"], "upgraded": upgraded,
            "added": only(after, before), "removed": only(before, after)}


def read_lines(path):
    if not os.path.exists(path):
        return []
    with open(path, encoding="utf-8") as f:
        return [json.loads(line) for line in f if line.strip()]


def image_of(record):
    return f"{record['distro']}-{record['release']}-{record['arch']}"


def record(artifacts, records, data):
    lines = read_lines(f"{data}/changes.jsonl")
    files = {}   # written at the end: all or nothing
    for build in read_lines(records):   # checked by metrics/record.sh, except for the packages
        image = image_of(build)
        path = f"{data}/packages/{image}.json"
        try:
            new = state(load(f"{artifacts}/ami-{image}/manifest.json"))
            if new is None:
                print(f"{image}: its manifest has no source packages, no changes to record", file=sys.stderr)
                continue
            old = None
            if os.path.exists(path):
                with open(path, encoding="utf-8") as f:
                    old = json.load(f)
                if new["time"] <= old["time"]:
                    print(f"{image}: a build of {old['time']} is recorded already, not recording that of {new['time']}", file=sys.stderr)
                    continue
            line = {k: build[k] for k in ("time", "commit", "run", "distro", "release", "arch", "image_id")}
            line["previous"] = old["image_id"] if old else None   # null: the image's first record
            if old:
                line.update(diff(old, new))
        except (Invalid, OSError) as e:
            print(f"::warning title=Changes not recorded: {image}::{e}", file=sys.stderr)
            continue
        lines.append(line)
        # One source per line, for readable commits; without the changelogs.
        sources = ",\n".join(json.dumps({k: s[k] for k in ("source", "version", "packages")}) for s in new["sources"])
        files[path] = (f'{{"image_id": "{build["image_id"]}", "time": "{new["time"]}", "used_bytes": {new["used_bytes"]}, '
                       f'"sources": [\n{sources}\n]}}\n')
    if not files:
        return
    kept, count = [], {}
    for line in reversed(lines):
        count[image_of(line)] = n = count.get(image_of(line), 0) + 1
        if n <= KEEP:
            kept.append(line)
    files[f"{data}/changes.jsonl"] = "".join(json.dumps(line, separators=(",", ":")) + "\n" for line in reversed(kept))
    os.makedirs(f"{data}/packages", exist_ok=True)
    for path, content in files.items():
        with open(path, "w", encoding="utf-8") as f:
            f.write(content)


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
