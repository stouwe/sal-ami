# Checks of one kernel's modules and initrd, and of the files the image leaves out, on a root directory. Sourced
# by tests/check-image.sh (the mounted image) and sent to the guest by tests/boot.sh (a running, upgraded system).
# Uses MNT (the root directory), TMP (a scratch directory), STATIC_BOOT (1: no initrd, no GRUB packages), PACKAGE_FAMILY (dnf or apt, the
# default), TEST_INITRD_MODULES, ok and bad.
# Run as root.

# What an image has to have free on top of what upgrades took when measured (size-budgets, doc/upgrade-test.md).
# shellcheck disable=SC2034  # read by check-image.sh and boot.sh
UPGRADE_RESERVE_MIB=50

# none <name> <description> <find args...>: no file under the root matches
none() {
  local name=$1 what=$2; shift 2
  local hits; hits=$(cd "$MNT" && find "$@" 2>/dev/null | head -5 || true)
  # shellcheck disable=SC2116,SC2086  # echo joins the hits onto one line
  [[ -z "$hits" ]] && ok "$name" "no $what" || bad "$name" "$what found: $(echo $hits)"
}

# What bootstrap_upgrade_space (lib/bootstrap.sh) sets up, without which upgrades don't fit on 1 GiB. As apt and
# systemd read it, so a later file that overrides a setting is noticed too.
upgrade_settings_checks() {
  local conf want f
  if [[ ${PACKAGE_FAMILY:-apt} == dnf ]]; then   # dnf_config and dnf_base in lib/dnf.sh
    for want in installonly_limit=2 tsflags=nodocs install_weak_deps=False; do
      f=$(grep "^${want%%=*}=" "$MNT/etc/dnf/dnf.conf" | tail -n 1 || true)
      [[ $f == "$want" ]] && ok dnf-setting "$want" || bad dnf-setting "got '$f', want '$want' (etc/dnf/dnf.conf)"
    done
    for f in etc/kernel/install.d/{30,99}-sal-ami.install; do
      [[ -f "$MNT/$f" && -x "$MNT/$f" ]] && ok kernel-hook "$f" || bad kernel-hook "$f missing or not executable"
    done
    f=usr/lib/python3.9/site-packages/dnf-plugins/sal_ami.py
    [[ -s "$MNT/$f" ]] && ok dnf-plugin "$f" || bad dnf-plugin "$f missing"
    journal_settings_check
    return
  fi
  echo "Dir \"$MNT\";" > "$TMP/apt.conf"
  conf=$(APT_CONFIG=$TMP/apt.conf apt-config dump 2>&1 || true)
  for want in 'Acquire::GzipIndexes "true"' 'Acquire::IndexTargets::deb::Packages::KeepCompressedAs "gz"' \
              'Acquire::IndexTargets::deb::Translations::KeepCompressedAs "gz"' 'Dir::Cache::pkgcache ""' \
              'Dir::Cache::srcpkgcache ""' 'APT::Keep-Downloaded-Packages "false"' \
              'APT::Update::Pre-Invoke:: "apt-get clean 2>/dev/null || true"' 'APT::Get::AutomaticRemove::Kernels "true"'; do
    grep -qxF "$want;" <<<"$conf" && ok apt-setting "$want" || bad apt-setting "not in effect: $want (etc/apt/apt.conf.d/60sal-ami)"
  done
  for f in etc/kernel/postinst.d/00-sal-ami-downloads etc/kernel/postrm.d/sal-ami-module-index; do
    [[ -f "$MNT/$f" && -x "$MNT/$f" ]] && ok kernel-hook "$f" || bad kernel-hook "$f missing or not executable"
  done
  journal_settings_check
}
journal_settings_check() {
  local want=SystemKeepFree=800M f
  f=$(systemd-analyze --root="$MNT" cat-config systemd/journald.conf 2>&1 | grep '^SystemKeepFree=' | tail -n 1 || true)
  [[ "$f" == "$want" ]] && ok journal-setting "$f" || bad journal-setting "got '$f', want '$want' (etc/systemd/journald.conf.d/60-sal-ami.conf)"
}

# content_checks <kernel version> <repo: has tests/module-deps.sh and distros/> <distro> <modules its kernel is built without>
content_checks() {
  local kver=$1 repo=$2 distro=$3 no_modules=$4 moddir=$MNT/usr/lib/modules/$1
  local dnf=; [[ ${PACKAGE_FAMILY:-apt} != dnf ]] || dnf=1
  local missing present dangling allow allow_file excepted m f s p t n link out unpacked
  upgrade_settings_checks
  # Required: boot-critical drivers, a sample of what servers use, and what NVIDIA's driver links against. Each
  # must be built in or in depmod's index; modules-files checks that what the index names is really there.
  missing=
  for m in nvme virtio_pci virtio_blk virtio_net virtio_scsi virtio_console ext4 vfat 8250_pci ena \
           efa mlx5_ib ib_umad overlay squashfs fuse xfs btrfs nfs nfsd cifs isofs udf nls_iso8859_1 \
           nf_tables ip_tables br_netfilter ip_vs veth vxlan geneve wireguard bonding macvlan ipvlan tun vrf \
           openvswitch tls sctp dm_crypt dm_thin_pool raid1 loop nbd zram iscsi_tcp ib_iser kvm vhost_net \
           ipmi_si virtio_rng virtio_balloon virtio_gpu video ecc drm_ttm_helper drm_display_helper \
           hid_generic usbhid uhid vhci_hcd ftdi_sio; do
    [[ " $no_modules " == *" $m "* ]] && continue   # not in this distro's kernel at all
    modprobe -d "$MNT" -S "$kver" --show-depends "$m" >/dev/null 2>&1 || missing+=" $m"
  done
  [[ -z "$missing" ]] && ok modules-required "all present in $kver" || bad modules-required "missing:$missing"
  # Every module and dependency in the index. (modprobe --show-depends succeeds even if a dependency's file is gone.)
  missing=$(tr -s ': ' '\n' < "$moddir/modules.dep" | sort -u | while read -r f; do
              [[ -z "$f" || -f "$moddir/$f" ]] || echo "$f"; done | xargs || true)
  [[ -z "$missing" ]] && ok modules-files "all files in modules.dep exist" || bad modules-files "missing: $missing"
  # Excluded: at least one representative of each class, so an exclusion that stops matching is noticed.
  [[ ! -f $repo/distros/$distro/dpkg-kernel-modules.conf ]] || none modules-excluded "excluded kernel modules" "usr/lib/modules/$kver" -name '*.ko*' \( \
    -path '*/drivers/net/wireless/*' -o -path '*/net/mac80211/*' -o -path '*/drivers/net/dsa/*' \
    -o -path '*/drivers/net/ethernet/intel/*' -o -path '*/drivers/net/ethernet/broadcom/*' \
    -o -path '*/drivers/media/usb/*' -o -path '*/drivers/media/i2c/*' -o -path '*/drivers/gpu/drm/amd/*' \
    -o -path '*/drivers/gpu/drm/nouveau/*' -o -path '*/drivers/gpu/drm/panel/*' -o -path '*/drivers/video/fbdev/*' \
    -o -path '*/drivers/infiniband/hw/irdma/*' -o -path '*/drivers/scsi/qla2xxx/*' -o -path '*/drivers/mtd/*' \
    -o -path '*/drivers/mmc/*' -o -path '*/drivers/iio/*/*' -o -path '*/drivers/comedi/*' -o -path '*/drivers/staging/*' \
    -o -path '*/drivers/hid/hid-logitech*' -o -path '*/drivers/usb/gadget/*' -o -path '*/drivers/power/supply/*' \
    -o -path '*/drivers/clk/*' -o -path '*/drivers/pinctrl/*' -o -path '*/drivers/regulator/*' \)
  none unused-data "excluded data files" usr/lib/udev/hwdb.d usr/lib/grub usr/share boot/grub \( -type f -o -type l \) \( \
    -name 20-OUI.hwdb -o -path '*/monolithic/*' -o -name unicode.pf2 -o -path '*/coreutils/locales/*/fr-FR.ftl' \
    -o -path 'usr/share/man/*' ! -path 'usr/share/man/man[1-8]/.keep' -o -path 'usr/share/locale/*' ! -name locale.alias \
    -o -path 'usr/share/doc/*/changelog*' \)
  if [[ -n $dnf ]]; then   # what distros/<distro>/netsharedpath names, as rpm has it on the instance
    f=$(sed -n 's/^%_netsharedpath //p' "$MNT/etc/rpm/macros.sal-ami" 2>/dev/null | tr : '\n')
    if [[ -n $f && $f == "$(sed 's/#.*//; s/ *$//; /^$/d' "$repo/distros/$distro/netsharedpath")" ]]; then ok rpm-excludes "$(wc -l <<<"$f") paths"
    else bad rpm-excludes "etc/rpm/macros.sal-ami doesn't have the paths of distros/$distro/netsharedpath"; fi
    present=
    while read -r p; do [[ -z $(find "$MNT$p" ! -type d 2>/dev/null | head -n 1) ]] || present+=" $p"; done <<<"$f"
    [[ -z $present ]] && ok rpm-excluded "no files there" || bad rpm-excluded "there are files in$present"
  fi
  none device-trees "device trees of the arm64 kernel" usr/lib -maxdepth 1 -name 'linux-image-*'
  # The man section directories stay, for man page links of update-alternatives; .keep protects them (lib/bootstrap.sh). With
  # rpm nothing has to: no package owns them (lib/dnf.sh).
  missing=
  for s in {1..8}; do
    if [[ -n $dnf ]]; then [[ -d "$MNT/usr/share/man/man$s" ]] || missing+=" man$s"
    else [[ -f "$MNT/usr/share/man/man$s/.keep" ]] || missing+=" man$s/.keep"; fi
  done
  [[ -z "$missing" ]] && ok man-dirs "man1 to man8 present" || bad man-dirs "missing in usr/share/man:$missing"
  # Exclusions must take the other directories and symlinks along too.
  if [[ -n $dnf ]]; then   # not of the modules: Amazon's kernel package leaves none out, and has empty directories itself
    none empty-dirs "empty directories of excluded files" usr/share/man usr/share/locale usr/lib/kbd -mindepth 1 -type d -empty ! -path 'usr/share/man/man[1-8]'
  else
    none empty-dirs "empty directories of excluded files" "usr/lib/modules/$kver/kernel" usr/lib/grub usr/share/man \
      usr/share/locale usr/share/coreutils -mindepth 1 -type d -empty
  fi
  dangling=   # targets are resolved inside the image, not on this host
  while read -r link; do
    p=$link
    while [[ -L "$MNT/$p" ]]; do
      t=$(readlink "$MNT/$p"); if [[ $t == /* ]]; then p=$t; else p=$(dirname "$p")/$t; fi
    done
    # Two links in Amazon's kernel package, to the headers. Those are in another package.
    if [[ -n $dnf && $link == usr/lib/modules/$kver/@(build|source) ]]; then continue; fi
    [[ -e "$MNT/$p" ]] || dangling+=" $link"
  done < <(cd "$MNT" && find usr/share/{doc,man,locale} usr/lib/modules -type l 2>/dev/null)
  [[ -z "$dangling" ]] && ok symlinks "none dangling in usr/share/{doc,man,locale} and usr/lib/modules" || bad symlinks "dangling:$dangling"
  # No kept module may need an excluded one. A distro without an exceptions file has no exceptions.
  allow=distros/$distro/kernel-modules-dangling
  allow_file=$repo/$allow; excepted=", or listed in $allow"
  [[ -f "$allow_file" ]] || { allow_file=/dev/null; excepted=; }
  if out=$(bash "$repo/tests/module-deps.sh" "$moddir" "$allow_file" 2>&1); then
    ok module-deps "all dependencies present$excepted"
  else
    bad module-deps "$(wc -l <<<"$out") kept module(s) need one that isn't installed:"
    # shellcheck disable=SC2001  # indents every line
    sed 's/^/  /' <<<"$out"
    if [[ -n $dnf ]]; then echo "  See which package has what it needs. If a server may load it, add that package;"
    else echo "  If a server may load it, re-include what it needs in distros/$distro/dpkg-kernel-modules.conf;"; fi
    echo "  if it drives hardware EC2 doesn't have, add a line to $allow."
  fi
  echo "INFO modules: $(find "$moddir" -name '*.ko*' | wc -l) files, $(du -sm "$moddir" | cut -f1) MiB"
  if [[ ${STATIC_BOOT:-0} == 1 ]]; then   # bootloader_install_static (lib/bootloader.sh)
    none grub-packages "GRUB packages or leftovers" boot/grub etc/default/grub etc/grub.d usr/lib/grub usr/sbin/update-grub \
      var/lib/dpkg/info etc/kernel -path '*grub*'
    none initrd "initrd" boot -name 'initrd*'
    return
  fi
  # initramfs_config's hook (lib/bootloader.sh) ran: every module it lists is in the initrd, or built in. A boot
  # test covers only the disk it boots from.
  f=$MNT/boot/initrd.img-$kver
  if [[ -n $dnf ]]; then f=$MNT/boot/initramfs-$kver.img; zstd -dc "$f" 2>/dev/null | cpio -t --quiet > "$TMP/initrd" 2>/dev/null || true
  else lsinitramfs "$f" > "$TMP/initrd" || true; fi   # unreadable: fails below
  echo "INFO initrd: $(( $(stat -c %s "$f") / 1048576 )) MiB"
  missing=
  present=
  for m in ${TEST_INITRD_MODULES:-nvme virtio_pci virtio_blk virtio_scsi ena ext4 xfs btrfs}; do
    if grep -q "/$m\.ko$" "$moddir/modules.builtin"; then continue; fi
    if grep -qE "/$m\.ko(\.|$)" "$TMP/initrd"; then present+=" $m"; else missing+=" $m"; fi
  done
  [[ -z "$missing" ]] && ok initrd-modules "$(xargs <<<"$present") (others built in)" || bad initrd-modules "not in the initrd:$missing"
  # MODULES=list took effect: about 10 modules, against 300 or more with initramfs-tools' default (most).
  n=$(grep -cE '\.ko(\.|$)' "$TMP/initrd" || true)
  [[ $n -le 50 ]] && ok initrd-reduced "$n modules <= 50" || bad initrd-reduced "$n modules > 50 (MODULES=list not in effect?)"
  [[ -z $dnf ]] || return 0   # dracut's has systemd, and that stops udev itself
  # The initrd waits for udev before it hands over (distros/debian/initramfs-udev-exit), or has busybox's run-init, which doesn't
  # need that. After a kernel upgrade this shows that the new initrd has it too.
  # ORDER is the list of what runs: update-initramfs leaves out a script it can't run, without failing.
  unpacked=$(mktemp -d -p /var/tmp)   # not in $TMP: on an instance that is in memory
  unmkinitramfs "$MNT/boot/initrd.img-$kver" "$unpacked" >/dev/null 2>&1 || true
  f=$(find "$unpacked" -path '*/scripts/init-bottom/ORDER'); link=$(find "$unpacked" -path '*/bin/run-init')
  if [[ -f $f ]] && awk '$1 ~ /\/udev$/ {udev = NR} $1 ~ /\/sal-ami-udev-exit$/ {wait = NR} END {exit !(udev && wait > udev)}' "$f"; then
    ok initrd-udev-exit "waits for udev, after telling it to stop"
  elif [[ -f $link ]] && cmp -s "$link" "${link%/*}/busybox"; then ok initrd-udev-exit "run-init is busybox's"
  else bad initrd-udev-exit "doesn't wait for udev after telling it to stop, and run-init isn't busybox's: a boot can end in a kernel panic (doc/debian.md)"; fi
  rm -rf "$unpacked"
}
