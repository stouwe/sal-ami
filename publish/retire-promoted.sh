#!/bin/bash
# Retirement of old promoted AMIs: every promotion adds one per distro/release/arch, and they would
# accumulate forever.
# Usage: publish/retire-promoted.sh
# Env:   AWS_REGION, KEEP (default 3), GRACE_DAYS (default 30), SSM_PREFIX (default /sal-ami), DRY_RUN=1 (list only)
# - Selects AMIs tagged sal-ami:status=promoted and sal-ami:git-ref=refs/heads/main.
# - Keeps the KEEP newest available ones (by name, which embeds the build time) of each distro/release/arch
#   for rollback, and every AMI an SSM "latest" parameter points at, however old.
# - Deprecates the others first (ec2 enable-image-deprecation: hidden from searches by other accounts,
#   still launchable by id), and deregisters an AMI only once it has been deprecated for GRACE_DAYS.
# - A kept AMI that is deprecated (KEEP was raised, or "latest" was rolled back to it) is un-deprecated.
# - It doesn't delete snapshots: a promoted AMI's snapshot stays tagged "candidate", and once its AMI is
#   deregistered, publish/prune-candidates.sh deletes it as an unused main candidate snapshot (CI runs
#   prune after this script; if EC2 still lists the AMI then, the snapshot goes a week later).
# CI runs it from main on the weekly schedule (and manual runs); IAM allows the changes only then and only
# on promoted main AMIs (publish/iam/retire-policy.json).
set -euo pipefail

KEEP=${KEEP:-3}
GRACE_DAYS=${GRACE_DAYS:-30}
SSM_PREFIX=${SSM_PREFIX:-/sal-ami}
MAIN_REF=refs/heads/main
: "${AWS_REGION:?set AWS_REGION}"
export AWS_PAGER=""
die() { echo "$*" >&2; exit 2; }
[[ "$KEEP" =~ ^[0-9]+$ ]] && (( 10#$KEEP >= 1 )) || die "KEEP must be >= 1"
KEEP=$((10#$KEEP))
[[ "$GRACE_DAYS" =~ ^[0-9]+$ ]] || die "GRACE_DAYS must be a number"
[[ "$SSM_PREFIX" =~ ^(/[A-Za-z0-9_.-]+)+$ ]] || die "invalid SSM_PREFIX: $SSM_PREFIX"
# DeprecationTime is ISO 8601 UTC with milliseconds; comparing against these prefixes is enough.
now=$(date -u +%FT%T)
grace_cutoff=$(date -u -d "-$GRACE_DAYS days" +%FT%T)
deprecate_at=$(date -u -d "+5 minutes" +%FT%TZ)   # EC2 refuses a time in the past

run() { if [[ "${DRY_RUN:-}" == 1 ]]; then echo "  (dry run) $*"; else "$@"; fi; }

# The AMIs the "latest" parameters ($SSM_PREFIX/<distro>/<release>/<arch>/latest) of the listed images point at.
# One GetParameter each: GetParametersByPath may be denied (e.g. by an SCP). Read after listing the AMIs
# (and again before deregistering), so a promotion that moved "latest" in between is seen. A missing
# parameter is fine; any other failing read stops the script.
protected() {
  local key out ids=()
  for key in $(jq -r '[.[].key | select(test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))] | unique[]' <<<"$AMIS"); do
    if out=$(aws ssm get-parameter --name "$SSM_PREFIX/$key/latest" --query Parameter.Value --output text 2>&1); then
      ids+=("$out")
    elif [[ "$out" != *ParameterNotFound* ]]; then
      echo "$out" >&2; return 1
    fi
  done
  printf '%s\n' "${ids[@]}" | jq -Rsc 'split("\n") | map(select(test("^ami-[0-9a-f]+$")))'
}

# JSON output: the CLI merges all result pages before --query runs. Assign first so a failing listing
# stops the script instead of looking like an empty one.
AMIS=$(aws ec2 describe-images --owners self --include-disabled --include-deprecated --output json \
  --filters "Name=tag:sal-ami:status,Values=promoted" "Name=tag:sal-ami:git-ref,Values=$MAIN_REF" \
  --query "Images[].{id: ImageId, name: Name, state: State, deprecation: DeprecationTime,
           key: join('/', [Tags[?Key=='sal-ami:distro'].Value|[0] || '?', Tags[?Key=='sal-ami:release'].Value|[0] || '?',
                            Tags[?Key=='sal-ami:arch'].Value|[0] || '?'])}")
PROTECTED=$(protected)
echo "Promoted main AMIs: $(jq length <<<"$AMIS"); keeping the newest $KEEP per image and $(jq -r 'join(" ")' <<<"$PROTECTED")"

# Per distro/release/arch, newest first. One line per AMI that needs something done:
#   undeprecate: kept but deprecated; deprecate: not kept, not (yet) deprecated;
#   deregister: not kept, deprecated before the grace cutoff.
PLAN=$(jq -r --argjson keep "$KEEP" --argjson protected "$PROTECTED" --arg now "$now" --arg cutoff "$grace_cutoff" '
  group_by(.key)[] | sort_by(.name) | reverse
  | (map(select(.state == "available"))[:$keep] | map(.id)) as $kept
  | .[]
  | (if (.id | IN($kept[], $protected[])) then (if .deprecation != null then "undeprecate" else empty end)
     elif .deprecation == null or .deprecation > $now then "deprecate"
     elif .deprecation < $cutoff then "deregister"
     else empty end) as $action
  | "\($action) \(.id) \(.key) \(.name) \(.deprecation // "-")"' <<<"$AMIS")

rc=0
while read -r action ami key name deprecation; do
  case "$action" in
    undeprecate)
      echo "Un-deprecating kept $ami ($key, $name, deprecated $deprecation)"
      run aws ec2 disable-image-deprecation --image-id "$ami" --output text || rc=1 ;;
    deprecate)
      echo "Deprecating $ami ($key, $name) at $deprecate_at; deregistered after $GRACE_DAYS days"
      run aws ec2 enable-image-deprecation --image-id "$ami" --deprecate-at "$deprecate_at" --output text || rc=1 ;;
  esac
done <<<"$PLAN"

# Re-read "latest" right before the only irreversible step.
DOOMED=$(grep '^deregister ' <<<"$PLAN" || true)
if [[ -n "$DOOMED" ]]; then
  PROTECTED=$(protected)
  while read -r _ ami key name deprecation; do
    if jq -e --arg id "$ami" 'index($id) != null' <<<"$PROTECTED" >/dev/null; then
      echo "Skipping $ami ($key, $name): an SSM parameter points at it now"; continue
    fi
    echo "Deregistering $ami ($key, $name, deprecated $deprecation)"
    run aws ec2 deregister-image --image-id "$ami" || rc=1
  done <<<"$DOOMED"
fi
[[ -n "$PLAN" ]] || echo "Nothing to retire"
exit $rc
