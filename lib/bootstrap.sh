# Bootstrap steps. Sourced by build.sh; uses the distro config (MIRROR, PACKAGES, ...),
# DISTRO_DIR, MNT, ROOT_UUID, EFI_UUID.

# debootstrap the base system and write the static config files.
bootstrap_base() {
  debootstrap --variant="$BOOTSTRAP_VARIANT" --arch="$ARCH" "$RELEASE" "$MNT" "$MIRROR"

  mkdir -p "$MNT/etc/dpkg/dpkg.cfg.d"
  cp "$DISTRO_DIR/dpkg-nodoc.conf" "$MNT/etc/dpkg/dpkg.cfg.d/01-nodoc"
  distro_sources_list > "$MNT/etc/apt/sources.list"
  rm -f "$MNT/etc/apt/sources.list.d/"*.sources   # noble+ ships deb822 sources; we use sources.list

  cat > "$MNT/etc/fstab" <<EOT
UUID=$ROOT_UUID  /          ext4  defaults,noatime  0 1
UUID=$EFI_UUID   /boot/efi  vfat  umask=0077        0 2
EOT

  # Don't let packages start services inside the chroot.
  printf '#!/bin/sh\nexit 101\n' > "$MNT/usr/sbin/policy-rc.d"; chmod +x "$MNT/usr/sbin/policy-rc.d"
}

# Bind/tmpfs mounts the chroot needs. build.sh's cleanup trap unmounts them (umount -R).
bootstrap_mounts() {
  local d
  for d in dev dev/pts proc sys; do mount --bind "/$d" "$MNT/$d"; done
  mount -t tmpfs tmpfs "$MNT/run"
  # Keep apt downloads/indices off the (1 GiB) image while building.
  mount -t tmpfs tmpfs "$MNT/var/cache/apt"
  mount -t tmpfs tmpfs "$MNT/var/lib/apt/lists"
}

# Install PACKAGES, enable SERVICES, apply locale and SSH defaults.
bootstrap_packages() {
  export DEBIAN_FRONTEND=noninteractive LC_ALL=C
  chroot "$MNT" apt-get update -q
  chroot "$MNT" apt-get upgrade -y -q
  chroot "$MNT" apt-get install -y -q --no-install-recommends "${PACKAGES[@]}"
  chroot "$MNT" systemctl enable "${SERVICES[@]}"

  echo 'LANG=C.UTF-8' > "$MNT/etc/default/locale"

  # Key-only SSH. cloud-init's 50-cloud-init.conf (written when user-data sets ssh_pwauth)
  # sorts first and still overrides this.
  cat > "$MNT/etc/ssh/sshd_config.d/60-sal-ami.conf" <<EOT
PasswordAuthentication no
KbdInteractiveAuthentication no
EOT
}
