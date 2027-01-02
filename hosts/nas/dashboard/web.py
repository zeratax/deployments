"""The dashboard's page and its JSON. No rights of its own: it reads what every user may read (systemd's
unit states, cgroups, /proc) and asks control.py and traffic.py for the rest.

Only Caddy can connect to its socket. Caddy lets in the LAN and the tailnet and has Authelia check the
login; the checks here are the second lock: the group again, and that a change comes from this page.
"""

import collections
import http.server
import json
import mimetypes
import os
import signal
import socket
import socketserver
import sqlite3
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

import sock
from control import SHOW, parse_show, settled
from history import RANGES, History

CGROUPS = "/sys/fs/cgroup"
SETTLES = 90  # seconds a service may take after its start until it answers


def systemctl(*args):
    r = subprocess.run(["systemctl", *args], capture_output=True, text=True, timeout=20)
    if r.returncode:  # no answer is not "nothing runs"
        raise OSError(f"systemctl: {r.stderr.strip()[:200] or r.returncode}")
    return r.stdout


def show(units):
    return parse_show(systemctl("show", f"--property={SHOW}", *units)) if units else {}


def failed_units():
    return [{"unit": u["unit"], "description": u["description"]}
            for u in json.loads(systemctl("list-units", "--failed", "--output=json"))]


# ── Is it healthy? ──────────────────────────────────────────────────────────────────────────────────


def unit_problem(name, u):
    """(kind, text) of one systemd unit: kind is None when it runs."""
    short = name.removesuffix(".service")
    state, sub = u.get("ActiveState", "unknown"), u.get("SubState", "")
    if state in ("active", "reloading"):
        return None, ""
    if state == "activating":
        return ("down", f"{short} keeps failing to start") if sub == "auto-restart" else ("busy", "Starting")
    if state == "deactivating":
        return "busy", "Stopping"
    why = u.get("Result", "")
    return "down", f"{short} is not running" + (f" ({why})" if why not in ("", "success") else "")


def container_problem(name, c):
    if c is None:
        return "down", f"There is no container {name}"
    if c["state"] == "restarting":
        return "down", f"{name} keeps restarting"
    if c["state"] != "running":
        return "down", f"{name} is not running ({c['status']})"
    if c["health"] == "unhealthy":
        return "sick", f"{name} runs, but its own check fails"
    if c["health"] == "starting":
        return "busy", "Starting"
    return None, ""


def young(units, boxes):
    """Did one of its parts start just now?"""
    now = time.monotonic()
    starts = [int(u.get("ActiveEnterTimestampMonotonic") or 0) / 1e6 for u in units if u.get("ActiveState") == "active"]
    # 0: systemd names no start. On a machine that has just booted that would look like one.
    return any(t and now - t < SETTLES for t in starts) or any(" second" in c["status"] or "About a minute" in c["status"] for c in boxes)


def judge(s, units, containers, answers, busy, stopped):
    """(state, text) for the page. State: ok, bad, stopped, asleep or busy."""
    if busy:
        return "busy", {"start": "Starting", "stop": "Stopping", "restart": "Restarting"}[busy]
    found = [unit_problem(u, units.get(u, {})) for u in s["units"] + s["userUnits"]]
    if containers is not None:  # None: Docker itself doesn't answer, which the page says once
        found += [container_problem(c, containers.get(c)) for c in s["containers"]]
    elif s["containers"]:
        return "unknown", "Docker doesn't answer"
    down = [t for k, t in found if k == "down"]
    if s["asleep"] and down and all(units.get(u, {}).get("ActiveState") == "inactive" for u in s["units"]):
        return "asleep", "Asleep, starts when used"
    if down:
        if stopped:
            return "stopped", f"Stopped by {stopped['by']}"
        return "bad", "; ".join(down)
    for kind, state in (("sick", "bad"), ("busy", "busy")):
        for k, t in found:
            if k == kind:
                return state, t
    if answers is False:
        boxes = [containers[c] for c in s["containers"]] if s["containers"] else []
        if young([units[u] for u in s["units"] + s["userUnits"]], boxes):
            return "busy", "Started, doesn't answer yet"
        return "bad", "Runs, but doesn't answer"
    return "ok", s["answersText"] if answers else "Running"


class Probe:
    """Asks a service whether it answers. Two misses in a row count, one is a busy moment."""

    def __init__(self, target, version_from=None):
        self.target, self.version_from = target, version_from
        self.misses, self.answers, self.version = 0, None, ""

    def run(self):
        try:
            if self.target.startswith("tcp:"):
                host, port = self.target[4:].rsplit(":", 1)
                socket.create_connection((host, int(port)), 5).close()
            else:
                self.http(self.target)
            self.misses, self.answers = 0, True
        except (OSError, ValueError) as e:
            self.misses += 1
            if self.misses >= 2:
                self.answers = False
            if self.misses == 2:
                print(f"{self.target}: {e}", flush=True)
        if self.answers and self.version_from:
            try:
                url, key = self.version_from
                self.version = str(json.loads(self.http(url))[key])
            except (OSError, ValueError, KeyError, TypeError):
                pass

    @staticmethod
    def http(url):
        class Stay(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, *_):
                return None  # a redirect to a login page is an answer

        try:
            with urllib.request.build_opener(urllib.request.ProxyHandler({}), Stay).open(url, timeout=8) as r:
                return r.read(100_000)
        except urllib.error.HTTPError as e:
            with e:
                if e.code >= 500:
                    raise
                return b""


# ── What it uses ────────────────────────────────────────────────────────────────────────────────────


def number(path, key=None):
    try:
        with open(path) as f:
            if key is None:
                return int(f.read())
            return next(int(line.split()[1]) for line in f if line.startswith(key + " "))
    except (OSError, ValueError, StopIteration):
        return None


class Usage:
    """CPU as a share of the whole NAS, memory without the file cache the kernel can take back."""

    def __init__(self, root=CGROUPS, cpus=os.cpu_count()):
        self.root, self.cpus = root, cpus
        self.before = {}
        self.host_before = None
        self.lately = collections.deque()  # (when, seconds, CPU share) of the last minute

    def cgroup(self, path, now):
        base = self.root + path
        used, total = number(f"{base}/cpu.stat", "usage_usec"), number(f"{base}/memory.current")
        if used is None or total is None:
            return None
        share = None
        old = self.before.get(path)
        if old and now > old[0] and used >= old[1]:
            share = (used - old[1]) / 1e6 / (now - old[0]) / self.cpus * 100
        self.before[path] = (now, used)
        return share, max(0, total - (number(f"{base}/memory.stat", "inactive_file") or 0))

    def service(self, paths, now):
        """Sums over a service's cgroups."""
        got = [g for g in (self.cgroup(p, now) for p in paths if p) if g]
        if not got:
            return None, None
        shares = [s for s, _ in got if s is not None]
        return (round(sum(shares), 2) if shares else None), sum(m for _, m in got)

    def minute(self, cpu, now):
        """The CPU's average over the last minute: a short peak is no high load."""
        last = self.lately[-1][0] if self.lately else now - 4
        self.lately.append((now, max(0.1, min(60, now - last)), cpu))
        while self.lately[0][0] <= now - 60 and len(self.lately) > 1:
            self.lately.popleft()
        return round(sum(s * c for _, s, c in self.lately) / sum(s for _, s, _ in self.lately), 1)

    def host(self, disks):
        with open("/proc/stat") as f:
            t = [int(x) for x in f.readline().split()[1:9]]
        idle, total = t[3] + t[4], sum(t)
        old, self.host_before = self.host_before, (idle, total)
        cpu = None
        if old and total > old[1]:
            cpu = round(100 * (1 - (idle - old[0]) / (total - old[1])), 1)
        with open("/proc/meminfo") as f:
            m = {k: int(v.split()[0]) * 1024 for k, v in (line.split(":", 1) for line in f)}
        space = []
        for d in disks:
            if not os.path.ismount(d["path"]):
                continue  # it would show the disk underneath
            try:
                s = os.statvfs(d["path"])
                space.append({"name": d["name"], "total": s.f_blocks * s.f_frsize,
                              "used": (s.f_blocks - s.f_bfree) * s.f_frsize, "free": s.f_bavail * s.f_frsize})
            except OSError:
                pass
        with open("/proc/uptime") as f:
            up = float(f.read().split()[0])
        minute = None if cpu is None else self.minute(cpu, time.monotonic())
        return {"cpu": cpu, "cpuMinute": minute, "cpus": self.cpus, "ram": m["MemTotal"] - m["MemAvailable"], "ramTotal": m["MemTotal"],
                "disks": space, "uptime": up}


# ── What is deployed ────────────────────────────────────────────────────────────────────────────────


def deployed(folder, system="/run/current-system"):
    """The commit that runs and the merges that don't yet, from what nas-auto-deploy keeps in `folder`.
    `kind`: release, hand (no release of main) or unknown (just switched: it looks every two minutes)."""
    def read(name):
        with open(os.path.join(folder, name), encoding="utf-8") as f:
            return f.read()

    try:
        runs = json.loads(read("running.json"))
    except (OSError, ValueError):
        runs = {}
    if runs.get("system") != os.path.realpath(system):
        return {"kind": "unknown", "waiting": []}
    if not runs["rev"]:
        return {"kind": "hand", "since": runs["since"], "waiting": []}
    out = {"kind": "release", "waiting": [], **{k: runs.get(k) for k in ("version", "rev", "since", "url", "commit", "merged")}}
    try:
        requests = json.loads(read("deployments.json"))
    except (OSError, ValueError):
        return out
    prs, merges = {}, {}
    for r in sorted(requests, key=lambda r: r["created_at"]):  # a later `/deploy` names an old commit again
        payload = r["payload"] if isinstance(r["payload"], dict) else {}
        prs.setdefault(r["sha"], (payload.get("prs") or [None])[0])
        first = merges.get(r["sha"], r)["created_at"]
        merges[r["sha"]] = {"id": r["id"], "created_at": first}
    out["pr"] = prs.get(runs["rev"])
    # Not by the requests' own status: one waits on although its commit was deployed by hand.
    if out["commit"]:
        live = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(out["commit"]["at"]))
        for sha, m in merges.items():
            if sha != runs["rev"] and m["created_at"] > live:
                try:
                    why = read(f"status/{m['id']}").strip().partition(" ")[2]
                except OSError:
                    why = ""
                out["waiting"].insert(0, {"sha": sha, "pr": prs[sha], "why": why})
    return out


# ── Putting it together ─────────────────────────────────────────────────────────────────────────────


class Status:
    def __init__(self, cfg, history):
        self.cfg, self.usage, self.history = cfg, Usage(), history
        self.probes = {s["id"]: Probe(s["probe"], s["versionFrom"]) for s in cfg["services"] if s["probe"]}
        self.asked = threading.Event()  # someone looks at the page
        self.fresh = threading.Condition()
        self.last_seen = 0.0
        self.data = None
        self.probed = 0.0
        self.failed = {}  # unit -> since when
        self.bad = {}  # service -> since when
        self.no_watching = ""  # why not, when last tried
        self.on_battery = None  # since when

    def loop(self):
        while True:
            try:
                now = time.time()
                if now - self.probed > (15 if now - self.last_seen < 60 else 60):
                    self.probe()
                    self.probed = now
                data = self.collect(time.time())
                try:
                    self.history.add(data["at"], data)
                except sqlite3.Error as e:  # e.g. the disk is full: all the more reason to show the page
                    print(f"history: {e}", flush=True)
            except Exception as e:
                print(f"status: {type(e).__name__}: {e}", flush=True)
                data = None
            with self.fresh:
                if data:
                    self.data = data
                self.fresh.notify_all()
            # Nobody looks: once a minute is enough, and the next visitor doesn't wait for it.
            watched = time.time() - self.last_seen < 60
            self.asked.wait(4 if watched else 60)
            self.asked.clear()

    def probe(self):
        threads = [threading.Thread(target=p.run, daemon=True) for p in self.probes.values()]
        for t in threads:
            t.start()
        for t in threads:
            t.join(10)

    def ups(self, now):
        """What the UPS says, from NUT's server on this machine (reading takes no login). None: there is none."""
        name = self.cfg["ups"]
        if not name:
            return None
        with socket.create_connection(("127.0.0.1", 3493), 5) as s, s.makefile("rw", encoding="utf-8", newline="\n") as f:
            f.write(f"LIST VAR {name}\n")
            f.flush()
            v = {}
            for line in f:
                if line.startswith("ERR"):  # e.g. DATA-STALE: the cable, or its driver
                    raise OSError(line.strip())
                if line.startswith("END"):
                    break
                part = line.split(" ", 3)
                if part[0] == "VAR" and len(part) == 4:
                    v[part[2]] = part[3].strip().strip('"')
        status = v["ups.status"].split()
        self.on_battery = (self.on_battery or now) if "OB" in status else None
        return {
            "charge": round(float(v["battery.charge"])), "runtime": int(float(v["battery.runtime"])),
            "low": round(float(v.get("battery.charge.low", 15))), "onBattery": "OB" in status, "since": self.on_battery,
            "replace": "RB" in status, "watts": round(float(v["ups.load"]) * float(v["ups.realpower.nominal"]) / 100),
        }

    def watching(self):
        """From Jellystat's database, as this unit's own role (dashboard/watching*.sql); None: not set up."""
        if not self.cfg["watchingSql"]:
            return None
        try:
            r = subprocess.run(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", "jellystat", "-f", self.cfg["watchingSql"]],
                               capture_output=True, text=True, timeout=8)
            if r.returncode == 0:
                return json.loads(r.stdout)
            why = r.stderr.strip()
        except (OSError, ValueError, subprocess.SubprocessError) as e:
            why = type(e).__name__
        if why != self.no_watching:
            print(f"watching: {why}", flush=True)
        self.no_watching = why
        return {"error": "Jellystat's database doesn't answer"}

    def collect(self, now):
        services, problems = self.cfg["services"], []
        try:
            more = sock.ask(self.cfg["controlSocket"], {"op": "state"}, timeout=30)
            problems += more["problems"]
        except (OSError, RuntimeError, ValueError) as e:
            more = {"containers": {}, "userUnits": {}, "stopped": {}, "settled": {}, "busy": {}}
            problems.append(f"The control helper doesn't answer ({e})")
        # After asking who stopped what: a unit that runs now was started again since.
        units = show(sorted({u for s in services for u in s["units"] + s["successor"]})) | more["userUnits"]
        problems += [f"{d['name']}: nothing is mounted at {d['path']}" for d in self.cfg["disks"] if not os.path.ismount(d["path"])]
        containers = more["containers"] or None
        try:
            net = sock.ask(self.cfg["trafficSocket"], {"op": "rate"})
        except (OSError, RuntimeError, ValueError):
            net = None  # the map says so
        try:
            ups = self.ups(now)
        except (OSError, ValueError, KeyError) as e:
            ups = None
            problems.append(f"The UPS doesn't answer ({e})")
        out, mine = [], set()
        running = {n for n, c in more["containers"].items() if c["state"] == "running"}
        for s in services:
            mine |= set(s["units"] + s["successor"])
            s = settled(s, units, running)
            p = self.probes.get(s["id"])
            boxes = [containers[c] for c in s["containers"] if c in containers] if containers else []
            state, text = judge(s, units, containers, p.answers if p else None, more["busy"].get(s["id"]),
                                more["stopped"].get(s["id"]))
            if s["id"] in more["settled"] and state in ("ok", "bad", "busy") and not more["busy"].get(s["id"]):
                # Someone else started it: a later crash is no "stopped by" any more.
                try:
                    sock.ask(self.cfg["controlSocket"], {"op": "running", "id": s["id"], "at": more["settled"][s["id"]]["at"]})
                except (OSError, RuntimeError, ValueError) as e:
                    print(f"running {s['id']}: {e}", flush=True)
            if state == "bad":
                self.bad.setdefault(s["id"], now)
            else:
                self.bad.pop(s["id"], None)
            paths = [units.get(u, {}).get("ControlGroup") for u in s["units"] + s["userUnits"]]
            # A unit docker-<name> only starts a container: that is where its processes are.
            wrapped = [(containers or {}).get(u[7:-8]) for u in s["units"] if u.startswith("docker-")]
            paths += [f"/system.slice/docker-{c['id']}.scope" for c in boxes + wrapped if c and c["state"] == "running"]
            cpu, ram = self.usage.service(paths, now)
            out.append({
                "id": s["id"], "name": s["name"], "group": s["group"], "core": s["core"], "url": s["url"],
                "note": s["note"], "kind": "container" if s["containers"] else "vm" if s["asleep"] else "unit",
                "state": state, "text": text, "since": (more["stopped"].get(s["id"]) or {}).get("at") if state == "stopped" else self.bad.get(s["id"]),
                "version": s["version"] or (p.version if p else "") or image_version(boxes),
                "parts": len(paths), "cpu": cpu, "ram": ram,
            })
        # A unit may fail for a moment and be tried again (a VM's proxy, before the VM is up).
        failed = {u["unit"]: u for u in failed_units() if u["unit"] not in mine}
        self.failed = {u: self.failed.get(u, now) for u in failed}
        return {"services": out, "net": net, "ups": ups, "deployed": deployed(self.cfg["deploys"]) if self.cfg["deploys"] else None, "watching": self.watching(), "failed": [u for n, u in failed.items() if now - self.failed[n] >= 60],
                "problems": problems, "host": self.usage.host(self.cfg["disks"]), "at": now}

    def get(self):
        now = time.time()
        idle = now - self.last_seen > 60
        self.last_seen = now
        if idle or self.data is None:
            with self.fresh:
                self.asked.set()
                self.fresh.wait(12)
        data = self.data
        if data and time.time() - data["at"] > 150:
            since = time.strftime("%H:%M", time.localtime(data["at"]))
            data = data | {"problems": [*data["problems"], f"Nothing new since {since}: the page can't read the NAS's state"]}
        return data

    def past(self, metric, period):
        """What a tile's pop-up shows: the curve, its average and peak, and who it was."""
        h, now, names = self.history, time.time(), {s["id"]: s["name"] for s in self.cfg["services"]}
        if metric in ("cpu", "ram"):
            out = h.host([metric], period, now)
            out["items"] = sorted(([names[i], v] for i, v in h.by_service(metric, period, now).items() if i in names), key=lambda x: -x[1])
            return out
        if metric == "net":
            out, sums = h.host(["rx", "tx"], period, now), {}
            for r in sock.ask(self.cfg["trafficSocket"], {"op": "traffic", "range": period}, timeout=20)["rows"]:
                s = sums.setdefault(r["s"], [0, 0])
                s[0] += r["rx"]
                s[1] += r["tx"]
            out["items"] = sorted(([name, *s] for name, s in sums.items()), key=lambda x: -x[1] - x[2])
            return out
        if metric == "ups":
            return h.host(["watts"], period, now) | {"cuts": h.cuts(period, now)}
        raise ValueError(metric)

    def space(self, disk):
        """What space.py counted; without `folders` while it has not yet."""
        try:
            with open(self.cfg["space"]["file"]) as f:
                counted = json.load(f).get(disk)
        except (OSError, ValueError):
            counted = None
        return {"week": self.history.growth(disk)} | (counted or {})

    def soon(self):
        self.asked.set()


def image_version(boxes):
    """The main container's (the last one, after its databases): its label, else its tag if that says something."""
    def says(v):  # "latest" names no version
        return "" if v in ("latest", "master", "main", "develop", "nightly", "local", "release") else v

    if not boxes:
        return ""
    tag = boxes[-1]["image"].split("@")[0].rpartition(":")[2] if ":" in boxes[-1]["image"].split("/")[-1] else ""
    return says(boxes[-1]["version"]) or ("" if tag.startswith("sha256") else says(tag))


# ── HTTP ────────────────────────────────────────────────────────────────────────────────────────────

HEADERS = {
    "Content-Security-Policy": "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; font-src 'self'; "
                               "connect-src 'self'; manifest-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",
}


def allowed(headers, group):
    """The name Authelia vouches for, if that person is in the group."""
    user = headers.get("Remote-User", "")
    groups = [g.strip() for g in headers.get("Remote-Groups", "").split(",")]
    return user if user and group in groups else None


def from_page(headers, origin):
    """A change must come from this page: another site under the same login could send a form."""
    return (headers.get("Origin") == origin and headers.get("Content-Type", "").split(";")[0] == "application/json"
            and headers.get("Sec-Fetch-Site", "same-origin") == "same-origin")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 60
    cfg = status = files = None

    def address_string(self):
        return "caddy"

    def log_message(self, *args):
        pass  # Caddy has the access log

    def send(self, code, body, kind="application/json"):
        if not isinstance(body, bytes):
            body = json.dumps(body, separators=(",", ":")).encode()
        self.send_response(code)
        for k, v in HEADERS.items():
            self.send_header(k, v)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store" if kind == "application/json" else "no-cache")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def who(self):
        user = allowed(self.headers, self.cfg["group"])
        if not user:
            self.close_connection = True
            self.send(403, {"error": "not allowed"})
        return user

    def do_GET(self):
        if self.headers.get("Content-Length") or self.headers.get("Transfer-Encoding"):
            self.close_connection = True  # what follows is no next request
        user = self.who()
        if not user:
            return
        path, _, query = self.path.partition("?")
        if path == "/api/state":
            data = self.status.get()
            self.send(200 if data else 503, (data | {"me": user}) if data else {"error": "no answer yet"})
        elif path == "/api/traffic":
            wanted = query.removeprefix("range=") if query.startswith("range=") else "live"
            try:
                r = sock.ask(self.cfg["trafficSocket"], {"op": "traffic", "range": wanted}, timeout=20)
                self.send(200, r | {"home": self.cfg["home"], "torrents": self.cfg["torrents"]})
            except (OSError, RuntimeError, ValueError) as e:
                self.send(503, {"error": f"The traffic collector doesn't answer ({e})"})
        elif path == "/api/history":
            q = dict(urllib.parse.parse_qsl(query))
            if q.get("range") not in RANGES or q.get("metric") not in ("cpu", "ram", "net", "ups"):
                return self.send(400, {"error": "no such history"})
            try:
                self.send(200, self.status.past(q["metric"], q["range"]))
            except (OSError, RuntimeError, ValueError) as e:
                self.send(503, {"error": f"The traffic collector doesn't answer ({e})"})
            except sqlite3.Error as e:
                self.send(503, {"error": f"The history can't be read ({e})"})
        elif path == "/api/space":
            self.send(200, self.status.space(dict(urllib.parse.parse_qsl(query)).get("disk")))
        elif (name := "index.html" if path == "/" else path[1:]) in self.files:
            self.send(200, *self.files[name])
        else:
            self.send(404, {"error": "no such page"})

    do_HEAD = do_GET

    def do_POST(self):
        user = self.who()
        if not user:
            return
        self.close_connection = True
        if self.path != "/api/act" or not from_page(self.headers, self.cfg["origin"]):
            return self.send(403, {"error": "not allowed"})
        try:
            q = json.loads(self.rfile.read(min(int(self.headers.get("Content-Length", 0)), 4096)))
            question = {"op": "act", "id": str(q["id"]), "action": str(q["action"]), "by": user}
        except (ValueError, KeyError, TypeError):
            return self.send(400, {"error": "not understood"})
        threading.Timer(0.3, self.status.soon).start()  # so that others see it is on its way
        try:
            self.send(200, sock.ask(self.cfg["controlSocket"], question, timeout=200))
        except (OSError, RuntimeError, ValueError) as e:
            self.send(500, {"error": str(e)})
        finally:
            self.status.soon()


class Server(socketserver.ThreadingMixIn, socketserver.BaseServer):
    daemon_threads = True

    def __init__(self, listener, handler):
        super().__init__("dashboard", handler)
        self.socket = listener

    def fileno(self):
        return self.socket.fileno()

    def get_request(self):
        return self.socket.accept()[0], ("caddy", 0)

    def handle_error(self, request, client_address):
        e = sys.exc_info()[1]
        if not isinstance(e, OSError):  # the other side hung up, as when Caddy restarts
            print(f"request: {type(e).__name__}: {e}", flush=True)

    def shutdown_request(self, request):
        try:
            request.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        request.close()


def main():
    with open(sys.argv[1]) as f:
        cfg = json.load(f)
    files = {}
    mimetypes.add_type("font/woff2", ".woff2")
    for name in os.listdir(cfg["static"]):
        with open(os.path.join(cfg["static"], name), "rb") as f:
            kind = mimetypes.guess_type(name)[0] or "application/octet-stream"
            files[name] = (f.read(), kind + ("; charset=utf-8" if kind.startswith("text/") else ""))
    try:
        history = History(os.path.join(os.environ["STATE_DIRECTORY"], "history.sqlite"), cfg["keepDays"])
    except sqlite3.Error as e:
        print(f"history: {e}: only kept until the next start", flush=True)
        history = History(":memory:", cfg["keepDays"])
    status = Status(cfg, history)
    Handler.cfg, Handler.status, Handler.files = cfg, status, files
    threading.Thread(target=status.loop, daemon=True).start()

    def stop(*_):
        raise SystemExit

    signal.signal(signal.SIGTERM, stop)
    try:
        Server(sock.listening(), Handler).serve_forever()
    finally:
        history.stop()


if __name__ == "__main__":
    main()
