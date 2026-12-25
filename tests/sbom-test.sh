#!/bin/bash
# Tests lib/sbom.py and tests/check-sbom.py on the dpkg database of a made-up image, and on what rpm says of another. Usage: tests/sbom-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0 GRUB_PKG=grub-efi-amd64

# check <name> <want> <got>
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS $1"; else
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; FAILS=$((FAILS + 1)); fi
}

mkdir -p "$TMP/root/var/lib/dpkg/"{info,updates} "$TMP/root/usr/lib"
printf 'PRETTY_NAME="Ubuntu 24.04.4 LTS"\nVERSION_ID="24.04"\nID=ubuntu\nID_LIKE=debian\n' >"$TMP/root/usr/lib/os-release"
# deb <name> <version> <source>: a .deb file of that package
deb() {
  mkdir -p "$TMP/$1/DEBIAN"
  printf 'Package: %s\nVersion: %s\nArchitecture: amd64\nSource: %s\nMaintainer: x\nDescription: x\n' "$1" "$2" "$3" >"$TMP/$1/DEBIAN/control"
  dpkg-deb --root-owner-group -b "$TMP/$1" "$TMP/$1.deb" >/dev/null
}
deb grub-pc-bin 2.12-1+b2 "grub2 (2.12-1)"
deb grub-efi-amd64-bin 2.12-1 grub2-unsigned
# entry <name> <version> <architecture> <status> [another field]
entry() { printf 'Package: %s\nStatus: %s\nMaintainer: x\nArchitecture: %s\nVersion: %s\n%sDescription: x\n\n' "$1" "$4" "$3" "$2" "${5:+$5$'\n'}"; }
{ entry libstdc++6 14.2.0-4ubuntu2~24.04 amd64 "install ok installed" "Source: gcc-14"
  entry login 1:4.13+dfsg1-4 amd64 "install ok installed" "Source: shadow (1:4.13+dfsg1-5)"
  entry held 1 all "hold ok installed"
  entry removed 1 all "deinstall ok config-files"
  entry sal-ami-no-microcode 1 all "install ok installed"; } >"$TMP/root/var/lib/dpkg/status"
jq -n '{distro: "ubuntu-nano", release: "noble", arch: "amd64", esp_grub_version: "2.12-1", bios_grub_version: "2.12-1+b2", snapshot: "20260102T030405Z",
  mirror: "http://m/ubuntu", build_id: "11111111-2222-5333-8444-555555555555", reproducible: true, image_sha256: ("a" * 64), source_commit: "c0ffee", image_size: "1GiB", esp_size: "16MiB",
  tools: {e2fsprogs: "1"}, built_at: "2026-01-02T04:00:00Z"}' >"$TMP/plain.json"

# sbom [jq edit of the manifest]: makes $TMP/sbom.json, and $TMP/manifest.json with its sha256
sbom() {
  jq "${1:-.}" "$TMP/plain.json" >"$TMP/manifest.json"
  { [[ $(jq .bios_grub_version "$TMP/manifest.json") == null ]] || "$ROOT/lib/sbom.py" list "$TMP/grub-pc-bin.deb" grub-bios
    [[ $GRUB_PKG == held ]] || "$ROOT/lib/sbom.py" list "$TMP/grub-efi-amd64-bin.deb" grub-efi
    "$ROOT/lib/sbom.py" list "$TMP/root"; } >"$TMP/contents"
  SOURCE_DATE_EPOCH=1767323045 "$ROOT/lib/sbom.py" write "$TMP/manifest.json" "$TMP/contents" ubuntu-24.04 "$TMP/sbom.json" >/dev/null
}
# says: check-sbom.py's exit status and first line
says() {
  local rc=0
  python3 -I "$ROOT/tests/check-sbom.py" "$TMP/sbom.json" "$TMP/manifest.json" "$TMP/root" "$GRUB_PKG" >"$TMP/out" 2>&1 || rc=$?
  echo "$rc $(head -n 1 "$TMP/out")"
}
get() { jq -r "$1" "$TMP/sbom.json"; }

sbom
check "valid, and of the image" "0 7 entries" "$(says)"
check "package URLs" "pkg:deb/ubuntu/held@1?arch=all&distro=ubuntu-24.04
pkg:deb/ubuntu/libstdc%2B%2B6@14.2.0-4ubuntu2~24.04?arch=amd64&distro=ubuntu-24.04&upstream=gcc-14%4014.2.0-4ubuntu2~24.04
pkg:deb/ubuntu/login@1:4.13%2Bdfsg1-4?arch=amd64&distro=ubuntu-24.04&upstream=shadow%401:4.13%2Bdfsg1-5
pkg:deb/sal-ami/sal-ami-no-microcode@1?arch=all&distro=ubuntu-24.04
pkg:deb/ubuntu/grub-pc-bin@2.12-1%2Bb2?arch=amd64&distro=ubuntu-24.04&upstream=grub2%402.12-1
pkg:deb/ubuntu/grub-efi-amd64-bin@2.12-1?arch=amd64&distro=ubuntu-24.04&upstream=grub2-unsigned%402.12-1" "$(get '.packages[].externalRefs[]?.referenceLocator')"
check "the source package" "built package from: shadow 1:4.13+dfsg1-5" "$(get '.packages[] | select(.name == "login").sourceInfo')"
check "the inputs" "Built from these inputs, named as in manifest.json: snapshot=20260102T030405Z mirror=http://m/ubuntu \
image_size=1GiB esp_size=16MiB build_id=11111111-2222-5333-8444-555555555555 reproducible=true" "$(get '.packages[0].sourceInfo')"
check "the time of the snapshot" 2026-01-02T03:04:05Z "$(get .creationInfo.created)"
check "the manifest has its sha256" "$(sha256sum "$TMP/sbom.json" | cut -d' ' -f1)" "$(jq -r .sbom_sha256 "$TMP/manifest.json")"

cp "$TMP/sbom.json" "$TMP/first.json"
TZ=Asia/Tokyo LC_ALL=C.UTF-8 PYTHONHASHSEED=1 sbom '.tools.e2fsprogs = "2" | .built_at = "2026-02-02T04:00:00Z" | .source_commit = "f00"'
check "the same bytes at another time, from another commit, with other tools" same "$(cmp "$TMP/first.json" "$TMP/sbom.json" && echo same)"
for edit in '.build_id = "21111111-2222-5333-8444-555555555555"' '.image_sha256 = "b" * 64'; do
  sbom "$edit"
  check "another document, and valid, with $edit" "2 0 7 entries" "$(jq -r .documentNamespace "$TMP/first.json" "$TMP/sbom.json" | sort -u | wc -l) $(says)"
done
sbom '.snapshot = null | .reproducible = false'
check "from the live mirror" "0 7 entries" "$(says)"
sbom '.bios_grub_version = null'
check "arm64: no GRUB for BIOS" "0 6 entries" "$(says)"
GRUB_PKG=held sbom
check "GRUB is installed: no entry of its own" "0 6 entries" "$(GRUB_PKG=held says)"
sbom

# wrong <name> <jq edit of the SBOM> <message>: with the edited one's sha256 in the manifest, so that this isn't what it finds
wrong() {
  jq "$2" "$TMP/first.json" >"$TMP/sbom.json"
  jq --arg s "$(sha256sum "$TMP/sbom.json" | cut -d' ' -f1)" '.sbom_sha256 = $s' "$TMP/plain.json" >"$TMP/manifest.json"
  check "refused: $1" "1 1" "$(says | cut -d' ' -f1) $(grep -cF -- "$3" "$TMP/out" || true)"
}
wrong "another version of SPDX"       '.spdxVersion = "SPDX-3.0"' "spdxVersion is 'SPDX-3.0'"
wrong "no namespace"                  'del(.documentNamespace)' "documentNamespace is not"
wrong "no time"                       '.creationInfo.created = "today"' "creationInfo.created"
wrong "no creator"                    '.creationInfo.creators = []' "creationInfo.creators"
wrong "a character not for an id"     '(.. | strings | select(. == "SPDXRef-Package-held-all")) = "SPDXRef-a+b"' "'SPDXRef-a+b' is not an SPDX id"
wrong "an id twice"                   '.packages[2].SPDXID = .packages[1].SPDXID' "SPDX ids used twice"
wrong "no download location"          'del(.packages[1].downloadLocation)' "has no downloadLocation"
wrong "a license"                     '.packages[1].licenseConcluded = "MIT"' "licenseConcluded is 'MIT'"
wrong "files"                         'del(.packages[1].filesAnalyzed)' "filesAnalyzed is not false"
wrong "an unencoded plus in a URL"    '.packages[2].externalRefs[0].referenceLocator |= gsub("%2B"; "+")' "invalid package URL"
wrong "a URL of another version"      '.packages[1].externalRefs[0].referenceLocator |= sub("@1"; "@2")' "the package URL of another package"
wrong "a relationship with nothing"   '.relationships[1].relatedSpdxElement = "SPDXRef-x"' "with something that isn't there"
wrong "a package outside the image"   'del(.relationships[1])' "doesn't contain every other entry"
wrong "nothing described"             'del(.documentDescribes)' "documentDescribes is None"
wrong "another image's checksum"      '.packages[0].checksums[0].checksumValue = "b" * 64' "the image's checksum is not the manifest's"
wrong "another build id"              '.packages[0].sourceInfo |= sub("build_id=1"; "build_id=2")' "the manifest's build_id is not there"
wrong "another namespace"             '.documentNamespace = "urn:uuid:11111111-2222-5333-8444-555555555555"' "the namespace is not derived"
wrong "an image of another name"      '.packages[0].name |= sub("amd64"; "arm64")' "has another name"
wrong "a document of another name"    '.name |= sub("amd64"; "arm64")' "has another name"
wrong "a path of the build host"      '.packages[0].packageFileName = "/home/x/image.raw"' "has another name"
wrong "an input missing"              '.packages[0].sourceInfo |= sub(" esp_size=16MiB"; "")' "the manifest's esp_size is not there"
wrong "a supplier"                    '.packages[1].supplier = "Organization: x"' "supplier is"
wrong "a URL of another source"       '.packages[3].externalRefs[0].referenceLocator |= sub("shadow"; "login")' "the package URL of another source package"
wrong "a URL without the source"      '.packages[3].externalRefs[0].referenceLocator |= sub("&upstream=.*"; "")' "the package URL of another source package"
wrong "another release"               '.packages[1].externalRefs[0].referenceLocator |= sub("24.04"; "26.04")' "is of another distribution"
wrong "a package missing"             'del(.packages[1], .relationships[1])' "1 packages missing: held 1 all held 1"
wrong "another source package"        '.packages[1] |= (.sourceInfo = "built package from: x 1" | .externalRefs[0].referenceLocator += "&upstream=x%401")' "1 packages not in the image: held 1 all x 1"
wrong "a package of Debian"           '.packages[1].externalRefs[0].referenceLocator |= sub("deb/ubuntu"; "deb/debian")' "is of another distribution"
wrong "GRUB for BIOS missing"         'del(.packages[5], .relationships[5])' "without being a package of it"
cp "$TMP/first.json" "$TMP/sbom.json"
check "refused: not the manifest's" "1 its sha256 is not the manifest's sbom_sha256" "$(says)"
rm "$TMP/sbom.json"
check "refused: no SBOM" 1 "$(says | cut -d' ' -f1)"

# --- rpm: the image's own is asked, in a chroot. This one answers for it, in the format it is asked for. ---
R=$TMP/rpm-root; mkdir -p "$R/var/lib/rpm" "$R/usr/lib" "$TMP/builder/var/lib/rpm" "$TMP/bin"
printf 'NAME="Amazon Linux"\nVERSION_ID="2023"\nID="amzn"\nID_LIKE="fedora"\n' >"$R/usr/lib/os-release"
# name, epoch, version, release, architecture, source package
echo 'grub2-pc-modules 1 2.06 61.amzn2023 noarch grub2-2.06-61.amzn2023.src.rpm' >"$TMP/builder/packages"
cat >"$R/packages" <<'EOT'
PyYAML (none) 5.4.1 2.amzn2023.0.6 x86_64 PyYAML-5.4.1-2.amzn2023.0.6.src.rpm
gpg-pubkey (none) d832c631 6515c85e (none) (none)
grub2-efi-x64-ec2 1 2.06 61.amzn2023 x86_64 grub2-2.06-61.amzn2023.src.rpm
libstdc++ (none) 14.2.1 7.amzn2023 x86_64 gcc14-14.2.1-7.amzn2023.src.rpm
microcode_ctl 2 2.1 53.amzn2023 x86_64 microcode_ctl-2.1-53.amzn2023.src.rpm
tzdata (none) 2026c~1^git 1.amzn2023 noarch tzdata-2026c~1^git-1.amzn2023.src.rpm
EOT
cat >"$TMP/bin/chroot" <<'EOT'
#!/usr/bin/env python3
import sys
root, rpm, query, *names, option, form = sys.argv[1:]
assert (rpm, option) == ("rpm", "--qf") and query in ("-q", "-qa"), sys.argv
for line in open(f"{root}/packages"):
    p = dict(zip(("NAME", "EPOCH", "VERSION", "RELEASE", "ARCH", "SOURCERPM"), line.split()))
    p["EVR"] = ("" if p["EPOCH"] == "(none)" else p["EPOCH"] + ":") + f"{p['VERSION']}-{p['RELEASE']}"
    if query == "-qa" or "-a" in names or p["NAME"] in names:
        out = form.replace("\\t", "\t").replace("\\n", "\n")
        for k, v in p.items():
            out = out.replace("%{" + k + "}", v)
        print(out, end="")
EOT
chmod +x "$TMP/bin/chroot"; PATH=$TMP/bin:$PATH
jq '. + {distro: "amazonlinux", release: "2023", releasever: "2023.12.20261219", esp_grub_version: "1:2.06-61.amzn2023", bios_grub_version: "1:2.06-61.amzn2023"}' "$TMP/plain.json" >"$TMP/rpm.json"
rpm_sbom() {
  cp "$TMP/rpm.json" "$TMP/manifest.json"
  { "$ROOT/lib/sbom.py" list "$TMP/builder" grub-bios grub2-pc-modules; "$ROOT/lib/sbom.py" list "$R"; } >"$TMP/contents"
  SOURCE_DATE_EPOCH=1767323045 "$ROOT/lib/sbom.py" write "$TMP/manifest.json" "$TMP/contents" amzn-2023 "$TMP/sbom.json" >/dev/null
}
mv "$TMP/root" "$TMP/deb-root"; ln -s "$R" "$TMP/root"; GRUB_PKG=grub2-efi-x64-ec2   # for says
rpm_sbom
check "rpm: valid, and of the image" "0 7 entries" "$(says)"
check "rpm: package URLs" "pkg:rpm/amzn/PyYAML@5.4.1-2.amzn2023.0.6?arch=x86_64&distro=amzn-2023&upstream=PyYAML-5.4.1-2.amzn2023.0.6.src.rpm
pkg:rpm/amzn/grub2-efi-x64-ec2@2.06-61.amzn2023?arch=x86_64&distro=amzn-2023&epoch=1&upstream=grub2-2.06-61.amzn2023.src.rpm
pkg:rpm/amzn/libstdc%2B%2B@14.2.1-7.amzn2023?arch=x86_64&distro=amzn-2023&upstream=gcc14-14.2.1-7.amzn2023.src.rpm
pkg:rpm/amzn/microcode_ctl@2.1-53.amzn2023?arch=x86_64&distro=amzn-2023&epoch=2&upstream=microcode_ctl-2.1-53.amzn2023.src.rpm
pkg:rpm/amzn/tzdata@2026c~1%5Egit-1.amzn2023?arch=noarch&distro=amzn-2023&upstream=tzdata-2026c~1%5Egit-1.amzn2023.src.rpm
pkg:rpm/amzn/grub2-pc-modules@2.06-61.amzn2023?arch=noarch&distro=amzn-2023&epoch=1&upstream=grub2-2.06-61.amzn2023.src.rpm" "$(get '.packages[].externalRefs[]?.referenceLocator')"
check "rpm: the epoch is in the version, and the id has only letters, digits, dots and dashes" "2:2.1-53.amzn2023 SPDXRef-Package-microcodeUNDERSCOREctl-x86-64 built package from: microcode_ctl 2.1-53.amzn2023" \
  "$(get '.packages[] | select(.name == "microcode_ctl") | "\(.versionInfo) \(.SPDXID) \(.sourceInfo)"')"
check "rpm: the release version is an input" 1 "$(get '.packages[0].sourceInfo' | grep -c ' releasever=2023.12.20261219 ')"
cp "$TMP/sbom.json" "$TMP/first.json"
PYTHONHASHSEED=1 rpm_sbom
check "rpm: the same bytes" same "$(cmp "$TMP/first.json" "$TMP/sbom.json" && echo same)"
cp "$TMP/rpm.json" "$TMP/plain.json"   # for wrong
wrong "rpm: another epoch"          '.packages[2].externalRefs[0].referenceLocator |= sub("epoch=1"; "epoch=2")' "the package URL of another package"
wrong "rpm: no epoch"               '.packages[2].externalRefs[0].referenceLocator |= sub("&epoch=1"; "")' "the package URL of another package"
wrong "rpm: another source package" '.packages[3].externalRefs[0].referenceLocator |= sub("gcc14"; "gcc13")' "the package URL of another source package"
wrong "rpm: no source package"      '.packages[3].externalRefs[0].referenceLocator |= sub("&upstream=.*"; "")' "invalid package URL"
wrong "rpm: another architecture"   '.packages[1].externalRefs[0].referenceLocator |= sub("x86_64"; "aarch64")' "1 packages not in the image: PyYAML"
wrong "rpm: another distribution"   '.packages[1].externalRefs[0].referenceLocator |= sub("rpm/amzn"; "rpm/fedora")' "is of another distribution"
wrong "rpm: a package missing"      'del(.packages[1], .relationships[1])' "1 packages missing: PyYAML"
wrong "rpm: no release version"     '.packages[0].sourceInfo |= sub(" releasever=[^ ]*"; "")' "the manifest's releasever is not there"
wrong "rpm: GRUB for BIOS missing"  'del(.packages[6], .relationships[6])' "without being a package of it"
check "rpm: the source packages in the manifest" '[["PyYAML","5.4.1-2.amzn2023.0.6",["PyYAML"],null],["gcc14","14.2.1-7.amzn2023",["libstdc++"],null],["grub2","2.06-61.amzn2023",["grub2-efi-x64-ec2"],null]]' \
  "$("$ROOT/lib/sources.py" "$R" "$TMP/sources.json"; jq -c '.[:3] | map([.source, .version, .packages, .changelog])' "$TMP/sources.json")"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
