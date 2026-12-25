#!/bin/bash
# Tests lib/check-dnf-log.sh, with the list of allowed lines of distros/amazonlinux. Usage: tests/check-dnf-log-test.sh
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

FAILS=0
# check <name> <wanted exit status and output> <lines that a script prints during the transaction>
check() {
  local rc=0 out
  { printf '%s\n' "Dependencies resolved." " libgpg-error   x86_64   1.42-1   amazonlinux   212 k" "Running transaction" \
      "  Installing       : libgpg-error-1.42-1.x86_64                 1/2 "
    [[ -z $3 ]] || printf '%s\n' "$3"
    printf '%s\n' "  Running scriptlet: libgpg-error-1.42-1.x86_64               2/2 " "  Verifying        : perl-Error-1.x86_64                      1/2 " "" \
      "Installed:" "  libgpg-error-1.42-1.x86_64     perl-Error-1.x86_64  " "" "Complete!"; } > "$TMP/log"
  out=$("$ROOT/lib/check-dnf-log.sh" "$TMP/log" "$ROOT/distros/amazonlinux/dnf-log-allowed" 2>&1) || rc=$?
  # shellcheck disable=SC2001  # of every line
  out=$(sed 's/^ *[0-9]* //' <<<"$out")
  if [[ "$rc $out" == "$2" ]]; then echo "PASS $1"; else echo "FAIL $1: got '$rc $out', want '$2'"; FAILS=$((FAILS + 1)); fi
}
fails() { check "$1" "1 $2" "$2"; }
check "package names aren't messages" "0 " ""
check "allowed" "0 " "Failed to disable unit, unit NetworkManager-wait-online.service does not exist.
efivar: show variable: Function not implemented
dracut[E]: No '/dev/log' or 'logger' included for syslog logging"
check "harmless" "0 " "Creating group 'kvm' with GID 36.
Running in chroot, ignoring command 'daemon-reload'"
fails "rpm's message" "warning: %posttrans(grub2-common-1:2.06-61.amzn2023.0.25.noarch) scriptlet failed, exit status 1"
fails "dnf's message" "Error in POSTTRANS scriptlet in rpm package grub2-common"
fails "a program's: no device" "grub2-probe: error: failed to get canonical path of \`/dev/loop0p2'."
fails "a program's: no space" "cp: error writing '/boot/x': No space left on device"
fails "dracut's" "dracut[F]: Creation of /boot/initramfs.img failed"
# With one word each that gives them away.
fails "only 'scriptlet'" "warning: %post(foo-1-1.noarch) scriptlet returned 1"
fails "only 'no space'" "write: No space left on device"
fails "only dracut's E" "dracut[E]: Module 'x' depends on 'y', which is missing"
fails "only dracut's F" "dracut[F]: Need write access to /boot"
fails "another unit than the allowed ones" "Failed to disable unit, unit sshd.service does not exist."
fails "an allowed line with something after it" "efivar: show variable: Function not implemented, and more"
check "on the line of dnf's progress" "1 /sbin/ldconfig: Writing of cache data failed: No space left on device" \
  "  Running scriptlet: libgcc-14.2.1-7.x86_64                161/165/sbin/ldconfig: Writing of cache data failed: No space left on device"
echo "Nothing to do." > "$TMP/log"; rc=0
"$ROOT/lib/check-dnf-log.sh" "$TMP/log" "$ROOT/distros/amazonlinux/dnf-log-allowed" >/dev/null 2>&1 || rc=$?
if [[ $rc == 2 ]]; then echo "PASS no transaction: not a pass"; else echo "FAIL no transaction: got $rc, want 2"; FAILS=$((FAILS + 1)); fi

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
