#!/bin/bash
# Validates images.json, the list of images CI builds, and prints the two job matrices made from it as
# GITHUB_OUTPUT lines: build= (with each image's runner and QEMU packages) and images=.
# The values end up in the workflow's shell scripts, hence the character whitelist.
# Usage: tests/check-images.sh [file]
set -euo pipefail
FILE=${1:-$(dirname "${BASH_SOURCE[0]}")/../images.json}

jq -rs '
  def fail(msg): "images.json: \(msg)\n" | halt_error(1);
  # \A and \z, not ^ and $: $ also matches before a trailing newline.
  def valid:
    type == "object" and keys == ["arch", "distro", "release"]
    and all(.[]; type == "string" and test("\\A[a-z0-9][a-z0-9.-]*\\z"))
    and (.arch == "amd64" or .arch == "arm64");

  if length != 1 or (.[0] | type) != "array" then fail("must be one JSON array") else .[0] end
  | if length == 0 then fail("lists no images") else . end
  | [.[] | select(valid | not)] as $bad
  | if $bad != [] then fail("invalid entry \($bad[0] | tojson): need exactly the strings distro, release and arch,"
      + " each matching [a-z0-9][a-z0-9.-]*, with arch amd64 or arm64") else . end
  # Compared as joined in artifact and directory names.
  | [group_by("\(.distro)-\(.release)-\(.arch)")[] | select(length > 1)] as $dup
  | if $dup != [] then fail("duplicate image \($dup[0][0] | tojson)") else . end
  # The runner decides e2fsprogs, QEMU and its firmware (doc/pipeline.md, Runners).
  | "build=\(map(. + if .arch == "amd64"
        then {runner: "ubuntu-26.04", qemu: "qemu-system-x86 ovmf"}
        else {runner: "ubuntu-26.04-arm", qemu: "qemu-system-arm qemu-efi-aarch64"} end) | tojson)",
    "images=\(tojson)"
' "$FILE"
