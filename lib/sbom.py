#!/usr/bin/env python3
"""The SBOM of an image: SPDX 2.3 JSON with what is in it (doc/building.md, "SBOM").

Usage: lib/sbom.py <manifest.json> <packages> <GRUB package> <output.json>      (lib/finalize.sh calls it)
  <packages>: dpkg-query's list of the image, a line per package: name, version, architecture, source package and its version
Env:   SOURCE_DATE_EPOCH
Adds the sha256 of the output to the manifest, as sbom_sha256.

The same inputs give the same file, byte for byte, as they do for the image. So nothing goes in that the manifest has but that
isn't an input: not the time of the build, and not the versions of the build host's tools.
"""
import hashlib
import json
import os
import sys
import time
import uuid
from urllib.parse import quote


def package(spdx_id, name, version, **more):
    return {"SPDXID": f"SPDXRef-{spdx_id}", "name": name, "versionInfo": version, "downloadLocation": "NOASSERTION", "filesAnalyzed": False,
            "licenseConcluded": "NOASSERTION", "licenseDeclared": "NOASSERTION", "copyrightText": "NOASSERTION"} | more


def purl(vendor, name, version, arch, release):
    """https://github.com/package-url/purl-spec, type deb. Of what versions contain, "+" is encoded, and ":" and "~" are not."""
    return {"externalRefs": [{"referenceCategory": "PACKAGE-MANAGER", "referenceType": "purl",
                              "referenceLocator": f"pkg:deb/{vendor}/{quote(name)}@{quote(version, safe=':')}?arch={arch}&distro={release}"}]}


def installed_packages(listing, vendor, release):
    for name, version, arch, source, source_version in listing:
        # The empty stand-ins of install_stand_in (lib/bootstrap.sh): the distribution has no such packages.
        maker = "sal-ami" if name.startswith("sal-ami-") else vendor
        # An SPDX id can't have a "+". Package names have no capitals, so this stays unique.
        yield package(f"Package-{name.replace('+', 'PLUS')}-{arch}", name, version,
                      sourceInfo=f"built package from: {source} {source_version}") | purl(maker, name, version, arch, release)


def other_contents(m, listing, grub_pkg, vendor):
    """What the build puts in the image that is not in its dpkg database."""
    arch, release = m["arch"], m["release"]
    if m["bios_grub_version"]:
        yield package("Build-grub-bios", "grub-pc-bin", m["bios_grub_version"], comment="Not an installed package: GRUB for legacy BIOS, "
                      "made from this package during the build. Its boot code is in the MBR, its core image in partition 3. No package update changes it.",
                      ) | purl(vendor, "grub-pc-bin", m["bios_grub_version"], arch, release)
    # On the other images grub-install made that binary, from installed packages. The package named in the config depends on
    # exactly this version of <name>-bin, which has the code.
    if grub_pkg not in [name for name, *_ in listing]:
        name = f"{grub_pkg}-bin"
        yield package("Build-grub-efi", name, m["esp_grub_version"], comment="Not an installed package: the GRUB binary in EFI/BOOT on the ESP, "
                      "made from this package during the build. No package update changes it.",
                      ) | purl(vendor, name, m["esp_grub_version"], arch, release)
    yield package("Build-sal-ami", "sal-ami", m["source_commit"], comment="Not an installed package: the files that the build adds from its "
                  "repository, such as configuration and hooks for kernel packages, and on nano the first-boot agent sal-init. The version is the git commit.")


def main():
    manifest_path, listing_path, grub_pkg, output = sys.argv[1:]
    with open(manifest_path, encoding="utf-8") as f:
        m = json.load(f)
    with open(listing_path, encoding="utf-8") as f:
        listing = sorted(line.rstrip("\n").split("\t") for line in f)
    vendor = m["distro"].removesuffix("-nano")
    created = time.gmtime(int(os.environ["SOURCE_DATE_EPOCH"]))
    name = f"sal-ami-{m['distro']}-{m['release']}-{m['arch']}"

    image = package("Image", name, time.strftime("%Y%m%dT%H%M%SZ", created), primaryPackagePurpose="OPERATING_SYSTEM", packageFileName="image.raw",
                    checksums=[{"algorithm": "SHA256", "checksumValue": m["image_sha256"]}],
                    sourceInfo="Built from these inputs, named as in manifest.json: " +
                               " ".join(f"{k}={json.dumps(m[k]).strip(chr(34))}" for k in ("snapshot", "mirror", "build_id", "source_commit", "reproducible")))
    contents = [*installed_packages(listing, vendor, m["release"]), *other_contents(m, listing, grub_pkg, vendor)]
    # The commit is in here and not in the build id: another one with the same build files gives the same image, but another SBOM.
    document_id = uuid.uuid5(uuid.UUID(m["build_id"]), f"sbom {m['source_commit']}")
    document = {
        "spdxVersion": "SPDX-2.3", "dataLicense": "CC0-1.0", "SPDXID": "SPDXRef-DOCUMENT",
        "name": name, "documentNamespace": f"urn:uuid:{document_id}",
        "creationInfo": {"created": time.strftime("%Y-%m-%dT%H:%M:%SZ", created), "creators": ["Tool: sal-ami"],
                         "comment": "The time is that of the package snapshot, or without one that of the build."},
        "documentDescribes": [image["SPDXID"]],
        "packages": [image, *contents],
        "relationships": [{"spdxElementId": "SPDXRef-DOCUMENT", "relationshipType": "DESCRIBES", "relatedSpdxElement": image["SPDXID"]}] +
                         [{"spdxElementId": image["SPDXID"], "relationshipType": "CONTAINS", "relatedSpdxElement": p["SPDXID"]} for p in contents],
    }
    data = (json.dumps(document, indent=1) + "\n").encode()
    with open(output, "wb") as f:
        f.write(data)
    m["sbom_sha256"] = hashlib.sha256(data).hexdigest()
    with open(manifest_path, "w", encoding="utf-8") as f:
        json.dump(m, f, indent=2)
        f.write("\n")
    print(f"SBOM: {len(contents)} entries, {len(listing)} of them packages, {len(data)} bytes")


if __name__ == "__main__":
    main()
