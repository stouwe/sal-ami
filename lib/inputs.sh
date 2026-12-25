# What decides the content of an image, and the ids made from it. Sourced by build.sh, tests/check-image.sh and
# tests/reproduce.sh; uses ROOT_DIR, DISTRO, RELEASE, ARCH, MIRROR, IMG_SIZE, ESP_SIZE and SNAPSHOT.

# snapshot_time: SNAPSHOT (YYYYMMDDTHHMMSSZ) in seconds since 1970.
snapshot_time() {
  [[ $SNAPSHOT =~ ^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$ ]] ||
    { echo "SNAPSHOT is not <YYYYMMDDTHHMMSSZ>: $SNAPSHOT" >&2; return 1; }
  local m=("${BASH_REMATCH[@]}")
  date -u -d "${m[1]}-${m[2]}-${m[3]} ${m[4]}:${m[5]}:${m[6]}" +%s
}

# build_id: a UUID made from everything that decides the content of an image built from a snapshot. The files count,
# not the commit: a change of a test or a document gives the same image.
build_id() {
  local files
  files=$(cd "$ROOT_DIR" && find build.sh lib distros -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) || return
  uuidgen --sha1 --namespace @url \
    --name "sal-ami $DISTRO $RELEASE $ARCH $SNAPSHOT $MIRROR $IMG_SIZE $ESP_SIZE $(sha256sum <<<"$files" | cut -d' ' -f1)"
}

# image_ids <build id>: sets every id that is on the disk.
image_ids() {
  local build_id=$1
  id() { uuidgen --sha1 --namespace "$build_id" --name "$1"; }
  DISK_GUID=$(id disk) ESP_PARTUUID=$(id esp-partition) ROOT_PARTUUID=$(id root-partition) BIOS_PARTUUID=$(id bios-partition)
  ROOT_UUID=$(id root) HASH_SEED=$(id hash-seed)
  EFI_UUID=$(id esp); EFI_UUID=${EFI_UUID^^}; EFI_UUID=${EFI_UUID:0:4}-${EFI_UUID:4:4}   # FAT has 32 bits for it
}

# inputs_set: the build's one point in time (SOURCE_DATE_EPOCH), BUILD_ID, REPRODUCIBLE (true or false) and the ids.
# Without SNAPSHOT the packages are whatever the mirror has at that moment, so nothing would tell two such images apart:
# their ids are random.
inputs_set() {
  if [[ -n "${SNAPSHOT:-}" ]]; then
    SOURCE_DATE_EPOCH=$(snapshot_time)
    [[ $SOURCE_DATE_EPOCH -le $(date +%s) ]] || { echo "SNAPSHOT is in the future: $SNAPSHOT" >&2; exit 1; }
    BUILD_ID=$(build_id) REPRODUCIBLE=true
  else
    SOURCE_DATE_EPOCH=$(date +%s) BUILD_ID=$(uuidgen --random) REPRODUCIBLE=false
  fi
  # Read by mke2fs, mtools, initramfs-tools, and the tools that write password dates.
  export SOURCE_DATE_EPOCH
  image_ids "$BUILD_ID"
}

# tool_versions: "<package>=<version>" for the build host's tools that place the bytes in the image or choose packages.
tool_versions() {
  local p v
  for p in e2fsprogs dosfstools mtools gdisk debootstrap; do
    v=$(dpkg-query -W -f '${Version}' "$p" 2>/dev/null) || v=unknown
    echo "$p=$v"
  done
}

# Only a warning: the second build is what tells whether an image can be repeated.
inputs_check_tools() {
  local v
  v=$(tool_versions | sed -n 's/^e2fsprogs=//p')
  [[ $REPRODUCIBLE == false || $v == 1.47.2 || $v == 1.47.2[-+~]* ]] ||
    echo "WARNING: this host has e2fsprogs $v. Other versions than 1.47.2 write another image from the same inputs (doc/building.md)." >&2
}
