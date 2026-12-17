#!/bin/bash
# Deregister the candidate AMIs and delete the candidate snapshots published from one pull request.
# Usage: publish/delete-candidates.sh refs/pull/<n>/merge
# CI runs it when a pull request is closed or merged: PR candidates only serve the EC2 smoke test,
# and main builds and publishes its own image. Needs AWS credentials and AWS_REGION. The publish role
# may delete them from that PR's own pull_request run (OIDC ref refs/pull/<n>/merge; a merged PR's run has
# ref refs/heads/main, which may delete any PR's candidates); the retention role
# from a scheduled or manual run on main (publish/delete-closed-pr-candidates.sh, the backstop).
set -euo pipefail

REF=${1:?usage: $0 refs/pull/<n>/merge}
# Only PR candidates: main's candidates must stay.
[[ "$REF" =~ ^refs/pull/[0-9]+/merge$ ]] || { echo "not a pull request ref: $REF" >&2; exit 2; }
: "${AWS_REGION:?set AWS_REGION}"
FILTERS=("Name=tag:sal-ami:git-ref,Values=$REF" "Name=tag:sal-ami:status,Values=candidate")

# Assign first so a failing listing stops the script instead of looking like an empty one.
AMIS=$(aws ec2 describe-images --owners self --include-disabled --filters "${FILTERS[@]}" --query 'Images[].ImageId' --output text)
for ami in $AMIS; do
  echo "Deregistering $ami"
  aws ec2 deregister-image --image-id "$ami"
done

# Snapshots of the AMIs above, plus any left without an AMI by an interrupted publish.
# A snapshot can stay "in use" for a moment after its AMI is deregistered; retry briefly.
SNAPS=$(aws ec2 describe-snapshots --owner-ids self --filters "${FILTERS[@]}" \
          --query 'Snapshots[].SnapshotId' --output text)
rc=0
for snap in $SNAPS; do
  echo "Deleting $snap"
  for attempt in 1 2 3 4 5 6; do
    aws ec2 delete-snapshot --snapshot-id "$snap" && break
    if [[ $attempt -eq 6 ]]; then echo "could not delete $snap" >&2; rc=1; break; fi
    sleep 10
  done
done
exit $rc
