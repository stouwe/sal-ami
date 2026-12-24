#!/bin/bash
# Backstop for smoke-test instances nothing else terminated: terminate every instance tagged
# sal-ami:role=smoke-test that was launched more than MAX_AGE_MIN minutes ago, whatever its run or ref,
# and delete detached (available) volumes with that tag. The smoke test's root volume is
# DeleteOnTermination, but IAM can't enforce that, so a volume can outlive its instance; the role
# requires the tag on every volume it launches. IAM can't forbid termination protection at launch
# either, so the sweep clears it first (the role may change only that attribute, only to false).
# The smoke job, its exit trap and its workflow cleanup step need the runner; the guest's deadline
# timer needs the guest to get to its user-data. This needs neither: CI runs it on a schedule from main.
# Usage: tests/ec2-smoke-sweep.sh      Env: AWS_REGION, MAX_AGE_MIN (default 90: above the smoke job's
# 40-minute timeout, so it never races a CI test). It also applies to local runs in the same account
# and region: a smoke-test instance older than 90 minutes is terminated, whoever launched it.
set -uo pipefail

MAX_AGE_MIN=${MAX_AGE_MIN:-90}
: "${AWS_REGION:?set AWS_REGION}"
export AWS_PAGER=""
cutoff=$(date -u -d "-$MAX_AGE_MIN min" +%FT%T+00:00)   # the format of LaunchTime

# LaunchTime is ISO 8601 UTC, so string comparison orders it.
ids=$(aws ec2 describe-instances --output text \
  --filters "Name=tag:sal-ami:role,Values=smoke-test" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query "Reservations[].Instances[?LaunchTime<'$cutoff'].InstanceId[]") || { echo "could not list instances" >&2; exit 1; }
rc=0
for id in $ids; do
  echo "Terminating $id (launched before $cutoff)"
  aws ec2 modify-instance-attribute --instance-id "$id" --no-disable-api-termination || rc=1
  aws ec2 terminate-instances --instance-ids "$id" --output text --query 'TerminatingInstances[0].CurrentState.Name' || rc=1
done
[[ -n "$ids" ]] || echo "No smoke-test instances older than $MAX_AGE_MIN minutes"

vols=$(aws ec2 describe-volumes --output text --query 'Volumes[].VolumeId' \
  --filters "Name=tag:sal-ami:role,Values=smoke-test" "Name=status,Values=available") ||
  { echo "could not list volumes" >&2; exit 1; }
for v in $vols; do
  echo "Deleting detached volume $v"
  # A terminating instance's volume is "available" for a moment before EC2 deletes it. Gone is what was wanted.
  err=$(aws ec2 delete-volume --volume-id "$v" 2>&1) && continue
  if grep -q 'InvalidVolume.NotFound' <<<"$err"; then echo "  already gone"; else echo "$err" >&2; rc=1; fi
done
[[ -n "$vols" ]] || echo "No detached smoke-test volumes"
exit $rc
