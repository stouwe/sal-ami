# sal-ami

**Thinly sliced Linux images.**

**sal** stands for **S**ize-**A**ware **L**inux. sal-ami builds minimal-size AMIs for popular Linux distros, starting with Ubuntu and Debian ([doc/debian.md](doc/debian.md)).

The goal is the smallest image that is still a normal server: a 1 GiB root volume (the EBS minimum) with enough free space left for `apt upgrade` to work on a running instance. Image size is measured, budgeted and enforced in CI, so it cannot creep up unnoticed.

Images are built to a raw disk image with a plain root shell script (no Packer, no AWS credentials, runs locally). They are published to EC2 only after they have booted and passed smoke tests on a real instance.

See [doc/project_principles.md](doc/project_principles.md) for the design rules.

`ubuntu-nano` is a smaller flavour of Ubuntu without cloud-init and Python: [doc/nano.md](doc/nano.md).

CI records the size and boot time of every image built from `main` and charts them on a page: [doc/metrics.md](doc/metrics.md).


## Build + boot test (local)

[images.json](images.json) lists the images CI builds: one distro, release and arch per entry.

Host needs: `debootstrap ubuntu-keyring debian-archive-keyring qemu-system-x86 qemu-utils ovmf gdisk dosfstools e2fsprogs python3 openssh-client kmod initramfs-tools-core` and sudo.
Each keyring is needed only for that distro's images; without it, the build refuses to start.
Read/write access to `/dev/kvm` makes the boot test fast; without it QEMU falls back to TCG.

    ./build.sh ubuntu noble amd64              # -> out/ubuntu-noble-amd64/{image.raw,manifest.json,packages.tsv}
    tests/check-image.sh ubuntu noble amd64    # static checks, no boot (uses sudo)
    tests/boot.sh ubuntu noble amd64           # boots in QEMU/OVMF, NVMe root disk
    DISK=virtio tests/boot.sh ubuntu noble amd64

Set `SNAPSHOT=<YYYYMMDDTHHMMSSZ>` (e.g. `SNAPSHOT=20261201T000000Z ./build.sh ubuntu noble amd64`) to build
from the distro's snapshot service (snapshot.ubuntu.com or snapshot.debian.org) for reproducible package versions. The image's own
`sources.list` still points at the live mirror, so instances keep getting updates. `manifest.json` records
the snapshot (or `null`), every installed package version and the version of the GRUB binary on the ESP.

`tests/check-image.sh` attaches the image read-only and checks:
- boot config: GPT/ESP, fstab and grub.cfg by UUID, removable EFI loader, `console=ttyS0`;
- build leftovers: no SSH host keys, machine-id, passwords, authorized_keys, logs, apt caches or cloud-init state;
- size budget: root used <= the image's line in `distros/<distro>/size-budgets`
  (`MAX_USED_MIB` overrides it) and free >= `MIN_FREE_MIB` (300).

In CI the job summary also shows what changed in size since the last `main` build of the same image: root MiB,
package count and the packages added, removed or resized ([tests/size-diff-main.sh](tests/size-diff-main.sh)).
It is informational and never fails the build. To compare two build directories locally:
`tests/size-diff.py <baseline-dir> <new-dir>`.

`tests/boot.sh` fakes EC2: SMBIOS identifies the VM as Amazon EC2 and `tests/imds.py` serves an
IMDSv2 (token-required) metadata service on 169.254.169.254. The guest boots from a qcow2 overlay
(the image itself is never modified): 1 GiB on NVMe (the default), as large as the image, or 4 GiB with
`DISK=virtio`, where the first boot must grow the root filesystem. Over SSH,
`tests/guest-checks.sh` then checks:
- systemd reports `running` (no failed units);
- `cloud-init status` is done with no errors or warnings;
- the `aws` datasource, instance id, region and hostname from IMDS and user-data;
- `sudo`, locked passwords, key-only sshd, generated host keys and machine-id;
- the root device and filesystem, and that the root fs fills the volume;
- networking from IMDS metadata, a default route, DNS via systemd-resolved, NTP sync from the expected server, `apt-get update`.
  The image syncs from Amazon Time Sync (169.254.169.123), which QEMU can't provide, so this test's user-data
  switches the guest to ntp.ubuntu.com; the EC2 smoke test checks the real server.

The guest then reboots, must come back with the same SSH host keys and pass the checks again, and
powers off. Finally the test fails if any IMDS request was made without a token (IMDSv1) or if there
was no kernel output on `ttyS0`.

`tests/lint.sh` runs CI's `lint` job: shellcheck on every `*.sh` (settings in `.shellcheckrc`), actionlint on
the workflow (a pinned container image), syntax checks of `publish/iam/*.json` and every `*.py`, the
`images.json` check and the script tests (size diff, upstream leg, publish retries, smoke-test skip and launch, nano's boot links, metrics). It needs
`jq`, `python3` and `docker` (shellcheck runs from a pinned container image too). The job also runs `tests/sal-init-test.sh`.

## Publish (CI)

Each image goes through build → publish → smoke test → promote on its own: a failure of one image doesn't stop
the others, and the run still ends red. A leg whose image failed earlier in the run does nothing and stays
green, with a "Nothing done for this image" warning on the run page. Each publish, smoke-test and promote leg
first asks GitHub whether the same image's previous leg did its work in this run attempt
([publish/upstream-leg.sh](publish/upstream-leg.sh)). A failing `lint` job stops publishing, and so the smoke
test and promotion, but not the build legs; a failing `plan` job stops everything that uses the image list.

On pushes to `main`, manual runs on `main` and pull requests from branches in this repository, after the
build and boot tests pass, the `publish` job
downloads the raw image, uploads it as an EBS snapshot with [coldsnap](https://github.com/awslabs/coldsnap),
leaving out all-zero blocks, and registers a private AMI (`sal-ami-<distro>-<release>-<arch>-<build time>-<image sha256 prefix>`: UEFI, ENA, IMDSv2 required).
UEFI-only means Nitro instance types that support UEFI; Xen-based types (t2, m4, ...) can't boot it.
The AMI and snapshot are tagged with the source commit, the git ref (`sal-ami:git-ref`: `refs/heads/main`
or `refs/pull/<n>/merge`), the image sha256 and `sal-ami:status=candidate`. PR builds become AMIs too, so
the EC2 smoke test can run against them; only `main` builds are meant to go further. When a PR is closed or
merged, the `delete PR candidates` job (on the PR's own `pull_request` `closed` event) deregisters its AMIs and
deletes its snapshots (`publish/delete-candidates.sh refs/pull/<n>/merge`), and a new push to a PR cancels that
PR's run still in progress. GitHub sends no `pull_request` event for a PR with a merge conflict, so the weekly
run also deletes the candidates of every closed PR (see [retention](#scheduled-rebuilds-and-retention-ci)).
No instance is launched. A failed upload is tried up to three times, with a pause and a new snapshot each
time. If a step fails, the script deregisters the AMI and deletes the snapshot. It removes every snapshot of
the image that no AMI uses, also after a successful publish. A cancelled job (e.g. by a new push to the PR)
may be killed before the script can finish, and coldsnap names its snapshot only at the end, so a follow-up
step looks for it for two minutes (`SWEEP_ONLY=1`). EC2 lists a new snapshot only after a delay: if one may
have been missed, the run page says "Snapshot may remain", and the next publish of the same image or retention
removes it. Re-running the job for the same image reuses the AMI it already registered, or, if there is none,
first deletes snapshots an earlier attempt left behind.

Only the publish job can get AWS credentials. It assumes a role over GitHub OIDC and needs two repository
variables (Settings → Secrets and variables → Actions → Variables); without them, publishing is skipped:
- `PUBLISH_ROLE_ARN`: a role with [publish/iam/publish-policy.json](publish/iam/publish-policy.json) and
  a trust policy like [publish/iam/trust-policy.json](publish/iam/trust-policy.json). Fill in the account id,
  `OWNER/REPO`, `REPOSITORY_ID` (`gh api repos/<owner>/<repo> --jq .id`) and `SUB_CLAIM_PREFIX`
  (`gh api repos/<owner>/<repo>/actions/oidc/customization/sub --jq .sub_claim_prefix`; repositories
  using immutable subjects get e.g. `repo:owner@123/repo@456`, older ones `repo:owner/repo`).
  It accepts `main` and `pull_request` runs. GitHub gives fork PRs no OIDC token, but anyone who can push
  a branch here can change the workflow in a PR and use the role;
- `AWS_REGION`: the region to publish to.

The policy only lets the role create snapshots and AMIs tagged with the script's tag keys and
`sal-ami:status=candidate`, write blocks only to such snapshots, register AMIs only from them, and
delete or deregister only `candidate` resources. It can't tag existing resources (AMI tags need
`ec2:CreateAction=RegisterImage`; snapshot tags need `ec2:ParentVolume` to be absent, which holds only while
`StartSnapshot` creates the snapshot), so it can't relabel and delete other snapshots in the account, and it
can't mark anything as tested. The trust policy also
pins the immutable repository id and the `build.yml` workflow (AWS STS's GitHub claim condition keys).
Every create also requires `sal-ami:git-ref` to equal the `ref` claim of the run's OIDC token, so a PR build
can't pose as a `main` build, and block writes, registration and deletes require the resource's `git-ref`
to equal it too, so runs for one ref can't touch another ref's snapshots or AMIs; the `delete PR candidates`
job runs with the closed PR's ref, so it can delete that PR's candidates only. One exception: when a PR is
merged, its `closed` run has ref `refs/heads/main` (and runs `main`'s workflow, the merge commit), so the role
may delete candidates tagged `refs/pull/*/merge` when the token has event `pull_request` and ref
`refs/heads/main`; the token has no PR number, so that covers every PR's candidates. (It doesn't use
`pull_request_target`: GitHub blocks that event on public repositories unless an Actions policy allows it.) That uses IAM
Trusted Identity Propagation: the account's GitHub OIDC provider
must carry [publish/iam/oidc-context-provider.json](publish/iam/oidc-context-provider.json), e.g.
`aws iam update-open-id-connect-provider --open-id-connect-provider-arn <arn> --context-provider file://publish/iam/oidc-context-provider.json`
(AWS CLI 2.43 or later). Promotion requires a `main` run and a separate role (see below; principle 4 in doc/project_principles.md). If the account has EBS encryption by default
on, snapshots and AMIs come out encrypted (with a customer-managed key, the role also needs KMS
permissions on it), and AMIs encrypted with the AWS-managed key can't be shared or made public; the script
then deletes the encrypted sparse snapshot and uploads every block.

Omitted blocks read as random data on any encrypted volume, including one launched from an unencrypted AMI.
So `tests/check-image.sh` proves per image that nothing in use is in an all-zero block
([tests/check-sparse.py](tests/check-sparse.py)). An image it can't prove that for (e.g. a package ships a
long run of zeros) still passes, with a `WARN sparse-upload` line, and every block of it is uploaded. The
job summary shows each snapshot's size (also in `ami.json`).

`FULL_UPLOAD=1` (in CI: a repository variable of that name) always uploads every block. Set it if the
account has EBS encryption by default: otherwise every publish uploads twice. It fails for an image already
registered with a sparse snapshot.

The proof is also tested by execution: `check-image.sh` runs `e2fsck` and `fsck.vfat` on a copy of a proven
image with random data in those blocks, and `tests/boot.sh` boots such a copy instead of the plain one (the
EC2 smoke test still boots what was uploaded). Both print the seed; `SCRAMBLE_SEED=<n>` reproduces a failure.

So the encrypted case is proven statically and in QEMU with random data, **not yet by a real encrypted
launch**: the account this was developed in can't launch encrypted volumes. In one that can, after publishing
a sparse candidate (`GITHUB_REF` must be the ref it was published from, `local` by default):

    ENCRYPTED=1 OBSERVE=1 AWS_REGION=eu-north-1 SUBNET_IDS=subnet-a SECURITY_GROUP_IDS=sg-x tests/ec2-smoke.sh ubuntu noble amd64

Locally, with AWS credentials and `coldsnap` on the PATH, after `build.sh`:

    AWS_REGION=eu-north-1 publish/publish.sh ubuntu noble amd64   # -> out/ubuntu-noble-amd64/ami.json

## EC2 smoke test (CI)

After `publish`, the `smoke-test` job launches each candidate AMI on a real instance and runs the same
`tests/guest-checks.sh` as the QEMU test over SSH, then reboots it and runs them again
([tests/ec2-smoke.sh](tests/ec2-smoke.sh)). It is the only test that covers real Nitro hardware, ENA
and Graviton without emulation.

- **Cheapest Spot instance.** Candidates are every current Nitro instance type of the AMI's architecture
  that boots UEFI, supports Spot and has 512 MiB to 4 GiB of memory, except burstable types (`t3`, `t4g`: a new
  one may have no CPU credits and be throttled, which made the test flaky) and types with instance store
  volumes. They are sorted by the current Spot price in the AZs of the given subnets (typically `c7a.medium` and
  `c8gb.medium`/`c8gn.medium`, under $0.01/hour). The cheapest offer that launches wins; if none of the first
  five does, it tries the same ones On-Demand. `INSTANCE_TYPES` overrides the choice; burstable types then
  run with unlimited CPU credits.
- **Private address only.** The instance gets no public IPv4 address, so there is no public IPv4 charge.
  SSH goes through an [EC2 Instance Connect Endpoint](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/connect-with-ec2-instance-connect-endpoint.html)
  (`aws ec2-instance-connect open-tunnel`, free), with a throwaway key passed in user-data.
- **The guest needs outbound internet** for the DNS and `apt-get update` checks (time sync uses Amazon Time
  Sync at 169.254.169.123, which needs none; the check also verifies that server is the one in use). The cheapest way is
  IPv6: a dual-stack subnet whose route table sends `::/0` to an egress-only internet gateway (free; the
  instance gets an IPv6 address automatically). A NAT gateway for `0.0.0.0/0` works too but costs money.
  The script refuses to start unless each subnet has one of those two routes (other targets, such as a transit
  gateway, aren't accepted), so a missing internet path can't fail (and delete) a good image.
- **Always terminated.** Every instance is tagged with the run's `sal-ami:smoke-run` id. The script terminates
  this run's instances on exit, failure and cancellation, found by that tag even if the launch response never
  arrived. A workflow step does the same if the runner killed the script first
  ([tests/ec2-smoke-cleanup.sh](tests/ec2-smoke-cleanup.sh)). When the launch outcome is unknown, both keep
  looking for about 35 s, since EC2 may not list a just-launched instance yet. If the runner died before
  any of that, an hourly scheduled run on `main` terminates smoke-test instances older than 90 minutes,
  and deletes detached smoke-test volumes
  ([tests/ec2-smoke-sweep.sh](tests/ec2-smoke-sweep.sh)). That limit is account-wide: it also ends local
  runs in the same account and region. As a last resort, the instance powers
  itself off (and so terminates) 45 minutes after boot.
- **Re-runs.** An AMI of the run's own commit that is already promoted is not tested again: "re-run failed
  jobs" on `main` re-runs every smoke-test leg, those of promoted images too. The promote leg then changes
  nothing.
- **Result.** Passed: the AMI is tagged `sal-ami:smoke-test=passed`. Checks failed: tagged `failed`, then
  deregistered and its snapshot deleted (principle 8). The test couldn't run (no capacity, SSH never came up,
  Spot interruption): exit code 2, the AMI is left alone and untested, since that may be the environment and
  not the image. `sal-ami:status` stays `candidate`. Only promotion (from `main`) changes it, so PR AMIs are
  still found by the delete-on-close job. `smoke-test.json` and the instance's console log are uploaded as artifacts.
  A failed AMI is gone, so "re-run failed jobs" can't retest it; re-run all jobs. Exit code 3 means that,
  whatever the result, cleanup didn't finish (an instance, or a failed AMI or snapshot, may remain); the
  workflow then runs its own cleanup.

One-time setup in the account (all free):
1. A VPC with an IPv6 CIDR, one or more private subnets (one per AZ for more Spot choices) with an IPv6 CIDR,
   and an egress-only internet gateway with a `::/0` route in their route table.
2. A security group for the instances, allowing inbound TCP 22 from the endpoint's security group, and an
   EC2 Instance Connect Endpoint in one of the subnets whose security group allows outbound TCP 22 to it.
3. A role with [publish/iam/smoke-test-policy.json](publish/iam/smoke-test-policy.json) (fill in `VPC_ID` and
   `INSTANCE_CONNECT_ENDPOINT_ID`) and the same trust policy as the publish role
   ([publish/iam/trust-policy.json](publish/iam/trust-policy.json)). A PR can change the workflow, so the
   policy itself enforces the network: launches only into that VPC, with `AssociatePublicIpAddress=false`
   set explicitly, and SSH tunnels only through that endpoint (port 22). It also caps resource size:
   instance types up to `*.large`, volumes up to 8 GiB. That is not a cost ceiling: the number of
   launches, volume type and provisioned IOPS aren't limited (account quotas and the sweep bound those).
   Nor is `DeleteOnTermination` (IAM has no condition key for it); every launched volume must carry the
   `sal-ami:role=smoke-test` tag, and the sweep also deletes detached volumes with it. Likewise termination
   protection: the sweep may clear it (that attribute only, only to false) before terminating.
   It can launch only candidate AMIs published from the run's own git ref (TIP `ref` claim), tag instances
   and volumes `sal-ami:role=smoke-test`, terminate and read the console of only those, set only the
   `sal-ami:smoke-test` tag on its own candidate AMIs, and deregister/delete only those. A PR can change the
   workflow and tag its own AMI `passed`; that is harmless
   because PR AMIs are never promoted. If AMIs are encrypted with a customer-managed KMS key, the role also
   needs `kms:CreateGrant`/`kms:Decrypt` on it to launch them.
4. Repository variables: `SMOKE_TEST_ROLE_ARN`, `SMOKE_TEST_SUBNET_IDS` (comma-separated),
   `SMOKE_TEST_SECURITY_GROUP_IDS`, and optionally `SMOKE_TEST_INSTANCE_CONNECT_ENDPOINT_ID` (default: the
   CLI finds the VPC's endpoint). Without the first three, the job is skipped.

Locally, after `publish/publish.sh` (it reads `out/<distro>-<release>-<arch>/ami.json`):

    AWS_REGION=eu-north-1 SUBNET_IDS=subnet-a,subnet-b SECURITY_GROUP_IDS=sg-x tests/ec2-smoke.sh ubuntu noble amd64

## Promotion (CI)

On pushes, manual runs and the weekly scheduled run on `main`, the `promote` job runs
[publish/promote.sh](publish/promote.sh) for each image whose `smoke-test` leg of this run passed:
- It reads the AMI's tags from EC2 (not from the `ami.json` artifact) and refuses unless the AMI is
  available, matches the distro/release/arch, was built from the run's commit, has
  `sal-ami:git-ref=refs/heads/main` and `sal-ami:smoke-test=passed`.
- It sets `sal-ami:status=promoted` on the AMI only (re-runs are fine). The snapshot stays `candidate`;
  AWS won't delete a snapshot while an AMI uses it.
- In CI it promotes only the head of `main`: if the run's commit is no longer the head (a re-run of an older
  push, or a newer push landed), it exits without promoting (`status: superseded` in `promote.json`, and a "Not promoted" warning on the run page).
- It points the SSM parameter `/sal-ami/<distro>/<release>/<arch>/latest` (data type `aws:ec2:image`, so
  SSM checks the AMI exists) at the newest promoted AMI of that distro/release/arch, by name, which embeds
  the build time. So "latest" never moves backwards when an older run finishes last; the job also runs one
  promotion per image at a time. Launch the newest image with
  `--image-id resolve:ssm:/sal-ami/ubuntu/noble/amd64/latest`.

Note the role's SSM permission is not tied to a particular AMI: "latest" is only as trustworthy as
`promote.sh` and the workflow on `main`, which is why only `main` can assume the role.

The parameter lives in the publishing region (regional copies come later). `promote.json` is in the job summary.

Setup: a third role, with [publish/iam/promote-policy.json](publish/iam/promote-policy.json) and the trust
policy [publish/iam/promote-trust-policy.json](publish/iam/promote-trust-policy.json) (same placeholders as
the publish role's). Only a `main` run of `build.yml` can assume it (`sub` `…:ref:refs/heads/main`, exact
`job_workflow_ref`), so PR runs (whose `sub` is `…:pull_request`) can't.
The policy also requires TIP `ref` `refs/heads/main` and event `push`, `workflow_dispatch` or `schedule`, and it can only
add the tag `sal-ami:status=promoted` to AMIs tagged `candidate`, `refs/heads/main` and
`smoke-test=passed`,
and read and write parameters under `/sal-ami/`. It can't create, launch, share or delete anything. Set the
repository variable `PROMOTE_ROLE_ARN`; without it, the job is skipped. Locally `SSM_PREFIX` changes the
parameter path (the policy's resource must match).

The smoke-test role can tag a `main` candidate `passed`, but only from a `main` run, which runs the workflow
from `main`. A failed or untested leg blocks promotion of that image only; the next push, manual or weekly run on `main` promotes it again.

Locally, after `tests/ec2-smoke.sh` (or with `AMI_ID=ami-...`):

    AWS_REGION=eu-north-1 publish/promote.sh ubuntu noble amd64   # -> out/ubuntu-noble-amd64/promote.json

## Scheduled rebuilds and retention (CI)

`build.yml` has two crons, which jobs tell apart by `github.event.schedule`:
- hourly (`23 * * * *`): only the smoke-test instance sweep (see above);
- weekly (`17 5 * * 1`, Monday 05:17 UTC): a full build of `main` (build → publish → smoke test → promote),
  so promoted AMIs and "latest" pick up security updates without a push (principle 9), plus
  `retire old promoted AMIs` and then `prune old main candidates`. A manual run
  (`gh workflow run build.yml --ref main`) does the same.

GitHub disables scheduled workflows in a public repository after 60 days without activity; re-enable the
workflow if that happens.

Every `main` run leaves a candidate AMI and snapshot per image; promotion retags only the AMIs it promotes.
`prune old main candidates` ([publish/prune-candidates.sh](publish/prune-candidates.sh)):
- selects AMIs and snapshots tagged `sal-ami:status=candidate` and `sal-ami:git-ref=refs/heads/main`, so
  promoted AMIs (and PR candidates) are never touched;
- keeps the `KEEP` (3) newest available candidate AMIs of each distro/release/arch, by name, and deregisters
  the others, including ones tagged `smoke-test=passed` that were never promoted;
- then deletes the main candidate snapshots no AMI of the account uses. A promoted AMI's snapshot stays
  `candidate` but is in use, so it stays;
- skips everything younger than `MIN_AGE_HOURS` (24), longer than any run, so it can't race a publish
  that hasn't registered its AMI yet or a promote job about to tag a candidate.

Before that, the same job runs [publish/delete-closed-pr-candidates.sh](publish/delete-closed-pr-candidates.sh),
the backstop for `delete PR candidates`: it finds candidates tagged `refs/pull/<n>/merge`, asks GitHub for each
PR's state and deletes the candidates of closed PRs (`publish/delete-candidates.sh`). Open PRs keep theirs.

Setup: a fourth role with [publish/iam/retention-policy.json](publish/iam/retention-policy.json) and the
same trust policy as the promote role ([publish/iam/promote-trust-policy.json](publish/iam/promote-trust-policy.json)).
The policy can only deregister and delete resources tagged `candidate` and either `refs/heads/main` or
`refs/pull/*/merge`, and only when the TIP claims are `ref` `refs/heads/main` and event `schedule` or
`workflow_dispatch`; otherwise it can only describe images and snapshots. IAM can't tell an open PR from a
closed one, so the script makes that check. Set the repository variable `RETENTION_ROLE_ARN`; without it, the
job is skipped. A manual run on `main` prunes too, so it can be triggered without waiting for Monday.

Promoted AMIs accumulate too, one per image per promotion. `retire old promoted AMIs`
([publish/retire-promoted.sh](publish/retire-promoted.sh)):
- selects AMIs tagged `sal-ami:status=promoted` and `sal-ami:git-ref=refs/heads/main`;
- keeps the `KEEP` (3) newest available ones of each distro/release/arch, by name, for rollback, and every AMI
  the SSM parameter `/sal-ami/<distro>/<release>/<arch>/latest` points at, however old; it reads the parameters
  after listing the AMIs and again right before deregistering;
- deprecates the others (`ec2 enable-image-deprecation`: other accounts no longer find them in searches,
  launching by id still works) and deregisters an AMI only once it has been deprecated for `GRACE_DAYS` (30);
- un-deprecates a kept AMI (after `KEEP` was raised, or "latest" was pointed back at it);
- doesn't delete snapshots. A promoted AMI's snapshot stays tagged `candidate`; once the AMI is deregistered,
  `prune old main candidates`, which runs after it, deletes the snapshot as an unused main candidate snapshot
  (a week later if EC2 still lists the just-deregistered AMI).

`KEEP` and `GRACE_DAYS` come from the optional repository variables `RETIRE_KEEP` and `RETIRE_GRACE_DAYS`.

Setup: a fifth role with [publish/iam/retire-policy.json](publish/iam/retire-policy.json) and the same trust
policy as the promote role. The policy can only enable or disable deprecation of, and deregister, AMIs tagged
`promoted` and `refs/heads/main`, and only when the TIP claims are `ref` `refs/heads/main` and event `schedule`
or `workflow_dispatch`; otherwise it can only describe images and read parameters under `/sal-ami/`. Set the
repository variable `RETIRE_ROLE_ARN`; without it, the job is skipped (and pruning still runs).

The weekly run's smoke-test jobs carry the same OIDC claims as the hourly sweep (`ref` main, event `schedule`),
so they also hold the smoke-test role's sweep permissions (terminate any `sal-ami:role=smoke-test` instance,
delete detached smoke-test volumes). That is the same workflow from `main`, which only uses them in the sweep job.

Locally (`DRY_RUN=1` lists what would go):

    AWS_REGION=eu-north-1 DRY_RUN=1 publish/prune-candidates.sh
    AWS_REGION=eu-north-1 DRY_RUN=1 GITHUB_REPOSITORY=owner/repo publish/delete-closed-pr-candidates.sh
    AWS_REGION=eu-north-1 DRY_RUN=1 publish/retire-promoted.sh

Layout: `build.sh` (generic entry point), `lib/` (shared build steps), `distros/<distro>/` (packages, mirrors), `publish/`, `tests/`.
