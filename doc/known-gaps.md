# Known gaps

- **The AMIs are private, and in one region.** The images are [public downloads](releases.md) that others can register. Public AMIs and regional copies come later (principle 13 in
  [project_principles.md](project_principles.md)).
- **Not tested in IPv6-only subnets.** Time sync uses only the IPv4 address of Amazon Time Sync (169.254.169.123, not
  fd00:ec2::123), and nano's `sal-init` only that of the metadata service.
- **On Debian 12 a second network interface doesn't work by itself**: its cloud-init sets up no policy routing for it
  ([more](debian.md#debian-12-and-13-compared)).
- **Never launched on an encrypted volume.** That the images work there is proven only by static checks and in QEMU
  ([more](pipeline.md#publish-ci)).
- **Not tested on Graviton `.metal`** ([more](size.md#kernel-modules)).
- **arm64 boots in CI are emulated**: GitHub's arm runners have no KVM. The QEMU test also doesn't cover ENA, on either
  architecture. Only the EC2 smoke test covers both, so a pull request from a fork, which gets none, is tested less.
- **Upgrades are tested in QEMU only**, not on EC2 ([limits](upgrade-test.md#limits)).
- **The release notes don't name every fixed CVE**, and of the kernel's only a part
  ([how many](releases.md#where-the-cves-come-from)).
- **A released manifest is not verified**, and so neither are the release notes and the page's list of changes. The image file is the one
  that became the AMI, but its manifest is what the build job's artifact says, and another job of the same run could have
  replaced that ([what is and isn't checked](releases.md#what-is-checked)). A second build on another machine, whose
  manifest must be equal, and an attestation are to close this.
- **A smoke test that couldn't run is not tried again by itself.** The image keeps its previous "latest" until a later
  run on `main` promotes a new one: a push, the weekly run or a manual one. The untested AMI stays a candidate until
  three newer ones of the same image were left unpromoted too, or for a day if somebody disabled it
  ([retention](pipeline.md#scheduled-rebuilds-and-retention-ci)).
