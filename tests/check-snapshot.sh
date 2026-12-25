#!/bin/bash
# Can an image be built from the package snapshot SNAPSHOT? Fetches the index of every package source the build would
# use, as CI does before it builds. Retries for about two minutes per index.
# Usage: SNAPSHOT=<YYYYMMDDTHHMMSSZ> tests/check-snapshot.sh <distro> <release> <arch>
# Env:   MIRROR (as for build.sh), RETRY_DELAY (default 8): seconds before the second try, doubled for each next one
# Exit:  0 yes, 1 no
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}; RELEASE=${2:?}; ARCH=${3:?}
: "${SNAPSHOT:?not set}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT_DIR/distros/$DISTRO/config.sh"

while read -r url suite; do
  url=$url/dists/$suite/InRelease
  delay=${RETRY_DELAY:-8}
  for try in 1 2 3 4 5; do
    # Not a HEAD request, and to the end: snapshot.debian.org can redirect to a file that it doesn't have yet.
    if curl -fsSL --max-time 60 -o /dev/null "$url"; then continue 2; fi
    [[ $try != 5 ]] || { echo "the snapshot service doesn't have $url" >&2; exit 1; }
    sleep "$delay"; delay=$((delay * 2))
  done
done < <(distro_sources_list "$BUILD_MIRROR" | sed -E 's/^deb (\[[^]]*\] )?([^ ]+) ([^ ]+) .*/\2 \3/')
echo "snapshot $SNAPSHOT has the indexes of $DISTRO $RELEASE $ARCH"
