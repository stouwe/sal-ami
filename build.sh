#!/bin/bash
# Build a minimal raw disk image (GPT: ESP + ext4 root; GRUB for UEFI, on amd64 also for legacy BIOS).
# Usage: ./build.sh <distro> <release> <arch>     e.g. ./build.sh ubuntu noble amd64
# Output: out/<distro>-<release>-<arch>/{image.raw,manifest.json,packages.tsv,sbom.spdx.json}
# Env:    OUT_DIR (another output directory), SNAPSHOT, MIRROR, IMG_SIZE, ESP_SIZE,
#         RELEASEVER (Amazon Linux, instead of SNAPSHOT: its release version, default the newest)
# With SNAPSHOT or RELEASEVER, the same inputs give the same image.raw and sbom.spdx.json, bit for bit (doc/building.md).
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}
RELEASE=${2:?}
ARCH=${3:?}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The variables the build reads (proxies: debootstrap, apt, curl and dnf). sudo-rs ignores -E, so name them.
KEEP=(OUT_DIR SNAPSHOT RELEASEVER MIRROR IMG_SIZE ESP_SIZE http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY)
[[ $EUID -eq 0 ]] || exec sudo --preserve-env="$(IFS=,; echo "${KEEP[*]}")" "$0" "$@"

# The caller's environment would reach the packages' install scripts, and so the image. Of it only the proxy settings stay
# exported. The fixed PATH also makes the tools those of the distro's packages, whose versions the manifest records.
export -n DISTRO RELEASE ARCH ROOT_DIR KEEP   # set above: a caller that exports one of these names must not unset it here
while read -r v; do
  if [[ " ${KEEP[*]} SUDO_UID SUDO_GID " != *" $v "* ]]; then unset "$v" 2>/dev/null || true
  elif [[ ${v,,} != *_proxy ]]; then export -n "${v?}"; fi
done < <(compgen -e)
umask 022
export PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LC_ALL=C TZ=UTC

DISTRO_DIR="$ROOT_DIR/distros/$DISTRO"
[[ -f "$DISTRO_DIR/config.sh" ]] || { echo "unknown distro: $DISTRO" >&2; exit 1; }
# shellcheck source=/dev/null
source "$DISTRO_DIR/config.sh"
for f in inputs disk bootstrap nano bootloader finalize dnf; do
  # shellcheck source=/dev/null
  source "$ROOT_DIR/lib/$f.sh"
done

IMG_SIZE=${IMG_SIZE:-1GiB}   # 1 GiB is the smallest EBS volume
ESP_SIZE=${ESP_SIZE:-16MiB}
OUT=$(realpath -m "${OUT_DIR:-$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH}")
IMG="$OUT/image.raw"
WORK="$OUT/work.raw"   # the scratch disk the build runs on (lib/disk.sh)
MNT="$OUT/mnt"
BUILDER="$OUT/builder"   # lib/dnf.sh
LOOP=""

cleanup() {
  local p i
  set +e
  trap '' TERM INT HUP
  [[ ${PACKAGE_FAMILY:-apt} != dnf ]] || dnf_remove_builder   # first: it has a mount of $MNT
  # After an interrupted build something may still run in the chroot (apt starts dpkg in a session of its own) and keep
  # the mounts busy.
  for i in {1..20}; do
    mountpoint -q "$MNT" || break
    for p in /proc/[0-9]*; do
      [[ $(readlink "$p/root" 2>/dev/null) != "$MNT" ]] || kill -KILL "${p#/proc/}" 2>/dev/null
    done
    if umount -R "$MNT" 2>/dev/null; then break; fi
    [[ $i != 20 ]] || umount -R "$MNT"   # for its message
    sleep 0.5
  done
  [[ -n "$LOOP" ]] && losetup -d "$LOOP"
  rm -f "$WORK" "$OUT/esp.img" "$OUT/contents.tsv"
}
trap cleanup EXIT
# Without this a second signal, such as the one timeout(1) sends to the whole process group after the first, ends bash before
# or during the cleanup. Bash runs it when the command it waits for has ended.
trap "trap '' TERM INT HUP; exit 143" TERM INT HUP

mkdir -p "$OUT" "$MNT"
rm -f "$IMG" "$WORK" "$OUT/contents.tsv"

if [[ ${PACKAGE_FAMILY:-apt} == dnf ]]; then dnf_inputs; else RELEASEVER=''; fi
inputs_set
inputs_check_tools

disk_create
if [[ ${PACKAGE_FAMILY:-apt} == dnf ]]; then
  dnf_builder
  dnf_mounts
  dnf_base
  dnf_packages
  dnf_config
  dnf_bootloader
  dnf_cleanup
else
  bootstrap_base
  bootstrap_mounts
  bootloader_defaults
  bootstrap_packages
  bootloader_install
  finalize_cleanup
fi
disk_write
finalize_manifest

echo "Built $IMG (allocated: $(du -h "$IMG" | cut -f1))"
