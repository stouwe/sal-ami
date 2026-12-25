#!/bin/bash
# Can an image be built from the package snapshot SNAPSHOT? Fetches the index of every package source the build would
# use, as CI does before it builds. Retries for about two minutes per index, and stops at the first that it can't get.
# Usage: SNAPSHOT=<YYYYMMDDTHHMMSSZ> tests/check-snapshot.sh <distro> <release> <arch>
# Env:   MIRROR (as for build.sh), RETRY_FOR (default 120): seconds of trying per index
# Exit:  0 yes, 1 no
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}; RELEASE=${2:?}; ARCH=${3:?}
: "${SNAPSHOT:?not set}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT_DIR/distros/$DISTRO/config.sh"

while read -r url suite; do
  url=$url/dists/$suite/InRelease
  end=$((SECONDS + ${RETRY_FOR:-120})) delay=8
  # Not a HEAD request, and to the end: snapshot.debian.org can redirect to a file that it doesn't have yet.
  until curl -fsSL --max-time 20 -o /dev/null "$url"; do
    ((SECONDS + delay < end)) || { echo "the snapshot service doesn't have $url" >&2; exit 1; }
    sleep "$delay"
    delay=$((delay < 32 ? delay * 2 : 32))
  done
done < <(distro_sources_list "$BUILD_MIRROR" | sed -E 's/^deb (\[[^]]*\] )?([^ ]+) ([^ ]+) .*/\2 \3/')
echo "snapshot $SNAPSHOT has the indexes of $DISTRO $RELEASE $ARCH"
