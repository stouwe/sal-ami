#!/usr/bin/env python3
"""Minimal EC2 IMDSv2 shim for testing cloud-init's Ec2 datasource.

Usage: imds.py <port-file> <user-data-file> <pubkey-file> <request-log>
Binds 127.0.0.1 on a free port (written to <port-file>). Token-gated like
IMDSv2 with http_tokens=required: any non-token request without a valid
X-aws-ec2-metadata-token gets 401.
"""
import json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port_file, ud_file, key_file, log_file = sys.argv[1:5]
USER_DATA = open(ud_file).read()
PUBKEY = open(key_file).read().strip()
TOKEN = "AQAEAFAKE-TOKEN-FOR-TESTS=="
IID, AZ, REGION = "i-0123456789abcdef0", "us-east-1a", "us-east-1"

META = {
    "ami-id": "ami-00000000000000000",
    "ami-launch-index": "0",
    "ami-manifest-path": "(unknown)",
    "hostname": "ip-10-0-0-1.ec2.internal",
    "instance-action": "none",
    "instance-id": IID,
    "instance-life-cycle": "on-demand",
    "instance-type": "t3.micro",
    "local-hostname": "ip-10-0-0-1.ec2.internal",
    "local-ipv4": "10.0.0.1",
    "mac": "02:00:00:00:00:01",
    "placement/availability-zone": AZ,
    "placement/region": REGION,
    "public-keys/0/openssh-key": PUBKEY,
    "reservation-id": "r-0123456789abcdef0",
    "security-groups": "default",
}
# directory listings derived from META (IMDS format: one entry per line, dirs end in "/")
def listing(prefix):
    names = set()
    for k in META:
        if k.startswith(prefix):
            first = k[len(prefix):].split("/")[0]
            names.add(first + ("/" if "/" in k[len(prefix):] else ""))
    return "\n".join(sorted(names))

DOC = json.dumps({"instanceId": IID, "region": REGION, "availabilityZone": AZ,
                  "instanceType": "t3.micro", "imageId": META["ami-id"],
                  "privateIp": "10.0.0.1", "accountId": "000000000000",
                  "architecture": "x86_64", "version": "2017-09-30"})

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, fmt, *a):
        with open(log_file, "a") as f:
            f.write("%s %s\n" % (self.command, self.path))
    def send(self, code, body="", ctype="text/plain"):
        b = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)
    def do_PUT(self):
        if self.path == "/latest/api/token":
            self.send(200, TOKEN)
        else:
            self.send(404)
    def do_GET(self):
        if self.headers.get("X-aws-ec2-metadata-token") != TOKEN:
            return self.send(401)
        p = self.path.split("?")[0]
        for ver in ("/latest", "/2009-04-04", "/2016-09-02", "/2018-09-24", "/2021-03-23"):
            if p.startswith(ver + "/") or p == ver:
                p = p[len(ver):]; break
        if p == "/user-data":
            return self.send(200, USER_DATA)
        if p in ("/dynamic/instance-identity", "/dynamic/instance-identity/"):
            return self.send(200, "document")
        if p == "/dynamic/instance-identity/document":
            return self.send(200, DOC, "application/json")
        if p == "/meta-data/public-keys/":
            return self.send(200, "0=smoke")   # IMDS format: <index>=<key name>
        if p in ("/meta-data", "/meta-data/"):
            return self.send(200, listing(""))
        if p.startswith("/meta-data/"):
            k = p[len("/meta-data/"):]
            if k in META:
                return self.send(200, META[k])
            if k.endswith("/") or any(m.startswith(k + "/") for m in META):
                return self.send(200, listing(k.rstrip("/") + "/"))
        self.send(404)

srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(port_file, "w").write(str(srv.server_address[1]))
srv.serve_forever()
