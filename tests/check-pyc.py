#!/usr/bin/env python3
"""Is every .pyc file below a root directory what a normal install makes: with the time and size of its source file in it,
and are those the source's? Otherwise Python reads the source at each start, or compiles it again (lib/bytecode.py).

Usage: tests/check-pyc.py <root directory> [<file with exceptions>]
The file has shell patterns for the paths of files that may be without a source, one per line; * matches no slash, # starts a comment.
Prints the files that aren't, or how many were checked. Exits 1 if any isn't."""
import fnmatch, os, re, struct, sys

root, count, bad = sys.argv[1], 0, []
allowed = []
if len(sys.argv) > 2:
    with open(sys.argv[2], encoding="utf-8") as f:
        allowed = [line.strip() for line in f if line.strip() and not line.startswith("#")]


def matches(path, pattern):
    names, patterns = path.split("/"), pattern.split("/")
    return len(names) == len(patterns) and all(map(fnmatch.fnmatchcase, names, patterns))


def in_root(path):
    """The file a symlink stands for. An absolute one is relative to the root, not to this host's."""
    for _ in range(40):
        if not os.path.islink(path):
            break
        target = os.readlink(path)
        path = f"{root}{target}" if target.startswith("/") else os.path.join(os.path.dirname(path), target)
    return path


def problem(path):
    m = re.fullmatch(r"(.*)/__pycache__/([^/]+?)\.[^./]+(\.opt-[^./]+)?\.pyc", path)
    if not m:
        return "not in a __pycache__ directory"
    path = in_root(path)
    if not os.path.exists(path):
        return "is a link to nothing"
    with open(path, "rb") as f:
        header = f.read(16)
    if len(header) < 16:
        return "cut off"
    flags, mtime, size = struct.unpack("<4xIII", header)
    if flags:
        return f"has a hash of its source, not the time (flags {flags})"
    try:
        st = os.stat(in_root(f"{m[1]}/{m[2]}.py"))
    except FileNotFoundError:
        return "has no source"
    if (mtime, size) != (int(st.st_mtime) & 0xffffffff, st.st_size & 0xffffffff):
        return f"is of a source with time {mtime} and size {size}, not {int(st.st_mtime)} and {st.st_size}"


for directory, _, files in os.walk(root):
    for name in files:
        if name.endswith(".pyc"):
            count += 1
            path = os.path.join(directory, name)
            if any(matches(path[len(root.rstrip("/")):], p) for p in allowed):
                continue
            if what := problem(path):
                bad.append(f"{path[len(root.rstrip('/')):]} {what}")
if bad:
    print(f"{len(bad)} of {count} files:", *sorted(bad)[:3], sep="\n")
    sys.exit(1)
print(f"{count} files")
