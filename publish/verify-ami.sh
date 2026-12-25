#!/bin/bash
# Does the snapshot behind an AMI hold the bytes of the image its tags name? Reads the whole snapshot back through the EBS
# direct APIs and compares its sha256 with the AMI's tag sal-ami:image-sha256. Changes nothing in AWS.
# Usage: publish/verify-ami.sh <ami-id> [<sha256>]     <sha256>: of the build's manifest; the tag must equal that too
# Env:   AWS_REGION, TIME_LIMIT (default 300: seconds for reading the snapshot; it took 28 to 68)
# Needs: aws, jq, coldsnap, 1 GB in TMPDIR, and what publish/iam/smoke-test-policy.json allows. The AMI must be your own.
# Exit:  0  the snapshot holds exactly the image that the tag names
#        1  it doesn't: another sha256, no valid tag, or not exactly one block device with a snapshot
#        2  the check could not run: no permission, throttled, an API or network error, a missing tool, an encrypted
#           snapshot, an unreadable manifest. That says nothing about the image, so CI goes on with a warning.
# The publish job writes the snapshot, the tag and CI's copy of the manifest. So this finds accidents, not a compromised publish job.
# A snapshot is a whole number of GiB, so an image must be too (build.sh's default is 1 GiB): the rest would count as zeros.
set -euo pipefail

# Only mismatch() may end in 1. Anything else that goes wrong, foreseen or not, is a 2.
MISMATCH="" WORK=""
finish() {
  local rc=$?
  [[ -z "$WORK" ]] || rm -rf "$WORK" || true   # a failed cleanup must not become the exit status
  [[ $rc == 0 || -n "$MISMATCH" ]] || exit 2
}
trap finish EXIT
mismatch() { echo "MISMATCH: $*" >&2; MISMATCH=1; exit 1; }
die() { echo "Could not verify: $*" >&2; exit 2; }

AMI=${1:-}
[[ "$AMI" =~ ^ami-[0-9a-f]+$ ]] || die "not an AMI id: '$AMI' (usage: $0 <ami-id> [<sha256>])"
[[ $# -lt 2 || "$2" =~ ^[0-9a-f]{64}$ ]] || die "the sha256 of the manifest is not one: '$2'"
[[ -n "${AWS_REGION:-}" ]] || die "set AWS_REGION"
export AWS_PAGER=""
for tool in aws jq coldsnap; do command -v "$tool" >/dev/null || die "$tool is not installed"; done

# From EC2, not from a CI artifact: only the publish role can set this tag, when it registers the AMI.
image=$(timeout 30 aws ec2 describe-images --owners self --image-ids "$AMI" --output json) || die "cannot describe $AMI"
image=$(jq -ce '.Images | select(length == 1) | .[0]' <<<"$image") || die "EC2 does not list $AMI"
tag=$(jq -r '[.Tags[]? | select(.Key == "sal-ami:image-sha256") | .Value][0] // ""' <<<"$image")
devices=$(jq '.BlockDeviceMappings | length' <<<"$image")
snapshot=$(jq -r '.BlockDeviceMappings[0].Ebs.SnapshotId // ""' <<<"$image")
encrypted=$(jq -r '.BlockDeviceMappings[0].Ebs.Encrypted' <<<"$image")

[[ "$tag" =~ ^[0-9a-f]{64}$ ]] || mismatch "$AMI has no valid tag sal-ami:image-sha256: '$tag'"
[[ $# -lt 2 || "$tag" == "$2" ]] || mismatch "$AMI is tagged with image sha256 $tag, but the manifest has '$2'"
[[ "$devices" == 1 ]] || mismatch "$AMI has $devices block devices, not 1"
[[ -n "$snapshot" ]] || mismatch "the block device of $AMI is not an EBS snapshot"
# Omitted blocks need not read as zeros on an encrypted volume (publish/publish.sh), so this check would prove nothing.
[[ "$encrypted" == false ]] || die "$snapshot of $AMI is encrypted (Encrypted: $encrypted)"

# coldsnap checks each block against the checksum that EBS sends with it, tries a failed one again, and leaves a hole, so
# zeros, for each block the snapshot doesn't have. If any block is missing in the end, it fails.
WORK=$(mktemp -d) || die "cannot make a temporary directory"
start=$SECONDS
rc=0; timeout --kill-after=10 "${TIME_LIMIT:-300}" coldsnap download --no-progress "$snapshot" "$WORK/image.raw" || rc=$?
[[ $rc != 124 && $rc != 137 ]] || die "reading $snapshot took more than ${TIME_LIMIT:-300} seconds"
[[ $rc == 0 ]] || die "cannot read $snapshot"
stored=$(sha256sum <"$WORK/image.raw") || die "cannot read the downloaded image"   # not by name: sha256sum escapes some
stored=${stored%% *}

[[ "$stored" == "$tag" ]] || mismatch "$snapshot of $AMI has sha256 $stored, but the AMI is tagged $tag"
echo "Verified in $((SECONDS - start)) s: $snapshot of $AMI holds the image with sha256 $tag"
