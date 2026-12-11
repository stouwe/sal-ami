# Finalize steps. Sourced by build.sh; uses OUT, IMG, MNT, LOOP, DISTRO, RELEASE, ARCH, ROOT_DIR.
# Sets LOOP="" once the loop device is detached (so the cleanup trap skips it).

# Package manifest, then strip build leftovers and unmount the chroot mounts.
finalize_cleanup() {
  local d
  dpkg-query --root="$MNT" -Wf '${Installed-Size}\t${Package}\t${Version}\n' | sort -rn > "$OUT/packages.tsv"

  umount "$MNT/var/cache/apt" "$MNT/var/lib/apt/lists"
  # debootstrap's own downloads sit underneath the tmpfs mounts; keep only apt's partial/ dirs.
  find "$MNT/var/cache/apt" "$MNT/var/lib/apt/lists" -mindepth 1 -not -path '*/partial' -not -path '*/partial/*' \
       -not -path "$MNT/var/cache/apt/archives" -delete 2>/dev/null || true
  rm -rf "$MNT"/tmp/* "$MNT"/var/tmp/* \
         "$MNT"/etc/ssh/ssh_host_* "$MNT/usr/sbin/policy-rc.d"
  find "$MNT/var/log" -type f -delete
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
  PKG_COUNT=$(wc -l < "$OUT/packages.tsv")
  fstrim "$MNT"                      # punch holes so the backing file stays sparse
  umount "$MNT/boot/efi"
  umount "$MNT"
  losetup -d "$LOOP"; LOOP=""
  IMG_SHA=$(sha256sum "$IMG" | cut -d' ' -f1)
  cat > "$OUT/manifest.json" <<EOT
{
  "distro": "$DISTRO",
  "release": "$RELEASE",
  "arch": "$ARCH",
  "image_bytes": $(stat -c %s "$IMG"),
  "root_used_bytes": $USED_BYTES,
  "package_count": $PKG_COUNT,
  "image_sha256": "$IMG_SHA",
  "source_commit": "$(git -C "$ROOT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)",
  "built_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOT
  chown -R "${SUDO_UID:-0}:${SUDO_GID:-0}" "$OUT"
}
