#!/usr/bin/env python3
"""Is an SBOM (lib/sbom.py) valid SPDX 2.3, as far as that can be seen without SPDX's own tools, and is it of this image?

Usage: tests/check-sbom.py <sbom.spdx.json> <manifest.json> <image root> <GRUB package>
Compares its packages with the dpkg database below the image root, and the rest with the manifest.
Prints what is wrong, or how many entries were checked. Exits 1 if anything is wrong."""
import hashlib
import json
import re
import subprocess
import sys
from urllib.parse import unquote

ID = re.compile(r"SPDXRef-[A-Za-z0-9.-]+")
TIME = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ")
CREATOR = re.compile(r"(Tool|Person|Organization): \S.*")
# The characters that a purl has unencoded in a part, and percent-encoded ones.
PART = r"(?:[A-Za-z0-9.:_~-]|%[0-9A-F]{2})+"
PURL = re.compile(rf"pkg:deb/([a-z0-9.-]+)/({PART})@({PART})\?arch=([a-z0-9-]+)&distro=([a-z0-9.-]+)")
FIELDS = "${db:Status-Status}\t${Package}\t${Version}\t${Architecture}\t${source:Package}\t${source:Version}\n"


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
        if p.get("filesAnalyzed") is not False:   # true, also by default, asks for a list of files
            yield f"{spdx_id}: filesAnalyzed is not false"
        for ref in p.get("externalRefs", []):
            purl = PURL.fullmatch(ref.get("referenceLocator", ""))
            if (ref.get("referenceCategory"), ref.get("referenceType")) != ("PACKAGE-MANAGER", "purl") or not purl:
                yield f"{spdx_id} has an invalid package URL: {ref}"
            elif (unquote(purl[2]), unquote(purl[3])) != (p.get("name"), p.get("versionInfo")):
                yield f"{spdx_id} has the package URL of another package: {purl[0]}"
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


def contents(d, m, root, grub_pkg):
    """What differs from the image and its manifest."""
    entries = {p["SPDXID"]: p for p in d["packages"]}
    image = entries.get("SPDXRef-Image", {})
    if image.get("checksums") != [{"algorithm": "SHA256", "checksumValue": m["image_sha256"]}]:
        yield f"the image's checksum is not the manifest's: {image.get('checksums')}"
    for key in ("build_id", "source_commit", "mirror") + (("snapshot",) if m["snapshot"] else ()):
        if f"{key}={m[key]}" not in image.get("sourceInfo", "").split():
            yield f"the manifest's {key} is not there"

    vendor = m["distro"].removesuffix("-nano")
    listing = subprocess.run(["dpkg-query", f"--root={root}", "-Wf", FIELDS], check=True, text=True, stdout=subprocess.PIPE).stdout
    want = {tuple(fields[1:]) for line in listing.splitlines() if (fields := line.split("\t"))[0] == "installed"}
    have = []
    for spdx_id, p in entries.items():
        if spdx_id.startswith("SPDXRef-Package-"):
            purl = PURL.fullmatch(p["externalRefs"][0]["referenceLocator"])
            have.append((p["name"], p["versionInfo"], purl[4], *p["sourceInfo"].removeprefix("built package from: ").split(" ")))
            if (purl[1], purl[5]) != ("sal-ami" if p["name"].startswith("sal-ami-") else vendor, m["release"]):
                yield f"{spdx_id} is of another distribution: {purl[0]}"
    if len(have) != len({*have}):
        yield "a package is there twice"
    for what, difference in (("missing", want - {*have}), ("not in the image", {*have} - want)):
        if difference:
            yield f"{len(difference)} packages {what}: {', '.join(' '.join(p) for p in sorted(difference)[:5])}"

    other = {("SPDXRef-Build-sal-ami", "sal-ami", m["source_commit"])}
    if m["bios_grub_version"]:
        other.add(("SPDXRef-Build-grub-bios", "grub-pc-bin", m["bios_grub_version"]))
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
