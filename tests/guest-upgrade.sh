#!/bin/bash
# The upgrade test's steps inside the guest: tests/boot.sh sends tests/content-checks.sh and this script to
# a root shell over SSH when UPGRADE=1 (doc/upgrade-test.md). RESULT lines are what boot.sh reports.
# Usage: bash -s -- upgrade <live|YYYYMMDDTHHMMSSZ> <min-free-mib>   to the live mirror or a snapshot of it
#        bash -s -- verify <modules-not-built> <excludes: yes|>      after a reboot
#        bash -s -- autoremove                                       last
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
  for d in /var/lib/apt/lists /var/cache/apt/archives /var/cache/apt /var/log /boot; do out+=" $d $(du -sSm --total "$d" | awk 'END {print $1}'),"; done
  echo "INFO space, $1: $(free_mib) MiB free;${out%,}"
}

# apt <args...>: run apt-get with its default options, show the output, fail on anything that went wrong.
# stdin is this script, so apt must not read it.
apt() {
  local rc problems name=$1; [[ $1 != -y ]] || name=$2
  echo "\$ apt-get $*"
  apt-get "$@" </dev/null 2>&1 | tee "$TMP/apt.log" | tr '\r' '\n' | grep -vE '^(\(Reading database.*)?$' | sed 's/^/  /'; rc=${PIPESTATUS[0]}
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

TMP=$(mktemp -d -p /run); trap 'rm -rf "$TMP"' EXIT

case "$STEP" in
upgrade)
  TO=$2 MIN_FREE=$3
  echo "RESULT to=$TO"
  use_mirror "$TO"
  echo "RESULT free_before=$(free_mib)"
  echo "RESULT old_kernel=$(kernels | tail -1)"
  space "before the upgrade"
  apt update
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
  check running-kernel-kept yes "$([[ -s /boot/vmlinuz-$(uname -r) && -s /boot/initrd.img-$(uname -r) && -d /usr/lib/modules/$(uname -r)/kernel ]] && echo yes)"
  echo "INFO kernels autoremove would remove: $(apt-get -s autoremove | awk '/^Remv linux-image/ {print $2}' | xargs)"
  echo "RESULT kernels=$(kernels | wc -l)"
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
  new=$(kernels | tail -1) old=$(kernels | tail -2 | head -1)
  check running-newest-kernel "$new" "$(uname -r)"
  # shellcheck disable=SC2034  # read by content_checks
  MNT=/
  content_checks "$new" "$2" "$3"
  # Same initramfs configuration, so about the same size. With initramfs-tools' default MODULES=most it
  # would be about 9 MiB larger, with the excluded modules about 19 MiB more.
  if [[ $new != "$old" ]]; then
    n=$(stat -c %s "/boot/initrd.img-$new") o=$(stat -c %s "/boot/initrd.img-$old")
    [[ $n -le $((o * 6 / 5)) ]] && ok initrd-size "$((n / 1024)) KiB, was $((o / 1024)) KiB for $old" \
      || bad initrd-size "$((n / 1024)) KiB, more than 20% over the $((o / 1024)) KiB for $old"
  fi
  # Nothing left to do. Packages Ubuntu phases in gradually may be held back for this machine-id: apt
  # would upgrade them with phasing off, so those are reported, and any other held-back package fails.
  apt update
  check upgrade-again "0 pending" "$(apt-get -s upgrade | grep -c '^Inst') pending"
  sim=$(apt-get -s dist-upgrade)
  left=$(grep -oE '[0-9]+ not upgraded' <<<"$sim" | cut -d' ' -f1)
  phased=$(apt-get -s -o APT::Get::Always-Include-Phased-Updates=true dist-upgrade | awk '/^Inst/ {print $2}' | xargs)
  check held-back "$(wc -w <<<"$phased") (phased updates)" "${left:-?} (phased updates)"
  echo "INFO phased updates not offered to this machine: ${phased:-none}"
  ;;
autoremove)
  apt -y autoremove --purge
  echo "INFO kernels left after autoremove: $(kernels | xargs)"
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
