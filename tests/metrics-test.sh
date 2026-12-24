#!/bin/bash
# Tests metrics/record.sh and metrics/update.sh with made-up artifacts and a local repository as the remote,
# and the boot times tests/ec2-smoke.sh puts in smoke-test.json. Usage: tests/metrics-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null   # no signing, no hooks
export GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 GITHUB_RUN_ID=42 IMAGES="$TMP/images.json"
echo '[{"distro": "d", "release": "r", "arch": "amd64"}, {"distro": "d", "release": "r", "arch": "arm64"}]' >"$IMAGES"

# check <name> <want> <got>
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS $1"; else
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; FAILS=$((FAILS + 1)); fi
}

# artifacts <dir> <arch> <AMI id>: what the publish and smoke-test jobs upload
artifacts() {
  mkdir -p "$1/ami-d-r-$2" "$1/smoke-test-d-r-$2"
  jq -n --arg arch "$2" '{distro: "d", release: "r", arch: $arch, image_bytes: 1073741824, root_used_bytes: 300000000,
    package_count: 200, packages: {bash: "5"}, source_commit: env.GITHUB_SHA, built_at: "2026-01-02T03:04:05Z"}' \
    >"$1/ami-d-r-$2/manifest.json"
  jq -n --arg id "$3" '{image_id: $id, snapshot_id: "snap-1", snapshot_bytes: 400000000}' >"$1/ami-d-r-$2/ami.json"
  jq -n --arg id "$3" '{image_id: $id, instance_id: "i-secret", instance_type: "t3.nano", market: "spot", subnet: "subnet-secret",
    result: "passed", boots: {first: {ssh_s: 20, kernel_s: 0.8, login_possible_s: 7.5, userspace_s: 13.5}, second: {ssh_s: 18, kernel_s: null, userspace_s: null}}}' \
    >"$1/smoke-test-d-r-$2/smoke-test.json"
}

# --- record.sh ---

artifacts "$TMP/a" amd64 ami-0123456789abcdef0
out=$("$ROOT/metrics/record.sh" "$TMP/a" 2>"$TMP/err")
want='{"time":"2026-01-02T03:04:05Z","commit":"'$GITHUB_SHA'","run":42,"distro":"d","release":"r","arch":"amd64","image_id":"ami-0123456789abcdef0","used_bytes":300000000,"packages":200,"snapshot_bytes":400000000,"instance_type":"t3.nano","market":"spot","boot":{"ssh_s":20,"kernel_s":0.8,"login_possible_s":7.5,"userspace_s":13.5},"reboot":{"ssh_s":18,"kernel_s":null,"login_possible_s":null,"userspace_s":null}}'
check "record: only the known fields, and only the image that has artifacts" "$want" "$out"

# variant <name> <want: a jq filter's output on the record, or "none"> <filter> <file> <jq edit of that file>
variant() {
  local got
  rm -rf "$TMP/v"; cp -r "$TMP/a" "$TMP/v"
  jq "$5" "$TMP/a/$4" >"$TMP/v/$4"
  got=$("$ROOT/metrics/record.sh" "$TMP/v" 2>"$TMP/err" | jq -c "$3")
  check "record: $1" "$2" "${got:-none}"
}
S=smoke-test-d-r-amd64/smoke-test.json A=ami-d-r-amd64/ami.json M=ami-d-r-amd64/manifest.json
variant "tested in an earlier attempt: size without boot times" '[300000000,null,null]' '[.used_bytes, .instance_type, .boot]' \
  $S '{image_id, result: "already-promoted"}'
variant "no snapshot size" null .snapshot_bytes $A 'del(.snapshot_bytes)'
variant "failed smoke test" none . $S '.result = "failed"'
check "record: a failed test is no warning" 0 "$(grep -c '::warning' "$TMP/err" || true)"
variant "smoke test of another AMI" none . $S '.image_id = "ami-0fffffffffffffff0"'
variant "manifest of another commit" none . $M '.source_commit = "f00"'
variant "manifest of another image" none . $M '.arch = "arm64"'
variant "text in a number" none . $M '.root_used_bytes = "<script>"'
variant "number out of range" none . $M '.package_count = -1'
variant "boot time that is no number" none . $S '.boots.first.ssh_s = {"a": 1}'
variant "HTML in the instance type" none . $S '.instance_type = "<img src=x>"'
variant "trailing newline" none . $M '.built_at += "\n"'
variant "not an object" none . $S '[1]'
check "record: invalid content is a warning" 1 "$(grep -c '::warning' "$TMP/err" || true)"

rm -rf "$TMP/v"; cp -r "$TMP/a" "$TMP/v"; artifacts "$TMP/v" arm64 ami-0aaaaaaaaaaaaaaa1
echo '{"image_id": ' >"$TMP/v/$A"
check "record: a broken image doesn't stop the next" arm64 "$("$ROOT/metrics/record.sh" "$TMP/v" 2>/dev/null | jq -r .arch)"

# --- update.sh, in a copy of the repository, with $TMP/remote.git as origin ---

mkdir "$TMP/repo"
cp -r "$ROOT/metrics" "$ROOT/site" "$TMP/repo/"
git init -q -b main "$TMP/repo"
git init -q --bare "$TMP/remote.git"
git -C "$TMP/repo" remote add origin "$TMP/remote.git"
git -C "$TMP/repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$TMP/repo" push -q origin main
GITHUB_SHA=$(git -C "$TMP/repo" rev-parse HEAD)   # this run is of main's newest commit
rm -r "$TMP/a"; artifacts "$TMP/a" amd64 ami-0123456789abcdef0
update() { RETRY_DELAY=0 "$TMP/repo/metrics/update.sh" "$1" >"$TMP/log" 2>&1 || { echo "update.sh failed:"; cat "$TMP/log"; return 1; }; }
data() { git -C "$TMP/remote.git" show gh-pages:data/metrics.jsonl | jq -r .image_id | xargs; }
commits() { git -C "$TMP/remote.git" rev-list --count gh-pages; }

update "$TMP/a"
check "update: no gh-pages branch, nothing done" "1 1" \
  "$(grep -c 'Metrics not recorded' "$TMP/log") $(git -C "$TMP/remote.git" for-each-ref | wc -l)"

git init -q -b gh-pages "$TMP/other"
git -C "$TMP/other" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$TMP/other" push -q "$TMP/remote.git" gh-pages
update "$TMP/a"
check "update: first record on an empty branch" ami-0123456789abcdef0 "$(data)"
check "update: page published" "$(git hash-object "$ROOT/site/index.html")" "$(git -C "$TMP/remote.git" rev-parse gh-pages:index.html)"
check "update: no benchmark results" null "$(git -C "$TMP/remote.git" show gh-pages:data/bench.json)"
n=$(commits); update "$TMP/a"
check "update: the same run again adds nothing" "$n ami-0123456789abcdef0" "$(commits) $(data)"

# Another run pushes between this one's fetch and push: git is a wrapper that does so before the first push.
mkdir "$TMP/bin"
cat >"$TMP/bin/git" <<FAKE
#!/bin/bash
if [[ "\$1" == push && ! -e "$TMP/raced" ]]; then
  touch "$TMP/raced"
  ( unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE; cd "$TMP/other"
    $(command -v git) pull -q "$TMP/remote.git" gh-pages
    echo '{"image_id":"ami-other"}' >>data/metrics.jsonl
    $(command -v git) -c user.name=t -c user.email=t@t commit -qam other
    $(command -v git) push -q "$TMP/remote.git" gh-pages )
fi
exec $(command -v git) "\$@"
FAKE
chmod +x "$TMP/bin/git"
artifacts "$TMP/b" arm64 ami-0bbbbbbbbbbbbbbb2
PATH="$TMP/bin:$PATH" update "$TMP/b"
check "update: another run pushed first, both records kept" "ami-0123456789abcdef0 ami-other ami-0bbbbbbbbbbbbbbb2" "$(data)"
check "update: the first push was refused" 1 "$(grep -c '^push 1 failed' "$TMP/log")"

mkdir -p "$TMP/repo/bench/results"
# session <run id> <runs per image> <label of the second image>
session() {
  jq -n --arg id "$1" --argjson n "$2" --arg label "$3" '{run_id: $id, runs_per_image: $n, region: "x", summary: [("sal-ami-1", $label)
    | {label: ., arch: "arm64", instance_type: "t4g.micro", source: "ami-1", ssh_ready_s: {median: 14.5}, disk_used_bytes: {median: 5}}]}' \
    >"$TMP/repo/bench/results/$1.json"
}
session 20260101 5 official; session 20260102 5 official; session 20260103 5 sal-ami-2; session 20260104 1 official
update "$TMP/a"
check "update: newest complete benchmark with official images, reduced" \
  '["20260102",{"label":"official","arch":"arm64","instance_type":"t4g.micro","ssh_ready_s":14.5,"disk_used_bytes":5}]' \
  "$(git -C "$TMP/remote.git" show gh-pages:data/bench.json | jq -c '[.run_id, .images[1]]')"
echo '{"broken' >"$TMP/repo/bench/results/20260105.json"
n=$(commits); update "$TMP/a"
check "update: broken benchmark file, the old chart stays" "$n 1" "$(commits) $(grep -c 'Benchmark chart not updated' "$TMP/log")"

# An older run (main has moved on) records its image but leaves the page alone.
echo changed >>"$TMP/repo/site/index.html"
old=0123456789abcdef0123456789abcdef01234567
GITHUB_SHA=$old artifacts "$TMP/c" amd64 ami-0ccccccccccccccc3
page=$(git -C "$TMP/remote.git" rev-parse gh-pages:index.html)
GITHUB_SHA=$old update "$TMP/c"
check "update: an older run adds its record but not its page" "ami-0ccccccccccccccc3 $page" \
  "$(data | xargs -n1 | tail -1) $(git -C "$TMP/remote.git" rev-parse gh-pages:index.html)"

# What changed since the image's last build (metrics/changes.py has its own test, tests/changes-test.sh).
GITHUB_SHA=$(git -C "$TMP/repo" rev-parse HEAD)
changes() { git -C "$TMP/remote.git" show gh-pages:data/changes.jsonl | jq -c '[.image_id, .previous, .upgraded[0].cves]' | xargs; }
check "update: no change records for builds without source packages" 0 \
  "$(git -C "$TMP/remote.git" ls-tree -r gh-pages | grep -c 'data/changes.jsonl\|data/packages/' || true)"
# with_sources <dir> <AMI id> <day of January 2026> <version>
with_sources() {
  artifacts "$1" amd64 "$2"
  jq --arg t "2026-01-$3T00:00:00Z" --arg v "$4" '.built_at = $t | .sources = [{source: "foo", version: $v, packages: ["foo"],
    changelog: (["2 CVE-2026-0002", "1"] | map(select(.[:1] <= $v)))}]' "$1/$M" >"$TMP/m"; mv "$TMP/m" "$1/$M"
}
with_sources "$TMP/d1" ami-0d000001 03 1; with_sources "$TMP/d2" ami-0d000002 04 2; with_sources "$TMP/d3" ami-0d000003 02 3
update "$TMP/d1"; update "$TMP/d2"
want="[ami-0d000001,null,null] [ami-0d000002,ami-0d000001,[CVE-2026-0002]]"
check "update: changes recorded" "$want" "$(changes)"
n=$(commits); update "$TMP/d2"
check "update: once" "$n $want" "$(commits) $(changes)"
update "$TMP/d3"
check "update: an older build adds its measurements, but no changes" "ami-0d000003 $want" "$(data | xargs -n1 | tail -1) $(changes)"
check "update: the newest build's packages stay" ami-0d000002 "$(git -C "$TMP/remote.git" show gh-pages:data/packages/d-r-amd64.json | jq -r .image_id)"

with_sources "$TMP/d4" ami-0d000004 05 2
cat >"$TMP/bin/timeout" <<'FAKE'
#!/bin/bash
# Killed after changes.jsonl and the file of another, new image, and halfway that of this image.
cp data/packages/d-r-amd64.json "$0.old"; "${@:2}" || exit 1
cp data/packages/d-r-amd64.json data/packages/d-new-amd64.json
head -c 20 data/packages/d-r-amd64.json >data/packages/d-r-amd64.json.tmp
mv "$0.old" data/packages/d-r-amd64.json; echo '{"half' >data/changes.jsonl.tmp
[[ $(wc -l <data/changes.jsonl) == 3 ]] && echo "killed in between"
exit 124
FAKE
chmod +x "$TMP/bin/timeout"
stored() { git -C "$TMP/remote.git" ls-tree -r gh-pages | grep 'data/changes\|data/packages'; }
before=$(stored)
PATH="$TMP/bin:$PATH" update "$TMP/d4"
check "update: changes.py is killed while it writes: the measurements are pushed, nothing of the changes is" "ami-0d000004 1 1 $before" \
  "$(data | xargs -n1 | tail -1) $(grep -c 'killed in between' "$TMP/log") $(grep -c 'Changes not recorded' "$TMP/log") $(stored)"
n=$(data | wc -w); update "$TMP/d4"
check "update: a re-run records those changes, and no measurements twice" "$n $want [ami-0d000004,ami-0d000002,null] ami-0d000004" \
  "$(data | wc -w) $(changes) $(git -C "$TMP/remote.git" show gh-pages:data/packages/d-r-amd64.json | jq -r .image_id)"

# --- download.py, with a fake gh that has the artifacts as $TMP/zip/<name>.zip ---

cat >"$TMP/bin/gh" <<'FAKE'
#!/bin/bash
echo "$2" >>"$ZIPS/calls"
case "$2" in
  *"/artifacts?per_page=100&name="*) f=$ZIPS/${2##*=}.zip; [[ ! -e "$f" ]] ||
    jq -nc --arg n "${2##*=}" --argjson s "$(stat -c %s "$f")" '{artifacts: [{id: 1, name: $n, size_in_bytes: 9, expired: false}, {id: $n, name: $n, size_in_bytes: $s, expired: false}]
      | map(.id |= if type == "string" then {"ami-d-r-amd64": 2, "smoke-test-d-r-amd64": 3, "ami-d-r-arm64": 4, "smoke-test-d-r-arm64": 5}[.] else . end)}' | jq -c "$4" ;;
  */zip) names=(- - ami-d-r-amd64 smoke-test-d-r-amd64 ami-d-r-arm64 smoke-test-d-r-arm64); id=${2%/zip}; cat "$ZIPS/${names[${id##*/}]}.zip" ;;
esac
FAKE
chmod +x "$TMP/bin/gh"
export ZIPS=$TMP/zip
# download: its exit status, and what it leaves of the artifacts in $TMP/e
download() {
  local rc=0
  rm -rf "$ZIPS" "$TMP/out"; mkdir "$ZIPS"
  for d in "$TMP/e"/*; do (cd "$d" && python3 -m zipfile -c "$ZIPS/${d##*/}.zip" ./*); done
  GITHUB_REPOSITORY=o/r RETRY_DELAY=0 PATH="$TMP/bin:$PATH" python3 -I "$ROOT/metrics/download.py" "$TMP/out" 2>"$TMP/log" || rc=$?
  echo "$rc $(cd "$TMP/out" && find . -type f | sort | sed 's/^..//; s/-d-r//' | xargs)"
}
artifacts "$TMP/e" amd64 ami-0e000001; artifacts "$TMP/e" arm64 ami-0e000002; touch "$TMP/e/smoke-test-d-r-amd64/console.log"
REST="ami-arm64/ami.json ami-arm64/manifest.json smoke-test-amd64/smoke-test.json smoke-test-arm64/smoke-test.json"
check "download: the files that are measured" "0 ami-amd64/ami.json ami-amd64/manifest.json $REST" "$(download)"
head -c 3000000 /dev/urandom >"$TMP/e/ami-d-r-amd64/other"
check "download: an artifact that is too large is not downloaded, the others are" "0 $REST 0 1" \
  "$(download) $(grep -c 'artifacts/2/zip' "$ZIPS/calls" || true) $(grep -c '::warning.*too large' "$TMP/log")"
head -c 3000000 /dev/zero >"$TMP/e/ami-d-r-amd64/manifest.json"; rm "$TMP/e/ami-d-r-amd64/other"
check "download: nor is a file unpacked that is too large, the others are" "0 ami-amd64/ami.json $REST 1" \
  "$(download) $(grep -c '::warning.*manifest.json is too large' "$TMP/log")"

# --- ec2-smoke.sh's boot times ---

eval "$(sed -n '/^add_boot() {/,/^}/p' "$ROOT/tests/ec2-smoke.sh")"
WORK=$TMP BOOTS='{}'
printf 'PASS x: y\nMETRIC UserspaceTimestampMonotonic=1046123\nMETRIC FinishTimestampMonotonic=14094000\nMETRIC LoginPossibleTimestampMonotonic=7912345\nINFO z\n' >"$TMP/guest-first.log"
echo "no times" >"$TMP/guest-second.log"
add_boot first 16; add_boot second 9
check "smoke test: boot times" \
  '{"first":{"ssh_s":16,"kernel_s":1.046,"login_possible_s":7.912,"userspace_s":13.048},"second":{"ssh_s":9,"kernel_s":null,"login_possible_s":null,"userspace_s":null}}' "$BOOTS"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
