#!/bin/bash
# Smoke checks run inside the booted guest (piped over SSH by tests/boot.sh and tests/ec2-smoke.sh).
# Every check runs; the script exits non-zero if any failed.
# Usage: bash -s -- <boot: first|second> <hostname> <instance-id> <root-dev> <min-root-mib> [region] [ntp-server]
# Env (from the distro config's TEST_*, see distros/ubuntu/config.sh; defaults are Ubuntu's):
#   SAL_FAMILY=apt|dnf (package manager), SAL_USER, SAL_KERNEL, SAL_APT_HOST, SAL_INIT, SAL_NO_MODULES, SAL_NO_PING; SAL_IPV6_ONLY=1 in an IPv6-only subnet;
#   SAL_FIRMWARE=uefi|bios: what the instance must have booted by (empty: not checked)
set -uo pipefail
BOOT=$1 WANT_HOST=$2 WANT_IID=$3 WANT_ROOT=$4 MIN_ROOT_MIB=$5 WANT_REGION=${6:-us-east-1} WANT_NTP=${7:-169.254.169.123}
SAL_USER=${SAL_USER:-ubuntu} SAL_KERNEL=${SAL_KERNEL:--aws$} SAL_APT_HOST=${SAL_APT_HOST:-archive.ubuntu.com}
SAL_INIT=${SAL_INIT:-cloud-init} SAL_NO_MODULES=${SAL_NO_MODULES:-} SAL_NO_PING=${SAL_NO_PING:-} SAL_IPV6_ONLY=${SAL_IPV6_ONLY:-0} SAL_FIRMWARE=${SAL_FIRMWARE:-}
FAILS=0 DNF=; [[ ${SAL_FAMILY:-apt} != dnf ]] || DNF=1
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
# In an IPv6-only subnet one kind of warning is normal: cloud-init asks the metadata service for a token over an address
# that doesn't work yet, and says so for every try. Those are left out, only there, however cloud-init words them.
ci=$(timeout 300 cloud-init status --wait --format json 2>/dev/null)
ci_summary=$(python3 - "$ci" "$SAL_IPV6_ONLY" <<'EOF'
import json, sys
s = json.loads(sys.argv[1] or "{}")
errs = s.get("errors") or []
def expected(warning):
    address = "fd00:ec2::254" in warning or "169.254.169.254" in warning
    return sys.argv[2] == "1" and address and "token" in warning.lower()
rec = {k: [w for w in v if not expected(w)] for k, v in (s.get("recoverable_errors") or {}).items()}
rec = {k: v for k, v in rec.items() if v}
print("status=%s errors=%d recoverable=%s" % (s.get("status"), len(errs), json.dumps(rec, sort_keys=True)))
EOF
)
# Amazon's cloud-init is 22.2: no JSON.
if [[ -n $DNF ]]; then
  ci_summary="$(cloud-init status --wait | xargs), errors $(sudo -n python3 -c 'import json; print(json.load(open("/run/cloud-init/result.json"))["v1"]["errors"])')"
  check cloud-init "status: done, errors []" "$ci_summary"
else
  check cloud-init "status=done errors=0 recoverable={}" "$ci_summary"
fi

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
[[ -z $SAL_FIRMWARE ]] || check firmware "$SAL_FIRMWARE" "$([[ -d /sys/firmware/efi ]] && echo uefi || echo bios)"
check console-ttyS0 yes "$(grep -qw 'console=ttyS0,115200n8' /proc/cmdline && echo yes || echo no)"

# udev loads the drivers that are modules. EC2's network driver (ena) is one; QEMU's virtio-net is not,
# so without udev only the EC2 test would fail.
check udev active "$(systemctl is-active systemd-udevd)"

# Access and credentials.
check sudo ok "$(sudo -n true 2>&1 && echo ok)"
locked=L; [[ -z $DNF ]] || locked=LK   # Red Hat's passwd
check "password-$SAL_USER" $locked "$(sudo -n passwd -S "$SAL_USER" | awk '{print $2}')"
check password-root $locked "$(sudo -n passwd -S root | awk '{print $2}')"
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
# At any volume size. resize2fs may leave a tail too small to use.
gap=$(( $(sudo -n blockdev --getsize64 "$src") - $(sudo -n dumpe2fs -h "$src" 2>/dev/null | awk '/^Block count:/ {n=$3} /^Block size:/ {s=$3} END {printf "%.0f\n", n * s}') ))
[[ $gap -lt 1048576 ]] && ok root-fills-partition "$gap bytes unused" || bad root-fills-partition "$gap bytes of $src unused"

# Networking: network config from IMDS (written by the first-boot system), default route, DNS via resolved stub.
if [[ $SAL_INIT == cloud-init ]]; then
  [[ -n $DNF ]] || check netplan present "$(ls /etc/netplan/50-cloud-init.yaml >/dev/null 2>&1 && echo present)"
  # Nobody attached an interface, so if cloud-init's hook for that ran, it took the interface the instance booted with for a
  # new one (lib/bootstrap.sh). Its udev rule is there from the second boot on. Zero: not started in this boot.
  [[ $BOOT == first ]] || check no-hotplug-at-boot 0 "$(systemctl show -P ExecMainStartTimestampMonotonic cloud-init-hotplugd.service)"
fi
if [[ $SAL_IPV6_ONLY == 1 ]]; then   # EC2 gives a link-local IPv4 address there, for its own services, but no way out
  check default-route "IPv6 only" "$(ip -6 route show default | grep -q . && echo IPv6)$(ip -4 route show default | grep -q . && echo ' and IPv4' || echo ' only')"
else
  check default-route present "$(ip -4 route show default | grep -q . && echo present)"
fi
want=stub-resolv.conf; [[ -z $DNF ]] || want=resolv.conf   # Amazon's choice: the servers themselves, not the stub
check resolv-conf "/run/systemd/resolve/$want" "$(readlink -f /etc/resolv.conf)"
# DNS and the package mirror are outside the image, and one that fails its checks on EC2 is deleted. So those
# two get three tries, 10 and 20 s apart: a hiccup passes, a broken configuration fails all of them.
for wait in 10 20 0; do
  dns=$(getent ahosts "$SAL_APT_HOST" >/dev/null && echo ok)
  [[ $dns != ok && $wait != 0 ]] || break
  echo "INFO dns: no answer for $SAL_APT_HOST, trying again in $wait s"; sleep "$wait"
done
check dns ok "$dns"

# The boot doesn't wait for checks and lookups that nobody in a VPC answers (lib/bootstrap.sh, distros/debian/config.sh).
# The interface with a default route, IPv4 or else IPv6: an IPv6-only subnet gives no IPv4 one.
nic=$({ ip -4 -o route show default; ip -6 -o route show default; } | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1)
check no-ipv6-dad 0 "$(cat "/proc/sys/net/ipv6/conf/$nic/accept_dad" 2>&1)"
# What is in effect: "resolvectl llmnr" shows the interface's own setting on Debian 12, also when it is off for all.
scopes=$(resolvectl status "$nic" 2>&1 | sed -n 's/^ *Current Scopes: //p')
[[ -n $scopes && $scopes != *LLMNR* ]] && ok no-llmnr "$scopes" || bad no-llmnr "scopes of $nic: '$scopes'"

# Unprivileged ping: needs the file capability on ping (kept by the build) or net.ipv4.ping_group_range.
if [[ -z $SAL_NO_PING ]]; then check ping ok "$(ping -c1 -W5 127.0.0.1 >/dev/null 2>&1 && echo ok)"; fi

# Time sync (systemd-timesyncd) within 90 s, from the expected server (on EC2: Amazon Time Sync).
for _ in $(seq 90); do
  [[ $(timedatectl show -p NTPSynchronized --value) == yes ]] && break; sleep 1
done
check ntp-synchronized yes "$(timedatectl show -p NTPSynchronized --value)"
if [[ -n $DNF ]]; then   # chrony: Amazon's pool on the internet, and on EC2 the link-local server
  if [[ $WANT_NTP == 169.254.* ]]; then check ntp-server "$WANT_NTP" "$(chronyc -n sources | awk '$1 == "^*" {print $2}')"
  else check ntp-source yes "$(chronyc -n sources | grep -q '^^\*' && echo yes)"; fi
else check ntp-server "$WANT_NTP" "$(timedatectl show-timesync -p ServerName --value 2>&1)"
fi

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
quiet=(--quiet); [[ -z $DNF ]] || quiet=()   # Red Hat's doesn't know the option, and does nothing then
sudo -n update-alternatives "${quiet[@]}" --remove "$alt" /bin/true; rm -f "$page"

# Wrong block contents, e.g. from blocks the published snapshot omits. A bad block only shows when it
# is read, so on the first boot read every file first. Metadata checksums make ext4 count and log bad
# metadata; file data has no checksum, so compare the packaged files (conffiles and files the image
# leaves out aside).
if [[ $BOOT == first ]]; then
  # A file removed between find and cat is not a read error.
  read_errors=$(sudo -n env LC_ALL=C find / /boot/efi -xdev -type f -exec cat {} + 2>&1 >/dev/null \
    | grep -v ': No such file or directory$' | head -5)
  check read-all-files "" "$read_errors"
  if [[ -n $DNF ]]; then
    # Not: the mode of / (755; the package says 555), modes and times on the ESP, which FAT doesn't have, and the time of depmod's files.
    changed=$(sudo -n rpm -Va 2>/dev/null | grep -vE '^missing |^.{9}  [cg] |^\.M\.{7}    /$|^\.[M.]\.{5}[T.]\.    /boot/efi/|^\.{7}T\.    /lib/modules/[^/]*/modules\.' | head -10)
  else changed=$(sudo -n dpkg --verify 2>&1 | grep -v -e '^missing ' -e '^......... c ' | head -10); fi
  check package-files "" "$changed"
fi
# The image leaves the inode tables unmarked (lib/disk.sh); until lazy init has zeroed them, their
# unused parts may hold random data. It starts within 5 s of the read-write mount and then pauses 10
# times as long as each group took, so a few seconds for this volume, normally over during the first
# boot. 120 s more on the second leaves room for slow disks and emulation.
if [[ $BOOT == second ]]; then
  for _ in $(seq 60); do
    unzeroed=$(sudo -n dumpe2fs "$src" 2>/dev/null |
      awk '/^Group [0-9]+:/ {n++; if (!/ITABLE_ZEROED/) u++} END {print n ? u+0 : "no groups listed"}')
    [[ $unzeroed != 0 ]] || break
    sleep 2
  done
  check itables-zeroed "0 groups left" "$unzeroed groups left"
fi
sudo -n journalctl --sync
fs_errors=$(sudo -n journalctl -b -k --no-pager -q | grep -E 'EXT4-fs error|FAT-fs \(.*\): error|checksum invalid' | head -5)
check fs-kernel-errors "" "$fs_errors"
check ext4-error-count 0 "$(cat "/sys/fs/ext4/$(basename "$(readlink -f "$(findmnt -no SOURCE /)")")/errors_count" 2>&1)"

if [[ -n $DNF ]]; then
  check selinux "Permissive, 0 denials" "$(getenforce), $(sudo -n journalctl -b --no-pager -q | grep -cE 'avc: +denied') denials"
  check selinux-unlabelled "" "$(sudo -n find / -xdev -context '*:unlabeled_t:*' 2>/dev/null | head -5)"
  # The database is in a mode that only root can read if the build left its write-ahead log out (lib/rpmdb.py).
  check rpm-as-user ok "$(rpm -q rpm >/dev/null && echo ok)"
  # Every kernel boots with our arguments: nothing that was found on a build host or here.
  # xargs: grub2-mkconfig leaves a space at the end.
  boot_entries() { sudo -n sh -c 'grep -h ^options /boot/loader/entries/*.conf' | sed 's/ *$//' | sort -u; }
  want=$(xargs < /etc/kernel/cmdline)
  check boot-entries "options $want" "$(boot_entries)"
  check cmdline-root "root=UUID=$(sudo -n blkid -s UUID -o value "$src")" "$(grep -oE 'root=[^ ]*' /proc/cmdline)"
  check cmdline "$want" "$(sed 's/^BOOT_IMAGE=[^ ]* //' /proc/cmdline | xargs)"
  # The second boot is with a grub.cfg made by grub2-mkconfig, below. Its errors would be on the serial port, which tests/boot.sh reads.
  if [[ $BOOT == second ]]; then check grub-regenerated 1 "$(sudo -n grep -c 'generated by grub2-mkconfig' /boot/grub2/grub.cfg)"; fi
fi
if [[ $BOOT == first && -n $DNF ]]; then
  # The plugin (distros/amazonlinux/dnf-plugin.py) with this dnf. A normal server can look for updates and install something
  # (repository, keys, DNS, HTTPS all work).
  for wait in 10 20 0; do
    out=$(sudo -n dnf -q check-update 2>&1); rc=$?
    [[ $rc != 0 && $rc != 100 && $wait != 0 ]] || break   # 100: there are updates
    sleep "$wait"
  done
  [[ $rc == 0 || $rc == 100 ]] && ok dnf-check-update "$(grep -cE '^\S+\.\S+ +\S+ +\S+$' <<<"$out") updates" || bad dnf-check-update "exit $rc: $(tail -1 <<<"$out")"
  # What dnf makes of the file lists if it loads them.
  check dnf-plugin-filelists "" "$(sudo -n find /var/cache/dnf -name '*-filenames.solvx')"
  out=$(sudo -n dnf -y -q install tree 2>&1) && out=$(rpm -q --qf '%{NAME}' tree)
  check dnf-install tree "$(tail -1 <<<"$out")"
  check dnf-plugin-cache "" "$(sudo -n find /var/cache/dnf -type f -size +1M)"
  check dnf-remove ok "$(sudo -n dnf -y -q remove tree >/dev/null 2>&1; rpm -q tree >/dev/null || echo ok)"
  # dnf goes on without a plugin that fails. No repository: without the plugin dnf needs more memory for that than small instances have.
  p=$(mktemp -d)
  for broken in 'this is no Python' 'import nothing.of.that.name' "$(printf 'import dnf\nclass P(dnf.Plugin):\n    name = "sal_ami"\n    def config(self):\n        raise RuntimeError("x")')"; do
    printf '%s\n' "$broken" > "$p/sal_ami.py"
    out=$(sudo -n dnf --setopt=pluginpath="$p" --disablerepo='*' -q list --installed rpm 2>&1); rc=$?
    check dnf-broken-plugin "0 1 noticed" "$rc $(grep -c '^rpm\.' <<<"$out") $(grep -qE 'sal_ami|RuntimeError' <<<"$out" && echo noticed)"
  done
  sudo -n rm -rf "$p"
  # The cache of a user who isn't root. Other files of his in /var/tmp stay.
  out=$(dnf -q list --available tree 2>&1); rc=$?
  check dnf-as-user "0 1 none left" "$rc $(grep -c '^tree\.' <<<"$out") $(compgen -G '/var/tmp/dnf-*' || echo none left)"

  # user-data's ssh_pwauth: true, by the function that cloud-init calls for it. sshd isn't told, and the file is put back.
  conf=/etc/ssh/sshd_config; copy=$(sudo -n cat $conf | base64 -w 0)
  sudo -n python3 -c 'from cloudinit.ssh_util import update_ssh_config; update_ssh_config({"PasswordAuthentication": "yes"})'
  check ssh-pwauth yes "$(sudo -n sshd -T 2>/dev/null | awk '$1 == "passwordauthentication" {print $2}')"
  base64 -d <<<"$copy" | sudo -n tee $conf >/dev/null
  check ssh-pwauth-restored no "$(sudo -n sshd -T 2>/dev/null | awk '$1 == "passwordauthentication" {print $2}')"

  # An administrator changes /etc/default/grub: by grub2-mkconfig, or by the next kernel upgrade, which then runs it. Nothing may
  # get lost that the build set (dnf_base in lib/dnf.sh). The next boot is from this.
  sudo -n touch /etc/default/grub
  out=$(sudo -n grub2-mkconfig -o /boot/grub2/grub.cfg 2>&1) || bad grub-mkconfig "$(tail -n 3 <<<"$out")"
  cfg=$(sudo -n cat /boot/grub2/grub.cfg)
  check grub-mkconfig-entries "options $want" "$(boot_entries)"
  check grub-mkconfig-cmdline "$want" "$(xargs < /etc/kernel/cmdline)"
  check grub-mkconfig-timeout "set timeout=0" "$(grep -oE 'set timeout=[0-9]+' <<<"$cfg" | sort -u)"
  check grub-mkconfig-terminal "console serial" "$(sed -nE 's/^[[:space:]]*terminal_output //p' <<<"$cfg" | sort -u | xargs)"
  check grub-mkconfig-fonts 0 "$(grep -cE 'loadfont|gfxterm' <<<"$cfg")"
fi
if [[ $BOOT == first && -z $DNF ]]; then
  # A normal server can update its package index (sources, keyring, DNS, HTTP all work).
  for wait in 10 20 0; do
    out=$(sudo -n apt-get update -q 2>&1); rc=$?
    if [[ $rc -eq 0 ]] && ! grep -qE '^(W|E|Err):' <<<"$out"; then ok apt-update ok; break; fi
    if [[ $wait == 0 ]]; then bad apt-update "rc=$rc"; else echo "INFO apt-update: rc=$rc, trying again in $wait s"; fi
    grep -E '^(W|E|Err):' <<<"$out" | sed 's/^/  /'
    sleep "$wait"
  done
fi

echo "INFO boot-id: $(cat /proc/sys/kernel/random/boot_id)"
echo "INFO kernel: $(uname -r)"
echo "INFO boot time: $(systemd-analyze 2>&1 | head -1)"
# The same times, for tests/ec2-smoke.sh: microseconds since the kernel started (doc/metrics.md).
systemctl show -p UserspaceTimestampMonotonic -p FinishTimestampMonotonic | sed 's/^/METRIC /'
# When a login with the key of an EC2 key pair could first work, which is the last of these: sshd listens (or ssh.socket
# for it), systemd-user-sessions has lifted the refusal of everybody but root, and the keys are installed. With cloud-init
# the second waits for the third. sal-init only holds up ssh.service, not a socket. Not recorded if one of them is unknown.
# The smoke test's own key on a sal-init image comes later, with its user-data script. That is the test's doing, not the
# image's, so it is not counted.
unit=ssh.service; [[ -z $DNF ]] || unit=sshd.service; [[ $(systemctl is-active ssh.socket) != active ]] || unit=ssh.socket
units=("$unit" systemd-user-sessions.service); [[ $SAL_INIT != sal-init ]] || units+=(sal-init.service)
times=$(systemctl show -P ActiveEnterTimestampMonotonic "${units[@]}" | grep . | sort -n)
[[ $(head -n 1 <<<"$times") -eq 0 ]] || echo "METRIC LoginPossibleTimestampMonotonic=$(tail -n 1 <<<"$times")"
# Where the boot's time went. For whoever looks into a slow boot in a CI log: no check reads it.
echo "INFO slowest units:"; systemd-analyze blame --no-pager 2>&1 | head -n 15 | sed 's/^/  /'
echo "INFO what the end of the boot waited for:"; systemd-analyze critical-chain --no-pager 2>&1 | grep -v '^The time' | sed 's/^/  /'
echo "INFO what $unit waited for:"; systemd-analyze critical-chain "$unit" --no-pager 2>&1 | grep -v '^The time' | sed 's/^/  /'
if [[ $SAL_INIT == cloud-init ]]; then
  echo "INFO slowest cloud-init steps of this boot:"
  # cloud-init lists all boots in its log, this one last.
  cloud-init analyze blame 2>&1 | awk '/^-- Boot Record/ {n = 0} /^ / {line[n++] = $0} END {for (i = 0; i < n && i < 10; i++) print line[i]}'
fi
echo "INFO root: $src $((size / 1048576)) MiB, $(df -m --output=avail / | tail -1 | tr -d ' ') MiB free"
echo "INFO journal errors this boot: $(sudo -n journalctl -b -p err --no-pager -q | wc -l)"
sudo -n journalctl -b -p err --no-pager -q | sed 's/^/  /' | head -20
[[ $FAILS -eq 0 ]] && echo "GUEST CHECKS PASSED ($BOOT boot)" || echo "GUEST CHECKS FAILED: $FAILS ($BOOT boot)"
exit $(( FAILS > 0 ))
