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
# Stand-ins for commands that need root. They note their arguments, and fail if $WORK/bin/<name>.fails exists.
mkdir "$WORK/bin"
for name in hostname setpriv; do
  # shellcheck disable=SC2016  # expanded when it runs
  printf '#!/bin/bash\necho "$*" >> "$0.log"; [[ ! -e $0.fails ]] || exit 1\n' > "$WORK/bin/$name"
done
# shellcheck disable=SC2016
echo 'while [[ $1 != -- ]]; do shift; done; shift; exec "$@"' >> "$WORK/bin/setpriv"
# This one does its work, but not on a file with the text in install.fails.
# shellcheck disable=SC2016
printf '#!/bin/bash\n[[ ! -e $0.fails ]] || ! grep -sqf "$0.fails" "${@: -2:1}" || exit 1\nexec %s "$@"\n' "$(type -P install)" \
  > "$WORK/bin/install"
chmod +x "$WORK"/bin/*

agent() {  # agent <command>: sets RC and SECS
  local start=$SECONDS
  RC=0
  if [[ $1 == boot ]]; then rm -rf "$R/run"; fi      # a tmpfs
  PATH=$WORK/bin:$PATH SAL_INIT_ROOT=$R SAL_INIT_USER=tester SAL_INIT_IMDS_HOST=127.0.0.1 SAL_INIT_IMDS_PORT=$PORT \
    SAL_INIT_IMDS_HOST6=${HOST6:-} SAL_INIT_IMDS_BUDGET=${BUDGET:-10} SAL_INIT_IMDS_BUDGET_KNOWN=${KNOWN:-2} "$AGENT" "$@" > "$LOG" 2>&1 || RC=$?
  SECS=$((SECONDS - start))
}
dmi() { echo "$1" > "$R/sys/class/dmi/id/board_asset_tag"; }   # as on Nitro; without it: IMDS only
# no_keygen <command...>: with an ssh-keygen that fails
no_keygen() { PATH=$WORK/no-keygen-bin:$PATH "$@"; }
mkdir "$WORK/no-keygen-bin"; printf '#!/bin/sh\nexit 1\n' > "$WORK/no-keygen-bin/ssh-keygen"; chmod +x "$WORK/no-keygen-bin/ssh-keygen"
todo() { xargs < "$R/var/lib/sal-init/todo"; }
faults() { cat > "${R%/root}/faults"; }
pending() { [[ -e $R/var/lib/sal-init/user-data.pending ]] && echo pending || echo none; }
state_mode() { stat -c %a "$R/run/sal-init/state"; }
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
check "state file: anyone may read it" 644 "$(state_mode)"
check "nothing left to do" "" "$(todo)"
FP=$(ssh-keygen -lf "$R/etc/ssh/ssh_host_ed25519_key.pub")
check "fingerprint on the console" 1 "$(sed -n '/^-----BEGIN SSH HOST KEY FINGERPRINTS-----$/,/^-----END SSH HOST KEY FINGERPRINTS-----$/p' \
  "$R/dev/console" | grep -cxF "$FP")"
check "host key on the console" 1 "$(sed -n '/^-----BEGIN SSH HOST KEY KEYS-----$/,/^-----END SSH HOST KEY KEYS-----$/p' \
  "$R/dev/console" | grep -cxF "$(host_key)")"
check "no private key on the console" 0 "$(grep -c 'PRIVATE KEY' "$R/dev/console" || true)"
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
check "state file: anyone may read it" 644 "$(state_mode)"
check "host keys unchanged" "$before" "$(host_key)"
check "a removed host key type stays away" "" "$(cd "$R/etc/ssh" && find . -name '*rsa*')"
check "makes no new ones" 0 "$(grep -c 'host keys generated' "$LOG" || true)"
check "hostname unchanged" mine "$(cat "$R/etc/hostname")"
check "no user-data pending" no "$([[ -e $R/var/lib/sal-init/user-data.pending ]] && echo yes || echo no)"

echo "--- AMI made from another instance ---"
echo INSTANCE_ID=i-other > "$R/var/lib/sal-init/instance"; agent boot
check "host keys regenerated" changed "$([[ "$(host_key)" != "$before" ]] && echo changed)"
check "key not added twice" 2 "$(wc -l < "$R/home/tester/.ssh/authorized_keys")"
check "user-data pending again" yes "$([[ -e $R/var/lib/sal-init/user-data.pending ]] && echo yes)"

echo "--- all host keys deleted, as people do before making an AMI; the original starts again ---"
for id in "$IID" ""; do
  dmi "$id"; rm "$R"/etc/ssh/ssh_host_*; agent boot
  check "hardware id '$id': new host keys" "0 ssh-ed25519 already set up" \
    "$RC $(host_key | cut -d' ' -f1) $(grep -o 'already set up' "$LOG")"
done
rm "$R"/etc/ssh/ssh_host_*; : > "$R/etc/ssh/ssh_host_rsa_key"; IMDS=$PORT; PORT=1; agent boot; PORT=$IMDS
check "metadata service gone, only an empty key left: new host keys" "0 ssh-ed25519" "$RC $(host_key | cut -d' ' -f1)"
rm "$R"/etc/ssh/ssh_host_*; no_keygen agent boot
check "none can be made: fails, still set up" "1 already set up" "$RC $(grep -o 'already set up' "$LOG")"
logged "warns" "no SSH host keys: sshd can't start"

echo "--- no key pair, #cloud-config user-data ---"
new_case cloud-config
printf '#cloud-config hunter2\nhostname: x\n' > "$WORK/cloud-config/user-data"
imds cloud-config; agent boot
check "agent succeeds" 0 "$RC"
check "no authorized_keys" no "$([[ -e $R/home/tester/.ssh/authorized_keys ]] && echo yes || echo no)"
logged "logs that there is no key pair" "no EC2 key pair"
logged "warns about #cloud-config" "USER-DATA IGNORED (#cloud-config)"
check "nothing to execute" "" "$(find "$R/var/lib/sal-init" -name 'user-data*')"
for first in '#cloud-config' '#include' '#cloud-boothook' '#cloud-x' '#part-handler' '## template: jinja' 'MIME-Version: 1.0' ''; do
  new_case kind; echo "$first hunter2" > "$WORK/kind/user-data"; imds kind; agent boot
  check "'$first': ignored, and nothing of it in the log" "1 0" \
    "$(grep -c 'USER-DATA IGNORED (' "$LOG") $(grep -c hunter2 "$LOG" || true)"; rm -r "$WORK/kind"
done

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
before=$(host_key); PORT=$(port_of "$WORK/closed")
BUDGET=30 agent boot
check "agent succeeds" 0 "$RC"
check "uses the short budget" yes "$([[ $SECS -le 5 ]] && echo yes || echo "${SECS}s")"
check "state file from the record" "INSTANCE_ID=$IID REGION=us-east-1 AVAILABILITY_ZONE=us-east-1a" "$(xargs < "$R/run/sal-init/state")"
check "state file: anyone may read it" 644 "$(state_mode)"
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
# An AMI copy of it, launched while the metadata service doesn't answer. The original's script never ran.
check "original: user-data pending" pending "$(pending)"
dmi i-0000000000000000b; BUDGET=8 agent boot
check "copy: fails after the long budget" "1 yes" "$RC $([[ $SECS -ge 7 ]] && echo yes || echo "${SECS}s")"   # the short one: 2 s
check "copy: the original's user-data is gone" "" "$(find "$R/var/lib/sal-init" -name 'user-data*')"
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

partial label; echo old > "$R/etc/hostname"
printf '{"/meta-data/local-hostname": {"body": "%064d.example.com"}}' 0 | faults; agent boot
check "hostname label of 64 characters" "0 old" "$RC $(cat "$R/etc/hostname")$(todo)"
partial kernel; echo old > "$R/etc/hostname"; touch "$WORK/bin/hostname.fails"; agent boot; rm "$WORK/bin/hostname.fails"
check "the kernel refuses the hostname: not written either" "0 old" "$RC $(cat "$R/etc/hostname")$(todo)"
logged "warns" "not tried again: hostname"

for kind in file directory; do
  partial "no-$kind"
  if [[ $kind == directory ]]; then echo x > "$R/home/tester/.ssh"; else mkdir -p "$R/home/tester/.ssh/authorized_keys"; fi
  agent boot
  check "what should be a $kind isn't" "0 pending" "$RC $(pending)$(todo)"
  logged "warns" "is not a $kind"; next_boot; check "next boot: done" 0 "$RC"
done

partial keys; printf 'ssh-ed25519 AAAAkey pair' > "$WORK/keys/key.pub"
faults <<< '{"/meta-data/public-keys/": {"body": "0=a\n1=b\n2=c"}, "/meta-data/public-keys/2/openssh-key": {"body": "ssh-rsa AAAAthird c\n"}}'
agent boot
check "three key pairs, one 404: the others are installed" "0 ssh-ed25519 AAAAkey pair ssh-rsa AAAAthird c" \
  "$RC $(xargs < "$R/home/tester/.ssh/authorized_keys")$(todo)"
logged "warns" "lists SSH key 1 but doesn't have it"; logged "warns that it gives up" "not tried again: login-keys"
next_boot; check "next boot: done" 0 "$RC"

for list in 'smoke' '<html>\\n</html>' ''; do
  partial list; printf '{"/meta-data/public-keys/": {"body": "%b"}}' "$list" | faults; agent boot
  check "key list '$list': no keys, the other steps work" "0 none pending" \
    "$RC $(ls "$R/home/tester/.ssh" 2>/dev/null || echo none) $(pending)$(todo)"
  logged "warns" "list of key pairs is not one"; rm -r "$WORK/list"
done
new_case odd-key; printf 'ssh-ed25519 AAAAkey pair\n-n\n-e x\\ty\n' > "$WORK/odd-key/key.pub"
imds odd-key; agent boot
check "lines that look like echo's options are copied as they are" "0 same" \
  "$RC $(cmp "$WORK/odd-key/key.pub" "$R/home/tester/.ssh/authorized_keys" && echo same)"

for link in .ssh .ssh/authorized_keys; do
  partial symlink; echo root > "$R/target"; mkdir "$R/dir"; dir_mode=$(stat -c %a "$R/dir")
  if [[ $link == .ssh ]]; then ln -s ../../dir "$R/home/tester/.ssh"
  else mkdir "$R/home/tester/.ssh"; ln -s ../../../target "$R/home/tester/.ssh/authorized_keys"; fi
  agent boot
  check "$link is a symlink: left alone, and so is its target" "0 link $dir_mode root pending" \
    "$RC $([[ -L $R/home/tester/$link ]] && echo link) $(stat -c %a "$R/dir")$(ls "$R/dir") $(cat "$R/target") $(pending)$(todo)"
  logged "warns" "$link is a symbolic link"; rm -r "$WORK/symlink"
done

echo "--- the user's files are only touched as the user ---"
partial as-user; sed -i "s/:$(id -u):$(id -g):/:$(($(id -u) + 1)):4321:/" "$R/etc/passwd"; rm -f "$WORK/bin/setpriv.log"
agent boot
check "drops root's ids and groups" "0 1 yes" \
  "$RC $(login_key) $(grep -q "^--reuid $(($(id -u) + 1)) --regid 4321 --clear-groups -- " "$WORK/bin/setpriv.log" && echo yes)$(todo)"
partial no-setpriv; sed -i "s/:$(id -u):/:$(($(id -u) + 1)):/" "$R/etc/passwd"; touch "$WORK/bin/setpriv.fails"
agent boot; rm "$WORK/bin/setpriv.fails"
check "can't become the user: nothing written, tried again" "1 login-keys no" \
  "$RC $(todo) $([[ -e $R/home/tester/.ssh ]] && echo yes || echo no)"

echo "--- one step fails for now: the others work, and the next boot does only that one ---"
partial no-key; echo '{"/meta-data/public-keys/0/openssh-key": {"status": 500}}' > "$WORK/no-key/faults"; agent boot
check "key pair unavailable" "1 login-keys pending ip-10-0-0-1" "$RC $(todo) $(pending) $(cat "$R/etc/hostname")"
echo mine > "$R/etc/hostname"; agent user-data; rm "$WORK/no-key/faults"; next_boot
check "next boot: installs the key" "0 1" "$RC $(todo)$(login_key)"
check "next boot: user-data not run again, hostname left alone" "none mine" "$(pending) $(cat "$R/etc/hostname")"

partial some-keys
faults <<< '{"/meta-data/public-keys/": {"body": "0=a\n1=b"}, "/meta-data/public-keys/1/openssh-key": {"status": 500}}'; agent boot
check "one of two key pairs unavailable: the other is installed" "1 login-keys 1" "$RC $(todo) $(login_key)"
faults <<< '{"/meta-data/public-keys/": {"body": "0=a\n1=b"}, "/meta-data/public-keys/1/openssh-key": {"body": "ssh-rsa AAAAsecond"}}'
next_boot; check "next boot: installs the second, the first only once" "0 1 2" "$RC $(login_key) $(wc -l < "$R/home/tester/.ssh/authorized_keys")"

partial owed; faults <<< '{"/meta-data/public-keys/0/openssh-key": {"status": 500}}'; agent boot
check "without a hardware id: something left to do" "1 login-keys" "$RC $(todo)"
IMDS=$PORT; PORT=1; next_boot; PORT=$IMDS
check "next boot, metadata service gone: still failed" "1 login-keys" "$RC $(todo)"
rm "$WORK/owed/faults"; next_boot; check "the boot after that: done" "0 1" "$RC $(todo)$(login_key)"

partial short
printf '{"/user-data": {"body": "#!/bin/sh\\necho one\\necho two\\n", "framing": "short"}}' | faults; agent boot
check "user-data cut off: not stored" "1 user-data 1 ip-10-0-0-1" "$RC $(todo) $(login_key) $(cat "$R/etc/hostname")"
check "nothing to execute" "" "$(find "$R/var/lib/sal-init" -name 'user-data*')"
rm "$WORK/short/faults"; next_boot; check "next boot: stores it" "0 pending" "$RC $(todo)$(pending)"
partial cut; faults <<< '{"/user-data": {"body": "#!/bin/sh", "framing": "cut"}}'; agent boot
check "answer cut off inside the headers: tried again" "1 user-data" "$RC $(todo)"
rm "$WORK/cut/faults"; next_boot; check "next boot: stores it" "0 pending" "$RC $(todo)$(pending)"

echo "--- user-data without one usable length: never used, not asked for again ---"
# The body is 28 bytes long.
for how in '"framing": "none"' '"framing": "chunked"' '"lengths": ["28"], "framing": "chunked"' '"lengths": ["28", "10"]' '"lengths": ["10", "28"]' '"lengths": [""]' \
  '"lengths": ["28x"]' '"lengths": ["65537"]' '"lengths": ["999999999"]'; do
  partial length; printf '{"/user-data": {"body": "#!/bin/sh\\necho one\\necho two\\n", %s}}' "$how" | faults; agent boot
  check "$how" "0 1 1 " "$RC $(login_key) $(grep -c ' /latest/user-data' "$WORK/length/imds.log") $(todo)$(find "$R/var/lib/sal-init" -name 'user-data*')"
  logged "warns" "without a usable length"; rm -r "$WORK/length"
done
partial same; printf '{"/user-data": {"body": "#!/bin/sh\\necho one\\necho two\\n", "lengths": ["28", "28"]}}' | faults; agent boot
check "the same length twice is fine" "0 pending" "$RC $(todo)$(pending)"
partial zero; faults <<< '{"/user-data": {"body": "", "lengths": ["0"]}, "/meta-data/public-keys/0/openssh-key": {"body": "", "lengths": ["0"]}}'
agent boot; check "length 0: no script, no key" "0 none " "$RC $(pending) $(login_key)$(todo)"
partial large; { echo '#!/bin/sh'; head -c 65526 /dev/zero | tr '\0' '#'; } > "$WORK/large/user-data"
kill "${PIDS[-1]}"; rm "$WORK/large/port"; imds large; agent boot
check "64 KiB is accepted" "0 65536" "$RC $(stat -c %s "$R/var/lib/sal-init/user-data.pending")"

echo "--- metadata service disabled (403): host keys, and no failed unit ---"
partial "off"; dmi "$IID"; faults <<< '{"/api/token": {"status": 403}}'; agent boot
check "nothing left to do" "0 ssh-ed25519" "$RC $(host_key | cut -d' ' -f1)$(todo)"
check "at once" yes "$([[ $SECS -le 3 ]] && echo yes || echo "${SECS}s")"
logged "warns" "it is disabled for this instance"; logged "warns that it gives up" "not tried again: login-keys user-data placement hostname"
next_boot; check "next boot: no warnings" "0 0" "$RC $(grep -c '^<4>' "$LOG" || true)"
rm "$WORK/off/faults"; echo login-keys > "$R/var/lib/sal-init/todo"; next_boot
check "a step put back on the list by hand is done" "0 1 none" "$RC $(login_key) $(pending)$(todo)"

echo "--- the list edited by hand ---"
partial edited; agent boot; echo mine > "$R/etc/hostname"
printf 'login_keys\r\nhostname\r\n\r\n' > "$R/var/lib/sal-init/todo"; next_boot
check "Windows line ends: the known step is done" "0 ip-10-0-0-1" "$RC $(cat "$R/etc/hostname")$(todo)"
logged "warns about the other" "unknown step in /var/lib/sal-init/todo, ignored: login_keys (there are: login-keys user-data"
check "once, and not about empty lines" 1 "$(grep -c 'unknown step' "$LOG")"
echo reboot > "$R/var/lib/sal-init/todo"; next_boot
check "only an unknown one: warns, nothing to do" "0 1" "$RC $(grep -c 'unknown step' "$LOG")$(todo)"
next_boot; check "next boot: no warning" "0 0" "$RC $(grep -c '^<4>' "$LOG" || true)"
echo user-data > "$R/var/lib/sal-init/todo"; next_boot
check "user-data, not yet run: stays pending" "0 pending" "$RC $(pending)$(todo)"; logged "says so" "stored already and will run"
agent user-data; echo user-data > "$R/var/lib/sal-init/todo"; next_boot
check "user-data that ran: not again" "0 none" "$RC $(pending)$(todo)"; logged "says how" "remove /var/lib/sal-init/user-data and"
rm "$R/var/lib/sal-init/user-data"; echo user-data > "$R/var/lib/sal-init/todo"; next_boot
check "doing that works" "0 pending" "$RC $(pending)$(todo)"

partial off-no-id; faults <<< '{"/api/token": {"status": 403}}'; agent boot
check "without a hardware id: not recorded" "0 ssh-ed25519 no" \
  "$RC $(host_key | cut -d' ' -f1) $([[ -e $R/var/lib/sal-init/instance ]] && echo yes || echo no)"
rm "$WORK/off-no-id/faults"; agent boot
check "enabled again: next boot sets it up" "0 1 pending" "$RC $(todo)$(login_key) $(pending)"

echo "--- the machine dies between storing user-data and noting that ---"
partial crash; agent boot; agent user-data
echo user-data > "$R/var/lib/sal-init/todo"; next_boot
check "the script is not stored again" "0 none" "$RC $(todo)$(pending)"

echo "--- no instance id: a stored script waits, as this may be a copy of the instance it is for ---"
# ran: which scripts ran
ran() { xargs 2>/dev/null < "$R/ran" || true; }
# shellcheck disable=SC2016  # expanded when the script runs
script() { printf '#!/bin/sh\necho %s >> "$(dirname "$0")/../../../ran"\n' "$1"; }
for kind in same copy; do
  new_case "id-$kind"; script original > "$WORK/id-$kind/user-data"; imds "id-$kind"; agent boot
  check "original: stored" "0 pending" "$RC $(pending)"
  IMDS=$PORT; PORT=1; agent boot; PORT=$IMDS
  logged "no id" "continuing as the instance recorded earlier: $IID"
  agent user-data; check "not run, kept" "1 pending " "$RC $(pending) $(ran)"; logged "warns" "user-data not run: without an instance id"
  if [[ $kind == copy ]]; then
    script copy | jq -Rs '{"/user-data": {body: .}, "/meta-data/instance-id": {body: "i-0000000000000000b"}}' | faults
  fi
  agent boot; agent user-data
  check "next boot, with an id: $kind" "0 none ${kind/same/original}" "$RC $(pending) $(ran)"
done

echo "--- the state file can't be written: fails, and the steps are done ---"
partial no-state
for text in INSTANCE_ID AVAILABILITY_ZONE; do      # at all; only the second time, with the placement
  rm -rf "${R:?}/var" "$R/etc/hostname" "$R/home/tester/.ssh"; echo "$text" > "$WORK/bin/install.fails"; agent boot
  check "without $text" "1 1 pending ip-10-0-0-1" "$RC $(login_key) $(pending) $(cat "$R/etc/hostname")$(todo)"
  logged "warns" "could not write /run/sal-init/state"
done
echo INSTANCE_ID > "$WORK/bin/install.fails"; agent boot; check "already set up" 1 "$RC"
IMDS=$PORT; PORT=1; agent boot; PORT=$IMDS; check "no instance id" 1 "$RC"
rm "$WORK/bin/install.fails"; next_boot
check "next boot: writes it" "0 AVAILABILITY_ZONE=us-east-1a" "$RC $(tail -1 "$R/run/sal-init/state")"

echo "--- the list of steps can't be written ---"
partial no-list; agent boot; echo hostname > "$R/var/lib/sal-init/todo"; mkdir "$R/var/lib/sal-init/todo.new"; next_boot
check "fails" "1 hostname" "$RC $(todo)"; logged "warns" "could not update /var/lib/sal-init/todo"
rmdir "$R/var/lib/sal-init/todo.new"; next_boot; check "next boot: done" 0 "$RC$(todo)"

echo "--- host keys can't be made ---"
partial no-keygen; no_keygen agent boot
check "fails, not recorded, no user-data" "1 none no" "$RC $(pending) $([[ -e $R/var/lib/sal-init/instance ]] && echo yes || echo no)"
agent boot; check "next boot: starts over" "0 pending" "$RC $(todo)$(pending)"

echo "--- two addresses: IPv4 first, IPv6 if that doesn't answer (these run at the same time) ---"
# pair <case> <IPv4> <IPv6>: a new instance with a key pair and a script, and 127.0.0.1 and ::1, on one port, as the
# two addresses. Each is
#   imds: the service, with a token of its own | late: that, after 3 s
#   closed: refuses connections, which fails as fast as having no address or route | silent: accepts and never answers
# $WORK/<case>/{4,6}.log have the requests (silent: the connections), and faults{4,6} replace answers.
# shellcheck disable=SC2329  # invoked by run
pair() {
  new_case "$1"; dmi "$IID"; HOST6=::1
  echo 'ssh-ed25519 AAAAkey pair' > "$WORK/$1/key.pub"; printf '#!/bin/sh\necho a script\n' > "$WORK/$1/user-data"
  : > "$WORK/$1/4.log"; : > "$WORK/$1/6.log"
  # Finds a port that is free on both, and holds it: also with SO_REUSEADDR only the service can share it.
  python3 - "$WORK/$1" "$2" "$3" <<'PY' & PIDS+=($!)
import socket, sys, threading, time
case = sys.argv[1]
def bound(family, address, port):
    s = socket.socket(family)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((address, port))
    return s
def silent(s, log):
    kept = []
    while True:
        kept.append(s.accept())
        with open(log, "a") as f:
            f.write("connection\n")
while True:
    four = bound(socket.AF_INET, "127.0.0.1", 0)
    port = four.getsockname()[1]
    try:
        six = bound(socket.AF_INET6, "::1", port)
        break
    except OSError:
        four.close()
for s, kind, name in (four, sys.argv[2], "4"), (six, sys.argv[3], "6"):
    if kind == "silent":
        s.listen(50)
        threading.Thread(target=silent, args=(s, f"{case}/{name}.log"), daemon=True).start()
with open(case + "/port", "w") as f:
    f.write(str(port))
time.sleep(60)
PY
  PORT=$(port_of "$WORK/$1/port")
  service "$1" 4 127.0.0.1 "$2"; service "$1" 6 ::1 "$3"
}
# shellcheck disable=SC2329  # invoked by run
service() {  # service <case> <4|6> <address> <kind>
  local wait=0
  case $4 in imds) ;; late) wait=3 ;; *) return 0 ;; esac
  (sleep "$wait"; IMDS_BIND=$3 IMDS_PORT=$PORT IMDS_TOKEN=token-of-$2 exec python3 "$ROOT_DIR/tests/imds.py" "$WORK/$1/up$2" \
    "$WORK/$1/user-data" "$WORK/$1/key.pub" "$WORK/$1/$2.log" amd64 02:00:00:00:00:01 "$WORK/$1/faults$2") & PIDS+=($!)
  [[ $wait -ne 0 ]] || port_of "$WORK/$1/up$2" >/dev/null
}
# shellcheck disable=SC2329  # invoked by run
requests() { wc -l < "$WORK/$1/$2.log"; }                    # requests <case> <4|6>
# shellcheck disable=SC2329  # invoked by run
codes() { sed 's/.* //' "$WORK/$1/$2.log" | sort -u | xargs; }  # the status codes it sent
# shellcheck disable=SC2329  # invoked by run
result() { echo "$RC $(todo)$(login_key) $(pending) $(cat "$R/etc/hostname" 2>/dev/null)"; }
DONE="0 1 pending ip-10-0-0-1"; NOTHING="1 login-keys user-data placement hostname"
# shellcheck disable=SC2329  # invoked by run
at_most() { check "$1: in at most $2 s" yes "$([[ $SECS -le $2 ]] && echo yes || echo "${SECS}s")"; }

# shellcheck disable=SC2329  # invoked by run
case_both() {
  pair both imds imds; agent boot
  check "both answer: set up" "$DONE" "$(result)"
  check "both answer: nothing sent over IPv6" 0 "$(requests both 6)"
}
# shellcheck disable=SC2329  # invoked by run
case_error() {
  pair error imds imds; echo '{"/api/token": {"status": 503}}' > "$WORK/error/faults4"; BUDGET=6 agent boot
  check "IPv4 answers with an error: that is an answer, nothing sent over IPv6" "$NOTHING 0" "$RC $(todo) $(requests error 6)"
  logged "says so" "(127.0.0.1: 503)"
}
# shellcheck disable=SC2329  # invoked by run
case_no-ipv4() {
  pair no-ipv4 closed imds; agent boot
  check "no IPv4: set up over IPv6" "$DONE" "$(result)"; at_most "no IPv4" 5
  check "one token, good for every request, and brackets in the Host header" "1 200" \
    "$(grep -c '^PUT' "$WORK/no-ipv4/6.log") $(codes no-ipv4 6)"
  logged "says so" "answers on [::1], not on 127.0.0.1 (no connection"
}
# shellcheck disable=SC2329  # invoked by run
case_hangs() {
  pair hangs silent imds; agent boot
  check "IPv4 connects but doesn't answer: set up over IPv6" "$DONE" "$(result)"
  check "IPv4 is left alone after that" 1 "$(requests hangs 4)"
  logged "says so" "not on 127.0.0.1 (timed out)"
  echo hostname > "$R/var/lib/sal-init/todo"; rm "$R/etc/hostname"; KNOWN=10 agent boot
  check "also within the 10 s of a known instance" "0 ip-10-0-0-1" "$RC $(todo)$(cat "$R/etc/hostname")"
}
# shellcheck disable=SC2329  # invoked by run
neither() {  # neither <IPv4> <IPv6>
  local name="IPv4 $1, IPv6 $2"
  local -A text=([closed]='no connection or a broken answer' [silent]='timed out')
  pair "neither-$1-$2" "$1" "$2"; BUDGET=9 agent boot
  check "$name: everything still to do" "$NOTHING" "$RC $(todo)"; at_most "$name" 14   # 9 s, and making the host keys
  logged "says what was tried" \
    "api/token in time (127.0.0.1: ${text[$1]}; [::1]: ${text[$2]}. Over IPv6 it only answers if HttpProtocolIpv6 is enabled"
}
# shellcheck disable=SC2329  # invoked by run
case_refused() {
  # EC2 doesn't answer at all if the IPv6 endpoint is off, but that isn't documented.
  pair refused closed imds; echo '{"/api/token": {"status": 403}}' > "$WORK/refused/faults6"; BUDGET=6 agent boot
  check "IPv6 refuses (403): not final" "$NOTHING" "$RC $(todo)"; logged "says so" "[::1]: 403."
}
# shellcheck disable=SC2329  # invoked by run
late() {  # late <IPv6>: as while the network comes up. IPv4 is there after 3 s
  pair "late-$1" late "$1"; echo '{"/api/token": {"status": 403}}' > "$WORK/late-$1/faults6"; agent boot
  check "IPv4 comes up late, IPv6 $1: set up over IPv4" "$DONE" "$(result)"; at_most "IPv6 $1" 8
}
# shellcheck disable=SC2329  # invoked by run
case_one-address() {
  pair one-address closed closed; HOST6='' BUDGET=4 agent boot
  check "only SAL_INIT_IMDS_HOST set: the real IPv6 address isn't tried" "1 1 0" \
    "$RC $(grep -c '(127.0.0.1: no connection or a broken answer)' "$LOG") $(grep -c fd00 "$LOG" || true)"
}
CASES=(); JOBS=()
run() {  # run <case> [argument...]
  local out; out=$WORK/out-$(tr ' ' - <<< "$*")
  # shellcheck disable=SC2030,SC2031  # each has its own variables
  (PIDS=(); trap 'kill "${PIDS[@]}" 2>/dev/null || true' EXIT; "$@") > "$out" 2>&1 & JOBS+=($!); CASES+=("$out")
}
run case_both; run case_error; run case_no-ipv4; run case_hangs; run case_refused; run case_one-address
run late silent; run late imds
for four in closed silent; do run neither $four closed; run neither $four silent; done
for i in "${!JOBS[@]}"; do
  rc=0; wait "${JOBS[i]}" || rc=$?
  cat "${CASES[i]}"
  check "${CASES[i]##*/out-} ran to its end" 0 "$rc"
  FAILS=$((FAILS + $(grep -c '^FAIL ' "${CASES[i]}" || true)))
done

[[ $FAILS -eq 0 ]] && echo "SAL-INIT TESTS PASSED" || echo "SAL-INIT TESTS FAILED: $FAILS"
exit $((FAILS > 0))
