#!/bin/bash
# Terminate the smoke-test instances of one run: those tagged sal-ami:smoke-run=<run-id> that aren't
# terminated yet. Used by tests/ec2-smoke.sh on exit and by the workflow after a failed or cancelled run.
# Usage: tests/ec2-smoke-cleanup.sh <run-id> [attempts]
# EC2 is eventually consistent: an instance launched moments ago (e.g. cancelled while run-instances
# was in flight) may not be listed yet. With attempts > 1 it looks again after 5, 10, 20, ... s and
# terminates whatever each attempt finds; an empty answer doesn't end the search early.
# Needs AWS credentials and AWS_REGION. Exits non-zero if a lookup or termination failed.
set -uo pipefail

RUN_ID=${1:?usage: $0 <run-id> [attempts]}
ATTEMPTS=${2:-1}
export AWS_PAGER=""
rc=0 delay=5
for ((i = 1; i <= ATTEMPTS; i++)); do
  if ids=$(aws ec2 describe-instances --output text --query 'Reservations[].Instances[].InstanceId' \
             --filters "Name=tag:sal-ami:smoke-run,Values=$RUN_ID" \
                       "Name=instance-state-name,Values=pending,running,stopping,stopped"); then
    for id in $ids; do
      echo "Terminating $id" >&2
      aws ec2 terminate-instances --instance-ids "$id" --output text \
        --query 'TerminatingInstances[0].CurrentState.Name' >&2 || rc=1
    done
  else
    echo "could not list instances of run $RUN_ID" >&2; rc=1
  fi
  (( i < ATTEMPTS )) && { sleep "$delay"; delay=$((delay * 2)); }
done
exit $rc
