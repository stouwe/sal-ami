# sal-ami

**Thinly sliced Linux images.**

**sal** stands for **S**ize-**A**ware **L**inux. sal-ami builds minimal-size AMIs for popular Linux distros, starting with Ubuntu.

The goal is the smallest image that is still a normal server: a 1 GiB root volume (the EBS minimum) with enough free space left for `apt upgrade` to work on a running instance. Image size is measured, budgeted and enforced in CI, so it cannot creep up unnoticed.

Images are built to a raw disk image with a plain root shell script (no Packer, no AWS credentials, runs locally). They are published to EC2 only after they have booted and passed smoke tests on a real instance.

See [doc/project_principles.md](doc/project_principles.md) for the design rules.


## Build + boot test (local)

Host needs: `debootstrap qemu-system-x86 qemu-utils ovmf gdisk dosfstools e2fsprogs python3 openssh-client` and sudo.
Read/write access to `/dev/kvm` makes the boot test fast; without it QEMU falls back to TCG.

    ./build.sh ubuntu noble amd64              # -> out/ubuntu-noble-amd64/{image.raw,manifest.json,packages.tsv}
    tests/check-image.sh ubuntu noble amd64    # static checks, no boot (uses sudo)
    tests/boot.sh ubuntu noble amd64           # boots in QEMU/OVMF, NVMe root disk
    DISK=virtio tests/boot.sh ubuntu noble amd64

Set `SNAPSHOT=<YYYYMMDDTHHMMSSZ>` (e.g. `SNAPSHOT=20261201T000000Z ./build.sh ubuntu noble amd64`) to build
from Ubuntu's snapshot service (snapshot.ubuntu.com) for reproducible package versions. The image's own
`sources.list` still points at the live mirror, so instances keep getting updates. `manifest.json` records
the snapshot (or `null`) and every installed package version.

`tests/check-image.sh` attaches the image read-only and checks:
- boot config: GPT/ESP, fstab and grub.cfg by UUID, removable EFI loader, `console=ttyS0`;
- build leftovers: no SSH host keys, machine-id, passwords, authorized_keys, logs, apt caches or cloud-init state;
- size budget: root used <= `MAX_USED_MIB` (600) and free >= `MIN_FREE_MIB` (300).

`tests/boot.sh` fakes EC2: SMBIOS identifies the VM as Amazon EC2 and `tests/imds.py` serves an
IMDSv2 (token-required) metadata service on 169.254.169.254. The guest boots from a 4 GiB qcow2 overlay
(the image itself is never modified), so the first boot must grow the root filesystem. Over SSH,
`tests/guest-checks.sh` then checks:
- systemd reports `running` (no failed units);
- `cloud-init status` is done with no errors or warnings;
- the `aws` datasource, instance id, region and hostname from IMDS and user-data;
- `sudo`, locked passwords, key-only sshd, generated host keys and machine-id;
- the root device and filesystem, and that the root fs was grown;
- networking from IMDS metadata, a default route, DNS via systemd-resolved, NTP sync, `apt-get update`.

The guest then reboots, must come back with the same SSH host keys and pass the checks again, and
powers off. Finally the test fails if any IMDS request was made without a token (IMDSv1) or if there
was no kernel output on `ttyS0`.

## Publish (CI)

On pushes to `main`, manual runs on `main` and pull requests from branches in this repository, after the
build and boot tests pass, the `publish` job
downloads the raw image, uploads it as an EBS snapshot with [coldsnap](https://github.com/awslabs/coldsnap)
and registers a private AMI (`sal-ami-<distro>-<release>-<arch>-<build time>-<image sha256 prefix>`: UEFI, ENA, IMDSv2 required).
The AMI and snapshot are tagged with the source commit, the git ref (`sal-ami:git-ref`: `refs/heads/main`
or `refs/pull/<n>/merge`), the image sha256 and `sal-ami:status=candidate`. PR builds become AMIs too, so
the EC2 smoke test can run against them; only `main` builds are meant to go further. When a PR is closed or
merged, the `delete PR candidates` job deregisters its AMIs and deletes its snapshots
(`publish/delete-candidates.sh refs/pull/<n>/merge`), and a new push to a PR cancels that PR's run still in progress.
No instance is launched. If a step fails or the job is cancelled, the script deregisters the AMI and deletes
the snapshot. Re-running the job for the same image reuses the AMI it already registered, or, if there
is none, first deletes snapshots an earlier attempt left behind.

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
to equal it too, so runs for one ref can't touch another ref's snapshots or AMIs. One exception: GitHub
runs the closed event of a PR merged into `main` with ref `refs/heads/main`, not the PR's ref, so the role may
also delete candidates tagged `refs/pull/*/merge` when the token has event `pull_request` and ref
`refs/heads/main`. That run uses `main`'s workflow, but the token has no PR number, so the permission covers
every PR's candidates. A PR merged into another branch than `main` keeps its candidates. That uses IAM Trusted Identity Propagation: the account's GitHub OIDC provider
must carry [publish/iam/oidc-context-provider.json](publish/iam/oidc-context-provider.json), e.g.
`aws iam update-open-id-connect-provider --open-id-connect-provider-arn <arn> --context-provider file://publish/iam/oidc-context-provider.json`
(AWS CLI 2.43 or later). Promotion requires a `main` run (principle 4 in doc/project_principles.md). If the account has EBS encryption by default
on, snapshots and AMIs come out encrypted (with a customer-managed key, the role also needs KMS
permissions on it), and AMIs encrypted with the AWS-managed key can't be shared or made public.

Locally, with AWS credentials and `coldsnap` on the PATH, after `build.sh`:

    AWS_REGION=eu-north-1 publish/publish.sh ubuntu noble amd64   # -> out/ubuntu-noble-amd64/ami.json

Layout: `build.sh` (generic entry point), `lib/` (shared build steps), `distros/<distro>/` (packages, mirrors), `publish/`, `tests/`.
