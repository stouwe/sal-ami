#!/bin/bash
# Did a package's script fail? dnf ends with status 0 then, so this looks for it in what dnf printed.
# Usage: lib/check-dnf-log.sh <output of dnf> <file with the lines that are allowed>
# Allowed lines are extended regular expressions for a whole line, one per line; # starts a comment.
# Prints the lines that aren't allowed, and exits 1 if there are any.
set -euo pipefail
export LC_ALL=C
LOG=${1:?usage: $0 <log> <allowed>}; ALLOWED=${2:?}
[[ -r $ALLOWED ]] || { echo "can't read $ALLOWED" >&2; exit 2; }
grep -q '^Running transaction$' "$LOG" || { echo "no transaction in $LOG" >&2; exit 2; }

# From the start of the transaction to the list of what it did. Not dnf's own progress lines, which have package names such as
# libgpg-error in them, but what a script printed right after one, on the same line.
found=$(sed -nE '/^Running transaction$/,/^(Installed|Upgraded|Downgraded|Removed|Complete!|Failed):?$/p' "$LOG" |
  sed -E 's/^ +(Preparing|Installing|Upgrading|Downgrading|Reinstalling|Obsoleting|Cleanup|Erasing|Removing|Running scriptlet|Verifying) *: .* [0-9]+\/[0-9]+ *//; /^(Failed:)?$/d' |
  grep -iE '\berrors?\b|fail|scriptlet|cannot|can.?t |unable|no such|denied|not found|not implemented|no space|traceback|dracut\[[EF]\]' |
  grep -vxEf <(sed 's/^#.*//; /^$/d' "$ALLOWED") | sort | uniq -c || true)
[[ -z $found ]] || { echo "$found"; exit 1; }
