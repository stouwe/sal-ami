#!/bin/bash
# Appends this run's measurements to data/metrics.jsonl on the gh-pages branch, together with the current
# page (site/index.html) and the latest benchmark against the official images. See doc/metrics.md.
# Also what changed in each image since its last recorded build: data/changes.jsonl and data/packages/
# (metrics/changes.py, doc/releases.md).
# Usage: metrics/update.sh <artifacts dir>
# Env:   GITHUB_SHA, GITHUB_RUN_ID (metrics/record.sh); REMOTE (default origin); BRANCH (default gh-pages);
#        RETRY_DELAY (seconds, default 5)
# Does nothing if the branch doesn't exist: creating it is how a repository opts in. Only ever adds a commit
# on top of the branch (no force push). If another run pushed in the meantime, starts over from the new tip.
# An image already recorded (same AMI id) is not recorded again, so re-running the job is safe.
# The page and the benchmark are only published by a run of main's newest commit ($MAIN_BRANCH, default main), so
# an older run that finishes late or is re-run adds its measurements without putting an old page back.
set -euo pipefail
DIR=$(realpath "${1:?usage: $0 <artifacts dir>}")
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REMOTE=${REMOTE:-origin}
REF=refs/heads/${BRANCH:-gh-pages}
cd "$ROOT"

rc=0; git ls-remote --exit-code "$REMOTE" "$REF" >/dev/null || rc=$?
if [[ $rc == 2 ]]; then
  echo "::notice title=Metrics not recorded::This repository has no ${REF#refs/heads/} branch (doc/metrics.md)"
  exit 0
fi
[[ $rc == 0 ]] || { echo "cannot reach $REMOTE" >&2; exit 1; }

newest=0
[[ "$(git ls-remote "$REMOTE" "refs/heads/${MAIN_BRANCH:-main}" | cut -f1)" == "$GITHUB_SHA" ]] && newest=1

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
metrics/record.sh "$DIR" >"$TMP/new.jsonl"
echo "Measurements of this run:"; cat "$TMP/new.jsonl"

# The newest benchmark session (tests/ec2-bench.sh) that has official images and 3 runs or more per image,
# reduced to what the page shows.
echo null >"$TMP/bench.json"
if compgen -G 'bench/results/*.json' >/dev/null; then
  jq -n 'reduce (inputs | select(type == "object" and (.summary | type) == "array" and .runs_per_image >= 3
             and any(.summary[]; .label | startswith("sal-ami") | not))) as $s (null;
           if . == null or $s.run_id > .run_id then $s else . end)
         | if . == null then . else {run_id, runs_per_image, images: [.summary[]
             | {label, arch, instance_type, ssh_ready_s: .ssh_ready_s.median, disk_used_bytes: .disk_used_bytes.median}
           ]} end' bench/results/*.json >"$TMP/bench.json" ||
    { echo "::warning title=Benchmark chart not updated::unexpected content in bench/results"; rm "$TMP/bench.json"; }
fi

# A separate index and work tree, so the checkout stays as it is, but this repository's own git directory:
# that is what actions/checkout ties the push credentials to.
GIT_DIR=$(git rev-parse --absolute-git-dir)
export GIT_DIR GIT_WORK_TREE=$TMP/tree GIT_INDEX_FILE=$TMP/index
export GIT_AUTHOR_NAME=github-actions GIT_AUTHOR_EMAIL=github-actions@users.noreply.github.com
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL

for attempt in 1 2 3 4 5; do
  rm -rf "$GIT_WORK_TREE" "$GIT_INDEX_FILE"; mkdir "$GIT_WORK_TREE"
  git fetch --quiet --no-tags "$REMOTE" "$REF"
  base=$(git rev-parse FETCH_HEAD)
  git read-tree "$base"
  git checkout-index --all
  (
    cd "$GIT_WORK_TREE"
    mkdir -p data; touch data/metrics.jsonl .nojekyll
    jq -c --slurpfile old data/metrics.jsonl \
      'select(.image_id as $id | any($old[]; .image_id == $id) | not)' "$TMP/new.jsonl" >"$TMP/add.jsonl"
    cat "$TMP/add.jsonl" >>data/metrics.jsonl
    # All images of the run: one whose changes could not be recorded earlier gets another chance in a re-run.
    # Whatever happens to them, the measurements still have to be pushed within the job's time.
    timeout 120 python3 -I "$ROOT/metrics/changes.py" record "$DIR" "$TMP/new.jsonl" data || {
      echo "::warning title=Changes not recorded::metrics/changes.py failed, see the log"
      # Nothing of it: with only some of its files, the next build would be compared with the wrong one. A re-run records it.
      rm -rf data/changes.jsonl data/changes.jsonl.tmp data/packages
      git ls-files -z data/changes.jsonl data/packages | git checkout-index -z --stdin
    }
    if [[ $newest == 1 ]]; then
      cp "$ROOT/site/index.html" index.html
      if [[ -f "$TMP/bench.json" ]]; then cp "$TMP/bench.json" data/bench.json; fi
    fi
    git add --all .
  )
  tree=$(git write-tree)
  if [[ $tree == "$(git rev-parse "$base^{tree}")" ]]; then echo "Nothing new to push"; exit 0; fi
  commit=$(git commit-tree "$tree" -p "$base" \
    -m "metrics: $(wc -l <"$TMP/add.jsonl") image(s) of ${GITHUB_SHA:0:12}" -m "Run $GITHUB_RUN_ID")
  if git push "$REMOTE" "$commit:$REF"; then exit 0; fi
  echo "push $attempt failed (another run was faster?)" >&2
  sleep $((attempt * ${RETRY_DELAY:-5}))
done
echo "::error title=Metrics not recorded::could not push to ${REF#refs/heads/}"
exit 1
