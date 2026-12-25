# Finalize steps. Sourced by build.sh; uses OUT, IMG, MNT, LOOP, DISTRO, RELEASE, ARCH, ROOT_DIR.
# Sets LOOP="" once the loop device is detached (so the cleanup trap skips it).

# Package manifest, then strip build leftovers and unmount the chroot mounts.
finalize_cleanup() {
  local d
  # Installed packages only (not ones left in config-files state).
  dpkg-query --root="$MNT" -Wf '${db:Status-Abbrev}\t${Installed-Size}\t${Package}\t${Version}\n' \
    | awk -F'\t' -v OFS='\t' '$1 ~ /^ii/ {print $2, $3, $4}' | sort -rn > "$OUT/packages.tsv"
  # Their source packages and CVEs, for the release notes. Twice: apt's downloads are in the tmpfs mounted over
  # debootstrap's.
  rm -f "$OUT/sources.json"
  python3 "$ROOT_DIR/lib/sources.py" "$MNT" "$OUT/sources.json"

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
  # Record that /etc and /var are up to date with /usr. Without it the first boot redoes what the packages did during the
  # build: ldconfig and the journal's message catalog. Later package upgrades do that work themselves, with dpkg triggers.
  # Debian 12 has neither this program nor the units for those two.
  [[ ! -x "$MNT/usr/lib/systemd/systemd-update-done" ]] || chroot "$MNT" /usr/lib/systemd/systemd-update-done
  : > "$MNT/etc/machine-id"          # regenerated on first boot
  rm -f "$MNT/var/lib/dbus/machine-id"

  umount "$MNT/run"
  for d in dev/pts dev proc sys; do umount "$MNT/$d"; done
}

# Measure, trim, detach the loop device and write manifest.json.
finalize_manifest() {
  df -h "$MNT" | tail -1
  USED_BYTES=$(( $(stat -f -c '%b - %f' "$MNT") ))
  USED_BYTES=$(( USED_BYTES * $(stat -f -c %S "$MNT") ))
  fstrim "$MNT"                      # punch holes so the backing file stays sparse
  umount "$MNT/boot/efi"
  umount "$MNT"
  losetup -d "$LOOP"; LOOP=""
  IMG_SHA=$(sha256sum "$IMG" | cut -d' ' -f1)
  SOURCE_COMMIT=$(git -C "$ROOT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)
  BUILT_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  DISTRO=$DISTRO RELEASE=$RELEASE ARCH=$ARCH USED_BYTES=$USED_BYTES IMG_SHA=$IMG_SHA \
  SOURCE_COMMIT=$SOURCE_COMMIT BUILT_AT=$BUILT_AT SNAPSHOT="${SNAPSHOT:-}" GRUB_VERSION=$GRUB_VERSION BIOS_GRUB_VERSION=$BIOS_GRUB_VERSION \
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
        "snapshot": e.get("SNAPSHOT") or None,
        "image_sha256": e["IMG_SHA"],
        "source_commit": e["SOURCE_COMMIT"],
        "built_at": e["BUILT_AT"],
    }, f, indent=2)
    f.write("\n")
EOPY
  # Only what this build wrote: OUT_DIR may be a directory with other files in it.
  chown "${SUDO_UID:-0}:${SUDO_GID:-0}" "$OUT" "$OUT"/{mnt,image.raw,manifest.json,packages.tsv}
}
