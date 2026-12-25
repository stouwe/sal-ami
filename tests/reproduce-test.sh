#!/bin/bash
# Tests tests/reproduce.sh, tests/image-diff.py and the ids of lib/inputs.sh, with a fake build and a fake docker.
# Usage: tests/reproduce-test.sh
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0
unset GITHUB_ACTIONS GITHUB_STEP_SUMMARY OUT_DIR SNAPSHOT RELEASEVER MIRROR IMG_SIZE ESP_SIZE
ARCH=$(dpkg --print-architecture)
S=20260102T030405Z

# check <name> <want> <got>
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS $1"; else
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; FAILS=$((FAILS + 1)); fi
}

# A checkout with the real scripts, but a build that writes $CONTENT as the image and $SBOM in the SBOM, and ends with $BUILD_RC after $BUILD_SAYS.
mkdir -p "$TMP/repo/tests" "$TMP/bin" "$TMP/first"
cp -r "$REPO/lib" "$REPO/distros" "$TMP/repo"
cp "$REPO"/tests/{reproduce.sh,image-diff.py} "$TMP/repo/tests"
cat >"$TMP/repo/tests/check-snapshot.sh" <<'EOT'
#!/bin/sh
exit "${SNAPSHOT_RC:-0}"
EOT
cat >"$TMP/repo/build.sh" <<'EOT'
#!/bin/bash
set -euo pipefail
echo "${BUILD_SAYS:-}"
[[ -z ${BUILD_RC:-} ]] || exit "$BUILD_RC"
ROOT_DIR=$(cd "$(dirname "$0")" && pwd) DISTRO=$1 RELEASE=$2 ARCH=$3
if [[ -n ${RELEASEVER:-} ]]; then SNAPSHOT=${REVISION:-20261219T032244Z}; fi   # as lib/dnf.sh does
source "$ROOT_DIR/lib/inputs.sh"
printf '%s' "${CONTENT:-content}" >"$OUT_DIR/image.raw"
jq -n --arg v "${SBOM:-1}" '{packages: [{SPDXID: "SPDXRef-foo", versionInfo: $v}]}' >"$OUT_DIR/sbom.spdx.json"
SBOM_SHA=$(sha256sum "$OUT_DIR/sbom.spdx.json" | cut -d' ' -f1); export SBOM_SHA
jq -n --arg sha "$(sha256sum "$OUT_DIR/image.raw" | cut -d' ' -f1)" --arg id "$(build_id)" --arg indexes "${INDEXES:-1}" \
  --args '$ARGS.positional as [$d, $r, $a, $s, $m, $i, $e] | {distro: $d, release: $r, arch: $a, snapshot: $s, mirror: $m,
    image_size: $i, esp_size: $e, build_id: $id, reproducible: true, indexes: {x: $indexes}, tools: {e2fsprogs: "1"},
    source_commit: "c0ffee", image_sha256: $sha, sbom_sha256: env.SBOM_SHA}
    + if (env.RELEASEVER // "") == "" then {} else {releasever: env.RELEASEVER} end' "$1" "$2" "$3" "$SNAPSHOT" "$MIRROR" "$IMG_SIZE" "$ESP_SIZE" >"$OUT_DIR/manifest.json"
EOT
# docker run: what is mounted at /src and /out, and the command's last arguments; runs the build of the checkout.
cat >"$TMP/bin/docker" <<'EOT'
#!/bin/bash
[[ $1 == run ]] || exit 0
echo "docker $*" >>"$DOCKER_LOG"
while [[ $1 != build ]]; do [[ $1 != *:/out ]] || export OUT_DIR=${1%:/out}; [[ $1 != *:/src:ro ]] || src=${1%:/src:ro}; shift; done
shift
exec "$src/build.sh" "$@"
EOT
printf '#!/bin/sh\nexec "$@"\n' >"$TMP/bin/sudo"
# shellcheck disable=SC2016  # for the fake's shell
printf '#!/bin/sh\necho "${TOOL_VERSION:-1.47.2-3}"\n' >"$TMP/bin/dpkg-query"
chmod +x "$TMP/repo/build.sh" "$TMP/repo/tests/check-snapshot.sh" "$TMP/bin"/*
export PATH="$TMP/bin:$PATH" DOCKER_LOG="$TMP/docker.log"

# run <args...>: the exit status; the output is then in $TMP/out
run() { local rc=0; "$TMP/repo/tests/reproduce.sh" "$@" >"$TMP/out" 2>&1 || rc=$?; echo "$rc"; }
says() { grep -cF -- "$1" "$TMP/out" || true; }
M=$TMP/first/manifest.json R=$TMP/repo/out/rebuild-debian-trixie-$ARCH/manifest.json

check "build: works" 0 "$(SNAPSHOT=$S run build debian trixie "$ARCH")"
check "build: says the sha256" 1 "$(says "sha256 $(jq -r .image_sha256 "$R"), from the package snapshot $S")"
check "build: the defaults of build.sh" "http://deb.debian.org/debian 1GiB 16MiB" "$(jq -r '"\(.mirror) \(.image_size) \(.esp_size)"' "$R")"
cp "${R%/*}"/{manifest.json,image.raw,sbom.spdx.json} "$TMP/first"
check "same image" 0 "$(run "$M")"
check "same image: says so" 1 "$(says "Identical: debian trixie $ARCH")"
check "a release version in the environment doesn't matter: SNAPSHOT stays" "0 $S null 1" \
  "$(RELEASEVER=2023.12.20261219 SNAPSHOT=$S run build debian trixie "$ARCH") $(jq -r '"\(.snapshot) \(.releasever)"' "$R") $(says "from the package snapshot $S")"
check "a release version in the environment: the snapshot is checked all the same" "2 1" \
  "$(SNAPSHOT_RC=1 RELEASEVER=2023.12.20261219 SNAPSHOT=$S run build debian trixie "$ARCH") $(says "the snapshot service doesn't have")"
rm -f "$DOCKER_LOG"
check "same image, in the container" 0 "$(run --container "$M")"
check "container: pinned by digest, the checkout read-only" 1 "$(tr '\n' ' ' <"$DOCKER_LOG" | grep -cE "/repo:/src:ro .*debian:trixie@sha256:[0-9a-f]{64} ")"
check "compare: same" 0 "$(run compare "$M" "$R")"

check "same image, another SBOM" 4 "$(SBOM=2 run "$M")"
check "same image, another SBOM: says so, and what differs" "1 0 1" \
  "$(says "Same image, another SBOM: debian trixie $ARCH") $(says "Not reproducible") $(says '"packages SPDXRef-foo versionInfo": "1" and "2"')"
check "same image, another SBOM: shown on the run's page" "4 1" \
  "$(GITHUB_ACTIONS=true run compare "$M" "$R") $(grep -c '^::error title=Same image, another SBOM: debian' "$TMP/out")"
mv "$TMP/first/sbom.spdx.json" "$TMP"
check "same image, another SBOM, the first one isn't here" "4 1" "$(run compare "$M" "$R") $(says 'To see what differs')"
mv "$TMP/sbom.spdx.json" "$TMP/first"
jq 'del(.sbom_sha256)' "$M" >"$TMP/first/none.json"; jq 'del(.sbom_sha256)' "$R" >"${R%/*}/none.json"
check "same image, no SBOM in one of the manifests" "4 1 4 1" "$(run compare "$TMP/first/none.json" "$R") $(says "their SBOMs differ: ?") \
$(run compare "$M" "${R%/*}/none.json") $(says "and ?")"
check "same image, manifests of before the SBOM" "0 1" "$(run compare "$TMP/first/none.json" "${R%/*}/none.json") $(says "Neither manifest has an SBOM")"
jq '.source_commit = "f00"' "$M" >"$TMP/first/commit.json"
check "compare: another commit with the same build files is no difference" "0 1" "$(run compare "$TMP/first/commit.json" "$M") $(says "and their SBOMs")"
jq '.snapshot = "20260102T030406Z" | .image_sha256 = "0" * 64' "$M" >"$TMP/first/other.json"
check "compare: other inputs are no defect" "2 1" "$(run compare "$TMP/first/other.json" "$R") $(says "don't have the same inputs")"

check "another image" 1 "$(CONTENT=contEnt run "$M")"
check "another image: where" "1 1" "$(says '"no partition table": 1 of 1 blocks of 4 KiB differ, the first at byte 0') $(says "Not reproducible: debian trixie $ARCH")"
rm "$TMP/first/image.raw"
check "another image, the first one isn't here" "1 1" "$(CONTENT=contEnt run "$M") $(says 'To see what differs')"
check "another image: shown on the run's page" "1 1" \
  "$(GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY=$TMP/summary run compare "$M" "$R") $(grep -c '^::error title=Not reproducible: debian' "$TMP/out")"
check "other indexes: no defect" 2 "$(CONTENT=x INDEXES=2 run "$M")"
check "other indexes: named" 1 "$(says '"indexes x": "1" and "2"')"
jq '.tools["a\n::error::b"] = "\n::error::c"' "$M" >"$TMP/first/evil.json"
check "a manifest can't write workflow commands" "1 1 0" \
  "$(CONTENT=x run "$TMP/first/evil.json") $(says 'tools a\n::error::b') $(grep -cE '^[[:space:]]*::' "$TMP/out" || true)"

check "no snapshot service" "2 1" "$(SNAPSHOT_RC=1 run "$M") $(says "the snapshot service doesn't have")"
check "a failed download" "2 1" "$(BUILD_RC=1 BUILD_SAYS="E: Failed to fetch http://x" run "$M") $(says 'a download failed')"
check "a failed build" "3 1" "$(BUILD_RC=7 run "$M") $(says 'ended with status 7')"

# cannot <name> <jq edit of the manifest> <message>
cannot() {
  jq "$2" "$M" >"$TMP/first/edited.json"
  check "refused: $1" "2 1" "$(run "$TMP/first/edited.json") $(says "$3")"
}
cannot "built from the live mirror" '.reproducible = false' "doesn't say that the image is reproducible"
cannot "a manifest of before" 'del(.reproducible)' "doesn't say that the image is reproducible"
cannot "other build files" '.build_id = "x"' 'Check out commit "c0ffee"'
cannot "a distro that is a path" '.distro = "../x"' "no usable 'distro'"
# shellcheck disable=SC2016  # not to be expanded
cannot "a mirror with shell characters" '.mirror = "http://x/$(id)"' "no usable 'mirror'"
cannot "a second line" '.release = "trixie\nx"' "no usable 'release'"
cannot "another architecture" '.arch = (if .arch == "amd64" then "arm64" else "amd64" end) | .build_id = "x"' "Could not be repeated"
cannot "a release version with shell characters" '.releasever = "2023.1.20260102;id"' "no usable 'releasever'"
check "refused: over the first build" 2 "$(OUT_DIR=$TMP/first run "$M")"
check "no arguments: usage" "2 3" "$(run) $(says tests/reproduce.sh)"

# Amazon Linux: a release version instead of a snapshot, and no snapshot service to ask. Its config is for amd64 only.
if [[ $ARCH == amd64 ]]; then
  export SNAPSHOT_RC=1
  A=$TMP/first/amazon/manifest.json
  check "release version: build" "0 1" "$(RELEASEVER=2023.12.20261219 OUT_DIR=${A%/*} run build amazonlinux 2023 amd64) $(says "from the package snapshot 20261219T032244Z")"
  check "release version: not set" "1 1" "$(SNAPSHOT=$S run build amazonlinux 2023 amd64) $(says "RELEASEVER: not set")"
  jq 'del(.releasever)' "$A" >"$TMP/first/edited.json"
  check "refused: a manifest without its release version" "2 1" "$(run "$TMP/first/edited.json") $(says "has no 'releasever'")"
  check "release version: same image" "0 1" "$(run "$A") $(says "Identical: amazonlinux 2023 amd64")"
  check "release version: same image, in the container" "0 1" "$(run --container "$A") $(grep -c -- '-e SNAPSHOT -e RELEASEVER ' <(tail -n 40 "$DOCKER_LOG" | tac | sed '/^docker run/q'))"
  check "release version: another image" 1 "$(CONTENT=x run "$A")"
  check "release version: the repository is another one now" "2 1" "$(CONTENT=x REVISION=20261220T000000Z run "$A") $(says "don't have the same inputs")"
  R2=$TMP/repo/out/rebuild-amazonlinux-2023-amd64/manifest.json; run "$A" >/dev/null
  jq '.releasever = "2023.12.20261204" | .image_sha256 = "0" * 64' "$A" >"$TMP/first/other.json"
  check "release version: another one is no defect" "2 1" "$(run compare "$TMP/first/other.json" "$R2") $(says "don't have the same inputs")"
  check "release version: curl's failed download" "2 1" "$(BUILD_RC=22 BUILD_SAYS="curl: (22) The requested URL returned error: 403" run "$A") $(says 'a download failed')"
  check "release version: dnf's failed download" "2 1" "$(BUILD_RC=1 BUILD_SAYS="Error: Failed to download metadata for repo 'amazonlinux': x" run "$A") $(says 'a download failed')"
  unset SNAPSHOT_RC
fi

# The ids: from the inputs and nothing else.
# inputs <VAR=value...>: build id and epoch, in an environment that has those
# shellcheck disable=SC2016  # for the other shell
inputs() {
  env ROOT_DIR="$TMP/repo" DISTRO=debian RELEASE=trixie ARCH=amd64 MIRROR=m IMG_SIZE=1GiB ESP_SIZE=16MiB SNAPSHOT=$S "$@" \
    bash -euc 'source "$ROOT_DIR/lib/inputs.sh"; inputs_set; echo "$REPRODUCIBLE $BUILD_ID $SOURCE_DATE_EPOCH $ROOT_UUID $EFI_UUID"' 2>&1
}
base=$(inputs)
check "ids: the time is the snapshot's" 1767323045 "$(cut -d' ' -f3 <<<"$base")"
check "ids: a FAT id" ok "$([[ $base =~ \ [0-9A-F]{4}-[0-9A-F]{4}$ ]] && echo ok)"
# A locale that sorts in another order than C, where the host has one. bash warns about a locale that it doesn't have.
locale=$(locale -a 2>/dev/null | grep -ixm1 'en_US\.utf-\?8' || echo C.UTF-8)
check "ids: the environment doesn't matter" "$base" "$(umask 077; inputs LC_ALL="$locale" TZ=Asia/Tokyo SOURCE_DATE_EPOCH=1)"
for v in DISTRO=ubuntu RELEASE=x ARCH=arm64 MIRROR=x IMG_SIZE=2GiB ESP_SIZE=32MiB SNAPSHOT=20260102T030406Z RELEASEVER=2023.1.20260102; do
  check "ids: other with $v" other "$([[ $(inputs "$v" | cut -d' ' -f2,4) != "$(cut -d' ' -f2,4 <<<"$base")" ]] && echo other)"
done
check "ids: random without a snapshot" "false other" \
  "$(inputs SNAPSHOT= | cut -d' ' -f1) $([[ $(inputs SNAPSHOT= | cut -d' ' -f2) != "$(inputs SNAPSHOT= | cut -d' ' -f2)" ]] && echo other)"
check "ids: random with an e2fsprogs that writes the time of the build" "false 1767323045 other" \
  "$(inputs TOOL_VERSION=1.47.0-2 | cut -d' ' -f1,3) $([[ $(inputs TOOL_VERSION=1.47.0-2 | cut -d' ' -f2) != "$(cut -d' ' -f2 <<<"$base")" ]] && echo other)"
check "refused: a snapshot in the future" "SNAPSHOT is in the future: 29990101T000000Z" "$(inputs SNAPSHOT=29990101T000000Z)"
check "refused: no timestamp" "SNAPSHOT is not <YYYYMMDDTHHMMSSZ>: yesterday" "$(inputs SNAPSHOT=yesterday)"
mkdir -p "$TMP/repo/distros/debian/__pycache__"; echo x >"$TMP/repo/distros/debian/__pycache__/x.cpython-314.pyc"; echo x >"$TMP/repo/lib/x.pyc"
check "ids: Python's bytecode doesn't matter" "$base" "$(inputs)"
# shellcheck disable=SC2016  # for the other shell
tools() { env PACKAGE_FAMILY="$1" BUILDER_VERSION=v bash -euc 'source "$0"; tool_versions | cut -d= -f1 | xargs' "$TMP/repo/lib/inputs.sh"; }
check "tools: debootstrap, or the builder" "e2fsprogs dosfstools mtools gdisk debootstrap, e2fsprogs dosfstools mtools gdisk builder" "$(tools apt), $(tools dnf)"
echo >>"$TMP/repo/lib/disk.sh"
check "ids: other with a changed build file" other "$([[ $(inputs) != "$base" ]] && echo other)"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
