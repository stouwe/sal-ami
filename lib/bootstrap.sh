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
    if [[ -f "$DISTRO_DIR/dpkg-$c.conf" ]]; then install -m 644 "$DISTRO_DIR/dpkg-$c.conf" "$MNT/etc/dpkg/dpkg.cfg.d/0$n-$c"; fi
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
# Leaves alone whatever is mounted below $MNT, such as the build host's /dev.
bootstrap_apply_excludes() {
  python3 - "$MNT" <<'EOPY'
import fnmatch, glob, os, re, sys
root = os.path.realpath(sys.argv[1])
# Field 5 is the mount point, with spaces and the like as \ooo.
mounts = {re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), line.split()[4]) for line in open("/proc/self/mountinfo")}
rules = [line.strip().split("=", 1) for conf in sorted(glob.glob(f"{root}/etc/dpkg/dpkg.cfg.d/*"))
         for line in open(conf) if line.startswith(("path-exclude=", "path-include="))]
prefixes = tuple(re.split(r"[*?[\\]", pattern)[0].rstrip("/") for kind, pattern in rules if kind == "path-include")

def skipped(path):
    name = path[len(root):]
    last = [kind for kind, pattern in rules if fnmatch.fnmatchcase(name, pattern)][-1:]
    if last != ["path-exclude"]:
        return False
    return not ((os.path.islink(path) or os.path.isdir(path)) and name.startswith(prefixes))

def clean(directory):
    for path in [entry.path for entry in os.scandir(directory)]:
        if path in mounts:
            continue
        is_dir = os.path.isdir(path) and not os.path.islink(path)
        if is_dir:
            clean(path)   # first: a directory after its contents
        if skipped(path):
            if not is_dir:
                os.unlink(path)
            elif not os.listdir(path):
                os.rmdir(path)

clean(root)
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

# install_stand_in <package> <provides> <description>: an empty package that satisfies a dependency on something the
# image leaves out, now and in later upgrades. apt doesn't pull in the real one while this is installed.
install_stand_in() {
  local pkg="$MNT/tmp/$1"
  mkdir -p "$pkg/DEBIAN"
  cat > "$pkg/DEBIAN/control" <<EOC
Package: $1
Version: 1
Architecture: all
Maintainer: sal-ami
Provides: $2
Description: $3
EOC
  dpkg-deb --root-owner-group -b "$pkg" "$pkg.deb" >/dev/null
  chroot "$MNT" dpkg -i "/tmp/$1.deb"
  rm -rf "$pkg" "$pkg.deb"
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
  # EC2 serves this address in IPv6-only subnets too (measured, doc/ipv6-only.md).
  mkdir -p "$MNT/etc/systemd/timesyncd.conf.d"
  cat > "$MNT/etc/systemd/timesyncd.conf.d/60-sal-ami.conf" <<EOT
[Time]
FallbackNTP=169.254.169.123
EOT
  bootstrap_boot_time
  bootstrap_upgrade_space
}

# Waits at boot that have no use on EC2 (doc/boot-time.md has the measurements).
bootstrap_boot_time() {
  # Duplicate address detection: the kernel asks the network whether someone else has the interface's IPv6 address
  # before using it. That takes 1 to 2 s on every boot, and systemd-networkd reports the network as up only afterwards.
  # cloud-init, and with it SSH, waits for that; on nano the user-data script does. In a VPC it can't find anything:
  # AWS assigns the addresses, and an instance's neighbours don't see its packets. The pattern has the names udev gives to
  # network cards on PCI, as EC2's all are: ens5, enp39s0, enP1p2s0. Not "en*": the VPC CNI of Kubernetes calls the
  # interfaces of its pods eni<something>. Those, bridges and containers keep the kernel's default.
  mkdir -p "$MNT/etc/sysctl.d"
  cat > "$MNT/etc/sysctl.d/60-sal-ami.conf" <<'EOT'
# sal-ami: use IPv6 addresses of EC2's network interfaces at once, without duplicate address detection.
net.ipv6.conf.en[spP]*.accept_dad = 0
EOT

  # ec2-instance-connect publishes the instance's SSH host keys at every boot, for clients that check them. It
  # sends them to an address that has IPv4 only, so without IPv4 access to the internet it gives up after 5 s. The
  # end of the boot, and cloud-init's last stage with the user-data scripts, waited for that. With "exec" the
  # unit counts as started once the script runs. Nothing else depends on it.
  local unit=ec2-instance-connect-harvest-hostkeys.service
  if [[ -f "$MNT/usr/lib/systemd/system/$unit" ]]; then
    mkdir -p "$MNT/etc/systemd/system/$unit.d"
    cat > "$MNT/etc/systemd/system/$unit.d/60-sal-ami.conf" <<'EOT'
# sal-ami: publish the host keys in the background, don't hold up the boot.
[Service]
Type=exec
EOT
  fi

  # cloud-init configures network interfaces that are attached while the instance runs: a udev rule reports every new one
  # through this socket. At boot udev also announces the interfaces that are already there, and cloud-init means to miss
  # those, because the socket isn't open yet. In a fast boot it is: then cloud-init "adds" the primary interface again,
  # and runs "netplan apply" every 5 s for half a minute. So open it only when udev has handled those events. (-: a
  # timeout is no reason to do without the socket.) Debian 12's cloud-init only has the rule if user-data asks for it.
  if [[ -f "$MNT/usr/lib/systemd/system/cloud-init-hotplugd.socket" ]]; then
    mkdir -p "$MNT/etc/systemd/system/cloud-init-hotplugd.socket.d"
    cat > "$MNT/etc/systemd/system/cloud-init-hotplugd.socket.d/60-sal-ami.conf" <<'EOT'
# sal-ami: first let udev finish with the interfaces that were there at boot. They are not new.
[Socket]
ExecStartPre=-/usr/bin/udevadm settle --timeout=30
EOT
  fi
}

# Settings that let an instance on a 1 GiB volume take kernel upgrades for as long as it runs, for someone who
# only ever runs apt-get update and dist-upgrade. doc/upgrade-test.md has the measurements; the numbers here
# are for Ubuntu 26.04 on amd64. At the end, so the build's own apt runs don't use them.
bootstrap_upgrade_space() {
  cat > "$MNT/etc/apt/apt.conf.d/60sal-ami" <<'EOT'
// sal-ami: apt settings for a 1 GiB root volume. Delete this file for apt's defaults.

// Keep the package indexes compressed with gzip: 39 MiB instead of 160. (lz4, apt's own choice: 63.)
Acquire::GzipIndexes "true";
Acquire::IndexTargets::deb::Packages::KeepCompressedAs "gz";
Acquire::IndexTargets::deb::Translations::KeepCompressedAs "gz";
// Don't keep apt's binary caches of those indexes: 111 MiB. apt builds them in memory for each command
// instead. With the line above that makes "apt-get install" of a small package take 6 seconds instead of 2 on
// one vCPU, and needs less memory, not more.
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";

// Delete downloaded packages once they are installed, as "apt" does and apt-get doesn't: 190 MiB for an
// upgrade with a new kernel. A reinstall downloads them again.
APT::Keep-Downloaded-Packages "false";
// That leaves what an interrupted upgrade, or "apt-get install -d", downloaded. Delete it at the next "update".
// "clean" skips itself while another apt is downloading: it needs the same lock.
APT::Update::Pre-Invoke { "apt-get clean 2>/dev/null || true"; };

// Remove old kernels, as "apt full-upgrade" does and apt-get doesn't: 110 MiB each. Without this, every kernel
// upgrade adds one until the disk is full. It removes only kernels that "apt-get autoremove" would: never the
// running or the newest one, and two are always kept. So there can be three right after an upgrade.
// The cost: it applies to every apt-get command that changes packages. The next one after such an upgrade, with or
// without a reboot in between, brings it down to two, even "apt-get upgrade", which otherwise never removes
// anything. And because of that removal "apt-get install <package>" asks for confirmation (scripts need -y), and
// fails with --no-remove.
APT::Get::AutomaticRemove::Kernels "true";
EOT

  # An upgrade's downloads stay on the disk until all of it is done, while the initrd of the new kernel still has to
  # be built. Most of them are the kernel's own packages (170 of 190 MiB), which dpkg has unpacked by then.
  mkdir -p "$MNT/etc/kernel/postinst.d"
  cat > "$MNT/etc/kernel/postinst.d/00-sal-ami-downloads" <<'EOT'
#!/bin/sh
# Delete the downloaded packages of this kernel, once they are unpacked, before its initrd is built.
[ "$(apt-config shell KEEP APT::Keep-Downloaded-Packages/b)" = "KEEP='false'" ] || exit 0
for deb in /var/cache/apt/archives/linux-*-"$1"_*.deb; do
  pkg=$(basename "$deb"); pkg=${pkg%%_*}
  case $(dpkg-query -Wf '${db:Status-Status}' "$pkg" 2>/dev/null) in
    unpacked | half-configured | triggers-* | installed) rm -f "$deb" ;;
  esac
done
exit 0
EOT
  chmod +x "$MNT/etc/kernel/postinst.d/00-sal-ami-downloads"

  # Removing a kernel without purging it leaves the index depmod made of its modules, 2 MiB each. linux-modules
  # may write it again after this hook ran, so look at all versions: what is left is the last one's at most.
  mkdir -p "$MNT/etc/kernel/postrm.d"
  cat > "$MNT/etc/kernel/postrm.d/sal-ami-module-index" <<'EOT'
#!/bin/sh
# Delete the module index of kernels that are gone: no image, no modules.
for d in /usr/lib/modules/*/; do
  [ -d "$d" ] && [ ! -e "/boot/vmlinuz-$(basename "$d")" ] || continue
  [ -z "$(find "$d" -name '*.ko*' -print -quit)" ] || continue
  rm -f "$d"modules.*
  rmdir "$d" 2>/dev/null || true
done
EOT
  chmod +x "$MNT/etc/kernel/postrm.d/sal-ami-module-index"

  # journald may grow to 10% of the volume, 97 MiB of a 1 GiB one: more than an upgrade there has to spare. It
  # rotates at its minimum of 16 MiB while less than this is free, which is always so on 1 GiB: the smallest image
  # (debian-nano) has 787 free when built. Measured with 146 MiB written: 17 or 25 MiB on disk (files are 8 each, and the
  # newest comes on top), against 94 without this. The cost is a shorter history there. On larger volumes the 10% is
  # the limit that counts, as by default, as long as 800 MiB is free. (The default is 15% of the volume: less than
  # 800 MiB up to 5.2 GiB, more above.)
  mkdir -p "$MNT/etc/systemd/journald.conf.d"
  cat > "$MNT/etc/systemd/journald.conf.d/60-sal-ami.conf" <<'EOT'
[Journal]
SystemKeepFree=800M
EOT
}
