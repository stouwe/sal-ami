#!/bin/bash
# Smoke checks run inside the booted guest (piped over SSH by tests/boot.sh and tests/ec2-smoke.sh).
# Every check runs; the script exits non-zero if any failed.
# Usage: bash -s -- <boot: first|second> <hostname> <instance-id> <root-dev> <min-root-mib> [region] [ntp-server]
# Env (from the distro config's TEST_*, see distros/ubuntu/config.sh; defaults are Ubuntu's):
#   SAL_USER, SAL_KERNEL, SAL_APT_HOST, SAL_INIT, SAL_NO_MODULES
set -uo pipefail
BOOT=$1 WANT_HOST=$2 WANT_IID=$3 WANT_ROOT=$4 MIN_ROOT_MIB=$5 WANT_REGION=${6:-us-east-1} WANT_NTP=${7:-169.254.169.123}
SAL_USER=${SAL_USER:-ubuntu} SAL_KERNEL=${SAL_KERNEL:--aws$} SAL_APT_HOST=${SAL_APT_HOST:-archive.ubuntu.com}
SAL_INIT=${SAL_INIT:-cloud-init} SAL_NO_MODULES=${SAL_NO_MODULES:-}
FAILS=0
ok()   { echo "PASS $1: $2"; }
bad()  { echo "FAIL $1: $2"; FAILS=$((FAILS + 1)); }
# check <name> <expected> <actual>
check() { [[ "$3" == "$2" ]] && ok "$1" "$3" || bad "$1" "got '$3', want '$2'"; }

# Boot finished and nothing failed. --wait blocks until startup jobs are done.
state=$(timeout 300 systemctl is-system-running --wait 2>&1)
check system-state running "$state"
[[ "$state" == running ]] || systemctl --failed --no-legend | sed 's/^/  failed unit: /'

# First-boot system: its own checks, and where to read what it learned from IMDS (iid, region).
iid='' region=''
case "$SAL_INIT" in
cloud-init)
# Finished without errors or warnings ("recoverable errors").
ci=$(timeout 300 cloud-init status --wait --format json 2>/dev/null)
ci_summary=$(python3 - "$ci" <<'EOF'
import json, sys
s = json.loads(sys.argv[1] or "{}")
errs = s.get("errors") or []
rec = {k: v for k, v in (s.get("recoverable_errors") or {}).items() if v}
print("status=%s errors=%d recoverable=%s" % (s.get("status"), len(errs), json.dumps(rec, sort_keys=True)))
EOF
)
check cloud-init "status=done errors=0 recoverable={}" "$ci_summary"

check datasource aws "$(cloud-init query v1.cloud_name 2>&1)"
iid=$(cloud-init query v1.instance_id 2>&1)
region=$(cloud-init query v1.region 2>&1)
;;
sal-init)
check sal-init "active success" "$(systemctl is-active sal-init) $(systemctl show -P Result sal-init)"
# The user-data script runs on the first boot only.
want=inactive; [[ $BOOT == first ]] && want=active
check sal-init-user-data "$want success" "$(systemctl is-active sal-init-user-data) $(systemctl show -P Result sal-init-user-data)"
check no-cloud-init ok "$(command -v cloud-init || echo ok)"
check no-python ok "$(command -v python3 || echo ok)"
iid=$(sed -n 's/^INSTANCE_ID=//p' /run/sal-init/state)
region=$(sed -n 's/^REGION=//p' /run/sal-init/state)
;;
*) bad init "no checks for SAL_INIT=$SAL_INIT" ;;
esac
check instance-id "$WANT_IID" "$iid"
check region "$WANT_REGION" "$region"
check hostname "$WANT_HOST" "$(hostname)"
[[ $(uname -r) =~ $SAL_KERNEL ]] && ok kernel-flavour "$(uname -r)" || bad kernel-flavour "$(uname -r) does not match $SAL_KERNEL"
check console-ttyS0 yes "$(grep -qw 'console=ttyS0,115200n8' /proc/cmdline && echo yes || echo no)"

# udev loads the drivers that are modules. EC2's network driver (ena) is one; QEMU's virtio-net is not,
# so without udev only the EC2 test would fail.
check udev active "$(systemctl is-active systemd-udevd)"

# Access and credentials.
check sudo ok "$(sudo -n true 2>&1 && echo ok)"
check "password-$SAL_USER" L "$(sudo -n passwd -S "$SAL_USER" | awk '{print $2}')"
check password-root L "$(sudo -n passwd -S root | awk '{print $2}')"
check sshd-password-auth no "$(sudo -n sshd -T 2>/dev/null | awk '$1 == "passwordauthentication" {print $2}')"
# shellcheck disable=SC2012  # only counting; host key names are fixed
n_keys=$(ls /etc/ssh/ssh_host_*_key.pub 2>/dev/null | wc -l)
[[ $n_keys -ge 1 ]] && ok ssh-host-keys "$n_keys generated" || bad ssh-host-keys "none in /etc/ssh"
check machine-id ok "$(grep -qE '^[0-9a-f]{32}$' /etc/machine-id && echo ok || cat /etc/machine-id)"

# Root filesystem: by expected device, ext4, grown to the volume size.
read -r src fstype size < <(findmnt -bno SOURCE,FSTYPE,SIZE /)
check root-device "$WANT_ROOT" "$src"
check root-fstype ext4 "$fstype"
[[ $((size / 1048576)) -ge $MIN_ROOT_MIB ]] && ok root-grown "$((size / 1048576)) MiB" \
  || bad root-grown "$((size / 1048576)) MiB < $MIN_ROOT_MIB MiB (partition or filesystem not grown?)"

# Networking: network config from IMDS (written by the first-boot system), default route, DNS via resolved stub.
if [[ $SAL_INIT == cloud-init ]]; then
  check netplan present "$(ls /etc/netplan/50-cloud-init.yaml >/dev/null 2>&1 && echo present)"
fi
check default-route present "$(ip -4 route show default | grep -q . && echo present)"
check resolv-conf /run/systemd/resolve/stub-resolv.conf "$(readlink -f /etc/resolv.conf)"
check dns ok "$(getent ahosts "$SAL_APT_HOST" >/dev/null && echo ok)"

# Unprivileged ping: needs the file capability on ping (kept by the build) or net.ipv4.ping_group_range.
# An image without ping (ubuntu-nano) has nothing to check.
if command -v ping >/dev/null; then check ping ok "$(ping -c1 -W5 127.0.0.1 >/dev/null 2>&1 && echo ok)"; fi

# Time sync (systemd-timesyncd) within 90 s, from the expected server (on EC2: Amazon Time Sync).
for _ in $(seq 90); do
  [[ $(timedatectl show -p NTPSynchronized --value) == yes ]] && break; sleep 1
done
check ntp-synchronized yes "$(timedatectl show -p NTPSynchronized --value)"
check ntp-server "$WANT_NTP" "$(timedatectl show-timesync -p ServerName --value 2>&1)"

# Kernel modules load with all their dependencies (the image leaves out drivers for hardware EC2 doesn't
# have, see doc/size.md). -a tries all of them; built-in ones succeed too.
mods=()
for m in ena nvme virtio_blk efa xfs btrfs overlay nf_tables ip_vs wireguard \
  vxlan bridge bonding nfs nfsd cifs dm_crypt raid1 iscsi_tcp zram openvswitch sctp tls kvm vhost_net; do
  [[ " $SAL_NO_MODULES " == *" $m "* ]] || mods+=("$m")   # except those the distro's kernel is built without
done
check modules ok "$(sudo -n modprobe -a "${mods[@]}" 2>&1 && echo ok)"

# Packages with man pages outside /usr/share/man (Java, PostgreSQL) link them there with update-alternatives,
# which fails, and the package install with it, when the section directory is missing.
alt=sal-ami-check; page=$(mktemp); slaves=()
for s in {1..8}; do slaves+=(--slave "/usr/share/man/man$s/$alt.$s" "$alt.$s" "$page"); done
out=$(sudo -n update-alternatives --install "/usr/local/bin/$alt" "$alt" /bin/true 1 "${slaves[@]}" 2>&1) && out=ok
check man-alternatives ok "$out"
sudo -n update-alternatives --quiet --remove "$alt" /bin/true; rm -f "$page"

if [[ $BOOT == first ]]; then
  # A normal server can update its package index (sources, keyring, DNS, HTTP all work).
  out=$(sudo -n apt-get update -q 2>&1); rc=$?
  if [[ $rc -eq 0 ]] && ! grep -qE '^(W|E|Err):' <<<"$out"; then ok apt-update ok
  else bad apt-update "rc=$rc"; grep -E '^(W|E|Err):' <<<"$out" | sed 's/^/  /'; fi
fi

echo "INFO boot-id: $(cat /proc/sys/kernel/random/boot_id)"
echo "INFO kernel: $(uname -r)"
echo "INFO boot time: $(systemd-analyze 2>&1 | head -1)"
echo "INFO root: $src $((size / 1048576)) MiB, $(df -m --output=avail / | tail -1 | tr -d ' ') MiB free"
echo "INFO journal errors this boot: $(sudo -n journalctl -b -p err --no-pager -q | wc -l)"
sudo -n journalctl -b -p err --no-pager -q | sed 's/^/  /' | head -20
[[ $FAILS -eq 0 ]] && echo "GUEST CHECKS PASSED ($BOOT boot)" || echo "GUEST CHECKS FAILED: $FAILS ($BOOT boot)"
exit $(( FAILS > 0 ))
