#!/bin/bash
# Static checks on a built image, no boot: boot config, build leftovers, kernel modules, size budget.
# The image is attached read-only. Every check runs; exits non-zero if any failed.
# Usage: tests/check-image.sh <distro> <release> <arch>
# Env:   MAX_USED_MIB (root fs used, default from distros/<distro>/size-budgets), MIN_FREE_MIB (root fs free, default 300)
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}; RELEASE=${2:?}; ARCH=${3:?}
[[ $EUID -eq 0 ]] || exec sudo MAX_USED_MIB="${MAX_USED_MIB:-}" MIN_FREE_MIB="${MIN_FREE_MIB:-}" "$0" "$@"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMG="$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH/image.raw"
MAX_USED_MIB=${MAX_USED_MIB:-}            # empty: the image's line in $BUDGETS
BUDGETS=distros/$DISTRO/size-budgets
MIN_FREE_MIB=${MIN_FREE_MIB:-300}
[[ -f "$IMG" ]] || { echo "missing $IMG; run build.sh first" >&2; exit 1; }
# Sets TEST_*: what this distro's image is expected to look like.
# shellcheck source=/dev/null
source "$ROOT_DIR/distros/$DISTRO/config.sh"
case "$ARCH" in amd64) EFI_BIN=BOOTX64.EFI ;; arm64) EFI_BIN=BOOTAA64.EFI ;; *) exit 1 ;; esac

MNT=$(mktemp -d); TMP=$(mktemp -d); LOOP=
# shellcheck disable=SC2317  # invoked by the EXIT trap
cleanup() {
  set +e
  mountpoint -q "$MNT/boot/efi" && umount "$MNT/boot/efi"
  mountpoint -q "$MNT" && umount "$MNT"
  [[ -n "$LOOP" ]] && losetup -d "$LOOP"
  rmdir "$MNT"; rm -rf "$TMP"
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
check console-ttyS0 ok "$(grep -q 'console=ttyS0,115200n8' "$GRUB_CFG" && echo ok)"
# GRUB's serial terminal (com0) exists only on x86; arm64 GRUB errors on it at boot.
if [[ $ARCH == arm64 ]]; then
  check grub-no-serial-terminal ok "$(grep -qE '^[[:space:]]*(serial|terminal_(input|output).*serial)' "$GRUB_CFG" && echo 'serial terminal present' || echo ok)"
fi

if [[ ${STATIC_BOOT:-0} == 1 ]]; then
  for l in vmlinuz vmlinuz.old; do   # what the menu entries boot; kept current by linux-base
    check "boot-$l" ok "$([[ -f $(readlink -f "$MNT/boot/$l") ]] && grep -q "linux /boot/$l " "$GRUB_CFG" && echo ok)"
  done
  none grub-packages "GRUB packages or leftovers" boot/grub etc/default/grub etc/grub.d usr/lib/grub usr/sbin/update-grub \
    var/lib/dpkg/info/grub* etc/kernel/*/*grub* -maxdepth 0
  # Kernel packages recommend GRUB and initramfs-tools; an upgrade must not pull them in.
  check apt-no-recommends ok "$(grep -qrx 'APT::Install-Recommends "false";' "$MNT/etc/apt/apt.conf.d" && echo ok)"
  none initrd "initrd" boot -name 'initrd*' ! -type l   # linux-base makes dangling /boot/initrd.img links
  # What the kernel needs to reach the root filesystem before it can load a module from it. If a new
  # kernel turns one of these into a module, the image doesn't boot: fail here, not on EC2.
  for config in "$MNT"/boot/config-*; do
    missing=
    for o in PCI ACPI BLK_DEV_NVME VIRTIO_PCI VIRTIO_BLK EFI_PARTITION EXT4_FS DEVTMPFS DEVTMPFS_MOUNT; do
      grep -qx "CONFIG_$o=y" "$config" 2>/dev/null || missing+=" $o"
    done
    [[ -z "$missing" ]] && ok kernel-builtin "${config##*/} has the root disk and filesystem drivers" \
      || bad kernel-builtin "not =y in ${config##*/}:$missing"
  done
fi

check ntp-server FallbackNTP=169.254.169.123 \
  "$(grep -hE '^(Fallback)?NTP=' "$MNT"/etc/systemd/timesyncd.conf{,.d/*.conf} 2>/dev/null | xargs)"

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
# Required: boot-critical drivers, then a sample of what servers use. --show-depends resolves all
# dependencies through modules.dep and modules.builtin, for the image's kernel; the files must exist too.
missing=
for m in nvme virtio_pci virtio_blk virtio_net virtio_scsi virtio_console ext4 vfat 8250_pci ena \
         efa mlx5_ib ib_umad overlay squashfs fuse xfs btrfs nfs nfsd cifs isofs udf nls_iso8859_1 \
         nf_tables ip_tables br_netfilter ip_vs veth vxlan geneve wireguard bonding macvlan ipvlan tun vrf \
         openvswitch tls sctp dm_crypt dm_thin_pool raid1 loop nbd zram iscsi_tcp ib_iser kvm vhost_net \
         ipmi_si virtio_rng virtio_balloon virtio_gpu drm_display_helper; do
  [[ " ${TEST_NO_MODULES:-} " == *" $m "* ]] && continue   # not in this distro's kernel at all
  if out=$(modprobe -d "$MNT" -S "$KVER" --show-depends "$m" 2>&1); then
    while read -r verb file _; do
      if [[ $verb == insmod && ! -f $file ]]; then missing+=" $m(${file##*/})"; fi
    done <<<"$out"
  else missing+=" $m"; fi
done
[[ -z "$missing" ]] && ok modules-required "all resolvable for $KVER" || bad modules-required "missing:$missing"
# Excluded: at least one representative of each class, so an exclusion that stops matching is noticed.
[[ ! -f $ROOT_DIR/distros/$DISTRO/dpkg-kernel-modules.conf ]] || none modules-excluded "excluded kernel modules" "usr/lib/modules/$KVER" -name '*.ko*' \( \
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
dangling=$(export LC_ALL=C; cd "$MODDIR"; find . -name '*.ko*' -print0 | xargs -0 modinfo -F name | sort -u > "$TMP/have"
  sed 's|.*/||; s|\.ko.*||; y|-|_|' modules.builtin >> "$TMP/have"; sort -u -o "$TMP/have" "$TMP/have"
  find . -name '*.ko*' -print0 | xargs -0 modinfo -F depends | tr ',' '\n' | tr - _ | grep . | sort -u | comm -23 - "$TMP/have" | xargs)
echo "INFO modules: $(find "$MODDIR" -name '*.ko*' | wc -l) files, $(du -sm "$MODDIR" | cut -f1) MiB; excluded modules some kept ones depend on: ${dangling:-none}"
[[ ${STATIC_BOOT:-0} == 1 ]] || echo "INFO initrd: $(( $(stat -c %s "$MNT/boot/initrd.img-$KVER") / 1048576 )) MiB"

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
