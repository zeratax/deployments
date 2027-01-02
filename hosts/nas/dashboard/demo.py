"""The page with made-up data, to look at and for screenshots in pull requests. This repository is public:
real pictures would show who the house talks to and what it watches.

  demo=$(nix build --no-link --print-out-paths .#nixosConfigurations.nas.config.system.build.nas-dashboard-demo)
  $demo serve [outage]      http://127.0.0.1:8791
  $demo shots <folder>      desktop and phone, dark and light, healthy and with an outage
  $demo check               does the page stay put while its data changes, and do the tiles open? In WebKit
                            (iPhones) and Chromium; also the VM-less test `dashboard-page`
"""

import json
import math
import mimetypes
import os
import random
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from history import RANGES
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
        "deployed": {
            "kind": "release", "version": "0.1.812", "rev": "9c41e07ab2d35f6810c7e94d2b6a8f3051de7c42", "since": now - 9 * 3600, "url": "https://github.com/example/nas", "pr": 318,
            "commit": {"id": "9c41e07ab2d35f6810c7e94d2b6a8f3051de7c42", "change": "xvsmklyzqropwntuvkrlmsyxqzopwntu", "title": "Merge pull request #318", "at": now - 10 * 3600},
            "merged": {"id": "27f0b6d8c5a1934e7db2086fa4c95e13078b6da2", "change": "qpvuntsmwlqtkzxyrosnmvulpkwqyzrt", "title": "photos: a nightly check of the thumbnails", "at": now - 11 * 3600},
            "waiting": [] if not watching else [{"sha": "5" * 40, "pr": 320, "why": "waiting for: someone watching on Jellyfin, a Roam agent run"},
                                                {"sha": "6" * 40, "pr": 319, "why": "waiting for: someone watching on Jellyfin, a Roam agent run"}],
        } if not outage else {"kind": "hand", "since": now - 3000, "waiting": []},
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


def history(cfg, metric, period):
    """A day-and-night curve with a hole (the NAS was off) and, for the UPS, a power cut."""
    length, step = RANGES[period]
    r, now = random.Random(metric + period), time.time()
    since = int(now // step * step) - length
    base = {"cpu": [16], "ram": [13e9], "net": [1.4e6, 3e5], "ups": [66]}[metric]
    swing = {"cpu": 0.5, "ram": 0.08, "net": 0.8, "ups": 0.12}[metric]
    points, drift = [], 0
    for t in range(since, since + length + step, step):
        drift = drift * 0.9 + r.gauss(0, 0.2)
        if not 0.30 < (t - since) / length < 0.36:
            points.append([t, *(max(0, b * (1 + swing * (math.sin((t % 86400) / 13751 + i) + drift))) for i, b in enumerate(base))])
    columns = list(zip(*points))[1:]
    out = {"since": since, "until": since + length + step, "step": step, "points": points, "average": [sum(c) / len(c) for c in columns],
           "peak": [max(c) * 1.2 for c in columns], "first": since - 1}
    if metric == "ups":
        return out | {"cuts": [[since + int(length * 0.7), 4]]}
    names = [s["name"] for s in cfg["services"]]
    r.shuffle(names)
    shares = sorted((r.paretovariate(0.9) for _ in names), reverse=True)
    items = [[n, *(b * 0.8 * s / sum(shares) for b in base)] for n, s in zip(names, shares)]
    return out | {"items": [[n, *(v * length for v in vs)] for n, *vs in items] if metric == "net" else items}


FOLDERS = {"Media": {"Movies": (11.2, 520, "Film"), "Shows": (8.9, 140, "Series"), "Animation": (3.1, 90, "Cartoon"), "Concerts": (1.6, 60, "Concert"), "Music": (0.4, 200, "Album"),
                     "Audiobooks": (0.2, 40, "Book"), "Radio plays": (0.1, 30, "Play")},
           "Archive": {"Old laptops": (4.1, 6, "Image"), "Recordings": (2.4, 80, "Tape"), "Scans": (0.6, 40, "Box")}, "Projects": {"Website": (0.9, 12, "Version"), "Game": (0.5, 9, "Build")},
           "Photos": {"2025": (0.7, 12, "Month"), "2026": (0.9, 12, "Month")}, "Backups": {"Phones": (0.6, 5, "Phone")}, "Documents": {"Letters": (0.02, 30, "Letter")}}


def space(disk, first):
    """`first`: the big one. The other has not much on it."""
    r, folders = random.Random(7), []
    for top, inside in FOLDERS.items():
        subs = []
        for name, (tb, n, word) in inside.items():
            parts = sorted((r.paretovariate(1.3) for _ in range(n)), reverse=True)
            size = tb * 1e12 * (1 if first else 0.012)
            subs.append([name, int(size), [[f"{word} {i + 1}" + (", with a rather long name" if i % 5 == 2 else ""), int(size * p / sum(parts)), []] for i, p in enumerate(parts)]])
        folders.append([top, sum(s[1] for s in subs), subs])
    return {"week": 1.2e11 if first else 2e8, "at": int(time.time() - 2 * 86400), "folders": sorted(folders, key=lambda f: -f[1])}


class Handler(BaseHTTPRequestHandler):
    cfg, outage, watching, moves = None, False, True, 0

    def do_GET(self):
        path, _, query = self.path.partition("?")
        q = dict(urllib.parse.parse_qsl(query))
        if path == "/api/history":
            return self.send(json.dumps(history(self.cfg, q["metric"], q["range"])).encode(), "application/json")
        if path == "/api/space":
            return self.send(json.dumps(space(q["disk"], q["disk"] == self.cfg["disks"][0]["name"])).encode(), "application/json")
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
                if not opened:
                    trouble = tiles(page, width)
                    fine = fine and not trouble and not wrong
                    print(f"{engine} {width} tiles: {trouble or 'ok'}", flush=True)
                print(f"{engine} {width}{' opened' if opened else ''}: {'ok' if fine else 'WRONG'}, {Handler.moves - before} refreshes, jumps {jumps}, "
                      f"row kept {same}, {wide} px wide, errors {wrong}", flush=True)
                page.context.close()
            browser.close()
    return bad


def tiles(page, width):
    """Opens every tile; what is wrong with its pop-up, if anything."""
    trouble, kept = [], page.evaluate("scrollY")
    names = page.eval_on_selector_all("#host .tile > p:first-child", "all => all.map((e) => e.textContent)")
    if len(names) != 6:
        trouble.append(f"tiles {names}")
    for i, name in enumerate(names):
        page.evaluate(f"document.querySelectorAll('#host .tile')[{i}].click()")
        page.wait_for_selector("#pop .rects div" if i >= 4 else "#pop .area .l0", timeout=5000)
        sizes = page.evaluate("[document.querySelector('#pop').scrollWidth - document.querySelector('#pop').clientWidth, document.documentElement.scrollWidth]")
        if sizes[0] > 0 or sizes[1] > width:
            trouble.append(f"{name}: too wide {sizes}")
        if i < 4:
            page.click("#pop .area", position={"x": 60, "y": 60})
            if ":" not in page.inner_text("#pop .said"):
                trouble.append(f"{name}: no value at the finger")
            for period in ("7 days", "1 h"):
                page.click(f"#pop-tabs button:text-is('{period}')")
                page.wait_for_selector("#pop .area .l0", timeout=5000)
        else:
            # The areas say what the sizes say, and one tap further is the folder itself.
            off = page.evaluate("""() => { const all = [...document.querySelectorAll('#pop .rects div')], box = document.querySelector('#pop .rects').getBoundingClientRect();
              return all.filter((e) => { const r = e.getBoundingClientRect(); return r.left < box.left - 1 || r.right > box.right + 1 || r.top < box.top - 1 || r.bottom > box.bottom + 1; }).length; }""")
            page.locator("#pop .rects div").first.click()
            page.click("#pick button")
            inside = page.inner_text("#pop .crumbs")
            page.wait_for_selector("#pop .by")
            page.click("#pop .crumbs button")
            if off or "/" not in inside or page.locator("#pop .crumbs").count():
                trouble.append(f"{name}: {off} outside, inside {inside!r}")
        if i % 2:
            page.keyboard.press("Escape")
        else:
            page.click("#pop-x")
        page.wait_for_selector("#pop", state="hidden")
    if page.evaluate("scrollY") != kept:
        trouble.append("the page behind moved")
    return trouble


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
            page = browser.new_page(viewport={"width": width, "height": 900}, is_mobile=width < 700, has_touch=width < 700, color_scheme="dark" if dark else "light", locale="en-GB")
            wrong = []
            page.on("pageerror", lambda e, w=wrong: w.append(str(e)))
            page.goto(f"http://127.0.0.1:{PORT}/")
            page.wait_for_selector("#list .r")
            page.wait_for_timeout(1500)
            page.screenshot(path=os.path.join(folder, name + ".png"), full_page=True)
            wide = page.evaluate("document.documentElement.scrollWidth")
            for i, tile in enumerate(("cpu", "ram", "internet", "ups", "disks", "nvme") if not outage and watching else ("cpu", "", "", "", "disks") if not outage else ()):
                if tile:
                    page.evaluate(f"document.querySelectorAll('#host .tile')[{i}].click()")
                    page.wait_for_selector("#pop .rects div" if i >= 4 else "#pop .area .l0")
                    page.wait_for_timeout(200)
                    page.screenshot(path=os.path.join(folder, f"{name}-{tile}.png"))
                    if tile == "disks":
                        page.click("#pop .legend button:nth-child(2)")
                        page.wait_for_timeout(200)
                        page.screenshot(path=os.path.join(folder, f"{name}-inside.png"))
                    page.click("#pop-x")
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
