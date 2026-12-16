#!/bin/bash
# Promote a candidate AMI that passed the EC2 smoke test: set sal-ami:status=promoted on the AMI and its
# snapshot (whose tags follow the AMI's), and point the SSM "latest" parameter for its distro/release/arch at the newest promoted AMI.
# Usage: publish/promote.sh <distro> <release> <arch>     e.g. publish/promote.sh ubuntu noble amd64
# Input:  out/<distro>-<release>-<arch>/ami.json   (from publish/publish.sh), or AMI_ID=ami-...
# Output: out/<distro>-<release>-<arch>/promote.json
# Env:    AWS_REGION, SSM_PREFIX (default /sal-ami; the promote policy allows only parameter/sal-ami/*).
#         The parameter is $SSM_PREFIX/<distro>/<release>/<arch>/latest (data type aws:ec2:image).
#
# Only main builds are promoted (principle 4): the AMI must be tagged sal-ami:git-ref=refs/heads/main,
# sal-ami:status=candidate (or already promoted: re-runs are idempotent) and sal-ami:smoke-test=passed
# (principle 8). The tags are read from EC2, not from ami.json, which is a CI artifact. In CI, the AMI
# must also come from the commit being built (GITHUB_SHA). Its snapshot must carry the same git-ref,
# image hash, smoke-test result and status; both are retagged in one call. The promote role enforces the same tags,
# and that the run is a push or manual run on main (publish/iam/promote-policy.json).
#
# "latest" never moves backwards: it is set to the promoted AMI with the newest name (names embed the
# build time), so an older run that finishes last doesn't replace a newer image.
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}
RELEASE=${2:?}
ARCH=${3:?}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH"
SSM_PREFIX=${SSM_PREFIX:-/sal-ami}
MAIN_REF=refs/heads/main
: "${AWS_REGION:?set AWS_REGION}"
export AWS_PAGER=""

die() { echo "$*" >&2; exit 1; }
[[ "$SSM_PREFIX" =~ ^(/[A-Za-z0-9_.-]+)+$ ]] || die "invalid SSM_PREFIX: $SSM_PREFIX"
PARAM="$SSM_PREFIX/$DISTRO/$RELEASE/$ARCH/latest"

if [[ -n "${AMI_ID:-}" ]]; then
  AMI=$AMI_ID
else
  [[ -f "$OUT/ami.json" ]] || die "missing $OUT/ami.json; run publish/publish.sh first or set AMI_ID"
  read -r AMI AMI_REGION < <(jq -er '[.image_id, .region] | @tsv' "$OUT/ami.json") || die "cannot read $OUT/ami.json"
  [[ "$AMI_REGION" == "$AWS_REGION" ]] || die "$AMI is not in AWS_REGION=$AWS_REGION"
fi
[[ "$AMI" =~ ^ami-[0-9a-f]+$ ]] || die "not an AMI id: $AMI"

tag() { printf "Tags[?Key=='sal-ami:%s'].Value|[0]" "$1"; }
read -r STATE IMG_DISTRO IMG_RELEASE IMG_ARCH IMG_REF IMG_STATUS IMG_SMOKE IMG_COMMIT IMG_SHA NAME SNAP < <(
  aws ec2 describe-images --owners self --image-ids "$AMI" --output text --query "Images[0].[State,\
$(tag distro),$(tag release),$(tag arch),$(tag git-ref),$(tag status),$(tag smoke-test),$(tag source-commit),$(tag image-sha256),Name,BlockDeviceMappings[0].Ebs.SnapshotId]") ||
  die "cannot describe $AMI"
[[ "$STATE" == available ]] || die "$AMI is $STATE, not available"
[[ "$IMG_DISTRO/$IMG_RELEASE/$IMG_ARCH" == "$DISTRO/$RELEASE/$ARCH" ]] ||
  die "$AMI is $IMG_DISTRO/$IMG_RELEASE/$IMG_ARCH, not $DISTRO/$RELEASE/$ARCH"
[[ "$IMG_REF" == "$MAIN_REF" ]] || die "$AMI was published from $IMG_REF, not $MAIN_REF; only main builds are promoted"
[[ "$IMG_SMOKE" == passed ]] || die "$AMI has sal-ami:smoke-test=$IMG_SMOKE, not passed"
if [[ -n "${GITHUB_SHA:-}" && "$IMG_COMMIT" != "$GITHUB_SHA" ]]; then
  die "$AMI was built from $IMG_COMMIT, not this run's commit $GITHUB_SHA"
fi

[[ "$IMG_STATUS" == candidate || "$IMG_STATUS" == promoted ]] ||
  die "$AMI has sal-ami:status=$IMG_STATUS, not candidate"

# The snapshot belongs to this image: publish.sh tags both with the same ref and image hash.
[[ "$SNAP" == snap-* ]] || die "$AMI has no EBS snapshot ($SNAP)"
read -r SNAP_REF SNAP_STATUS SNAP_SHA SNAP_SMOKE < <(aws ec2 describe-snapshots --owner-ids self --snapshot-ids "$SNAP" \
  --output text --query "Snapshots[0].[$(tag git-ref),$(tag status),$(tag image-sha256),$(tag smoke-test)]") || die "cannot describe $SNAP"
[[ "$SNAP_REF" == "$MAIN_REF" ]] || die "$SNAP (of $AMI) was published from $SNAP_REF, not $MAIN_REF"
[[ "$SNAP_SHA" == "$IMG_SHA" ]] || die "$SNAP has image hash $SNAP_SHA, $AMI has $IMG_SHA"
[[ "$SNAP_SMOKE" == passed ]] || die "$SNAP (of $AMI) has sal-ami:smoke-test=$SNAP_SMOKE, not passed"
[[ "$SNAP_STATUS" == candidate || "$SNAP_STATUS" == promoted ]] ||
  die "$SNAP has sal-ami:status=$SNAP_STATUS, not candidate"

# One call for both, so their tags stay in step (a re-run finishes a partial earlier attempt).
todo=()
[[ "$IMG_STATUS" == candidate ]] && todo+=("$AMI")
[[ "$SNAP_STATUS" == candidate ]] && todo+=("$SNAP")
if (( ${#todo[@]} )); then
  echo "Promoting ${todo[*]} ($NAME)"
  aws ec2 create-tags --resources "${todo[@]}" --tags Key=sal-ami:status,Value=promoted
else
  echo "$AMI and $SNAP ($NAME) are already promoted"
fi

# The newest promoted main AMI of this distro/release/arch. Names sort by build time.
NEWEST=$(aws ec2 describe-images --owners self --output text \
  --filters "Name=state,Values=available" "Name=tag:sal-ami:status,Values=promoted" \
            "Name=tag:sal-ami:git-ref,Values=$MAIN_REF" "Name=tag:sal-ami:smoke-test,Values=passed" \
            "Name=tag:sal-ami:distro,Values=$DISTRO" "Name=tag:sal-ami:release,Values=$RELEASE" \
            "Name=tag:sal-ami:arch,Values=$ARCH" \
  --query 'sort_by(Images, &Name)[-1].[ImageId,Name]')
read -r NEWEST_AMI NEWEST_NAME <<<"$NEWEST"
[[ "$NEWEST_AMI" == ami-* ]] || die "no promoted AMI found for $DISTRO/$RELEASE/$ARCH (just tagged $AMI?)"
[[ "$NEWEST_AMI" == "$AMI" ]] || echo "$NEWEST_AMI ($NEWEST_NAME) is newer than $AMI; latest points there"

CURRENT=$(aws ssm get-parameter --name "$PARAM" --query Parameter.Value --output text 2>/dev/null || true)
if [[ "$CURRENT" == "$NEWEST_AMI" ]]; then
  echo "$PARAM already is $NEWEST_AMI"
else
  echo "Setting $PARAM: ${CURRENT:-(none)} -> $NEWEST_AMI"
  # aws:ec2:image makes SSM check that the AMI exists; the check is asynchronous, and a parameter
  # version that fails it is not stored. Wait until the new value can be read back.
  aws ssm put-parameter --name "$PARAM" --type String --data-type aws:ec2:image --overwrite \
    --description "sal-ami $DISTRO $RELEASE $ARCH, newest promoted AMI" --value "$NEWEST_AMI" >/dev/null
  for attempt in $(seq 1 12); do
    v=$(aws ssm get-parameter --name "$PARAM" --query Parameter.Value --output text 2>/dev/null || true)
    [[ "$v" == "$NEWEST_AMI" ]] && break
    (( attempt < 12 )) || die "$PARAM does not read back $NEWEST_AMI (got ${v:-nothing})"
    sleep 5
  done
fi

mkdir -p "$OUT"
jq -n --arg image_id "$AMI" --arg name "$NAME" --arg region "$AWS_REGION" --arg parameter "$PARAM" \
  --arg latest "$NEWEST_AMI" --arg snapshot_id "$SNAP" '{image_id: $image_id, snapshot_id: $snapshot_id, name: $name, region: $region, status: "promoted",
  latest_parameter: $parameter, latest: $latest}' > "$OUT/promote.json"
cat "$OUT/promote.json"
