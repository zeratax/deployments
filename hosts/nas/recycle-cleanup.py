"""nas-recycle-cleanup: purge the Samba recycle bins by ctime. The policy is in recycle.nix.

    python3 -I recycle-cleanup.py <settings.json>      (run as nas-recycle-cleanup.service)

settings.json: {"days": 30, "notBefore": <unix time>, "bins": ["/volume1/Archive/#recycle", ...]}
$STATE_DIRECTORY holds `epoch` (its mtime is the first run, where the grace period starts) and
`last-run` (the time of the latest run, to notice a clock that went backwards).

Every operation below a bin is relative to an open directory fd and never follows a symlink
(openat/unlinkat/unlinkat(AT_REMOVEDIR) semantics), so a path swapped for a symlink while the run
is under way cannot redirect a delete out of the bin.
"""

from __future__ import annotations

import errno
import json
import os
import re
import stat
import sys
import time

DAY = 86400
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def log(msg: str) -> None:
    print(msg, flush=True)


def when(t: float) -> str:
    return time.strftime("%Y-%m-%d %H:%M %Z", time.localtime(t))


def mib(n: int) -> str:
    return f"{n / 2**20:.1f} MiB"


def days_old(st: os.stat_result, now: float) -> int:
    """Whole days since the last status change, rounded down, as find(1)'s -ctime counts."""
    return int((now - st.st_ctime) // DAY)


class Tally:
    def __init__(self) -> None:
        self.files = self.file_bytes = 0  # purged (grace period: would be)
        self.dirs = 0  # empty directories removed (grace period: would be)
        self.kept = self.kept_bytes = 0
        self.held = 0  # directories changed within the retention, not entered
        self.foreign = 0  # nested subvolumes and mount points, never entered or removed
        self.errors = 0


def mount_points() -> list[str]:
    """Every mount point of this mount namespace, with mountinfo's \\ooo escapes undone."""
    with open("/proc/self/mountinfo", encoding="utf-8", errors="surrogateescape") as f:
        fields = [line.split()[4] for line in f if line.strip()]
    return [re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), p) for p in fields]


def open_dir(path: str) -> int:
    """Open an absolute directory path, refusing a symlink in ANY component of it."""
    fd = os.open("/", DIR_FLAGS)
    try:
        for part in path.strip("/").split("/"):
            nfd = os.open(part, DIR_FLAGS, dir_fd=fd)
            os.close(fd)
            fd = nfd
    except BaseException:
        os.close(fd)
        raise
    return fd


def problem(t: Tally, path: str, exc: OSError) -> None:
    t.errors += 1
    log(f"{path}: {exc.strerror or exc}")


def walk(fd: int, where: str, dev: int, now: float, days: int, dry: bool, t: Tally) -> bool:
    """Purge what is due below the directory `fd`. True if it is (grace period: would be) empty.

    A file or symlink goes once its ctime is over `days` days old (a symlink itself, never what it
    points to). A directory is only entered once its own ctime is that old: rename(2) stamps the
    ctime of what it moves, so a whole tree moved in by hand (`mv tree '#recycle/x'`) is new at its
    top while the files inside keep their old ctimes, and a folder that Samba still moves deletes
    into (keeptree) keeps changing. Both wait until they have been quiet for the whole retention:
    keeping a file too long is fine, purging it early is not. An old directory that ends up empty
    is removed right away. There is one race left, measured in microseconds: vfs_recycle checks
    that the target directory exists, then renames the file into it, and if this rmdir lands in
    between, Samba deletes that file for good. It needs a directory that nobody touched for 30
    days and a delete into exactly it at exactly that moment."""
    remaining = 0
    try:
        names = os.listdir(fd)
    except OSError as exc:
        problem(t, where, exc)
        return False
    for name in names:
        path = f"{where}/{name}"
        try:
            st = os.stat(name, dir_fd=fd, follow_symlinks=False)
        except FileNotFoundError:
            continue
        except OSError as exc:
            problem(t, path, exc)
            remaining += 1
            continue
        if st.st_dev != dev:  # a nested subvolume or a mount point: not this bin's
            t.foreign += 1
            remaining += 1
            continue
        if stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode):
            if days_old(st, now) <= days:
                t.kept += 1
                t.kept_bytes += st.st_size
                remaining += 1
                continue
            if not dry:
                try:
                    os.unlink(name, dir_fd=fd)
                except FileNotFoundError:
                    continue
                except OSError as exc:
                    problem(t, path, exc)
                    remaining += 1
                    continue
            t.files += 1
            t.file_bytes += st.st_size
        elif stat.S_ISDIR(st.st_mode):
            if days_old(st, now) <= days:
                t.held += 1
                remaining += 1
                continue
            try:
                sub = os.open(name, DIR_FLAGS, dir_fd=fd)
            except OSError as exc:
                problem(t, path, exc)
                remaining += 1
                continue
            try:
                sst = os.fstat(sub)
                if (sst.st_dev, sst.st_ino) != (st.st_dev, st.st_ino):
                    remaining += 1  # replaced since the stat: the next run sees what it is
                    continue
                empty = walk(sub, path, dev, now, days, dry, t)
            finally:
                os.close(sub)
            if not empty:
                remaining += 1
                continue
            if not dry:
                try:
                    os.rmdir(name, dir_fd=fd)
                except FileNotFoundError:
                    continue
                except OSError as exc:
                    if exc.errno not in (errno.ENOTEMPTY, errno.EEXIST):  # else: just refilled
                        problem(t, path, exc)
                    remaining += 1
                    continue
            t.dirs += 1
        else:
            remaining += 1  # fifos, sockets, devices: nothing a recycle bin produces
    return remaining == 0


def clean_bin(path: str, now: float, days: int, dry: bool, mounts: list[str]) -> bool:
    """One bin; False if it was refused or had errors."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        log(f"{path}: none")
        return True
    except OSError as exc:
        log(f"{path}: {exc.strerror}, left alone")
        return False
    why = None
    if stat.S_ISLNK(st.st_mode):
        why = "is a symlink"
    elif not stat.S_ISDIR(st.st_mode):
        why = "is not a directory"
    elif os.path.realpath(path) != path:
        why = "is reached through a symlink"
    else:
        below = [m for m in mounts if m.startswith(path + "/")]
        if below:
            why = f"has a filesystem mounted below it ({below[0]})"
    fd = -1
    if why is None:
        try:
            fd = open_dir(path)
        except OSError as exc:
            why = f"cannot be opened without following a symlink ({exc.strerror})"
    if why is None:
        fst = os.fstat(fd)
        if (fst.st_dev, fst.st_ino) != (st.st_dev, st.st_ino):
            why = "changed while it was being opened"
    if why is not None:
        if fd >= 0:
            os.close(fd)
        log(f"{path}: {why}, left alone")
        return False

    t = Tally()
    try:
        walk(fd, path, st.st_dev, now, days, dry, t)
    finally:
        os.close(fd)
    kept = f"{t.kept} files kept ({mib(t.kept_bytes)})"
    held = f", {t.held} directories held back (changed within {days} days)" if t.held else ""
    foreign = f", {t.foreign} nested subvolumes or mounts not entered" if t.foreign else ""
    errors = f", {t.errors} errors" if t.errors else ""
    if dry:
        done = f"grace period, would purge {t.files} files ({mib(t.file_bytes)}) and {t.dirs} empty directories"
    else:
        done = f"{t.files} files purged ({mib(t.file_bytes)}), {t.dirs} empty directories removed"
    log(f"{path}: {done}; {kept}{held}{foreign}{errors}")
    return t.errors == 0


def read_time(path: str) -> float | None:
    try:
        with open(path) as f:
            return float(f.read().strip())
    except (OSError, ValueError):
        return None


def write_time(path: str, t: float) -> None:
    with open(path + ".tmp", "w") as f:
        f.write(f"{t}\n")
    os.replace(path + ".tmp", path)


def main(argv: list[str]) -> int:
    with open(argv[1]) as f:
        settings = json.load(f)
    days, floor, bins = int(settings["days"]), int(settings["notBefore"]), list(settings["bins"])
    state = os.environ["STATE_DIRECTORY"]
    now = time.time()

    # Clock sanity (the unit also requires timesyncd's "synchronized" flag): a clock before the
    # date this config was written is wrong, so neither start a grace period nor purge; a clock
    # behind the last run went backwards since, so skip this run.
    if now < floor:
        log(f"the clock says {when(now)}, before {when(floor)} (nas.recycle.notBefore): nothing is done")
        return 1
    last_file = os.path.join(state, "last-run")
    last = read_time(last_file)
    if last is not None and now < last:
        log(f"the clock says {when(now)}, behind the last run at {when(last)}: skipped")
        return 0

    epoch = os.path.join(state, "epoch")
    if not os.path.exists(epoch):
        open(epoch, "x").close()
        log(f"first run: the grace period starts now ({when(now)})")
    first = os.stat(epoch).st_mtime
    dry = int((now - first) // DAY) <= days
    if dry:
        log(f"grace period since {when(first)}: nothing is purged before {when(first + (days + 1) * DAY)}")

    mounts = mount_points()
    ok = True
    for path in bins:
        ok = clean_bin(path, now, days, dry, mounts) and ok
    write_time(last_file, now)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
