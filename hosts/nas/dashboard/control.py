"""The dashboard's only part with rights: root, for what an unprivileged process can't do itself.

It knows the services of the config and nothing else. A question names a service and an action, never a
unit, a container or a command, so whoever controls the web page can restart what is on the list and no
more. Services with `core` can't be stopped, only restarted; nor can those that sleep when unused.

  {"op": "state"}                                  containers, jonaa's user units, who stopped what
  {"op": "act", "id": …, "action": …, "by": …}     start, stop or restart (the web page only)
  {"op": "running", "id": …, "at": …}              it runs again since that stop (the web page only)
  {"op": "vpn"}                                    the connections inside the VPN container's network
"""

import http.client
import json
import os
import pwd
import socket
import subprocess
import sys
import threading
import time
from urllib.parse import quote

import sock

SHOW = "Id,ActiveState,SubState,Result,ControlGroup,ActiveEnterTimestampMonotonic,ConditionResult"
WAIT = 180  # seconds for one action


class Docker(http.client.HTTPConnection):
    def __init__(self, path, timeout):
        super().__init__("docker", timeout=timeout)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


def docker(cfg, method, path, timeout=15):
    c = Docker(cfg["dockerSocket"], timeout)
    try:
        c.request(method, path)
        r = c.getresponse()
        body = r.read()
    finally:
        c.close()
    if r.status >= 400:
        try:
            why = json.loads(body)["message"]
        except (ValueError, KeyError):
            why = f"HTTP {r.status}"
        raise RuntimeError(f"docker: {why}")
    return json.loads(body) if body else None


def version(labels):
    """What an image says about its version; linuxserver.io puts it in a sentence of its own."""
    v = labels.get("org.opencontainers.image.version") or ""
    if not v and "version:-" in labels.get("build_version", ""):
        v = labels["build_version"].split("version:-", 1)[1].split()[0]
    return v.removeprefix("v")


def health(status):
    for word in ("unhealthy", "healthy", "health: starting"):
        if f"({word})" in status:
            return word.removeprefix("health: ")
    return ""


def container(c):
    networks = (c.get("NetworkSettings") or {}).get("Networks") or {}
    return {
        "id": c["Id"],
        "state": c["State"],
        "status": c["Status"],
        "health": health(c["Status"]),
        "version": version(c.get("Labels") or {}),
        "image": c["Image"],
        "ips": [ip for n in networks.values() for ip in (n.get("IPAddress"), n.get("GlobalIPv6Address")) if ip],
    }


def settled(s, units, running):
    """The service as it is today. One with a `successor` is moving from its containers to units of its own:
    whichever runs is it. If neither does, the units are once they were allowed to start (until its
    cutover, a condition holds them back)."""
    if not s["successor"]:
        return s
    states = [units.get(u, {}) for u in s["successor"]]
    alive = any(u.get("ActiveState") in ("active", "activating", "reloading", "deactivating") for u in states)
    if alive or (not any(c in running for c in s["containers"]) and all(u.get("ConditionResult") == "yes" for u in states)):
        return s | {"units": s["units"] + s["successor"], "containers": []}
    return s


class Control:
    def __init__(self, cfg, state_file):
        self.cfg = cfg
        self.services = {s["id"]: s for s in cfg["services"]}
        self.state_file = state_file
        self.lock = threading.Lock()
        self.busy = {}  # id -> action
        try:
            with open(state_file) as f:
                self.stopped = json.load(f)
        except (OSError, ValueError):
            self.stopped = {}

    def save(self):
        tmp = self.state_file + ".new"
        with open(tmp, "w") as f:
            json.dump(self.stopped, f)
        os.replace(tmp, self.state_file)

    # jonaa's services run in his own systemd: ask it as him.
    def user_systemctl(self, *args, timeout=15):
        u = pwd.getpwnam(self.cfg["user"])
        run = f"/run/user/{u.pw_uid}"
        return subprocess.run(
            ["systemctl", "--user", *args],
            user=u.pw_uid, group=u.pw_gid, extra_groups=[], cwd="/",
            env={"PATH": os.environ["PATH"], "XDG_RUNTIME_DIR": run,
                 "DBUS_SESSION_BUS_ADDRESS": f"unix:path={run}/bus"},
            capture_output=True, text=True, timeout=timeout,
        )

    def state(self):
        out = {"containers": {}, "userUnits": {}, "problems": []}
        with self.lock:
            before = {sid: s for sid, s in self.stopped.items() if sid not in self.busy}
            busy = dict(self.busy)
        try:
            out["containers"] = {
                c["Names"][0].lstrip("/"): container(c) for c in docker(self.cfg, "GET", "/containers/json?all=1")
            }
        except (OSError, RuntimeError, http.client.HTTPException) as e:
            out["problems"].append(f"Docker doesn't answer ({e})")
        units = sorted({u for s in self.services.values() for u in s["userUnits"]})
        if units:
            try:
                r = self.user_systemctl("show", f"--property={SHOW}", *units)
                out["userUnits"] = parse_show(r.stdout)
                why = r.stderr.strip()[:200] if r.returncode else ""
            except (OSError, subprocess.SubprocessError) as e:
                why = type(e).__name__
            if why:
                out["problems"].append(f"{self.cfg['user']}'s services don't answer ({why})")
        with self.lock:
            out["stopped"] = dict(self.stopped)
            out["busy"] = busy | self.busy
        # Stopped before we looked at anything: whoever finds one of these running may say so.
        out["settled"] = before
        return out

    def running(self, sid, at):
        with self.lock:
            if sid not in self.busy and (self.stopped.get(sid) or {}).get("at") == at:
                del self.stopped[sid]
                self.save()
        return {"ok": True}

    def act(self, sid, action, by):
        s = self.services.get(sid)
        if s is None:
            raise ValueError("no such service")
        if action not in ("start", "stop", "restart"):
            raise ValueError("no such action")
        if s["core"] and action != "restart":
            raise ValueError(f"{s['name']} can only be restarted")
        if s["asleep"] and action == "stop":
            raise ValueError(f"{s['name']} goes to sleep by itself")
        by = "".join(ch for ch in str(by) if ch.isalnum() or ch in "._-")[:40] or "?"
        with self.lock:
            if sid in self.busy:
                raise RuntimeError(f"{s['name']}: another action is still running")
            self.busy[sid] = action
        print(f"{action} {sid}, asked by {by}", flush=True)
        try:
            # Before it goes down, or the page would report an outage in between.
            with self.lock:
                if action == "stop":
                    self.stopped[sid] = {"by": by, "at": time.time()}
                else:
                    self.stopped.pop(sid, None)
                self.save()
            self.run(s, action)
        except Exception as e:
            print(f"{action} {sid} failed: {e}", flush=True)
            if action == "stop":
                with self.lock:
                    self.stopped.pop(sid, None)
                    self.save()
            raise
        finally:
            with self.lock:
                del self.busy[sid]
        return {"ok": True}

    def run(self, s, action):
        def check(r, what):
            if r.returncode:
                raise RuntimeError((r.stderr or r.stdout).strip()[-400:] or f"{what} failed")

        if s["successor"]:
            shown = subprocess.run(["systemctl", "show", f"--property={SHOW}", *s["successor"]], capture_output=True, text=True, timeout=15)
            check(shown, "systemctl")
            on = {c["Names"][0].lstrip("/") for c in docker(self.cfg, "GET", "/containers/json")}
            s = settled(s, parse_show(shown.stdout), on)
        if s["units"]:
            r = subprocess.run(["systemctl", action, *s["units"]], capture_output=True, text=True, timeout=WAIT)
            check(r, "systemctl")
            if action == "stop":  # some end with an error code when asked to stop: that is no failure
                subprocess.run(["systemctl", "reset-failed", *s["units"]], capture_output=True, timeout=15)
        if s["userUnits"]:
            check(self.user_systemctl(action, *s["userUnits"], timeout=WAIT), "systemctl --user")
            if action == "stop":
                self.user_systemctl("reset-failed", *s["userUnits"])
        # In the listed order, stopping the other way round: databases first up, last down. `restartWith`
        # holds containers in this one's network, which lose it when it restarts; one that is off stays off.
        names = list(s["containers"])
        if action == "restart" and s["restartWith"]:
            now = {c["Names"][0].lstrip("/"): c["State"] for c in docker(self.cfg, "GET", "/containers/json?all=1")}
            names += [n for n in s["restartWith"] if now.get(n) == "running"]
        for name in reversed(names) if action == "stop" else names:
            docker(self.cfg, "POST", f"/containers/{quote(name, safe='')}/{action}", timeout=WAIT)

    def vpn(self):
        name = self.cfg["vpnContainer"]
        if not name:
            return None
        try:
            info = docker(self.cfg, "GET", f"/containers/{quote(name, safe='')}/json")
        except RuntimeError as e:
            if "No such container" in str(e):  # the page shows that as the VPN's state
                return None
            raise
        pid = info["State"]["Pid"]
        if not pid:
            return None
        inside = ["nsenter", f"--net=/proc/{pid}/ns/net"]

        def out(*cmd):
            r = subprocess.run([*inside, *cmd], capture_output=True, text=True, timeout=15)
            if r.returncode:
                raise RuntimeError(f"{cmd[0]} in {name}: {r.stderr.strip()[:200]}")
            return r.stdout

        # Byte counters are off in a new network namespace. Connections that exist already stay without.
        out("sh", "-c", "echo 1 > /proc/sys/net/netfilter/nf_conntrack_acct")
        flows = out("conntrack", "-L", "-f", "ipv4", "-o", "extended,id") + out("conntrack", "-L", "-f", "ipv6", "-o", "extended,id")
        return {"flows": flows, "sockets": out("ss", "-tunaHO", "--cgroup")}


def parse_show(text):
    units = {}
    for block in text.strip().split("\n\n"):
        u = dict(line.split("=", 1) for line in block.splitlines() if "=" in line)
        if "Id" in u:
            units[u["Id"]] = u
    return units


def main():
    with open(sys.argv[1]) as f:
        cfg = json.load(f)
    control = Control(cfg, os.path.join(os.environ["STATE_DIRECTORY"], "stopped.json"))
    web = pwd.getpwnam(cfg["webUser"]).pw_uid

    def answer(q, uid):
        if q.get("op") == "state":
            return control.state()
        if q.get("op") == "vpn":
            return control.vpn()
        if q.get("op") in ("act", "running"):
            if uid != web:
                raise PermissionError("only the web page may do that")
            if q["op"] == "running":
                return control.running(q.get("id"), q.get("at"))
            return control.act(q.get("id"), q.get("action"), q.get("by"))
        raise ValueError("no such op")

    sock.serve(sock.listening(), answer)


if __name__ == "__main__":
    main()
