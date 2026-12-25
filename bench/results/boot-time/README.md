# Data of doc/boot-time.md

Not in the folder above, because [report.py](../../report.py) makes the comparison with the official images from every session there.

- `<run id>.json`: sessions of [tests/ec2-bench.sh](../../../tests/ec2-bench.sh), in the format of [bench/README.md](../../README.md). `-latest`
  is the promoted image of that moment, `-branch` the image with the changes. `20261224T150850Z-da11d9` has the first launches of the
  new AMIs, whose snapshots are slow then; the doc uses `20261224T151125Z-2dcf34`.
- `20261224-reboots.tsv`: one line per reboot, for duplicate address detection (`dad`). On one c7a.medium per image, launched from the
  promoted AMI: the other settings of the doc made by hand, then 24 reboots, with `/etc/sysctl.d/60-sal-ami.conf` there (`off`) or
  removed (`on`) in the order off, on, on, off. `accept_dad` is what the kernel had. Times are systemd's, counted from the start of
  userspace; `ssh_ms` is what `tests/guest-checks.sh` calls `LoginPossibleTimestampMonotonic`. `dhcp_delay_s` is dhcpcd's random wait
  where the journal had it. The images named `-nosettle` didn't have the change to `cloud-init-hotplugd.socket`.
- `20261225-first-launches.tsv`: the first launch of each AMI that CI published, one line per launch, from the logs of the EC2 smoke tests. `layout` is `old`
  before `image.raw` was written from the files, and `new` since. `kernel_start_s`, `systemd_start_s` and `login_possible_s` count from the launch call. The kernel's
  start comes from the console's `setting system clock to`, which has whole seconds: half a second is added, so it can be off by that much. `kernel_s` is systemd's
  own, exact number. `login_possible_s` is empty where the test didn't record it yet. Launches whose logs lack one of these times have no line.
