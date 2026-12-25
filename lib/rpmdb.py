# rpmdb.py <seconds since 1970>: makes the rpm and dnf databases independent of when the build ran. Run in the image, by its
# own Python and SQLite (lib/dnf.sh).
#
# rpm before 4.18 has no SOURCE_DATE_EPOCH for the install time. Every package's header has it twice: INSTALLTIME, and
# INSTALLTID, the transaction. Both are 32-bit numbers outside the signed part of the header. They get the given time, and then
# rpm itself writes a new database from the headers, with its indexes.
import os, sqlite3, struct, subprocess, sys

epoch, path, history = int(sys.argv[1]), "/var/lib/rpm/rpmdb.sqlite", "/var/lib/dnf/history.sqlite"
TAGS = {1008: "INSTALLTIME", 1128: "INSTALLTID"}


def rewrite(blob):
    b, (entries, size), found = bytearray(blob), struct.unpack_from(">II", blob, 0), set()
    assert len(b) == 8 + 16 * entries + size
    for i in range(entries):
        tag, kind, offset, count = struct.unpack_from(">IIiI", b, 8 + 16 * i)
        if tag in TAGS:
            assert (kind, count) == (4, 1) and offset >= 0, (tag, kind, count, offset)   # INT32
            struct.pack_into(">I", b, 8 + 16 * entries + offset, epoch)
            found.add(tag)
    assert found == set(TAGS), found
    return bytes(b)


def one_file(db):
    """No write-ahead log left: everything is in the database. Nor its mode: without the -shm file, which only root can make,
    a user's "rpm -q" would find no packages. rpm turns it on again when root uses the database."""
    c = sqlite3.connect(db)
    assert c.execute("PRAGMA integrity_check").fetchone() == ("ok",)
    assert c.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0] == 0
    assert c.execute("PRAGMA journal_mode = DELETE").fetchone() == ("delete",)
    c.close()
    for suffix in ("-wal", "-shm"):
        if os.path.exists(db + suffix):
            assert suffix == "-shm" or os.path.getsize(db + suffix) == 0
            os.unlink(db + suffix)


db = sqlite3.connect(path)
rows = db.execute("SELECT hnum, blob FROM Packages").fetchall()
db.executemany("UPDATE Packages SET blob = ? WHERE hnum = ?", [(rewrite(blob), n) for n, blob in rows])
db.commit()
db.close()
before = subprocess.run(["rpm", "-qa", "--qf", "%{NEVRA}\n"], check=True, capture_output=True).stdout
subprocess.run(["rpm", "--rebuilddb"], check=True)
subprocess.run(["rpmdb", "--verifydb"], check=True)
after = subprocess.run(["rpm", "-qa", "--qf", "%{NEVRA}\n"], check=True, capture_output=True).stdout
assert sorted(before.splitlines()) == sorted(after.splitlines()) and len(after.splitlines()) == len(rows)
one_file(path)
if os.path.exists(history):
    db = sqlite3.connect(history)
    db.execute("UPDATE trans SET dt_begin = ?, dt_end = ?, user_id = 0", (epoch, epoch))
    db.execute("DELETE FROM console_output")   # the build's messages, with names of temporary files
    db.commit()
    db.execute("VACUUM")
    db.close()
    one_file(history)
print(f"rpm database: {len(rows)} packages, installed at {epoch}")
