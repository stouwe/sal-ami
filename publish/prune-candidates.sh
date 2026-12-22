#!/bin/bash
# Retention for main's candidate AMIs and snapshots: every main run publishes one candidate per image,
# and promotion retags only the AMIs it promotes, so candidates accumulate.
# Usage: publish/prune-candidates.sh      Env: AWS_REGION, KEEP (default 3), MIN_AGE_HOURS (default 24),
#                                          DRY_RUN=1 (list only)
# - Selects by sal-ami:status=candidate and sal-ami:git-ref=refs/heads/main, never by "not latest":
#   promoted AMIs are out of reach (the retention role may only touch candidates).
# - Keeps the KEEP newest available candidate AMIs (by name, which embeds the build time) of each
#   distro/release/arch, and deregisters the others.
# - Then deletes main candidate snapshots that no remaining AMI uses. A promoted AMI's snapshot stays
#   "candidate" (only the AMI is retagged), so it is skipped here, and AWS would refuse anyway.
# - Skips every AMI and snapshot younger than MIN_AGE_HOURS, longer than any CI run: a candidate the
#   promote job is about to tag, or a snapshot whose publish hasn't registered its AMI yet, is left alone.
# CI runs it from main on the weekly schedule (and manual runs); IAM allows the deletes only then
# (publish/iam/retention-policy.json).
set -euo pipefail

KEEP=${KEEP:-3}
MIN_AGE_HOURS=${MIN_AGE_HOURS:-24}
MAIN_REF=refs/heads/main
: "${AWS_REGION:?set AWS_REGION}"
export AWS_PAGER=""
[[ "$KEEP" =~ ^[0-9]+$ ]] && (( 10#$KEEP >= 1 )) || { echo "KEEP must be >= 1" >&2; exit 2; }
KEEP=$((10#$KEEP))
[[ "$MIN_AGE_HOURS" =~ ^[0-9]+$ ]] || { echo "MIN_AGE_HOURS must be a number" >&2; exit 2; }
cutoff=$(date -u -d "-$MIN_AGE_HOURS hours" +%FT%T)   # CreationDate/StartTime are ISO 8601 UTC
FILTERS=("Name=tag:sal-ami:status,Values=candidate" "Name=tag:sal-ami:git-ref,Values=$MAIN_REF")

run() { if [[ "${DRY_RUN:-}" == 1 ]]; then echo "  (dry run) $*"; else "$@"; fi; }

# JSON output: the CLI merges all result pages before --query runs (text output queries each page).
# Assign first so a failing listing stops the script instead of looking like an empty one.
# --include-disabled: a disabled AMI still holds its snapshot, and disabled candidates age out too.
AMIS=$(aws ec2 describe-images --owners self --include-disabled --filters "${FILTERS[@]}" --output json \
  --query "Images[].{id: ImageId, name: Name, state: State, created: CreationDate,
           key: join('/', [Tags[?Key=='sal-ami:distro'].Value|[0] || '?', Tags[?Key=='sal-ami:release'].Value|[0] || '?',
                            Tags[?Key=='sal-ami:arch'].Value|[0] || '?'])}")

# Per distro/release/arch, newest first: the first KEEP available ones stay; the rest go once old enough.
DOOMED=$(jq -r --argjson keep "$KEEP" --arg cutoff "$cutoff" '
  group_by(.key)[] | sort_by(.name) | reverse
  | (map(select(.state == "available"))[:$keep] | map(.id)) as $kept
  | .[] | select((.id | IN($kept[]) | not) and .created < $cutoff) | "\(.id) \(.key) \(.name) \(.state)"' <<<"$AMIS")
echo "Main candidate AMIs: $(jq length <<<"$AMIS"); keeping the newest $KEEP per image and anything newer than $cutoff"

rc=0
GONE=()
while read -r ami key name state; do
  [[ -n "$ami" ]] || continue
  echo "Deregistering $ami ($key, $name, $state)"
  if run aws ec2 deregister-image --image-id "$ami"; then GONE+=("$ami"); else rc=1; fi
done <<<"$DOOMED"

# Snapshots any AMI of this account still uses, whatever its tags (promoted ones included), except
# the AMIs deregistered above (a listing right after may still show them, and a dry run didn't remove them).
USED=$(aws ec2 describe-images --owners self --include-disabled --output json \
  --query 'Images[].{id: ImageId, snaps: BlockDeviceMappings[].Ebs.SnapshotId}' |
  jq -c --arg gone "${GONE[*]}" '($gone | split(" ")) as $g | [.[] | select(.id | IN($g[]) | not) | .snaps[]?]')
# shellcheck disable=SC2016  # JMESPath literal backticks
SNAPS=$(aws ec2 describe-snapshots --owner-ids self --filters "${FILTERS[@]}" --output json \
  --query 'Snapshots[].{id: SnapshotId, started: StartTime, name: Tags[?Key==`Name`].Value|[0]}')
ORPHANS=$(jq -r --argjson used "$USED" --arg cutoff "$cutoff" '
  .[] | select((.id | IN($used[]) | not) and .started < $cutoff) | "\(.id) \(.name)"' <<<"$SNAPS")

while read -r snap name; do
  [[ -n "$snap" ]] || continue
  echo "Deleting $snap ($name)"
  # A snapshot can stay "in use" for a moment after its AMI is deregistered; retry briefly.
  for attempt in 1 2 3 4 5 6; do
    run aws ec2 delete-snapshot --snapshot-id "$snap" && break
    if [[ $attempt -eq 6 ]]; then echo "could not delete $snap" >&2; rc=1; break; fi
    sleep 10
  done
done <<<"$ORPHANS"
[[ -n "$DOOMED$ORPHANS" ]] || echo "Nothing to prune"
exit $rc
