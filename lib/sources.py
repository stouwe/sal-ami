#!/usr/bin/env python3
"""The source packages of an image, and the CVEs their recent changelog entries name, for manifest.json.

Usage: lib/sources.py <image root> <output.json>      (lib/finalize.sh calls it; doc/releases.md)
Reads the changelogs from the .deb files in the image's apt cache: the image itself leaves them out, and the
distros' changelog servers lag behind security uploads by days. Run it again when other .deb files are visible:
it only looks for the changelogs still missing. A package without one gets null: unknown, not "no CVEs".
"""
import gzip
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import zlib

# The newest uploads only: Debian's kernel has hundreds, with thousands of CVEs. Weekly builds are 1 or 2 apart.
# (Ubuntu cuts the changelogs in its packages at 10.)
MAX_ENTRIES = 20
FIELDS = "${db:Status-Abbrev}\t${Package}\t${Version}\t${Architecture}\t${source:Package}\t${source:Version}\n"
ENTRY = re.compile(r"^[a-z0-9][a-z0-9+.-]* \(([A-Za-z0-9][A-Za-z0-9.+:~-]{0,127})\) .*;.*urgency=", re.IGNORECASE)
CVE = re.compile(r"\bCVE-[12][0-9]{3}-[0-9]{4,7}\b")


def read_changelog(deb):
    """The text of the package's Debian changelog, or None (e.g. its doc directory is a link to another's)."""
    with subprocess.Popen(["dpkg-deb", "--fsys-tarfile", deb], stdout=subprocess.PIPE) as p:
        found = {}
        with tarfile.open(fileobj=p.stdout, mode="r|") as tar:
            for member in tar:
                name = member.name.rsplit("/", 1)[-1]
                # Upstream's changelog has the second name too, except in packages that have no other upstream.
                if member.isfile() and re.fullmatch(r"\./usr/share/doc/[^/]+/changelog(\.Debian)?\.gz", member.name):
                    found[name] = tar.extractfile(member).read()
        p.stdout.read()
    for name in ("changelog.Debian.gz", "changelog.gz"):
        if name in found:
            with gzip.open(io.BytesIO(found[name]), "rt", encoding="utf-8", errors="replace") as f:
                return f.read()
    return None


def parse(text):
    """{"oldest": version of the oldest entry read, "cves": {version: [CVE ids]}}; None if it is no Debian changelog."""
    entries = []
    for line in text.splitlines():
        if m := ENTRY.match(line):
            if len(entries) == MAX_ENTRIES:
                break
            entries.append((m[1], set()))
        elif entries:
            entries[-1][1].update(CVE.findall(line))
    if not entries:
        return None
    return {"oldest": entries[-1][0], "cves": {version: sorted(cves) for version, cves in entries if cves}}


def main():
    root, output = sys.argv[1:]
    sources, debs = {}, {}
    listing = subprocess.run(["dpkg-query", f"--root={root}", "-Wf", FIELDS], check=True, text=True, stdout=subprocess.PIPE).stdout
    for line in listing.splitlines():
        status, package, version, arch, source, source_version = line.split("\t")
        if not status.startswith("ii"):
            continue
        # One source at two versions: possible only if a mirror was updated during the build. Keep them apart.
        s = sources.setdefault((source, source_version), {"source": source, "version": source_version, "packages": [], "changelog": None})
        s["packages"].append(package)
        deb = f"{root}/var/cache/apt/archives/{package}_{version.replace(':', '%3a')}_{arch}.deb"
        if os.path.exists(deb):
            debs.setdefault((source, source_version), []).append(deb)

    if os.path.exists(output):
        with open(output, encoding="utf-8") as f:
            for s in json.load(f):
                sources[s["source"], s["version"]]["changelog"] = s["changelog"]
    for key, files in debs.items():
        for deb in sorted(files, key=os.path.getsize):
            if sources[key]["changelog"]:
                break
            try:
                sources[key]["changelog"] = parse(read_changelog(deb) or "")
            except (tarfile.TarError, OSError, EOFError, zlib.error) as e:   # release notes must not fail a build
                print(f"no changelog from {os.path.basename(deb)}: {e}", file=sys.stderr)

    with open(output, "w", encoding="utf-8") as f:
        json.dump([sources[key] for key in sorted(sources)], f)
    print(f"changelogs: {sum(1 for s in sources.values() if s['changelog'])} of {len(sources)} source packages")


if __name__ == "__main__":
    main()
