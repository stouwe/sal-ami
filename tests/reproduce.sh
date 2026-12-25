#!/bin/bash
# Build an image again from the inputs in its manifest.json, and compare (doc/building.md, "Repeat a build").
# Usage: tests/reproduce.sh [--container] <manifest.json>
#        tests/reproduce.sh [--container] build <distro> <release> <arch>     only the build; SNAPSHOT or RELEASEVER etc. as for build.sh
#        tests/reproduce.sh compare <manifest.json> <manifest.json of the second build>
#   --container: build in the reference container instead of on this host. Needs docker, and root through it: the
#   container is privileged, for loop devices and mounts.
#   To see what differs, and not only that something does, put each image.raw and sbom.spdx.json next to its manifest.
# Env:   OUT_DIR (where the second build goes, default out/rebuild-<distro>-<release>-<arch>),
#        GITHUB_ACTIONS, GITHUB_STEP_SUMMARY (the result is then also shown on the run's page)
# Exit:  0 the same image (or "build": it was built)
#        1 another image, although the inputs were the same: a defect
#        2 says nothing about the image: it can't be repeated (built from the live mirror, other build files), or a server
#          didn't give what the build needs
#        3 the build failed for another reason
#        4 the same image, but another SBOM: a defect too
set -euo pipefail

# Debian 13, for e2fsprogs 1.47.2. The digest is of the index for all architectures. The tools aren't in it. They come from
# Debian's snapshot of REFERENCE_PACKAGES, which must not be older than the container (it has the same date in its
# /etc/apt/sources.list.d).
REFERENCE=debian:trixie@sha256:db311a288aef4e4e0a3c2c1de9a948150774c7a16ac449fc117c899faff8902c
REFERENCE_PACKAGES=20261224T000000Z
CONTAINER_PACKAGES="debootstrap ubuntu-archive-keyring debian-archive-keyring distro-info-data gdisk dosfstools mtools e2fsprogs
  uuid-runtime python3 udev wget ca-certificates curl xz-utils"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() { sed -n '3,5s/^# *//p' "$0" >&2; exit 2; }
# result <notice|error> <title> <text>: the outcome, in CI also on the run's page.
result() {
  echo "$2: $3"
  if [[ -n ${GITHUB_ACTIONS:-} ]]; then echo "::$1 title=$2::$3"; fi
  if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then echo "**$2:** $3" >>"$GITHUB_STEP_SUMMARY"; fi
}
cannot() { result notice "Could not be repeated${IMAGE:+: $IMAGE}" "$1"; exit 2; }

# read_inputs <manifest.json>: sets DISTRO, RELEASE, ARCH, SNAPSHOT, MIRROR, IMG_SIZE, ESP_SIZE, RELEASEVER (empty if it has none). A manifest is somebody
# else's data, and these end up in commands.
read_inputs() {
  local name key pattern value
  while read -r name key pattern; do
    value=$(jq -r --arg k "$key" '.[$k] // empty' "$1")
    [[ $value =~ ^($pattern)$ ]] || cannot "the manifest has no usable '$key'"
    declare -g "$name=$value"
  done <<'EOT'
DISTRO distro [a-z0-9][a-z0-9.-]*
RELEASE release [a-z0-9][a-z0-9.-]*
ARCH arch amd64|arm64
SNAPSHOT snapshot [0-9]{8}T[0-9]{6}Z
MIRROR mirror https?://[A-Za-z0-9._:/-]+
IMG_SIZE image_size [0-9]+[A-Za-z]*
ESP_SIZE esp_size [0-9]+[A-Za-z]*
EOT
  IMAGE="$DISTRO $RELEASE $ARCH"
  RELEASEVER=$(jq -r '.releasever // empty' "$1")
  [[ $RELEASEVER =~ ^([0-9]+\.[0-9]+\.[0-9]{8})?$ ]] || cannot "the manifest has no usable 'releasever'"
}

# family: dnf for a distro with release versions, else apt, for one with a snapshot service.
# shellcheck source=/dev/null
family() { (source "$ROOT_DIR/distros/$DISTRO/config.sh"; echo "${PACKAGE_FAMILY:-apt}"); }

# build: builds into $OUT_DIR.
build() {
  local rc=0 log=$OUT_DIR/build.log wait
  [[ $ARCH == "$(dpkg --print-architecture)" ]] || cannot "an image for $ARCH has to be built on a host of that architecture"
  # build.sh runs as root, so out/ may be root's.
  mkdir -p "$OUT_DIR" 2>/dev/null || sudo install -d -o "$(id -u)" -g "$(id -g)" "$OUT_DIR"
  rm -f "${OUT_DIR:?}"/{image.raw,manifest.json,packages.tsv,sbom.spdx.json}
  export SNAPSHOT RELEASEVER MIRROR IMG_SIZE ESP_SIZE OUT_DIR
  # Amazon Linux has release versions instead of a snapshot service, and its build ends with a download error if this one is gone.
  [[ $(family) == dnf ]] || "$ROOT_DIR/tests/check-snapshot.sh" "$DISTRO" "$RELEASE" "$ARCH" || cannot "the snapshot service doesn't have the package indexes of $SNAPSHOT"
  if [[ -z $CONTAINER ]]; then
    "$ROOT_DIR/build.sh" "$DISTRO" "$RELEASE" "$ARCH" 2>&1 | tee "$log" || rc=${PIPESTATUS[0]}
  else
    for wait in 5 10 20 last; do
      if docker image inspect "$REFERENCE" >/dev/null 2>&1 || docker pull -q "$REFERENCE"; then break; fi
      [[ $wait != last ]] || cannot "the reference container couldn't be pulled"
      sleep "$wait"
    done
    # /dev: the loop device's partitions appear in the host's. /src is read-only: the build writes only to /out.
    # shellcheck disable=SC2016  # for the container's shell
    docker run --rm --init --privileged -v /dev:/dev -v "$ROOT_DIR:/src:ro" -v "$OUT_DIR:/out" \
      -e OUT_DIR=/out -e SNAPSHOT -e RELEASEVER -e MIRROR -e IMG_SIZE -e ESP_SIZE -e "SUDO_UID=$(id -u)" -e "SUDO_GID=$(id -g)" \
      -e http_proxy -e https_proxy -e no_proxy -e "TOOLS=$CONTAINER_PACKAGES" -e "AT=$REFERENCE_PACKAGES" "$REFERENCE" bash -c '
        export DEBIAN_FRONTEND=noninteractive
        rm /etc/apt/sources.list.d/*
        for s in "debian/$AT trixie" "debian/$AT trixie-updates" "debian-security/$AT trixie-security"; do
          echo "deb [check-valid-until=no] http://snapshot.debian.org/archive/$s main"
        done >/etc/apt/sources.list
        apt=(apt-get -qq -o Acquire::Retries=8 -o APT::Update::Error-Mode=any)
        { "${apt[@]}" update && "${apt[@]}" install -y --no-install-recommends $TOOLS; } >/tmp/apt.log 2>&1 ||
          { cat /tmp/apt.log; echo "E: Failed to fetch the build tools"; exit 1; }
        unset TOOLS AT DEBIAN_FRONTEND
        exec /src/build.sh "$@"' build "$DISTRO" "$RELEASE" "$ARCH" 2>&1 | tee "$log" || rc=${PIPESTATUS[0]}
  fi
  [[ $rc != 0 ]] || return 0
  # debootstrap's and apt's messages when a download fails, and those of curl and dnf (lib/dnf.sh).
  if grep -qE "^E: (Failed to fetch|Unable to fetch|Failed getting release|Couldn't download|Couldn't find these debs)|^curl: \([0-9]+\)|\
^Error: (Failed to download metadata|Error downloading packages)|^  Cannot download " "$log"; then
    cannot "a download failed during the build"
  fi
  result error "The second build failed: $IMAGE" "it ended with status $rc, and not because of a download"
  exit 3
}

# sha_of <manifest.json> <image_sha256 or sbom_sha256>
sha_of() { jq -r --arg k "$2" '.[$k] | if type == "string" and test("\\A[0-9a-f]{64}\\z") then . else "?" end' "$1"; }

# sbom_diff <sbom.spdx.json> <sbom.spdx.json>: the first fields that differ. As JSON strings, like in compare.
sbom_diff() {
  if [[ ! -f $1 || ! -f $2 ]]; then echo "To see what differs: put each sbom.spdx.json next to its manifest, and compare those."; return; fi
  jq -rn --slurpfile a "$1" --slurpfile b "$2" 'def by_id: .packages |= (map({key: .SPDXID, value: .}) | from_entries);
    ($a[0] | by_id) as $a | ($b[0] | by_id) as $b | [[$a, $b | paths(type != "object" and type != "array")] | unique[] | . as $p | [$a, $b | getpath($p)] | select(.[0] != .[1])
      | "  \($p | map(tostring) | join(" ") | tojson): \(.[0] | tojson) and \(.[1] | tojson)"] | .[:20][], (if length > 20 then "  and \(length - 20) more" else empty end)' ||
    echo "One of the SBOMs can't be read."
}

# compare <manifest.json> <manifest.json of the second build>
compare() {
  local a b sbom_a sbom_b
  [[ $(jq .reproducible "$2") == true ]] || cannot "the second build isn't a reproducible one"
  [[ $(jq .reproducible "$1") == true ]] || cannot "the image isn't a reproducible one: built from the live mirror, or with an old e2fsprogs"
  a=$(sha_of "$1" image_sha256) b=$(sha_of "$2" image_sha256) sbom_a=$(sha_of "$1" sbom_sha256) sbom_b=$(sha_of "$2" sbom_sha256)
  if [[ $a == "$b" && $a != '?' ]]; then
    if [[ $sbom_a == "$sbom_b" && $sbom_a != '?' ]]; then
      result notice "Identical: $IMAGE" "two builds from the package snapshot $SNAPSHOT have the sha256 $a, and their SBOMs $sbom_a"
      return 0
    fi
    if [[ $(jq -n '[inputs | .sbom_sha256 == null] | all' "$1" "$2") == true ]]; then
      result notice "Identical: $IMAGE" "two builds from the package snapshot $SNAPSHOT have the sha256 $a. Neither manifest has an SBOM"
      return 0
    fi
  fi
  # As JSON strings: the first manifest is another job's data, and a line of it must not become a workflow command.
  jq -rn --slurpfile a "$1" --slurpfile b "$2" '$a[0] as $a | $b[0] as $b
    | (["distro", "release", "arch", "releasever", "snapshot", "mirror", "image_size", "esp_size", "build_id", "root_used_bytes", "image_sha256", "sbom_sha256"] | map([.]))
      + ([$a, $b | ("tools", "indexes", "packages") as $k | (.[$k] // {} | keys[]) as $n | [$k, $n]] | unique) | .[]
    | . as $p | [$a, $b | getpath($p)] | select(.[0] != .[1]) | "  \($p | join(" ") | tojson): \(.[0] | tojson) and \(.[1] | tojson)"'
  local inputs='[.distro, .release, .arch, .releasever, .snapshot, .mirror, .image_size, .esp_size, .build_id]'
  [[ $(jq -c "$inputs" "$1") == "$(jq -c "$inputs" "$2")" ]] || cannot "the two manifests don't have the same inputs"
  if [[ $(jq -cS .indexes "$1") != "$(jq -cS .indexes "$2")" ]]; then
    cannot "the two builds got other package indexes for the snapshot $SNAPSHOT"
  fi
  if [[ $a == "$b" && $a != '?' ]]; then
    sbom_diff "${1%/*}/sbom.spdx.json" "${2%/*}/sbom.spdx.json"
    result error "Same image, another SBOM: $IMAGE" "two builds from the same inputs have the same image, but their SBOMs differ: $sbom_a and $sbom_b"
    exit 4
  fi
  if [[ -f ${1%/*}/image.raw && -f ${2%/*}/image.raw ]]; then
    sudo python3 -I "$ROOT_DIR/tests/image-diff.py" "${1%/*}/image.raw" "${2%/*}/image.raw" || true
  else
    echo "To see what differs: put each image.raw next to its manifest, and compare those."
  fi
  result error "Not reproducible: $IMAGE" "two builds from the same inputs differ: $a and $b"
  exit 1
}

CONTAINER='' IMAGE=''
if [[ ${1:-} == --container ]]; then CONTAINER=1; shift; fi
case "$#-${1:-}" in
  4-build)
    DISTRO=$2 RELEASE=$3 ARCH=$4 IMAGE="$2 $3 $4"
    # Amazon Linux has RELEASEVER instead of SNAPSHOT, which follows from it. For the others one in the environment means nothing.
    if [[ $(family) == dnf ]]; then : "${RELEASEVER:?not set}"; SNAPSHOT=''; else : "${SNAPSHOT:?not set}"; RELEASEVER=''; fi
    OUT_DIR=$(realpath -m "${OUT_DIR:-$ROOT_DIR/out/rebuild-$DISTRO-$RELEASE-$ARCH}")
    # build.sh's defaults. Here too, because the container gets them by name.
    IMG_SIZE=${IMG_SIZE:-1GiB} ESP_SIZE=${ESP_SIZE:-16MiB}
    # shellcheck source=/dev/null
    MIRROR=$(source "$ROOT_DIR/distros/$DISTRO/config.sh"; echo "$MIRROR")
    build
    SNAPSHOT=$(jq -r .snapshot "$OUT_DIR/manifest.json")
    result notice "Second build: $IMAGE" "sha256 $(sha_of "$OUT_DIR/manifest.json" image_sha256), from the package snapshot $SNAPSHOT; its SBOM $(sha_of "$OUT_DIR/manifest.json" sbom_sha256)"
    ;;
  3-compare)
    first=$(realpath "$2") second=$(realpath "$3")
    read_inputs "$second"
    compare "$first" "$second"
    ;;
  1-*.json)
    first=$(realpath "$1")
    [[ $(jq .reproducible "$first") == true ]] || cannot "the manifest doesn't say that the image is reproducible"
    read_inputs "$first"
    OUT_DIR=$(realpath -m "${OUT_DIR:-$ROOT_DIR/out/rebuild-$DISTRO-$RELEASE-$ARCH}")
    [[ $OUT_DIR != "${first%/*}" ]] || { echo "OUT_DIR is the directory of the first build" >&2; exit 2; }
    [[ -d $ROOT_DIR/distros/$DISTRO ]] || cannot "this checkout has no distro '$DISTRO'"
    if [[ $(family) == dnf ]]; then [[ -n $RELEASEVER ]] || cannot "the manifest has no 'releasever'"; else RELEASEVER=''; fi
    # shellcheck source=lib/inputs.sh
    source "$ROOT_DIR/lib/inputs.sh"
    [[ $(build_id) == "$(jq -r .build_id "$first")" ]] ||
      cannot "build.sh, lib/ or distros/ aren't those the image was built with. Check out commit $(jq '.source_commit' "$first")"
    build
    compare "$first" "$OUT_DIR/manifest.json"
    ;;
  *) usage ;;
esac
