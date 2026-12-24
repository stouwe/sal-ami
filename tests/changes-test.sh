#!/bin/bash
# Tests lib/sources.py (source packages and CVEs, from made-up .deb files) and metrics/changes.py (what changed
# between two builds). Usage: tests/changes-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0

# check <name> <want> <got>
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS $1"; else
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; FAILS=$((FAILS + 1)); fi
}

# --- lib/sources.py ---

R=$TMP/root
mkdir -p "$R/var/lib/dpkg/info" "$R/var/lib/dpkg/updates" "$R/var/cache/apt/archives"
# package <name> <version> <source field, may be empty> [changelog file name, content on stdin]
package() {
  local d=$TMP/deb
  rm -rf "$d"; mkdir -p "$d/DEBIAN"
  printf 'Package: %s\nVersion: %s\nArchitecture: amd64\nMaintainer: t\nDescription: t\n%s' "$1" "$2" "${3:+Source: $3
}" >"$d/DEBIAN/control"
  grep -qx "Package: $1" "$R/var/lib/dpkg/status" 2>/dev/null ||
  { sed '/^Description/d' "$d/DEBIAN/control"; printf 'Status: install ok installed\nDescription: t\n\n'; } >>"$R/var/lib/dpkg/status"
  if [[ -n "${4:-}" ]]; then mkdir -p "$d/usr/share/doc/$1"; gzip >"$d/usr/share/doc/$1/$4"; fi
  dpkg-deb --root-owner-group -b "$d" "$R/var/cache/apt/archives/$1_${2//:/%3a}_amd64.deb" >/dev/null
}
# entry <source> <version> <text>
entry() { printf '%s (%s) stable; urgency=medium\n\n  * %s\n\n -- T <t@t>  Thu, 01 Jan 2026 00:00:00 +0000\n\n' "$1" "$2" "$3"; }

{ entry openssl 1:3.0-2 "Fix CVE-2026-0002 and CVE-2026-1234567, not XCVE-2026-9999 or CVE-26-1"
  entry openssl 1:3.0-1 "Nothing"; } | package libssl3 1:3.0-2+b1 "openssl (1:3.0-2)" changelog.Debian.gz
package openssl 1:3.0-2+b1 "openssl (1:3.0-2)"   # the smaller file, without a changelog
entry native 5 "CVE-2025-0005" | package native 5 "" changelog.gz
echo "Changes in 9.9: CVE-2020-0001" | package upstream-only 9.9 "" changelog.gz
package broken 1 ""; echo "not a package" >"$R/var/cache/apt/archives/broken_1_amd64.deb"
for n in $(seq 25 -1 1); do entry long "$n" "CVE-2026-00$((n + 10))"; done | package long 25 "" changelog.Debian.gz
sources() { python3 "$ROOT/lib/sources.py" "$R" "$TMP/sources.json" >"$TMP/log"; }
sources
s() { jq -c --arg s "$1" '.[] | select(.source == $s) | '"$2" "$TMP/sources.json"; }
check "sources: packages grouped, source version, CVE ids per changelog entry" \
  '["1:3.0-2",["libssl3","openssl"],{"oldest":"1:3.0-1","cves":{"1:3.0-2":["CVE-2026-0002","CVE-2026-1234567"]}}]' \
  "$(s openssl '[.version, .packages, .changelog]')"
check "sources: a package without a Debian revision" '{"oldest":"5","cves":{"5":["CVE-2025-0005"]}}' "$(s native .changelog)"
check "sources: upstream's changelog is not the package's" null "$(s upstream-only .changelog)"
check "sources: a broken package is no error" null "$(s broken .changelog)"
check "sources: the newest 20 entries" '["6",20]' "$(s long '[.changelog.oldest, (.changelog.cves | length)]')"
rm "$R"/var/cache/apt/archives/{native,libssl3}_*
entry upstream-only 9.9 "CVE-2020-0001" | package upstream-only 9.9 "" changelog.Debian.gz
sources
check "sources: a second run adds what the first didn't find" '{"oldest":"9.9","cves":{"9.9":["CVE-2020-0001"]}}' "$(s upstream-only .changelog)"
check "sources: and keeps the rest" '"1:3.0-1"' "$(s openssl .changelog.oldest)"

# --- metrics/changes.py diff ---

# source <name> <version> <packages, comma-separated> <oldest changelog entry, or null> [cves object]
source_() {
  jq -nc --arg s "$1" --arg v "$2" --arg p "$3" --arg o "$4" --argjson c "${5:-"{}"}" '{source: $s, version: $v, packages: ($p / ","),
    changelog: (if $o == "null" then null else {oldest: $o, cves: $c} end)}'
}
# manifest <file> <built_at> <used bytes>, sources on stdin
manifest() {
  mkdir -p "$(dirname "$1")"
  jq -s --arg t "$2" --argjson used "$3" '{distro: "d", release: "r", arch: "amd64", built_at: $t, root_used_bytes: $used,
    package_count: 200, packages: {}, source_commit: env.GITHUB_SHA, sources: .}' >"$1"
}
D() { python3 -I "$ROOT/metrics/changes.py" diff "$TMP/old.json" "$TMP/new.json"; }

{ source_ openssl 3.0.13-0ubuntu3.9 libssl3t64,openssl 1.0
  source_ sudo 1.9-3 sudo 1.0
  source_ tzdata 2026a tzdata null
  source_ nolog 1 nolog null
  source_ short 1.0-1 short 1.0-1
  source_ shorter 1.0-1 shorter 1.0-1
  source_ back 2 back 1
  source_ odd 1 odd 1
  source_ gone 1 gone,gone-data null
  source_ systemd 257 systemd 1
  source_ linux-aws 7.0.0-1021.21 linux-modules-7.0.0-1021-aws,linux-modules-extra 7.0.0-1001.1
  source_ linux-meta-aws 7.0.0-1021.21 linux-aws 7.0.0-1001.1
  source_ linux-aws-7.0 7.0.0-1021.21 linux-tools-7.0.0-1021-aws 7.0.0-1001.1
  source_ linux-signed-amd64 6.12.121+1 linux-image-6.12.121+deb13-cloud-amd64,linux-image-cloud-amd64 6.12.1-1
} | manifest "$TMP/old.json" 2026-01-01T00:00:00Z 300000000
{ source_ openssl 3.0.13-0ubuntu3.10 libssl3t64,openssl 1.0 \
    '{"3.0.13-0ubuntu3.10": ["CVE-2026-0010", "CVE-2026-10000"], "3.0.13-0ubuntu3.9": ["CVE-2026-0009"], "3.0.13-0ubuntu3.10~pre": ["CVE-2025-0001"]}'
  source_ sudo 1.9-3 sudo 1.0 '{"1.9-3": ["CVE-2026-0003"]}'
  source_ tzdata 2026b tzdata 2020a
  source_ nolog 2 nolog null
  source_ short 1.0-5 short 1.0-3 '{"1.0-4": ["CVE-2026-0004"]}'
  source_ shorter 1.0-5 shorter 1.0-3
  source_ odd 2 odd 1 '{"2:": ["CVE-2026-0006"]}'
  source_ back 1 back 0 '{"1": ["CVE-2026-0005"]}'
  source_ systemd 257 systemd,libpam-systemd 1
  source_ curl 8 curl null
  source_ linux-aws 7.0.0-1022.22 linux-modules-7.0.0-1022-aws,linux-modules-extra 7.0.0-1001.1 '{"7.0.0-1022.22": ["CVE-2026-0022"]}'
  source_ linux-meta-aws 7.0.0-1022.22 linux-aws 7.0.0-1001.1
  source_ linux-aws-7.3 7.3.0-1001.1 linux-tools-7.3.0-1001-aws 7.0.0-1001.1 '{"7.3.0-1001.1": ["CVE-2026-0073"], "7.0.0-1021.21": ["CVE-2026-0021"]}'
  source_ linux-signed-amd64 6.12.122+1 linux-image-6.12.122+deb13-cloud-amd64,linux-image-cloud-amd64 6.12.1-1
} | manifest "$TMP/new.json" 2026-01-02T00:00:00Z 301000000
D >"$TMP/diff.json"
u() { jq -c --arg s "$1" '.upgraded[] | select(.source == $s) | del(.source)' "$TMP/diff.json"; }
check "diff: CVEs of the entries after the old version, in dpkg's order, newest first" \
  '{"from":"3.0.13-0ubuntu3.9","to":"3.0.13-0ubuntu3.10","cves":["CVE-2026-10000","CVE-2026-0010","CVE-2025-0001"]}' "$(u openssl)"
check "diff: an upgrade that names no CVEs" '{"from":"2026a","to":"2026b","cves":[]}' "$(u tzdata)"
check "diff: no changelog, CVEs unknown" '{"from":"1","to":"2","cves":null}' "$(u nolog)"
check "diff: a changelog that starts after the old version may miss some" '{"from":"1.0-1","to":"1.0-5","cves":["CVE-2026-0004"],"more":true}' "$(u short)"
check "diff: and when it names none, they are unknown" '{"from":"1.0-1","to":"1.0-5","cves":null}' "$(u shorter)"
check "diff: a changelog entry with a version dpkg can't compare" '{"from":"1","to":"2","cves":null}' "$(u odd)"
check "diff: a downgrade fixes nothing" '{"from":"2","to":"1","downgraded":true,"cves":null}' "$(u back)"
check "diff: Ubuntu's kernel is one upgrade" '{"from":"7.0.0-1021.21","to":"7.0.0-1022.22","cves":["CVE-2026-0022"]}' "$(u linux-aws)"
check "diff: so is Debian's" '{"from":"6.12.121+1","to":"6.12.122+1","cves":[]}' "$(u linux-signed-amd64)"
check "diff: a kernel from another source package" \
  '{"from":"7.0.0-1021.21","to":"7.3.0-1001.1","from_source":"linux-aws-7.0","cves":["CVE-2026-0073"],"more":true}' "$(u linux-aws-7.3)"
check "diff: nothing about unchanged packages" 10 "$(jq '.upgraded | length' "$TMP/diff.json")"
check "diff: added, also from a source package that was there" '[{"package":"curl","version":"8"},{"package":"libpam-systemd","version":"257"}]' \
  "$(jq -c .added "$TMP/diff.json")"
check "diff: removed" '[{"package":"gone","version":"1"},{"package":"gone-data","version":"1"}]' "$(jq -c .removed "$TMP/diff.json")"
check "diff: size" 1000000 "$(jq .used_bytes_change "$TMP/diff.json")"
cp "$TMP/new.json" "$TMP/old.json"
check "diff: nothing changed" '{"used_bytes_change":0,"upgraded":[],"added":[],"removed":[]}' "$(D | jq -c .)"

# --- metrics/changes.py record ---

export GITHUB_SHA=0123456789abcdef0123456789abcdef01234567
DATA=$TMP/data; mkdir "$DATA"
# build <n> <day of January 2026> <version of foo> [jq edit of the manifest]: records a build with AMI id ...n
build() {
  source_ foo "$3" foo 1 '{"2": ["CVE-2026-0002"]}' | manifest "$TMP/a/ami-d-r-amd64/manifest.json" "2026-01-$2T00:00:00Z" 300000000
  if [[ -n "${4:-}" ]]; then jq "$4" "$TMP/a/ami-d-r-amd64/manifest.json" >"$TMP/m" && mv "$TMP/m" "$TMP/a/ami-d-r-amd64/manifest.json"; fi
  jq -nc --arg id "ami-0000000$1" --arg t "2026-01-$2T00:00:00Z" '{time: $t, commit: env.GITHUB_SHA, run: 42, distro: "d", release: "r",
    arch: "amd64", image_id: $id, used_bytes: 1, boot: null}' >"$TMP/records.jsonl"
  python3 -I "$ROOT/metrics/changes.py" record "$TMP/a" "$TMP/records.jsonl" "$DATA" 2>"$TMP/log"
}
ids() { jq -r .image_id "$DATA/changes.jsonl" | sed 's/ami-0000000//' | xargs; }
build 1 02 1
check "record: first build of an image" '{"time":"2026-01-02T00:00:00Z","commit":"'$GITHUB_SHA'","run":42,"distro":"d","release":"r","arch":"amd64","image_id":"ami-00000001","previous":null}' \
  "$(cat "$DATA/changes.jsonl")"
build 2 03 2
check "record: an upgrade" '["ami-00000001",0,[{"source":"foo","from":"1","to":"2","cves":["CVE-2026-0002"]}]]' \
  "$(tail -1 "$DATA/changes.jsonl" | jq -c '[.previous, .used_bytes_change, .upgraded]')"
sum=$(cat "$DATA"/changes.jsonl "$DATA"/packages/* | md5sum)
unchanged() { check "$1" "$sum ${2:-0}" "$(cat "$DATA"/changes.jsonl "$DATA"/packages/* | md5sum) $(grep -c '::warning' "$TMP/log" || true)"; }
build 2 03 2;                                         unchanged "record: the same build again"
build 3 01 3;                                         unchanged "record: a build older than the recorded one"
build 3 04 3 'del(.sources)';                         unchanged "record: a manifest from before source packages were recorded"
build 3 04 3 '.sources[0].source = "<img src=x>"';    unchanged "record: HTML in a name" 1
build 3 04 3 '.sources[0].version = "3\n::error::x"'; unchanged "record: a line break in a version" 1
check "record: hostile text is quoted in the log" 1 "$(wc -l <"$TMP/log")"
build 3 04 3 '.sources[0].version = "-3"';            unchanged "record: a version that looks like an option" 1
build 3 04 3 '.sources[0].version = "3:"';            unchanged "record: a version dpkg can't compare" 1
build 3 04 3 '.sources[0].packages = {"a": 1}';       unchanged "record: the wrong type" 1
build 3 04 3 '.sources[0].changelog.cves["2"][0] = "CVE-2026-0002)](http://x"'; unchanged "record: more than a CVE id" 1
build 3 04 3 '.sources = [range(6000) | {}]';         unchanged "record: too many packages" 1
build 3 04 3 '.root_used_bytes = 1e400';              unchanged "record: not a number of bytes" 1
head -c 6000000 /dev/zero >"$TMP/big"; cp "$TMP/big" "$TMP/a/ami-d-r-amd64/manifest.json"
python3 -I "$ROOT/metrics/changes.py" record "$TMP/a" "$TMP/records.jsonl" "$DATA" 2>"$TMP/log"; unchanged "record: too large" 1
build 3 05 2
check "record: a build without changes is a record too" '[]' "$(tail -1 "$DATA/changes.jsonl" | jq -c .upgraded)"
jq -nc '{distro: "d", release: "other", arch: "amd64", image_id: "ami-0000000other"}' >"$TMP/m"
for n in $(seq 40); do jq -c --arg id "ami-0000000$n" '.image_id = $id' <(tail -1 "$DATA/changes.jsonl"); done >>"$TMP/m"
mv "$TMP/m" "$DATA/changes.jsonl"
build 50 06 2
check "record: the newest 30 per image are kept" "other $(seq -s' ' 12 40) 50" "$(ids)"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
