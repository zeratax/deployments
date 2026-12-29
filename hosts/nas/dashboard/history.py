"""What the tiles showed over time, for their pop-ups: the NAS once a minute, each service once in five, the
disks once an hour. Written in one go every five minutes; what was not recorded is a gap, never a guess.
"""

import sqlite3
import threading

MINUTE, FIVE, HOUR, DAY = 60, 300, 3600, 86400
RANGES = {"1h": (HOUR, MINUTE), "24h": (DAY, FIVE), "7d": (7 * DAY, 1800), "30d": (30 * DAY, 7200)}  # length, step
VALUES = ("cpu", "ram", "rx", "tx", "watts", "charge", "battery")


class Mean:
    """Averages of what comes in at odd moments, each weighted with the time it stands for."""

    def __init__(self):
        self.sums = {}

    def add(self, key, value, seconds):
        if value is not None:
            s = self.sums.setdefault(key, [0.0, 0.0])
            s[0] += value * seconds
            s[1] += seconds

    def take(self):
        out = {k: v / t for k, (v, t) in self.sums.items() if t}
        self.sums = {}
        return out


def lately(net, key, seconds):
    """The line's rate over the last seconds: the page may have looked only once a minute."""
    points = net[key][-max(1, round(seconds / net["step"])):] if net else []
    return sum(points) / len(points) if points else None


class History:
    def __init__(self, path, keep_days):
        self.db = sqlite3.connect(path, check_same_thread=False)
        self.lock = threading.Lock()
        self.keep = keep_days * DAY
        self.db.executescript("""
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            CREATE TABLE IF NOT EXISTS host (t INTEGER PRIMARY KEY, cpu REAL, ram REAL, rx REAL, tx REAL, watts REAL, charge REAL, battery REAL);
            CREATE TABLE IF NOT EXISTS service (t INTEGER, id TEXT, cpu REAL, ram REAL, PRIMARY KEY (t, id)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS disk (t INTEGER, name TEXT, used INTEGER, PRIMARY KEY (t, name)) WITHOUT ROWID;
        """)
        self.minute, self.five = Mean(), Mean()
        self.last = None  # when the last values came
        self.rows, self.services, self.disks = [], [], {}

    def add(self, now, data):
        """What the page shows right now (web.py's state)."""
        with self.lock:
            last, self.last = self.last, now
            if last is None or not 0 < now - last < FIVE:  # after a pause nothing is known about the time between
                self.minute.take()
                self.five.take()
                return
            if last // MINUTE != now // MINUTE:
                got = self.minute.take()
                if got:
                    self.rows.append((int(last // MINUTE * MINUTE), *(got.get(k) for k in VALUES)))
            if last // FIVE != now // FIVE:
                by = {}
                for (sid, key), v in self.five.take().items():
                    by.setdefault(sid, {})[key] = v
                self.services += [(int(last // FIVE * FIVE), sid, v.get("cpu"), v.get("ram")) for sid, v in by.items()]
                self.write()
                self.forget(now)
            spent, host, net, ups = now - last, data["host"], data["net"], data["ups"] or {}
            for k, v in (("cpu", host["cpu"]), ("ram", host["ram"]), ("rx", lately(net, "received", spent)), ("tx", lately(net, "sent", spent)),
                         ("watts", ups.get("watts")), ("charge", ups.get("charge")), ("battery", float(ups["onBattery"]) if ups else None)):
                self.minute.add(k, v, spent)
            for s in data["services"]:
                off = s["ram"] is None  # asleep or stopped: that is nothing used, not nothing known
                self.five.add((s["id"], "cpu"), 0 if off else s["cpu"], spent)
                self.five.add((s["id"], "ram"), 0 if off else s["ram"], spent)
            for d in host["disks"]:
                self.disks[int(now // HOUR * HOUR), d["name"]] = d["used"]

    def write(self):
        with self.db:
            self.db.executemany("INSERT OR REPLACE INTO host VALUES (?,?,?,?,?,?,?,?)", self.rows)
            self.db.executemany("INSERT OR REPLACE INTO service VALUES (?,?,?,?)", self.services)
            self.db.executemany("INSERT OR REPLACE INTO disk VALUES (?,?,?)", [(*k, v) for k, v in self.disks.items()])
        self.rows, self.services, self.disks = [], [], {}

    def forget(self, now):
        with self.db:
            for table in ("host", "service", "disk"):
                self.db.execute(f"DELETE FROM {table} WHERE t < ?", (int(now) - self.keep,))

    def stop(self):
        with self.lock:
            self.write()

    def host(self, keys, period, now):
        """Points [t, value…] of the period, its averages and its highest minutes."""
        length, step = RANGES[period]
        since = int(now // step * step) - length
        average, highest = (", ".join(f"{f}({k})" for k in keys) for f in ("avg", "max"))
        with self.lock:
            self.write()  # the last minutes are part of it
            points = self.db.execute(f"SELECT t / {step} * {step}, {average} FROM host WHERE t >= ? GROUP BY 1 ORDER BY 1", (since,)).fetchall()
            whole = self.db.execute(f"SELECT {average}, {highest} FROM host WHERE t >= ?", (since,)).fetchone()
            first = self.db.execute("SELECT min(t) FROM host").fetchone()[0]
        n = len(keys)
        return {"since": since, "until": since + length + step, "step": step, "points": [p for p in points if p[1] is not None],
                "average": whole[:n], "peak": whole[n:], "first": first}

    def by_service(self, key, period, now):
        """Each service's average over the period; one that slept part of it used nothing then."""
        since = int(now) - RANGES[period][0]
        with self.lock:
            steps = self.db.execute("SELECT count(DISTINCT t) FROM service WHERE t >= ?", (since,)).fetchone()[0]
            rows = self.db.execute(f"SELECT id, sum({key}) FROM service WHERE t >= ? GROUP BY id", (since,)).fetchall()
        return {sid: v / steps for sid, v in rows if v}

    def cuts(self, period, now):
        """The period's power cuts: [start, minutes]."""
        with self.lock:
            on = [t for t, in self.db.execute("SELECT t FROM host WHERE t >= ? AND battery > 0 ORDER BY t", (int(now) - RANGES[period][0],))]
        out = []
        for t in on:
            if out and t - (out[-1][0] + out[-1][1] * MINUTE) <= 2 * MINUTE:
                out[-1][1] = (t - out[-1][0]) // MINUTE + 1
            else:
                out.append([t, 1])
        return out

    def growth(self, disk):
        """Bytes more per week, from the last 30 days; None while there are less than three."""
        with self.lock:
            rows = self.db.execute("SELECT t, used FROM disk WHERE name = ? ORDER BY t DESC LIMIT ?", (disk, 30 * 24)).fetchall()
        if not rows or rows[0][0] - rows[-1][0] < 3 * DAY:
            return None
        return (rows[0][1] - rows[-1][1]) / (rows[0][0] - rows[-1][0]) * 7 * DAY
