#!/bin/bash
# Tests of the nano image's first-boot agent (distros/ubuntu-nano/sal-init/sal-init) against the fake
# metadata service, in a temporary root directory. Takes a few seconds; needs no root and no image.
# Usage: tests/sal-init-test.sh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGENT="$ROOT_DIR/distros/ubuntu-nano/sal-init/sal-init"
IID="i-0123456789abcdef0"   # what tests/imds.py serves
WORK=$(mktemp -d); PIDS=()
# shellcheck disable=SC2329  # invoked by the EXIT trap
cleanup() { kill "${PIDS[@]}" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT

FAILS=0
check() {  # check <name> <expected> <actual>
  if [[ "$3" == "$2" ]]; then echo "PASS $1"; else echo "FAIL $1: got '$3', want '$2'"; FAILS=$((FAILS + 1)); fi
}
logged() { check "$1" yes "$(grep -qF -- "$2" "$LOG" && echo yes || cat "$LOG")"; }

port_of() {  # port_of <file>: waits until the server has written its port there
  for ((i = 0; i < 100; i++)); do [[ -s "$1" ]] && break; sleep 0.05; done
  cat "$1"
}
# imds <case>: serves $WORK/<case>/{user-data,key.pub} (empty: 404) and sets PORT. $WORK/<case>/faults, if there,
# replaces answers (tests/imds.py)
imds() {
  python3 "$ROOT_DIR/tests/imds.py" "$WORK/$1/port" "$WORK/$1/user-data" "$WORK/$1/key.pub" "$WORK/$1/imds.log" \
    amd64 02:00:00:00:00:01 "$WORK/$1/faults" & PIDS+=($!)
  PORT=$(port_of "$WORK/$1/port")
}
# new_case <name>: an empty root file system with a login user, whose ids are ours so that chown works
new_case() {
  R=$WORK/$1/root; LOG=$WORK/$1/log
  mkdir -p "$R"/etc/ssh "$R/home/tester" "$R/dev" "$R/sys/class/dmi/id"
  echo "tester:x:$(id -u):$(id -g)::/home/tester:/bin/bash" > "$R/etc/passwd"
  : > "$WORK/$1/user-data"; : > "$WORK/$1/key.pub"
}
agent() {  # agent <command>: sets RC and SECS
  local start=$SECONDS
  RC=0
  SAL_INIT_ROOT=$R SAL_INIT_USER=tester SAL_INIT_IMDS_HOST=127.0.0.1 SAL_INIT_IMDS_PORT=$PORT \
    SAL_INIT_IMDS_BUDGET=${BUDGET:-10} SAL_INIT_IMDS_BUDGET_KNOWN=2 "$AGENT" "$@" > "$LOG" 2>&1 || RC=$?
  SECS=$((SECONDS - start))
}
dmi() { echo "$1" > "$R/sys/class/dmi/id/board_asset_tag"; }   # as on Nitro; without it: IMDS only
todo() { xargs < "$R/var/lib/sal-init/todo"; }
pending() { [[ -e $R/var/lib/sal-init/user-data.pending ]] && echo pending || echo none; }
host_key() { cat "$R/etc/ssh/ssh_host_ed25519_key.pub"; }

echo "--- new instance with a key pair and a script (binary payload) ---"
new_case script
echo 'ssh-ed25519 AAAAkey pair' > "$WORK/script/key.pub"
# shellcheck disable=SC2016  # expanded when the script runs
{ printf '#!/bin/sh\necho ran >> "$(dirname "$0")/../../../ran"\nexit 0\n'; head -c 12000 /dev/urandom; printf '\0\r\n\n'; } \
  > "$WORK/script/user-data"
mkdir "$R/home/tester/.ssh"; printf 'ssh-rsa AAAAold no-newline' > "$R/home/tester/.ssh/authorized_keys"
echo stale > "$R/etc/ssh/ssh_host_ed25519_key.pub"
imds script; agent boot
check "agent succeeds" 0 "$RC"
check "first request gets a token" "PUT /latest/api/token 200" "$(head -1 "$WORK/script/imds.log")"
check "every request uses it (no 401)" 0 "$(grep -c ' 401$' "$WORK/script/imds.log" || true)"
check "authorized_keys: old key kept, new one added" $'ssh-rsa AAAAold no-newline\nssh-ed25519 AAAAkey pair' \
  "$(cat "$R/home/tester/.ssh/authorized_keys")"
check "modes and owner" "700 $(id -u) 600 $(id -u)" \
  "$(stat -c '%a %u' "$R/home/tester/.ssh" "$R/home/tester/.ssh/authorized_keys" | xargs)"
check "hostname (short)" ip-10-0-0-1 "$(cat "$R/etc/hostname")"
check "host keys replaced" yes "$(grep -q '^ssh-ed25519 ' "$R/etc/ssh/ssh_host_ed25519_key.pub" && echo yes)"
check "state file" "INSTANCE_ID=$IID REGION=us-east-1 AVAILABILITY_ZONE=us-east-1a" "$(xargs < "$R/run/sal-init/state")"
check "nothing left to do" "" "$(todo)"
FP=$(ssh-keygen -lf "$R/etc/ssh/ssh_host_ed25519_key.pub")
check "fingerprint on the console" 1 "$(sed -n '/^-----BEGIN SSH HOST KEY FINGERPRINTS-----$/,/^-----END SSH HOST KEY FINGERPRINTS-----$/p' \
  "$R/dev/console" | grep -cxF "$FP")"
check "host key on the console" 1 "$(sed -n '/^-----BEGIN SSH HOST KEY KEYS-----$/,/^-----END SSH HOST KEY KEYS-----$/p' \
  "$R/dev/console" | grep -cxF "$(host_key)")"
check "instance recorded" same "$(cmp "$R/run/sal-init/state" "$R/var/lib/sal-init/instance" && echo same)"
check "user-data stored byte for byte" same \
  "$(cmp "$WORK/script/user-data" "$R/var/lib/sal-init/user-data.pending" && echo same)"
check "user-data is private" "700 700" "$(stat -c %a "$R/var/lib/sal-init" "$R/var/lib/sal-init/user-data.pending" | xargs)"
agent user-data
check "user-data runs" "0 ran" "$RC $(cat "$R/ran")"
agent user-data
check "user-data runs only once" "1 ran" "$RC $(cat "$R/ran")"

echo "--- same instance, next boot ---"
rm "$R"/etc/ssh/ssh_host_rsa_key*
before=$(host_key); echo mine > "$R/etc/hostname"; agent boot
check "agent succeeds" 0 "$RC"
check "host keys unchanged" "$before" "$(host_key)"
check "a removed host key type stays away" "" "$(cd "$R/etc/ssh" && find . -name '*rsa*')"
check "hostname unchanged" mine "$(cat "$R/etc/hostname")"
check "no user-data pending" no "$([[ -e $R/var/lib/sal-init/user-data.pending ]] && echo yes || echo no)"

echo "--- AMI made from another instance ---"
echo INSTANCE_ID=i-other > "$R/var/lib/sal-init/instance"; agent boot
check "host keys regenerated" changed "$([[ "$(host_key)" != "$before" ]] && echo changed)"
check "key not added twice" 2 "$(wc -l < "$R/home/tester/.ssh/authorized_keys")"
check "user-data pending again" yes "$([[ -e $R/var/lib/sal-init/user-data.pending ]] && echo yes)"

echo "--- no key pair, #cloud-config user-data ---"
new_case cloud-config
printf '#cloud-config\nhostname: x\n' > "$WORK/cloud-config/user-data"
imds cloud-config; agent boot
check "agent succeeds" 0 "$RC"
check "no authorized_keys" no "$([[ -e $R/home/tester/.ssh/authorized_keys ]] && echo yes || echo no)"
logged "logs that there is no key pair" "no EC2 key pair"
logged "warns about #cloud-config" "USER-DATA IGNORED (#cloud-config)"
check "nothing to execute" "" "$(find "$R/var/lib/sal-init" -name 'user-data*')"

echo "--- gzip user-data ---"
new_case gzip
printf '#!/bin/sh\n' | gzip > "$WORK/gzip/user-data"
imds gzip; agent boot
check "agent succeeds" 0 "$RC"
logged "warns about gzip" "USER-DATA IGNORED (gzip data)"

echo "--- no user-data ---"
new_case empty; imds empty; agent boot
check "agent succeeds, no warning" "0 0" "$RC $(grep -c '^<4>' "$LOG" || true)"

echo "--- metadata service refuses connections, or accepts and never answers ---"
python3 - "$WORK/closed" "$WORK/silent" <<'PY' & PIDS+=($!)
import socket, sys, time
closed = socket.socket(); closed.bind(("127.0.0.1", 0))                      # bound, not listening
silent = socket.socket(); silent.bind(("127.0.0.1", 0)); silent.listen(50)
for path, s in zip(sys.argv[1:], (closed, silent)):
    with open(path, "w") as f:
        f.write(str(s.getsockname()[1]))
time.sleep(60)
PY
for kind in closed silent; do
  new_case "$kind-root"; PORT=$(port_of "$WORK/$kind"); BUDGET=2 agent boot
  check "$kind: agent fails" 1 "$RC"
  check "$kind: within the budget" yes "$([[ $SECS -le 5 ]] && echo yes || echo "${SECS}s")"
  check "$kind: sshd still gets host keys" yes "$([[ -s $R/etc/ssh/ssh_host_ed25519_key ]] && echo yes)"
  check "$kind: instance not recorded" no "$([[ -e $R/var/lib/sal-init/instance ]] && echo yes || echo no)"
  logged "$kind: warns" "continuing without an instance id"
done

echo "--- metadata service gone after the instance was set up ---"
new_case known; imds known; agent boot
check "set up" 0 "$RC"
before=$(host_key); rm -r "$R/run"; PORT=$(port_of "$WORK/closed")
BUDGET=30 agent boot
check "agent succeeds" 0 "$RC"
check "uses the short budget" yes "$([[ $SECS -le 5 ]] && echo yes || echo "${SECS}s")"
check "state file from the record" "INSTANCE_ID=$IID REGION=us-east-1 AVAILABILITY_ZONE=us-east-1a" "$(xargs < "$R/run/sal-init/state")"
check "host keys unchanged" "$before" "$(host_key)"
logged "warns" "continuing as the instance recorded earlier: $IID"

echo "--- instance id from the hardware, metadata service gone ---"
new_case dmi; echo "#!/bin/sh" > "$WORK/dmi/user-data"; imds dmi; dmi "$IID"; agent boot
check "set up" 0 "$RC"
check "the id is not asked for" 0 "$(grep -c instance-id "$WORK/dmi/imds.log" || true)"
before=$(host_key); requests=$(wc -l < "$WORK/dmi/imds.log"); agent boot
check "next boot: no requests" "0 $requests" "$RC $(wc -l < "$WORK/dmi/imds.log")"
IMDS=$PORT; PORT=$(port_of "$WORK/closed"); agent boot
check "next boot: doesn't need the service" "0 same" "$RC $([[ $(host_key) == "$before" ]] && echo same)"
# An AMI copy of it, launched while the metadata service doesn't answer
dmi i-0000000000000000b; BUDGET=4 agent boot
check "copy: fails after the long budget" "1 yes" "$RC $([[ $SECS -ge 3 && $SECS -le 8 ]] && echo yes || echo "${SECS}s")"
check "copy: new host keys" changed "$([[ $(host_key) != "$before" ]] && echo changed)"
check "copy: its own id in the state file" INSTANCE_ID=i-0000000000000000b "$(xargs < "$R/run/sal-init/state")"
check "copy: everything else still to do" "login-keys user-data placement hostname" "$(todo)"
before=$(host_key); PORT=$IMDS; agent boot
check "copy: next boot does it, with the same host keys" "0 same pending " \
  "$RC $([[ $(host_key) == "$before" ]] && echo same) $(pending) $(todo)"
check "copy: state file" "INSTANCE_ID=i-0000000000000000b REGION=us-east-1 AVAILABILITY_ZONE=us-east-1a" "$(xargs < "$R/run/sal-init/state")"
for id in "Not Specified" i-NOTHEX ""; do
  dmi "$id"; agent boot
  check "hardware id '$id': asks the metadata service" "0 $IID" "$RC $(sed -n 's/^INSTANCE_ID=//p' "$R/run/sal-init/state")"
done

# partial <case>: a new instance with a key pair and a script
partial() {
  new_case "$1"; echo 'ssh-ed25519 AAAAkey pair' > "$WORK/$1/key.pub"; printf '#!/bin/sh\necho a script\n' > "$WORK/$1/user-data"
  imds "$1"
}
# next_boot: runs the agent again; host keys must stay
next_boot() {
  local before; before=$(host_key); agent boot
  check "next boot: same host keys" "$before" "$(host_key)"
}
login_key() { grep -c AAAAkey "$R/home/tester/.ssh/authorized_keys" 2>/dev/null || true; }

echo "--- one step can't work: the others do, and nothing is done again ---"
partial no-user; sed -i s/tester/other/ "$R/etc/passwd"; agent boot
check "no login user" "0 pending ip-10-0-0-1" "$RC $(pending) $(cat "$R/etc/hostname")$(todo)"
logged "warns" "there is no user tester"
next_boot; check "next boot: done" 0 "$RC"

for name in 'ip-10-0-0-1.example.com example.org' 'ip-10-0-0-1 example.org'; do
  partial domains; echo "{\"/meta-data/local-hostname\": {\"body\": \"$name\"}}" > "$WORK/domains/faults"; agent boot
  check "hostname '$name'" "0 ip-10-0-0-1" "$RC $(cat "$R/etc/hostname")"; rm -r "$WORK/domains"
done
partial bad-name; echo old > "$R/etc/hostname"
# shellcheck disable=SC2016  # not to be expanded
echo '{"/meta-data/local-hostname": {"body": "$(reboot)"}, "/meta-data/placement/region": {"body": "a\u001b[1mb c"}}' > "$WORK/bad-name/faults"
agent boot
check "unusable hostname and region" "0 old pending 1" "$RC $(cat "$R/etc/hostname") $(pending) $(login_key)$(todo)"
logged "warns" "unexpected value for local-hostname, not used: \$(reboot)"
check "no control characters in the log" 0 "$(grep -c $'\e' "$LOG" || true)"
next_boot; check "next boot: done" 0 "$RC"

for link in .ssh .ssh/authorized_keys; do
  partial symlink; echo root > "$R/target"; mkdir "$R/dir"; dir_mode=$(stat -c %a "$R/dir")
  if [[ $link == .ssh ]]; then ln -s ../../dir "$R/home/tester/.ssh"
  else mkdir "$R/home/tester/.ssh"; ln -s ../../../target "$R/home/tester/.ssh/authorized_keys"; fi
  agent boot
  check "$link is a symlink: not followed" "0 root $dir_mode pending" \
    "$RC $(cat "$R/target") $(stat -c %a "$R/dir")$(ls "$R/dir") $(pending)$(todo)"
  logged "warns" "$link is a symbolic link"; rm -r "$WORK/symlink"
done

echo "--- one step fails for now: the others work, and the next boot does only that one ---"
partial no-key; echo '{"/meta-data/public-keys/0/openssh-key": {"status": 500}}' > "$WORK/no-key/faults"; agent boot
check "key pair unavailable" "1 login-keys pending ip-10-0-0-1" "$RC $(todo) $(pending) $(cat "$R/etc/hostname")"
echo mine > "$R/etc/hostname"; agent user-data; rm "$WORK/no-key/faults"; next_boot
check "next boot: installs the key" "0 1" "$RC $(todo)$(login_key)"
check "next boot: user-data not run again, hostname left alone" "none mine" "$(pending) $(cat "$R/etc/hostname")"

for framing in none chunked short; do
  partial "ud-$framing"
  printf '{"/user-data": {"body": "#!/bin/sh\\necho one\\necho two\\n", "framing": "%s"}}' "$framing" > "$WORK/ud-$framing/faults"
  agent boot
  check "user-data, framing $framing: not stored" "1 user-data 1 ip-10-0-0-1" "$RC $(todo) $(login_key) $(cat "$R/etc/hostname")"
  check "user-data, framing $framing: nothing to execute" "" "$(find "$R/var/lib/sal-init" -name 'user-data*')"
  [[ $framing == short ]] || check "user-data, framing $framing: no retries" 1 "$(grep -c ' /latest/user-data' "$WORK/ud-$framing/imds.log")"
  rm "$WORK/ud-$framing/faults"; next_boot
  check "next boot: stores it" "0 pending" "$RC $(todo)$(pending)"
done

echo "--- metadata service disabled (403) ---"
for id in "$IID" ""; do
  partial "off$id"; dmi "$id"; echo '{"/api/token": {"status": 403}}' > "$WORK/off$id/faults"; agent boot
  check "fails at once, with host keys" "1 yes yes" "$RC $([[ $SECS -le 3 ]] && echo yes) $([[ -s $R/etc/ssh/ssh_host_ed25519_key ]] && echo yes)"
  logged "warns" "it is disabled for this instance"
  [[ -z $id ]] || next_boot
  rm "$WORK/off$id/faults"; agent boot
  check "enabled again: next boot does the rest" "0 1 pending" "$RC $(todo)$(login_key) $(pending)"
done

echo "--- the machine dies between storing user-data and noting that ---"
partial crash; agent boot; agent user-data
echo user-data > "$R/var/lib/sal-init/todo"; next_boot
check "the script is not stored again" "0 none" "$RC $(todo)$(pending)"

echo "--- host keys can't be made ---"
partial no-keygen; mkdir "$R/bin"; printf '#!/bin/sh\nexit 1\n' > "$R/bin/ssh-keygen"; chmod +x "$R/bin/ssh-keygen"
PATH=$R/bin:$PATH agent boot
check "fails, not recorded, no user-data" "1 none no" "$RC $(pending) $([[ -e $R/var/lib/sal-init/instance ]] && echo yes || echo no)"
agent boot; check "next boot: starts over" "0 pending" "$RC $(todo)$(pending)"

[[ $FAILS -eq 0 ]] && echo "SAL-INIT TESTS PASSED" || echo "SAL-INIT TESTS FAILED: $FAILS"
exit $((FAILS > 0))
