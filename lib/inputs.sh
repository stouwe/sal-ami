# What decides the content of an image, and the ids made from it. Sourced by build.sh, tests/check-image.sh and
# tests/reproduce.sh; uses ROOT_DIR, DISTRO, RELEASE, ARCH, MIRROR, IMG_SIZE, ESP_SIZE and SNAPSHOT, for Amazon Linux also
# RELEASEVER, from which its SNAPSHOT follows (lib/dnf.sh), and BUILDER_VERSION.

# snapshot_time: SNAPSHOT (YYYYMMDDTHHMMSSZ) in seconds since 1970.
snapshot_time() {
  [[ $SNAPSHOT =~ ^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$ ]] ||
    { echo "SNAPSHOT is not <YYYYMMDDTHHMMSSZ>: $SNAPSHOT" >&2; return 1; }
  local m=("${BASH_REMATCH[@]}")
  date -u -d "${m[1]}-${m[2]}-${m[3]} ${m[4]}:${m[5]}:${m[6]}" +%s
}

# build_id: a UUID made from everything that decides the content of an image built from a snapshot. The files count,
# not the commit: a change of a test or a document gives the same image. Without Python's bytecode, which it writes next to a file
# that something imports.
build_id() {
  local files
  files=$(cd "$ROOT_DIR" && find build.sh lib distros -name __pycache__ -prune -o -type f ! -name '*.pyc' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) || return
  uuidgen --sha1 --namespace @url \
    --name "sal-ami $DISTRO $RELEASE $ARCH ${RELEASEVER:+$RELEASEVER }$SNAPSHOT $MIRROR $IMG_SIZE $ESP_SIZE $(sha256sum <<<"$files" | cut -d' ' -f1)"
}

# image_ids <build id>: sets every id that is on the disk.
image_ids() {
  local build_id=$1
  derived_id() { uuidgen --sha1 --namespace "$build_id" --name "$1"; }
  DISK_GUID=$(derived_id disk) ESP_PARTUUID=$(derived_id esp-partition) ROOT_PARTUUID=$(derived_id root-partition)
  BIOS_PARTUUID=$(derived_id bios-partition) ROOT_UUID=$(derived_id root) HASH_SEED=$(derived_id hash-seed)
  EFI_UUID=$(derived_id esp); EFI_UUID=${EFI_UUID^^}; EFI_UUID=${EFI_UUID:0:4}-${EFI_UUID:4:4}   # FAT has 32 bits for it
}

# inputs_set: the build's one point in time (SOURCE_DATE_EPOCH), BUILD_ID, REPRODUCIBLE (true or false) and the ids.
# Without SNAPSHOT the packages are whatever the mirror has at that moment, and an e2fsprogs before 1.47.1 leaves the time of
# the build in the filesystem. So nothing would tell two such images apart: their ids are random.
inputs_set() {
  local v
  if [[ -n "${SNAPSHOT:-}" ]]; then
    SOURCE_DATE_EPOCH=$(snapshot_time)
    [[ $SOURCE_DATE_EPOCH -le $(date +%s) ]] || { echo "SNAPSHOT is in the future: $SNAPSHOT" >&2; exit 1; }
    v=$(e2fsprogs_version)
    if [[ $v != unknown ]] && dpkg --compare-versions "$v" ge 1.47.1; then REPRODUCIBLE=true; else REPRODUCIBLE=false; fi
  else
    SOURCE_DATE_EPOCH=$(date +%s) REPRODUCIBLE=false
  fi
  if [[ $REPRODUCIBLE == true ]]; then BUILD_ID=$(build_id); else BUILD_ID=$(uuidgen --random); fi
  # Read by mke2fs, mtools, initramfs-tools, and the tools that write password dates. Python reads it too, and then
  # writes another kind of bytecode; lib/bytecode.py puts that right.
  export SOURCE_DATE_EPOCH
  image_ids "$BUILD_ID"
}

# tool_versions: "<package>=<version>" for the build host's tools that place the bytes in the image or choose packages: debootstrap,
# or for Amazon Linux the dnf of the builder.
tool_versions() {
  local p v tools=(e2fsprogs dosfstools mtools gdisk)
  [[ ${PACKAGE_FAMILY:-apt} == dnf ]] || tools+=(debootstrap)
  for p in "${tools[@]}"; do
    v=$(dpkg-query -W -f '${Version}' "$p" 2>/dev/null) || v=unknown
    echo "$p=$v"
  done
  [[ ${PACKAGE_FAMILY:-apt} != dnf ]] || echo "builder=$BUILDER_VERSION"
}

e2fsprogs_version() { tool_versions | sed -n 's/^e2fsprogs=//p'; }

# Only a warning: the second build is what tells whether an image can be repeated.
inputs_check_tools() {
  local v
  v=$(e2fsprogs_version)
  [[ -z ${SNAPSHOT:-} || $v == 1.47.2 || $v == 1.47.2[-+~]* ]] || echo "WARNING: this host has e2fsprogs $v. Other versions than 1.47.2 write another image from the same inputs (doc/building.md). Reproducible: $REPRODUCIBLE." >&2
}
