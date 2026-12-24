# IPv6-only subnets

All images work in an IPv6-only subnet. Launch with the metadata service's IPv6 endpoint on. EC2 turns it off by
default, also in such a subnet:

    aws ec2 run-instances --image-id resolve:ssm:/sal-ami/ubuntu/noble/arm64/latest --instance-type t4g.nano \
      --key-name <key pair> --subnet-id <IPv6-only subnet> --security-group-ids <security group> \
      --metadata-options "HttpTokens=required,HttpEndpoint=enabled,HttpProtocolIpv6=enabled" \
      --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=1}'

| Endpoint | Standard images (cloud-init) | nano |
|---|---|---|
| on | boots about 3 s slower, and `cloud-init status` says `degraded done` | normal |
| off (EC2's default) | **every boot takes 4 minutes longer**, and there is no login until then | normal |

Debian 12, with its older cloud-init (22.4), was measured only with the endpoint on, by CI's test: it passes, with a
normal boot time. With the endpoint off it was not measured.

**Why.** An instance there does have IPv4: EC2 gives it a link-local address by DHCP (169.254.x.x/32), with routes to
its own services only. So the IPv4 addresses of the metadata service, Amazon Time Sync and DNS all work (measured on
2026-12-24). The images use those, as everywhere else, and not the IPv6 addresses of the metadata and time services.

cloud-init is the exception. It can't add those routes: they go through a gateway outside that /32, and it doesn't add a
route to the gateway first (`Nexthop has invalid gateway`). It then drops IPv4 and asks the metadata service over IPv6, and
gets a few `Network is unreachable` warnings until IPv6 has a route. With the endpoint off nothing answers. After 240 s it
gives up, starts the normal network, where systemd-networkd adds the routes correctly, and finds the metadata service over IPv4.

The images don't shorten the 240 s. It is one setting for every instance: where the metadata service is slow to answer, a
shorter one could leave an instance without its login key or network configuration.

To turn it on for an instance that has it off (it counts from the next boot):

    aws ec2 modify-instance-metadata-options --instance-id <id> --http-endpoint enabled --http-protocol-ipv6 enabled

**What works** (checked on EC2, eu-north-1, 2026-12-24): SSH through an EC2 Instance Connect Endpoint, EC2 Instance
Connect's key push (standard Ubuntu images; Debian and nano don't have it: log in with your own key), DNS,
`apt-get update`, and time sync.

**What doesn't:**
- Anything outside that has no IPv6 address, `github.com` for example, unless the subnet has DNS64 and a NAT64 route.
- EC2 Instance Connect's upload of the instance's host keys, on the standard Ubuntu images: its service has no IPv6 address. The
  key push doesn't need it.

The hostname follows the subnet's setting, which there is the instance id (`i-...`), not `ip-10-...`.

CI can launch the images this way too. That test only reports: it doesn't stop a release
([pipeline.md](pipeline.md#ipv6-only-smoke-test)).
