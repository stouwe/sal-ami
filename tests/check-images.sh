#!/bin/bash
# Validates images.json, the list of images CI builds, and prints the two job matrices made from it as
# GITHUB_OUTPUT lines: build= (with each image's runner and QEMU packages) and images=.
# The values end up in the workflow's shell scripts, hence the character whitelist.
# An image past its eol, the last day upstream supports the release for free, is left out of both: it would look
# fresh every week without getting any more fixes. For that and for the last 60 days before it, a warning per image
# goes to stderr. What to do then: doc/pipeline.md, "When an image reaches its end of life".
# Usage: tests/check-images.sh [file]
# Env:   TODAY (YYYY-MM-DD, default: today in UTC), GITHUB_ACTIONS (warnings are then shown on the run's page)
set -euo pipefail
FILE=${1:-$(dirname "${BASH_SOURCE[0]}")/../images.json}
TODAY=${TODAY:-$(date -u +%F)}

# TZ: mktime is meant to take UTC, but don't depend on every jq version agreeing.
out=$(TZ=UTC jq -rs --arg today "$TODAY" '
  def fail(msg): "images.json: \(msg)\n" | halt_error(1);
  # \A and \z, not ^ and $: $ also matches before a trailing newline.
  def name: type == "string" and test("\\A[a-z0-9][a-z0-9.-]*\\z");
  def seconds: strptime("%Y-%m-%d") | mktime;
  # Converted back, because strptime accepts 2027-02-30.
  def date: type == "string" and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}\\z")
    and (. as $d | try (seconds | strftime("%Y-%m-%d") == $d) catch false);
  def valid:
    type == "object" and keys == ["arch", "distro", "eol", "release"]
    and all(.arch, .distro, .release; name) and (.eol | date)
    and (.arch == "amd64" or .arch == "arm64");

  if $today | date | not then "TODAY is not a date: \($today)\n" | halt_error(1) else . end
  | if length != 1 or (.[0] | type) != "array" then fail("must be one JSON array") else .[0] end
  | if length == 0 then fail("lists no images") else . end
  | [.[] | select(valid | not)] as $bad
  | if $bad != [] then fail("invalid entry \($bad[0] | tojson): need exactly the strings distro, release and arch,"
      + " each matching [a-z0-9][a-z0-9.-]*, with arch amd64 or arm64, and eol, a date as YYYY-MM-DD") else . end
  # Compared as joined in artifact and directory names.
  | [group_by("\(.distro)-\(.release)-\(.arch)")[] | select(length > 1)] as $dup
  | if $dup != [] then fail("duplicate image \($dup[0][0] | tojson)") else . end
  # Upstream ends a release as a whole. Another date for one flavour or arch is a typo, and would drop it early.
  | [group_by(.release)[] | select(map(.eol) | unique | length > 1)] as $dates
  | if $dates != [] then fail("different eol dates for release \($dates[0][0].release): "
      + ($dates[0] | map("\(.distro) \(.release) \(.arch) \(.eol)") | join(", "))) else . end
  | map(. + {days: (((.eol | seconds) - ($today | seconds)) / 86400)}) as $all
  | [$all[] | select(.days >= 0) | del(.eol, .days)]
  # A matrix without images would fail the run with an unclear message.
  | if length == 0 then fail("every image is past its end of life") else . end
  | ($all[] | select(.days <= 60) | "warning=\(.distro) \(.release) \(.arch)|" + if .days < 0
        then "its upstream support ended on \(.eol), so it is no longer built"
        else "its upstream support ends on \(.eol), in \(.days) days. After that day it is no longer built,"
          + " and pull requests wait for its required check" end),
    # The runner decides e2fsprogs, QEMU and its firmware (doc/pipeline.md, Runners).
    "build=\(map(. + if .arch == "amd64"
        then {runner: "ubuntu-26.04", qemu: "qemu-system-x86 ovmf"}
        else {runner: "ubuntu-26.04-arm", qemu: "qemu-system-arm qemu-efi-aarch64"} end) | tojson)",
    "images=\(tojson)"
' "$FILE")
while IFS='=|' read -r _ image text; do
  title="End of life: $image"
  echo "${GITHUB_ACTIONS:+::warning title=$title::}$title: $text (doc/pipeline.md, \"When an image reaches its end of life\")" >&2
done < <(grep '^warning=' <<<"$out" || true)
grep -v '^warning=' <<<"$out"
