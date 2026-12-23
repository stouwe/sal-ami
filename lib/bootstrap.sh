# Bootstrap steps. Sourced by build.sh; uses the distro config (MIRROR, PACKAGES, ...),
# DISTRO_DIR, MNT, ROOT_UUID, EFI_UUID.

# debootstrap the base system and write the static config files.
bootstrap_base() {
  # --force-check-gpg: without the distro's keyring on the build host, debootstrap would otherwise only warn
  # and unpack whatever the mirror sends, over plain http, including the keys apt trusts from then on.
  # WGETRC: debootstrap itself doesn't retry a failed download, only a corrupt one.
  WGETRC="$ROOT_DIR/lib/debootstrap.wgetrc" debootstrap --force-check-gpg --variant="$BOOTSTRAP_VARIANT" "${BOOTSTRAP_EXTRA[@]}" --arch="$ARCH" "$RELEASE" "$MNT" "$BUILD_MIRROR"

  mkdir -p "$MNT/etc/dpkg/dpkg.cfg.d"
  local n=0 c
  for c in nodoc unused-data kernel-modules; do   # dpkg-<name>.conf, those the distro has; the order matters to dpkg
    n=$((n + 1))
    if [[ -f "$DISTRO_DIR/dpkg-$c.conf" ]]; then cp "$DISTRO_DIR/dpkg-$c.conf" "$MNT/etc/dpkg/dpkg.cfg.d/0$n-$c"; fi
  done
  bootstrap_apply_excludes
  distro_sources_list "$BUILD_MIRROR" > "$MNT/etc/apt/sources.list"   # finalize_cleanup switches to the live mirror
  rm -f "$MNT/etc/apt/sources.list.d/"*.sources   # noble+ ships deb822 sources; we use sources.list

  # debootstrap copies the build host's name into /etc/hostname (and some versions into /etc/hosts).
  # Principle 7: nothing from the build host. "localhost" is the neutral value systemd treats as
  # "unset"; cloud-init sets the real hostname from EC2 metadata on first boot.
  echo localhost > "$MNT/etc/hostname"
  cat > "$MNT/etc/hosts" <<EOT
127.0.0.1 localhost

# The following lines are desirable for IPv6 capable hosts
::1 ip6-localhost ip6-loopback
fe00::0 ip6-localnet
ff00::0 ip6-mcastprefix
ff02::1 ip6-allnodes
ff02::2 ip6-allrouters
EOT

  cat > "$MNT/etc/fstab" <<EOT
UUID=$ROOT_UUID  /          ext4  defaults,noatime  0 1
UUID=$EFI_UUID   /boot/efi  vfat  umask=0077        0 2
EOT

  # Don't let packages start services inside the chroot.
  printf '#!/bin/sh\nexit 101\n' > "$MNT/usr/sbin/policy-rc.d"; chmod +x "$MNT/usr/sbin/policy-rc.d"
  # udev's postinst sets the group of /dev/kvm and others to the image's gids, and /dev is the build
  # host's: that can lock the host's own users out of KVM. Masked until finalize_cleanup.
  mkdir -p "$MNT/etc/tmpfiles.d"; ln -s /dev/null "$MNT/etc/tmpfiles.d/static-nodes-permissions.conf"
}

# debootstrap unpacked the base packages before the dpkg excludes were in place: delete what dpkg would not
# have unpacked, so those packages look as they will after their first upgrade. Same rules as dpkg's
# filter_should_skip(): the last matching line decides, but an excluded symlink or directory stays if its path
# starts with the part of any path-include before its first wildcard. Directories go only when empty.
bootstrap_apply_excludes() {
  python3 - "$MNT" <<'EOPY'
import fnmatch, glob, os, re, sys
root = sys.argv[1]
rules = [line.strip().split("=", 1) for conf in sorted(glob.glob(f"{root}/etc/dpkg/dpkg.cfg.d/*"))
         for line in open(conf) if line.startswith(("path-exclude=", "path-include="))]
prefixes = tuple(re.split(r"[*?[\\]", pattern)[0].rstrip("/") for kind, pattern in rules if kind == "path-include")

def skipped(path):
    name = path[len(root):]
    last = [kind for kind, pattern in rules if fnmatch.fnmatchcase(name, pattern)][-1:]
    if last != ["path-exclude"]:
        return False
    return not ((os.path.islink(path) or os.path.isdir(path)) and name.startswith(prefixes))

for d, dirs, files in os.walk(root, topdown=False):   # bottom-up: a directory after its contents
    for path in (os.path.join(d, name) for name in files + dirs):
        if skipped(path):
            if os.path.isdir(path) and not os.path.islink(path):
                if not os.listdir(path):
                    os.rmdir(path)
            else:
                os.unlink(path)
EOPY
  # The man section directories must exist: update-alternatives fails when a man page link has no directory to
  # go in, and with it the install of e.g. Java, whose pages are outside /usr/share/man. dpkg doesn't create
  # them for a package because they are excluded. It and maintainer scripts (postgresql-common) do remove them
  # once empty, so each holds a file.
  local s
  for s in {1..8}; do
    mkdir -p "$MNT/usr/share/man/man$s"; touch "$MNT/usr/share/man/man$s/.keep"
  done
  # dpkg can't leave out the directories of excluded kernel modules (see dpkg-kernel-modules.conf).
  # Runs after each kernel or modules package is installed.
  [[ -f "$DISTRO_DIR/dpkg-kernel-modules.conf" ]] || return 0
  mkdir -p "$MNT/etc/kernel/postinst.d"
  cat > "$MNT/etc/kernel/postinst.d/sal-ami-empty-dirs" <<'EOT'
#!/bin/sh
# Remove the directories /etc/dpkg/dpkg.cfg.d/03-kernel-modules left empty. $1: kernel version
# Never fails: that would stop the kernel's installation before update-grub.
[ -d "/lib/modules/$1/kernel" ] || exit 0
find "/lib/modules/$1/kernel" -type d -empty -delete || true
EOT
  chmod +x "$MNT/etc/kernel/postinst.d/sal-ami-empty-dirs"
}

# Bind/tmpfs mounts the chroot needs. build.sh's cleanup trap unmounts them (umount -R).
bootstrap_mounts() {
  local d
  # rslave: mounts made under these binds must not propagate back to the host (or into a
  # concurrent build's chroot) through the host's shared /dev peer group.
  for d in dev dev/pts proc sys; do mount --bind "/$d" "$MNT/$d"; mount --make-rslave "$MNT/$d"; done
  mount -t tmpfs tmpfs "$MNT/run"
  # Keep apt downloads/indices off the (1 GiB) image while building.
  mount -t tmpfs tmpfs "$MNT/var/cache/apt"
  mount -t tmpfs tmpfs "$MNT/var/lib/apt/lists"
}

# Run the optional distro_pre_install hook, install PACKAGES, enable SERVICES, apply locale and SSH defaults.
bootstrap_packages() {
  export DEBIAN_FRONTEND=noninteractive LC_ALL=C
  # 8 retries, with pauses of 1, 2, 4, ... 30 s: rides out about 2 minutes of mirror trouble (default: 3, 7 s).
  # Error-Mode: by default "update" succeeds without the indexes it couldn't fetch, and the image would then
  # silently miss e.g. the security updates.
  local apt=(chroot "$MNT" apt-get -q -o Acquire::Retries=8)
  "${apt[@]}" update -o APT::Update::Error-Mode=any
  "${apt[@]}" upgrade -y
  declare -F distro_pre_install >/dev/null && distro_pre_install
  "${apt[@]}" install -y --no-install-recommends "${PACKAGES[@]}"
  chroot "$MNT" systemctl enable "${SERVICES[@]}"

  echo 'LANG=C.UTF-8' > "$MNT/etc/default/locale"

  # Key-only SSH. cloud-init's 50-cloud-init.conf (written when user-data sets ssh_pwauth)
  # sorts first and still overrides this.
  cat > "$MNT/etc/ssh/sshd_config.d/60-sal-ami.conf" <<EOT
PasswordAuthentication no
KbdInteractiveAuthentication no
EOT

  # Time from the Amazon Time Sync Service: link-local, so it works on every EC2 instance, including
  # private subnets without internet access (the distros' default servers need outbound UDP 123).
  # FallbackNTP, not NTP: any server configured elsewhere (an NTP= drop-in such as cloud-init's ntp
  # module writes, or DHCP via networkd) replaces it instead of being listed after it.
  mkdir -p "$MNT/etc/systemd/timesyncd.conf.d"
  cat > "$MNT/etc/systemd/timesyncd.conf.d/60-sal-ami.conf" <<EOT
[Time]
FallbackNTP=169.254.169.123
EOT
}
