#!/bin/bash
# Markdown (stdout): size diff of out/<image> against the newest main build's artifact of the same image.
# Usage: tests/size-diff-main.sh <distro>-<release>-<arch>
# Needs gh (GH_TOKEN with actions: read in CI), unzip and python3. Informational: always exits 0;
# when there is nothing to compare or something breaks, it says why.
set -uo pipefail

IMAGE=${1:?usage: $0 <distro>-<release>-<arch>}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO=${GITHUB_REPOSITORY:-'{owner}/{repo}'}   # gh fills the placeholders from the checkout
TMP=$(mktemp -d) || exit 0
trap 'rm -rf "$TMP"' EXIT

echo "#### Size diff against main: $IMAGE"

# note <message>: say why there is no diff (with the failed command's error output) and stop.
note() {
  echo "$1"
  if [[ -s "$TMP/err" ]]; then
    echo '```'; head -c 4000 "$TMP/err" | tr '`' "'"; echo; echo '```'
    cat "$TMP/err" >&2
  fi
  echo "size diff skipped: $1" >&2
  exit 0
}

# Artifacts of this name whose run was on main of this repository (a fork's "main" doesn't count),
# other than this run's own (re-runs). Scheduled hourly runs upload none, so "latest run" won't do.
list=$(gh api --paginate "repos/$REPO/actions/artifacts?per_page=100&name=$IMAGE" --jq '.artifacts[]
  | select((.expired | not) and .workflow_run.head_branch == "main"
           and .workflow_run.head_repository_id == .workflow_run.repository_id
           and (.workflow_run.id | tostring) != env.GITHUB_RUN_ID)
  | "\(.created_at) \(.id) \(.workflow_run.id)"' 2>"$TMP/err") || note "Could not list artifacts."
[[ -n "$list" ]] || note "No baseline: no unexpired artifact from a main run."
read -r created id run <<<"$(sort -r <<<"$list" | head -1)"

gh api "repos/$REPO/actions/artifacts/$id/zip" >"$TMP/a.zip" 2>"$TMP/err" || note "Could not download artifact $id."
# Extract just these two, to fixed names: nothing in the zip chooses a path here.
mkdir "$TMP/base"
for f in manifest.json packages.tsv; do
  unzip -p "$TMP/a.zip" "*out/$IMAGE/$f" >"$TMP/base/$f" 2>"$TMP/err" || note "Run $run's artifact has no usable $f."
done

python3 -I "$ROOT_DIR/tests/size-diff.py" "$TMP/base" "$ROOT_DIR/out/$IMAGE" >"$TMP/diff" 2>"$TMP/err" \
  || note "The diff script failed."
echo "Baseline: main run $run ($created)."
echo
cat "$TMP/diff"
