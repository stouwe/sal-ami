# Benchmark results

`results/<run id>.json` has one session of [tests/ec2-bench.sh](../tests/ec2-bench.sh), as the script writes it.
The run id is the UTC start time plus a random suffix. (From the two of 2026-12-23, the zone name and the full `/proc/meminfo` were
removed afterwards; the script no longer records them.) `results/<run id>.notes.md` is optional: remarks that end up in the docs.
[results/boot-time/](results/boot-time/README.md) has the data of [doc/boot-time.md](../doc/boot-time.md), which report.py doesn't read.

[report.py](report.py) makes [doc/benchmarks.md](../doc/benchmarks.md) and the table in the [README](../README.md) from
these files. `tests/lint.sh` fails if they are out of date.

## Add a session

It launches On-Demand instances in your account: the full set below is 244 launches, about two hours, and
costs well under a dollar. It needs AWS credentials that may launch instances, `jq`, and the network of the [EC2 smoke test](../doc/pipeline.md#ec2-smoke-test-ci).

    export AWS_REGION=eu-north-1 SUBNET_IDS=subnet-x SECURITY_GROUP_IDS=sg-x INSTANCE_CONNECT_ENDPOINT_ID=eice-x SAVE=1
    c=/aws/service/canonical/ubuntu h=hvm/ebs-gp3/ami-id images=()
    for arch in amd64 arm64; do
      for v in 24.04:noble 26.04:resolute; do
        images+=("sal-ami-${v%:*},/sal-ami/ubuntu/${v#*:}/$arch/latest"
                 "sal-ami-nano-${v%:*},/sal-ami/ubuntu-nano/${v#*:}/$arch/latest,ubuntu,script"
                 "canonical-minimal-${v%:*},$c/server-minimal/${v%:*}/stable/current/$arch/$h"
                 "canonical-server-${v%:*},$c/server/${v%:*}/stable/current/$arch/$h")
      done
      for v in 12:bookworm 13:trixie; do
        images+=("sal-ami-debian-${v%:*},/sal-ami/debian/${v#*:}/$arch/latest,admin"
                 "debian-official-${v%:*},/aws/service/debian/release/${v%:*}/latest/$arch,admin")
      done
      images+=("sal-ami-debian-nano-13,/sal-ami/debian-nano/trixie/$arch/latest,admin,script")
    done
    RUNS=4 REBOOT=0 MEMORY_AFTER=0 tests/ec2-bench.sh "${images[@]}"   # first launches; also warms the snapshots
    RUNS=5 tests/ec2-bench.sh "${images[@]}" sal-ami-24.04-8gib,/sal-ami/ubuntu/noble/{amd64,arm64}/latest,,,8   # the session the docs use
    bench/report.py

Keep these labels, so that sessions can be compared over time; report.py pairs images by them. A suffix `-<n>gib` means
a volume larger than the AMI's own. `SAVE=1` copies the JSON here. Without it, everything stays in `out/bench/`.
Never commit the other files from there: `<run id>.diagnostics.json` and the console logs have instance ids and journals.

## Schema

Times are in seconds, sizes in bytes unless the name says otherwise. A value that could not be measured is `null`.

| Key | Meaning |
|---|---|
| `run_id`, `region`, `cpu_credits` | |
| `runs_per_image`, `parallel`, `banner_wait_s`, `memory_after_s` | the script's `RUNS`, `PARALLEL`, `BANNER_WAIT`, `MEMORY_AFTER` |
| `reboot` | whether reboots were measured. `false` marks a session of first launches |
| `images[]` | what was launched: `index`, `label`, `arch` (`x86_64` or `arm64`), `instance_type`, `name` (of the AMI), `created`, `volume_gib`, `min_volume_gib`, ... |
| `summary[]` | **use this for charts**: one per image, in the order of `images`, with the same keys and the statistics below |
| `raw[]` | every launch: `image_index`, `label`, `run`, `launched_at`, `error`, the same measurements as plain numbers (those from inside the guest under `guest`), and `ssh_attempts` |
| `failures[]` | `label`, `run`, `what`, `error` |

`label` alone is not unique: an image is `arch` plus `label`.

A statistic in `summary[]` is `{"median", "min", "max", "n"}`, or `null` if no launch had it:

| Key in `summary[]` | Meaning |
|---|---|
| `ssh_ready_s`, `boot_finished_s` | from the launch request until an SSH login works, and until systemd has no startup jobs left |
| `running_s`, `kernel_start_s`, `ssh_listening_s`, `login_started_s` | earlier points, also from the launch request |
| `login_s`, `second_login_s` | how long a login takes, during and after the boot |
| `kernel_initrd_s`, `userspace_s`, `total_s`, `cloud_init_s` | durations inside the guest |
| `cpu_ssh_s`, `cpu_busy_s`, `cpu_steal_s` | CPU time until SSH, until the boot finished, and stolen |
| `disk_used_bytes`, `root_used_bytes`, `root_size_bytes`, `disk_read_bytes` | used on all filesystems, on `/`, size of `/`, read during boot |
| `packages`, `snaps` | counts |
| `memory.used_bytes`, `memory.available_bytes`, `memory.total_bytes` | after the boot |
| `reboot.ssh_ready_s`, `reboot.boot_finished_s`, ... | from the reboot command |

Plain values in `summary[]`: `runs` (launches), `no_ssh` and `reboot.no_ssh` (how many of those gave no login), `kernels`
and `system_states`.

The script leaves out what identifies an account: ids of AMIs, instances and networks, and addresses. The names of AMIs and
SSM parameters stay; they say what was measured.
