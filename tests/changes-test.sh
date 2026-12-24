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
# Its doc directory is a link to another package's, as in many Ubuntu packages.
package linked 1 "base-pkg (1)"; package linked-data 1 "base-pkg (1)"
rm -rf "$TMP/deb/usr"; mkdir -p "$TMP/deb/usr/share/doc"; ln -s linked-base "$TMP/deb/usr/share/doc/linked"
sed -i 's/linked-data/linked/' "$TMP/deb/DEBIAN/control"; dpkg-deb --root-owner-group -b "$TMP/deb" "$R/var/cache/apt/archives/linked_1_amd64.deb" >/dev/null
{ entry base-pkg 1 "CVE-2026-0007"; } | package linked-base 1 "base-pkg (1)" changelog.Debian.gz
{ entry expat 2.9.0-1~deb13u1 "Rebuild for trixie"; entry expat 2.9.0-1 "CVE-2026-0008"; } | package libexpat1 2.9.0-1~deb13u1 "expat" changelog.Debian.gz
{ entry linux-signed-amd64 6.12.122+1 "Sign kernel from linux 6.12.122-1, CVE-2026-0122"; entry linux 6.12.116-1 "CVE-2026-0116"
  entry linux 6.12.115-2 "CVE-2026-0115"; } | package linux-image-6.12.122+deb13-cloud-amd64 6.12.122-1 "linux-signed-amd64 (6.12.122+1)" changelog.gz
{ entry oddly 3 "CVE-2026-0003"; entry oddly "2_2" "CVE-2026-0002"; entry oddly 1 "CVE-2026-0001"; } | package oddly 3 "" changelog.Debian.gz
{ for n in $(seq 14 -1 5); do entry cut "$n" "CVE-2026-00$((n + 10))"; done
  printf "# For older changelog entries, run 'apt-get changelog cut'\n"; } | package cut 14 "" changelog.Debian.gz
for n in $(seq 25 -1 1); do entry long "$n" "CVE-2026-00$((n + 10))"; done | package long 25 "" changelog.Debian.gz
sources() { python3 "$ROOT/lib/sources.py" "$R" "$TMP/sources.json" >"$TMP/log"; }
sources
s() { jq -c --arg s "$1" '.[] | select(.source == $s) | '"$2" "$TMP/sources.json"; }
check "sources: packages grouped, source version, CVE ids per changelog entry" \
  '["1:3.0-2",["libssl3","openssl"],["1:3.0-2 CVE-2026-0002 CVE-2026-1234567","1:3.0-1"]]' \
  "$(s openssl '[.version, .packages, .changelog]')"
check "sources: a package without a Debian revision" '["5 CVE-2025-0005"]' "$(s native .changelog)"
check "sources: upstream's changelog is not the package's" null "$(s upstream-only .changelog)"
check "sources: a broken package is no error" null "$(s broken .changelog)"
check "sources: the newest 20 entries" '["25 CVE-2026-0035","6 CVE-2026-0016",20]' "$(s long '[.changelog[0], .changelog[-1], (.changelog | length)]')"
check "sources: a doc directory that is a link: the changelog of the package it links to" '["1 CVE-2026-0007"]' "$(s base-pkg .changelog)"
check "sources: entries in the order of the file, not of the versions" '["2.9.0-1~deb13u1","2.9.0-1 CVE-2026-0008"]' "$(s expat .changelog)"
check "sources: Debian's signed kernel: the unsigned one's versions as its own" \
  '["6.12.122+1 CVE-2026-0122","6.12.116+1 CVE-2026-0116","6.12.115+2 CVE-2026-0115"]' "$(s linux-signed-amd64 .changelog)"
check "sources: nothing below an entry with a strange version" '["3 CVE-2026-0003"]' "$(s oddly .changelog)"
check "sources: a changelog that Ubuntu cut at 10 entries" '[10,"5 CVE-2026-0015"]' "$(s cut '[(.changelog | length), .changelog[-1]]')"
rm "$R"/var/cache/apt/archives/{native,libssl3}_*
entry upstream-only 9.9 "CVE-2020-0001" | package upstream-only 9.9 "" changelog.Debian.gz
sources
check "sources: a second run adds what the first didn't find" '["9.9 CVE-2020-0001"]' "$(s upstream-only .changelog)"
check "sources: and keeps the rest" '"1:3.0-1"' "$(s openssl '.changelog[-1]')"

# --- metrics/changes.py diff ---

# source_ <name> <version> <packages, comma-separated> [changelog entry]...
source_() {
  jq -nc --arg s "$1" --arg v "$2" --arg p "$3" '{source: $s, version: $v, packages: ($p / ","),
    changelog: (if $ARGS.positional == [] then null else $ARGS.positional end)}' --args -- "${@:4}"
}
# manifest <file> <built_at> <used bytes> [packages: {name: version}], sources on stdin
manifest() {
  mkdir -p "$(dirname "$1")"
  jq -s --arg t "$2" --argjson used "$3" --argjson packages "${4:-{\}}" '{distro: "d", release: "r", arch: "amd64", built_at: $t, root_used_bytes: $used,
    package_count: 200, packages: ($ARGS.named.packages // {}), source_commit: env.GITHUB_SHA, sources: .}' >"$1"
}
D() { python3 -I "$ROOT/metrics/changes.py" diff "$TMP/old.json" "$TMP/new.json"; }

{ source_ openssl 3.0.13-0ubuntu3.9 libssl3t64,openssl
  source_ sudo 1.9-3 sudo
  source_ tzdata 2026a tzdata
  source_ nolog 1 nolog
  source_ short 1.0-1 short
  source_ rebuilt 3.5.4-1~deb13u1 rebuilt
  source_ rebased 3.5.1-1~deb13u1 rebased
  source_ skipped 1.5-1 skipped
  source_ back 2 back
  source_ gone 1 gone,gone-data
  source_ systemd 257 systemd
  source_ linux-aws 7.0.0-1021.21 linux-modules-7.0.0-1021-aws,linux-modules-extra
  source_ linux-meta-aws 7.0.0-1021.21 linux-aws
  source_ linux-signed-aws 7.0.0-1021.21 linux-image-7.0.0-1021-aws
  source_ linux-aws-7.0 7.0.0-1021.21 linux-tools-7.0.0-1021-aws
  source_ linux-signed-amd64 6.12.115+1 linux-image-6.12.115+deb13-cloud-amd64,linux-image-cloud-amd64
} | manifest "$TMP/old.json" 2026-01-01T00:00:00Z 300000000 '{"gone": "1+b2", "gone-data": "1", "sudo": "1.9-3+b1"}'
{ source_ openssl 3.0.13-0ubuntu3.10 libssl3t64,openssl "3.0.13-0ubuntu3.10 CVE-2026-0010 CVE-2026-10000" \
    "3.0.13-0ubuntu3.10~pre CVE-2025-0001" "3.0.13-0ubuntu3.9 CVE-2026-0009" "3.0.13-0ubuntu3.8 CVE-2026-0008"
  source_ sudo 1.9-3 sudo "1.9-3 CVE-2026-0003"
  source_ tzdata 2026b tzdata 2026b 2026a
  source_ nolog 2 nolog
  source_ short 1.0-5 short 1.0-5 "1.0-4 CVE-2026-0004" 1.0-3
  source_ rebuilt 3.5.4-1~deb13u2 rebuilt "3.5.4-1~deb13u2 CVE-2026-0052" 3.5.4-1~deb13u1 "3.5.4-1 CVE-2026-0050" 3.5.3-1
  source_ rebased 3.5.4-1~deb13u1 rebased "3.5.4-1~deb13u1 CVE-2026-0054" 3.5.4-1 "3.5.1-1 CVE-2026-0051"
  source_ skipped 1.6-1 skipped "1.6-1 CVE-2026-0016" "1.4-1 CVE-2026-0014"
  source_ back 1 back "1 CVE-2026-0005" 0
  source_ systemd 257 systemd,libpam-systemd 257
  source_ curl 8 curl
  source_ linux-aws 7.0.0-1022.22 linux-modules-7.0.0-1022-aws,linux-modules-extra "7.0.0-1022.22 CVE-2026-0022" 7.0.0-1021.21
  source_ linux-meta-aws 7.0.0-1022.22+1 linux-aws 7.0.0-1022.22+1
  source_ linux-signed-aws 7.0.0-1022.21 linux-image-7.0.0-1022-aws 7.0.0-1022.21
  source_ linux-aws-7.3 7.3.0-1001.1 linux-tools-7.3.0-1001-aws "7.3.0-1001.1 CVE-2026-0073" "7.0.0-1021.21 CVE-2026-0021"
  source_ linux-signed-amd64 6.12.122+1 linux-image-6.12.122+deb13-cloud-amd64,linux-image-cloud-amd64 "6.12.122+1 CVE-2026-0122" \
    "6.12.116+1 CVE-2026-0116" "6.12.115+2 CVE-2026-0115" "6.12.115+1 CVE-2026-0111"
} | manifest "$TMP/new.json" 2026-01-02T00:00:00Z 301000000 '{"curl": "1:8+b1", "sudo": "1.9-3+b1"}'
D >"$TMP/diff.json"
u() { jq -c --arg s "$1" '.upgraded[] | select(.source == $s) | del(.source)' "$TMP/diff.json"; }
check "diff: CVEs of the entries above the old version, newest first" \
  '{"from":"3.0.13-0ubuntu3.9","to":"3.0.13-0ubuntu3.10","cves":["CVE-2026-10000","CVE-2026-0010","CVE-2025-0001"]}' "$(u openssl)"
check "diff: an upgrade that names no CVEs" '{"from":"2026a","to":"2026b","cves":[]}' "$(u tzdata)"
check "diff: no changelog, CVEs unknown" '{"from":"1","to":"2","cves":null}' "$(u nolog)"
check "diff: a changelog that starts after the old version: unknown" '{"from":"1.0-1","to":"1.0-5","cves":null}' "$(u short)"
check "diff: also when its last entry only sorts above the old version, which had that fix" \
  '{"from":"3.5.1-1~deb13u1","to":"3.5.4-1~deb13u1","cves":null}' "$(u rebased)"
check "diff: an entry below the old version's counts as old, although its version sorts above it" \
  '{"from":"3.5.4-1~deb13u1","to":"3.5.4-1~deb13u2","cves":["CVE-2026-0052"]}' "$(u rebuilt)"
check "diff: the old version is not in the changelog, though older ones are: unknown" '{"from":"1.5-1","to":"1.6-1","cves":null}' "$(u skipped)"
check "diff: a downgrade: unknown" '{"from":"2","to":"1","cves":null}' "$(u back)"
check "diff: Ubuntu's kernel is one upgrade" '{"from":"7.0.0-1021.21","to":"7.0.0-1022.22","cves":["CVE-2026-0022"]}' "$(u linux-aws)"
check "diff: so is Debian's, with the uploads in between" \
  '{"from":"6.12.115+1","to":"6.12.122+1","cves":["CVE-2026-0122","CVE-2026-0116","CVE-2026-0115"]}' "$(u linux-signed-amd64)"
check "diff: a kernel from another source package: CVEs unknown" \
  '{"from":"7.0.0-1021.21","to":"7.3.0-1001.1","from_source":"linux-aws-7.0","cves":null}' "$(u linux-aws-7.3)"
check "diff: nothing about unchanged packages, nor about linux-meta and linux-signed" 11 "$(jq '.upgraded | length' "$TMP/diff.json")"
check "diff: added, with its own version, also from a source package that was there" '[{"package":"curl","version":"1:8+b1"},{"package":"libpam-systemd","version":"257"}]' \
  "$(jq -c .added "$TMP/diff.json")"
check "diff: removed, with its own version" '[{"package":"gone","version":"1+b2"},{"package":"gone-data","version":"1"}]' "$(jq -c .removed "$TMP/diff.json")"
check "diff: size" 1000000 "$(jq .used_bytes_change "$TMP/diff.json")"
cp "$TMP/new.json" "$TMP/old.json"
check "diff: nothing changed" '{"used_bytes_change":0,"upgraded":[],"added":[],"removed":[]}' "$(D | jq -c .)"

# --- metrics/changes.py record ---

export GITHUB_SHA=0123456789abcdef0123456789abcdef01234567
DATA=$TMP/data; mkdir "$DATA"
# build <n> <day of January 2026> <version of foo> [jq edit of the manifest]: records a build with AMI id ...n
build() {
  source_ foo "$3" foo "2 CVE-2026-0002" 1 | manifest "$TMP/a/ami-d-r-amd64/manifest.json" "2026-01-$2T00:00:00Z" 300000000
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
build 3 04 3 '.packages = {"foo": "<img src=x>"}';     unchanged "record: HTML in a package's own version" 1
build 3 04 3 '.packages = ["foo"]';                   unchanged "record: the wrong type of packages" 1
build 3 04 3 '.sources[0].packages = {"a": 1}';       unchanged "record: the wrong type" 1
build 3 04 3 '.sources[0].changelog[0] = "2 CVE-2026-0002)](http://x"'; unchanged "record: more than a CVE id" 1
build 3 04 3 '.sources[0].changelog = {"oldest": "1", "cves": {}}'; unchanged "record: the wrong kind of changelog" 1
build 3 04 3 '.sources = [range(6000) | {}]';         unchanged "record: too many packages" 1
build 3 04 3 '.root_used_bytes = 1e400';              unchanged "record: not a number of bytes" 1
build 3 04 3 '.sources[0].changelog = [range(1001) | tostring]'; unchanged "record: too many changelog entries" 1
build 3 04 3 '.sources[0].packages = [range(900) | "p\(.)"] | .sources = [.sources[0] + (range(3) | {source: "s\(.)"})]'
                                                      unchanged "record: too many packages in all" 1
build 3 04 3 '.built_at = "2099-01-04T00:00:00Z"';    unchanged "record: a build from the future" 1
head -c 6000000 /dev/zero >"$TMP/big"; cp "$TMP/big" "$TMP/a/ami-d-r-amd64/manifest.json"
python3 -I "$ROOT/metrics/changes.py" record "$TMP/a" "$TMP/records.jsonl" "$DATA" 2>"$TMP/log"; unchanged "record: too large" 1
n=$(wc -l <"$DATA/changes.jsonl")

# As much work as the limits allow, in manifests of 2 MB: 1998 upgrades that each look through 1000 entries for a version
# that isn't there, and then one that has to read 134,500 CVE ids.
jq -nc '(range(999) | {source: "s", version: "1.\(.)", packages: ["p\(.)", "q\(.)"]}), {source: "z", version: "0", packages: ["z"]}' |
  manifest "$TMP/old.json" 2026-01-01T00:00:00Z 1
jq -nc '("p", "q") as $p | {source: "s", version: $p, packages: [range(999) | "\($p)\(.)"], changelog: [range(1000) | "1.x\(.)"]}' >"$TMP/m"
jq -nc '{source: "z", version: "1", packages: ["z"], changelog: ["1" + ([range(134500) | " CVE-2026-\(10000 + . % 90000)"] | add), "0"]}' >>"$TMP/m"
manifest "$TMP/new.json" 2026-01-02T00:00:00Z 1 <"$TMP/m"
size=$(stat -c %s "$TMP/new.json"); SECONDS=0; D >"$TMP/m" 2>&1 || true
check "diff: as much work as the limits allow: refused, in time" "yes changes.py: the changelogs of the upgrades name more than 20000 CVEs yes" \
  "$( ((size > 2000000 && size <= 2097152)) && echo yes || echo "$size bytes") $(cat "$TMP/m") $( ((SECONDS < 20)) && echo yes || echo "$SECONDS s")"
build 3 04 3 '.sources = [range(1000) | {source: "s\(.)", version: "1", packages: ["\("p" * 100)\(.)"], changelog: null}]'
check "record: more changes than fit: no record of this build, and it says so" "$n 1" "$(wc -l <"$DATA/changes.jsonl") $(grep -c '::warning.*the changes take' "$TMP/log")"
build 4 05 3
check "record: nor of the next one, that is compared with it" "$n 1" "$(wc -l <"$DATA/changes.jsonl") $(grep -c '::warning.*the changes take' "$TMP/log")"
build 5 06 3
check "record: but of the one after" "$((n + 1)) ami-00000004 0" "$(wc -l <"$DATA/changes.jsonl") $(tail -1 "$DATA/changes.jsonl" | jq -r .previous) $(grep -c '::warning' "$TMP/log")"

# Files of an earlier run that were cut off.
truncate -s -20 "$DATA/changes.jsonl"; truncate -s -20 "$DATA/packages/d-r-amd64.json"
build 6 07 3
check "record: damaged files cost the damaged line and one comparison" "$((n + 1)) null 2" \
  "$(wc -l <"$DATA/changes.jsonl") $(tail -1 "$DATA/changes.jsonl" | jq .previous) $(grep -c '::warning' "$TMP/log")"
build 7 08 3
check "record: and then it goes on" "$((n + 2)) ami-00000006 0" "$(wc -l <"$DATA/changes.jsonl") $(tail -1 "$DATA/changes.jsonl" | jq -r .previous) $(grep -c '::warning' "$TMP/log")"
build 3 09 3
check "record: a build without changes is a record too" '[]' "$(tail -1 "$DATA/changes.jsonl" | jq -c .upgraded)"

# The packages of the last build have the versions that are not their source package's.
build 8 10 3 '.packages = {foo: "3", bar: "1+b1", baz: "1"} | .sources += [{source: "bar", version: "1", packages: ["bar", "baz"], changelog: null}]'
check "record: only the versions that differ are kept" '{"bar":"1+b1"}' "$(jq -c .packages "$DATA/packages/d-r-amd64.json")"
cp -r "$DATA" "$TMP/data2"
build 9 11 3
check "record: a removed package has its own version" '[{"package":"bar","version":"1+b1"},{"package":"baz","version":"1"}]' \
  "$(tail -1 "$DATA/changes.jsonl" | jq -c .removed)"
rm -r "$DATA"; mv "$TMP/data2" "$DATA"
jq -c 'del(.packages)' "$DATA/packages/d-r-amd64.json" >"$TMP/m"; mv "$TMP/m" "$DATA/packages/d-r-amd64.json"
build 9 11 3
check "record: a last build from before that was kept can be compared with too" 'ami-00000008 ["bar","baz"] 0' \
  "$(tail -1 "$DATA/changes.jsonl" | jq -r '"\(.previous) \(.removed | map(.package))"') $(grep -c '::warning' "$TMP/log" || true)"
jq -nc '{distro: "d", release: "other", arch: "amd64", image_id: "ami-0000000other"}' >"$TMP/m"
for n in $(seq 40); do jq -c --arg id "ami-0000000$n" '.image_id = $id' <(tail -1 "$DATA/changes.jsonl"); done >>"$TMP/m"
mv "$TMP/m" "$DATA/changes.jsonl"
build 50 12 2
check "record: the newest 30 per image are kept" "other $(seq -s' ' 12 40) 50" "$(ids)"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
