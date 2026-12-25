#!/usr/bin/env python3
"""The SBOM of an image: SPDX 2.3 JSON with what is in it (doc/building.md, "SBOM").

Usage: lib/sbom.py list <image root>                  prints a line for each installed package
       lib/sbom.py list <file.deb> <kind>             the same line for a package that the image has something of, but not installed:
       lib/sbom.py list <root> <kind> <rpm package>   a <kind> of NOT_INSTALLED. For rpm: of one that is installed below another root
       lib/sbom.py write <manifest.json> <lines> <distro>-<version> <output.json>
Env:   SOURCE_DATE_EPOCH (for write)
"write" makes the SBOM of these lines and the manifest, and adds its sha256 to the manifest as sbom_sha256.

The same inputs give the same file, byte for byte, as they do for the image. So nothing goes in that the manifest has but that
isn't an input: not the time of the build, not the versions of the build host's tools, and not the source commit, because
another commit with the same build files gives the same image.
"""
import hashlib
import json
import os
import subprocess
import sys
import time
import uuid
from urllib.parse import quote

FIELDS = "\t${Package}\t${Version}\t${Architecture}\t${source:Package}\t${source:Version}\n"
# An rpm database is read by the rpm below the same root: the build host may have none, or one that can't read it.
RPM_FIELDS = "\t%{NAME}\t%{EVR}\t%{ARCH}\t%{SOURCERPM}\n"
NOT_INSTALLED = {
    "grub-bios": "Not an installed package: GRUB for legacy BIOS, made from this package during the build. Its boot code is in the MBR, "
                 "its core image in partition 3. No package update changes it.",
    "grub-efi": "Not an installed package: the GRUB binary in EFI/BOOT on the ESP, made from this package during the build. No package "
                "update changes it.",
}
INPUTS = ("releasever", "snapshot", "mirror", "image_size", "esp_size", "build_id", "reproducible")   # of the manifest


def list_packages(path, kind="installed", *names):
    if os.path.isdir(f"{path}/var/lib/rpm"):
        out = subprocess.run(["chroot", path, "rpm", "-q", *(names or ["-a"]), "--qf", kind + RPM_FIELDS], check=True, text=True, stdout=subprocess.PIPE).stdout
        # The keys that rpm trusts are in its database as packages, and are none.
        out = "".join(line for line in out.splitlines(keepends=True) if line.split("\t")[1] != "gpg-pubkey")
    elif os.path.isdir(path):
        out = subprocess.run(["dpkg-query", f"--root={path}", "-Wf", "${db:Status-Status}" + FIELDS], check=True, text=True, stdout=subprocess.PIPE).stdout
        # Not those of which only the configuration is left.
        out = "".join(line for line in out.splitlines(keepends=True) if line.startswith("installed\t"))
    else:
        out = subprocess.run(["dpkg-deb", "-W", f"--showformat={kind}{FIELDS}", path], check=True, text=True, stdout=subprocess.PIPE).stdout
    print(out, end="")


def package(spdx_id, name, version, **more):
    return {"SPDXID": f"SPDXRef-{spdx_id}", "name": name, "versionInfo": version, "downloadLocation": "NOASSERTION", "filesAnalyzed": False,
            "supplier": "NOASSERTION", "licenseConcluded": "NOASSERTION", "licenseDeclared": "NOASSERTION", "copyrightText": "NOASSERTION"} | more


def deb_package(line, distro):
    kind, name, version, arch, source, source_version = line
    # The empty stand-ins of install_stand_in (lib/bootstrap.sh): the distribution has no such packages.
    vendor = "sal-ami" if name.startswith("sal-ami-") else distro.split("-")[0]
    # https://github.com/package-url/purl-spec, type deb. In a version "+" is encoded, and ":" and "~" are not. Two things
    # are as Syft and Grype write and read them: the distro with its version number, and "upstream", which the
    # specification doesn't have. Without it they don't find vulnerabilities, which are listed by source package.
    purl = f"pkg:deb/{vendor}/{quote(name)}@{quote(version, safe=':')}?arch={arch}&distro={distro}"
    if source != name:
        purl += f"&upstream={quote(f'{source}@{source_version}', safe=':')}"
    installed = kind == "installed"
    # An SPDX id can't have a "+". Package names have no capitals, so this stays unique.
    return package(f"Package-{name.replace('+', 'PLUS')}-{arch}" if installed else f"Build-{kind}", name, version,
                   sourceInfo=f"built package from: {source} {source_version}",   # Trivy reads this
                   **({} if installed else {"comment": NOT_INSTALLED[kind]}),
                   externalRefs=[{"referenceCategory": "PACKAGE-MANAGER", "referenceType": "purl", "referenceLocator": purl}])


def rpm_package(line, distro):
    kind, name, version, arch, source_rpm = line
    # The purl specification, type rpm: the epoch is not in the version but a qualifier. "upstream" as above, with rpm's name of the
    # source package's file. Qualifiers are in alphabetical order.
    epoch, _, version_release = version.rpartition(":")
    purl = (f"pkg:rpm/{distro.split('-')[0]}/{quote(name)}@{quote(version_release)}?arch={arch}&distro={distro}" +
            (f"&epoch={epoch}" if epoch else "") + f"&upstream={quote(source_rpm)}")
    source, source_version, source_release = source_rpm.removesuffix(".src.rpm").rsplit("-", 2)
    installed = kind == "installed"
    # An SPDX id can't have a "+" or a "_" either.
    return package(f"Package-{name.replace('+', 'PLUS').replace('_', 'UNDERSCORE')}-{arch.replace('_', '-')}" if installed else f"Build-{kind}", name, version,
                   sourceInfo=f"built package from: {source} {source_version}-{source_release}",
                   **({} if installed else {"comment": NOT_INSTALLED[kind]}),
                   externalRefs=[{"referenceCategory": "PACKAGE-MANAGER", "referenceType": "purl", "referenceLocator": purl}])


def write(manifest_path, lines_path, distro, output):
    with open(manifest_path, encoding="utf-8") as f:
        m = json.load(f)
    with open(lines_path, encoding="utf-8") as f:
        lines = [line.rstrip("\n").split("\t") for line in f]
    created = time.gmtime(int(os.environ["SOURCE_DATE_EPOCH"]))
    name = f"sal-ami-{m['distro']}-{m['release']}-{m['arch']}"

    image = package("Image", name, time.strftime("%Y%m%dT%H%M%SZ", created), packageFileName="image.raw",
                    checksums=[{"algorithm": "SHA256", "checksumValue": m["image_sha256"]}],
                    sourceInfo="Built from these inputs, named as in manifest.json: " +
                               " ".join(f"{k}={m[k] if isinstance(m[k], str) else json.dumps(m[k])}" for k in INPUTS if k in m))
    entry = rpm_package if distro.startswith("amzn-") else deb_package
    contents = [entry(line, distro) for line in sorted(lines, key=lambda line: (line[0] != "installed", line))]
    contents.append(package("Build-sal-ami", "sal-ami", m["build_id"], comment="Not an installed package: the files that the build adds from "
                            "its repository, such as configuration and hooks for kernel packages, and on nano the first-boot agent sal-init. The "
                            "version is the build id, which is derived from the content of the build files, among other inputs."))
    # Of the image's sha256 too: one build id with other package indexes gives another image, and needs another document.
    document_id = uuid.uuid5(uuid.UUID(m["build_id"]), f"sbom {m['image_sha256']}")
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
    print(f"SBOM: {len(contents)} entries, {len(data)} bytes")


if __name__ == "__main__":
    {"list": list_packages, "write": write}[sys.argv[1]](*sys.argv[2:])
