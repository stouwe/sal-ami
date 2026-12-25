# Pipeline: build, publish, test, promote

GitHub Actions ([build.yml](../.github/workflows/build.yml)) takes every image in [images.json](../images.json) through
these stages. Each one needs only its own privileges (principle 4 in [project_principles.md](project_principles.md)):

| Stage | Runs on | AWS role variable | Result |
|---|---|---|---|
| Build and boot test ([building.md](building.md)) | pushes to `main`, PRs, the weekly run, manual runs on any branch | none | raw image and manifest |
| Upgrade test ([upgrade-test.md](upgrade-test.md)) | the same | none | only a result: no other stage waits for it, so [an image can become latest while it fails](upgrade-test.md#when-it-fails-on-main) |
| [Second build](#second-build) | the same | none | only a result: whether another machine gives the same image, bit for bit |
| [Publish](#publish-ci) | the same on `main`, and PRs from branches in this repository | `PUBLISH_ROLE_ARN` | private candidate AMI |
| [EC2 smoke test](#ec2-smoke-test-ci) | wherever an image was published | `SMOKE_TEST_ROLE_ARN` | [snapshot compared with the image](#is-the-snapshot-the-image); AMI tagged `passed`, or deleted |
| [IPv6-only smoke test](#ipv6-only-smoke-test) | after the smoke test, if a subnet for it is set | `SMOKE_TEST_ROLE_ARN` | a report only |
| [Promotion](#promotion-ci) | `main` only | `PROMOTE_ROLE_ARN` | `/sal-ami/<distro>/<release>/<arch>/latest` |
| [Metrics](metrics.md) | `main` only, after the smoke tests | none | a line per image on the `gh-pages` branch, and [what changed](releases.md) |
| [Release](releases.md#a-release) | weekly and manual runs on `main`, after promotion | none | a GitHub Release with the images to download |
| [Retention](#scheduled-rebuilds-and-retention-ci) | weekly and manual runs on `main` | `RETENTION_ROLE_ARN`, `RETIRE_ROLE_ARN` | old AMIs and snapshots removed |

Each image goes through build → publish → smoke test → promote on its own: a failure of one image doesn't stop
the others, and the run still ends red. A leg whose image failed earlier in the run does nothing and stays
green, with a "Nothing done for this image" warning on the run page. Each publish, smoke-test and promote leg
first asks GitHub whether the same image's previous leg did its work in this run attempt
([publish/upstream-leg.sh](../publish/upstream-leg.sh)). A failing `lint` job stops publishing, and so the smoke
test and promotion, but not the build legs; a failing `plan` job stops everything that uses the image list.

Every image has an end-of-life date, `eol` in `images.json`. After that day it is
[no longer built](#when-an-image-reaches-its-end-of-life).

## Runners

The build and upgrade-test jobs run on `ubuntu-26.04` and `ubuntu-26.04-arm`: `runner` in
[tests/check-images.sh](../tests/check-images.sh), so one line per arch to change or to go back. The other jobs run on
`ubuntu-24.04`. The runner's release decides these versions, which `apt-get install` brings:

| | 24.04 | 26.04 |
|---|---|---|
| e2fsprogs | 1.47.0 | 1.47.2 |
| debootstrap | 1.0.134 | 1.0.142 |
| QEMU | 8.2.2 | 10.2.1 |
| OVMF and AAVMF (`ovmf`, `qemu-efi-aarch64`) | 2024.02 | 2025.11 |

What differs on 26.04:
- Its `mke2fs` turns on two more ext4 features by default. The build uses its own [lib/mke2fs.conf](../lib/mke2fs.conf), so the images'
  filesystem has the same features from either host, and [tests/check-image.sh](../tests/check-image.sh) checks the list.
- Its e2fsprogs is the version that [reproducible images](building.md#repeat-a-build) need. If the runners get another one, the build warns and the
  second build, which has its own, differs. With one older than 1.47.1 the image is marked as not reproducible, and the second build
  says that it could not be repeated. Nothing stops.
- Its debootstrap installs `usr-is-merged` only on Debian 12; 24.04's also did on Debian 13. So Debian 13 and
  `debian-nano` have one package fewer than before, an empty one that nothing depends on.
- `sudo` is sudo-rs, which ignores `-E`, and coreutils is uutils. The scripts work with both.
- Its OVMF can hang on a reboot ([more](upgrade-test.md#limits)). Then the boot test fails and that image isn't published.
  Run the job again.
- Some runners start with an empty `ubuntu.sources`
  ([runner-images#15501](https://github.com/actions/runner-images/issues/15501)). The jobs put it back.

## The package snapshot

All images of a run are built from one snapshot of the package archives, so that anyone can
[build them again](building.md#repeat-a-build) from the same packages. The `plan` job picks it: six hours before the run started. Not
less, because a service can lack an index for hours after it lists the snapshot: on 2026-12-25 snapshot.debian.org still answered 404 for one
nearly two hours after the import's date. For Ubuntu that means packages of six hours old. Debian's service imports the archive four times a day,
so there they can be about twelve hours old.

Before it builds, a build leg fetches the package indexes of its image from the snapshot service, with retries for about two minutes per index
([tests/check-snapshot.sh](../tests/check-snapshot.sh)). **The leg builds from the live mirror instead** ([tests/ci-build.sh](../tests/ci-build.sh)), because security updates
don't wait for a snapshot service, if:

- the service doesn't have them, or the build from the snapshot fails;
- the two together take more than 15 minutes. The build is then stopped. That leaves about half of the job's 45 minutes for the build from the live
  mirror and the boot tests: the 15 minutes start with the build step, and stopping a build can take a minute. A build took 76 to 213 seconds on
  GitHub's runners (2026-12-25, both architectures). If the stopped build leaves a mount or a loop device behind, the leg fails;
- the snapshot is more than 24 hours old. That happens with "Re-run failed jobs" on an old run, which doesn't pick another snapshot. Its image would
  get a newer name than images with newer packages, and promotion would make it "latest".

Such an image goes through the same tests and is promoted and released like any other.
But its ids are random, its manifest says `"reproducible": false`, and the run page has a "Not reproducible" warning.

The upgrade test has [snapshots of its own](upgrade-test.md).

## Second build

The `rebuild` job builds every image again, on another runner and in another environment: Debian 13 in a container, instead of the
runner's Ubuntu 26.04. Then it compares the sha256 with the one in the first build's manifest, not with the image itself
([tests/reproduce.sh](../tests/reproduce.sh), [what a match proves](releases.md#what-a-second-build-proves)). It writes its own sha256 to the
job summary before it reads anything of the first build.

| Result | Job |
|---|---|
| Identical | green, with an "Identical" notice |
| Nothing to compare: the first build came from the live mirror or failed, the snapshot service failed during the second build, or it gave other package indexes | green, with a "Could not be repeated" notice |
| The images differ although their inputs were the same | red. The log has the disk areas and files that differ. Something in the build got random, such as a package update that writes a new kind of file |
| The second build failed, and not on a download | red |

**It gates nothing**: publishing, the EC2 tests, promotion and releases don't wait for it, and it is not a required check. A red leg means that
somebody has to look, not that the image is bad. At most four legs run at a time, to leave room for the jobs that do matter.

## Set it up in your own account

A stage whose variables are not set is skipped. Publish, smoke test and promotion each need the one before, so set them
up in that order.

1. Fork the repository, and enable its workflows on the Actions tab: GitHub leaves them, scheduled ones in particular,
   off in a new fork.
2. Add GitHub's OIDC provider to the AWS account, with the context provider the policies rely on (the second command
   needs AWS CLI 2.43 or later). If the account has the provider already, only run the second.

       aws iam create-open-id-connect-provider --url https://token.actions.githubusercontent.com \
         --client-id-list sts.amazonaws.com
       aws iam update-open-id-connect-provider --context-provider file://publish/iam/oidc-context-provider.json \
         --open-id-connect-provider-arn arn:aws:iam::<account id>:oidc-provider/token.actions.githubusercontent.com

3. Create the network for the smoke test: the first two steps of its [one-time setup](#ec2-smoke-test-ci).
4. Create a role per stage from the files in [publish/iam](../publish/iam), and put its ARN in the repository variable
   (Settings → Secrets and variables → Actions → Variables). [Publish](#publish-ci) says how
   to fill in the placeholders in capitals; the smoke test's policy also has `VPC_ID` and `INSTANCE_CONNECT_ENDPOINT_ID`.

   | Variable | Policy | Trust policy |
   |---|---|---|
   | `PUBLISH_ROLE_ARN` | `publish-policy.json` | `trust-policy.json` |
   | `SMOKE_TEST_ROLE_ARN` | `smoke-test-policy.json` | `trust-policy.json` |
   | `PROMOTE_ROLE_ARN` | `promote-policy.json` | `promote-trust-policy.json` |
   | `RETENTION_ROLE_ARN` | `retention-policy.json` | `promote-trust-policy.json` |
   | `RETIRE_ROLE_ARN` | `retire-policy.json` | `promote-trust-policy.json` |

   A role doesn't follow later changes of these files: apply them yourself. **If your smoke-test role is from before the policy had
   `ReadCandidateSnapshot`**, put the current `smoke-test-policy.json` on it, with the placeholders filled in. Until then the
   [check of the snapshot](#is-the-snapshot-the-image) can't run, and every image gets only a "Snapshot not verified" warning.

5. Set the variables `AWS_REGION`, `SMOKE_TEST_SUBNET_IDS` and `SMOKE_TEST_SECURITY_GROUP_IDS`. Optional:
   `SMOKE_TEST_INSTANCE_CONNECT_ENDPOINT_ID`, `FULL_UPLOAD`, `RETIRE_KEEP` and `RETIRE_GRACE_DAYS`.
6. Optional: the [metrics page](metrics.md#enabling-it-in-a-fork).
7. Run it: `gh workflow run build.yml --ref main`. Each promoted image is then in
   `/sal-ami/<distro>/<release>/<arch>/latest`.

## Publish (CI)

On pushes to `main`, manual runs on `main` and pull requests from branches in this repository, after the
build and boot tests pass, the `publish` job
downloads the raw image, uploads it as an EBS snapshot with [coldsnap](https://github.com/awslabs/coldsnap),
leaving out all-zero blocks, and registers a private AMI (`sal-ami-<distro>-<release>-<arch>-<build time>-<image sha256 prefix>`: ENA, IMDSv2 required).
Its boot mode follows from the image file: `uefi-preferred` if it has GRUB for legacy BIOS (amd64), so EC2 uses UEFI on the types that
have it and BIOS on the others; `uefi` if it doesn't (arm64, and amd64 images of older releases). With `uefi-preferred` EC2 also accepts
Xen-based types (t2, m4, ...), which are [not supported](known-gaps.md#xen-instance-types).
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

The job assumes a role over GitHub OIDC and needs two repository variables; without them, publishing is skipped:
- `PUBLISH_ROLE_ARN`: a role with [publish/iam/publish-policy.json](../publish/iam/publish-policy.json) and
  a trust policy like [publish/iam/trust-policy.json](../publish/iam/trust-policy.json). Fill in the account id,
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
must carry [publish/iam/oidc-context-provider.json](../publish/iam/oidc-context-provider.json)
([command](#set-it-up-in-your-own-account)). Promotion requires a `main` run and a separate role (see below; principle 4 in [project_principles.md](project_principles.md)). If the account has EBS encryption by default
on, snapshots and AMIs come out encrypted (with a customer-managed key, the role also needs KMS
permissions on it), and AMIs encrypted with the AWS-managed key can't be shared or made public; the script
then deletes the encrypted sparse snapshot and uploads every block.

Omitted blocks read as random data on any encrypted volume, including one launched from an unencrypted AMI.
So `tests/check-image.sh` proves per image that nothing in use is in an all-zero block
([tests/check-sparse.py](../tests/check-sparse.py)). An image it can't prove that for (e.g. a package ships a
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

Locally, with AWS credentials and `coldsnap` on the PATH (`cargo install --locked coldsnap`; there are no prebuilt
releases), after `build.sh` and `tests/check-image.sh` (without the latter's proof, every block is uploaded):

    AWS_REGION=eu-north-1 publish/publish.sh ubuntu noble amd64   # -> out/ubuntu-noble-amd64/ami.json

## EC2 smoke test (CI)

After `publish`, the `smoke-test` job launches each candidate AMI on a real instance and runs the same
`tests/guest-checks.sh` as the QEMU test over SSH, then reboots it and runs them again
([tests/ec2-smoke.sh](../tests/ec2-smoke.sh)). It is the only test that covers real Nitro hardware, ENA
and Graviton without emulation. It launches only types that have UEFI, and fails if the instance didn't boot by that. So it doesn't cover
the BIOS path of the amd64 images: see [bare metal](#bare-metal).

- **Cheapest Spot instance.** Candidates are every current Nitro instance type of the AMI's architecture
  that boots UEFI, supports Spot and has 512 MiB to 4 GiB of memory, except burstable types (`t3`, `t4g`: a new
  one may have no CPU credits and be [throttled](benchmarks.md#cpu-credits), which made the test flaky) and types with instance store
  volumes. They are sorted by the current Spot price in the AZs of the given subnets (typically `c7a.medium` and
  `c8gb.medium`/`c8gn.medium`, under $0.01/hour). The cheapest offer that launches wins; if none of the first
  five does, it tries the same ones On-Demand. `INSTANCE_TYPES` overrides the choice; burstable types then
  run with unlimited CPU credits.
- **Slow runs.** A slow instance says nothing about the image. A login can take longer than the time the test allows
  the reboot command, so the command may never arrive. So while the instance still answers from its first boot, the test repeats the
  command about every minute, until the timeout of 600 seconds per boot (`TIMEOUT`).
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
  ([tests/ec2-smoke-cleanup.sh](../tests/ec2-smoke-cleanup.sh)). When the launch outcome is unknown, both keep
  looking for about 35 s, since EC2 may not list a just-launched instance yet. If the runner died before
  any of that, an hourly scheduled run on `main` terminates smoke-test instances older than 90 minutes,
  and deletes detached smoke-test volumes
  ([tests/ec2-smoke-sweep.sh](../tests/ec2-smoke-sweep.sh)). That limit is account-wide: it also ends local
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
  A failed AMI is gone, so "re-run failed jobs" can't retest it; re-run all jobs. One that is still there, because of `KEEP_FAILED=1`, a failed
  cleanup or [another snapshot than the image](#is-the-snapshot-the-image), is refused with exit code 2 and not deleted. `OBSERVE=1` does test it. Exit code 3 means that,
  whatever the result, cleanup didn't finish (an instance, or a failed AMI or snapshot, may remain); the
  workflow then runs its own cleanup.

### Is the snapshot the image?

Before it launches anything, the `smoke-test` job checks that the AMI holds the image that was built
([publish/verify-ami.sh](../publish/verify-ami.sh)). It reads the whole snapshot back through the EBS direct APIs, with `coldsnap`, and
compares its sha256 with the AMI's tag `sal-ami:image-sha256`, read from EC2. That tag must equal the sha256 in the publish job's copy of the manifest too. Blocks
that the snapshot doesn't have count as zeros, as they read on an unencrypted volume.

| Result | Exit code | Job | AMI |
|---|---|---|---|
| The same sha256 | 0 | goes on to the smoke test | |
| Mismatch: another sha256, no valid tag, or not exactly one block device with a snapshot | 1 | red, no smoke test, so not promoted | kept, to look at, and tagged `sal-ami:smoke-test=failed` |
| The check couldn't run: no permission, throttled, an API or network error, over 2 minutes, no `coldsnap` in the cache, an unreadable manifest, or an encrypted snapshot | 2 | goes on to the smoke test, with a "Snapshot not verified" warning on the run page | |

- **It finds accidents**, such as a corrupted or wrong upload, **not a compromised publish job**. That job writes all three things that are compared:
  the snapshot, the tag and that copy of the manifest. It could also make the check unable to run.
- **An image can be promoted without this check**, if it couldn't run: security updates don't wait for it. The warning is the only sign of that.
- **A mismatch is final for that AMI.** The smoke test refuses an AMI that is tagged `failed`, so a re-run in which the check can't run doesn't let it
  through. If setting the tag failed too, nothing remembers the mismatch. Re-run all jobs to build and publish a new image.
- **The AMI of a mismatch can stay for long.** [Retention](#scheduled-rebuilds-and-retention-ci) doesn't look at the `failed` tag: on `main` it keeps the three
  newest candidates of each image that weren't promoted, and this is one. It goes when three newer ones were left unpromoted too, or by hand
  (`aws ec2 deregister-image`; the weekly run then deletes its snapshot). A pull request's AMI goes when that is closed.
- A re-run also checks an AMI that was promoted already. A mismatch then is red too, but doesn't withdraw the AMI, change its tag or change "latest".
- An encrypted snapshot is not read: blocks left out of it may be random data on a volume. So in an account with EBS encryption by default
  this check never runs.
- It took 28 seconds for one image, and 64 to 68 seconds each for three at once, measured on 2026-12-25 over an internet connection outside AWS. The
  step's log has the time in CI. `coldsnap` comes from the Actions cache ([what that means](building.md#what-the-checks-cover)).
- **It only works from the account that owns the AMI**, so for now only CI does it. AWS refuses to read another account's public snapshot through these APIs
  ("Public snapshots are not supported").

### IPv6-only smoke test

If the variable `SMOKE_TEST_IPV6_ONLY_SUBNET_IDS` is set, the `smoke-test-ipv6` job runs the same test in that subnet
(`IPV6_ONLY=1`), with the metadata service's IPv6 endpoint on ([why](ipv6-only.md)). It starts after all the normal smoke
tests, because of the account's limit on Spot vCPUs, and tests only images that passed theirs.

- **A red one means "look at it", not "image withdrawn".** No other job waits for it or looks at it, and it never tags,
  deregisters or deletes an AMI. An image that fails it is promoted all the same.
- **It also tests promoted images.** On `main` promotion starts at the same moment and is usually quicker. The role may
  launch a promoted image, but not tag or delete it. The weekly rebuild is where a package update could break this.

| What happens | Job | AMI |
|---|---|---|
| The checks pass | green | untouched |
| The checks fail | red, exit code 1 | untouched |
| The test couldn't run: no capacity, no login, or the AMI is gone or neither candidate nor promoted | red, exit code 2 | untouched |
| The instance may still run | red, exit code 3, and the workflow cleans up | untouched |
| The AMI is promoted or removed after the launch | the test goes on | as that left it |

- The checks differ in two things: the default route must be IPv6 only, and cloud-init's warnings about its token requests
  to the metadata service are accepted.
- The tunnel goes to the instance's IPv6 address, given explicitly: older versions of the AWS CLI look up only the IPv4 one.
  If the CLI refuses that, the test "couldn't run" (exit code 2), and says why.
- It takes a minute or two per image, on a Spot instance of about $0.01 per hour.
- Its result is in `smoke-test-ipv6.json` and `console-ipv6.log`, in an artifact of its own. The metrics don't use it.

Locally: `IPV6_ONLY=1 SUBNET_IDS=<IPv6-only subnet> INSTANCE_CONNECT_ENDPOINT_ID=<endpoint> ...`, as below.

### Setup

One-time setup in the account (all free):
1. A VPC with an IPv6 CIDR, one or more private subnets (one per AZ for more Spot choices) with an IPv6 CIDR,
   and an egress-only internet gateway with a `::/0` route in their route table.
2. A security group for the instances, allowing inbound TCP 22 from the endpoint's security group, and an
   EC2 Instance Connect Endpoint in one of the subnets whose security group allows outbound TCP 22 to it.
3. A role with [publish/iam/smoke-test-policy.json](../publish/iam/smoke-test-policy.json) (fill in `VPC_ID` and
   `INSTANCE_CONNECT_ENDPOINT_ID`) and the same trust policy as the publish role
   ([publish/iam/trust-policy.json](../publish/iam/trust-policy.json)). A PR can change the workflow, so the
   policy itself enforces the network: launches only into that VPC, with `AssociatePublicIpAddress=false`
   set explicitly, and SSH tunnels only through that endpoint (port 22). It also caps resource size:
   instance types up to `*.large`, volumes up to 8 GiB. That is not a cost ceiling: the number of
   launches, volume type and provisioned IOPS aren't limited (account quotas and the sweep bound those).
   Nor is `DeleteOnTermination` (IAM has no condition key for it); every launched volume must carry the
   `sal-ami:role=smoke-test` tag, and the sweep also deletes detached volumes with it. Likewise termination
   protection: the sweep may clear it (that attribute only, only to false) before terminating.
   It can launch only candidate and promoted AMIs published from the run's own git ref (TIP `ref` claim), tag instances
   and volumes `sal-ami:role=smoke-test`, terminate and read the console of only those, set only the
   `sal-ami:smoke-test` tag on its own candidate AMIs, and deregister/delete only those. It can read the contents of snapshots
   with the tag `candidate` from the run's own git ref, which a promoted AMI's snapshot keeps. A PR can change the
   workflow and tag its own AMI `passed`; that is harmless
   because PR AMIs are never promoted. If AMIs are encrypted with a customer-managed KMS key, the role also
   needs `kms:CreateGrant`/`kms:Decrypt` on it to launch them.
4. Repository variables: `SMOKE_TEST_ROLE_ARN`, `SMOKE_TEST_SUBNET_IDS` (comma-separated),
   `SMOKE_TEST_SECURITY_GROUP_IDS`, and optionally `SMOKE_TEST_INSTANCE_CONNECT_ENDPOINT_ID` (default: the
   CLI finds the VPC's endpoint). Without the first three, the job is skipped.
5. Optional, for the [IPv6-only smoke test](#ipv6-only-smoke-test): one or more IPv6-only subnets in the same VPC (one per
   AZ for more Spot choices), with the same `::/0` route, in the variable `SMOKE_TEST_IPV6_ONLY_SUBNET_IDS`
   (comma-separated). It needs `SMOKE_TEST_INSTANCE_CONNECT_ENDPOINT_ID` too, and that endpoint must be dual-stack: the
   normal test uses it over IPv4.

Locally, after `publish/publish.sh` (it reads `out/<distro>-<release>-<arch>/ami.json`):

    AWS_REGION=eu-north-1 SUBNET_IDS=subnet-a,subnet-b SECURITY_GROUP_IDS=sg-x tests/ec2-smoke.sh ubuntu noble amd64

### Bare metal

No job tests it: one reboot takes 7 to 13 minutes there. Test it by hand when something changes that
concerns it: the boot loader, the disk layout, the excluded kernel modules, the kernel command line. The same smoke test does it. It reads which AMI
to test from `ami.json`; for one that `main` published, promoted or not, write that file yourself:

    mkdir -p out/ubuntu-noble-amd64
    echo '{"image_id": "ami-...", "name": "sal-ami-ubuntu-noble-amd64-...", "region": "eu-north-1"}' > out/ubuntu-noble-amd64/ami.json
    GITHUB_REF=refs/heads/main OBSERVE=1 INSTANCE_TYPES=c7i.metal-24xl TIMEOUT=1800 AWS_REGION=eu-north-1 \
      SUBNET_IDS=subnet-a,subnet-b SECURITY_GROUP_IDS=sg-x tests/ec2-smoke.sh ubuntu noble amd64

- `OBSERVE=1` only reports: it doesn't tag, deregister or delete the AMI, whatever the result, and it takes promoted AMIs.
- `TIMEOUT` is per boot. The default of 600 seconds is too short for a reboot: 13 minutes were measured on c5n.metal, 8 on
  c7i.metal-24xl and 7 on m8a.metal-24xl. That is the platform's firmware: Canonical's image takes as long.
- The test fails unless the instance booted by legacy BIOS (x86) or UEFI (Graviton).
- It tries Spot first, then On-Demand, as always. The CI role can't launch these types: its policy allows types up to `*.large`. So use other
  credentials. An account whose policies limit instance types has to allow the type for the test, and the vCPU quotas have
  to be large enough.
- On a type with instance store the root disk may not be `nvme0n1`, and that check then fails.

#### Tested by legacy BIOS and on bare metal

On EC2 bare metal every amd64 image ran the smoke test once by hand: as a trial image, built before the BIOS boot was merged, or as the image CI built
for the pull request that added it. No image that `main` published has. In QEMU, by legacy BIOS, all seven amd64 images booted (2026-12-24), and CI
repeats that.

| Image | Bare metal it booted on | Date | Image from |
|---|---|---|---|
| Ubuntu 24.04 amd64 | c5n.metal, c7i.metal-24xl, m8a.metal-24xl | 2026-12-24 | trial build |
| Debian 13 amd64 | c5n.metal | 2026-12-24 | trial build |
| `ubuntu-nano` 24.04 amd64 | c5n.metal | 2026-12-24 | trial build |
| Ubuntu 26.04 amd64 | c7i.metal-24xl | 2026-12-25 | the pull request's build |
| Debian 12 amd64 | c7i.metal-24xl | 2026-12-25 | the pull request's build |
| `ubuntu-nano` 26.04 amd64 | c7i.metal-24xl | 2026-12-25 | the pull request's build |
| `debian-nano` amd64 | c7i.metal-24xl | 2026-12-25 | the pull request's build |
| Ubuntu 24.04 amd64 | c5n.metal: the first boot's checks, then [microcode installed](known-gaps.md#cpu-microcode) and a reboot, which came up; its checks did not run | 2026-12-25 | the pull request's build |
| Ubuntu 24.04 arm64 (Graviton, by UEFI) | m6g.metal | 2026-12-24 | `main` |

Virtualized types that boot only by BIOS (p4d, p4de, trn1, trn1n, some u-*): none was tried, with any image.

## Promotion (CI)

On pushes, manual runs and the weekly scheduled run on `main`, the `promote` job runs
[publish/promote.sh](../publish/promote.sh) for each image whose `smoke-test` leg of this run passed:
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

The parameter lives in the publishing region (regional copies come later). `promote.json` is in the job summary. The
image's sha256, from the AMI's tags, is in an annotation of the job, for the [release job](releases.md#what-is-checked).

Setup: a third role, with [publish/iam/promote-policy.json](../publish/iam/promote-policy.json) and the trust
policy [publish/iam/promote-trust-policy.json](../publish/iam/promote-trust-policy.json) (same placeholders as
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

Locally, after `tests/ec2-smoke.sh` (or with `AMI_ID=ami-...`). It refuses an AMI that wasn't published from `main`,
and so one you published locally without `GITHUB_REF=refs/heads/main`:

    AWS_REGION=eu-north-1 publish/promote.sh ubuntu noble amd64   # -> out/ubuntu-noble-amd64/promote.json

## Release (CI)

After a weekly or manual run on `main`, the `release` job puts the images that were promoted in that run on a GitHub Release,
compressed, with their manifests, checksums and notes on what changed since the last one. It needs no setup and has no AWS
credentials. Every run makes a release of its own. What it checks, and what happens in a re-run: [releases.md](releases.md#a-release).

## Scheduled rebuilds and retention (CI)

`build.yml` has two crons, which jobs tell apart by `github.event.schedule`:
- hourly (`23 * * * *`): only the smoke-test instance sweep (see above);
- weekly (`17 5 * * 1`, Monday 05:17 UTC): a full build of `main` (build → publish → smoke test → promote),
  so promoted AMIs and "latest" pick up security updates without a push (principle 9), then the
  [release](#release-ci), plus
  `retire old promoted AMIs` and then `prune old main candidates`. A manual run
  (`gh workflow run build.yml --ref main`) does the same.

GitHub disables scheduled workflows in a public repository after 60 days without activity; re-enable the
workflow if that happens.

Every `main` run leaves a candidate AMI and snapshot per image; promotion retags only the AMIs it promotes.
`prune old main candidates` ([publish/prune-candidates.sh](../publish/prune-candidates.sh)):
- selects AMIs and snapshots tagged `sal-ami:status=candidate` and `sal-ami:git-ref=refs/heads/main`, so
  promoted AMIs (and PR candidates) are never touched;
- keeps the `KEEP` (3) newest available candidate AMIs of each distro/release/arch, by name, and deregisters
  the others, including ones tagged `smoke-test=passed` that were never promoted;
- then deletes the main candidate snapshots no AMI of the account uses. A promoted AMI's snapshot stays
  `candidate` but is in use, so it stays;
- skips everything younger than `MIN_AGE_HOURS` (24), longer than any run, so it can't race a publish
  that hasn't registered its AMI yet or a promote job about to tag a candidate.

Before that, the same job runs [publish/delete-closed-pr-candidates.sh](../publish/delete-closed-pr-candidates.sh),
the backstop for `delete PR candidates`: it finds candidates tagged `refs/pull/<n>/merge`, asks GitHub for each
PR's state and deletes the candidates of closed PRs (`publish/delete-candidates.sh`). Open PRs keep theirs.

Setup: a fourth role with [publish/iam/retention-policy.json](../publish/iam/retention-policy.json) and the
same trust policy as the promote role ([publish/iam/promote-trust-policy.json](../publish/iam/promote-trust-policy.json)).
The policy can only deregister and delete resources tagged `candidate` and either `refs/heads/main` or
`refs/pull/*/merge`, and only when the TIP claims are `ref` `refs/heads/main` and event `schedule` or
`workflow_dispatch`; otherwise it can only describe images and snapshots. IAM can't tell an open PR from a
closed one, so the script makes that check. Set the repository variable `RETENTION_ROLE_ARN`; without it, the
job is skipped. A manual run on `main` prunes too, so it can be triggered without waiting for Monday.

Promoted AMIs accumulate too, one per image per promotion. `retire old promoted AMIs`
([publish/retire-promoted.sh](../publish/retire-promoted.sh)):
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

Setup: a fifth role with [publish/iam/retire-policy.json](../publish/iam/retire-policy.json) and the same trust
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

## When an image reaches its end of life

`eol` in [images.json](../images.json) is the last day upstream supports the release for free: the end of standard
security maintenance for Ubuntu (Ubuntu Pro needs a subscription, so it doesn't count), the end of Debian LTS for Debian.
After it a weekly rebuild would still look fresh, but contain no new fixes.
[check-images.sh](../tests/check-images.sh) compares the date with the day of the run, in UTC:

- From 60 days before it, every run that builds has a warning per image, with the date.
- The last build is on the day itself. From the day after, the image is in none of the jobs, and the warning says so. The
  other images go on as usual.
- **Nothing is deleted.** "latest" keeps pointing at the last AMI until a maintainer does the steps below.

The dates are from [distro-info-data](https://packages.debian.org/sid/distro-info-data) (`ubuntu.csv`: `eol`, `debian.csv`:
`eol-lts`), checked on 2026-12-24 against [Ubuntu's release cycle](https://ubuntu.com/about/release-cycle), which gives
only the month, and [Debian's releases](https://www.debian.org/releases/). If upstream moves a date, change it here too.

Steps for a maintainer. They need admin rights on the repository and in the AWS account: no role of the pipeline can delete
a parameter, and the one that retires AMIs keeps the newest three of every image and the one "latest" points at.

A release ends for all its images at once: every architecture, and flavours such as `ubuntu-nano`. The commands take them
from `images.json`, so run them in bash, in a checkout of `main`, with the release's name filled in. Start every session with:

    release=noble
    images=$(jq -r --arg release "$release" '.[] | select(.release == $release) | "\(.distro)/\(.release)/\(.arch)"' images.json)
    echo "$images"

Do them in this order. The images stay in `images.json` until the end, because their warning on every run is the only reminder
that something is left to do.

1. **On the last day**, take the images' build jobs out of `main`'s required checks. After it they never run, and every pull
   request would wait for them. `gh api repos/<owner>/<repo>/rulesets` shows the ruleset's id.

       r=repos/<owner>/<repo>/rulesets/<id>
       gh api $r | jq --arg images "$images" '{name, target, enforcement, bypass_actors, conditions, rules}
           | (.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks)
             |= map(select(.context | gsub(" "; "/") | IN($images | split("\n")[]) | not))' > ruleset.json
       gh api -X PUT $r --input ruleset.json

2. **From the day after**, once the runs that still built the images are done (they could set "latest" again), delete the
   "latest" parameters. New launches through `resolve:ssm:` fail from then on, which is the point:

       for image in $images; do aws ssm delete-parameter --name /sal-ami/$image/latest; done

3. Deprecate the AMIs: they still launch by id, but other accounts no longer find them in searches. First give them another
   status. With `promoted`, the weekly `retire old promoted AMIs` would undo the deprecation of the newest three.

       amis=$(aws ec2 describe-images --owners self --include-deprecated --include-disabled --output text \
         --filters Name=tag:sal-ami:release,Values=$release Name=tag:sal-ami:git-ref,Values=refs/heads/main \
         --query 'Images[].[ImageId]')
       for ami in $amis; do
         aws ec2 create-tags --resources $ami --tags Key=sal-ami:status,Value=retired
         aws ec2 enable-image-deprecation --image-id $ami --deprecate-at $(date -u -d '+5 minutes' +%FT%TZ)
       done

   This takes all flavours and architectures, and candidates that were never promoted too. The weekly run leaves AMIs with
   the status `retired` alone, and their snapshots as long as the AMIs exist.
4. After a grace period (the pipeline's own is 30 days), deregister them. This can't be undone; running instances are not affected.
   Set `amis` again as in step 3, then:

       for ami in $amis; do aws ec2 deregister-image --image-id $ami; done

   Leave the snapshots: they are still tagged `candidate`, so the next weekly
   [`prune old main candidates`](#scheduled-rebuilds-and-retention-ci) deletes them once no AMI uses them.
5. **Last**, remove the images from `images.json`, the `size-budgets` files and the README with a pull request. That ends the
   warnings.
