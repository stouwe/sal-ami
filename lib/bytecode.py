# bytecode.py <seconds since 1970>: gives every .pyc file the header it has after a normal install. Run in the image, by its
# own Python (lib/finalize.sh).
#
# The packages compile their Python files when they are installed. With SOURCE_DATE_EPOCH set, Python then writes a hash of
# the source file in the header, and compares it at every import, for which it has to read the whole source file. Without it
# the header has the source's time and size, and one look at the inode is enough. That is what this writes. The code
# behind the header is the same in both, so nothing is compiled again.
#
# The time given is SOURCE_DATE_EPOCH. A later one of a source file is lowered to it here, as mke2fs would do afterwards.
import importlib.util, os, struct, sys

epoch, count = int(sys.argv[1]), 0
for directory, dirs, files in os.walk("/"):
    dirs[:] = [d for d in dirs if not os.path.ismount(os.path.join(directory, d))]
    for name in files:
        if not name.endswith(".pyc"):
            continue
        path = os.path.join(directory, name)
        source = importlib.util.source_from_cache(path)
        st = os.stat(source)
        with open(source, "rb") as f:
            content = f.read()
        with open(path, "r+b") as f:
            magic, flags, check = struct.unpack("<4sI8s", f.read(16))
            valid = {0: struct.pack("<II", int(st.st_mtime) & 0xffffffff, len(content) & 0xffffffff),
                     3: importlib.util.source_hash(content)}
            if magic != importlib.util.MAGIC_NUMBER or valid.get(flags) != check:
                sys.exit(f"{path} is not the bytecode of {source}")
            if st.st_mtime > epoch:
                os.utime(source, (st.st_atime, epoch))
            f.seek(0)
            f.write(struct.pack("<4sIII", magic, 0, min(int(st.st_mtime), epoch) & 0xffffffff, len(content) & 0xffffffff))
        count += 1
print(f"Python bytecode: {count} files with the time of their source")
