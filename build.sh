#!/bin/bash
# Build a minimal raw disk image (GPT: ESP + ext4 root; GRUB for UEFI, on amd64 also for legacy BIOS).
# Usage: ./build.sh <distro> <release> <arch>     e.g. ./build.sh ubuntu noble amd64
# Output: out/<distro>-<release>-<arch>/{image.raw,manifest.json,packages.tsv}
# Env:    OUT_DIR (another output directory), SNAPSHOT, MIRROR, IMG_SIZE, ESP_SIZE
# With SNAPSHOT, the same inputs give the same image.raw, bit for bit (doc/building.md).
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}
RELEASE=${2:?}
ARCH=${3:?}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The variables the build reads (proxies: debootstrap and apt). sudo-rs ignores -E, so name them.
KEEP=(OUT_DIR SNAPSHOT MIRROR IMG_SIZE ESP_SIZE http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY)
[[ $EUID -eq 0 ]] || exec sudo --preserve-env="$(IFS=,; echo "${KEEP[*]}")" "$0" "$@"

# Nothing else of the caller's environment: it would reach the packages' install scripts, and so the image.
while read -r v; do
  [[ " ${KEEP[*]} PATH SUDO_UID SUDO_GID " == *" $v "* ]] || unset "$v" 2>/dev/null || true
done < <(compgen -e)
umask 022
export HOME=/root LC_ALL=C TZ=UTC

DISTRO_DIR="$ROOT_DIR/distros/$DISTRO"
[[ -f "$DISTRO_DIR/config.sh" ]] || { echo "unknown distro: $DISTRO" >&2; exit 1; }
# shellcheck source=/dev/null
source "$DISTRO_DIR/config.sh"
for f in inputs disk bootstrap nano bootloader finalize; do
  # shellcheck source=/dev/null
  source "$ROOT_DIR/lib/$f.sh"
done

IMG_SIZE=${IMG_SIZE:-1GiB}   # 1 GiB is the smallest EBS volume
ESP_SIZE=${ESP_SIZE:-16MiB}
OUT=$(realpath -m "${OUT_DIR:-$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH}")
IMG="$OUT/image.raw"
WORK="$OUT/work.raw"   # the scratch disk the build runs on (lib/disk.sh)
MNT="$OUT/mnt"
LOOP=""

cleanup() {
  set +e
  mountpoint -q "$MNT" && umount -R "$MNT"
  [[ -n "$LOOP" ]] && losetup -d "$LOOP"
  rm -f "$WORK" "$OUT/esp.img"
}
trap cleanup EXIT

mkdir -p "$OUT" "$MNT"
rm -f "$IMG" "$WORK"

inputs_set
inputs_check_tools

disk_create
bootstrap_base
bootstrap_mounts
bootloader_defaults
bootstrap_packages
bootloader_install
finalize_cleanup
disk_write
finalize_manifest

echo "Built $IMG (allocated: $(du -h "$IMG" | cut -f1))"
