"""Who the NAS talks to: every connection with the internet, its service, its bytes, a rough place.

The kernel keeps a table of all connections for the firewall (conntrack), with byte counters. This
gets it from flows.py every few seconds, and hears of new and ended connections in between, so short ones
count too.
Whose connection it is:
  - the NAS's own programs: the socket's cgroup, i.e. the systemd unit or container (`ss --cgroup`)
  - containers and VMs: their address
  - what comes in for Caddy: the site, from Caddy's access logs (address and port of the visitor)
  - inside the VPN container's network: the same, seen from there (control.py looks). The tunnel that
    carries them is left out, or everything in it would count twice.
Places come from the DB-IP Lite files on disk; no address is looked up anywhere else. Addresses stay in
memory, for as long as a connection is shown live. The database keeps place, network and sums only.

  {"op": "traffic", "range": "live" | "1h" | "24h" | "7d" | "30d"}
  {"op": "rate"}       bytes per second, received and sent, in steps over the last five minutes
"""

import collections
import glob
import ipaddress
import json
import os
import re
import signal
import socket
import sqlite3
import subprocess
import sys
import threading
import time

import sock

LIVE = 300  # seconds a connection stays in the live view after its last byte
STEP = 5  # seconds per point of the rate
LATE = 20  # the VPN container is read every 20 s: the rate ends that long ago, or it would seem to drop
RANGES = {"1h": 3600, "24h": 86400, "7d": 7 * 86400, "30d": 30 * 86400}
BUCKET = 300
COARSE = 3600  # older than two days, sums are kept per hour
CARRIER = ipaddress.ip_network("100.64.0.0/10")  # also the tailnet


# ── Reading the kernel's tables ─────────────────────────────────────────────────────────────────────

FIELD = re.compile(r"(\w+)=(\S+)")


def parse_flow(line):
    """One line of `conntrack -L/-E -o extended,id`; None for what isn't TCP or UDP."""
    event = None
    line = line.strip()
    m = re.match(r"\[(NEW|UPDATE|DESTROY)\]\s*", line)
    if m:
        event, line = m[1], line[m.end():]
    words = line.split()
    proto = next((w for w in words[:4] if w in ("tcp", "udp")), None)
    if not proto:
        return None
    pairs = FIELD.findall(line)
    sides = [{}, {}]
    ident, n = None, 0
    for k, v in pairs:
        if k == "id":
            ident = v
        elif k in ("src", "dst", "sport", "dport", "packets", "bytes"):
            if k == "src":
                n += 1
            if 1 <= n <= 2:
                sides[n - 1][k] = v
    if n < 2 or "sport" not in sides[0]:
        return None
    for s in sides:
        s["src"], s["dst"] = ipaddress.ip_address(s["src"]), ipaddress.ip_address(s["dst"])
        for k in ("sport", "dport", "packets", "bytes"):
            s[k] = int(s.get(k, 0))
    return {
        "event": event, "proto": proto, "id": ident, "o": sides[0], "r": sides[1],
        "answered": "[UNREPLIED]" not in line and "SYN_SENT" not in words and "SYN_RECV" not in words,
        "assured": "[ASSURED]" in line,
    }


def address(text):
    """'[::ffff:1.2.3.4%lan0]:443' -> (1.2.3.4, 443); None for '*'."""
    host, _, port = text.rpartition(":")
    host = host.split("%")[0].strip("[]")
    port = int(port) if port.isdigit() else 0
    if host in ("*", ""):
        return None, port
    ip = ipaddress.ip_address(host)
    return getattr(ip, "ipv4_mapped", None) or ip, port


def parse_sockets(text):
    """`ss -tunaHO --cgroup` -> {(proto, port, peer, peer port) or (proto, port): cgroup path}"""
    out = {}
    for line in text.splitlines():
        w = line.split()
        cg = next((x[7:] for x in w if x.startswith("cgroup:/")), None)
        if len(w) < 6 or w[0] not in ("tcp", "udp") or not cg:
            continue
        try:
            (_, port), (peer, pport) = address(w[4]), address(w[5])
        except ValueError:
            continue
        if peer is None or peer.is_unspecified:
            out[w[0], port] = cg
        else:
            out[w[0], port, peer, pport] = cg
    return out


def unit(cgroup):
    """The systemd unit a cgroup belongs to; for a container 'docker-<id>'."""
    parts = [p for p in cgroup.split("/") if p.endswith((".service", ".scope", ".socket"))]
    parts = [p for p in parts if not re.fullmatch(r"user@\d+\.service", p)] or parts
    if not parts:
        return None
    return parts[-1].removesuffix(".scope") if parts[-1].startswith("docker-") else parts[-1]


# ── Direction and service ───────────────────────────────────────────────────────────────────────────


class Net:
    """What counts as home: private addresses, and the LAN's own (changing) IPv6 network."""

    def __init__(self, if_inet6="/proc/net/if_inet6"):
        self.path = if_inet6
        self.refresh()

    def refresh(self):
        own, addresses = set(), set()
        try:
            with open(self.path) as f:
                for line in f:
                    a = ipaddress.ip_address(bytes.fromhex(line.split()[0]))
                    addresses.add(a)
                    if a.is_global:
                        own.add(ipaddress.ip_network((a, 64), strict=False))
        except OSError:
            pass
        self.own, self.addresses = own, addresses

    def outside(self, ip):
        return (ip.is_global and not ip.is_multicast and not (ip.version == 4 and ip in CARRIER)
                and not any(ip.version == n.version and ip in n for n in self.own))


def direction(flow, net):
    """('in' | 'out', the other side's address, the port that was asked for), or None at home."""
    src, dst = flow["o"]["src"], flow["o"]["dst"]
    if net.outside(dst) and not net.outside(src):
        return "out", dst, flow["o"]["dport"]
    if net.outside(src) and not net.outside(dst):
        return "in", src, flow["o"]["dport"]
    return None


class Names:
    """From units, containers and addresses to the names the page shows."""

    def __init__(self, cfg):
        self.units, self.boxes = {}, {}
        for s in cfg["services"]:
            for u in s["units"] + s["userUnits"] + s["successor"]:
                self.units[u] = s["name"]
            for c in s["containers"]:
                self.boxes[c] = s["name"]
        self.units |= cfg["unitNames"]
        self.addresses = {ipaddress.ip_address(a): n for a, n in cfg["addresses"].items()}
        self.sites = cfg["sites"]
        self.vpn = cfg["vpnContainer"]
        self.vpn_name = self.boxes.get(self.vpn, self.vpn)
        self.torrents = cfg["torrents"]
        self.by_ip, self.by_id, self.tunnel = {}, {}, set()

    def containers(self, state):
        if not state:  # Docker didn't answer: they are still what they were
            return
        by_ip, by_id, tunnel = {}, {}, set()
        for name, c in state.items():
            shown = self.boxes.get(name, name)
            by_id["docker-" + c["id"]] = shown
            for ip in c["ips"]:
                by_ip[ipaddress.ip_address(ip)] = shown
                if name == self.vpn:
                    tunnel.add(ipaddress.ip_address(ip))
        self.by_ip, self.by_id, self.tunnel = by_ip, by_id, tunnel

    def unit(self, u):
        if u is None:
            return None
        if u.startswith("docker-") and not u.endswith(".service"):
            return self.by_id.get(u)
        if u in self.units:
            return self.units[u]
        if re.fullmatch(r"session-\w+\.scope", u):
            return "Shell login"
        return re.sub(r"(@.*)?\.(service|socket|scope)$", "", u)


# ── Connections in memory ───────────────────────────────────────────────────────────────────────────


class Conn:
    __slots__ = ("d", "peer", "port", "proto", "lport", "id", "service", "sure", "real", "last", "rx", "tx",
                 "orig", "reply", "born", "checked", "counted", "ended", "over", "steps", "place")

    def __init__(self, d, peer, port, proto, lport, ident, now):
        self.d, self.peer, self.port, self.proto, self.lport, self.id = d, peer, port, proto, lport, ident
        self.service, self.sure = None, False  # sure: no better name will come
        self.real, self.counted = False, False
        self.ended = self.over = False  # over: the kernel said so; ended alone may be a gap in what we read
        self.last = self.born = self.checked = now
        self.rx = self.tx = 0  # not yet in the database
        self.orig = self.reply = 0  # the kernel's counters when last read
        self.steps = collections.deque()  # (time, rx, tx) of the live view
        self.place = None


class Table:
    def __init__(self, net, names, place):
        self.net, self.names, self.place = net, names, place
        self.conns = {}
        self.pace = {}  # step -> [received, sent]
        self.sites = collections.OrderedDict()  # (visitor, port) -> site
        self.lately = collections.OrderedDict()  # visitor -> site, for requests that still run
        self.lock = threading.RLock()

    def site(self, ip, port, host):
        """A line of Caddy's access log."""
        name = self.names.sites.get(host)
        if not name:
            return
        with self.lock:
            for d, k in ((self.sites, (ip, port)), (self.lately, ip)):
                d[k] = name
                d.move_to_end(k)
                while len(d) > 5000:
                    d.popitem(last=False)

    def see(self, flow, now, inside=False, ours=None, old=False):
        """Takes in one connection as the kernel describes it now. `ours`: sockets to look it up in.
        `old`: it was there before we started, so what it has carried so far is not news."""
        way = direction(flow, self.net)
        o, r = flow["o"], flow["r"]
        # The VPN's tunnel, seen from the NAS or from inside the container: its content counts, not it.
        if way is None or (flow["proto"] == "udp" and o["src"] in self.names.tunnel):
            return None
        d, peer, port = way
        ended = flow["event"] == "DESTROY"
        key = (inside, flow["proto"], o["src"], o["sport"], o["dst"], o["dport"])
        with self.lock:
            c = self.conns.get(key)
            if c is not None and c.id != flow["id"]:  # another connection on the same ports
                former = self.conns.get((*key, flow["id"]))
                if former is not None or ended:  # late news of an earlier one
                    c = former
                else:
                    c.ended = True
                    self.conns[(*key, c.id)] = c
                    c = None
            if c is not None and c.over:  # the list was read while it ended
                return c
            if c is None and ended:  # never seen open: its bytes may be days old
                return None
            if c is None:
                c = self.conns[key] = Conn(d, peer, port, flow["proto"], r["dport"] if d == "out" else o["sport"],
                                           flow["id"], now)
                c.place = self.place(peer)
                if old:
                    c.orig, c.reply, c.counted = o["bytes"], r["bytes"], True
            before = c.checked
            c.ended, c.checked = False, now
            up, down = o["bytes"], r["bytes"]
            step = max(0, up - c.orig), max(0, down - c.reply)
            c.orig, c.reply = max(c.orig, up), max(c.reply, down)
            tx, rx = step if d == "out" else step[::-1]
            if rx or tx or flow["event"] == "NEW":
                c.last = now
                c.rx, c.tx = c.rx + rx, c.tx + tx
                c.steps.append((now, rx, tx))
                # It came at some time since we last looked, not all of it now.
                first, last = int(max(before, now - LIVE) // STEP), int(now // STEP)
                for i in range(first, last + 1):
                    p = self.pace.setdefault(i, [0, 0])
                    p[0] += rx / (last - first + 1)
                    p[1] += tx / (last - first + 1)
            # A scanner's half-open SYN is no connection: it needs an answer, and an answer to that.
            if flow["proto"] == "udp":
                c.real = c.real or (flow["answered"] and flow["event"] != "NEW")
            else:
                c.real = c.real or flow["assured"] or (o["packets"] >= 4 and r["packets"] >= 2)
            if not c.sure:
                self.name(c, flow, inside, ours)
            if inside and not c.service:
                # Its socket was gone when we looked. Nearly always one of the many short visits between torrent
                # clients: those are on any high port, or come in, which only the torrent client allows. The
                # rest (news servers, DNS, the VPN's own checks) is on the well-known ones.
                c.service = (c.d == "in" or c.port >= 1024) and self.names.torrents or self.names.vpn_name
            if ended:
                c.ended = c.over = True
            return c

    def name(self, c, flow, inside, ours):
        o, r = flow["o"], flow["r"]
        n = self.names
        if c.d == "in":
            box = None if inside else n.by_ip.get(r["src"])
            if box:
                c.service, c.sure = box, True
            elif not inside and c.port in (80, 443, 8123):
                site = self.sites.get((c.peer, o["sport"]))
                # A long download is in the log only once it ends: until then the visitor's last site.
                c.service, c.sure = site or self.lately.get(c.peer) or "Caddy", bool(site)
            elif ours is not None:
                s = n.unit(unit(ours.get((c.proto, r["sport"], c.peer, o["sport"])) or ours.get((c.proto, r["sport"])) or ""))
                c.service, c.sure = s or c.service, bool(s)
            return
        src = o["src"]
        if not inside:
            if src in n.by_ip or src in n.addresses:
                c.service, c.sure = (n.by_ip[src] if src in n.by_ip else n.addresses[src]), True
                return
            if src.version == 4 and src in CARRIER and src not in self.net.addresses:
                c.service, c.sure = "Tailscale exit node", True
                return
        if ours is not None:
            s = n.unit(unit(ours.get((c.proto, o["sport"], c.peer, c.port)) or ours.get((c.proto, o["sport"])) or ""))
            if s:
                c.service, c.sure = s, True

    def gone(self, started, inside):
        """After reading the whole table: what wasn't in it is over (an end we were not told of)."""
        with self.lock:
            for key, c in self.conns.items():
                if key[0] == inside and c.checked < started:
                    c.ended = True

    def rate(self, now):
        end = int((now - LATE) // STEP)
        with self.lock:
            steps = [self.pace.get(i, (0, 0)) for i in range(end - (LIVE - LATE) // STEP, end)]
        rx, tx = [round(s[0] / STEP) for s in steps], [round(s[1] / STEP) for s in steps]
        return {"rx": sum(rx[-4:]) // 4, "tx": sum(tx[-4:]) // 4, "step": STEP, "received": rx, "sent": tx}

    def tidy(self, now):
        with self.lock:
            for i in [i for i in self.pace if i < (now - LIVE) // STEP - 1]:
                del self.pace[i]
            for key, c in list(self.conns.items()):
                while c.steps and c.steps[0][0] < now - LIVE:
                    c.steps.popleft()
                # One that is open but idle stays: forgotten, it would come back with all its old bytes.
                if c.ended and now - c.last > LIVE and not (c.rx or c.tx):
                    del self.conns[key]

    def live(self, now):
        """Rows for the page: one per direction, service, place and network."""
        rows, tries = {}, {"in": 0, "out": 0}
        with self.lock:
            for c in self.conns.values():
                if now - c.last > LIVE:
                    continue
                if not c.real:
                    tries[c.d] += 1
                    continue
                name = c.service or "Not identified"
                r = rows.setdefault((c.d, name, c.place), {"n": 0, "rx": 0, "tx": 0, "rate": 0, "peers": {}})
                r["n"] += 1
                for t, rx, tx in c.steps:
                    if t >= now - LIVE:
                        r["rx"] += rx
                        r["tx"] += tx
                    if t >= now - 30:
                        r["rate"] += (rx + tx) / 30
                p = r["peers"].setdefault(f"{c.peer} {c.proto} {c.port}", 0)
                r["peers"][f"{c.peer} {c.proto} {c.port}"] = p + sum(rx + tx for _, rx, tx in c.steps)
        out = []
        for (d, s, place), r in rows.items():
            peers = sorted(r["peers"].items(), key=lambda p: -p[1])
            out.append({"d": d, "s": s, **place._asdict(), **r, "peers": [p for p, _ in peers[:12]],
                        "more": max(0, len(peers) - 12)})
        return out, tries


# ── Places ──────────────────────────────────────────────────────────────────────────────────────────

Place = collections.namedtuple("Place", "cc city org lat lon")


class Places:
    def __init__(self, city, asn):
        import maxminddb

        self.city, self.asn = maxminddb.open_database(city), maxminddb.open_database(asn)
        self.known = {}

    def __call__(self, ip):
        if ip not in self.known:
            if len(self.known) > 20000:
                self.known.clear()
            c, a = self.city.get(str(ip)) or {}, self.asn.get(str(ip)) or {}
            at = c.get("location") or {}
            lat, lon = at.get("latitude"), at.get("longitude")
            self.known[ip] = Place(
                (c.get("country") or {}).get("iso_code") or "",
                ((c.get("city") or {}).get("names") or {}).get("en", "").split(" (")[0],
                a.get("autonomous_system_organization") or "",
                None if lat is None else round(lat, 2), None if lon is None else round(lon, 2),
            )
        return self.known[ip]


# ── The database: sums per five minutes, later per hour ─────────────────────────────────────────────


class Store:
    def __init__(self, path, keep_days):
        self.db = sqlite3.connect(path, check_same_thread=False)
        self.lock = threading.Lock()
        self.keep = keep_days * 86400
        self.db.executescript("""
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            CREATE TABLE IF NOT EXISTS traffic (
              t INTEGER, d TEXT, s TEXT, cc TEXT, city TEXT, org TEXT, lat REAL, lon REAL,
              n INTEGER, tries INTEGER, rx INTEGER, tx INTEGER,
              PRIMARY KEY (t, d, s, cc, city, org)) WITHOUT ROWID;
        """)

    ADD = """INSERT INTO traffic VALUES (?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT DO UPDATE SET
             n = n + excluded.n, tries = tries + excluded.tries, rx = rx + excluded.rx, tx = tx + excluded.tx"""

    def write(self, table, now, last=False):
        """`last`: we stop, so there is no later for what would wait."""
        t = int(now) // BUCKET * BUCKET
        rows = []
        with table.lock:
            for c in table.conns.values():
                # Its real name may come with the end of the request: wait a little for it.
                if not c.sure and not c.ended and now - c.born < 60 and not last:
                    continue
                n = tries = 0
                if not c.counted and c.real:
                    n, c.counted = 1, True
                elif not c.counted and c.ended:
                    tries, c.counted = 1, True
                if n or tries or c.real and (c.rx or c.tx):
                    p = c.place
                    rows.append((t, c.d, c.service or "Not identified", p.cc, p.city, p.org, p.lat, p.lon,
                                 n, tries, c.rx, c.tx))
                if c.real or c.ended:
                    c.rx = c.tx = 0
        with self.lock, self.db:
            self.db.executemany(self.ADD, rows)

    def shrink(self, now):
        """Once a day: sums older than two days per hour instead of per five minutes, the oldest not at all."""
        edge = (int(now) - 2 * 86400) // COARSE * COARSE
        fine = f"FROM traffic WHERE t < ? AND t % {COARSE} != 0"
        with self.lock, self.db:
            self.db.execute("DELETE FROM traffic WHERE t < ?", (int(now) - self.keep,))
            self.db.execute(self.ADD.replace(
                "VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
                f"""SELECT t / {COARSE} * {COARSE}, d, s, cc, city, org, max(lat), max(lon), sum(n), sum(tries), sum(rx), sum(tx)
                    {fine} GROUP BY 1, 2, 3, 4, 5, 6"""), (edge,))
            self.db.execute("DELETE " + fine, (edge,))

    def read(self, since):
        with self.lock:
            rows = self.db.execute(
                """SELECT d, s, cc, city, org, max(lat), max(lon), sum(n), sum(rx), sum(tx) FROM traffic
                   WHERE t >= ? GROUP BY 1, 2, 3, 4, 5 HAVING sum(n) + sum(rx) + sum(tx) > 0""", (since,)).fetchall()
            tries = dict(self.db.execute("SELECT d, sum(tries) FROM traffic WHERE t >= ? GROUP BY d", (since,)))
            first = self.db.execute("SELECT min(t) FROM traffic").fetchone()[0]
        keys = ("d", "s", "cc", "city", "org", "lat", "lon", "n", "rx", "tx")
        return ([dict(zip(keys, r)) for r in rows], {"in": tries.get("in") or 0, "out": tries.get("out") or 0},
                first)


# ── Caddy's access logs ─────────────────────────────────────────────────────────────────────────────


class Logs:
    """Follows <site>.edge.log files from their end; Caddy renames a full one and starts it anew."""

    def __init__(self, pattern, found):
        self.pattern, self.found, self.files = pattern, found, {}
        self.first = True

    def poll(self):
        for path in glob.glob(self.pattern):
            try:
                ino = os.stat(path).st_ino
                f = self.files.get(path)
                if f is None or os.fstat(f.fileno()).st_ino != ino:
                    if f:
                        self.lines(f)
                        f.close()
                    f = self.files[path] = open(path, "rb")
                    if self.first:
                        f.seek(0, os.SEEK_END)
                self.lines(f)
            except OSError as e:
                print(f"{path}: {e}", flush=True)
        self.first = False

    def lines(self, f):
        while True:
            at = f.tell()
            line = f.readline()
            if not line.endswith(b"\n"):
                f.seek(at)  # half a line: next time
                return
            try:
                r = json.loads(line)["request"]
                ip = ipaddress.ip_address(r["remote_ip"])
                self.found(getattr(ip, "ipv4_mapped", None) or ip, int(r["remote_port"]), r["host"].split(":")[0].lower())
            except (ValueError, KeyError, TypeError):
                pass


# ── The loops ───────────────────────────────────────────────────────────────────────────────────────


class Watch:
    def __init__(self, cfg, table, logs):
        self.cfg, self.table, self.logs = cfg, table, logs
        self.sockets = {}
        self.wake = threading.Event()
        self.vpn = not cfg["vpnContainer"]  # do we see into the VPN container?
        self.started = self.inside_seen = False  # what is open at the first look is old
        self.ok = 0.0

    def look_up(self):
        r = subprocess.run(["ss", "-tunaHO", "--cgroup"], capture_output=True, text=True, timeout=30)
        self.sockets = parse_sockets(r.stdout)

    def flows(self, word, timeout):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(timeout)
        s.connect(self.cfg["flowsSocket"])
        s.sendall(word.encode() + b"\n")
        return s

    def listing(self):
        with self.flows("list", 30) as s, s.makefile("r", encoding="ascii", errors="replace") as f:
            lines = f.read().splitlines()
        if not lines or lines.pop() != "complete":  # half a table would look like connections that ended
            raise OSError("the connection table came incomplete")
        return lines

    def events(self):
        """New and ended connections, as they happen."""
        while True:
            try:
                with self.flows("events", 10) as s, s.makefile("r", encoding="ascii", errors="replace") as f:
                    s.settimeout(None)
                    for line in f:
                        try:
                            flow = parse_flow(line)
                            c = flow and self.table.see(flow, time.time())
                        except (ValueError, KeyError) as e:
                            print(f"an event was not understood ({type(e).__name__})", flush=True)
                            continue
                        if c and not c.sure and flow["event"] == "NEW":
                            self.wake.set()  # its socket may be gone in a second
            except OSError as e:
                print(f"events: {e}", flush=True)
            print("events: ended, again in 5 s", flush=True)
            time.sleep(5)

    def quick(self):
        """Finds the owner of a new connection while its socket lives."""
        while True:
            self.wake.wait()
            self.wake.clear()
            try:
                self.look_up()
                self.name_all()
            except (OSError, subprocess.SubprocessError) as e:
                print(f"ss: {e}", flush=True)
            time.sleep(0.05)  # what is shorter stays without a name; only the NAS's own programs wake this

    def name_all(self):
        t = self.table
        with t.lock:
            for key, c in t.conns.items():
                if c.d == "out" and not c.sure and not key[0]:
                    s = t.names.unit(unit(self.sockets.get((c.proto, c.lport, c.peer, c.port))
                                          or self.sockets.get((c.proto, c.lport)) or ""))
                    if s:
                        c.service, c.sure = s, True

    def round(self, n):
        now, t = time.time(), self.table
        if n % 5 == 0:
            t.net.refresh()
            try:
                t.names.containers(sock.ask(self.cfg["controlSocket"], {"op": "state"}, timeout=30)["containers"])
                self.inside(now)
            except (OSError, RuntimeError, ValueError, TypeError) as e:
                self.vpn = False
                print(f"containers: {e}", flush=True)
        self.logs.poll()
        self.look_up()
        for line in self.listing():
            flow = parse_flow(line)
            if flow:
                t.see(flow, now, ours=self.sockets, old=not self.started)
        t.gone(now, inside=False)
        t.tidy(now)
        self.ok = now
        if not self.started:
            self.started = True
            threading.Thread(target=self.events, daemon=True).start()

    def inside(self, now):
        if not self.cfg["vpnContainer"]:
            return
        seen = sock.ask(self.cfg["controlSocket"], {"op": "vpn"}, timeout=60)
        self.vpn = seen is not None
        if not self.vpn:
            return
        ours = parse_sockets(seen["sockets"])
        for line in seen["flows"].splitlines():
            flow = parse_flow(line)
            if flow:
                self.table.see(flow, now, inside=True, ours=ours, old=not self.inside_seen)
        self.table.gone(now, inside=True)
        self.inside_seen = True


def main():
    with open(sys.argv[1]) as f:
        cfg = json.load(f)
    table = Table(Net(), Names(cfg), Places(cfg["cityDb"], cfg["asnDb"]))
    store = Store(os.path.join(os.environ["STATE_DIRECTORY"], "traffic.sqlite"), cfg["keepDays"])
    watch = Watch(cfg, table, Logs(cfg["accessLogs"], table.site))

    def rounds():
        n, shrunk = 0, 0.0
        while True:
            try:
                watch.round(n)
                if n % 15 == 14:
                    store.write(table, time.time())
                if time.time() - shrunk > 86400:
                    shrunk = time.time()
                    store.shrink(shrunk)
            except Exception as e:  # keep watching: the page says when the last good round was
                print(f"round {n}: {type(e).__name__}: {e}", flush=True)
            n += 1
            time.sleep(4)

    for loop in (watch.quick, rounds):
        threading.Thread(target=loop, daemon=True).start()

    def answer(q, _uid):
        now = time.time()
        if q.get("op") == "rate":
            return table.rate(now)
        if q.get("op") != "traffic":
            raise ValueError("no such op")
        base = {"range": q.get("range"), "vpn": watch.vpn, "ok": now - watch.ok < 60}
        if q.get("range") == "live":
            rows, tries = table.live(now)
            return base | {"rows": rows, "tries": tries}
        rows, tries, first = store.read(int(now) - RANGES[q["range"]])
        return base | {"rows": rows, "tries": tries, "first": first}

    def stop(*_):
        raise SystemExit

    signal.signal(signal.SIGTERM, stop)
    try:
        sock.serve(sock.listening(), answer)
    finally:
        store.write(table, time.time(), last=True)


if __name__ == "__main__":
    main()
