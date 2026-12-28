"""Counts what the folders on the pools take, three levels deep, for the disks' pop-up. Once a week: it asks for
the size of every file, though it reads none. Root may only look here (CAP_DAC_READ_SEARCH), not change anything.

  space.py <settings.json>

A file with several names counts once, for the library rather than for `last` (the torrents). Snapshots (`skip`)
are left out: they show the same files again. What only they still hold is the difference to what the disk says.
"""

import collections
import json
import os
import re
import sys
import time

FRESH = 6 * 86400
MOST = (40, 60, 600)  # entries per folder, by level: the rest is one sum


def mounts(path, table="/proc/self/mountinfo"):
    """Where something else is mounted below path, or the same again (Docker's overlays)."""
    below = path.rstrip("/") + "/"
    with open(table) as f:
        all_ = (re.sub(r"\\(\d{3})", lambda m: chr(int(m[1], 8)), line.split()[4]) for line in f)
        return {m for m in all_ if m.startswith(below) and m != path}


def count(root, skip=(), last=()):
    """{(name, name, name): bytes on disk}, and how many files it saw."""
    sizes, seen, files = collections.Counter(), set(), 0
    now, later = [(root, ())], []
    while now or later:
        if not now:
            now, later = later, []
        path, key = now.pop()
        try:
            with os.scandir(path) as d:
                entries = list(d)
        except OSError:
            continue  # gone meanwhile
        for e in entries:
            k = (*key, e.name)[:3]
            if e.is_dir(follow_symlinks=False):
                if e.path not in skip:
                    (later if e.path in last else now).append((e.path, k))
                continue
            try:
                st = e.stat(follow_symlinks=False)
            except OSError:
                continue
            files += 1
            if st.st_nlink > 1:
                if (st.st_dev, st.st_ino) in seen:
                    continue
                seen.add((st.st_dev, st.st_ino))
            sizes[k] += st.st_blocks * 512
    return sizes, files


def tree(sizes, level=0):
    """[[name, bytes, [[name, bytes, …], …]], …], biggest first; the many small ones as ["", bytes, how many]."""
    by = {}
    for key, size in sizes.items():
        if len(key) > level and size:
            by.setdefault(key[level], {})[key] = size
    out = sorted(([name.encode(errors="replace").decode(), sum(part.values()), tree(part, level + 1) if level < 2 else []] for name, part in by.items()),
                 key=lambda x: -x[1])
    rest = out[MOST[level]:]
    return out[:MOST[level]] + ([["", sum(x[1] for x in rest), len(rest)]] if rest else [])


def main():
    with open(sys.argv[1]) as f:
        cfg = json.load(f)
    out = cfg["space"]["file"]
    if os.path.exists(out) and time.time() - os.path.getmtime(out) < FRESH:
        return
    done = {}
    for disk in cfg["disks"]:
        path = disk["path"]
        if not os.path.ismount(path):
            continue  # it would count the disk underneath
        began = time.time()
        sizes, files = count(path, {*cfg["space"]["skip"], *mounts(path)}, cfg["space"]["last"])
        done[disk["name"]] = {"at": int(began), "folders": tree(sizes)}
        print(f"{path}: {files} files in {time.time() - began:.0f} s", flush=True)
    with open(out + ".new", "w") as f:
        json.dump(done, f, separators=(",", ":"))
    os.replace(out + ".new", out)


if __name__ == "__main__":
    main()
