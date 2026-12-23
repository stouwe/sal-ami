#!/bin/bash
# Check that no kept kernel module needs one that isn't there (as a file or built in). modules.dep can't
# show this: depmod writes it after dpkg's excludes applied, and leaves a missing dependency out.
# Prints "<module> needs <missing...>" for each problem and exits non-zero if there are any.
# Usage: tests/module-deps.sh <modules dir, e.g. /lib/modules/$(uname -r)> <allowlist>
# <allowlist>: lines "<module name> <reason>", '#' starts a comment (distros/ubuntu/kernel-modules-dangling)
set -euo pipefail
export LC_ALL=C
DIR=${1:?usage: $0 <modules dir> <allowlist>}; ALLOW=${2:?}
[[ -f "$DIR/modules.builtin" && -r "$ALLOW" ]] || { echo "no modules.builtin in $DIR, or no $ALLOW" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

find "$DIR/" -name '*.ko*' -type f -print0 > "$TMP/files"
[[ -s "$TMP/files" ]] || { echo "no modules in $DIR" >&2; exit 2; }
# One line per module each, in the same order; module names use _, file names often -.
xargs -0 modinfo -F name    < "$TMP/files" | tr - _ > "$TMP/names"
xargs -0 modinfo -F depends < "$TMP/files" | tr - _ > "$TMP/depends"
[[ $(wc -l < "$TMP/names") == $(wc -l < "$TMP/depends") ]] || { echo "modinfo output doesn't line up" >&2; exit 2; }
sed 's|.*/||; s|\.ko.*||' "$DIR/modules.builtin" | tr - _ > "$TMP/builtin"
sed 's/#.*//' "$ALLOW" | awk 'NF {print $1}' | tr - _ > "$TMP/allow"

paste "$TMP/names" "$TMP/depends" | awk -F'\t' -v tmp="$TMP" '
  BEGIN {
    while ((getline m < (tmp "/names")) > 0) have[m]
    while ((getline m < (tmp "/builtin")) > 0) have[m]
    while ((getline m < (tmp "/allow")) > 0) allow[m]
  }
  {
    n = split($2, dep, ","); missing = ""
    for (i = 1; i <= n; i++) if (dep[i] != "" && !(dep[i] in have)) missing = missing " " dep[i]
    if (missing != "" && !($1 in allow)) { print $1 " needs" missing; bad = 1 }
  }
  END { exit bad }'
