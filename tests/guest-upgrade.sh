#!/bin/bash
# The upgrade test's steps inside the guest: tests/boot.sh sends tests/content-checks.sh and this script to
# a root shell over SSH when UPGRADE=1 (doc/upgrade-test.md). RESULT lines are what boot.sh reports.
# Usage: bash -s -- upgrade <live|YYYYMMDDTHHMMSSZ> <min-free-mib>   to the live mirror or a snapshot of it
#        bash -s -- flood                                            fill the journal, right after the first boot
#        bash -s -- verify <repo dir> <distro> <modules-not-built>   after a reboot
#        bash -s -- autoremove                                       last
# Env:   STATIC_BOOT=1: an image without initrds, where GRUB boots the link /boot/vmlinuz (doc/nano.md)
set -uo pipefail
STEP=$1
export DEBIAN_FRONTEND=noninteractive LC_ALL=C
FAILS=0
ok()   { echo "PASS $1: $2"; }
bad()  { echo "FAIL $1: $2"; FAILS=$((FAILS + 1)); }
check() { [[ "$3" == "$2" ]] && ok "$1" "$3" || bad "$1" "got '$3', want '$2'"; }

# What df calls available. Root, and so dpkg, can also use the 1% (10 MiB) ext4 reserves.
free_mib() { df -m --output=avail / | tail -1 | tr -d ' '; }
kernels()  { find /boot -name 'vmlinuz-*' -printf '%f\n' | sed 's/^vmlinuz-//' | sort -V; }
packages() { dpkg-query -Wf '${db:Status-Abbrev}\t${Package}:${Architecture}\t${Version}\n' | awk -F'\t' -v OFS='\t' '$1 ~ /^ii/ {print $2, $3}' | sort; }

# Where the space goes that isn't installed packages, in MiB.
space() {
  local d out=''
  for d in /var/lib/apt/lists /var/cache/apt /var/log/journal /boot /usr/lib/modules; do out+=" $d $(du -sm "$d" | cut -f1),"; done
  echo "INFO space, $1: $(free_mib) MiB free;${out%,}"
}

# apt <args...>: run apt-get with its default options, show the output, fail on anything that went wrong. A mirror
# that can't be reached ends the test with exit status 2: it says nothing about the image.
# stdin is this script, so apt must not read it.
apt() {
  local rc problems name=$1; [[ $1 != -y ]] || name=$2
  echo "\$ apt-get $*"
  apt-get "$@" </dev/null 2>&1 | tee "$TMP/apt.log" | tr '\r' '\n' | grep -vE '^(\(Reading database.*)?$' | sed 's/^/  /'; rc=${PIPESTATUS[0]}
  if grep -qE '^[EW]: (Failed to fetch|Unable to fetch some|Some index files failed)' "$TMP/apt.log" \
    && ! grep -q 'No space left' "$TMP/apt.log"; then
    echo "COULD NOT RUN: apt-get $name could not download everything"
    exit $(( FAILS > 0 ? 1 : 2 ))   # a check that failed before this still counts
  fi
  # Hook failures (initramfs, depmod, grub) don't always reach apt's exit status.
  problems=$(grep -E '^E: |^dpkg: error|No space left|FATAL|update-initramfs: failed|grub-install: error|/usr/sbin/grub-(mkconfig|probe): error' "$TMP/apt.log")
  [[ $rc -eq 0 && -z "$problems" ]] && ok "apt-$name" "no errors" || bad "apt-$name" "rc=$rc $problems"
  grep -iE '^W: |warning|not empty so not removed' "$TMP/apt.log" | sort -u | sed 's/^/INFO apt warning: /'
}

# use_mirror <live|timestamp>: point the sources at a snapshot service, or back at what they were.
use_mirror() {
  local saved=/root/sal-upgrade-sources.tar
  [[ -f $saved ]] || tar -C /etc/apt -cf "$saved" sources.list sources.list.d
  tar -C /etc/apt -xf "$saved"
  rm -f "$SNAPSHOT_CONF"
  [[ $1 != live ]] || return 0
  # Exact suffixes: debian-security is a different archive from debian.
  find /etc/apt/sources.list /etc/apt/sources.list.d -type f -exec sed -i -E \
    -e "s#https?://[a-z0-9.-]*ubuntu\.com/ubuntu(-ports)?/?( |\$)#https://snapshot.ubuntu.com/ubuntu/$1\2#" \
    -e "s#https?://deb\.debian\.org/(debian|debian-security)/?( |\$)#http://snapshot.debian.org/archive/\1/$1\2#" {} +
  grep -rhq "snapshot\..*$1" /etc/apt/sources.list /etc/apt/sources.list.d || bad snapshot-sources "no source points at snapshot $1"
  echo 'Acquire::Check-Valid-Until "false";' > "$SNAPSHOT_CONF"   # a snapshot's indexes expire after a week
}
SNAPSHOT_CONF=/etc/apt/apt.conf.d/99sal-upgrade-test

# Without update-grub, these links decide what boots, and lib/static-boot-links.sh keeps them.
boot_links() {
  [[ ${STATIC_BOOT:-0} == 1 ]] || return 0
  check boot-link-newest "vmlinuz-$(kernels | tail -1)" "$(readlink /boot/vmlinuz)"
  check boot-link-older ok "$([[ -s /boot/vmlinuz.old ]] && echo ok)"
}

TMP=$(mktemp -d -p /run); trap 'rm -rf "$TMP"' EXIT

# Module trees of kernels that are gone. The kernel postrm hook of lib/bootstrap.sh leaves one at most.
leftover_modules() { local d; for d in /usr/lib/modules/*/; do [[ -e /boot/vmlinuz-$(basename "$d") ]] || basename "$d"; done; }
downloads() { find /var/cache/apt/archives -type f -name '*.deb' | wc -l; }

case "$STEP" in
flood)
  # An instance that has run for weeks: the journal is as large as it gets. Random, so it doesn't compress, and more
  # than the 10% of the volume (97 MiB) that journald allows itself by default. Without its rate limit, which
  # drops most of a flood: the setting for a unit (LogRateLimitIntervalSec=0) does not turn that off.
  # Before the first apt-get update, because the limit depends on the free space.
  conf=/run/systemd/journald.conf.d/sal-upgrade-test.conf
  mkdir -p "${conf%/*}"; printf '[Journal]\nRateLimitIntervalSec=0\n' > "$conf"
  systemctl restart systemd-journald
  # From the cursor, in hex: systemd before 254 (bookworm) has no __SEQNUM field.
  seqnum() { journalctl --sync; echo $((16#$(journalctl -q -n 1 -o export --no-pager | sed -n 's/^__CURSOR=.*;i=\([0-9a-f]*\);.*/\1/p'))); }
  from=$(seqnum)
  # 76897 lines of 2000 bytes
  systemd-run -q --wait bash -c 'head -c 110M /dev/urandom | base64 -w 2000'
  n=$(( $(seqnum) - from ))
  [[ $n -ge 76000 ]] && ok flood "$n lines, 146 MiB, reached the journal" || bad flood "$n of 76897 lines reached the journal"
  rm "$conf"; systemctl restart systemd-journald
  n=$(du -sm /var/log/journal | cut -f1)
  echo "RESULT journal_flood=$n"
  # A larger volume (DISK_SIZE) has room for more, and gets it.
  [[ $n -le 32 || $(df -m --output=size / | tail -1) -gt 1100 ]] && ok journal-size "$n MiB" || bad journal-size "$n MiB on a 1 GiB volume, want 32 at most (17 or 25 is normal: 2 or 3 files of 8)"
  ;;
upgrade)
  TO=$2 MIN_FREE=$3
  echo "RESULT to=$TO"
  # Downloads an interrupted upgrade left behind. The next apt-get update has to delete them.
  apt-get -y install --download-only htop </dev/null >/dev/null 2>&1
  check downloaded-before yes "$([[ $(downloads) -gt 0 ]] && echo yes)"
  use_mirror "$TO"
  echo "RESULT free_before=$(free_mib)"
  echo "RESULT old_kernel=$(kernels | tail -1)"
  kernels > "$TMP/kernels"
  apt update
  check downloads-deleted 0 "$(downloads)"
  space "before the upgrade"
  packages > "$TMP/before"

  # Lowest free space, sampled every 0.05 s, with dpkg's last action at that moment. sleep and df can fail
  # while the upgrade replaces coreutils or libc; that must not end the sampling.
  ( low=
    while :; do
      sleep 0.05
      now=$(free_mib) && [[ -n $now ]] || continue
      if [[ -z $low || $now -lt $low ]]; then low=$now; echo "$low $(tail -n 1 /var/log/dpkg.log 2>/dev/null)" > "$TMP/low"; fi
    done ) 2>/dev/null &
  sampler=$!
  apt -y dist-upgrade
  kill "$sampler"; wait "$sampler" 2>/dev/null
  read -r low when < "$TMP/low"; after=$(free_mib)
  if [[ $after -lt $low ]]; then low=$after when="the end"; fi

  packages > "$TMP/after"
  join -t $'\t' "$TMP/before" "$TMP/after" | awk -F'\t' '$2 != $3 {print $1, $2, "->", $3}' > "$TMP/upgraded"
  join -t $'\t' -v 2 "$TMP/before" "$TMP/after" > "$TMP/new"
  sed 's/^/INFO upgraded: /' "$TMP/upgraded"
  sed 's/^/INFO newly installed: /' "$TMP/new"
  check dpkg-state consistent "$([[ -z $(dpkg --audit 2>&1) ]] && apt-get check >/dev/null 2>&1 && echo consistent)"
  echo "INFO kernels installed: $(kernels | xargs); running $(uname -r)"
  check running-kernel-kept yes "$([[ -s /boot/vmlinuz-$(uname -r) && ( ${STATIC_BOOT:-0} == 1 || -s /boot/initrd.img-$(uname -r) ) && -d /usr/lib/modules/$(uname -r)/kernel ]] && echo yes)"
  boot_links
  echo "INFO kernels autoremove would remove: $(apt-get -s autoremove | awk '/^Remv linux-image/ {print $2}' | xargs)"
  echo "RESULT kernels=$(kernels | wc -l)"
  # With three kernels installed, a new one has to push out the oldest that isn't running.
  removed=$(kernels | comm -23 <(sort "$TMP/kernels") <(sort -) | xargs)
  echo "INFO kernels removed by the upgrade: ${removed:-none}"
  echo "RESULT kernels_removed=$(wc -w <<<"$removed")"
  if [[ $(wc -l < "$TMP/kernels") -ge 3 && $(kernels | tail -1) != "$(tail -1 "$TMP/kernels")" ]]; then
    [[ -n $removed ]] && ok old-kernel-removed "$removed" || bad old-kernel-removed "none, with $(kernels | wc -l) installed"
  fi
  left=$(leftover_modules | xargs)
  [[ $(wc -w <<<"$left") -le 1 ]] && ok leftover-modules "${left:-none}" || bad leftover-modules "$left"
  check downloads-left 0 "$(downloads)"
  space "after the upgrade"
  echo "INFO lowest free space: $low MiB, at: ${when:-no dpkg action yet}"
  echo "RESULT upgraded=$(wc -l < "$TMP/upgraded")"
  echo "RESULT installed=$(wc -l < "$TMP/new")"
  echo "RESULT new_kernel=$(kernels | tail -1)"
  echo "RESULT free_lowest=$low"
  echo "RESULT free_after=$after"
  [[ $low -ge $MIN_FREE ]] && ok free-space "never below $low MiB (floor $MIN_FREE MiB)" \
    || bad free-space "down to $low MiB during the upgrade, floor $MIN_FREE MiB"
  ;;
verify)
  new=$(kernels | tail -1)
  check running-newest-kernel "$new" "$(uname -r)"
  # shellcheck disable=SC2034  # read by content_checks
  MNT=/
  content_checks "$new" "$2" "$3" "$4"
  # Nothing left to do, judged by the package lists the upgrade used: a package that reached the live mirror since
  # then says nothing about the image. Without lists apt would find nothing to do either, so they have to be there.
  # Ubuntu phases some updates in, and may not offer them to this machine-id yet: those are reported. With phasing
  # off apt has to be able to upgrade everything.
  check package-lists "kept" "$(find /var/lib/apt/lists -maxdepth 1 -name '*_Packages*' | grep -q . && echo kept || echo missing)"
  check upgrade-again "0 pending" "$(apt-get -s upgrade | grep -c '^Inst') pending"
  sim=$(apt-get -s -o APT::Get::Always-Include-Phased-Updates=true dist-upgrade)
  check held-back "0 not upgraded" "$(grep -oE '[0-9]+ not upgraded' <<<"$sim")"
  echo "INFO phased updates not offered to this machine: $(awk '/^Inst/ {print $2}' <<<"$sim" | xargs)"
  # The upgraded apt still reads its mirrors. What they got since the upgrade is reported, not failed.
  apt update
  echo "INFO published since the upgrade: $(apt-get -s upgrade | awk '/^Inst/ {print $2}' | xargs)"
  ;;
autoremove)
  apt -y autoremove --purge
  echo "INFO kernels left after autoremove: $(kernels | xargs)"
  boot_links
  left=$(leftover_modules | xargs)
  [[ $(wc -w <<<"$left") -le 1 ]] && ok leftover-modules "${left:-none}" || bad leftover-modules "$left"
  echo "RESULT kernels_autoremove=$(kernels | wc -l)"
  space "after autoremove"
  echo "RESULT free_autoremove=$(free_mib)"
  ;;
*) echo "unknown step: $STEP" >&2; exit 2 ;;
esac

df -m / /boot/efi | sed 's/^/  /'
if [[ $FAILS -gt 0 ]]; then
  journalctl -b -p warning --no-pager -q | tail -40 | sed 's/^/  /'
  echo "UPGRADE STEP FAILED: $STEP ($FAILS)"
fi
exit $(( FAILS > 0 ))
