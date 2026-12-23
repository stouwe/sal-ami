# Checks of one kernel's modules and of the files the image leaves out, on a root directory. Sourced by
# tests/check-image.sh (the mounted image) and sent to the guest by tests/boot.sh (a running, upgraded system).
# Uses MNT (the root directory), TMP (a scratch directory), ok and bad. Run as root.

# none <name> <description> <find args...>: no file under the root matches
none() {
  local name=$1 what=$2; shift 2
  local hits; hits=$(cd "$MNT" && find "$@" 2>/dev/null | head -5 || true)
  # shellcheck disable=SC2116,SC2086  # echo joins the hits onto one line
  [[ -z "$hits" ]] && ok "$name" "no $what" || bad "$name" "$what found: $(echo $hits)"
}

# content_checks <kernel version> <modules this distro's kernel is built without> <yes if it has module exclusions>
content_checks() {
  local KVER=$1 no_modules=$2 excludes=$3 MODDIR=$MNT/usr/lib/modules/$1 missing='' m out verb file dangling
  # Required: boot-critical drivers, then a sample of what servers use. --show-depends resolves all
  # dependencies through modules.dep and modules.builtin, for the image's kernel; the files must exist too.
  for m in nvme virtio_pci virtio_blk virtio_net virtio_scsi virtio_console ext4 vfat 8250_pci ena \
           efa mlx5_ib ib_umad overlay squashfs fuse xfs btrfs nfs nfsd cifs isofs udf nls_iso8859_1 \
           nf_tables ip_tables br_netfilter ip_vs veth vxlan geneve wireguard bonding macvlan ipvlan tun vrf \
           openvswitch tls sctp dm_crypt dm_thin_pool raid1 loop nbd zram iscsi_tcp ib_iser kvm vhost_net \
           ipmi_si virtio_rng virtio_balloon virtio_gpu drm_display_helper; do
    [[ " $no_modules " == *" $m "* ]] && continue   # not in this distro's kernel at all
    if out=$(modprobe -d "$MNT" -S "$KVER" --show-depends "$m" 2>&1); then
      while read -r verb file _; do
        if [[ $verb == insmod && ! -f $file ]]; then missing+=" $m(${file##*/})"; fi
      done <<<"$out"
    else missing+=" $m"; fi
  done
  [[ -z "$missing" ]] && ok modules-required "all resolvable for $KVER" || bad modules-required "missing:$missing"
  # Excluded: at least one representative of each class, so an exclusion that stops matching is noticed.
  [[ $excludes != yes ]] || none modules-excluded "excluded kernel modules" "usr/lib/modules/$KVER" -name '*.ko*' \( \
    -path '*/drivers/net/wireless/*' -o -path '*/net/mac80211/*' -o -path '*/drivers/net/dsa/*' \
    -o -path '*/drivers/net/ethernet/intel/*' -o -path '*/drivers/net/ethernet/broadcom/*' \
    -o -path '*/drivers/media/usb/*' -o -path '*/drivers/media/i2c/*' -o -path '*/drivers/gpu/drm/amd/*' \
    -o -path '*/drivers/gpu/drm/nouveau/*' -o -path '*/drivers/gpu/drm/panel/*' -o -path '*/drivers/video/fbdev/*' \
    -o -path '*/drivers/infiniband/hw/irdma/*' -o -path '*/drivers/scsi/qla2xxx/*' -o -path '*/drivers/mtd/*' \
    -o -path '*/drivers/mmc/*' -o -path '*/drivers/iio/*/*' -o -path '*/drivers/comedi/*' -o -path '*/drivers/staging/*' \
    -o -path '*/drivers/hid/*' -o -path '*/drivers/usb/gadget/*' -o -path '*/drivers/power/supply/*' \
    -o -path '*/drivers/clk/*' -o -path '*/drivers/pinctrl/*' -o -path '*/drivers/regulator/*' \)
  none unused-data "excluded data files" usr/lib/udev/hwdb.d usr/lib/grub usr/share boot/grub -type f \( \
    -name 20-OUI.hwdb -o -path '*/monolithic/*' -o -name unicode.pf2 -o -path '*/coreutils/locales/*/fr-FR.ftl' \
    -o -path 'usr/share/man/*' \)
  # Kept modules that need an excluded one. Leaf drivers for absent hardware are fine here, so this
  # doesn't fail; anything a server might load is not, and should be fixed in the exclusion list.
  dangling=$(export LC_ALL=C; cd "$MODDIR" || exit; find . -name '*.ko*' -print0 | xargs -0 modinfo -F name | sort -u > "$TMP/have"
    sed 's|.*/||; s|\.ko.*||; y|-|_|' modules.builtin >> "$TMP/have"; sort -u -o "$TMP/have" "$TMP/have"
    find . -name '*.ko*' -print0 | xargs -0 modinfo -F depends | tr ',' '\n' | tr - _ | grep . | sort -u | comm -23 - "$TMP/have" | xargs)
  echo "INFO modules: $(find "$MODDIR" -name '*.ko*' | wc -l) files, $(du -sm "$MODDIR" | cut -f1) MiB; excluded modules some kept ones depend on: ${dangling:-none}"
  echo "INFO initrd: $(( $(stat -c %s "$MNT/boot/initrd.img-$KVER") / 1048576 )) MiB"
}
