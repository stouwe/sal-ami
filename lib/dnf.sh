# The build steps of a distro that installs with dnf (PACKAGE_FAMILY=dnf: Amazon Linux). Sourced by build.sh; uses its variables and
# those of the distro's config. The counterpart of lib/bootstrap.sh, and of parts of lib/bootloader.sh and lib/finalize.sh.
#
# The builder, a chroot in $BUILDER, is Amazon's container root filesystem. Its dnf installs the packages into $MNT. So the
# build host needs no dnf or rpm, and which one it is doesn't matter.
# The directory with the boot entries' id, where kernel-install would use the machine id (dnf_base).
BLS_ID=ffffffffffffffffffffffffffffffff
GRUB_SERIAL="serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1"

dnf_fetch() { curl -fsSL --retry 5 --retry-delay 3 --retry-all-errors --max-time 600 "$@"; }

# Runs a command in the image.
in_image() { chroot "$MNT" "$@"; }

# Which packages there are to choose from. Sets RELEASEVER (if empty, to the newest), REPO_URL, INDEXES and SNAPSHOT. A release version
# never changes, so it is the input, and SNAPSHOT is the time its repository was made. That is later than the build of its
# newest package; the date in its name is not.
dnf_inputs() {
  local xml=$OUT/repomd.xml revision
  if [[ -z ${RELEASEVER:-} ]]; then
    [[ -z ${SNAPSHOT:-} ]] || { echo "$DISTRO has no package snapshots: set RELEASEVER, not SNAPSHOT" >&2; exit 1; }
    RELEASEVER=$(dnf_fetch "$MIRROR/core/releasemd.xml" | grep -oE "version=\"$RELEASE\.[0-9]+\.[0-9]{8}\"" | cut -d'"' -f2 | sort -V | tail -n 1)
  fi
  [[ $RELEASEVER =~ ^$RELEASE\.[0-9]+\.[0-9]{8}$ ]] || { echo "RELEASEVER is not $RELEASE.<n>.<YYYYMMDD>: '$RELEASEVER'" >&2; exit 1; }
  REPO_URL=$(dnf_fetch "$MIRROR/core/mirrors/$RELEASEVER/$RPM_ARCH/mirror.list" | sed -n 1p)
  # The packages are signed, but not the list of them. MIRROR is part of the build id, and this follows from it.
  [[ $MIRROR == https://* && $REPO_URL == https://* ]] || { echo "not https: MIRROR '$MIRROR' or its repository '$REPO_URL'" >&2; exit 1; }
  dnf_fetch -o "$xml" "${REPO_URL%/}/repodata/repomd.xml"
  revision=$(sed -n 's|.*<revision>\([0-9]*\)</revision>.*|\1|p' "$xml")
  [[ $revision =~ ^[0-9]+$ ]] || { echo "no revision in the repomd.xml of $RELEASEVER" >&2; exit 1; }
  SNAPSHOT=$(date -u -d "@$revision" +%Y%m%dT%H%M%SZ)
  INDEXES="$(sha256sum < "$xml" | cut -d' ' -f1) repomd.xml"
  rm -f "$xml"
  echo "Amazon Linux $RELEASEVER, repository of $SNAPSHOT"
}

# Download and unpack the builder.
dnf_builder() {
  local file=$OUT/builder.tar.xz
  dnf_remove_builder   # of a build that was killed
  [[ ! -e $BUILDER ]] || { echo "can't remove $BUILDER" >&2; exit 1; }
  dnf_fetch -o "$file" "$MIRROR/os-images/$BUILDER_VERSION/$BUILDER_FILE"
  echo "$BUILDER_SHA256  $file" | sha256sum -c --quiet
  mkdir -p "$BUILDER"
  tar -C "$BUILDER" --numeric-owner -xpf "$file" --exclude='./dev/*'
  rm -f "$file"
  cp -L /etc/resolv.conf "$BUILDER/etc/resolv.conf"
  # Its own repository is the one of the builder's version.
  rm -f "$BUILDER"/etc/yum.repos.d/*
  cat > "$BUILDER/etc/yum.repos.d/build.repo" <<EOT
[amazonlinux]
name=Amazon Linux $RELEASEVER
baseurl=$REPO_URL
gpgcheck=1
repo_gpgcheck=0
skip_if_unavailable=0
retries=10
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-amazon-linux-2023
EOT
}

# dnf_dev <directory>: a /dev with the usual nodes. Not the build host's: systemd-udev's scriptlets set the group and mode of /dev/kvm and others.
dnf_dev() {
  local n
  mount -t tmpfs -o mode=755 tmpfs "$1"
  for n in null zero full random urandom tty; do cp -a "/dev/$n" "$1/$n"; done
  mkdir "$1/pts" "$1/shm"
  mount -t devpts -o newinstance,ptmxmode=0666 devpts "$1/pts"
  ln -s pts/ptmx "$1/ptmx"
  ln -s /proc/self/fd "$1/fd"; ln -s fd/0 "$1/stdin"; ln -s fd/1 "$1/stdout"; ln -s fd/2 "$1/stderr"
}

dnf_mounts() {
  local d
  mkdir -p "$MNT"/{proc,sys,dev,run,var/cache/dnf} "$BUILDER/target"
  for d in "$BUILDER" "$MNT"; do
    dnf_dev "$d/dev"
    mount -t proc proc "$d/proc"
    mount -t sysfs -o ro sysfs "$d/sys"
  done
  # The GRUB packages' scripts run grub2-probe, which looks for the device of /. Without it they fail.
  cp -a "$LOOP" "$LOOP"p* "$MNT/dev/"
  mount -t tmpfs tmpfs "$MNT/run"
  mount -t tmpfs tmpfs "$MNT/var/cache/dnf"   # downloads and metadata: 350 MiB that would stay behind as deleted files
  mount --rbind "$MNT" "$BUILDER/target"
  mount --make-rslave "$BUILDER/target"
}

dnf_umount_builder() {
  local d
  for d in target dev proc sys; do
    if mountpoint -q "$BUILDER/$d"; then umount -R "$BUILDER/$d" || return; fi
  done
}

# For build.sh's cleanup: also after an interrupted build.
dnf_remove_builder() {
  local p i
  rm -f "$OUT/builder.tar.xz" "$OUT/repomd.xml" "$OUT/dnf.log"
  [[ -d $BUILDER ]] || return 0
  for i in {1..20}; do
    for p in /proc/[0-9]*; do
      [[ $(readlink "$p/root" 2>/dev/null) != "$BUILDER" ]] || kill -KILL "${p#/proc/}" 2>/dev/null
    done
    if dnf_umount_builder 2>/dev/null; then break; fi
    [[ $i != 20 ]] || dnf_umount_builder   # for its message
    sleep 0.5
  done
  # Never delete through a mount.
  if ! grep -qF " $BUILDER/" /proc/self/mountinfo; then rm -rf --one-file-system "$BUILDER"; fi
}

# What the packages' scripts read, so it has to be there before them.
dnf_base() {
  local args
  mkdir -p "$MNT"/etc/{kernel/install.d,default,dracut.conf.d,rpm} "$MNT/boot/grub2" "$MNT/boot/efi/EFI/amzn"
  # The kernel arguments of every boot entry, on upgrades too. Without this file 20-grub.install takes those of the running
  # system: here, the build host's. The two of nvme and rd.* are Amazon's. rd.shell=0 and rd.emergency: nobody can type at a prompt.
  args="console=tty0 console=ttyS0,115200n8 nvme_core.io_timeout=4294967295 rd.emergency=poweroff rd.shell=0 selinux=1 security=selinux"
  echo "root=UUID=$ROOT_UUID ro $args" > "$MNT/etc/kernel/cmdline"
  # What an administrator edits. grub2-mkconfig writes these arguments into /etc/kernel/cmdline and every boot entry, and a grub.cfg
  # that does the same as the one in dnf_bootloader. ec2-console is Amazon's name for the serial port under BIOS and the firmware's
  # console under UEFI; the default is a graphical terminal. No GRUB_UPDATE_DEFAULT_KERNEL: without a saved_entry, the newest kernel boots.
  cat > "$MNT/etc/default/grub" <<EOT
GRUB_CMDLINE_LINUX="$args"
GRUB_TIMEOUT=0
GRUB_TERMINAL="ec2-console"
GRUB_SERIAL_COMMAND="$GRUB_SERIAL"
GRUB_ENABLE_BLSCFG="true"
EOT
  # If this one is newer than the other, 20-grub.install runs grub2-mkconfig.
  touch -d "@$SOURCE_DATE_EPOCH" "$MNT/etc/default/grub" "$MNT/etc/kernel/cmdline"
  # A fixed id in the names of the boot entries. With the machine id, which changes on the first boot, removing the build's kernel
  # would leave its entry behind.
  echo "KERNEL_INSTALL_MACHINE_ID=$BLS_ID" > "$MNT/etc/machine-info"
  echo "$BLS_ID" > "$MNT/etc/machine-id"
  # An initramfs for every instance type, not for the build host. Microcode: the hypervisor's job, and 5.6 MiB in every initramfs.
  # rngd, resume, lunmask: a random number daemon that isn't installed, hibernation, and SCSI disks of mainframes.
  cat > "$MNT/etc/dracut.conf.d/50-sal-ami.conf" <<'EOT'
hostonly="no"
hostonly_cmdline="no"
add_drivers+=" nvme virtio_blk virtio_pci ena "
early_microcode="no"
omit_dracutmodules+=" rngd resume lunmask "
EOT
  # What rpm leaves out, during the build and on the instance. %lang files: only those of English.
  { echo '%_excludedocs 1'
    echo '%_install_langs C:en:en_US'
    echo "%_netsharedpath $(sed 's/#.*//; s/ *$//; /^$/d' "$DISTRO_DIR/netsharedpath" | paste -sd:)"; } > "$MNT/etc/rpm/macros.sal-ami"
  cp "$MNT/etc/rpm/macros.sal-ami" "$BUILDER/etc/rpm/macros.sal-ami"
  install -m 755 "$DISTRO_DIR"/{30,99}-sal-ami.install "$MNT/etc/kernel/install.d/"
  # Amazon's GRUB for UEFI reads this file. grub2-amazon-setup, which the GRUB packages' scripts run, writes its own if there is none.
  cat > "$MNT/boot/efi/EFI/amzn/grub.cfg" <<EOT
search --no-floppy --fs-uuid --set=root $ROOT_UUID
set no_modules=y
set prefix=(\$root)/boot/grub2
configfile \$prefix/grub.cfg
EOT
  # netsharedpath has /usr/share/man, but alternatives, and the package that runs it, fails on a man page link that has no
  # directory to go in. No package owns these, so none removes them.
  mkdir -p "$MNT"/usr/share/man/man{1..8}
}

# builder_dnf <root directory> <args...>: runs the builder's dnf for the image or for the builder itself, whose root directory that is.
# PYTHONHASHSEED fixes the order of Python's sets, and so the order of the packages.
builder_dnf() {
  local root=$1 log=$OUT/dnf.log used; shift
  chroot "$BUILDER" env PYTHONHASHSEED=0 dnf -y --releasever="$RELEASEVER" --setopt=install_weak_deps=False --setopt=tsflags=nodocs "$@" \
    </dev/null > "$log" 2>&1 || { tail -n 60 "$log"; exit 1; }
  grep -E '^(Install |Total |Installed size)' "$log" || true
  # dnf ends with status 0 when a package's script fails.
  "$ROOT_DIR/lib/check-dnf-log.sh" "$log" "$DISTRO_DIR/dnf-log-allowed" || { echo "a package's script failed (distros/$DISTRO/dnf-log-allowed)" >&2; exit 1; }
  # The manifest has the sha256 of the list that dnf_inputs fetched. dnf fetched it again.
  used=$(sha256sum "$root"/var/cache/dnf/*/repodata/repomd.xml | cut -d' ' -f1)
  [[ $used == "${INDEXES%% *}" ]] || { echo "dnf used another repomd.xml than the one of the manifest: ${used:-none}" >&2; exit 1; }
}

dnf_packages() {
  builder_dnf "$MNT" --installroot=/target install "${PACKAGES[@]}"
  in_image systemctl enable "${SERVICES[@]}"
  in_image systemctl disable "${NO_SERVICES[@]}"
}

dnf_config() {
  local plugins=/usr/lib/python3.9/site-packages/dnf-plugins
  # No check of the ESP at boot (0): that takes dosfstools, which the image doesn't have.
  cat > "$MNT/etc/fstab" <<EOT
UUID=$ROOT_UUID  /          ext4  defaults,noatime  0 1
UUID=$EFI_UUID   /boot/efi  vfat  umask=0077        0 0
EOT
  # Amazon's 80-ec2.network is for the drivers of EC2's network cards only. QEMU's would get no address.
  mkdir -p "$MNT/etc/systemd/network"
  sed 's/^Driver=.*/Driver=virtio_net/; /^MTUBytes/d' "$MNT/usr/lib/systemd/network/80-ec2.network" > "$MNT/etc/systemd/network/81-sal-ami-virtio.network"
  echo localhost > "$MNT/etc/hostname"
  echo 'LANG=C.UTF-8' > "$MNT/etc/locale.conf"
  # No file for sshd: Amazon's configuration has no password logins. One in sshd_config.d would win over what cloud-init's ssh_pwauth
  # and administrators write in sshd_config.
  sed -i 's/^SELINUX=.*/SELINUX=permissive/' "$MNT/etc/selinux/config"   # as in Amazon's own image
  bootstrap_boot_time   # lib/bootstrap.sh

  # What lets a 1 GiB volume take one kernel upgrade after another (doc/amazon-linux.md).
  mkdir -p "$MNT/etc/systemd/journald.conf.d"
  printf '[Journal]\nSystemKeepFree=800M\n' > "$MNT/etc/systemd/journald.conf.d/60-sal-ami.conf"
  printf 'tsflags=nodocs\ninstall_weak_deps=False\n' >> "$MNT/etc/dnf/dnf.conf"
  sed -i 's/^installonly_limit=.*/installonly_limit=2/' "$MNT/etc/dnf/dnf.conf"
  install -m 644 "$DISTRO_DIR/dnf-plugin.py" "$MNT$plugins/sal_ami.py"
  touch -d "@$SOURCE_DATE_EPOCH" "$MNT$plugins/sal_ami.py"
  # The bytecode of all other Python files comes in the packages. With SOURCE_DATE_EPOCH this would be of another kind (lib/bytecode.py).
  in_image env -u SOURCE_DATE_EPOCH python3 -m py_compile "$plugins/sal_ami.py"
}

# UEFI: Amazon's prebuilt GRUB, which its package puts at the removable-media path. Legacy BIOS: GRUB from the same source package.
# Built in is what our grub.cfg, boot entries, and a grub.cfg made by grub2-mkconfig with our /etc/default/grub ask for. That has to be
# all, because the image has no modules for BIOS in /boot/grub2: a graphical terminal, or a root on LVM or XFS, doesn't work.
dnf_bootloader() {
  local mods=/usr/lib/grub/i386-pc
  cat > "$MNT/boot/grub2/grub.cfg" <<EOT
# sal-ami: written by the build. The kernels are in /boot/loader/entries; blscfg lists the newest first. grub2-mkconfig replaces this file.
if [ "\$grub_platform" = pc ]; then
  $GRUB_SERIAL
  terminal_input serial
  terminal_output serial
fi
EOT
  cat >> "$MNT/boot/grub2/grub.cfg" <<'EOT'
if [ -s $prefix/grubenv ]; then load_env; fi
if [ "${saved_entry}" ]; then set default="${saved_entry}"; else set default=0; fi
set timeout=0
# Every entry calls this. If it doesn't exist, GRUB prints an error and waits 10 seconds for a key.
function load_video { set gfxpayload=keep; }
blscfg
EOT
  GRUB_VERSION=$(in_image rpm -q --qf '%{EVR}' "$GRUB_PKG")
  # Into the builder, not the image: nothing on an instance needs them. Only for their files, so without scripts: GRUB's look for the
  # disk that /boot is on, and the builder's is on none.
  builder_dnf "$BUILDER" --setopt=tsflags=nodocs,noscripts install grub2-pc-modules grub2-tools
  BIOS_GRUB_VERSION=$(chroot "$BUILDER" rpm -q --qf '%{EVR}' grub2-pc-modules)
  python3 "$ROOT_DIR/lib/sbom.py" list "$BUILDER" grub-bios grub2-pc-modules >> "$OUT/contents.tsv"
  chroot "$BUILDER" grub2-mkimage -d "$mods" -O i386-pc -p '(,gpt2)/boot/grub2' -o /core.img normal biosdisk part_gpt ext2 fat \
    search search_fs_uuid linux gzio configfile loadenv blscfg increment version all_video serial terminal test echo ls cat reboot halt
  bootloader_write_bios "$BUILDER$mods/boot.img" "$BUILDER/core.img"
}

# Package manifest, then strip build leftovers and unmount: what finalize_cleanup does for the other distros.
dnf_cleanup() {
  local d
  in_image rpm -qa --qf '%{SIZE}\t%{NAME}\t%{EVR}\n' | awk -F'\t' -v OFS='\t' '$2 != "gpg-pubkey" {print int($1 / 1024), $2, $3}' | sort -k1,1rn -k2 > "$OUT/packages.tsv"
  python3 "$ROOT_DIR/lib/sbom.py" list "$MNT" >> "$OUT/contents.tsv"
  finalize_distro_version
  rm -f "$OUT/sources.json"
  python3 "$ROOT_DIR/lib/sources.py" "$MNT" "$OUT/sources.json"

  in_image python3 -I -B - "$SOURCE_DATE_EPOCH" < "$ROOT_DIR/lib/rpmdb.py"
  dnf_umount_builder
  umount "$MNT/var/cache/dnf"
  for d in var/cache/dnf var/tmp tmp; do find "${MNT:?}/$d" -mindepth 1 -delete; done
  rm -rf "${MNT:?}/root/.gnupg"   # rpm made it when it imported Amazon's key
  find "$MNT/var/log" -type f -delete
  rm -f "$MNT"/etc/ssh/ssh_host_* "$MNT/var/lib/systemd/random-seed" "$MNT/var/cache/ldconfig/aux-cache"
  # As in finalize_cleanup: the first boot need not redo what the packages did.
  touch -d "@$SOURCE_DATE_EPOCH" "$MNT/usr"
  in_image /usr/lib/systemd/systemd-update-done
  : > "$MNT/etc/machine-id"          # regenerated on first boot
  umount "$MNT/run"
  for d in proc sys dev; do umount -R "$MNT/$d"; done
}

# Called by disk_write when nothing is mounted below $MNT any more, so that the mount points get their label too. setfiles writes the
# labels as attributes of the files, and mke2fs copies those. The build host needs no SELinux.
dnf_label() {
  local contexts=/etc/selinux/targeted/contexts/files/file_contexts
  mount -t proc proc "$MNT/proc"   # setfiles reads /proc/mounts
  in_image setfiles -F -e /proc "$contexts" /
  # A kernel's files in /boot and /usr/lib/modules are one file with two names (30-sal-ami.install), and so with one label. The last
  # name setfiles comes across decides, which without this would depend on the order of the directory.
  in_image setfiles -F "$contexts" /boot
  umount "$MNT/proc"
  in_image setfiles -F "$contexts" /proc
}
