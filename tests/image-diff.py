#!/usr/bin/env python3
"""What differs between two images: the areas of the disk, and the files. tests/reproduce.sh runs it when two builds of the
same inputs differ.

Usage: image-diff.py <image.raw> <image.raw>       (as root: mounts both, read-only)
Exit:  0 no difference, 1 some
"""
import hashlib
import json
import os
import stat
import subprocess
import sys
import tempfile

SECTOR, BLOCK = 512, 4096
MAX = 50   # lines per list


def areas(f, size):
    """(name, start, end) of the disk's areas in bytes: the partitions, and all between them."""
    f.seek(SECTOR)
    if f.read(SECTOR)[:8] != b"EFI PART":
        return [("no partition table", 0, size)]
    used = []
    for number in range(1, 129):   # they start at sector 2, after the header
        entry = f.read(128)
        if any(entry[:16]):
            first, last = (int.from_bytes(entry[i:i + 8], "little") for i in (32, 40))
            name = entry[56:].decode("utf-16-le", "replace").rstrip("\0")
            used.append((f"partition {number} ({name})", first * SECTOR, (last + 1) * SECTOR))
    out, at = [("MBR", 0, SECTOR), ("partition table", SECTOR, 34 * SECTOR)], 34 * SECTOR
    for name, start, end in sorted(used, key=lambda u: u[1]):
        if start > at:
            out.append(("between partitions", at, start))
        out.append((name, start, end))
        at = end
    return out + [("backup partition table, with the space before it", at, size)]


def differing(a, b, start, end):
    """Offsets of the 4 KiB pieces that differ."""
    a.seek(start)
    b.seek(start)
    pieces = [(at, min(BLOCK, end - at)) for at in range(start, end, BLOCK)]
    return [at for at, length in pieces if a.read(length) != b.read(length)]


def describe(path):
    """Everything about a file that a build could make differ, by name."""
    s = os.lstat(path)
    d = {"type": stat.S_IFMT(s.st_mode), "mode": stat.S_IMODE(s.st_mode), "owner": (s.st_uid, s.st_gid), "links": s.st_nlink,
         "size": s.st_size, "inode": s.st_ino, "mtime": s.st_mtime_ns, "atime": s.st_atime_ns, "ctime": s.st_ctime_ns,
         "xattrs": {k: os.getxattr(path, k, follow_symlinks=False) for k in os.listxattr(path, follow_symlinks=False)}}
    if stat.S_ISLNK(s.st_mode):
        d["target"] = os.readlink(path)
    elif stat.S_ISREG(s.st_mode):
        with open(path, "rb") as f:
            d["content"] = hashlib.file_digest(f, "sha256").digest()
    return d


def tree(root):
    names = ["."]
    for directory, dirs, files in os.walk(root):
        names += [os.path.relpath(os.path.join(directory, n), root) for n in dirs + files]
    return {n: describe(os.path.join(root, n)) for n in names}


def mounted_tree(image, kind, start, end):
    """The files of a partition, or None if it can't be mounted."""
    options = f"ro,loop,offset={start},sizelimit={end - start}," + ("noload" if kind == "ext4" else "tz=UTC")
    with tempfile.TemporaryDirectory() as mount:
        if subprocess.run(["mount", "-t", kind, "-o", options, image, mount], stderr=subprocess.DEVNULL).returncode:
            return None
        try:
            return tree(mount)
        finally:
            subprocess.run(["umount", mount], check=True)


def file_lines(a, b):
    """A line per file that differs. The names are as JSON: an image's file names are data that this only prints."""
    lines = [f"only in the {which} image: {json.dumps(n)}"
             for which, x, y in (("first", a, b), ("second", b, a)) for n in sorted(x.keys() - y.keys())]
    moved = 0   # files of which only the place differs: the consequence of another difference
    for n in sorted(a.keys() & b.keys()):
        what = sorted(k for k in a[n].keys() | b[n].keys() if a[n].get(k) != b[n].get(k))
        if what == ["inode"]:
            moved += 1
        elif what:
            lines.append(f"{json.dumps(n)}: {', '.join(what)}")
    if len(lines) > MAX:
        lines[MAX:] = [f"and {len(lines) - MAX} more"]
    if moved:
        lines.append(f"{moved} files that only have another inode number")
    return lines or ["the files are the same: only their place or the filesystem's own data differ"]


def main():
    images = sys.argv[1:]
    sizes = [os.path.getsize(i) for i in images]
    if sizes[0] != sizes[1]:
        print(f"  the sizes differ: {sizes[0]} and {sizes[1]} bytes")
        return 1
    found = False
    with open(images[0], "rb") as a, open(images[1], "rb") as b:
        for name, start, end in areas(a, sizes[0]):
            blocks = differing(a, b, start, end)
            if not blocks:
                continue
            found = True
            print(f"  {json.dumps(name)}: {len(blocks)} of {-(-(end - start) // BLOCK)} blocks of 4 KiB differ, the first at byte {blocks[0]}")
            kind = {"partition 1 (ESP)": "vfat", "partition 2 (root)": "ext4"}.get(name)
            if kind:
                trees = [mounted_tree(i, kind, start, end) for i in images]
                for line in ["one of them can't be mounted"] if None in trees else file_lines(*trees):
                    print(f"    {line}")
    if not found:
        print("  the images are the same")
    return int(found)


if __name__ == "__main__":
    sys.exit(main())
