#!/bin/bash
# Deregister the candidate AMIs and delete the candidate snapshots published from one git ref.
# Usage: publish/delete-candidates.sh <git-ref>     e.g. publish/delete-candidates.sh refs/pull/12/merge
# CI runs it when a pull request is closed or merged: PR candidates only serve the EC2 smoke test,
# and main builds and publishes its own image. Needs AWS credentials and AWS_REGION. The publish role
# may only delete candidates whose sal-ami:git-ref equals the session's own OIDC ref.
set -euo pipefail

REF=${1:?usage: $0 <git-ref>}
: "${AWS_REGION:?set AWS_REGION}"
FILTERS=("Name=tag:sal-ami:git-ref,Values=$REF" "Name=tag:sal-ami:status,Values=candidate")

for ami in $(aws ec2 describe-images --owners self --filters "${FILTERS[@]}" \
               --query 'Images[].ImageId' --output text); do
  echo "Deregistering $ami"
  aws ec2 deregister-image --image-id "$ami"
done

# Snapshots of the AMIs above, plus any left without an AMI by an interrupted publish.
# A snapshot can stay "in use" for a moment after its AMI is deregistered; retry briefly.
rc=0
for snap in $(aws ec2 describe-snapshots --owner-ids self --filters "${FILTERS[@]}" \
                --query 'Snapshots[].SnapshotId' --output text); do
  echo "Deleting $snap"
  for attempt in 1 2 3 4 5 6; do
    aws ec2 delete-snapshot --snapshot-id "$snap" && break
    if [[ $attempt -eq 6 ]]; then echo "could not delete $snap" >&2; rc=1; break; fi
    sleep 10
  done
done
exit $rc
