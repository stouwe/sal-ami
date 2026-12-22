#!/bin/bash
# Fixture tests for tests/size-diff.py. Usage: tests/size-diff-test.sh
# shellcheck disable=SC2016  # the expected strings are literal markdown
set -euo pipefail

DIFF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/size-diff.py"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0

# fixture <dir> <used MiB> <package count>; packages.tsv from stdin, with | for tab
fixture() {
  mkdir -p "$TMP/$1"
  printf '{"root_used_bytes": %d, "package_count": %d}\n' $(($2 * 1048576)) "$3" >"$TMP/$1/manifest.json"
  tr '|' '\t' >"$TMP/$1/packages.tsv"
}
diff_of() { python3 -I "$DIFF" "$TMP/$1" "$TMP/$2" 2>&1; }
# has/lacks <name> <fixed string>: checked against $out
has()   { if grep -qF -- "$2" <<<"$out"; then echo "PASS $1"; else echo "FAIL $1: missing '$2'"; FAILS=$((FAILS + 1)); fi; }
lacks() { if grep -qF -- "$2" <<<"$out"; then echo "FAIL $1: has '$2'"; FAILS=$((FAILS + 1)); else echo "PASS $1"; fi; }

fixture base 500 4 <<'EOT'
900|grown|1.0
300|gone|2.0
50|rebuilt|1.0
|no-size|1
EOT
fixture new 510 4 <<'EOT'
1500|grown|1.1
700|fresh|3.0
50|rebuilt|1.0ubuntu1
|no-size|1
EOT
out=$(diff_of base new)
has used-delta '| root used (MiB) | 500.0 | 510.0 | +10.0 |'
has count '| packages | 4 | 4 | +0 |'
has added '| `fresh` | added | +700 | `3.0` |'
has removed '| `gone` | removed | -300 | `2.0` |'
has changed '| `grown` | changed | +600 | `1.0` → `1.1` |'
has version-only '1 package(s) changed version without a size change.'
lacks empty-size-ok 'invalid line'
order=$(grep -oE '^\| `[a-z-]+`' <<<"$out" | tr -d '|` ' | xargs)
out=$order; has largest-delta-first 'fresh grown gone'

out=$(diff_of base base)
has identical 'No packages added, removed or changed in installed size.'
has identical-delta '| +0.0 |'
lacks identical-no-version-note 'without a size change'

mkdir "$TMP/empty"
if out=$(diff_of empty new); then rc=0; else rc=$?; fi
out="rc=$rc $out"
has missing-baseline-fails 'rc=1 size-diff:'
has missing-baseline-says-why 'manifest.json'

fixture hostile 500 2 <<'EOT'
10|<img src=x>`|@someone [x](http://e)|1.0
10|ok-name|1.0`|
10|$(id)|1
10|fine|1
EOT
out=$(diff_of base hostile)
has hostile-reported "ignored 3 invalid line(s) in this build's packages.tsv"
has hostile-rest-kept '| `fine` | added | +10 | `1` |'
for s in '<img' '@someone' 'http://' '$(id)'; do lacks "hostile-not-printed $s" "$s"; done

if [[ $FAILS -ne 0 ]]; then echo "SIZE DIFF TESTS FAILED: $FAILS"; exit 1; fi
echo "SIZE DIFF TESTS PASSED"
