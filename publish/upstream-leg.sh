#!/bin/bash
# Did this run's upstream matrix leg of the same image do its work? Each image goes through the pipeline
# on its own, but `needs` only has one result for a whole matrix, so publish, smoke-test and promote legs
# ask GitHub for the jobs of this run attempt (which only GitHub writes; re-runs of failed jobs list the
# carried-over jobs too).
# Usage: publish/upstream-leg.sh <job name> <step name>
# Env:   GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT, GH_TOKEN (actions: read)
#        RETRY_DELAY (default 10): unit of the backoff between tries, about 4 minutes in all
# Writes ok=true to $GITHUB_OUTPUT when the job and that step succeeded. ok=false (with a warning) when
# they didn't, so the caller skips its work and stays green: the run is already red from the leg that
# failed. Exits 1 if that can't be established: the API keeps failing, the job doesn't exist (renamed?),
# the step of a successful job doesn't exist or didn't succeed for another reason than being skipped,
# or the step was skipped although no job of the run failed. The `rebuild` jobs don't count: no job waits for them, so a
# failure of one is no reason for a skipped step.
set -euo pipefail

JOB=${1:?usage: $0 <job name> <step name>}
STEP=${2:?}
die() { echo "::error::$*" >&2; exit 1; }

# Rides out a short API outage: it would otherwise fail every leg of a stage.
# per_page: in a re-run GitHub takes about 0.15 s per job listed, four times as long as in a first attempt, and
# answers 502 after 10 s. So a page of 100 never arrives there, with the 92 jobs of 14 images (measured 2026-12-24).
for wait in 1 2 4 6 6 6 last; do
  if jobs=$(gh api --paginate --jq '.jobs[]' \
      "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/$GITHUB_RUN_ATTEMPT/jobs?per_page=20") &&
     leg=$(jq -cs --arg job "$JOB" 'map(select(.name == $job)) | if length == 1 then .[0] else empty end' <<<"$jobs") &&
     [[ $(jq -r .status <<<"$leg") == completed ]]; then
    break
  fi
  [[ $wait != last ]] || die "cannot read the result of job '$JOB' of this run"
  sleep $(( wait * ${RETRY_DELAY:-10} ))
done

conclusion=$(jq -r .conclusion <<<"$leg")
step=$(jq -r --arg step "$STEP" '[.steps[]? | select(.name == $step) | .conclusion][0] // "missing"' <<<"$leg")

if [[ "$conclusion" == success && "$step" == success ]]; then
  echo "'$JOB' succeeded"
  echo "ok=true" >>"$GITHUB_OUTPUT"
  exit 0
fi

[[ "$conclusion" != success || "$step" == skipped ]] || die "job '$JOB' succeeded, but its step '$STEP' is $step"
jq -es 'any(.[] | select(.name | startswith("rebuild ") | not); .conclusion | IN("failure", "cancelled", "timed_out"))' <<<"$jobs" >/dev/null ||
  die "'$JOB' did not run step '$STEP', although no job of this run failed"

if [[ "$conclusion" == success ]]; then why="it was skipped itself"; else why="it ended with $conclusion"; fi
echo "::warning title=Nothing done for this image::'$JOB' did not do its work ($why), so this job does nothing."
echo "Nothing done: \`$JOB\` did not do its work ($why)." >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
echo "ok=false" >>"$GITHUB_OUTPUT"
