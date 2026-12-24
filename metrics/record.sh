#!/bin/bash
# Prints one JSON line of measurements per image of images.json that passed its EC2 smoke test in this run
# (schema: doc/metrics.md). The artifacts are untrusted data: every field is checked against a type, range
# or pattern, and nothing else is copied. An image with an invalid artifact is left out, with a warning.
# Usage: metrics/record.sh <artifacts dir>
# Input: <dir>/ami-<image>/{ami.json,manifest.json}, <dir>/smoke-test-<image>/smoke-test.json
# Env:   GITHUB_SHA, GITHUB_RUN_ID; IMAGES (default: images.json)
set -euo pipefail
DIR=${1:?usage: $0 <artifacts dir>}
: "${GITHUB_SHA:?}" "${GITHUB_RUN_ID:?}"
IMAGES=${IMAGES:-$(dirname "${BASH_SOURCE[0]}")/../images.json}

# Its own statement: a failure in < <(...) below would go unnoticed.
images=$(jq -r '.[] | "\(.distro) \(.release) \(.arch)"' "$IMAGES")
while read -r distro release arch; do
  image=$distro-$release-$arch
  files=("$DIR/ami-$image/manifest.json" "$DIR/ami-$image/ami.json" "$DIR/smoke-test-$image/smoke-test.json")
  for f in "${files[@]}"; do
    # Failed or skipped earlier in the run.
    [[ -f "$f" ]] || { echo "$image: no $(basename "$f"), nothing to record" >&2; continue 2; }
  done
  jq -ces --arg distro "$distro" --arg release "$release" --arg arch "$arch" \
     --arg commit "$GITHUB_SHA" --argjson run "$GITHUB_RUN_ID" '
    def need(ok; what): if (try ok catch false) then . else error("invalid \(what): \(tojson[:80])") end;
    # \A and \z, not ^ and $: $ also matches before a trailing newline.
    def str(re; what): need(type == "string" and test("\\A(?:\(re))\\z"); what);
    def int(max; what): need(type == "number" and . == floor and . > 0 and . <= max; what);
    def opt(f): if . == null then null else f end;
    def secs: opt(need(type == "number" and . >= 0 and . < 3600; "seconds"));
    def boot: opt({ssh_s: (.ssh_s | secs), kernel_s: (.kernel_s | secs),
      login_possible_s: (.login_possible_s | secs), userspace_s: (.userspace_s | secs)});

    if length != 3 or any(.[]; type != "object") then error("expected one JSON object per file") else . end
    | . as [$manifest, $ami, $smoke]
    | if ($smoke.result | IN("passed", "already-promoted") | not) then empty else . end
    | if [$manifest | .distro, .release, .arch, .source_commit] != [$distro, $release, $arch, $commit]
        or $smoke.image_id != $ami.image_id then error("the artifacts are not from the same image and commit") else . end
    | {
        time: ($manifest.built_at | str("20[0-9]{2}-[01][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-6][0-9]Z"; "built_at")),
        commit: $commit, run: $run, $distro, $release, $arch,
        image_id: ($ami.image_id | str("ami-[0-9a-f]{8,17}"; "image_id")),
        used_bytes: ($manifest.root_used_bytes | int(1e12; "root_used_bytes")),
        packages: ($manifest.package_count | int(1e5; "package_count")),
        snapshot_bytes: ($ami.snapshot_bytes | opt(int(1e13; "snapshot_bytes"))),
        instance_type: ($smoke.instance_type | opt(str("[a-z0-9-]{1,20}\\.[a-z0-9-]{1,20}"; "instance_type"))),
        market: ($smoke.market | opt(str("spot|on-demand"; "market"))),
        boot: ($smoke.boots.first | boot),
        reboot: ($smoke.boots.second | boot)
      }' "${files[@]}" || {
    # 4: jq -e without output, i.e. the image did not pass
    if [[ $? == 4 ]]; then echo "$image: did not pass its smoke test, nothing to record" >&2
    else echo "::warning title=Metrics not recorded: $image::Its artifacts have unexpected content, see the log" >&2; fi
  }
done <<<"$images"
