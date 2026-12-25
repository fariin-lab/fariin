"""Offline checks for the iOS chat changes. No user data or device required.

Run from the repository root with python tools/check_chat_performance.py.
The range check is a Python model, not a Swift or UIKit timing measurement.
"""
import random
import sqlite3
import statistics
import time
from pathlib import Path


def window(frames, top, bottom):
    lo, hi = 0, len(frames)
    while lo < hi:
        mid = (lo + hi) // 2
        if frames[mid][1] < top:
            lo = mid + 1
        else:
            hi = mid
    first, hi = lo, len(frames)
    while lo < hi:
        mid = (lo + hi) // 2
        if frames[mid][0] <= bottom:
            lo = mid + 1
        else:
            hi = mid
    return range(first, lo)


def check_frames():
    rng = random.Random(715)
    tested = 0
    for size in (0, 1, 20, 1000, 30000):
        frames, y = [], 0
        for _ in range(size):
            h = rng.randrange(1, 400)
            frames.append((y, y + h))
            y += h
        counts = []
        for _ in range(500):
            top = rng.randrange(-1000, y + 1000)
            pad = rng.choice((0, 400, 800))
            first, last = top - pad, top + 800 + pad
            actual = window(frames, first, last)
            reference = [i for i, (a, b) in enumerate(frames) if a <= last and b >= first]
            assert list(actual) == reference
            counts.append(len(actual))
            tested += 1
    print("Matched full scans:", tested)
    print("30,000 rows, median candidate count after two binary searches:", statistics.median(counts))


def timed(fn):
    fn()
    samples = []
    for _ in range(31):
        start = time.perf_counter_ns()
        fn()
        samples.append((time.perf_counter_ns() - start) / 1e6)
    return round(statistics.median(samples), 4)


def check_database():
    db = sqlite3.connect(":memory:")
    print("SQLite", sqlite3.sqlite_version)
    swift = Path("Kulan/Repositories/LocalMessageDB.swift").read_text(encoding="utf-8")
    schema = swift.split('let schema = """', 1)[1].split('"""', 1)[0]
    db.executescript(schema)
    db.executemany("INSERT INTO meta VALUES (?,?)", (("other." + str(i), "a") for i in range(50000)))
    db.executemany("INSERT INTO meta VALUES (?,?)", (("pull." + str(i), "b") for i in range(100)))
    db.executemany("INSERT INTO meta VALUES (?,?)", [(x, "c") for x in
                   ("pull/", "pull.", "pull.!", "pull.😀", "pull.É", "Pull.", "a%_", "a%_9", "abc",
                    "restore.checked", "restore.checkee", "😀a", "😀a!", "😀b")])
    old = "SELECT key, value FROM meta WHERE substr(key, 1, ?) = ?"
    new = "SELECT key, value FROM meta WHERE key >= ? AND key < ?"
    assert old in swift and new in swift
    for p in ("pull.", "restore.checked", "a%_", "😀a", "missing.", "other.45"):
        end = p[:-1] + chr(ord(p[-1]) + 1)
        assert dict(db.execute(old, (len(p), p))) == dict(db.execute(new, (p, end)))
    for sql, args in [(old, (5, "pull.")), (new, ("pull.", "pull/"))]:
        print(db.execute("EXPLAIN QUERY PLAN " + sql, args).fetchone()[-1],
              "median ms", timed(lambda: list(db.execute(sql, args))))
    db.executemany("INSERT INTO messages (cid,id,created_at,body,expires_at) VALUES (?,?,?,?,?)",
                   ((str(i % 97), str(i), i, None if i % 11 == 0 else "{}",
                     i if i % 5 == 0 else None) for i in range(50000)))
    query = "SELECT cid, body FROM messages WHERE expires_at IS NOT NULL AND expires_at <= ?"
    assert query in swift
    for now in (-1, 0, 30, 3000, 50000):
        before = {r[0] for r in db.execute(query.replace("cid, body", "DISTINCT cid"), (now,))}
        after = {r[0] for r in db.execute(query, (now,))}
        assert before == after
    print("Metadata ranges: 6 matched. Expiry sets: 5 matched, including null bodies.")
    print(db.execute("EXPLAIN QUERY PLAN " + query, (3000,)).fetchone()[-1])
    db.close()


if __name__ == "__main__":
    check_frames()
    check_database()
