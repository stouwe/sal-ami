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
# imds <case>: serves $WORK/<case>/{user-data,key.pub} (empty: 404) and sets PORT
imds() {
  python3 "$ROOT_DIR/tests/imds.py" "$WORK/$1/port" "$WORK/$1/user-data" "$WORK/$1/key.pub" "$WORK/$1/imds.log" \
    amd64 02:00:00:00:00:01 & PIDS+=($!)
  PORT=$(port_of "$WORK/$1/port")
}
# new_case <name>: an empty root file system with a login user, whose ids are ours so that chown works
new_case() {
  R=$WORK/$1/root; LOG=$WORK/$1/log
  mkdir -p "$R"/etc/ssh "$R/home/tester"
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
check "instance recorded" same "$(cmp "$R/run/sal-init/state" "$R/var/lib/sal-init/instance" && echo same)"
check "user-data stored byte for byte" same \
  "$(cmp "$WORK/script/user-data" "$R/var/lib/sal-init/user-data.pending" && echo same)"
check "user-data is private" "700 700" "$(stat -c %a "$R/var/lib/sal-init" "$R/var/lib/sal-init/user-data.pending" | xargs)"
agent user-data
check "user-data runs" "0 ran" "$RC $(cat "$R/ran")"
agent user-data
check "user-data runs only once" "1 ran" "$RC $(cat "$R/ran")"

echo "--- same instance, next boot ---"
before=$(host_key); echo mine > "$R/etc/hostname"; agent boot
check "agent succeeds" 0 "$RC"
check "host keys unchanged" "$before" "$(host_key)"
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
  logged "$kind: warns" "continuing without instance metadata"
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
logged "warns" "continuing as the instance recorded earlier: INSTANCE_ID=$IID"

[[ $FAILS -eq 0 ]] && echo "SAL-INIT TESTS PASSED" || echo "SAL-INIT TESTS FAILED: $FAILS"
exit $((FAILS > 0))
