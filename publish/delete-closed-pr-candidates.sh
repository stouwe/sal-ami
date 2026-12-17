#!/bin/bash
# Backstop for publish/delete-candidates.sh: deletes the candidates of every closed pull request.
# The delete-pr-candidates job runs on the PR's own `pull_request` (closed) event, which GitHub doesn't send
# for a PR with a merge conflict, and a cancelled or failed run leaves candidates behind too.
# Usage: publish/delete-closed-pr-candidates.sh
# Env:   AWS_REGION, GITHUB_REPOSITORY (owner/repo), GH_TOKEN (reads pull requests), DRY_RUN=1 (list only)
# - Finds candidate AMIs and snapshots tagged sal-ami:git-ref=refs/pull/<n>/merge, asks GitHub for each
#   PR's state, and runs delete-candidates.sh for the closed ones. Open PRs, and PRs whose state can't be
#   read, are left alone.
# CI runs it from main on the weekly schedule (and manual runs) with the retention role; IAM allows these
# deletes only then (publish/iam/retention-policy.json).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${AWS_REGION:?set AWS_REGION}"
: "${GITHUB_REPOSITORY:?set GITHUB_REPOSITORY (owner/repo)}"
export AWS_PAGER=""
FILTERS=("Name=tag:sal-ami:status,Values=candidate" "Name=tag:sal-ami:git-ref,Values=refs/pull/*/merge")
GIT_REF="Tags[?Key=='sal-ami:git-ref'][].Value"   # flattened: one value per resource

# JSON output: the CLI merges all result pages before --query runs. Assign first so a failing listing
# stops the script instead of looking like an empty one.
IMAGE_REFS=$(aws ec2 describe-images --owners self --include-disabled --filters "${FILTERS[@]}" --output json \
  --query "Images[].$GIT_REF")
SNAP_REFS=$(aws ec2 describe-snapshots --owner-ids self --filters "${FILTERS[@]}" --output json \
  --query "Snapshots[].$GIT_REF")
PRS=$(jq -rs 'add | map(capture("^refs/pull/(?<n>[0-9]+)/merge$").n | tonumber) | unique[]' \
  <<<"$IMAGE_REFS $SNAP_REFS")

rc=0
for n in $PRS; do
  if ! state=$(gh api "repos/$GITHUB_REPOSITORY/pulls/$n" --jq .state); then
    echo "cannot read the state of PR #$n; skipping it" >&2; rc=1; continue
  fi
  if [[ "$state" != closed ]]; then echo "PR #$n is $state; keeping its candidates"; continue; fi
  echo "PR #$n is closed; deleting its candidates"
  if [[ "${DRY_RUN:-}" == 1 ]]; then echo "  (dry run) $HERE/delete-candidates.sh refs/pull/$n/merge"; continue; fi
  "$HERE/delete-candidates.sh" "refs/pull/$n/merge" || rc=1
done
[[ -n "$PRS" ]] || echo "No pull request candidates"
exit $rc
