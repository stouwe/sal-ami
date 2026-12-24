#!/bin/bash
# What publish/promote.sh hands to publish/release.py, with a fake `aws` and `git`. Usage: tests/promote-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILS=0
mkdir -p "$TMP/bin" "$TMP/publish"
cp "$ROOT/publish/promote.sh" "$TMP/publish/"   # a copy, so it doesn't touch out/
export TMP

# check <name> <want> <got>
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS $1"; else
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; cat "$TMP/log"; FAILS=$((FAILS + 1)); fi
}

SHA=$(printf 'ab%.0s' {1..32})
export NAME=sal-ami-d-r-amd64-20260102-030405-${SHA:0:12} SHA
# describe-images of one AMI answers the fields in the order the query asks for them.
cat >"$TMP/bin/aws" <<'FAKE'
#!/bin/bash
declare -A tag=([distro]=d [release]=r [arch]=amd64 [git-ref]=refs/heads/main [status]=candidate [smoke-test]=passed
  [source-commit]=c0ffee [image-sha256]=$SHA)
case "$1 $2 $*" in
  "ec2 describe-images "*"--image-ids ami-0123456789abcdef0"*)
    fields=${*: -1}; fields=${fields#"Images[0].["}
    while IFS= read -r f; do
      case "$f" in
        State) echo available ;; Name) echo "$NAME" ;;
        Tags*) f=${f#*sal-ami:}; echo "${tag[${f%%\'*}]}" ;;
      esac
    done < <(sed 's/|\[0\]//g; s/\]$//; s/,/\n/g' <<<"$fields") | paste -s ;;
  "ec2 describe-images "*) echo "[\"ami-0123456789abcdef0\", \"$NAME\"]" ;;
  "ec2 create-tags "* | "ssm put-parameter "*) touch "$TMP/put" ;;
  "ssm get-parameter "*) [[ -e "$TMP/put" ]] && echo ami-0123456789abcdef0 ;;
  *) echo "unexpected: aws $*" >&2; exit 1 ;;
esac
FAKE
cat >"$TMP/bin/git" <<'FAKE'
#!/bin/bash
printf '%s\trefs/heads/main\n' "$HEAD"
FAKE
chmod +x "$TMP/bin/aws" "$TMP/bin/git"
promote() {
  rm -rf "$TMP/put" "$TMP/out"
  PATH="$TMP/bin:$PATH" AWS_REGION=x AMI_ID=ami-0123456789abcdef0 GITHUB_SHA=c0ffee GITHUB_ACTIONS=true HEAD=$1 \
    "$TMP/publish/promote.sh" d r amd64 >"$TMP/log" 2>&1 || echo "exit status $?"
}

promote c0ffee
check "promoted: the annotation has the AMI, its name and the sha256 of its tags" \
  "::notice title=Promoted d r amd64::ami-0123456789abcdef0 $NAME sha256 $SHA" "$(grep '^::' "$TMP/log")"
check "promoted: promote.json" "promoted $SHA" "$(jq -r '"\(.status) \(.image_sha256)"' "$TMP/out/d-r-amd64/promote.json")"
promote f00
check "main moved on: another annotation" "::warning title=Not promoted: d r amd64" "$(grep -o '^::.*amd64' "$TMP/log")"

[[ $FAILS == 0 ]] || { echo "$FAILS test(s) failed"; exit 1; }
