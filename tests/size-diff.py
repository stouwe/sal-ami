#!/usr/bin/env python3
"""Markdown size diff of two builds. Usage: tests/size-diff.py <baseline-dir> <new-dir>

Each directory holds build.sh's manifest.json and packages.tsv. The baseline may be a downloaded
artifact, so both are treated as untrusted: only validated numbers, package names and versions are printed.
"""
import json
import re
import sys

MAX_ROWS = 25
# Debian's own character sets; none of these can break out of a markdown code span or table cell.
NAME = re.compile(r"[a-z0-9][a-z0-9+.-]{0,127}")
VERSION = re.compile(r"[A-Za-z0-9.+:~-]{1,128}")
SIZE = re.compile(r"[0-9]{0,12}")   # empty: the package declares no Installed-Size


def load(directory):
    with open(f"{directory}/manifest.json", encoding="utf-8") as f:
        manifest = json.load(f)
    numbers = []
    for key in ("root_used_bytes", "package_count"):
        value = manifest.get(key) if isinstance(manifest, dict) else None
        if type(value) is not int or not 0 <= value < 10**15:
            raise ValueError(f"manifest.json: {key} is missing or not a plausible integer")
        numbers.append(value)
    packages, invalid = {}, 0
    with open(f"{directory}/packages.tsv", encoding="utf-8", errors="replace") as f:
        for line in f:
            fields = line.rstrip("\n").split("\t")
            if len(fields) == 3 and SIZE.fullmatch(fields[0]) and NAME.fullmatch(fields[1]) \
                    and VERSION.fullmatch(fields[2]):
                packages[fields[1]] = (int(fields[0] or 0), fields[2])
            else:
                invalid += 1
    return numbers[0], numbers[1], packages, invalid


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    try:
        old_used, old_count, old, old_invalid = load(sys.argv[1])
        new_used, new_count, new, new_invalid = load(sys.argv[2])
    except (OSError, ValueError, RecursionError) as e:
        sys.exit(f"size-diff: {e}")

    mib = 1024 * 1024
    print("| | main | this build | delta |")
    print("|---|---:|---:|---:|")
    print(f"| root used (MiB) | {old_used / mib:.1f} | {new_used / mib:.1f} | {(new_used - old_used) / mib:+.1f} |")
    print(f"| packages | {old_count} | {new_count} | {new_count - old_count:+d} |")
    print()

    rows, version_only = [], 0
    for name in old.keys() | new.keys():
        before, after = old.get(name), new.get(name)
        delta = (after[0] if after else 0) - (before[0] if before else 0)
        if before is None:
            change, version = "added", f"`{after[1]}`"
        elif after is None:
            change, version = "removed", f"`{before[1]}`"
        elif delta:
            change = "changed"
            version = f"`{after[1]}`" if before[1] == after[1] else f"`{before[1]}` → `{after[1]}`"
        else:
            version_only += before[1] != after[1]
            continue
        rows.append((-abs(delta), name, change, delta, version))

    if rows:
        print("| package | change | installed KiB delta | version |")
        print("|---|---|---:|---|")
        for _, name, change, delta, version in sorted(rows)[:MAX_ROWS]:
            print(f"| `{name}` | {change} | {delta:+d} | {version} |")
        print()
        if len(rows) > MAX_ROWS:
            print(f"{len(rows) - MAX_ROWS} more package(s) with smaller deltas not shown.")
    else:
        print("No packages added, removed or changed in installed size.")
    if version_only:
        print(f"{version_only} package(s) changed version without a size change.")
    for label, invalid in (("main's", old_invalid), ("this build's", new_invalid)):
        if invalid:
            print(f"Warning: ignored {invalid} invalid line(s) in {label} packages.tsv.")


if __name__ == "__main__":
    main()
