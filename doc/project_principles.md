# Project principles

sal-ami builds minimal-size AMIs for popular OS images: Ubuntu and Debian so far.

1. **Smallest image that is still a normal server.** Target is a 1 GiB volume (the EBS minimum). On it, a user who only ever runs `apt-get update` and `apt-get dist-upgrade` can install one kernel upgrade after another. CI tests up to three in a row for every image (it warns when fewer new kernels came out in the 12 weeks it covers). That test doesn't hold back a release; `tests/check-image.sh` does, for an image without the settings or the free space the upgrades need. The price is slower `apt` commands, a short journal, and removal of old kernels by any `apt-get` command that changes packages. The promise is for the image as shipped: there is no room to count on for a user's own data, so anyone who stores some takes a larger volume ([upgrade-test.md](upgrade-test.md)). Never bake in spare space: users grow the volume at launch and the root partition expands on first boot. A smaller flavour may leave out more: what makes the first boot generic, conveniences, and drivers few instances need. It is its own distro next to the standard image and never instead of it, still boots, takes logins and updates by itself, and documents every difference: `ubuntu-nano` and `debian-nano` ([nano.md](nano.md)).

2. **Size is measured, budgeted and enforced.** Every build emits a manifest (package list, installed sizes, used bytes). CI fails on size regressions. Every size reduction is justified in a comment (e.g. why a kernel module subtree or package is excluded).

3. **Build to a raw image, not on an EC2 instance.** The build is a root shell script that runs debootstrap on a loop-mounted scratch disk, and then writes the files to `image.raw` in a fixed order, with tools that don't mount it. So nothing of a deleted build file is in the image. It needs no AWS credentials and no Packer. Anyone can run it locally and inspect `image.raw`. arm64 builds run on native arm64 runners, not under emulation.

4. **Build, publish and test are separate stages with separate privileges.**
   - The build stage has no AWS credentials. Every later stage gets its own least-privilege role (OIDC).
   - The raw image is the artifact handed between stages.
   - Publishing uploads the image as an EBS snapshot with `coldsnap` and registers the AMI. It does not launch an instance.
   - The test stage reads that snapshot back and compares it with the image's sha256. That finds a wrong upload, not a compromised publish job. A mismatch stops the image. A check that couldn't run doesn't ([more](pipeline.md#is-the-snapshot-the-image)).
   - Main and pull-request builds both publish, but only as candidates: the publish role can create nothing but `sal-ami:status=candidate` resources.
   - `sal-ami:git-ref` is enforced: IAM requires it to equal the `ref` claim of the run's GitHub OIDC token (Trusted Identity Propagation), so a PR can't label its AMI as built from `main`.
   - Promotion (`sal-ami:status=promoted`, the SSM "latest" pointer, later sharing) requires a push, manual or scheduled run on `main`: a separate role only `main` can assume, whose policy also checks the TIP `ref`/`event_name` claims. It promotes only AMIs tagged `sal-ami:git-ref=refs/heads/main` and `sal-ami:smoke-test=passed`, so a PR that tags its own AMI `passed` gains nothing.
   - Retention of old `main` candidates, and of closed PRs' candidates the close event missed, is a separate role too: it can only deregister and delete candidates (`main` or `refs/pull/*`), only from a scheduled or manual run on `main`.
   - Retirement of old promoted AMIs is another role: it can only deprecate, un-deprecate and deregister `promoted` `main` AMIs, only from a scheduled or manual run on `main`. It deprecates first and deregisters only after a grace period, keeps the newest few per image for rollback, and never touches an AMI an SSM "latest" parameter points at.
   - Two jobs can write to the repository: recording metrics (the `gh-pages` branch) and releasing images (GitHub Releases and their tags). Both have no AWS credentials, run only on `main`, and treat the other jobs' artifacts as untrusted data. GitHub has one permission for all of that, so it is the scripts that keep each to its part. The release job only releases an image file whose sha256 is the one in the tags of the AMI that was promoted in the same run. The manifest and the notes made from it come from the build job and are not checked against anything else yet ([what is and isn't checked](releases.md#what-is-checked)). It never changes a published release, except that it deletes old image files.

5. **Nothing environment-specific in the repo.** No hardcoded account, VPC, subnet, instance profile or region. Everything comes from parameters or environment variables, so anyone can fork and run it.

6. **One parameterized build, not a copy per release and arch.** Inputs are distro, release and arch. Shared logic lives in `lib/`. Per-distro and per-release differences (package lists, excludes, mirrors) are small config files or hooks. Adding a release or distro means adding config, not forking scripts.

7. **Boot must not depend on device naming or the build host.**
   - Locate the root filesystem and ESP by UUID. An image without an initramfs (`STATIC_BOOT`) locates its root by partition GUID, the only stable identifier the kernel itself understands.
   - Put GRUB at the removable-media path (`EFI/BOOT/BOOT*.EFI`), no NVRAM entries. The standard images use `grub-install --removable`; `STATIC_BOOT` images have a single GRUB binary made from the release's own packages. amd64 images also have GRUB for legacy BIOS, from the same release: its boot code in the MBR, and a core image in a partition of its own. It reads the same `grub.cfg`. No package on an instance updates it ([what that means](known-gaps.md#grub-for-legacy-bios)).
   - Nothing probed from the build host may leak into `grub.cfg`: normalize a generated one, or write a fixed one (`STATIC_BOOT`).
   - The same image must boot on every current Nitro instance type, virtualized or bare metal, x86 and Graviton: by UEFI where the type has it, else by legacy BIOS, which is all that x86 bare metal has. That is the goal, not a test result: every amd64 image was tried once, by hand, on a bare-metal type, and none on a virtualized type that boots only by BIOS ([what was tested](pipeline.md#tested-by-legacy-bios-and-on-bare-metal)). All of those types present disks as NVMe. The standard images boot from virtio disks too; a smaller flavour may be NVMe only if it documents that, as `debian-nano` does. Xen-based types (t2, m4, ...) are not supported: their disks need another driver, and nothing tests them ([issue #39](https://github.com/stouwe/sal-ami/issues/39)).

8. **No AMI is promoted until it has booted.** Every candidate AMI is launched on a real instance and must pass smoke tests: SSH access, the first-boot system finished without errors (`cloud-init status`, or `sal-init.service` on nano), DNS, time sync, size report. A failed AMI is deregistered. A test that couldn't run (no capacity, unreachable, interrupted) is not a failure: it deletes nothing and leaves the AMI untested. The test instance has no public IPv4 address and must always be terminated. QEMU boots are a fast local pre-check and never replace the EC2 test. There is one exception: the boot by legacy BIOS. The EC2 test launches a virtualized type with UEFI, so before promotion that path has only booted in QEMU. x86 bare metal is tested by hand, when something that concerns it changes ([how](pipeline.md#bare-metal)).

9. **Builds are reproducible and traceable.** Built from a dated snapshot of the package mirror, the same inputs give the same `image.raw`, bit for bit, with e2fsprogs 1.47.2 on the build host. The inputs are the distro, release, architecture, snapshot, mirror, sizes, and the content of `build.sh`, `lib/` and `distros/`; the ids on the disk are derived from them. Nothing else may reach the image: not the time, the host, the checkout's path or the caller's environment, of which the packages' install scripts only see the proxy settings ([how to repeat a build](building.md#repeat-a-build)). CI builds from a snapshot, builds every image a second time in another environment, and compares. That gates nothing, and an image is built from the live mirror if the snapshot service fails: security updates don't wait. The manifest records whether the image is reproducible, its inputs, the versions of the tools, package versions and their recent CVE fixes, source commit and image sha256. A weekly scheduled rebuild of `main` (build, test, promote) picks up security updates. Each image goes through the pipeline on its own: one image's failure never holds back another image's update. An image is no longer built once upstream stops supporting its release for free: a rebuild without fixes would only look fresh ([pipeline.md](pipeline.md#when-an-image-reaches-its-end-of-life)).

10. **Security defaults are part of the image.** No SSH host keys in the image (generated on first boot). IMDSv2 expected. No baked-in credentials or default passwords. No leftover build logs or caches.

11. **Minimal does not mean broken.** Packages that are only "important" priority upstream but needed for a working server (init, DNS resolution, time sync, `sudo`, ...) are listed explicitly, each with a comment explaining why and what breaks without it. The standard images also have what an administrator expects to find (a pager, `ping`, time zones); a smaller flavour may leave that to `apt install`. Every exclusion is justified the same way.

12. **Distro-agnostic structure, Ubuntu first.** Pipeline stages (build raw image, publish, test) are generic. Only the bootstrap step is distro-specific, so others can be added without restructuring, as Debian was ([how](building.md#add-a-release-or-distro)).

13. **The images are public, the AMIs are not yet.** Every weekly or manual run on `main` puts the images it promoted on a GitHub Release, for anyone to download. So nothing private goes into an image. The AMIs stay private and in one region. Public AMIs and regional copies come later, and we design for them: deterministic naming, an SSM parameter for "latest". They wait until the pipeline, tests and security posture are solid.

## Layout

```
images.json                 the images CI builds, and until when
build.sh                    <distro> <release> <arch> -> out/<image>/{image.raw,manifest.json,packages.tsv}
lib/                        shared build steps (inputs and ids, disk, bootstrap, nano, bootloader, finalize)
distros/<distro>/           config.sh (packages, mirrors, what tests expect), excluded files, size budgets
publish/                    raw image -> snapshot -> AMI, promotion, GitHub Release, retention; the IAM policies are in iam/
tests/                      image checks, second build and comparison, QEMU boot test, EC2 smoke test and benchmark, lint, script tests
bench/                      benchmark results, and the script that makes the docs from them
metrics/, site/             size, boot time and package changes of every main build, and the page that shows them
.github/workflows/build.yml the pipeline (pipeline.md)
```
