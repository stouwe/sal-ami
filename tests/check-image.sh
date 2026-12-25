#!/bin/bash
# Static checks on a built image, no boot: boot config, build leftovers, kernel modules, SBOM, size budget.
# The image is attached read-only. Every check runs; exits non-zero if any failed.
# Usage: tests/check-image.sh <distro> <release> <arch>
# Env:   OUT_DIR (build directory, default out/<distro>-<release>-<arch>),
#        SCRAMBLE_SEED (random data of the scrambled copy, default random),
#        MAX_USED_MIB (root fs used) and MIN_FREE_MIB (root fs free): override distros/<distro>/size-budgets
set -euo pipefail

DISTRO=${1:?usage: $0 <distro> <release> <arch>}; RELEASE=${2:?}; ARCH=${3:?}
[[ $EUID -eq 0 ]] || exec sudo OUT_DIR="${OUT_DIR:-}" SCRAMBLE_SEED="${SCRAMBLE_SEED:-}" \
  MAX_USED_MIB="${MAX_USED_MIB:-}" MIN_FREE_MIB="${MIN_FREE_MIB:-}" "$0" "$@"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMG="${OUT_DIR:-$ROOT_DIR/out/$DISTRO-$RELEASE-$ARCH}/image.raw"
MAX_USED_MIB=${MAX_USED_MIB:-}            # empty: the image's line in $BUDGETS
BUDGETS=distros/$DISTRO/size-budgets
MIN_FREE_MIB=${MIN_FREE_MIB:-}            # empty: what upgrades need according to $BUDGETS, plus UPGRADE_RESERVE_MIB
[[ -f "$IMG" ]] || { echo "missing $IMG; run build.sh first" >&2; exit 1; }
DISTRO_DIR=$ROOT_DIR/distros/$DISTRO       # as in build.sh: a config may point it at the distro it builds on
# Sets TEST_*: what this distro's image is expected to look like.
# shellcheck source=/dev/null
source "$ROOT_DIR/distros/$DISTRO/config.sh"
DNF=; [[ ${PACKAGE_FAMILY:-apt} != dnf ]] || DNF=1
case "$ARCH" in amd64) EFI_BIN=BOOTX64.EFI ;; arm64) EFI_BIN=BOOTAA64.EFI ;; *) exit 1 ;; esac

MNT=$(mktemp -d); TMP=$(mktemp -d); LOOP=; SLOOP=
SCRAMBLED=${IMG%/*}/scrambled-check.raw   # 1 GiB: next to the image, not on /tmp
# shellcheck disable=SC2329  # invoked by the EXIT trap
cleanup() {
  local d
  set +e
  for d in proc run dev; do mountpoint -q "$MNT/$d" && umount "$MNT/$d"; done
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
mount -o ro,tz=UTC "${LOOP}p1" "$MNT/boot/efi"

FAILS=0
ok()  { echo "PASS $1: $2"; }
bad() { echo "FAIL $1: $2"; FAILS=$((FAILS + 1)); }
check() { [[ "$3" == "$2" ]] && ok "$1" "$3" || bad "$1" "got '$3', want '$2'"; }
# shellcheck source=tests/content-checks.sh
source "$ROOT_DIR/tests/content-checks.sh"

# --- disk and boot config ---------------------------------------------------
check image-size 1073741824 "$(stat -c %s "$IMG")"
check esp-type C12A7328-F81F-11D2-BA4B-00A0C93EC93B "$(sgdisk -i 1 "$LOOP" | awk '/Partition GUID code/ {print $4}')"
# lib/disk.sh: on a volume of the image's size, systemd-repart fails if the root partition ends within a 4 KiB block.
check root-end-aligned 0 "$(( ($(sgdisk -i 2 "$LOOP" | awk '/Last sector/ {print $3}') + 1) % 8 ))"
if [[ $ARCH == amd64 ]]; then   # GRUB for legacy BIOS (lib/bootloader.sh): boot code in the MBR, the rest in partition 3
  check partitions "1 2 3" "$(sgdisk -p "$LOOP" | awk '$1 ~ /^[0-9]+$/ {print $1}' | xargs)"
  check bios-boot-type 21686148-6449-6E6F-744E-656564454649 "$(sgdisk -i 3 "$LOOP" | awk '/Partition GUID code/ {print $4}')"
  check bios-boot-sectors "34 1023" "$(sgdisk -i 3 "$LOOP" | awk '/^(First|Last) sector/ {print $3}' | xargs)"
  # The sector each part loads the next from.
  check bios-boot-code "GRUB 34" "$(head -c 440 "$LOOP" | grep -aqF GRUB && echo GRUB) $(od -An -tu8 -j 92 -N 8 "$LOOP" | xargs)"
  check bios-core-image 35 "$(od -An -tu8 -j $((34 * 512 + 500)) -N 8 "$LOOP" | xargs)"
else
  check partitions "1 2" "$(sgdisk -p "$LOOP" | awk '$1 ~ /^[0-9]+$/ {print $1}' | xargs)"
fi
ROOT_UUID=$(blkid -s UUID -o value "${LOOP}p2"); EFI_UUID=$(blkid -s UUID -o value "${LOOP}p1")
check fstab-root "UUID=$ROOT_UUID" "$(awk '$2 == "/" {print $1}' "$MNT/etc/fstab")"
check fstab-esp "UUID=$EFI_UUID" "$(awk '$2 == "/boot/efi" {print $1}' "$MNT/etc/fstab")"
# STATIC_BOOT (lib/bootloader.sh): the only GRUB config is on the ESP, and the root is found by partition GUID.
ESP_CFG=$MNT/boot/efi/EFI/BOOT/grub.cfg
if [[ -n $DNF ]]; then   # Amazon's GRUB has another place for its config, and the kernel arguments are in the boot entries (lib/dnf.sh)
  GRUB_CFG=$TMP/boot-entries ROOT_ARG="root=UUID=$ROOT_UUID" ESP_SEARCH=$ROOT_UUID ESP_CFG=$MNT/boot/efi/EFI/amzn/grub.cfg
  cat "$MNT"/boot/loader/entries/*.conf > "$GRUB_CFG" || true
  # One kernel, with the arguments that those of upgrades get too, and no menu entry chosen beforehand.
  check boot-entries "options $(cat "$MNT/etc/kernel/cmdline")" "$(grep '^options' "$GRUB_CFG" || true)"
  check boot-entries-pending "" "$(find "$MNT/boot/loader/entries" -mindepth 1 ! -name '*.conf' -printf '%f ')"
  check grub-reads-entries "blscfg" "$(grep -x blscfg "$MNT/boot/grub2/grub.cfg" || true)"
  check grub-no-saved-entry "" "$(grep -a '^saved_entry' "$MNT/boot/grub2/grubenv" 2>/dev/null || true)"
elif [[ ${STATIC_BOOT:-0} == 0 ]]; then
  GRUB_CFG=$MNT/boot/grub/grub.cfg ROOT_ARG="root=UUID=$ROOT_UUID" ESP_SEARCH=$EFI_UUID
else
  GRUB_CFG=$MNT/boot/efi/EFI/BOOT/grub.cfg ROOT_ARG="root=PARTUUID=$(blkid -s PARTUUID -o value "${LOOP}p2")" ESP_SEARCH=$ROOT_UUID
fi
check grub-root-uuid ok "$(grep -q "$ROOT_ARG" "$GRUB_CFG" && echo ok)"
check grub-no-devpath ok "$(grep -q 'root=/dev/' "$GRUB_CFG" && echo 'root=/dev/ present' || echo ok)"
check grub-no-other-uuid ok "$(grep -oE 'root=(PART)?UUID=[^ ]*' "$GRUB_CFG" | grep -vxF "$ROOT_ARG" | head -1 || echo ok)"
check efi-removable present "$([[ -f "$MNT/boot/efi/EFI/BOOT/$EFI_BIN" ]] && echo present)"
check efi-grub-search ok "$(grep -q "search .*--fs-uuid --set=root $ESP_SEARCH" "$ESP_CFG" 2>/dev/null && echo ok)"
if [[ ${STATIC_BOOT:-0} == 0 && -z $DNF ]]; then   # a static-boot image has no GRUB package to upgrade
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

# --- reproducible ids and times (lib/inputs.sh, lib/disk.sh) -----------------
MANIFEST=${IMG%/*}/manifest.json
if [[ $(jq .reproducible "$MANIFEST") == true ]]; then
  # shellcheck source=lib/inputs.sh
  source "$ROOT_DIR/lib/inputs.sh"
  guid() { sgdisk -i "$1" "$LOOP" | awk '/Partition unique GUID/ {print tolower($4)}'; }
  seed=$(dumpe2fs -h "${LOOP}p2" 2>/dev/null | awk '/^Directory Hash Seed/ {print $4}')
  got="$(sgdisk -p "$LOOP" | awk '/^Disk identifier/ {print tolower($4)}') $(guid 1) $(guid 2) $EFI_UUID $ROOT_UUID $seed"
  got_bios=$([[ $ARCH != amd64 ]] || guid 3)
  want=$(image_ids "$(jq -r .build_id "$MANIFEST")"; echo "$DISK_GUID $ESP_PARTUUID $ROOT_PARTUUID $EFI_UUID $ROOT_UUID $HASH_SEED")
  want_bios=$([[ $ARCH != amd64 ]] || { image_ids "$(jq -r .build_id "$MANIFEST")"; echo "$BIOS_PARTUUID"; })
  check ids-from-build-id "$want $want_bios" "$got $got_bios"
  epoch=$(SNAPSHOT=$(jq -r .snapshot "$MANIFEST"); snapshot_time)
  check password-dates "" "$(awk -F: -v day=$((epoch / 86400)) '$3 > day {print $1}' "$MNT/etc/shadow" | xargs)"
  [[ -n $DNF ]] || check debconf-random-names "" "$(grep -oE '/tmp/[^ ]*\.[A-Za-z0-9]{6,}$' "$MNT/var/cache/debconf/config.dat" | head -3 | xargs)"
  # FAT has no change time, and only the day of the last access.
  check file-times "" "$({ find "$MNT" -xdev ! -path "$MNT/boot/efi" -printf '%T@ %A@ %C@ /%P\n'; find "$MNT/boot/efi" -mindepth 1 -printf "%T@ $epoch $epoch /boot/efi/%P\n"; } |
    awk -v e="$epoch" '$1 > e || $2 != e || $3 != e' | head -5)"
  check superblock-times "$(LC_ALL=C date -u -d "@$epoch" '+%a %b %e %T %Y')" \
    "$(TZ=UTC LC_ALL=C dumpe2fs -h "${LOOP}p2" 2>/dev/null | sed -nE 's/^(Filesystem created|Last write time|Last checked): +//p' | sort -u)"
  # What mke2fs wrote, in KiB, depends on the filesystem of the build's directory (lib/disk.sh). The superblock and its copies.
  check superblock-lifetime-writes "5 superblocks" "$(for b in 0 32768 98304 163840 229376; do
    LC_ALL=C dumpe2fs -h -o "superblock=$b" -o blocksize=4096 "${LOOP}p2" 2>/dev/null | grep -E '^(Lifetime writes|Filesystem UUID)'
  done | awk '/^Lifetime/ {print} /^Filesystem/ {n++} END {print n " superblocks"}')"
else
  echo "SKIP ids and times: not a reproducible image (built without SNAPSHOT, or with an e2fsprogs before 1.47.1)"
fi

# --- SBOM (lib/sbom.py) --------------------------------------------------------
# shellcheck disable=SC2153  # GRUB_PKG is the config's
if out=$(python3 -I "$ROOT_DIR/tests/check-sbom.py" "${IMG%/*}/sbom.spdx.json" "$MANIFEST" "$MNT" "$GRUB_PKG" 2>&1); then ok sbom "$out"; else bad sbom "$out"; fi

if [[ ${STATIC_BOOT:-0} == 1 ]]; then
  for l in vmlinuz vmlinuz.old; do   # what the menu entries boot
    check "boot-$l" ok "$([[ -f $(readlink -f "$MNT/boot/$l") ]] && grep -q "linux /boot/$l " "$GRUB_CFG" && echo ok)"
  done
  # Kernel packages recommend GRUB and initramfs-tools; an upgrade must not pull them in.
  check apt-no-recommends ok "$(grep -qrx 'APT::Install-Recommends "false";' "$MNT/etc/apt/apt.conf.d" && echo ok)"
  # Kernels installed later: only the hook makes boot links, and only to kernels that boot here.
  check boot-links-hook "no ok ok" "$(sed -n 's/^do_symlinks = \([a-z]*\).*/\1/p' "$MNT/etc/kernel-img.conf") $(for d in postinst.d postrm.d; do
    f=$MNT/etc/kernel/$d/00-sal-ami-boot-links; [[ -x $f ]] && cmp -s "$ROOT_DIR/lib/static-boot-links.sh" "$f" && echo ok; done | xargs)"
  # What the kernel needs to reach the root filesystem before it can load a module from it. If a new
  # kernel turns one of these into a module, the image doesn't boot: fail here, not on EC2. The list is the hook's.
  # So is what this image does without, if anything: the hook must have the same settings as this repository.
  check boot-links-conf "${STATIC_BOOT_CONF:-none}" "$(cat "$MNT/etc/kernel/sal-ami-boot-links.conf" 2>/dev/null || echo none)"
  needed=$(sed -n 's/^NEEDED="\(.*\)"$/\1/p' "$ROOT_DIR/lib/static-boot-links.sh"); [[ -n $needed ]] || exit 1
  without=$(sed -n 's/^WITHOUT=//p' <<<"${STATIC_BOOT_CONF:-}")
  for config in "$MNT"/boot/config-*; do
    missing=
    for o in $needed; do
      [[ " $without " != *" $o "* ]] || continue
      grep -qx "CONFIG_$o=y" "$config" 2>/dev/null || missing+=" $o"
    done
    [[ -z "$missing" ]] && ok kernel-builtin "${config##*/} has the root disk and filesystem drivers" \
      || bad kernel-builtin "not =y in ${config##*/}:$missing"
    # systemd needs a /dev when it starts. A kernel that doesn't mount it by itself has to be told to, in every entry.
    grep -qx CONFIG_DEVTMPFS_MOUNT=y "$config" 2>/dev/null ||
      check devtmpfs-mount-arg "" "$(awk '$1 == "linux" && !/ devtmpfs\.mount=1( |$)/' "$GRUB_CFG")"
  done
fi

if [[ -n $DNF ]]; then   # amazon-chrony-config
  check ntp-server 169.254.169.123 "$(grep -rhoE '^(server|pool) 169.254.169.123' "$MNT"/etc/chrony.* "$MNT/usr/share/amazon-chrony-config" 2>/dev/null | awk '{print $2}' | sort -u)"
else
  check ntp-server FallbackNTP=169.254.169.123 \
    "$(grep -hE '^(Fallback)?NTP=' "$MNT"/etc/systemd/timesyncd.conf{,.d/*.conf} 2>/dev/null | xargs)"
fi

# No waits at boot that have no use on EC2 (bootstrap_boot_time in lib/bootstrap.sh). The guest checks look at the network
# interface's setting. Here only what goes unnoticed in QEMU.
if [[ $TEST_INIT == cloud-init ]]; then
  check hotplug-settle 1 "$(grep -c '^ExecStartPre=.*udevadm settle' "$MNT/etc/systemd/system/cloud-init-hotplugd.socket.d/60-sal-ami.conf" 2>/dev/null)"
fi
unit=ec2-instance-connect-harvest-hostkeys.service
[[ ! -f "$MNT/usr/lib/systemd/system/$unit" ]] ||
  check harvest-hostkeys Type=exec "$(grep -h '^Type=' "$MNT/usr/lib/systemd/system/$unit" "$MNT/etc/systemd/system/$unit.d/"*.conf 2>/dev/null | tail -n 1)"
# systemd's ConditionNeedsUpdate: a stamp older than the directory /usr makes the first boot redo work of the build
# (finalize_cleanup in lib/finalize.sh). A build step after it that adds something to /usr does that. Debian 12 has no
# units that redo such work, nor the program that writes the stamps.
dirs=(etc var); [[ -x "$MNT/usr/lib/systemd/systemd-update-done" || -f "$MNT/usr/lib/systemd/system/ldconfig.service" ]] || dirs=()
for dir in "${dirs[@]}"; do
  check "$dir-up-to-date" ok "$(if [[ ! -f "$MNT/$dir/.updated" ]]; then echo "no /$dir/.updated"
    elif [[ "$MNT/usr" -nt "$MNT/$dir/.updated" ]]; then echo "/usr is newer than /$dir/.updated"; else echo ok; fi)"
done

# Inode tables marked as zeroed would be trusted to read as zeros, which omitted snapshot blocks
# don't on encrypted volumes (lib/disk.sh).
groups=$(dumpe2fs "${LOOP}p2" 2>/dev/null)
check itable-not-zeroed 0 "$(grep -c '^Group .*ITABLE_ZEROED' <<<"$groups" || true)"
# The features don't depend on the build host's mke2fs.conf, and an e2fsck before 1.47.0 can repair the filesystem
# (lib/disk.sh).
check ext4-features "has_journal ext_attr resize_inode dir_index filetype extent 64bit flex_bg sparse_super large_file huge_file dir_nlink extra_isize metadata_csum" \
  "$(sed -n 's/^Filesystem features: *//p' <<<"$groups")"

# Nothing in use lies in a block a sparse upload omits. Records the proof publish.sh asks for. Without
# it (exit 3: e.g. a package ships a long run of zeros) the image is still good, so that doesn't fail:
# publish.sh uploads every block. Exit 4: something is left in unused space, which would be published with the image.
sparse=0
proof=$(python3 -I "$ROOT_DIR/tests/check-sparse.py" "$IMG" "${IMG%/*}/manifest.json" 2>&1) || sparse=$?
case $sparse in
  0) ok sparse-upload "$proof" ;;
  3) echo "WARN sparse-upload: NOT PROVEN, publish.sh will upload every block of this image"; echo "$proof" ;;
  4) bad unused-space "not all zero"; echo "$proof" ;;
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
if [[ -n $DNF ]]; then
  none dnf-cache "dnf cache files" var/cache/dnf -mindepth 1
  none rpm-leftovers "rpm copies of config files" etc usr boot \( -name '*.rpmnew' -o -name '*.rpmsave' -o -name '*.rpmorig' \)
  none rpm-wal "write-ahead logs of the package databases, without which only root can read them" var/lib/rpm var/lib/dnf \( -name '*-wal' -o -name '*-shm' \)
  none rpm-root-gnupg "keyrings of the build" root -name '.gnupg'
fi
none apt-cache "apt cache files" var/cache/apt -type f
none apt-lists "apt lists" var/lib/apt/lists -type f ! -name lock
none policy-rc "policy-rc.d" usr/sbin -name policy-rc.d
none tmpfiles-mask "build-time tmpfiles.d mask" etc/tmpfiles.d -name static-nodes-permissions.conf
none resolv-conf-backup "resolv.conf of the build host" etc -maxdepth 1 -name '.resolv.conf*'
none config-leftovers "ucf or dpkg copies of config files" etc \( -name '*.ucf-*' -o -name '*.dpkg-*' \)
# Nothing from the build host: /etc/hostname is neutral and neither file names this machine.
f=$DISTRO_DIR/pyc-without-source; [[ -f $f ]] || f=
if out=$(python3 -I "$ROOT_DIR/tests/check-pyc.py" "$MNT" ${f:+"$f"}); then ok python-bytecode "$out"; else bad python-bytecode "$out"; fi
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
# CPU microcode is left out on purpose (see distros/ubuntu/config.sh); catch it creeping back.
if [[ -n $DNF ]]; then   # the kernel requires the packages, but their files are left out (netsharedpath)
  mc=$(find "$MNT"/{usr/,}lib/firmware/{intel,amd}-ucode -type f 2>/dev/null | head -n 3 | xargs || true)
else
  mc=$(dpkg-query --root="$MNT" -Wf '${db:Status-Abbrev}${Package}\n' intel-microcode amd64-microcode microcode-initrd 2>/dev/null \
       | awk '/^ii/ {sub(/^ii. ?/, ""); print}' | xargs || true)
fi
[[ -z "$mc" ]] && ok microcode "no CPU microcode" || bad microcode "installed: $mc"
if [[ -n $DNF ]]; then   # Amazon's own files say so: what sshd makes of them. It wants a host key, and /dev/null.
  mount -t tmpfs tmpfs "$MNT/run"; mount --bind /dev "$MNT/dev"
  ssh-keygen -q -t ed25519 -N '' -f "$MNT/run/key"
  check sshd-password-auth "passwordauthentication no kbdinteractiveauthentication no" \
    "$(chroot "$MNT" /usr/sbin/sshd -T -h /run/key 2>&1 | grep -E '^(password|kbdinteractive)authentication ' | xargs)"
  umount "$MNT/dev" "$MNT/run"
else
  check sshd-password-auth "PasswordAuthentication no" "$(cat "$MNT"/etc/ssh/sshd_config.d/*.conf 2>/dev/null | grep -m1 -i '^PasswordAuthentication')"
fi

# --- SELinux (dnf_label in lib/dnf.sh) -----------------------------------------
if [[ -n $DNF ]]; then
  check selinux-mode SELINUX=permissive "$(grep '^SELINUX=' "$MNT/etc/selinux/config")"
  # Every file has a label (what the kernel shows for one without isn't in its attributes), and it is the one of the policy.
  check selinux-unlabelled "" "$(python3 -I - "$MNT" <<'EOPY'
import os, sys
root = sys.argv[1]
bad = []
for directory, dirs, files in os.walk(root):
    dirs[:] = [d for d in dirs if not os.path.ismount(os.path.join(directory, d))]
    for p in [directory, *(os.path.join(directory, f) for f in files), *(p for d in dirs if os.path.islink(p := os.path.join(directory, d)))]:
        if "security.selinux" not in os.listxattr(p, follow_symlinks=False):
            bad.append(p[len(root):] or "/")
print(*bad[:5])
EOPY
)"
  mount -t proc proc "$MNT/proc"   # setfiles reads /proc/mounts
  labels() { chroot "$MNT" setfiles -n -v -F "$@" 2>&1 || echo "setfiles: exit $?"; }
  contexts=/etc/selinux/targeted/contexts/files/file_contexts
  # A kernel's files with a second name in /boot (30-sal-ami.install) have the label for that name.
  out=$(labels "$contexts" /boot; labels -e /boot -e /proc "$contexts" / |
    grep -vE '^Would relabel /usr/lib/modules/[^/]+/(vmlinuz|System\.map|config) from ' || true)
  umount "$MNT/proc"
  [[ -z $out ]] && ok selinux-labels "as the policy says" || bad selinux-labels "$(head -n 5 <<<"$out")"
fi

# --- kernel modules, excluded files, initrd ----------------------------------
KVER=$(find "$MNT/usr/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -1)   # newest
content_checks "$KVER" "$ROOT_DIR" "${DISTRO_DIR##*/}" "${TEST_NO_MODULES:-}"

# --- size budget ------------------------------------------------------------
read -r used avail < <(df -m --output=used,avail "$MNT" | tail -1)
budget() { awk -v r="$RELEASE" -v a="$ARCH" -v c="$1" '$1 == r && $2 == a {print $c}' "$ROOT_DIR/$BUDGETS" || true; }  # <column>
[[ -n "$MAX_USED_MIB" ]] || MAX_USED_MIB=$(budget 3)
if [[ ! $MAX_USED_MIB =~ ^[0-9]+$ ]]; then
  bad root-used "$used MiB, but no single numeric budget: add one line '$RELEASE $ARCH <max-used-MiB> <upgrade-MiB>' to $BUDGETS"
elif [[ $used -le $MAX_USED_MIB ]]; then
  ok root-used "$used MiB <= $MAX_USED_MIB MiB"
else
  bad root-used "$used MiB > budget $MAX_USED_MIB MiB ($BUDGETS)"
fi
# Enough for repeated kernel upgrades (doc/upgrade-test.md)?
if [[ -z "$MIN_FREE_MIB" ]]; then
  need=$(budget 4); need=${need#\~}   # ~: estimated
  [[ ! $need =~ ^[0-9]+$ ]] || MIN_FREE_MIB=$((need + UPGRADE_RESERVE_MIB))
fi
if [[ ! $MIN_FREE_MIB =~ ^[0-9]+$ ]]; then
  bad root-free "$avail MiB, but no single number <upgrade-MiB> for $RELEASE $ARCH in $BUDGETS"
elif [[ $avail -ge $MIN_FREE_MIB ]]; then
  ok root-free "$avail MiB >= $MIN_FREE_MIB MiB"
else
  bad root-free "$avail MiB < $MIN_FREE_MIB MiB, so repeated kernel upgrades may not fit ($BUDGETS)"
fi

[[ $FAILS -eq 0 ]] && echo "IMAGE CHECKS PASSED" || echo "IMAGE CHECKS FAILED: $FAILS"
exit $(( FAILS > 0 ))
