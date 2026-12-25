#!/usr/bin/env python3
"""The source packages of an image, and the CVEs their recent changelog entries name, for manifest.json.

Usage: lib/sources.py <image root> <output.json>      (lib/finalize.sh calls it; doc/releases.md)
Reads the changelogs from the .deb files in the image's apt cache: the image itself leaves them out, and the
distros' changelog servers lag behind security uploads by days. Run it again when other .deb files are visible:
it only looks for the changelogs still missing. A package without one gets null: unknown, not "no CVEs".
For a root with an rpm database: the source packages only, with no changelogs.
A changelog is a list of its entries in the order of the file, newest first, each "<version> <CVE id> <CVE id>...".
The order matters, and the entries without CVEs too: versions don't sort in the order of the uploads (2.9.0-1, from
Debian unstable, is above its later rebuild for stable, 2.9.0-1~deb13u1).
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
ENTRY = re.compile(r"^([a-z0-9][a-z0-9+.-]*) \(([^\s()]+)\) .*;.*urgency=", re.IGNORECASE)
VERSION = re.compile(r"[A-Za-z0-9][A-Za-z0-9.+:~-]{0,127}")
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


def parse(text, source):
    """The newest entries of the source package's changelog; None if it is no Debian changelog."""
    entries = []
    for line in text.splitlines():
        if m := ENTRY.match(line):
            version = m[2]
            # Debian's signed kernel continues with the entries of the unsigned one: linux 6.12.121-1 was
            # released as linux-signed-amd64 6.12.121+1.
            if source.startswith("linux-signed-") and m[1] == "linux":
                version = re.sub(r"-([0-9]+)$", r"+\1", version)
            if len(entries) == MAX_ENTRIES or not VERSION.fullmatch(version):
                break
            entries.append((version, set()))
        elif entries:
            entries[-1][1].update(CVE.findall(line))
    return [" ".join([version, *sorted(cves)]) for version, cves in entries] or None


def rpm_sources(root):
    """[{source, version, packages, changelog}] of an rpm database, read by the image's own rpm."""
    listing = subprocess.run(["chroot", root, "rpm", "-qa", "--qf", "%{NAME}\t%{SOURCERPM}\n"], check=True, text=True, stdout=subprocess.PIPE).stdout
    sources = {}
    for name, source_rpm in sorted(line.split("\t") for line in listing.splitlines()):
        if name != "gpg-pubkey":   # a key that rpm trusts, not a package
            source, version, release = source_rpm.removesuffix(".src.rpm").rsplit("-", 2)
            sources.setdefault((source, f"{version}-{release}"), []).append(name)
    return [{"source": s, "version": v, "packages": p, "changelog": None} for (s, v), p in sorted(sources.items())]


def main():
    root, output = sys.argv[1:]
    if os.path.isdir(f"{root}/var/lib/rpm"):
        with open(output, "w", encoding="utf-8") as f:
            json.dump(rpm_sources(root), f)
        return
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
                sources[key]["changelog"] = parse(read_changelog(deb) or "", key[0])
            except (tarfile.TarError, OSError, EOFError, zlib.error) as e:   # release notes must not fail a build
                print(f"no changelog from {os.path.basename(deb)}: {e}", file=sys.stderr)

    with open(output, "w", encoding="utf-8") as f:
        json.dump([sources[key] for key in sorted(sources)], f)
    print(f"changelogs: {sum(1 for s in sources.values() if s['changelog'])} of {len(sources)} source packages")


if __name__ == "__main__":
    main()
