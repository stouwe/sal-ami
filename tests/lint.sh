#!/bin/bash
# Lint, as CI's `lint` job runs it. Needs jq, python3 and docker.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "shellcheck"
git ls-files -z --cached --others --exclude-standard '*.sh' \
  | xargs -0 docker run --rm -v "$PWD:/mnt:ro" -w /mnt \
    koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d

echo "actionlint"   # the image brings its own shellcheck for the run: blocks
docker run --rm -v "$PWD:/mnt:ro" -w /mnt \
  rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667

echo "JSON"
for f in publish/iam/*.json; do jq empty "$f"; done
tests/check-images.sh >/dev/null

echo "Benchmark docs"   # doc/benchmarks.md and the README's table match bench/results
bench/report.py --check

echo "Python"
cache=$(mktemp -d); trap 'rm -rf "$cache"' EXIT
git ls-files -z --cached --others --exclude-standard '*.py' | PYTHONPYCACHEPREFIX="$cache" xargs -0 python3 -m py_compile

echo "Script tests"
tests/size-diff-test.sh
tests/upstream-leg-test.sh
tests/publish-test.sh
tests/ec2-smoke-skip-test.sh

echo "LINT PASSED"
