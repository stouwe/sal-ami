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

# $FAKE/releases.json: what the API lists. $FAKE/assets/<id>, $FAKE/zip/<artifact name>.<id>, $FAKE/date: the run's
# start. $FAKE/writes: the calls that change something. FAIL_UPLOAD=<text>: uploading a file whose name has it fails.
cat >"$TMP/bin/gh" <<'FAKE'
#!/bin/bash
set -euo pipefail
R=$FAKE/releases.json
edit() { jq "$@" "$R" >"$FAKE/next" && mv "$FAKE/next" "$R"; }
args=("$@") jq=.
for ((i = 0; i < $#; i++)); do [[ "${args[i]}" != --jq ]] || jq=${args[i + 1]}; done
case "$*" in
  "api repos/owner/repo/actions/runs/42 "*) jq -n --arg d "$(<"$FAKE/date")" '{created_at: $d}' | jq -r "$jq" ;;
  "api --paginate repos/owner/repo/releases?per_page=100 "*) jq -c "$jq" "$R" ;;
  "api repos/owner/repo/actions/runs/42/artifacts?per_page=100&name="*)
    for f in "$FAKE"/zip/*; do
      [[ -e "$f" ]] || continue
      jq -n --arg f "${f##*/}" '{id: ($f | split(".")[1] | tonumber), name: ($f | split(".")[0]), expired: false}'
    done | jq -s '{artifacts: .}' | jq -c "$jq" ;;
  "api repos/owner/repo/actions/artifacts/"*/zip) id=${2%/zip}; cat "$FAKE"/zip/*."${id##*/}" ;;
  "api -H Accept: application/octet-stream repos/owner/repo/releases/assets/"*) cat "$FAKE/assets/${4##*/}" ;;
  "api -X DELETE repos/owner/repo/releases/assets/"*)
    echo "delete $(jq -r --argjson id "${4##*/}" '.[].assets[] | select(.id == $id).name' "$R")" >>"$FAKE/writes"
    edit --argjson id "${4##*/}" 'map(.assets |= map(select(.id != $id)))' ;;
  "release create "*)
    [[ "$*" == *" --draft --target $GITHUB_SHA "* ]]
    echo "create $3" >>"$FAKE/writes"
    edit --arg t "$3" '. + [{id: (length + 1), tag_name: $t, draft: true, assets: []}]' ;;
  "release upload "*)
    [[ "$*" == *" --clobber "* ]]
    for f in "$@"; do
      [[ "$f" == /* ]] || continue
      name=${f##*/}
      [[ -z "${FAIL_UPLOAD:-}" || "$name" != *"$FAIL_UPLOAD"* ]] || { echo "HTTP 500" >&2; exit 1; }
      id=$(($(cat "$FAKE/id") + 1)); echo $id >"$FAKE/id"
      cp "$f" "$FAKE/assets/$id"
      echo "upload $name" >>"$FAKE/writes"
      edit --arg t "$3" --arg n "$name" --argjson id $id \
        'map(if .tag_name == $t then .assets |= (map(select(.name != $n)) + [{id: $id, name: $n, state: "uploaded"}]) else . end)'
    done ;;
  "release edit "*)
    [[ "$*" == *" --draft=false "* ]]
    latest=$(grep -o -- '--latest=[a-z]*' <<<"$*")
    echo "publish $3 $latest" >>"$FAKE/writes"
    [[ "$(jq -r --arg t "$3" '.[] | select(.tag_name == $t).tag_name' "$R")" == "$3" ]]
    cp "${args[$#-1]}" "$FAKE/notes.md"
    edit --arg t "$3" 'map(if .tag_name == $t then .draft = false else . end)' ;;
  *) echo "unexpected: gh $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$TMP/bin/gh"

reset() {
  rm -rf "$FAKE" "$TMP/a"; mkdir -p "$FAKE/assets" "$FAKE/zip" "$TMP/a"
  echo '[]' >"$FAKE/releases.json"; echo 100 >"$FAKE/id"; : >"$FAKE/writes"
}
# image <arch> <day of January 2026> <version of foo> [jq edit of the manifest] [jq edit of promote.json]: what the
# build and promote jobs leave
image() {
  local d=$TMP/build sha time="2026-01-$2T05:20:00Z"
  rm -rf "$d"; mkdir "$d"
  { echo "$1 $2 $3"; head -c 3000000 /dev/zero; } >"$d/image.raw"
  sha=$(sha256sum "$d/image.raw" | cut -d' ' -f1)
  jq -n --arg arch "$1" --arg t "$time" --arg v "$3" --arg sha "$sha" '{distro: "ubuntu", release: "r", arch: $arch, image_bytes: 1073741824,
    root_used_bytes: 300000000, package_count: 200, source_commit: env.GITHUB_SHA, built_at: $t, image_sha256: $sha,
    packages: {foo: $v}, sources: [{source: "foo", version: $v, packages: ["foo"], changelog: {oldest: "1",
      cves: ({"2": ["CVE-2026-0002"], "3": [range(1000; 1030) | "CVE-2026-\(.)"]} | with_entries(select(.key <= $v)))}}]}' | jq "${4:-.}" >"$d/manifest.json"
  rm -f "$FAKE/zip/image-ubuntu-r-$1".*; BUILDS=$((BUILDS + 1))
  (cd "$d" && python3 -m zipfile -c "$FAKE/zip/image-ubuntu-r-$1.$BUILDS" image.raw manifest.json)
  mkdir -p "$TMP/a/promote-ubuntu-r-$1"
  jq -n --arg n "sal-ami-ubuntu-r-$1-202601$2-052000-${sha:0:12}" --arg sha "$sha" '{image_id: "ami-0123456789abcdef0", name: $n,
    region: "x", status: "promoted", image_sha256: $sha}' | jq "${5:-.}" >"$TMP/a/promote-ubuntu-r-$1/promote.json"
}
# release <day of January 2026>: runs the script, prints its exit status
release() {
  local rc=0
  echo "2026-01-$1T05:17:00Z" >"$FAKE/date"; : >"$FAKE/writes"
  PATH="$TMP/bin:$PATH" python3 -I "$ROOT/publish/release.py" "$TMP/a" >"$TMP/log" 2>&1 || rc=$?
  echo "$rc"
}
writes() { xargs <"$FAKE/writes"; }
assets() { jq -r --arg t "2026-01-$1" '.[] | select(.tag_name == $t).assets[].name' "$FAKE/releases.json" | LC_ALL=C sort | xargs; }
# file <name>: content of the newest asset of that name
file() { cat "$FAKE/assets/$(jq --arg n "$1" '[.[].assets[] | select(.name == $n).id] | max' "$FAKE/releases.json")"; }
P=sal-ami-ubuntu-r

# --- The first release ---

reset; image amd64 05 1; image arm64 05 1
check "first release: exit status" 0 "$(release 05)"
check "first release: a draft until every file is there" "create 2026-01-05 upload $P-amd64-2026-01-05.raw.zst upload $P-amd64-2026-01-05.manifest.json \
upload $P-arm64-2026-01-05.raw.zst upload $P-arm64-2026-01-05.manifest.json upload changes.json upload SHA256SUMS publish 2026-01-05 --latest=true" "$(writes)"
check "first release: the file unpacks to the promoted image" "$(jq -r .image_sha256 "$TMP/a/promote-ubuntu-r-arm64/promote.json")" \
  "$(file "$P-arm64-2026-01-05.raw.zst" | zstd -dc | sha256sum | cut -d' ' -f1)"
mkdir "$TMP/dl"
for f in $(assets 05); do file "$f" >"$TMP/dl/$f"; done
check "first release: SHA256SUMS covers every other file" "5 0" "$(wc -l <"$TMP/dl/SHA256SUMS") $(cd "$TMP/dl" && sha256sum --quiet -c SHA256SUMS >&2; echo $?)"
check "first release: notes" "1 1" "$(grep -c '^The first release of this image' "$FAKE/notes.md") $(grep -c 'zstd -d sal-ami-ubuntu-r-amd64-2026-01-05.raw.zst' "$FAKE/notes.md")"
check "first release: notes without line breaks inside paragraphs" 0 "$(grep -A1 -E '^[A-Z].*[a-z,]$' "$FAKE/notes.md" | grep -c '^[a-z]' || true)"
check "re-run: nothing written" "0 " "$(release 05) $(writes)"

# --- The next week, with an upgrade ---

image amd64 12 2; image arm64 12 2
check "second release" 0 "$(release 12)"
check "second release: changes since the first" '["2026-01-05",[{"source":"foo","from":"1","to":"2","cves":["CVE-2026-0002"]}]]' \
  "$(file changes.json | jq -c '.images[0] | [.previous, .upgraded]')"
# shellcheck disable=SC2016  # Markdown, not expansions
check "second release: notes, once for both architectures" \
  '- **foo** `1` → `2`: [CVE-2026-0002](https://ubuntu.com/security/CVE-2026-0002)' "$(grep '^- ' "$FAKE/notes.md")"
image amd64 12 3
sed -i 's/20260112-052000/20260112-090000/' "$TMP/a/promote-ubuntu-r-amd64/promote.json"   # a second run on that day
check "same day, a newer image: only that one is replaced" "0 upload $P-amd64-2026-01-12.raw.zst upload $P-amd64-2026-01-12.manifest.json \
upload changes.json upload SHA256SUMS publish 2026-01-12 --latest=true" "$(release 12) $(writes)"
check "same day: compared with the release before, both images in the notes" "2 31 1" \
  "$(file changes.json | jq '.images | length') $(file changes.json | jq '.images[0].upgraded[0].cves | length') $(grep -c '21 more CVEs, listed in' "$FAKE/notes.md")"
image amd64 12 1
check "same day, an older image (a run that finished late): nothing written" "0 " "$(release 12) $(writes)"

# --- Old image files ---

image amd64 19 3; image arm64 19 3
check "third release: the image files of the first are deleted" \
  "0 publish 2026-01-19 --latest=true delete $P-amd64-2026-01-05.raw.zst delete $P-arm64-2026-01-05.raw.zst" "$(release 19) $(tail -3 "$FAKE/writes" | xargs)"
check "third release: the first keeps the rest" "SHA256SUMS changes.json $P-amd64-2026-01-05.manifest.json $P-arm64-2026-01-05.manifest.json" "$(assets 05)"
check "third release: only arm64 has changes" 1 "$(grep -c '^- \*\*foo' "$FAKE/notes.md")"
image amd64 26 3; rm -r "$TMP/a/promote-ubuntu-r-arm64"
check "an image that was not promoted is left out" "0 $P-amd64-2026-01-26.manifest.json" "$(release 26) $(assets 26 | xargs -n1 | grep manifest)"
check "nothing changed" 1 "$(grep -c '^No package changes.$' "$FAKE/notes.md")"
image amd64 26 3; image arm64 02 3
jq '. + [{id: 9, tag_name: "v1.0", draft: false, assets: [{id: 9, name: "sal-ami-x-v1.0.raw.zst", state: "uploaded"}]}]' "$FAKE/releases.json" >"$TMP/m"
mv "$TMP/m" "$FAKE/releases.json"; rm -r "$TMP/a/promote-ubuntu-r-amd64"
check "an older run that finishes last is not \"latest\", and its images go at once" "0 publish 2026-01-02 --latest=false delete $P-arm64-2026-01-02.raw.zst" \
  "$(release 02) $(tail -2 "$FAKE/writes" | xargs)"
check "another release than ours stays as it is" sal-ami-x-v1.0.raw.zst "$(jq -r '.[] | select(.tag_name == "v1.0").assets[].name' "$FAKE/releases.json")"

# --- An interrupted run ---

reset; image amd64 05 1; image arm64 05 1
export FAIL_UPLOAD=SHA256SUMS
check "interrupted: the job fails, the release stays a draft" "1 true" "$(release 05) $(jq '.[0].draft' "$FAKE/releases.json")"
export FAIL_UPLOAD=""
check "interrupted: a re-run finishes the same release" "0 false 1" "$(release 05) $(jq -r '"\(.[0].draft) \(length)"' "$FAKE/releases.json")"

# --- What it refuses ---

# refused <name> <manifest edit> <promote.json edit> <want: exit status and number of manifests released>
refused() {
  reset; image amd64 05 1 "$2" "$3"; image arm64 05 1
  check "refused: $1" "$4" "$(release 05) $(assets 05 | xargs -n1 | grep -c manifest)"
}
refused "superseded, not promoted: no error"  . '{image_id, status: "superseded"}' "0 1"
refused "promote.json without the sha256"     . 'del(.image_sha256)' "1 1"
refused "another image's name"                . '.name |= sub("amd64"; "arm64")' "1 1"
refused "a name that doesn't end there"       . '.name += "\n::error::x"' "1 1"
refused "an image that is not the promoted AMI's" . '.image_sha256 = "\("0" * 64)" | .name |= sub("[0-9a-f]{12}$"; "0" * 12)' "1 1"
refused "a manifest of another image"         '.arch = "arm64"' . "1 1"
refused "a manifest of another commit"        '.source_commit = "f00"' . "1 1"
refused "HTML in a version"                   '.sources[0].version = "<img src=x>"' . "1 1"
refused "a manifest without source packages"  'del(.sources)' . "1 1"
# The manifest names the promoted image, but the file is another one.
reset; image amd64 05 1; image arm64 05 1
(cd "$TMP/build" && echo other >image.raw && jq '.arch = "amd64"' manifest.json >m && mv m manifest.json)
sha=$(jq -r .image_sha256 "$TMP/a/promote-ubuntu-r-amd64/promote.json")
jq --arg sha "$sha" '.image_sha256 = $sha' "$TMP/build/manifest.json" >"$TMP/m" && mv "$TMP/m" "$TMP/build/manifest.json"
rm "$FAKE"/zip/image-ubuntu-r-amd64.*; (cd "$TMP/build" && python3 -m zipfile -c "$FAKE/zip/image-ubuntu-r-amd64.999" image.raw manifest.json)
check "refused: a file that doesn't match its manifest" "1 $P-arm64-2026-01-05.manifest.json" "$(release 05) $(assets 05 | xargs -n1 | grep manifest)"
echo "not a zip" >"$FAKE/zip/image-ubuntu-r-amd64.999"
reset; image amd64 05 1; echo "not a zip" >"$FAKE/zip/image-ubuntu-r-amd64.999"
check "refused: a broken artifact, and no release without images" "1 " "$(release 05) $(writes)"
reset
check "nothing promoted: no release" "0 1" "$(release 05) $(grep -c 'No image was promoted' "$TMP/log")"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
