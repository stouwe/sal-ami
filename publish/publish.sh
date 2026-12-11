#!/bin/bash
# Upload a built raw image as an EBS snapshot (coldsnap) and register it as a private AMI.
# Usage: publish/publish.sh <distro> <release> <arch>     e.g. publish/publish.sh ubuntu noble amd64
# Input:  out/<distro>-<release>-<arch>/{image.raw,manifest.json}   (from build.sh)
# Output: out/<distro>-<release>-<arch>/ami.json
# Needs AWS credentials and AWS_REGION. Launches no instances; the AMI is tagged
# sal-ami:status=candidate until an EC2 smoke test has passed (principle 8).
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

# Deterministic, sortable name: one AMI per build (AMI names can't contain ':').
NAME="sal-ami-$DISTRO-$RELEASE-$ARCH-$(date -u -d "$BUILT_AT" +%Y%m%d-%H%M%S)"
DESC="sal-ami $DISTRO $RELEASE $ARCH, commit ${COMMIT:0:12}"
TAGS=(
  "Name=$NAME"
  "sal-ami:distro=$DISTRO"
  "sal-ami:release=$RELEASE"
  "sal-ami:arch=$ARCH"
  "sal-ami:source-commit=$COMMIT"
  "sal-ami:image-sha256=$SHA"
  "sal-ami:status=candidate"
)

SNAP="" AMI=""
cleanup() {
  local rc=$?
  [[ $rc -eq 0 ]] && return
  set +e
  echo "publish failed (rc=$rc); removing what was created" >&2
  [[ -n "$AMI" ]] && aws ec2 deregister-image --image-id "$AMI" >&2
  [[ -n "$SNAP" ]] && aws ec2 delete-snapshot --snapshot-id "$SNAP" >&2
}
trap cleanup EXIT

coldsnap_tags=()
for t in "${TAGS[@]}"; do coldsnap_tags+=(--tag "Key=${t%%=*},Value=${t#*=}"); done

echo "Uploading $IMG as an EBS snapshot ($AWS_REGION)"
# coldsnap prints the snapshot id before waiting, so cleanup can delete it if the wait fails.
# The volume size defaults to the image size (1 GiB); users grow it at launch.
SNAP=$(coldsnap upload --no-progress --wait --omit-zero-blocks \
         --description "$DESC" "${coldsnap_tags[@]}" "$IMG")
echo "Snapshot: $SNAP"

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

jq -n --arg image_id "$AMI" --arg snapshot_id "$SNAP" --arg name "$NAME" --arg region "$AWS_REGION" \
  '{image_id: $image_id, snapshot_id: $snapshot_id, name: $name, region: $region}' > "$OUT/ami.json"
cat "$OUT/ami.json"
