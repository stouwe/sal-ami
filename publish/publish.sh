#!/bin/bash
# Upload a built raw image as an EBS snapshot (coldsnap) and register it as a private AMI.
# Usage: publish/publish.sh <distro> <release> <arch>     e.g. publish/publish.sh ubuntu noble amd64
# Input:  out/<distro>-<release>-<arch>/{image.raw,manifest.json}   (from build.sh)
# Output: out/<distro>-<release>-<arch>/ami.json
# Needs AWS credentials and AWS_REGION. Launches no instances; the AMI is tagged
# sal-ami:status=candidate; tests/ec2-smoke.sh records its result in sal-ami:smoke-test, and only
# promotion changes the status (principle 8).
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}
RELEASE=${2:?}
ARCH=${3:?}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH"
IMG="$OUT/image.raw"
MANIFEST="$OUT/manifest.json"
: "${AWS_REGION:?set AWS_REGION}"
RETRY_DELAY=${RETRY_DELAY:-30}   # seconds between upload attempts, times the attempt number
POLL_DELAY=${POLL_DELAY:-15}     # seconds between looks for a failed upload's snapshot

die() { echo "$*" >&2; exit 1; }
[[ -f "$IMG" && -f "$MANIFEST" ]] || die "missing $IMG or $MANIFEST; run build.sh first"

case "$ARCH" in
  amd64) EC2_ARCH=x86_64 ;;
  arm64) EC2_ARCH=arm64 ;;
  *) die "unsupported arch: $ARCH" ;;
esac

m() { jq -er ".$1" "$MANIFEST"; }
SHA=$(m image_sha256)
COMMIT=$(m source_commit)
BUILT_AT=$(m built_at)

# The image crossed a stage boundary (CI artifact); make sure it is the one the manifest describes.
echo "Verifying image checksum"
[[ $(sha256sum "$IMG" | cut -d' ' -f1) == "$SHA" ]] || die "image.raw does not match manifest image_sha256"

# Deterministic, sortable name: one AMI per image (AMI names can't contain ':').
NAME="sal-ami-$DISTRO-$RELEASE-$ARCH-$(date -u -d "$BUILT_AT" +%Y%m%d-%H%M%S)-${SHA:0:12}"
DESC="sal-ami $DISTRO $RELEASE $ARCH, commit ${COMMIT:0:12}"
# Keep the keys in sync with aws:TagKeys in publish/iam/publish-policy.json.
TAGS=(
  "Name=$NAME"
  "sal-ami:distro=$DISTRO"
  "sal-ami:release=$RELEASE"
  "sal-ami:arch=$ARCH"
  "sal-ami:source-commit=$COMMIT"
  "sal-ami:image-sha256=$SHA"
  "sal-ami:git-ref=${GITHUB_REF:-local}"   # refs/heads/main, refs/pull/<n>/merge, ...
  "sal-ami:status=candidate"
)

write_ami_json() {
  jq -n --arg image_id "$AMI" --arg snapshot_id "$SNAP" --arg name "$NAME" --arg region "$AWS_REGION" \
    '{image_id: $image_id, snapshot_id: $snapshot_id, name: $name, region: $region}' > "$OUT/ami.json"
  cat "$OUT/ami.json"
}

# Re-running a publish for the same image (e.g. "re-run failed jobs") reuses the AMI it registered.
# The name includes the image hash, but the name is public (job summary, artifact): another ref
# (e.g. a PR run) could register its own AMI under it first. Only reuse what this ref registered.
EXISTING=$(aws ec2 describe-images --owners self --filters "Name=name,Values=$NAME" --output text \
             --query "Images[0].[ImageId,State,BlockDeviceMappings[0].Ebs.SnapshotId,Tags[?Key=='sal-ami:git-ref'].Value|[0]]")
if [[ "$EXISTING" != None* ]]; then
  read -r AMI STATE SNAP EXISTING_REF <<<"$EXISTING"
  [[ "$EXISTING_REF" == "${GITHUB_REF:-local}" ]] ||
    die "$NAME is already registered as $AMI for ref $EXISTING_REF, not ${GITHUB_REF:-local}"
  if [[ "$STATE" == available || "$STATE" == pending ]]; then
    echo "Already published as $AMI ($STATE)"
    aws ec2 wait image-available --image-ids "$AMI"
    write_ami_json
    exit 0
  fi
  echo "Removing $AMI ($STATE) from an earlier attempt"   # e.g. failed; its snapshot goes below
  aws ec2 deregister-image --image-id "$AMI"
fi

# Snapshots of this image (tag Name=$NAME, which includes the image hash). Filtered by the CLI, not with
# an EC2 tag filter: both lag behind a new snapshot, the tag filter by more (over a minute has been seen).
own_snapshots() {
  aws ec2 describe-snapshots --owner-ids self --output text \
    --query "Snapshots[?Tags[?Key=='Name' && Value=='$NAME']].SnapshotId"
}
# A pending snapshot can be deleted. Retried, in case EC2 doesn't know a new one everywhere yet.
delete_snapshot() {
  local try
  for try in 1 2 3; do
    aws ec2 delete-snapshot --snapshot-id "$1" >&2 && return
    (( try == 3 )) || sleep "$POLL_DELAY"
  done
  echo "could not delete snapshot $1" >&2
}
# The snapshot of a failed upload. coldsnap's messages name it if it got as far as writing blocks, and
# that is the only source without a lag; without an id, keep looking in the listing for 3 minutes.
delete_partial_snapshot() {
  local ids look
  ids=$(grep -ohE 'snap-[0-9a-f]+' "$WORK/coldsnap.log" 2>/dev/null | sort -u || true)   # no match is fine
  for look in $(seq 1 12); do
    [[ -n "$ids" ]] || ids=$(own_snapshots)
    [[ -z "$ids" ]] || break
    (( look == 12 )) || sleep "$POLL_DELAY"
  done
  [[ -n "$ids" ]] || echo "found no snapshot of the failed upload" >&2
  for s in $ids; do delete_snapshot "$s"; done
}

# Leftovers from an earlier attempt whose cleanup didn't finish. Remove them before uploading again.
for s in $(own_snapshots); do
  echo "Removing leftover snapshot $s from an earlier attempt"
  delete_snapshot "$s"
done

SNAP="" AMI="" DONE="" UPLOADING=""
WORK=$(mktemp -d)
cleanup() {
  local rc=$?
  [[ -n "$DONE" ]] && return
  DONE=1                           # run once (EXIT fires again after a signal trap exits)
  set +e
  echo "publish failed or was interrupted (rc=$rc); removing what was created" >&2
  [[ -n "$AMI" ]] && aws ec2 deregister-image --image-id "$AMI" >&2
  if [[ -n "$SNAP" ]]; then delete_snapshot "$SNAP"; elif [[ -n "$UPLOADING" ]]; then delete_partial_snapshot; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

coldsnap_tags=()
for t in "${TAGS[@]}"; do coldsnap_tags+=(--tag "Key=${t%%=*},Value=${t#*=}"); done

echo "Uploading $IMG as an EBS snapshot ($AWS_REGION)"
# The volume size defaults to the image size (1 GiB); users grow it at launch.
# All blocks are uploaded, zeros included: with EBS encryption by default, blocks that were
# never written don't read back as zeros.
# coldsnap gives up on a block after a few quick retries, so a burst of EBS errors (several runs
# uploading at once) fails the whole upload: try again after a pause, with a new snapshot.
for attempt in 1 2 3; do
  UPLOADING=1
  if coldsnap upload --no-progress --description "$DESC" "${coldsnap_tags[@]}" "$IMG" \
       2>&1 >"$WORK/snapshot-id" | tee "$WORK/coldsnap.log" >&2; then
    break
  fi
  (( attempt < 3 )) || die "upload failed $attempt times"
  echo "Upload attempt $attempt failed; removing its snapshot before trying again" >&2
  delete_partial_snapshot
  UPLOADING=""
  # Jitter, so that legs throttled together don't come back together.
  sleep $(( attempt * RETRY_DELAY + RANDOM % (RETRY_DELAY + 1) ))
done
SNAP=$(<"$WORK/snapshot-id")
UPLOADING=""
echo "Snapshot: $SNAP"
# aws's waiter allows ~10 min; coldsnap's own --wait gives up after ~3.
aws ec2 wait snapshot-completed --snapshot-ids "$SNAP"

tag_spec=$(jq -cn '[{ResourceType: "image",
  Tags: [$ARGS.positional[] | capture("^(?<Key>[^=]+)=(?<Value>.*)$")]}]' --args "${TAGS[@]}")
bdm=$(jq -cn --arg snap "$SNAP" \
  '[{DeviceName: "/dev/xvda", Ebs: {SnapshotId: $snap, VolumeType: "gp3", DeleteOnTermination: true}}]')

# UEFI only: the image has no BIOS bootloader (so no Xen-era x86 instance types).
# ENA and NVMe drivers are in linux-image-aws. IMDSv2 is required (principle 10).
echo "Registering $NAME"
AMI=$(aws ec2 register-image --output text --query ImageId \
        --name "$NAME" --description "$DESC" \
        --architecture "$EC2_ARCH" --virtualization-type hvm --boot-mode uefi \
        --ena-support --imds-support v2.0 \
        --root-device-name /dev/xvda --block-device-mappings "$bdm" \
        --tag-specifications "$tag_spec")
echo "AMI: $AMI"
aws ec2 wait image-available --image-ids "$AMI"

write_ami_json
DONE=1
rm -rf "$WORK"
