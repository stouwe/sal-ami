#!/bin/bash
# Static checks on a built image, no boot: boot config, build leftovers, kernel modules, size budget.
# The image is attached read-only. Every check runs; exits non-zero if any failed.
# Usage: tests/check-image.sh <distro> <release> <arch>
# Env:   SCRAMBLE_SEED (random data of the scrambled copy, default random), MAX_USED_MIB (root fs used, default from distros/<distro>/size-budgets), MIN_FREE_MIB (root fs free, default 300)
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}; RELEASE=${2:?}; ARCH=${3:?}
[[ $EUID -eq 0 ]] || exec sudo SCRAMBLE_SEED="${SCRAMBLE_SEED:-}" \
  MAX_USED_MIB="${MAX_USED_MIB:-}" MIN_FREE_MIB="${MIN_FREE_MIB:-}" "$0" "$@"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMG="$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH/image.raw"
MAX_USED_MIB=${MAX_USED_MIB:-}            # empty: the image's line in $BUDGETS
BUDGETS=distros/$DISTRO/size-budgets
MIN_FREE_MIB=${MIN_FREE_MIB:-300}
[[ -f "$IMG" ]] || { echo "missing $IMG; run build.sh first" >&2; exit 1; }
DISTRO_DIR=$ROOT_DIR/distros/$DISTRO       # as in build.sh: a config may point it at the distro it builds on
# Sets TEST_*: what this distro's image is expected to look like.
# shellcheck source=/dev/null
source "$ROOT_DIR/distros/$DISTRO/config.sh"
case "$ARCH" in amd64) EFI_BIN=BOOTX64.EFI ;; arm64) EFI_BIN=BOOTAA64.EFI ;; *) exit 1 ;; esac

MNT=$(mktemp -d); TMP=$(mktemp -d); LOOP=; SLOOP=
SCRAMBLED=${IMG%/*}/scrambled-check.raw   # 1 GiB: next to the image, not on /tmp
# shellcheck disable=SC2329  # invoked by the EXIT trap
cleanup() {
  set +e
  mountpoint -q "$MNT/boot/efi" && umount "$MNT/boot/efi"
  mountpoint -q "$MNT" && umount "$MNT"
  [[ -n "$LOOP" ]] && losetup -d "$LOOP"
  [[ -n "$SLOOP" ]] && losetup -d "$SLOOP"
  rmdir "$MNT"; rm -rf "$TMP" "$SCRAMBLED"
}
trap cleanup EXIT
LOOP=$(losetup --find --show --read-only --partscan "$IMG")
udevadm settle
mount -o ro,noload "${LOOP}p2" "$MNT"          # noload: never replay the journal
mount -o ro "${LOOP}p1" "$MNT/boot/efi"

FAILS=0
ok()  { echo "PASS $1: $2"; }
bad() { echo "FAIL $1: $2"; FAILS=$((FAILS + 1)); }
check() { [[ "$3" == "$2" ]] && ok "$1" "$3" || bad "$1" "got '$3', want '$2'"; }
# none <name> <description> <find args...>: no file under the root matches
none() {
  local name=$1 what=$2; shift 2
  local hits; hits=$(cd "$MNT" && find "$@" 2>/dev/null | head -5 || true)
  # shellcheck disable=SC2116,SC2086  # echo joins the hits onto one line
  [[ -z "$hits" ]] && ok "$name" "no $what" || bad "$name" "$what found: $(echo $hits)"
}

# --- disk and boot config ---------------------------------------------------
check image-size 1073741824 "$(stat -c %s "$IMG")"
check esp-type C12A7328-F81F-11D2-BA4B-00A0C93EC93B "$(sgdisk -i 1 "$LOOP" | awk '/Partition GUID code/ {print $4}')"
# lib/disk.sh: on a volume of the image's size, systemd-repart fails if the root partition ends within a 4 KiB block.
check root-end-aligned 0 "$(( ($(sgdisk -i 2 "$LOOP" | awk '/Last sector/ {print $3}') + 1) % 8 ))"
ROOT_UUID=$(blkid -s UUID -o value "${LOOP}p2"); EFI_UUID=$(blkid -s UUID -o value "${LOOP}p1")
check fstab-root "UUID=$ROOT_UUID" "$(awk '$2 == "/" {print $1}' "$MNT/etc/fstab")"
check fstab-esp "UUID=$EFI_UUID" "$(awk '$2 == "/boot/efi" {print $1}' "$MNT/etc/fstab")"
# STATIC_BOOT (lib/bootloader.sh): the only GRUB config is on the ESP, and the root is found by partition GUID.
if [[ ${STATIC_BOOT:-0} == 0 ]]; then
  GRUB_CFG=$MNT/boot/grub/grub.cfg ROOT_ARG="root=UUID=$ROOT_UUID" ESP_SEARCH=$EFI_UUID
else
  GRUB_CFG=$MNT/boot/efi/EFI/BOOT/grub.cfg ROOT_ARG="root=PARTUUID=$(blkid -s PARTUUID -o value "${LOOP}p2")" ESP_SEARCH=$ROOT_UUID
fi
check grub-root-uuid ok "$(grep -q "$ROOT_ARG" "$GRUB_CFG" && echo ok)"
check grub-no-devpath ok "$(grep -q 'root=/dev/' "$GRUB_CFG" && echo 'root=/dev/ present' || echo ok)"
check grub-no-other-uuid ok "$(grep -oE 'root=(PART)?UUID=[^ ]*' "$GRUB_CFG" | grep -vxF "$ROOT_ARG" | head -1 || echo ok)"
check efi-removable present "$([[ -f "$MNT/boot/efi/EFI/BOOT/$EFI_BIN" ]] && echo present)"
check efi-grub-search ok "$(grep -q "search .*--fs-uuid --set=root $ESP_SEARCH" "$MNT/boot/efi/EFI/BOOT/grub.cfg" 2>/dev/null && echo ok)"
if [[ ${STATIC_BOOT:-0} == 0 ]]; then   # a static-boot image has no GRUB package to upgrade
  # What the GRUB package does by itself when it is upgraded on an instance (see lib/bootloader.sh). Debian installs
  # the fallback loader if force_efi_extra_removable is true, Ubuntu unless no_efi_extra_removable is.
  debconf() { awk -v n="$1" '$1 == "Name:" {k = ($2 == n)} k && $1 == "Value:" {print $2}' "$MNT/var/cache/debconf/config.dat"; }
  check grub-upgrade-nvram false "$(debconf grub2/update_nvram)"
  if grep -q '^Name: grub2/no_efi_extra_removable$' "$MNT/var/cache/debconf/config.dat"; then
    check grub-upgrade-fallback updated "$([[ "$(debconf grub2/no_efi_extra_removable)" == true ]] && echo skipped || echo updated)"
  else
    check grub-upgrade-fallback updated "$([[ "$(debconf grub2/force_efi_extra_removable)" == true ]] && echo updated || echo skipped)"
  fi
fi
check console-ttyS0 ok "$(grep -q 'console=ttyS0,115200n8' "$GRUB_CFG" && echo ok)"
# GRUB's serial terminal (com0) exists only on x86; arm64 GRUB errors on it at boot.
if [[ $ARCH == arm64 ]]; then
  check grub-no-serial-terminal ok "$(grep -qE '^[[:space:]]*(serial|terminal_(input|output).*serial)' "$GRUB_CFG" && echo 'serial terminal present' || echo ok)"
fi

if [[ ${STATIC_BOOT:-0} == 1 ]]; then
  for l in vmlinuz vmlinuz.old; do   # what the menu entries boot
    check "boot-$l" ok "$([[ -f $(readlink -f "$MNT/boot/$l") ]] && grep -q "linux /boot/$l " "$GRUB_CFG" && echo ok)"
  done
  none grub-packages "GRUB packages or leftovers" boot/grub etc/default/grub etc/grub.d usr/lib/grub usr/sbin/update-grub \
    var/lib/dpkg/info etc/kernel -path '*grub*'
  # Kernel packages recommend GRUB and initramfs-tools; an upgrade must not pull them in.
  check apt-no-recommends ok "$(grep -qrx 'APT::Install-Recommends "false";' "$MNT/etc/apt/apt.conf.d" && echo ok)"
  none initrd "initrd" boot -name 'initrd*'
  # Kernels installed later: only the hook makes boot links, and only to kernels that boot here.
  check boot-links-hook "no ok ok" "$(sed -n 's/^do_symlinks = \([a-z]*\).*/\1/p' "$MNT/etc/kernel-img.conf") $(for d in postinst.d postrm.d; do
    f=$MNT/etc/kernel/$d/00-sal-ami-boot-links; [[ -x $f ]] && cmp -s "$ROOT_DIR/lib/static-boot-links.sh" "$f" && echo ok; done | xargs)"
  # What the kernel needs to reach the root filesystem before it can load a module from it. If a new
  # kernel turns one of these into a module, the image doesn't boot: fail here, not on EC2. The list is the hook's.
  needed=$(sed -n 's/^NEEDED="\(.*\)"$/\1/p' "$ROOT_DIR/lib/static-boot-links.sh"); [[ -n $needed ]] || exit 1
  for config in "$MNT"/boot/config-*; do
    missing=
    for o in $needed; do
      grep -qx "CONFIG_$o=y" "$config" 2>/dev/null || missing+=" $o"
    done
    [[ -z "$missing" ]] && ok kernel-builtin "${config##*/} has the root disk and filesystem drivers" \
      || bad kernel-builtin "not =y in ${config##*/}:$missing"
  done
fi

check ntp-server FallbackNTP=169.254.169.123 \
  "$(grep -hE '^(Fallback)?NTP=' "$MNT"/etc/systemd/timesyncd.conf{,.d/*.conf} 2>/dev/null | xargs)"

# Inode tables marked as zeroed would be trusted to read as zeros, which omitted snapshot blocks
# don't on encrypted volumes (lib/disk.sh).
groups=$(dumpe2fs "${LOOP}p2" 2>/dev/null)
check itable-not-zeroed 0 "$(grep -c '^Group .*ITABLE_ZEROED' <<<"$groups" || true)"

# Nothing in use lies in a block a sparse upload omits. Records the proof publish.sh asks for. Without
# it (exit 3: e.g. a package ships a long run of zeros) the image is still good, so that doesn't fail:
# publish.sh uploads every block.
sparse=0
proof=$(python3 -I "$ROOT_DIR/tests/check-sparse.py" "$IMG" "${IMG%/*}/manifest.json" 2>&1) || sparse=$?
case $sparse in
  0) ok sparse-upload "$proof" ;;
  3) echo "WARN sparse-upload: NOT PROVEN, publish.sh will upload every block of this image"; echo "$proof" ;;
  *) bad sparse-upload "tests/check-sparse.py failed (exit $sparse)"; echo "$proof" ;;
esac
# The same by execution: check the filesystems of a copy with random data in the omitted blocks.
if [[ $sparse == 0 ]]; then
  python3 -I "$ROOT_DIR/tests/check-sparse.py" --scramble "$IMG" "$SCRAMBLED" ${SCRAMBLE_SEED:+"$SCRAMBLE_SEED"}
  SLOOP=$(losetup --find --show --read-only --partscan "$SCRAMBLED")
  udevadm settle
  for c in "scrambled-ext4 e2fsck -fn ${SLOOP}p2" "scrambled-esp fsck.vfat -n ${SLOOP}p1"; do
    read -r name cmd <<<"$c"
    # shellcheck disable=SC2086  # the command and its arguments
    if out=$($cmd 2>&1); then ok "$name" clean; else bad "$name" "$cmd failed"; echo "$out" | head -30; fi
  done
else
  echo "SKIP scrambled-ext4, scrambled-esp: no sparse proof, so no blocks are omitted"
fi

# --- security defaults and build leftovers ----------------------------------
none ssh-host-keys "SSH host keys" etc/ssh -name 'ssh_host_*'
check machine-id empty "$([[ -s "$MNT/etc/machine-id" ]] && echo set || echo empty)"
none dbus-machine-id "dbus machine-id" var/lib/dbus -name machine-id
pw=$(awk -F: '$2 != "*" && $2 !~ /^!/ {print $1}' "$MNT/etc/shadow" | xargs)
[[ -z "$pw" ]] && ok passwords "all locked" || bad passwords "usable or empty password for: $pw"
none authorized-keys "authorized_keys" root home -name 'authorized_keys*'
if [[ $TEST_INIT == sal-init ]]; then
  # Nothing creates the login user at boot, so it is in the image (and "passwords" above covers it).
  check login-user "/home/$TEST_USER" "$(awk -F: -v u="$TEST_USER" '$1 == u {print $6}' "$MNT/etc/passwd")"
  check login-user-locked "!" "$(awk -F: -v u="$TEST_USER" '$1 == u {print substr($2, 1, 1)}' "$MNT/etc/shadow")"
  none home-dirs "other home directories" home -mindepth 1 -maxdepth 1 ! -name "$TEST_USER"
  none sal-init-state "sal-init instance state" var/lib/sal-init -mindepth 1
  none python "Python" usr/bin usr/lib usr/local -name 'python3*' -o -name 'libpython3*'
  none cloud-init "cloud-init" usr/bin etc -maxdepth 1 -name 'cloud*'
else
  none home-dirs "home directories" home -mindepth 1 -maxdepth 1
fi
none shell-history "shell history" root home -name '.*_history'
none cloud-init-state "cloud-init instance state" var/lib/cloud -mindepth 1 -maxdepth 1 -name 'instance*'
none logs "log files" var/log -type f
none tmp "files in /tmp or /var/tmp" tmp var/tmp -mindepth 1
none apt-cache "apt cache files" var/cache/apt -type f
none apt-lists "apt lists" var/lib/apt/lists -type f ! -name lock
none policy-rc "policy-rc.d" usr/sbin -name policy-rc.d
none tmpfiles-mask "build-time tmpfiles.d mask" etc/tmpfiles.d -name static-nodes-permissions.conf
none resolv-conf-backup "resolv.conf of the build host" etc -maxdepth 1 -name '.resolv.conf*'
none config-leftovers "ucf or dpkg copies of config files" etc \( -name '*.ucf-*' -o -name '*.dpkg-*' \)
# Nothing from the build host: /etc/hostname is neutral and neither file names this machine.
check hostname-file localhost "$(cat "$MNT/etc/hostname" 2>/dev/null)"
bh=$(hostname -s 2>/dev/null || true)
if [[ -n "$bh" && "$bh" != localhost ]]; then
  # Drop the canonical ip6-* alias lines first: a build host named "ip6" must not match them.
  hits=$(cat "$MNT/etc/hostname" "$MNT/etc/hosts" | grep -vE '^(::1|fe00::0|ff00::0|ff02::[12])[[:space:]]+ip6-' \
         | grep -iwF -- "$bh" || true)
  check hosts-no-build-host ok "$([[ -z "$hits" ]] && echo ok || echo "'$bh' present")"
else
  ok hosts-no-build-host "build host name is localhost or unset (nothing to compare)"
fi
# Guest microcode is excluded on purpose (see distros/ubuntu/config.sh); catch it creeping back.
mc=$(dpkg-query --root="$MNT" -Wf '${db:Status-Abbrev}${Package}\n' intel-microcode amd64-microcode microcode-initrd 2>/dev/null \
     | awk '/^ii/ {sub(/^ii. ?/, ""); print}' | xargs || true)
[[ -z "$mc" ]] && ok microcode "no guest microcode packages" || bad microcode "installed: $mc"
check sshd-password-auth "PasswordAuthentication no" "$(cat "$MNT"/etc/ssh/sshd_config.d/*.conf 2>/dev/null | grep -m1 -i '^PasswordAuthentication')"

# --- kernel modules (see distros/<distro>/dpkg-kernel-modules.conf) ---------
KVER=$(find "$MNT/usr/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -1)   # newest
MODDIR=$MNT/usr/lib/modules/$KVER
# Required: boot-critical drivers, a sample of what servers use, and what NVIDIA's driver links against. Each
# must be built in or in depmod's index; modules-files checks that what the index names is really there.
missing=
for m in nvme virtio_pci virtio_blk virtio_net virtio_scsi virtio_console ext4 vfat 8250_pci ena \
         efa mlx5_ib ib_umad overlay squashfs fuse xfs btrfs nfs nfsd cifs isofs udf nls_iso8859_1 \
         nf_tables ip_tables br_netfilter ip_vs veth vxlan geneve wireguard bonding macvlan ipvlan tun vrf \
         openvswitch tls sctp dm_crypt dm_thin_pool raid1 loop nbd zram iscsi_tcp ib_iser kvm vhost_net \
         ipmi_si virtio_rng virtio_balloon virtio_gpu video ecc drm_ttm_helper drm_display_helper \
         hid_generic usbhid uhid vhci_hcd ftdi_sio; do
  [[ " ${TEST_NO_MODULES:-} " == *" $m "* ]] && continue   # not in this distro's kernel at all
  modprobe -d "$MNT" -S "$KVER" --show-depends "$m" >/dev/null 2>&1 || missing+=" $m"
done
[[ -z "$missing" ]] && ok modules-required "all present in $KVER" || bad modules-required "missing:$missing"
# Every module and dependency in the index. (modprobe --show-depends succeeds even if a dependency's file is gone.)
missing=$(tr -s ': ' '\n' < "$MODDIR/modules.dep" | sort -u | while read -r f; do
            [[ -z "$f" || -f "$MODDIR/$f" ]] || echo "$f"; done | xargs || true)
[[ -z "$missing" ]] && ok modules-files "all files in modules.dep exist" || bad modules-files "missing: $missing"
# Excluded: at least one representative of each class, so an exclusion that stops matching is noticed.
[[ ! -f $DISTRO_DIR/dpkg-kernel-modules.conf ]] || none modules-excluded "excluded kernel modules" "usr/lib/modules/$KVER" -name '*.ko*' \( \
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
none device-trees "device trees of the arm64 kernel" usr/lib -maxdepth 1 -name 'linux-image-*'
# The man section directories stay, for man page links of update-alternatives; .keep protects them (lib/bootstrap.sh).
missing=
for s in {1..8}; do [[ -f "$MNT/usr/share/man/man$s/.keep" ]] || missing+=" man$s/.keep"; done
[[ -z "$missing" ]] && ok man-dirs "man1 to man8 present" || bad man-dirs "missing in usr/share/man:$missing"
# Exclusions must take the other directories and symlinks along too.
none empty-dirs "empty directories of excluded files" "usr/lib/modules/$KVER/kernel" usr/lib/grub usr/share/man \
  usr/share/locale usr/share/coreutils -mindepth 1 -type d -empty
dangling=   # targets are resolved inside the image, not on this host
while read -r link; do
  p=$link
  while [[ -L "$MNT/$p" ]]; do
    t=$(readlink "$MNT/$p"); if [[ $t == /* ]]; then p=$t; else p=$(dirname "$p")/$t; fi
  done
  [[ -e "$MNT/$p" ]] || dangling+=" $link"
done < <(cd "$MNT" && find usr/share/{doc,man,locale} usr/lib/modules -type l)
[[ -z "$dangling" ]] && ok symlinks "none dangling in usr/share/{doc,man,locale} and usr/lib/modules" || bad symlinks "dangling:$dangling"
# No kept module may need an excluded one. A distro without an exceptions file has no exceptions.
ALLOW=${DISTRO_DIR#"$ROOT_DIR/"}/kernel-modules-dangling
allow_file=$ROOT_DIR/$ALLOW; excepted=", or listed in $ALLOW"
[[ -f "$allow_file" ]] || { allow_file=/dev/null; excepted=; }
if out=$("$ROOT_DIR/tests/module-deps.sh" "$MODDIR" "$allow_file" 2>&1); then
  ok module-deps "all dependencies present$excepted"
else
  bad module-deps "$(wc -l <<<"$out") kept module(s) need one that isn't installed:"
  # shellcheck disable=SC2001  # indents every line
  sed 's/^/  /' <<<"$out"
  echo "  If a server may load it, re-include what it needs in ${DISTRO_DIR#"$ROOT_DIR/"}/dpkg-kernel-modules.conf;"
  echo "  if it drives hardware EC2 doesn't have, add a line to $ALLOW."
fi
echo "INFO modules: $(find "$MODDIR" -name '*.ko*' | wc -l) files, $(du -sm "$MODDIR" | cut -f1) MiB"
if [[ ${STATIC_BOOT:-0} == 0 ]]; then   # otherwise there is no initrd (bootloader_install_static)
  # initramfs_config's hook (lib/bootloader.sh) ran: every module it lists is in the initrd, or built in. A boot
  # test covers only the disk it boots from.
  lsinitramfs "$MNT/boot/initrd.img-$KVER" > "$TMP/initrd" || true   # unreadable: fails below
  missing=
  present=
  for m in nvme virtio_pci virtio_blk virtio_scsi ena ext4 xfs btrfs; do
    if grep -q "/$m\.ko$" "$MODDIR/modules.builtin"; then continue; fi
    if grep -qE "/$m\.ko(\.|$)" "$TMP/initrd"; then present+=" $m"; else missing+=" $m"; fi
  done
  [[ -z "$missing" ]] && ok initrd-modules "$(xargs <<<"$present") (others built in)" || bad initrd-modules "not in the initrd:$missing"
  # MODULES=list took effect: about 10 modules, against 300 or more with initramfs-tools' default (most).
  n=$(grep -cE '\.ko(\.|$)' "$TMP/initrd" || true)
  [[ $n -le 50 ]] && ok initrd-reduced "$n modules <= 50" || bad initrd-reduced "$n modules > 50 (MODULES=list not in effect?)"
  echo "INFO initrd: $(( $(stat -c %s "$MNT/boot/initrd.img-$KVER") / 1048576 )) MiB"
fi

# --- size budget ------------------------------------------------------------
read -r used avail < <(df -m --output=used,avail "$MNT" | tail -1)
[[ -n "$MAX_USED_MIB" ]] || MAX_USED_MIB=$(awk -v r="$RELEASE" -v a="$ARCH" '$1 == r && $2 == a {print $3}' "$ROOT_DIR/$BUDGETS" || true)
if [[ ! $MAX_USED_MIB =~ ^[0-9]+$ ]]; then
  bad root-used "$used MiB, but no single numeric budget: add one line '$RELEASE $ARCH <max-used-MiB>' to $BUDGETS"
elif [[ $used -le $MAX_USED_MIB ]]; then
  ok root-used "$used MiB <= $MAX_USED_MIB MiB"
else
  bad root-used "$used MiB > budget $MAX_USED_MIB MiB ($BUDGETS)"
fi
[[ $avail -ge $MIN_FREE_MIB ]] && ok root-free "$avail MiB >= $MIN_FREE_MIB MiB" \
  || bad root-free "$avail MiB < $MIN_FREE_MIB MiB needed for apt upgrade"

[[ $FAILS -eq 0 ]] && echo "IMAGE CHECKS PASSED" || echo "IMAGE CHECKS FAILED: $FAILS"
exit $(( FAILS > 0 ))
