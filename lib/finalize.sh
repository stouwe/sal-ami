# Finalize steps. Sourced by build.sh; uses OUT, IMG, MNT, DISTRO, RELEASE, ARCH, ROOT_DIR, MIRROR, IMG_SIZE, ESP_SIZE,
# USED_BYTES and what lib/inputs.sh sets.

# DISTRO_VERSION, as package URLs have it: ubuntu-24.04
finalize_distro_version() {
  DISTRO_VERSION=$(sed -nE 's/^ID="?([^"]*)"?$/\1/p' "$MNT/usr/lib/os-release")-$(sed -nE 's/^VERSION_ID="?([^"]*)"?$/\1/p' "$MNT/usr/lib/os-release")
}

# Package manifest, then strip build leftovers and unmount the chroot mounts.
finalize_cleanup() {
  local d
  # Installed packages only (not ones left in config-files state).
  dpkg-query --root="$MNT" -Wf '${db:Status-Abbrev}\t${Installed-Size}\t${Package}\t${Version}\n' \
    | awk -F'\t' -v OFS='\t' '$1 ~ /^ii/ {print $2, $3, $4}' | sort -rn > "$OUT/packages.tsv"
  # For the SBOM, which finalize_manifest writes: it has the image's sha256.
  python3 "$ROOT_DIR/lib/sbom.py" list "$MNT" >> "$OUT/contents.tsv"
  finalize_distro_version
  # Their source packages and CVEs, for the release notes. Twice: apt's downloads are in the tmpfs mounted over
  # debootstrap's.
  rm -f "$OUT/sources.json"
  python3 "$ROOT_DIR/lib/sources.py" "$MNT" "$OUT/sources.json"

  # What the packages came from, by content: two builds with the same indexes had the same packages to choose from.
  if ! compgen -G "$MNT/var/lib/apt/lists/*_InRelease" >/dev/null; then
    echo "$BUILD_MIRROR has no InRelease files, only Release with Release.gpg. The build needs a mirror that has them." >&2; exit 1
  fi
  INDEXES=$(cd "$MNT/var/lib/apt/lists" && sha256sum ./*_InRelease)

  distro_sources_list > "$MNT/etc/apt/sources.list"   # the image uses the live mirror, not the snapshot
  umount "$MNT/var/cache/apt" "$MNT/var/lib/apt/lists"
  python3 "$ROOT_DIR/lib/sources.py" "$MNT" "$OUT/sources.json"
  # debootstrap's own downloads sit underneath the tmpfs mounts; keep only apt's partial/ dirs.
  find "$MNT/var/cache/apt" "$MNT/var/lib/apt/lists" -mindepth 1 -not -path '*/partial' -not -path '*/partial/*' \
       -not -path "$MNT/var/cache/apt/archives" -delete 2>/dev/null || true
  rm -rf "$MNT"/tmp/* "$MNT"/var/tmp/* \
         "$MNT"/etc/ssh/ssh_host_* "$MNT/usr/sbin/policy-rc.d" \
         "$MNT/etc/tmpfiles.d/static-nodes-permissions.conf" \
         "$MNT/etc/.resolv.conf.systemd-resolved.bak"   # the build host's resolv.conf
  # Package defaults ucf and dpkg put next to a config file we wrote first (/etc/default/grub).
  find "$MNT/etc" -type f \( -name '*.ucf-*' -o -name '*.dpkg-*' \) -delete
  find "$MNT/var/log" -type f -delete
  rm -f "$MNT"/var/cache/debconf/*-old "$MNT"/var/lib/dpkg/*-old   # backups from the last package run
  rm -f "$MNT/var/cache/ldconfig/aux-cache"   # has inode numbers and times; ldconfig makes a new one
  # debconf keeps the arguments of ucf's last question. One is the random name of a temporary file of GRUB's postinst.
  if [[ -f "$MNT/var/cache/debconf/config.dat" ]]; then
    sed -i -E 's|^( NEW = /tmp/grub)\.[A-Za-z0-9]{10}$|\1|' "$MNT/var/cache/debconf/config.dat"
  fi
  # nano has no Python.
  [[ ! -x "$MNT/usr/bin/python3" ]] || chroot "$MNT" python3 -I -B - "$SOURCE_DATE_EPOCH" < "$ROOT_DIR/lib/bytecode.py"
  # Record that /etc and /var are up to date with /usr. Without it the first boot redoes what the packages did during the
  # build: ldconfig and the journal's message catalog. Later package upgrades do that work themselves, with dpkg triggers.
  # The stamps hold the time of /usr, so that gets its final one first (disk_write).
  # Debian 12 has neither this program nor the units for those two.
  touch -d "@$SOURCE_DATE_EPOCH" "$MNT/usr"
  [[ ! -x "$MNT/usr/lib/systemd/systemd-update-done" ]] || chroot "$MNT" /usr/lib/systemd/systemd-update-done
  : > "$MNT/etc/machine-id"          # regenerated on first boot
  rm -f "$MNT/var/lib/dbus/machine-id"

  umount "$MNT/run"
  for d in dev/pts dev proc sys; do umount "$MNT/$d"; done
}

finalize_manifest() {
  IMG_SHA=$(sha256sum "$IMG" | cut -d' ' -f1)
  SOURCE_COMMIT=$(SUDO_UID=${SUDO_UID:-0} git -C "$ROOT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)
  BUILT_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  DISTRO=$DISTRO RELEASE=$RELEASE ARCH=$ARCH USED_BYTES=$USED_BYTES IMG_SHA=$IMG_SHA \
  SOURCE_COMMIT=$SOURCE_COMMIT BUILT_AT=$BUILT_AT SNAPSHOT="${SNAPSHOT:-}" GRUB_VERSION=$GRUB_VERSION BIOS_GRUB_VERSION=$BIOS_GRUB_VERSION \
  RELEASEVER="${RELEASEVER:-}" MIRROR=$MIRROR IMG_SIZE=$IMG_SIZE ESP_SIZE=$ESP_SIZE BUILD_ID=$BUILD_ID REPRODUCIBLE=$REPRODUCIBLE INDEXES=$INDEXES TOOLS=$(tool_versions) \
  python3 - "$OUT" <<'EOPY'
import json, os, sys
out = sys.argv[1]
e = os.environ
with open(f"{out}/packages.tsv") as f:
    pkgs = dict(l.rstrip("\n").split("\t")[1:3] for l in f if l.strip())
with open(f"{out}/sources.json") as f:
    sources = json.load(f)
os.remove(f.name)
with open(f"{out}/manifest.json", "w") as f:
    json.dump({
        "distro": e["DISTRO"], "release": e["RELEASE"], "arch": e["ARCH"],
        "image_bytes": os.path.getsize(f"{out}/image.raw"),
        "root_used_bytes": int(e["USED_BYTES"]),
        "package_count": len(pkgs),
        "packages": dict(sorted(pkgs.items())),
        "sources": sources,   # lib/sources.py
        "esp_grub_version": e["GRUB_VERSION"],   # nano's packages don't include it
        "bios_grub_version": e["BIOS_GRUB_VERSION"] or None,   # no image's packages do; none on arm64
        # The inputs, with the build files at source_commit: tests/reproduce.sh builds the image again from these.
        "snapshot": e.get("SNAPSHOT") or None,
        **({"releasever": e["RELEASEVER"]} if e["RELEASEVER"] else {}),   # Amazon Linux only; the snapshot is its repository's time
        "mirror": e["MIRROR"], "image_size": e["IMG_SIZE"], "esp_size": e["ESP_SIZE"],
        "build_id": e["BUILD_ID"],   # lib/inputs.sh; the ids on the disk follow from it
        "reproducible": e["REPRODUCIBLE"] == "true",   # the packages came from the snapshot, and the ids from the inputs
        # Suite -> sha256 of the InRelease file that apt used, or "repomd.xml" -> that of the file that dnf used.
        "indexes": {name.split("_dists_")[-1].removesuffix("_InRelease"): sha
                    for sha, name in (line.split(maxsplit=1) for line in e["INDEXES"].splitlines())},
        "tools": dict(line.split("=", 1) for line in e["TOOLS"].splitlines()),   # of the build host
        "image_sha256": e["IMG_SHA"],
        "source_commit": e["SOURCE_COMMIT"],
        "built_at": e["BUILT_AT"],
    }, f, indent=2)
    f.write("\n")
EOPY
  python3 "$ROOT_DIR/lib/sbom.py" write "$OUT/manifest.json" "$OUT/contents.tsv" "$DISTRO_VERSION" "$OUT/sbom.spdx.json"
  # Only what this build wrote: OUT_DIR may be a directory with other files in it.
  chown "${SUDO_UID:-0}:${SUDO_GID:-0}" "$OUT" "$OUT"/{mnt,image.raw,manifest.json,packages.tsv,sbom.spdx.json}
}
