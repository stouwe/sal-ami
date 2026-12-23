#!/bin/bash
# Upload a built raw image as an EBS snapshot (coldsnap) and register it as a private AMI.
# Usage: publish/publish.sh <distro> <release> <arch>     e.g. publish/publish.sh ubuntu noble amd64
# Input:  out/<distro>-<release>-<arch>/{image.raw,manifest.json}   (from build.sh)
# Output: out/<distro>-<release>-<arch>/ami.json
# Needs AWS credentials and AWS_REGION. FULL_UPLOAD=1 uploads every block, zeros included; it fails
# if this image is already registered with a snapshot that lacks some.
# Launches no instances; the AMI is tagged sal-ami:status=candidate; tests/ec2-smoke.sh records its
# result in sal-ami:smoke-test, and only promotion changes the status (principle 8).
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}
RELEASE=${2:?}
ARCH=${3:?}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH"
IMG="$OUT/image.raw"
MANIFEST="$OUT/manifest.json"
: "${AWS_REGION:?set AWS_REGION}"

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
  local size   # informational, so a failed lookup doesn't fail the publish
  size=$(aws ec2 describe-snapshots --snapshot-ids "$SNAP" --output json \
           --query 'Snapshots[0].FullSnapshotSizeInBytes') || size=null
  jq -n --arg image_id "$AMI" --arg snapshot_id "$SNAP" --arg name "$NAME" --arg region "$AWS_REGION" \
    --argjson snapshot_bytes "${size:-null}" \
    '{image_id: $image_id, snapshot_id: $snapshot_id, name: $name, region: $region,
      snapshot_bytes: $snapshot_bytes}' > "$OUT/ami.json"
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
    if [[ "${FULL_UPLOAD:-}" == 1 ]]; then
      stored=$(aws ec2 describe-snapshots --snapshot-ids "$SNAP" --output text \
                 --query 'Snapshots[0].FullSnapshotSizeInBytes')
      [[ "$stored" == "$(stat -c %s "$IMG")" ]] || die "FULL_UPLOAD=1, but $AMI's snapshot $SNAP stores \
$stored of $(stat -c %s "$IMG") bytes. Build a new image, or, if $AMI is an unused candidate, remove it \
(aws ec2 deregister-image --image-id $AMI; aws ec2 delete-snapshot --snapshot-id $SNAP) and publish again."
    fi
    write_ami_json
    exit 0
  fi
  echo "Removing $AMI ($STATE) from an earlier attempt"   # e.g. failed; its snapshot goes below
  aws ec2 deregister-image --image-id "$AMI"
fi

# Snapshots of this image (tag Name=$NAME, which includes the image hash) without an AMI are
# leftovers from an earlier attempt whose cleanup didn't finish. Remove them before uploading again.
own_snapshots() {
  aws ec2 describe-snapshots --owner-ids self --output text \
    --filters "Name=tag:Name,Values=$NAME" --query 'Snapshots[].SnapshotId'
}
for s in $(own_snapshots); do
  echo "Removing leftover snapshot $s from an earlier attempt"
  aws ec2 delete-snapshot --snapshot-id "$s" || echo "could not delete $s; continuing" >&2
done

SNAP="" AMI="" DONE=""
cleanup() {
  local rc=$?
  [[ -n "$DONE" ]] && return
  DONE=1                           # run once (EXIT fires again after a signal trap exits)
  set +e
  echo "publish failed or was interrupted (rc=$rc); removing what was created" >&2
  [[ -n "$AMI" ]] && aws ec2 deregister-image --image-id "$AMI" >&2
  # Interrupted before coldsnap printed the id: find the snapshot by its Name tag.
  [[ -n "$SNAP" ]] || SNAP=$(own_snapshots)
  for s in $SNAP; do aws ec2 delete-snapshot --snapshot-id "$s" >&2; done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

coldsnap_tags=()
for t in "${TAGS[@]}"; do coldsnap_tags+=(--tag "Key=${t%%=*},Value=${t#*=}"); done

# upload [coldsnap flags...]: sets SNAP. The volume size defaults to the image size (1 GiB); users
# grow it at launch.
upload() {
  echo "Uploading $IMG as an EBS snapshot ($AWS_REGION)${*:+ with $*}"
  SNAP=$(coldsnap upload --no-progress "$@" \
           --description "$DESC" "${coldsnap_tags[@]}" "$IMG")
  echo "Snapshot: $SNAP"
  # aws's waiter allows ~10 min; coldsnap's own --wait gives up after ~3.
  aws ec2 wait snapshot-completed --snapshot-ids "$SNAP"
}

# About half of the image is all-zero 512 KiB blocks (57% for noble amd64, 53% for resolute amd64,
# when this was written), so leave them out of the snapshot. Omitted blocks read as zeros on an
# unencrypted volume, but as random data on an encrypted one (the zeros on disk, decrypted),
# including a volume encrypted only when an unencrypted snapshot is launched or copied:
#   https://docs.aws.amazon.com/ebs/latest/userguide/data-protection.html (new volumes are "zeroed
#     or contain cryptographically pseudorandom data"; it doesn't say which applies when)
#   https://github.com/awslabs/coldsnap/issues/395, https://github.com/awslabs/coldsnap/pull/472
#     (maintainers; the latter tested it against EBS)
# So this needs proof that nothing in use is in an omitted block: tests/check-image.sh records the
# image's sha256 in the manifest (tests/check-sparse.py). And if EBS encrypted the snapshot, which
# the publish role can't ask about beforehand, don't rely on it: upload every block.
if [[ "${FULL_UPLOAD:-}" == 1 ]]; then
  upload
elif [[ $(jq -r '.sparse_proof // empty' "$MANIFEST") != "$SHA" ]]; then
  echo "tests/check-image.sh has not shown this image safe to upload without its zero blocks; uploading all of it"
  upload
else
  upload --omit-zero-blocks
  encrypted=$(aws ec2 describe-snapshots --snapshot-ids "$SNAP" --query 'Snapshots[0].Encrypted' --output text)
  if [[ "$encrypted" != False ]]; then
    echo "$SNAP is encrypted; replacing it with a full upload"
    aws ec2 delete-snapshot --snapshot-id "$SNAP"
    SNAP=""   # an interrupted second upload is found by its Name tag
    upload
  fi
fi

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
