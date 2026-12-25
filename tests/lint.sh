#!/bin/bash
# Lint, as CI's `lint` job runs it. Needs jq, python3, dpkg, uuidgen, zstd and docker.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

SHELLCHECK=koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d
ACTIONLINT=rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667
# A failed pull would fail the lint job, and that stops publishing. About 35 s of retries.
for image in "$SHELLCHECK" "$ACTIONLINT"; do
  for wait in 5 10 20 last; do
    if docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image"; then break; fi
    [[ $wait != last ]] || { echo "could not pull $image" >&2; exit 1; }
    sleep "$wait"
  done
done

# Every file there counts in the build id (lib/inputs.sh), so a test that leaves one would change the images.
build_files() { find build.sh lib distros -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum; }
before=$(build_files)

echo "shellcheck"
# The images' own scripts have no extension.
git ls-files -z --cached --others --exclude-standard '*.sh' distros/ubuntu-nano/sal-init/sal-init distros/debian/initramfs-udev-exit 'distros/amazonlinux/*.install' \
  | xargs -0 docker run --rm -v "$PWD:/mnt:ro" -w /mnt "$SHELLCHECK"

echo "actionlint"   # the image brings its own shellcheck for the run: blocks
docker run --rm -v "$PWD:/mnt:ro" -w /mnt "$ACTIONLINT"

echo "JSON"
for f in publish/iam/*.json; do jq empty "$f"; done
GITHUB_ACTIONS='' tests/check-images.sh >/dev/null   # empty: the workflow's plan job shows the end-of-life warnings

echo "Benchmark docs"   # doc/benchmarks.md and the README's table match bench/results
bench/report.py --check

echo "Python"
cache=$(mktemp -d); trap 'rm -rf "$cache"' EXIT
git ls-files -z --cached --others --exclude-standard '*.py' | PYTHONPYCACHEPREFIX="$cache" xargs -0 python3 -m py_compile

echo "Script tests"
tests/check-images-test.sh
tests/reproduce-test.sh
tests/sbom-test.sh
tests/ci-build-test.sh
tests/size-diff-test.sh
tests/upstream-leg-test.sh
tests/publish-test.sh
tests/ec2-smoke-skip-test.sh
tests/ec2-smoke-launch-test.sh
tests/ec2-smoke-sweep-test.sh
tests/boot-links-test.sh
tests/kernel-install-test.sh
tests/check-dnf-log-test.sh
tests/dnf-plugin-test.py
tests/metrics-test.sh
tests/changes-test.sh
tests/release-test.sh
tests/promote-test.sh

diff <(echo "$before") <(build_files) || { echo "a test changed the build files" >&2; exit 1; }
echo "LINT PASSED"
