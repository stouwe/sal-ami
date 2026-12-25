# What the nano images (distros/*-nano) have in common on top of their standard image. Sourced by build.sh; uses
# MNT, ROOT_DIR and the distro config's NANO_DIR and TEST_USER.

# nano_setup <full name of the login user>: call from distro_pre_install.
nano_setup() {
  local src="$ROOT_DIR/distros/ubuntu-nano/sal-init"   # one sal-init for all of them

  install -m 644 "$NANO_DIR/dpkg-nano.conf" "$MNT/etc/dpkg/dpkg.cfg.d/04-nano"
  bootstrap_apply_excludes   # again, for the packages debootstrap unpacked
  # Kernel packages recommend GRUB and initramfs-tools (Ubuntu) or AppArmor (Debian): without this, the first kernel
  # upgrade on an instance would bring them in, and on Ubuntu Python with them.
  echo 'APT::Install-Recommends "false";' > "$MNT/etc/apt/apt.conf.d/90-nano"

  install -D -m 755 "$src/sal-init" "$MNT/usr/lib/sal-init/sal-init"
  echo "$TEST_USER" > "$MNT/usr/lib/sal-init/login-user"
  install -D -m 644 -t "$MNT/usr/lib/systemd/system" "$src"/*.service
  install -D -m 644 -t "$MNT/etc/systemd/network" "$src/80-sal-ami.network"
  install -D -m 644 "$src/50-root.repart.conf" "$MNT/usr/lib/repart.d/50-root.conf"
  # Grow the filesystem too, on every boot. The unit has no [Install] section to enable it with.
  mkdir -p "$MNT/etc/systemd/system/multi-user.target.wants"
  ln -s /usr/lib/systemd/system/systemd-growfs-root.service "$MNT/etc/systemd/system/multi-user.target.wants/"

  # The login user, as cloud-init would create it: locked password, sudo without one. `adm` may read
  # the logs. cloud-init's other groups (cdrom, dip, lxd, ...) have no use here.
  chroot "$MNT" useradd --create-home --shell /bin/bash --comment "$1" --groups adm,sudo "$TEST_USER"
  install -d -m 750 "$MNT/etc/sudoers.d"
  echo "$TEST_USER ALL=(ALL) NOPASSWD:ALL" > "$MNT/etc/sudoers.d/90-sal-init"
  chmod 440 "$MNT/etc/sudoers.d/90-sal-init"
}
