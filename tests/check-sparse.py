#!/usr/bin/env python3
"""Prove that uploading an image without its all-zero blocks changes nothing the system reads, and that nothing is left
in the space that nothing reads.

A block left out of the snapshot reads as random data on an encrypted volume (publish/publish.sh).
So every all-zero block must hold only bytes nothing reads before writing them: free space, or one
of the exemptions below. Run by tests/check-image.sh.
And the inverse: every byte that nothing reads must be zero. Otherwise it is a remnant, such as a file the build deleted,
which would be published with the image.

Usage: check-sparse.py <image.raw> [manifest.json]        (as root: attaches the root partition)
With a manifest that passes, records "sparse_proof": <image sha256> in it, without which publish.sh
uploads every block. Exit status: 0 proven; 3 blocks in use are all zeros, so the image can't be
uploaded sparse (it is otherwise fine); 4 there are remnants, whatever else is found; anything else: the check itself
failed.

Usage: check-sparse.py --scramble <image.raw> <copy.raw> [seed]
Writes a copy with random data in every block the upload omits: what an encrypted volume reads there.
tests/check-image.sh runs fsck on such a copy and tests/boot.sh boots one.
"""
import bisect
import contextlib
import hashlib
import json
import random
import re
import signal
import struct
import subprocess
import sys
import uuid

# What `coldsnap upload --omit-zero-blocks` skips: an all-zero block of the size StartSnapshot
# returns, which for the EBS direct APIs is always 512 KiB:
# https://docs.aws.amazon.com/ebs/latest/userguide/ebsapi-elements.html#ebsapi-blockindexes
BLOCK = 512 * 1024
SECTOR = 512
ESP_TYPE = uuid.UUID("c12a7328-f81f-11d2-ba4b-00a0c93ec93b")
MAX_REPORT = 20
UNPROVEN, REMNANTS = 3, 4   # exit status; an uncaught exception or sys.exit("...") gives 1


def run(*cmd):
    return subprocess.run(cmd, check=True, capture_output=True, text=True).stdout


def scan(image):
    """(indexes of all-zero blocks, image sha256, image size)"""
    zero, sha, size = [], hashlib.sha256(), 0
    with open(image, "rb") as f:
        while data := f.read(BLOCK):
            sha.update(data)
            if data.count(0) == len(data):
                zero.append(size // BLOCK)
            size += len(data)
    return zero, sha.hexdigest(), size


def scramble(image, copy, seed=None):
    seed = random.SystemRandom().randrange(2**32) if seed is None else int(seed)
    rng, count = random.Random(seed), 0
    with open(image, "rb") as src, open(copy, "wb") as dst:
        while data := src.read(BLOCK):
            if data.count(0) == len(data):
                data, count = rng.randbytes(len(data)), count + 1
            dst.write(data)
    print(f"random data in {count} omitted blocks of {copy} (reproduce with SCRAMBLE_SEED={seed})")
    return 0


def read(f, offset, length):
    f.seek(offset)
    data = f.read(length)
    if len(data) != length:
        sys.exit(f"short read at byte {offset}")
    return data


def gpt(f):
    """(partition table regions, partitions as (start byte, end byte, type GUID))"""
    regions = [("protective MBR", 0, SECTOR)]
    partitions = []
    lba = 1
    for copy in ("primary", "backup"):
        header = read(f, lba * SECTOR, 92)
        if header[:8] != b"EFI PART":
            sys.exit(f"no {copy} GPT header at sector {lba}")
        alternate, = struct.unpack_from("<Q", header, 32)
        entries_lba, count, size = struct.unpack_from("<QII", header, 72)
        regions.append((f"{copy} GPT header", lba * SECTOR, (lba + 1) * SECTOR))
        regions.append((f"{copy} GPT entries", entries_lba * SECTOR, entries_lba * SECTOR + count * size))
        if copy == "primary":
            entries = read(f, entries_lba * SECTOR, count * size)
            for i in range(count):
                entry = entries[i * size:(i + 1) * size]
                if any(entry[:16]):
                    first, last = struct.unpack_from("<QQ", entry, 32)
                    partitions.append((first * SECTOR, (last + 1) * SECTOR, uuid.UUID(bytes_le=entry[:16])))
        lba = alternate
    return regions, partitions


def fat16(f, start):
    """In-use regions of the FAT16 ESP: boot and reserved sectors, FATs, root directory, clusters."""
    bpb = read(f, start, SECTOR)
    sector, per_cluster, reserved, fats, root_entries, total16 = struct.unpack_from("<HBHBHH", bpb, 11)
    fat_sectors, = struct.unpack_from("<H", bpb, 22)
    total = total16 or struct.unpack_from("<I", bpb, 32)[0]
    root_sectors = (root_entries * 32 + sector - 1) // sector
    data = reserved + fats * fat_sectors + root_sectors
    clusters = (total - data) // per_cluster
    if bpb[510:512] != b"\x55\xaa" or not fat_sectors or not 4085 <= clusters < 65525:
        sys.exit("the ESP is not FAT16; teach tests/check-sparse.py its layout")
    regions, at = [], start
    for name, sectors in (("boot and reserved sectors", reserved), ("FAT tables", fats * fat_sectors),
                          ("root directory", root_sectors)):
        regions.append((f"ESP {name}", at, at + sectors * sector))
        at += sectors * sector
    table = struct.unpack(f"<{clusters + 2}H", read(f, start + reserved * sector, (clusters + 2) * 2))
    size = per_cluster * sector
    regions += [(f"ESP allocated cluster {n}", at + (n - 2) * size, at + (n - 1) * size)
                for n in range(2, clusters + 2) if table[n]]
    return regions


def ranges(text):
    """'1-3, 7' -> [(1, 4), (7, 8)]"""
    out = []
    for part in filter(None, (p.strip() for p in text.split(","))):
        first, _, last = part.partition("-")
        out.append((int(first), int(last or first) + 1))
    return out


def subtract(span, holes):
    """The parts of span = (a, b) outside the sorted, disjoint holes."""
    a, b = span
    for x, y in holes[max(bisect.bisect_right(holes, (a, b)) - 1, 0):]:
        if x >= b:
            break
        if y > a:
            if x > a:
                yield a, x
            a = y
    if a < b:
        yield a, b


def remnants(f, size, used):
    """The parts of the image outside the used ranges that hold a byte other than zero, as (start, end) of 4 KiB at most."""
    merged = []
    for a, b in sorted(used):
        if merged and a <= merged[-1][1]:
            merged[-1][1] = max(b, merged[-1][1])
        else:
            merged.append([a, b])
    found = []
    for a, b in subtract((0, size), [tuple(m) for m in merged]):
        for at in range(a, b, BLOCK):
            data = read(f, at, min(BLOCK, b - at))
            if data.count(0) != len(data):
                found += [(at + i, at + min(i + 4096, len(data))) for i in range(0, len(data), 4096) if any(data[i:i + 4096])]
    return found


@contextlib.contextmanager
def loop_device(image, start, end):
    """A read-only device for bytes [start, end) of the image, for dumpe2fs and debugfs."""
    device = run("losetup", "--find", "--show", "--read-only", "--offset", str(start),
                 "--sizelimit", str(end - start), image).strip()
    try:
        yield device
    finally:
        run("losetup", "--detach", device)


def journal_blocks(f, start, device, block_size, inode):
    """Filesystem block ranges of the journal that are never read before being written, or [].

    With a clean journal (s_start 0) jbd2 reads only the journal superblock at mount
    (jbd2_journal_recover() returns at once, fs/jbd2/recovery.c), and e2fsck likewise. After a later
    crash, recovery walks the log from s_start and stops at the first block that lacks the JBD2 magic
    number or the next expected transaction id (do_one_pass()), before interpreting anything else in
    it. A block never written since the snapshot holds random data, which matches both 32-bit values
    with a chance of 2^-64, with or without journal checksums. Fast commit blocks are replayed by
    different rules, so a journal with them isn't exempt. Nor is the first block, the journal superblock.
    """
    extents = [(int(first), int(last or first) + 1) for _, first, last in re.findall(
        r"^\s*(\d+)/\s*\1\s+\d+/\s*\d+\s+\d+\s*-\s*\d+\s+(\d+)\s*-\s*(\d+)",
        run("debugfs", "-R", f"dump_extents <{inode}>", device), re.M)]
    if not extents:
        return []
    superblock = read(f, start + extents[0][0] * block_size, 1024)
    magic, = struct.unpack_from(">I", superblock, 0)
    length, = struct.unpack_from(">I", superblock, 16)
    log_start, = struct.unpack_from(">I", superblock, 28)
    incompat, = struct.unpack_from(">I", superblock, 40)
    clean = magic == 0xC03B3998 and log_start == 0 and not incompat & 0x20   # FAST_COMMIT
    if not clean or length != sum(b - a for a, b in extents):
        return []
    first, last = extents[0]
    return sorted([(first + 1, last), *extents[1:]])


def ext4(f, start, device):
    """In-use regions of the root filesystem: every allocated block that something may read."""
    text = run("dumpe2fs", device)

    def field(name):
        match = re.search(rf"^{name}:\s+(.*)$", text, re.M)
        return match and match.group(1)

    block_size, blocks = int(field("Block size")), int(field("Block count"))
    per_group, inode_size = int(field("Inodes per group")), int(field("Inode size"))
    features = field("Filesystem features").split()
    if "needs_recovery" in features or "bigalloc" in features:
        sys.exit(f"unexpected ext4 features: {' '.join(features)}")

    free, unread, labels = [], [], []
    for number, flags, body in re.findall(
            r"^Group (\d+): \(Blocks \d+-\d+\)[^\[\n]*(?:\[(.*)\])?\n((?:  .*\n?)*)", text, re.M):
        free += ranges(re.search(r"^  Free blocks: (.*)$", body, re.M).group(1))
        for kind, first, last in re.findall(
                r"(superblock|Group descriptors|Reserved GDT blocks|Block bitmap|Inode bitmap) at (\d+)(?:-(\d+))?", body):
            labels.append((int(first), int(last or first) + 1, f"{kind.lower()} of group {number}"))
        first, last = map(int, re.search(r"^  Inode table at (\d+)-(\d+)", body, re.M).groups())
        labels.append((first, last + 1, f"inode table of group {number}"))
        # Inode table blocks past the last used inode, in a table not marked zeroed: e2fsck skips
        # them, and the first boot's lazy init zeroes them and then marks the table (the guest checks
        # require that by the second boot). Until it has, a lookup by inode number (a stale file
        # handle) can still read one and log an ext4 error; normal path lookups don't reach them.
        unused = re.search(r"(\d+) unused inodes", body)
        if unused and "ITABLE_ZEROED" not in (flags or "") and {"metadata_csum", "uninit_bg"} & set(features):
            used = per_group - int(unused.group(1))
            watermark = first + -(-used * inode_size // block_size)
            if watermark <= last:
                unread.append((watermark, last + 1))
    if not labels:
        sys.exit("could not parse dumpe2fs output")

    inode = field("Journal inode")
    journal = journal_blocks(f, start, device, block_size, int(inode)) if inode else []
    labels += [(a, b, "journal (not clean, or not understood)") for a, b in journal]
    exempt = sorted(unread + journal)
    free.sort()
    used = [part for span in subtract((0, blocks), free) for part in subtract(span, exempt)]

    def label(block):
        return next((name for a, b, name in labels if a <= block < b), None)

    return [(a, b, block_size, label) for a, b in used]


def owner(block, device):
    """Path of the file or directory that has this filesystem block, if debugfs finds one."""
    inode = run("debugfs", "-R", f"icheck {block}", device).split()[-1]
    if not inode.isdigit():
        return "allocated block"
    path = run("debugfs", "-R", f"ncheck {inode}", device).split("\n")[1:2]
    return f"data of inode {inode} ({path[0].split(None, 1)[1] if path and path[0] else 'no path'})"


def main():
    image = sys.argv[1]
    manifest_path = sys.argv[2] if len(sys.argv) > 2 else None
    manifest = None
    if manifest_path:
        with open(manifest_path, encoding="utf-8") as f:
            manifest = json.load(f)
        if manifest.pop("sparse_proof", None):   # never leave a proof behind a failing run
            with open(manifest_path, "w", encoding="utf-8") as f:
                json.dump(manifest, f, indent=2)

    zero, sha, size = scan(image)
    zero_set = set(zero)

    def hits(a, b):
        """All-zero blocks overlapping bytes [a, b)."""
        return [i for i in range(a // BLOCK, (b - 1) // BLOCK + 1) if i in zero_set]

    found = {}   # block index -> what is in use there (the first thing found)
    used = []    # everything in use, as (start, end)
    with open(image, "rb") as f:
        regions, partitions = gpt(f)
        for start, end, kind in partitions:
            if kind == ESP_TYPE:
                regions += fat16(f, start)
            elif read(f, start + 1080, 2) == b"\x53\xef":
                with loop_device(image, start, end) as device:
                    for a, b, block_size, label in ext4(f, start, device):
                        used.append((start + a * block_size, start + b * block_size))
                        for i in hits(start + a * block_size, start + b * block_size):
                            if i not in found:
                                block = max(a, (i * BLOCK - start) // block_size)
                                found[i] = f"ext4 {label(block) or owner(block, device)}, filesystem block {block}"
            else:
                regions.append((f"unknown partition of type {kind}", start, end))
        for name, a, b in regions:
            used.append((a, b))
            for i in hits(a, b):
                found.setdefault(i, name)
        left = remnants(f, size, used)

    for i in sorted(found)[:MAX_REPORT]:
        print(f"  zero block {i} (image bytes {i * BLOCK}-{min((i + 1) * BLOCK, size) - 1}): {found[i]}")
    if found:
        print(f"{len(found)} of {len(zero)} all-zero blocks are in use")
    if left:
        print(f"{len(left)} pieces of unused space are not zero: {', '.join(f'{a}-{b - 1}' for a, b in left[:MAX_REPORT])}")
        return REMNANTS
    if found:
        return UNPROVEN
    if manifest is not None:
        if manifest.get("image_sha256") != sha:
            print("the image does not match the manifest's image_sha256")
            return 1
        manifest["sparse_proof"] = sha
        with open(manifest_path, "w", encoding="utf-8") as f:
            json.dump(manifest, f, indent=2)
    print(f"all {len(zero)} all-zero blocks of {-(-size // BLOCK)} are unused, and all unused space is zero")
    return 0


if __name__ == "__main__":
    if sys.argv[1] == "--scramble":
        sys.exit(scramble(*sys.argv[2:]))
    signal.signal(signal.SIGTERM, lambda *_: sys.exit("terminated"))   # detach the loop device
    sys.exit(main())
