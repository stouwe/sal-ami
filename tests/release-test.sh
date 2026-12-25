#!/bin/bash
# Tests publish/release.py with a fake `gh` that keeps the releases in a directory: what it releases, what it
# refuses, re-runs, and which image files it deletes. Usage: tests/release-test.sh
set -euo pipefail
export LC_ALL=C.UTF-8

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0 BUILDS=0
mkdir "$TMP/bin"
export FAKE=$TMP/state IMAGES=$TMP/images.json RUNNER_TEMP=$TMP RETRY_DELAY=0 KEEP_IMAGES=2
export GITHUB_REPOSITORY=owner/repo GITHUB_RUN_ID=42 GITHUB_SHA=0123456789abcdef0123456789abcdef01234567
echo '[{"distro": "ubuntu", "release": "r", "arch": "amd64"}, {"distro": "ubuntu", "release": "r", "arch": "arm64"}]' >"$IMAGES"

# check <name> <want> <got>
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS $1"; else
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; cat "$TMP/log"; FAILS=$((FAILS + 1)); fi
}

# $FAKE/releases.json: what the API lists. $FAKE/assets/<id>, $FAKE/zip/<artifact name>.<id>, $FAKE/jobs.json: the run's
# jobs, with their annotations. $FAKE/writes: the calls that change something. FAIL_UPLOAD=<text>: uploading a file whose
# name has it (a glob) fails (after the files before it). TAKEN=<tag>: another run publishes a release with it first.
# LOST=1: publishing works, but the answer gets lost. $FAKE/latest: the tag of the latest release. RACE="<day> <day>": other
# runs publish releases with builds of those days as the latest: just before this one does, and before it asks for the latest.
cat >"$TMP/bin/gh" <<'FAKE'
#!/bin/bash
set -euo pipefail
R=$FAKE/releases.json
edit() { jq "$@" "$R" >"$FAKE/next" && mv "$FAKE/next" "$R"; }
# other <day>
other() {
  edit --arg d "$1" --argjson id "9$1" '. + [{id: $id, tag_name: "2026-01-\($d)", draft: false, body: "",
    assets: [{id: $id, name: "sal-ami-ubuntu-r-arm64-202601\($d)-052000-0123456789ab.manifest.json", state: "uploaded"}]}]'
  echo "2026-01-$1" >"$FAKE/latest"
}
read -r race1 race2 <<<"${RACE:-}" || true
args=("$@") jq=.
for ((i = 0; i < $#; i++)); do [[ "${args[i]}" != --jq ]] || jq=${args[i + 1]}; done
case "$*" in
  "api --paginate repos/owner/repo/actions/runs/$GITHUB_RUN_ID/jobs?per_page=20&filter=all "*) jq '{jobs: .}' "$FAKE/jobs.json" | jq -c "$jq" ;;
  "api --paginate repos/owner/repo/check-runs/"*"/annotations?per_page=100 "*) id=${3%/annotations*}
    jq --argjson id "${id##*/}" 'map(select(.id == $id))[0].annotations' "$FAKE/jobs.json" | jq -c "$jq" ;;
  "api repos/owner/repo/actions/runs/$GITHUB_RUN_ID --jq .created_at") echo "2026-01-01T00:00:00Z" ;;
  "api --paginate repos/owner/repo/releases?per_page=100 "*) jq -c "$jq" "$R" ;;
  "api repos/owner/repo/actions/runs/$GITHUB_RUN_ID/artifacts?per_page=100&name="*)
    for f in "$FAKE"/zip/*; do
      [[ -e "$f" ]] || continue
      jq -n --arg f "${f##*/}" --argjson size "$(stat -c %s "$f")" '{id: ($f | split(".")[1] | tonumber), name: ($f | split(".")[0]), expired: false, size_in_bytes: $size}'
    done | jq -s '{artifacts: .}' | jq -c "$jq" ;;
  "api repos/owner/repo/actions/artifacts/"*/zip) id=${2%/zip}; echo "${id##*/}" >>"$FAKE/downloads"; [[ -z "${SLOW:-}" || "$(echo "$FAKE"/zip/*."${id##*/}")" != *amd64* ]] || exec sleep 60; cat "$FAKE"/zip/*."${id##*/}" ;;
  "api -H Accept: application/octet-stream repos/owner/repo/releases/assets/"*) cat "$FAKE/assets/${4##*/}" ;;
  "api -X DELETE repos/owner/repo/releases/assets/"*)
    echo "delete $(jq -r --argjson id "${4##*/}" '.[].assets[] | select(.id == $id).name' "$R")" >>"$FAKE/writes"
    edit --argjson id "${4##*/}" 'map(.assets |= map(select(.id != $id)))' ;;
  "api -X DELETE repos/owner/repo/releases/"*)
    echo "delete release $(jq -r --argjson id "${4##*/}" '.[] | select(.id == $id).tag_name' "$R")" >>"$FAKE/writes"
    edit --argjson id "${4##*/}" 'map(select(.id != $id))' ;;
  "release create "*)
    [[ "$*" == *" --draft --target $GITHUB_SHA "* ]]
    echo "create $3" >>"$FAKE/writes"
    edit --arg t "$3" '. + [{id: ((map(.id) | max // 0) + 1), tag_name: $t, draft: true, body: "", assets: []}]' ;;
  "release upload "*)
    [[ "$*" == *" --clobber "* ]]
    for f in "$@"; do
      [[ "$f" == /* ]] || continue
      name=${f##*/}
      [[ -z "${FAIL_UPLOAD:-}" || "$name" != *$FAIL_UPLOAD* ]] || { echo "HTTP 500" >&2; exit 1; }
      id=$(($(cat "$FAKE/id") + 1)); echo $id >"$FAKE/id"
      cp "$f" "$FAKE/assets/$id"
      echo "upload $name" >>"$FAKE/writes"
      edit --arg t "$3" --arg n "$name" --argjson id $id \
        'map(if .tag_name == $t then .assets |= (map(select(.name != $n)) + [{id: $id, name: $n, state: "uploaded"}]) else . end)'
    done ;;
  "api repos/owner/repo/releases/latest --jq .tag_name")
    [[ -z "$race2" || -e "$FAKE/raced" ]] || { touch "$FAKE/raced"; other "$race2"; }
    cat "$FAKE/latest" ;;
  "release edit "*" --repo owner/repo --latest")
    [[ $# == 6 ]]
    echo "latest $3" >>"$FAKE/writes"; echo "$3" >"$FAKE/latest" ;;
  "release edit "*)
    [[ "$*" == *" --draft=false "* && "$6 $3" == "--tag draft-$GITHUB_RUN_ID" ]]
    if [[ "${TAKEN:-}" == "$7" && ! -e "$FAKE/taken" ]]; then
      touch "$FAKE/taken"
      edit --arg t "$7" '. + [{id: 900, tag_name: $t, draft: false, body: "", assets: []}]'
    fi
    ! jq -e --arg t "$7" 'any(.[]; .tag_name == $t and (.draft | not))' "$R" >/dev/null || { echo "HTTP 422: tag_name already_exists" >&2; exit 1; }
    [[ -z "$race1" ]] || other "$race1"
    [[ "$*" != *" --latest=true "* ]] || echo "$7" >"$FAKE/latest"
    echo "publish $7 $(grep -o -- '--latest=[a-z]*' <<<"$*")" >>"$FAKE/writes"
    cp "${args[$#-1]}" "$FAKE/notes.md"
    edit --arg t "$3" --arg new "$7" --rawfile body "$FAKE/notes.md" \
      'map(if .tag_name == $t then .draft = false | .tag_name = $new | .body = $body else . end)'
    [[ -z "${LOST:-}" ]] ;;
  *) echo "unexpected: gh $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$TMP/bin/gh"

reset() {
  rm -rf "$FAKE"; mkdir -p "$FAKE/assets" "$FAKE/zip"
  echo '[]' | tee "$FAKE/releases.json" >"$FAKE/jobs.json"; export GITHUB_RUN_ID=1; echo 100 >"$FAKE/id"; : >"$FAKE/writes"
}
# run <n>: starts another run, with nothing built or promoted yet
run() { export GITHUB_RUN_ID=$1; rm -f "$FAKE"/zip/*; echo '[]' >"$FAKE/jobs.json"; }
# promoted <arch> <message> [title]: a successful promote job of the run with that annotation
promoted() {
  jq --arg a "$1" --arg m "$2" --arg t "${3:-Promoted ubuntu r $1}" '. + [{id: (length + 1), name: "promote ubuntu r \($a)", conclusion: "success",
    annotations: (if $m == "" then [] else [{title: $t, message: $m}] end)}]' "$FAKE/jobs.json" >"$TMP/m" && mv "$TMP/m" "$FAKE/jobs.json"
}
# image <arch> <day of January 2026> <version of foo> [jq edit of the manifest] [sed edit of the annotation] [jq edit of the
# SBOM]: what the build and promote jobs leave. $HOUR: of the build.
image() {
  local d=$TMP/build sha
  rm -rf "$d"; mkdir "$d"
  { echo "$1 $2 $3"; head -c 3000000 /dev/zero; } >"$d/image.raw"
  sha=$(sha256sum "$d/image.raw" | cut -d' ' -f1)
  jq -n --arg sha "$sha" '{documentDescribes: ["SPDXRef-Image"], packages: [{SPDXID: "SPDXRef-Image", checksums: [{algorithm: "SHA256", checksumValue: $sha}]},
    {SPDXID: "SPDXRef-foo"}]}' | jq "${6:-.}" >"$d/sbom.spdx.json"
  jq -n --arg sbom "$(sha256sum "$d/sbom.spdx.json" | cut -d' ' -f1)" --arg arch "$1" --arg t "2026-01-$2T${HOUR:-05}:20:00Z" --arg v "$3" --arg sha "$sha" '{distro: "ubuntu", release: "r", arch: $arch,
    image_bytes: 1073741824, root_used_bytes: 300000000, package_count: 200, source_commit: env.GITHUB_SHA, built_at: $t,
    image_sha256: $sha, sbom_sha256: $sbom, packages: {foo: $v}, sources: [{source: "foo", version: $v, packages: ["foo"],
      changelog: (["3" + ([range(1000; 1030) | " CVE-2026-\(.)"] | add), "2 CVE-2026-0002", "1"] | map(select(.[:1] <= $v)))}]}' |
    jq "${4:-.}" >"$d/manifest.json"
  BUILDS=$((BUILDS + 1))
  (cd "$d" && python3 -m zipfile -c "$FAKE/zip/image-ubuntu-r-$1.$BUILDS" image.raw manifest.json sbom.spdx.json)
  promoted "$1" "$(sed "${5:-}" <<<"ami-0123456789abcdef0 sal-ami-ubuntu-r-$1-202601$2-${HOUR:-05}2000-${sha:0:12} sha256 $sha")"
}
# release: runs the script, prints its exit status
release() {
  local rc=0
  : >"$FAKE/writes"
  PATH="$TMP/bin:$PATH" python3 -I "${SCRIPT:-$ROOT/publish/release.py}" >"$TMP/log" 2>&1 || rc=$?
  echo "$rc"
}
short() { sed -E 's/sal-ami-ubuntu-r-(a[a-z]*64)-202601([0-9]{2})-([0-9]{2})2000-[0-9a-f]{12}/\1-\2-\3/g'; }   # amd64-05-05: day, hour
writes() { short <"$FAKE/writes" | xargs; }
assets() { jq -r --arg t "2026-01-$1" '.[] | select(.tag_name == $t).assets[].name' "$FAKE/releases.json" | short | LC_ALL=C sort | xargs; }
tags() { jq -r '.[].tag_name' "$FAKE/releases.json" | xargs; }
# file <release> <name, shortened>: its content
file() {
  cat "$FAKE/assets/$(jq -r --arg t "2026-01-$1" '.[] | select(.tag_name == $t).assets[] | "\(.id) \(.name)"' "$FAKE/releases.json" | short | awk -v n="$2" '$2 == n {print $1}')"
}
# sums <release>: whether SHA256SUMS is right and covers every other file
sums() {
  rm -rf "$TMP/dl"; mkdir "$TMP/dl"
  jq -r --arg t "2026-01-$1" '.[] | select(.tag_name == $t).assets[] | "\(.id) \(.name)"' "$FAKE/releases.json" | while read -r id name; do
    cp "$FAKE/assets/$id" "$TMP/dl/$name"; done
  (cd "$TMP/dl" && sha256sum --quiet -c SHA256SUMS >/dev/null 2>&1 && [[ $(wc -l <SHA256SUMS) == $(($(find . -type f | wc -l) - 1)) ]] && echo right) || echo wrong
}
both() { image amd64 "$@"; image arm64 "$@"; }
ALL="SHA256SUMS amd64-05-05.manifest.json amd64-05-05.raw.zst amd64-05-05.spdx.json arm64-05-05.manifest.json arm64-05-05.raw.zst arm64-05-05.spdx.json changes.json"
ARM="SHA256SUMS arm64-05-05.manifest.json arm64-05-05.raw.zst arm64-05-05.spdx.json changes.json"

# --- The first release ---

reset; both 05 1
check "first release: exit status" 0 "$(release)"
check "first release: a draft until every file is there" "create draft-1 upload amd64-05-05.raw.zst upload amd64-05-05.manifest.json upload amd64-05-05.spdx.json \
upload arm64-05-05.raw.zst upload arm64-05-05.manifest.json upload arm64-05-05.spdx.json upload changes.json upload SHA256SUMS publish 2026-01-05 --latest=true" "$(writes)"
check "first release: the file unpacks to the promoted image" "$(sha256sum "$TMP/build/image.raw" | cut -d' ' -f1)" \
  "$(file 05 arm64-05-05.raw.zst | zstd -dc | sha256sum | cut -d' ' -f1)"
check "first release: SHA256SUMS covers every other file" right "$(sums 05)"
check "first release: notes" "1 1" "$(grep -c '^The first release of this image' "$FAKE/notes.md") $(grep -c 'zstd -d sal-ami-ubuntu-r-amd64-20260105-.*.raw.zst' "$FAKE/notes.md")"
check "first release: the SBOM is the build's" "$(sha256sum <"$TMP/build/sbom.spdx.json")" "$(file 05 arm64-05-05.spdx.json | sha256sum)"
check "first release: the notes say what the SBOMs are" 1 "$(grep -c 'spdx.json.*SBOM in SPDX 2.3' "$FAKE/notes.md")"
check "first release: notes without line breaks inside paragraphs" 0 "$(grep -A1 -E '^[A-Z].*[a-z,]$' "$FAKE/notes.md" | grep -c '^[a-z]' || true)"
check "re-run after publishing: nothing written, and it says so" "0  1" "$(release) $(writes) $(grep -c '::notice title=Already released::' "$TMP/log")"
rm "$FAKE"/zip/*; HOUR=09 both 13 2   # all jobs again, a week later
check "re-run of the whole run after publishing: the release stays, the new images are named" "0  2026-01-05 1" \
  "$(release) $(writes) $(tags) $(grep -c '::warning title=Already released::.*arm64-20260113' "$TMP/log")"

# --- The next week, with an upgrade ---

run 2; both 12 2
check "second release" 0 "$(release)"
check "second release: changes since the first" '["2026-01-05",[{"source":"foo","from":"1","to":"2","cves":["CVE-2026-0002"]}]]' \
  "$(file 12 changes.json | jq -c '.images[0] | [.previous, .upgraded]')"
# shellcheck disable=SC2016  # Markdown, not expansions
check "second release: notes, once for both architectures" \
  '- `foo` `1` → `2`: [CVE-2026-0002](https://ubuntu.com/security/CVE-2026-0002)' "$(grep '^- ' "$FAKE/notes.md")"

# --- More than one a day ---

run 3; HOUR=09 image amd64 12 3
check "second run of a day: a release of its own" "0 create draft-3 upload amd64-12-09.raw.zst upload amd64-12-09.manifest.json upload amd64-12-09.spdx.json upload changes.json \
upload SHA256SUMS publish 2026-01-12.2 --latest=true delete amd64-12-05.raw.zst" "$(release) $(writes)"
check "second run of a day: compared with the first" '["2026-01-12",30]' "$(file 12.2 changes.json | jq -c '.images[0] | [.previous, (.upgraded[0].cves | length)]')"
check "second run of a day: 10 CVEs in the notes" 1 "$(grep -c '20 more CVEs, listed in' "$FAKE/notes.md")"
check "second run of a day: the first keeps the image that has no newer one" "SHA256SUMS amd64-12-05.manifest.json amd64-12-05.spdx.json arm64-12-05.manifest.json arm64-12-05.raw.zst arm64-12-05.spdx.json changes.json" "$(assets 12)"
run 4; HOUR=11 both 12 3
export TAKEN=2026-01-12.3
check "another run takes the tag first: the next one" "0 publish 2026-01-12.4 --latest=true" "$(release) $(grep publish "$FAKE/writes")"
export TAKEN=""
run 5; HOUR=12 both 12 3
export LOST=1
check "publishing worked, but the answer got lost: once" "0 1" "$(release) $(grep -c publish "$FAKE/writes")"
export LOST=""

# --- Late runs ---

run 6; both 02 1
check "a run that finishes after newer ones: its own date, not \"latest\"" "0 publish 2026-01-02 --latest=false" "$(release) $(grep publish "$FAKE/writes")"
check "a run that finishes after newer ones: compared with none newer than itself" null "$(file 02 changes.json | jq -c '.images[0].previous')"
reset; HOUR=09 both 12 2; release >/dev/null
run 2; both 12 1
check "an older run of the same day: neither \"latest\" nor in place of the newer files" \
  "0 publish 2026-01-12.2 --latest=false delete arm64-12-05.raw.zst delete amd64-12-05.raw.zst" "$(release) $(grep 'publish\|delete' "$FAKE/writes" | short | xargs)"
check "an older run of the same day: the newer one keeps its images" 2 "$(assets 12 | grep -o 'raw.zst' | wc -l)"
reset; both 05 1; release >/dev/null
run 2; both 12 2; release >/dev/null
run 3; image amd64 06 1; image arm64 13 3   # a run of the 6th whose arm64 was built again on the 13th
check "a run of several days gets the date of its newest image" "0 publish 2026-01-13 --latest=true" "$(release) $(grep publish "$FAKE/writes")"
check "each file has its own build date" "SHA256SUMS amd64-06-05.manifest.json amd64-06-05.raw.zst amd64-06-05.spdx.json arm64-13-05.manifest.json arm64-13-05.raw.zst arm64-13-05.spdx.json changes.json" "$(assets 13)"

# --- Two runs at the same time ---

export RACE
reset; both 05 1; RACE=12
check "a newer release is published while this run publishes: that one is the latest" \
  "0 publish 2026-01-05 --latest=true latest 2026-01-12 2026-01-12" "$(release) $(grep 'publish\|latest' "$FAKE/writes" | xargs) $(cat "$FAKE/latest")"
reset; both 12 1; RACE=05
check "an older release is published just before this one: this one is the latest, without another change" \
  "0 publish 2026-01-12 --latest=true 2026-01-12" "$(release) $(grep 'publish\|latest' "$FAKE/writes" | xargs) $(cat "$FAKE/latest")"
reset; both 05 1; RACE="12 19"
check "another one while this run corrects that: the newest is the latest" "0 latest 2026-01-12 latest 2026-01-19 2026-01-19" \
  "$(release) $(grep '^latest' "$FAKE/writes" | xargs) $(cat "$FAKE/latest")"
RACE=""

# --- Old image files ---

reset; both 05 1; release >/dev/null; run 2; both 12 1; release >/dev/null; run 3; image amd64 19 1
check "the newest 2 days of each image stay" "0 publish 2026-01-19 --latest=true delete amd64-05-05.raw.zst" "$(release) $(tail -2 "$FAKE/writes" | short | xargs)"
check "nothing changed" 1 "$(grep -c '^No package changes.$' "$FAKE/notes.md")"
check "an image that was not promoted is left out" "SHA256SUMS amd64-19-05.manifest.json amd64-19-05.raw.zst amd64-19-05.spdx.json changes.json" "$(assets 19)"
jq '. + [{id: 99, tag_name: "v1.0", draft: false, body: "", assets: [{id: 99, name: "sal-ami-ubuntu-r-amd64-20250101-052000-0123456789ab.raw.zst", state: "uploaded"}]}]' \
  "$FAKE/releases.json" >"$TMP/m"; mv "$TMP/m" "$FAKE/releases.json"
run 4; image amd64 26 1
check "another release than ours stays as it is" "0 1" "$(release) $(jq '.[] | select(.tag_name == "v1.0").assets | length' "$FAKE/releases.json")"

# --- Something fails ---

export FAIL_UPLOAD
for f in SHA256SUMS changes.json; do
  reset; both 05 1; FAIL_UPLOAD=$f
  check "uploading $f fails: red, and still a draft" "1 draft-1 true" "$(release) $(tags) $(jq '.[0].draft' "$FAKE/releases.json")"
  FAIL_UPLOAD=""
  check "uploading $f fails: a re-run starts that draft again" "0 delete release draft-1 2026-01-05 right $ALL" \
    "$(release) $(head -1 "$FAKE/writes") $(tags) $(sums 05) $(assets 05)"
  run 2; HOUR=09 image amd64 05 2; FAIL_UPLOAD=$f
  check "uploading $f fails in the second run of a day: the first release stays right" "1 right $ALL" "$(release) $(sums 05) $(assets 05)"
  FAIL_UPLOAD=""
  check "uploading $f fails in the second run of a day: a re-run completes its own" "0 2026-01-05 2026-01-05.2 right" "$(release) $(tags) $(sums 05.2)"
done
for f in amd64 'amd64*manifest'; do
  reset; both 05 1; FAIL_UPLOAD=$f
  check "uploading $f fails: the other image is released, without leftovers, and the run is red" "1 $ARM right" "$(release) $(assets 05) $(sums 05)"
done
reset; both 05 1; FAIL_UPLOAD=64
check "uploading every image fails: no release and no empty draft" "1 " "$(release) $(tags)"
FAIL_UPLOAD=""

# --- What it refuses ---

# refused <name> <manifest edit> <edit of the annotation> [<edit of the SBOM>]
refused() {
  reset; image amd64 05 1 "$2" "$3" "${4:-}"; image arm64 05 1
  check "refused: $1" "1 $ARM right" "$(release) $(assets 05) $(sums 05)"
}
refused "an annotation without the sha256"    . 's/ sha256.*//'
refused "another image's name"                . 's/r-amd64/r-arm64/'
refused "more text after it"                  . 's/$/ x/'
refused "an image that is not the promoted AMI's" . 's/-[0-9a-f]* sha256 .*/-000000000000 sha256 '"$(printf '0%.0s' {1..64})/"
refused "a manifest of another image"         '.arch = "arm64"' ''
refused "a manifest of another commit"        '.source_commit = "f00"' ''
refused "another build time than the AMI's"   '.built_at = "2026-01-06T05:20:00Z"' ''
refused "a build time in the future"          '.built_at = "2099-01-05T05:20:00Z"' 's/20260105/20990105/'
refused "a build time before this run"        '.built_at = "2025-12-31T05:20:00Z"' 's/20260105/20251231/'
check "refused: and the date of the others is the release's" "2026-01-05 --latest=true" "$(sed -n 's/^publish //p' "$FAKE/writes")"
refused "HTML in a version"                   '.sources[0].version = "<img src=x>"' ''
refused "a manifest without source packages"  'del(.sources)' ''
refused "a manifest that is no object"        '[1]' ''
refused "an SBOM that is not the manifest's"  '.sbom_sha256 = "0" * 64' ''
refused "a manifest without an SBOM"          'del(.sbom_sha256)' ''
refused "an SBOM of another image"            . '' '.packages[0].checksums[0].checksumValue = "0" * 64'
refused "an SBOM that describes no image"     . '' '.documentDescribes = []'
refused "an SBOM with too many packages"      . '' '.packages += [range(2000) | {SPDXID: "SPDXRef-\(.)"}]'
refused "an SBOM that is no object"           . '' '[1]'
# zip <name> <python statements that change the archive p, with its members m>: the same for the artifact itself
zip_() {
  reset; image amd64 05 1; image arm64 05 1
  python3 - "$FAKE"/zip/image-ubuntu-r-amd64.* "$2" <<'PY'
import hashlib, json, sys, zipfile
p = sys.argv[1]
with zipfile.ZipFile(p) as z:
    m = {n: z.read(n) for n in z.namelist()}
def write(m, how=zipfile.ZIP_DEFLATED):
    with zipfile.ZipFile(p, "w", how) as z:
        for n in m: z.writestr(n, m[n])
def patch(local, central, value):   # a header field of every member
    b = bytearray(open(p, "rb").read())
    for magic, at in ((b"PK\3\4", local), (b"PK\1\2", central)):
        i = -1
        while (i := b.find(magic, i + 1)) >= 0: b[i + at] = value
    open(p, "wb").write(b)
exec(sys.argv[2])
PY
  check "refused: $1" "1 $ARM right" "$(release) $(assets 05) $(sums 05)"
}
zip_ "a file that doesn't match its manifest" 'm["image.raw"] = b"other"; write(m)'
zip_ "not a zip"                         'open(p, "w").write("not a zip")'
zip_ "a zip without the image"           'del m["image.raw"]; write(m)'
zip_ "a zip without the SBOM"            'del m["sbom.spdx.json"]; write(m)'
zip_ "an SBOM that is too large"         's = m["sbom.spdx.json"]; big = s + b" " * 3000000; j = json.loads(m["manifest.json"]); j["sbom_sha256"] = hashlib.sha256(big).hexdigest(); m |= {"sbom.spdx.json": big, "manifest.json": json.dumps(j).encode()}; write(m)'
check "refused: an SBOM that is too large, before unpacking it" 1 "$(grep -c "the artifact's files are too large" "$TMP/log")"
zip_ "a zip with the encrypted flag"     'patch(6, 8, 1)'
zip_ "a zip with an unknown compression" 'patch(8, 10, 99)'
zip_ "a zip with broken data"            'write(m); b = bytearray(open(p, "rb").read()); i = b.find(b"image.raw") + 200; b[i:i+64] = b"\xff" * 64; open(p, "wb").write(b)'
zip_ "a manifest that is not text"       'm["manifest.json"] = b"\xff\xfe\0"; write(m)'
zip_ "a deeply nested manifest"          'm["manifest.json"] = b"[" * 1000000; write(m)'

reset; image amd64 05 1; image arm64 05 1; truncate -s 1100M "$FAKE"/zip/image-ubuntu-r-amd64.*
check "refused: an artifact that is too large, before downloading it" "1 $ARM 1" "$(release) $(assets 05) $(wc -l <"$FAKE/downloads")"
reset; image amd64 05 1; image arm64 05 1; export SLOW=1
check "refused: an image that takes too long, and the next one gets its own time" "1 $ARM 2" "$(IMAGE_TIME=8 release) $(assets 05) $(wc -l <"$FAKE/downloads")"

export SLOW=""
# A zstd that hangs, without reading or closing its pipe, on the amd64 image: when it packs, or when it unpacks (-d).
cat >"$TMP/bin/zstd" <<FAKE
#!/bin/bash
[[ -z "\${HANG:-}" || "\$*" != *"\$HANG"*amd64* ]] || { echo \$\$ >"\$FAKE/hanging"; exec sleep 25; }
exec $(command -v zstd) "\$@"
FAKE
chmod +x "$TMP/bin/zstd"
export HANG
for HANG in "-f -T0" "-d -c"; do
  reset; image amd64 05 1; image arm64 05 1; SECONDS=0
  check "refused: an image whose zstd $HANG hangs; it is killed, and the next one gets its own time" "1 $ARM 1 yes gone" \
    "$(IMAGE_TIME=8 release) $(assets 05) $(grep -c '^::error.*amd64::it took too long' "$TMP/log") $( ((SECONDS < 20)) && echo yes || echo "$SECONDS s") $(kill -0 "$(cat "$FAKE/hanging")" 2>/dev/null && echo running || echo gone)"
done
HANG=""

# The time is up between the checksums of an image's two files.
cat >"$TMP/late.py" <<PY
import signal, sys
sys.path.insert(0, "$ROOT/publish")
import release
sha256 = release.sha256
def late(stream):
    if "amd64" in str(stream.name) and str(stream.name).endswith(".manifest.json"):
        signal.raise_signal(signal.SIGALRM)
    return sha256(stream)
release.sha256 = late
release.main()
PY
reset; both 05 1
check "refused: an image whose time is up between its checksums, with all of its files" "1 $ARM right 1" \
  "$(SCRIPT=$TMP/late.py release) $(assets 05) $(sums 05) $(file 05 changes.json | jq '.images | length')"

# --- An odd manifest in the last releases ---

# rewrite <release> <jq edit>: of the amd64 manifest in it
rewrite() {
  local id; id=$(jq -r --arg t "2026-01-$1" '.[] | select(.tag_name == $t).assets[] | select(.name | test("amd64.*manifest")).id' "$FAKE/releases.json")
  jq "$2" "$FAKE/assets/$id" >"$TMP/m" && mv "$TMP/m" "$FAKE/assets/$id"
}
MANY='.sources = [range(1000) | {source: "s\(.)", version: "1", packages: ["\("p" * 100)\(.)"], changelog: null}]'
reset; both 05 1; release >/dev/null; run 2; image amd64 06 1 "$MANY"; image arm64 06 1
check "an image with too many changes: left out, the other is released" "1 SHA256SUMS arm64-06-05.manifest.json arm64-06-05.raw.zst arm64-06-05.spdx.json changes.json" "$(release) $(assets 06)"
run 3; image amd64 07 1; release >/dev/null; rewrite 07 "$MANY"
run 4; image amd64 08 2
check "a release with too many changes since the last: compared with the one before" "0 2026-01-05" "$(release) $(file 08 changes.json | jq -r '.images[0].previous')"

# --- What counts as promoted ---

reset; image arm64 05 1; promoted amd64 "main moved on" "Not promoted: ubuntu r amd64"
check "superseded: left out, and no error" "0 $ARM" "$(release) $(assets 05)"
reset; image arm64 05 1; image amd64 05 1; jq 'map(if .id == 2 then .conclusion = "failure" else . end)' "$FAKE/jobs.json" >"$TMP/m"; mv "$TMP/m" "$FAKE/jobs.json"
check "a promote job that failed: left out" "0 $ARM" "$(release) $(assets 05)"
reset; image arm64 05 1; promoted amd64 ""
check "a promote job that succeeded without a word is an error" "1 $ARM" "$(release) $(assets 05)"
reset; image arm64 05 1; image amd64 05 1; jq 'map(if .id == 2 then .name = "ubuntu r amd64" else . end)' "$FAKE/jobs.json" >"$TMP/m"; mv "$TMP/m" "$FAKE/jobs.json"
check "another job that says an image was promoted is not believed" "0 $ARM" "$(release) $(assets 05)"
reset
check "nothing promoted: no release" "0 1 " "$(release) $(grep -c 'No image was promoted' "$TMP/log") $(writes)"

# --- Long notes ---

jq -n '{run: 1, images: [range(10) as $i | {distro: "ubuntu", release: "r\($i)", arch: "amd64", name: "n", time: "2026-01-05T05:20:00Z", image_bytes: 1,
  download_bytes: 1, used_bytes: 1, package_count: 1, previous: "2026-01-01", used_bytes_change: 0, added: [], removed: [],
  upgraded: [range(150) | {source: "www.example\(.).com", from: "1", to: "2", cves: [range(1000; 1030) | "CVE-2026-\(.)"]}]}]}' >"$TMP/long.json"
python3 -I "$ROOT/publish/release.py" notes "$TMP/long.json" 2026-01-05 >"$TMP/long.md"
check "long notes: below GitHub's limit, and they say where the rest is" "yes 1" \
  "$( (($(wc -m <"$TMP/long.md") < 125000)) && echo yes) $(tail -1 "$TMP/long.md" | grep -c 'changes.json')"
jq '.images |= .[:2]' "$TMP/long.json" >"$TMP/m"; python3 -I "$ROOT/publish/release.py" notes "$TMP/m" 2026-01-05 >"$TMP/long.md"
check "less long: fewer CVEs per package, but every package and the instructions" "300 1" \
  "$(grep -c '^- .*28 more CVEs, listed in' "$TMP/long.md") $(grep -c '^## Use an image' "$TMP/long.md")"
# shellcheck disable=SC2016  # Markdown, not expansions
check "a name that looks like a web address is not a link" 0 "$(sed 's/`[^`]*`//g' "$TMP/long.md" | grep -c example || true)"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
