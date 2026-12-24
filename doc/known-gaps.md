# Known gaps

- **The AMIs are private, and in one region.** Public AMIs and regional copies come later (principle 13 in
  [project_principles.md](project_principles.md)).
- **Not tested on EC2 in IPv6-only subnets.** The images use the IPv6 addresses of Amazon Time Sync (fd00:ec2::123) and,
  in nano's `sal-init`, of the metadata service (fd00:ec2::254) when IPv4 doesn't answer; cloud-init did so already. One
  noble image of each kind (amd64) booted that way in QEMU, by hand, with a fake metadata service and time server.
  - The launch must turn on the metadata service's IPv6 address, which is off by default:
    `--metadata-options "HttpEndpoint=enabled,HttpProtocolIpv6=enabled"`. Without it the instance gets no login key.
  - The standard image booted 30 s slower there: cloud-init first waits that long for DHCP over IPv4.
  - EC2 Instance Connect's scripts in the standard image only know the metadata service's IPv4 address, so it probably
    doesn't work there. Use a key pair.
- **Never launched on an encrypted volume.** That the images work there is proven only by static checks and in QEMU
  ([more](pipeline.md#publish-ci)).
- **Not tested on Graviton `.metal`** ([more](size.md#kernel-modules)).
- **arm64 boots in CI are emulated**: GitHub's arm runners have no KVM. The QEMU test also doesn't cover ENA, on either
  architecture. Only the EC2 smoke test covers both, so a pull request from a fork, which gets none, is tested less.
- **Upgrades are tested in QEMU only**, not on EC2 ([limits](upgrade-test.md#limits)).
- **Untested `main` candidates are pruned like any other.** If the smoke test couldn't run (exit 2), its AMI may be
  gone before somebody runs the test again. A new run is then the only way.
