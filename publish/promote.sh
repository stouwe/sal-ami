#!/bin/bash
# Promote a candidate AMI that passed the EC2 smoke test: set sal-ami:status=promoted on the AMI (its snapshot
# stays "candidate": AWS won't delete a snapshot an AMI uses), and point the SSM "latest" parameter for its distro/release/arch at the newest promoted AMI.
# Usage: publish/promote.sh <distro> <release> <arch>     e.g. publish/promote.sh ubuntu noble amd64
# Input:  out/<distro>-<release>-<arch>/ami.json   (from publish/publish.sh), or AMI_ID=ami-...
# Output: out/<distro>-<release>-<arch>/promote.json
#         In GitHub Actions also an annotation "Promoted <distro> <release> <arch>" with the AMI id, its name and the
#         image's sha256: publish/release.py releases the images that have one.
# Env:    AWS_REGION, SSM_PREFIX (default /sal-ami; the promote policy allows only parameter/sal-ami/*).
#         The parameter is $SSM_PREFIX/<distro>/<release>/<arch>/latest (data type aws:ec2:image).
#
# Only main builds are promoted (principle 4): the AMI must be tagged sal-ami:git-ref=refs/heads/main,
# sal-ami:status=candidate (or already promoted: re-runs are idempotent) and sal-ami:smoke-test=passed
# (principle 8). The tags are read from EC2, not from ami.json, which is a CI artifact. In CI, the AMI
# must also come from the commit being built (GITHUB_SHA). The promote role enforces the same tags,
# and that the run is a push, manual or scheduled run on main (publish/iam/promote-policy.json).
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
read -r STATE IMG_DISTRO IMG_RELEASE IMG_ARCH IMG_REF IMG_STATUS IMG_SMOKE IMG_COMMIT IMG_SHA NAME < <(
  aws ec2 describe-images --owners self --image-ids "$AMI" --output text --query "Images[0].[State,\
$(tag distro),$(tag release),$(tag arch),$(tag git-ref),$(tag status),$(tag smoke-test),$(tag source-commit),$(tag image-sha256),Name]") ||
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

# In CI, only the head of main is promoted. A re-run of an older push run, or a build that finishes
# late, would otherwise rebuild old code under a newer name and move "latest" back to it.
if [[ -n "${GITHUB_SHA:-}" ]]; then
  MAIN_HEAD=$(git -C "$ROOT_DIR" ls-remote origin "$MAIN_REF" | cut -f1)
  [[ -n "$MAIN_HEAD" ]] || die "cannot read the head of $MAIN_REF"
  if [[ "$GITHUB_SHA" != "$MAIN_HEAD" ]]; then
    echo "$GITHUB_SHA is not the head of main ($MAIN_HEAD); not promoting $AMI"
    # The job stays green (nothing failed), so say on the run page that nothing was done.
    left="$AMI stays a candidate"
    [[ "$IMG_STATUS" == promoted ]] && left="$AMI is already promoted, and \"latest\" is left as it is"
    [[ -z "${GITHUB_ACTIONS:-}" ]] ||
      echo "::warning title=Not promoted: $DISTRO $RELEASE $ARCH::main moved on from ${GITHUB_SHA:0:12}; $left"
    mkdir -p "$OUT"
    jq -n --arg image_id "$AMI" --arg head "$MAIN_HEAD" '{image_id: $image_id, status: "superseded", main_head: $head}' > "$OUT/promote.json"
    cat "$OUT/promote.json"
    exit 0
  fi
fi

if [[ "$IMG_STATUS" == candidate ]]; then
  echo "Promoting $AMI ($NAME)"
  aws ec2 create-tags --resources "$AMI" --tags Key=sal-ami:status,Value=promoted
else
  echo "$AMI ($NAME) is already promoted"
fi

# The newest promoted main AMI of this distro/release/arch. Names sort by build time. EC2 tags are
# eventually consistent: retry until the search sees the AMI we just promoted (or a newer one).
for attempt in $(seq 1 12); do
  # JSON output: the CLI merges all result pages before --query runs (text output queries each page).
  NEWEST=$(aws ec2 describe-images --owners self --output json \
    --filters "Name=state,Values=available" "Name=tag:sal-ami:status,Values=promoted" \
              "Name=tag:sal-ami:git-ref,Values=$MAIN_REF" "Name=tag:sal-ami:smoke-test,Values=passed" \
              "Name=tag:sal-ami:distro,Values=$DISTRO" "Name=tag:sal-ami:release,Values=$RELEASE" \
              "Name=tag:sal-ami:arch,Values=$ARCH" \
    --query 'sort_by(Images, &Name)[-1].[ImageId,Name]' | jq -r 'if . == null then "" else @tsv end')
  NEWEST_AMI="" NEWEST_NAME=""
  read -r NEWEST_AMI NEWEST_NAME <<<"$NEWEST" || true
  [[ "$NEWEST_AMI" == ami-* && ! "$NEWEST_NAME" < "$NAME" ]] && break
  (( attempt < 12 )) || die "promoted AMIs of $DISTRO/$RELEASE/$ARCH do not include $AMI after 60s (found ${NEWEST_AMI:-none})"
  sleep 5
done
[[ "$NEWEST_AMI" == "$AMI" ]] || echo "$NEWEST_AMI ($NEWEST_NAME) is newer than $AMI; latest points there"

CURRENT=$(aws ssm get-parameter --name "$PARAM" --query Parameter.Value --output text 2>/dev/null || true)
# Never move "latest" back: a stale search can return an older AMI than the one already published.
CURRENT_NAME=""
[[ "$CURRENT" =~ ^ami-[0-9a-f]+$ ]] && CURRENT_NAME=$(aws ec2 describe-images --owners self --image-ids "$CURRENT" \
  --query 'Images[0].Name' --output text 2>/dev/null || true)
if [[ "$CURRENT" == "$NEWEST_AMI" ]]; then
  echo "$PARAM already is $NEWEST_AMI"
elif [[ -n "$CURRENT_NAME" && "$CURRENT_NAME" != None && "$CURRENT_NAME" > "$NEWEST_NAME" ]]; then
  echo "$PARAM is $CURRENT ($CURRENT_NAME), newer than $NEWEST_AMI; leaving it"
  NEWEST_AMI=$CURRENT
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
  --arg latest "$NEWEST_AMI" --arg sha "$IMG_SHA" '{image_id: $image_id, name: $name, region: $region, status: "promoted",
  image_sha256: $sha, latest_parameter: $parameter, latest: $latest}' > "$OUT/promote.json"
cat "$OUT/promote.json"
[[ -z "${GITHUB_ACTIONS:-}" ]] || echo "::notice title=Promoted $DISTRO $RELEASE $ARCH::$AMI $NAME sha256 $IMG_SHA"
