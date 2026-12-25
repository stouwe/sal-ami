#!/usr/bin/env python3
"""Is an SBOM (lib/sbom.py) valid SPDX 2.3, as far as that can be seen without SPDX's own tools, and is it of this image?

Usage: tests/check-sbom.py <sbom.spdx.json> <manifest.json> <image root> <GRUB package>
Compares its packages with the dpkg or rpm database below the image root, and the rest with the manifest and the image's os-release.
It takes nothing from lib/sbom.py, so that a mistake there isn't made here too.
Prints what is wrong, or how many entries were checked. Exits 1 if anything is wrong."""
import hashlib
import json
import os
import re
import subprocess
import sys
import uuid
from urllib.parse import unquote

ID = re.compile(r"SPDXRef-[A-Za-z0-9.-]+")
TIME = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ")
CREATOR = re.compile(r"(Tool|Person|Organization): \S.*")
# The characters that a purl has unencoded in a part, and percent-encoded ones.
PART = r"(?:[A-Za-z0-9.:_~-]|%[0-9A-F]{2})+"
PURL = re.compile(rf"pkg:deb/([a-z0-9.-]+)/({PART})@({PART})\?arch=([a-z0-9-]+)&distro=([a-z]+-[0-9.]+)(?:&upstream=({PART}))?")
# The epoch is a qualifier, and "upstream" is the name of the source package's file.
RPM_PURL = re.compile(rf"pkg:rpm/([a-z0-9.-]+)/({PART})@({PART})\?arch=([a-z0-9_]+)&distro=([a-z]+-[0-9.]+)(?:&epoch=([1-9][0-9]*))?&upstream=({PART})\.src\.rpm")
SOURCE = re.compile(r"built package from: (\S+) (\S+)")
RPM_FIELDS = "%{NAME}\\t%{EPOCH}\\t%{VERSION}-%{RELEASE}\\t%{ARCH}\\t%{SOURCERPM}\\n"
FIELDS = "${db:Status-Status}\t${Package}\t${Version}\t${Architecture}\t${source:Package}\t${source:Version}\n"


def purl_of(url):
    """What a package URL says: vendor, name, version, arch, distro, and the source package as "name version". None if it isn't a valid one."""
    if m := PURL.fullmatch(url):
        name, version = unquote(m[2]), unquote(m[3])
        source = unquote(m[6]).replace("@", " ", 1) if m[6] else None   # none: it has the name of the package
        return m[1], name, version, m[4], m[5], source
    if m := RPM_PURL.fullmatch(url):
        source = re.sub(r"-([^-]+-[^-]+)$", r" \1", unquote(m[7]))
        return m[1], unquote(m[2]), (f"{m[6]}:" if m[6] else "") + unquote(m[3]), m[4], m[5], source
    return None


def structure(d):
    """What is wrong with the document by itself."""
    for key, want in (("spdxVersion", "SPDX-2.3"), ("dataLicense", "CC0-1.0"), ("SPDXID", "SPDXRef-DOCUMENT")):
        if d.get(key) != want:
            yield f"{key} is {d.get(key)!r}"
    if not d.get("name"):
        yield "no name"
    if not re.fullmatch(r"[a-z][a-z0-9+.-]*:[^\s#]+", d.get("documentNamespace", "")):
        yield "documentNamespace is not a URI without a fragment"
    info = d.get("creationInfo", {})
    if not TIME.fullmatch(info.get("created", "")):
        yield "no valid creationInfo.created"
    if not info.get("creators") or not all(CREATOR.fullmatch(c) for c in info["creators"]):
        yield "no valid creationInfo.creators"
    ids = ["SPDXRef-DOCUMENT"]
    for p in d.get("packages", []):
        spdx_id = p.get("SPDXID", "")
        ids.append(spdx_id)
        if not ID.fullmatch(spdx_id):
            yield f"{spdx_id!r} is not an SPDX id"
        for key in ("name", "versionInfo", "downloadLocation"):
            if not isinstance(p.get(key), str) or not p[key]:
                yield f"{spdx_id} has no {key}"
        for key in ("licenseConcluded", "licenseDeclared", "copyrightText"):
            if p.get(key) != "NOASSERTION":
                yield f"{spdx_id}: {key} is {p.get(key)!r}"
        if p.get("supplier") != "NOASSERTION":
            yield f"{spdx_id}: supplier is {p.get('supplier')!r}"
        if p.get("filesAnalyzed") is not False:   # true, also by default, asks for a list of files
            yield f"{spdx_id}: filesAnalyzed is not false"
        for ref in p.get("externalRefs", []):
            url = ref.get("referenceLocator", "")
            purl = purl_of(url)
            if (ref.get("referenceCategory"), ref.get("referenceType")) != ("PACKAGE-MANAGER", "purl") or not purl:
                yield f"{spdx_id} has an invalid package URL: {ref}"
            elif purl[1:3] != (p.get("name"), p.get("versionInfo")):
                yield f"{spdx_id} has the package URL of another package: {url}"
            elif not (source := SOURCE.fullmatch(p.get("sourceInfo", ""))):
                yield f"{spdx_id} has no source package"
            elif purl[5] != (None if source[1] == p["name"] and url.startswith("pkg:deb/") else " ".join(source.groups())):
                yield f"{spdx_id} has the package URL of another source package: {url}"
    if doubles := sorted({i for i in ids if ids.count(i) > 1}):
        yield f"SPDX ids used twice: {doubles}"
    contained = []
    for r in d.get("relationships", []):
        ends = r.get("spdxElementId"), r.get("relatedSpdxElement")
        if not {*ends} <= {*ids}:
            yield f"a relationship with something that isn't there: {ends}"
        if r.get("relationshipType") == "CONTAINS":
            contained.append(ends)
        elif (r.get("relationshipType"), *ends) != ("DESCRIBES", "SPDXRef-DOCUMENT", "SPDXRef-Image"):
            yield f"an unknown relationship: {r}"
    if d.get("documentDescribes") != ["SPDXRef-Image"]:
        yield f"documentDescribes is {d.get('documentDescribes')}"
    if sorted(contained) != sorted(("SPDXRef-Image", i) for i in ids if i not in ("SPDXRef-DOCUMENT", "SPDXRef-Image")):
        yield "the image doesn't contain every other entry once"


def installed(root):
    """{(name, version, architecture, source package, its version)} of the image's own package database, and whether that is rpm's."""
    if not os.path.isdir(f"{root}/var/lib/rpm"):
        listing = subprocess.run(["dpkg-query", f"--root={root}", "-Wf", FIELDS], check=True, text=True, stdout=subprocess.PIPE).stdout
        return {tuple(fields[1:]) for line in listing.splitlines() if (fields := line.split("\t"))[0] == "installed"}, False
    # By the image's own rpm: this host may have none, or one that can't read the database.
    listing = subprocess.run(["chroot", root, "rpm", "-qa", "--qf", RPM_FIELDS], check=True, text=True, stdout=subprocess.PIPE).stdout
    packages = set()
    for name, epoch, version, arch, source in (line.split("\t") for line in listing.splitlines()):
        if name != "gpg-pubkey":   # not packages, but the keys that rpm trusts
            packages.add((name, version if epoch == "(none)" else f"{epoch}:{version}", arch, *re.fullmatch(r"(.+)-([^-]+-[^-]+)\.src\.rpm", source).groups()))
    return packages, True


def contents(d, m, root, grub_pkg):
    """What differs from the image and its manifest."""
    entries = {p["SPDXID"]: p for p in d["packages"]}
    image = entries.get("SPDXRef-Image", {})
    if image.get("checksums") != [{"algorithm": "SHA256", "checksumValue": m["image_sha256"]}]:
        yield f"the image's checksum is not the manifest's: {image.get('checksums')}"
    name = f"sal-ami-{m['distro']}-{m['release']}-{m['arch']}"
    if (d["name"], image.get("name"), image.get("packageFileName")) != (name, name, "image.raw"):
        yield f"the document, the image or its file has another name: {d['name']}, {image.get('name')}, {image.get('packageFileName')}"
    if d["documentNamespace"] != f"urn:uuid:{uuid.uuid5(uuid.UUID(m['build_id']), 'sbom ' + m['image_sha256'])}":
        yield "the namespace is not derived from the build id and the image's sha256"
    for key in ("build_id", "mirror", "image_size", "esp_size", "snapshot", *(["releasever"] if "releasever" in m else [])):
        if f"{key}={m[key] or 'null'}" not in image.get("sourceInfo", "").split():
            yield f"the manifest's {key} is not there"

    with open(f"{root}/usr/lib/os-release", encoding="utf-8") as f:
        release = {k: v.strip('"') for k, _, v in (line.strip().partition("=") for line in f)}
    distro = f"{release['ID']}-{release['VERSION_ID']}"
    want, rpm = installed(root)
    arch = {"amd64": "x86_64", "arm64": "aarch64"}[m["arch"]] if rpm else m["arch"]
    have = []
    for spdx_id, p in entries.items():
        if spdx_id not in ("SPDXRef-Image", "SPDXRef-Build-sal-ami"):
            url = p["externalRefs"][0]["referenceLocator"]
            purl = purl_of(url)
            if spdx_id.startswith("SPDXRef-Package-"):
                have.append((p["name"], p["versionInfo"], purl[3], *SOURCE.fullmatch(p["sourceInfo"]).groups()))
            elif purl[3] not in ((arch, "noarch") if rpm else (arch,)):
                yield f"{spdx_id} is of another architecture: {url}"
            if (purl[0], purl[4]) != ("sal-ami" if p["name"].startswith("sal-ami-") else release["ID"], distro):
                yield f"{spdx_id} is of another distribution: {url}"
    if len(have) != len({*have}):
        yield "a package is there twice"
    for what, difference in (("missing", want - {*have}), ("not in the image", {*have} - want)):
        if difference:
            yield f"{len(difference)} packages {what}: {', '.join(' '.join(p) for p in sorted(difference)[:5])}"

    other = {("SPDXRef-Build-sal-ami", "sal-ami", m["build_id"])}
    if m["bios_grub_version"]:
        other.add(("SPDXRef-Build-grub-bios", "grub2-pc-modules" if rpm else "grub-pc-bin", m["bios_grub_version"]))
    if grub_pkg not in {p[0] for p in want}:
        other.add(("SPDXRef-Build-grub-efi", f"{grub_pkg}-bin", m["esp_grub_version"]))
    got = {(i, p["name"], p["versionInfo"]) for i, p in entries.items() if not i.startswith("SPDXRef-Package-") and i != "SPDXRef-Image"}
    if got != other:
        yield f"what is in the image without being a package of it: {sorted(got)}, not {sorted(other)}"


def main():
    sbom, manifest, root, grub_pkg = sys.argv[1:]
    with open(manifest, encoding="utf-8") as f:
        m = json.load(f)
    with open(sbom, "rb") as f:
        data = f.read()
    d = json.loads(data)
    bad = list(structure(d)) or list(contents(d, m, root, grub_pkg))
    if hashlib.sha256(data).hexdigest() != m.get("sbom_sha256"):
        bad.append("its sha256 is not the manifest's sbom_sha256")
    if bad:
        print(*bad[:10], sep="\n")
        sys.exit(1)
    print(f"{len(d['packages']) - 1} entries")


if __name__ == "__main__":
    main()
