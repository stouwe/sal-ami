#!/usr/bin/env python3
"""Minimal EC2 IMDSv2 shim for testing cloud-init's Ec2 datasource and sal-init.

Usage: imds.py <port-file> <user-data-file> <pubkey-file> <request-log> <arch> <mac> [<faults-file>]
Binds 127.0.0.1 on a free port (written to <port-file>), or what IMDS_BIND and IMDS_PORT say. With "-" as <port-file> it serves
one connection, on the socket that is its stdin (tests/boot.sh). Token-gated like
IMDSv2 with http_tokens=required: any non-token request without a valid
X-aws-ec2-metadata-token gets 401. Each request is logged as
"<METHOD> <path> <status>" so the test can assert no client fell back to IMDSv1.
On an IPv6 address, a request whose Host header has no brackets around the address gets 400.
An empty user-data or pubkey file means the instance has none: 404, as on EC2.
<mac> must match the guest NIC so cloud-init's network config applies to it.
<faults-file> (JSON, read on every request) replaces answers: {"<path after /latest>": {"status": 200,
"body": "...", "framing": "none|short|cut|chunked", "lengths": ["5", "9"]}}. none: no Content-Length;
short: the connection closes halfway through the body; cut: before the end of the headers; lengths: these
Content-Length headers (with chunked: as well).
"""
import json, os, re, socket, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port_file, ud_file, key_file, log_file, arch, mac = sys.argv[1:7]
FAULTS = sys.argv[7] if len(sys.argv) > 7 else None
BIND, PORT = os.environ.get("IMDS_BIND", "127.0.0.1"), int(os.environ.get("IMDS_PORT", "0"))
USER_DATA = open(ud_file, "rb").read()
PUBKEY = open(key_file).read().strip()
TOKEN = os.environ.get("IMDS_TOKEN", "AQAEAFAKE-TOKEN-FOR-TESTS==")
IID, AZ, REGION = "i-0123456789abcdef0", "us-east-1a", "us-east-1"
ITYPE = {"amd64": "t3.micro", "arm64": "t4g.micro"}[arch]
IP, CIDR = "10.0.0.1", "10.0.0.0/24"
NIC = "network/interfaces/macs/%s/" % mac

META = {
    "ami-id": "ami-00000000000000000",
    "ami-launch-index": "0",
    "ami-manifest-path": "(unknown)",
    "hostname": "ip-10-0-0-1.ec2.internal",
    "instance-action": "none",
    "instance-id": IID,
    "instance-life-cycle": "on-demand",
    "instance-type": ITYPE,
    "local-hostname": "ip-10-0-0-1.ec2.internal",
    "local-ipv4": IP,
    "mac": mac,
    "placement/availability-zone": AZ,
    "placement/region": REGION,
    "public-keys/0/openssh-key": PUBKEY,
    "reservation-id": "r-0123456789abcdef0",
    "security-groups": "default",
    # Per-NIC metadata; without it cloud-init warns "Metadata 'network' key not valid".
    NIC + "device-number": "0",
    NIC + "interface-id": "eni-0123456789abcdef0",
    NIC + "local-hostname": "ip-10-0-0-1.ec2.internal",
    NIC + "local-ipv4s": IP,
    NIC + "mac": mac,
    NIC + "owner-id": "000000000000",
    NIC + "security-group-ids": "sg-0123456789abcdef0",
    NIC + "security-groups": "default",
    NIC + "subnet-id": "subnet-0123456789abcdef0",
    NIC + "subnet-ipv4-cidr-block": CIDR,
    NIC + "vpc-id": "vpc-0123456789abcdef0",
    NIC + "vpc-ipv4-cidr-block": CIDR,
    NIC + "vpc-ipv4-cidr-blocks": CIDR,
}
if not PUBKEY:
    del META["public-keys/0/openssh-key"]

# directory listings derived from META (IMDS format: one entry per line, dirs end in "/")
def listing(prefix):
    names = set()
    for k in META:
        if k.startswith(prefix):
            first = k[len(prefix):].split("/")[0]
            names.add(first + ("/" if "/" in k[len(prefix):] else ""))
    return "\n".join(sorted(names))

DOC = json.dumps({"instanceId": IID, "region": REGION, "availabilityZone": AZ,
                  "instanceType": ITYPE, "imageId": META["ami-id"],
                  "privateIp": IP, "accountId": "000000000000",
                  "architecture": {"amd64": "x86_64", "arm64": "arm64"}[arch],
                  "version": "2017-09-30"})

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_request(self, code="-", size="-"):
        with open(log_file, "a") as f:
            f.write("%s %s %s\n" % (self.command, self.path, int(code)))
    def log_message(self, fmt, *a):
        pass
    def send(self, code, body="", ctype="text/plain"):
        b = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b)))
        self.send_header("Connection", "close")   # as EC2 does, also to a client that asks for keep-alive
        self.end_headers()
        self.wfile.write(b)
    def fault(self):
        """Sends the answer <faults-file> has for this path, if any."""
        if not FAULTS or not os.path.exists(FAULTS):
            return False
        with open(FAULTS) as f:
            fault = json.load(f).get(self.path.removeprefix("/latest"))
        if fault is None:
            return False
        body, framing = fault.get("body", "").encode(), fault.get("framing")
        if not framing and "lengths" not in fault:
            self.send(fault.get("status", 200), body)
            return True
        self.send_response(fault.get("status", 200))
        for length in fault.get("lengths", []):
            self.send_header("Content-Length", length)
        if framing == "short":
            self.send_header("Content-Length", str(len(body)))
            body = body[:len(body) // 2]
        if framing == "chunked":
            self.send_header("Transfer-Encoding", "chunked")
            body = b"%x\r\n%s\r\n0\r\n\r\n" % (len(body), body)
        if framing == "cut":
            self.flush_headers()
        else:
            self.end_headers()
            self.wfile.write(body)
        self.close_connection = True
        return True
    def bad_host(self):
        if ":" in BIND and not re.fullmatch(r"\[[0-9a-f:]+\](:\d+)?", self.headers.get("Host", "")):
            self.send(400)
            return True
        return False
    def do_PUT(self):
        if self.bad_host():
            return
        if self.fault():
            return
        if self.path == "/latest/api/token":
            ttl = self.headers.get("X-aws-ec2-metadata-token-ttl-seconds", "")
            if ttl.isdigit() and 1 <= int(ttl) <= 21600:
                self.send(200, TOKEN)
            else:
                self.send(400)   # as EC2
        else:
            self.send(404)
    def do_GET(self):
        if self.bad_host():
            return
        if self.headers.get("X-aws-ec2-metadata-token") != TOKEN:
            return self.send(401)
        if self.fault():
            return
        p = self.path.split("?")[0]
        for ver in ("/latest", "/2009-04-04", "/2016-09-02", "/2018-09-24", "/2021-03-23"):
            if p.startswith(ver + "/") or p == ver:
                p = p[len(ver):]; break
        if p == "/user-data" and USER_DATA:
            return self.send(200, USER_DATA)
        if p in ("/dynamic/instance-identity", "/dynamic/instance-identity/"):
            return self.send(200, "document")
        if p == "/dynamic/instance-identity/document":
            return self.send(200, DOC, "application/json")
        if p == "/meta-data/public-keys/" and PUBKEY:
            return self.send(200, "0=smoke")   # IMDS format: <index>=<key name>
        if p in ("/meta-data", "/meta-data/"):
            return self.send(200, listing(""))
        if p.startswith("/meta-data/"):
            k = p[len("/meta-data/"):]
            if k in META:
                return self.send(200, META[k])
            if any(m.startswith(k.rstrip("/") + "/") for m in META):
                return self.send(200, listing(k.rstrip("/") + "/"))
        self.send(404)

if port_file == "-":
    H(socket.socket(fileno=0), ("guest", 0), None)
    sys.exit()
class Server(ThreadingHTTPServer):
    address_family = socket.AF_INET6 if ":" in BIND else socket.AF_INET
srv = Server((BIND, PORT), H)
open(port_file, "w").write(str(srv.server_address[1]))
srv.serve_forever()
