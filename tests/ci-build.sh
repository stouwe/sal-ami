#!/bin/bash
# Builds an image as CI's build legs do: from the run's package snapshot, or else from the live mirror. Security updates
# must not wait for a snapshot service. The image from the live mirror is as good, but nobody can repeat its build.
# Usage: SNAPSHOT=<YYYYMMDDTHHMMSSZ> tests/ci-build.sh <distro> <release> <arch>
# Env:   OUT_DIR (as for build.sh), TIME_LIMIT (default 900: seconds for the snapshot, checking and building together)
# Exit:  0 built; otherwise the build from the live mirror failed, or the first one left something behind
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE=("${1:?usage: $0 <distro> <release> <arch>}" "${2:?}" "${3:?}")
OUT_DIR=$(realpath -m "${OUT_DIR:-$ROOT_DIR/out/$1-$2-$3}"); export OUT_DIR
: "${SNAPSHOT:?not set}"
# The default leaves a job of 45 minutes 30 for a second build and the boot tests. Builds take 1 to 4 minutes.
LIMIT=${TIME_LIMIT:-900}

# limited <command...>: ends it when the time is up. As root: only root can end the build, which is root's. TERM goes to
# the whole process group; timeout then waits for build.sh, which cleans up. KILL if that takes over a minute.
limited() {
  local left=$((LIMIT - SECONDS))
  if ((left <= 0)); then return 124; fi
  sudo env SNAPSHOT="$SNAPSHOT" OUT_DIR="$OUT_DIR" timeout --verbose --signal=TERM --kill-after=60 "$left" "$@"
}

# leftovers: what a build that was stopped still has mounted or attached.
leftovers() {
  awk -v d="$OUT_DIR/" 'index($5, d) == 1 {print "mounted: " $5}' /proc/self/mountinfo
  losetup --list --noheadings --output NAME,BACK-FILE | awk -v d="$OUT_DIR/" 'index($0, d) {print "attached: " $0}'
}

old=$(date -u -d '24 hours ago' +%Y%m%dT%H%M%SZ)
if [[ $SNAPSHOT < $old ]]; then
  # "Re-run failed jobs" doesn't pick another snapshot. The image would get a newer name than those with newer packages, and
  # promotion would make it "latest".
  why="The package snapshot $SNAPSHOT is more than 24 hours old, because this is a re-run of an older run"
else
  rc=0
  limited "$ROOT_DIR/tests/check-snapshot.sh" "${IMAGE[@]}" && limited "$ROOT_DIR/build.sh" "${IMAGE[@]}" || rc=$?
  [[ $rc != 0 ]] || exit 0
  why="Building it from the package snapshot $SNAPSHOT failed"
  [[ $rc != 124 && $rc != 137 ]] || why="Building it from the package snapshot $SNAPSHOT took more than $LIMIT seconds"
  left=$(leftovers)
  if [[ -n $left ]]; then
    echo "::error title=Not built: ${IMAGE[*]}::$why, and it left mounts or loop devices behind"
    echo "$left"
    exit 1
  fi
fi
echo "::warning title=Not reproducible: ${IMAGE[*]}::$why, so it is built from the live mirror"
SNAPSHOT='' "$ROOT_DIR/build.sh" "${IMAGE[@]}"
