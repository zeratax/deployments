"""The page with made-up data, to look at and for screenshots in pull requests. This repository is public:
real pictures would show who the house talks to and what it watches.

  demo=$(nix build --no-link --print-out-paths .#nixosConfigurations.nas.config.system.build.nas-dashboard-demo)
  $demo serve [outage]      http://127.0.0.1:8791
  $demo shots <folder>      desktop and phone, dark and light, healthy and with an outage
  $demo check               does the page stay put while its data changes? In WebKit (iPhones) and Chromium;
                            also the VM-less test `dashboard-page`
"""

import json
import math
import mimetypes
import os
import random
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from web import HEADERS

PORT = 8791
PLACES = [("DE", "Berlin", 52.52, 13.4), ("NL", "Amsterdam", 52.37, 4.9), ("GB", "London", 51.5, -0.13), ("FR", "Paris", 48.86, 2.35),
          ("SE", "Stockholm", 59.33, 18.07), ("PL", "Warsaw", 52.23, 21.01), ("ES", "Madrid", 40.42, -3.7), ("US", "New York", 40.71, -74),
          ("US", "San Francisco", 37.77, -122.4), ("CA", "Montreal", 45.5, -73.57), ("BR", "São Paulo", -23.55, -46.63),
          ("ZA", "Cape Town", -33.92, 18.42), ("IN", "Mumbai", 19.08, 72.88), ("SG", "Singapore", 1.35, 103.82),
          ("JP", "Tokyo", 35.68, 139.69), ("KR", "Seoul", 37.57, 126.98), ("AU", "Sydney", -33.87, 151.21)]
WHO = [("out", "Pi Roam", "Example Cloud"), ("in", "Jellyfin", "Example Telecom"), ("in", "qBittorrent", "Example Broadband"),
       ("out", "qBittorrent", "Example Hosting"), ("out", "Auto-deploy", "Example Git"), ("in", "Immich", "Example Mobile")]


def state(cfg, outage, watching=True):
    r, now = random.Random(3), time.time()
    services = []
    for s in cfg["services"]:
        asleep = s["asleep"] and r.random() < 0.6
        bad = outage and s["id"] == "paperless"
        services.append({
            "id": s["id"], "name": s["name"], "group": s["group"], "core": s["core"], "url": s["url"], "note": s["note"],
            "kind": "container" if s["containers"] else "vm" if s["asleep"] else "unit",
            "state": "asleep" if asleep else "bad" if bad else "ok",
            "text": "Asleep, starts when used" if asleep else "Runs, but doesn't answer" if bad else "Running",
            "since": now - 1500 if bad else None, "version": s["version"] or f"{r.randint(1, 9)}.{r.randint(0, 20)}.{r.randint(0, 9)}",
            "parts": 1, "cpu": None if asleep else round(max(0, r.gauss(0, 0.2)), 2), "ram": None if asleep else int(r.paretovariate(1) * 5e7) % int(9e8) + 9_000_000,
        })
    services[0]["cpu"] = 7.4
    if outage:  # and a lot to do
        services[0] |= {"cpu": 71.0, "ram": int(9.4e9)}
    received = [int(1.4e6 + 7e5 * math.sin(i / 6) + 2e5 * r.random()) for i in range(56)]
    sent = [int(3e5 + 9e4 * math.sin(i / 4)) for i in range(56)]
    return {
        "me": "demo", "services": services, "at": now, "problems": [],
        "failed": [{"unit": "restic-offsite.service", "description": "Copy the backups offsite"}] if outage else [],
        "net": {"rx": received[-1], "tx": sent[-1], "step": 5, "received": received, "sent": sent},
        "host": {"cpu": 91.0 if outage else 14.0, "cpuMinute": 88.0 if outage else 13.0, "cpus": 12, "ram": 29e9 if outage else 13e9, "ramTotal": 33e9, "uptime": 12 * 86400,
                 "disks": [{"name": d["name"], "total": 4e13 if i == 0 else 4e12, "used": 3.7e13 if i == 0 else 5.6e11,
                            "free": 3e12 if i == 0 else 3.4e12} for i, d in enumerate(cfg["disks"])]},
        "ups": {"charge": 64 if outage else 100, "runtime": 1500 if outage else 2640, "low": 15, "onBattery": outage, "since": now - 600 if outage else None,
                "replace": False, "watts": 65},
        "watching": {
            "now": [
                {"user": "Anna", "title": "The Long Winter", "series": "Northern Lights", "season": 2, "episode": 5, "device": "Living room TV",
                 "paused": False, "converting": False, "seconds": 2050},
                {"user": "Ben", "title": "A Film With Quite a Long Title, Part Two", "series": None, "season": None, "episode": None, "device": "Tablet",
                 "paused": True, "converting": True, "seconds": 610},
            ] if watching else [],
            "last": {"user": "Anna", "title": "The Long Winter", "series": "Northern Lights", "season": 2, "episode": 4, "ended": int(now - 9000)},
        },
    }


LONG = ["Sky", "A Very Long Company Name for Broadband and Internet Services Private Limited", "Example", "Another Rather Long Name of a Network, Inc."]


def moving(t, turn):
    """Another picture at every request: other networks, other services, longer and shorter, more and fewer."""
    r = random.Random(turn)
    r.shuffle(t["rows"])
    for x in t["rows"]:
        x |= {"tx": int(r.paretovariate(0.8) * 1e6), "org": r.choice(LONG), "s": r.choice(["Jellyfin", "Speech input (Parakeet)", "Login (Authelia, LLDAP)", "Pi Roam"])}
    t["rows"] = t["rows"][: r.randint(5, 34)]
    t["tries"]["in"] = r.choice([0, 3, 4100])
    return t


def traffic(cfg):
    r, rows = random.Random(5), []
    for cc, city, lat, lon in PLACES:
        for d, s, org in r.sample(WHO, 2):
            size = int(min(3e8, r.paretovariate(0.7) * 4e5))
            rows.append({"d": d, "s": s, "cc": cc, "city": city, "org": org, "lat": lat, "lon": lon, "n": r.randint(1, 9), "rx": size // 9, "tx": size,
                         "rate": size / 300, "peers": [f"203.0.113.{r.randint(1, 254)} tcp 443"], "more": 0})
    return {"range": "live", "vpn": True, "ok": True, "rows": rows, "tries": {"in": 41, "out": 0}, "home": cfg["home"], "torrents": "qBittorrent"}


class Handler(BaseHTTPRequestHandler):
    cfg, outage, watching, moves = None, False, True, 0

    def do_GET(self):
        path = self.path.partition("?")[0]
        if path == "/api/state":
            some = self.watching if not self.moves else Handler.moves % 3 > 0
            return self.send(json.dumps(state(self.cfg, self.outage, some)).encode(), "application/json")
        if path == "/api/traffic":
            t = traffic(self.cfg)
            if self.moves:
                Handler.moves += 1
                t = moving(t, Handler.moves)
            return self.send(json.dumps(t).encode(), "application/json")
        file = os.path.join(self.cfg["static"], os.path.basename(path) or "index.html")
        if not os.path.exists(file):
            return self.send_error(404)
        with open(file, "rb") as f:
            self.send(f.read(), mimetypes.guess_type(file)[0] or "font/woff2")

    def do_POST(self):
        time.sleep(1)
        self.send(b'{"ok": true}', "application/json")

    def send(self, body, kind):
        self.send_response(200)
        for k, v in HEADERS.items():
            self.send_header(k, v)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


WATCH = """() => {
  const row = () => document.querySelector('#list [data-id="paperless"]');
  const top = () => Math.round(row().getBoundingClientRect().top);
  window.jumps = []; window.same = row(); let last = top(); const began = performance.now();
  const look = () => { const t = top(); if (Math.abs(t - last) > 1) { jumps.push(`${t - last} px after ${Math.round((performance.now() - began) / 100) / 10} s`); last = t; } requestAnimationFrame(look); };
  requestAnimationFrame(look);
}"""


def check():
    """Someone reads in the services while the traffic above changes: their row must not move, nor be replaced."""
    from playwright.sync_api import sync_playwright

    bad = False
    Handler.moves = 1
    with sync_playwright() as p:
        for engine in ("webkit", "chromium"):
            browser = getattr(p, engine).launch(**({"executable_path": os.environ["CHROMIUM"], "args": ["--no-sandbox"]} if engine == "chromium" else {}))
            for width, opened in ((390, False), (390, True), (820, False), (1500, False)):
                phone = width < 1000
                page = browser.new_context(viewport={"width": width, "height": 844}, is_mobile=phone, has_touch=phone, locale="en-GB").new_page()
                wrong = []
                page.on("pageerror", lambda e, w=wrong: w.append(str(e)))
                page.on("console", lambda m, w=wrong: w.append(m.text) if m.type == "error" else None)
                page.goto(f"http://127.0.0.1:{PORT}/")
                page.wait_for_selector("#list .r")
                page.evaluate("document.fonts.ready.then(() => 0)")
                page.evaluate("""document.querySelector('#list [data-id="paperless"]').scrollIntoView({ block: "center" })""")
                if opened:
                    page.click('#list [data-id="paperless"] button')
                page.wait_for_timeout(600)
                page.evaluate(WATCH)
                before = Handler.moves
                page.wait_for_timeout(17000)
                jumps, same = page.evaluate("[jumps, same.isConnected]")
                wide = page.evaluate("document.documentElement.scrollWidth")
                fine = not jumps and same and not wrong and wide <= width and Handler.moves - before >= 3
                bad = bad or not fine
                print(f"{engine} {width}{' opened' if opened else ''}: {'ok' if fine else 'WRONG'}, {Handler.moves - before} refreshes, jumps {jumps}, "
                      f"row kept {same}, {wide} px wide, errors {wrong}", flush=True)
                page.context.close()
            browser.close()
    return bad


def shots(folder):
    from playwright.sync_api import sync_playwright

    os.makedirs(folder, exist_ok=True)
    with sync_playwright() as p:
        browser = p.chromium.launch(executable_path=os.environ["CHROMIUM"], args=["--no-sandbox"])
        for name, width, dark, outage, watching in (
            ("desktop-dark", 1500, True, False, True), ("desktop-light", 1500, False, False, False),
            ("desktop-outage", 1500, True, True, True), ("phone-dark", 390, True, False, True), ("phone-outage", 390, False, True, False),
        ):
            Handler.outage, Handler.watching = outage, watching
            page = browser.new_page(viewport={"width": width, "height": 900}, color_scheme="dark" if dark else "light", locale="en-GB")
            wrong = []
            page.on("pageerror", lambda e, w=wrong: w.append(str(e)))
            page.goto(f"http://127.0.0.1:{PORT}/")
            page.wait_for_selector("#list .r")
            page.wait_for_timeout(1500)
            page.screenshot(path=os.path.join(folder, name + ".png"), full_page=True)
            wide = page.evaluate("document.documentElement.scrollWidth")
            print(name, "ok" if not wrong and wide <= width else f"WRONG: {wrong}, {wide} px wide")
            page.close()


if __name__ == "__main__":
    with open(sys.argv[1]) as f:
        Handler.cfg = json.load(f)
    mimetypes.add_type("font/woff2", ".woff2")
    Handler.outage = "outage" in sys.argv[3:]
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    if sys.argv[2:3] == ["shots"]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        shots(sys.argv[3])
    elif sys.argv[2:3] == ["check"]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        sys.exit(check())
    else:
        print(f"http://127.0.0.1:{PORT}")
        server.serve_forever()
