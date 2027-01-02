import http.server
import json
import os
import tempfile
import threading
import time
import unittest
from unittest import mock

import web
from web import Probe, Usage, allowed, deployed, from_page, image_version, judge

RUNS = {"ActiveState": "active", "SubState": "running", "Result": "success"}
OFF = {"ActiveState": "inactive", "SubState": "dead", "Result": "success"}
FAILED = {"ActiveState": "failed", "SubState": "failed", "Result": "exit-code"}
BOX = {"state": "running", "health": "", "status": "Up 2 hours"}


def service(**kw):
    return {"units": [], "userUnits": [], "containers": [], "asleep": False, "answersText": "Answers", **kw}


class Judging(unittest.TestCase):
    def judge(self, s, units=None, containers=None, answers=None, busy=None, stopped=None):
        return judge(service(**s), units or {}, {} if containers is None else containers, answers, busy, stopped)

    def test_units(self):
        two = {"units": ["a.service", "b.service"]}
        self.assertEqual(self.judge(two, {"a.service": RUNS, "b.service": RUNS}, answers=True), ("ok", "Answers"))
        self.assertEqual(self.judge(two, {"a.service": RUNS, "b.service": FAILED}), ("bad", "b is not running (exit-code)"))
        self.assertEqual(self.judge(two, {"a.service": RUNS}), ("bad", "b is not running"))
        again = {"ActiveState": "activating", "SubState": "auto-restart"}
        self.assertEqual(self.judge(two, {"a.service": RUNS, "b.service": again})[0], "bad")
        self.assertEqual(self.judge(two, {"a.service": RUNS, "b.service": {"ActiveState": "activating", "SubState": "start-pre"}})[0], "busy")

    def test_running_but_silent(self):
        one = {"units": ["a.service"]}
        self.assertEqual(self.judge(one, {"a.service": RUNS}, answers=False), ("bad", "Runs, but doesn't answer"))
        now = {"ActiveEnterTimestampMonotonic": str(int(time.monotonic() * 1e6) - 20_000_000)}
        self.assertEqual(self.judge(one, {"a.service": RUNS | now}, answers=False)[0], "busy")
        self.assertEqual(self.judge(one, {"a.service": RUNS | now}, answers=True)[0], "ok")
        for status, state in (("Up 12 seconds", "busy"), ("Up About a minute (healthy)", "busy"), ("Up 2 minutes", "bad")):
            self.assertEqual(self.judge({"containers": ["app"]}, containers={"app": BOX | {"status": status}}, answers=False)[0], state)

    def test_no_start_time_is_not_a_recent_start(self):
        with mock.patch.object(web.time, "monotonic", lambda: 40.0):  # 40 s after booting
            one = {"units": ["a.service"]}
            self.assertEqual(self.judge(one, {"a.service": RUNS}, answers=False)[0], "bad")
            self.assertEqual(self.judge(one, {"a.service": RUNS | {"ActiveEnterTimestampMonotonic": "30000000"}}, answers=False)[0], "busy")

    def test_stopped_on_purpose_is_no_problem(self):
        one, by = {"units": ["a.service"]}, {"by": "someone", "at": 1}
        self.assertEqual(self.judge(one, {"a.service": OFF}, answers=False, stopped=by), ("stopped", "Stopped by someone"))
        self.assertEqual(self.judge(one, {"a.service": OFF}, answers=False)[0], "bad")
        self.assertEqual(self.judge(one, {"a.service": RUNS}, answers=True, stopped=by)[0], "ok")  # someone else started it

    def test_asleep(self):
        vm = {"units": ["vm.service"], "asleep": True}
        self.assertEqual(self.judge(vm, {"vm.service": OFF})[0], "asleep")
        self.assertEqual(self.judge(vm, {"vm.service": FAILED})[0], "bad")

    def test_containers(self):
        one = {"containers": ["app"]}
        self.assertEqual(self.judge(one, containers={"app": BOX})[0], "ok")
        self.assertEqual(self.judge(one, containers={"app": BOX | {"health": "unhealthy"}})[0], "bad")
        self.assertEqual(self.judge(one, containers={"app": BOX | {"state": "exited", "status": "Exited (137)"}})[1], "app is not running (Exited (137))")
        self.assertEqual(self.judge(one, containers={"other": BOX})[1], "There is no container app")
        self.assertEqual(judge(service(**one), {}, None, None, None, None)[0], "unknown")

    def test_busy_wins(self):
        self.assertEqual(self.judge({"units": ["a.service"]}, {"a.service": OFF}, busy="restart"), ("busy", "Restarting"))


class Doors(unittest.TestCase):
    ORIGIN = "https://nas.example.org"

    def test_group(self):
        self.assertEqual(allowed({"Remote-User": "a", "Remote-Groups": "photos,admin"}, "admin"), "a")
        for h in ({}, {"Remote-User": "a"}, {"Remote-User": "a", "Remote-Groups": "photos,admins"}, {"Remote-Groups": "admin"}):
            self.assertIsNone(allowed(h, "admin"), h)

    def test_change_only_from_the_page(self):
        good = {"Origin": self.ORIGIN, "Content-Type": "application/json", "Sec-Fetch-Site": "same-origin"}
        self.assertTrue(from_page(good, self.ORIGIN))
        for k, v in (("Origin", "https://photos.example.org"), ("Origin", None), ("Content-Type", "text/plain"), ("Sec-Fetch-Site", "same-site")):
            self.assertFalse(from_page({a: b for a, b in (good | {k: v}).items() if b}, self.ORIGIN), (k, v))


class Numbers(unittest.TestCase):
    def test_usage(self):
        with tempfile.TemporaryDirectory() as root:
            os.mkdir(f"{root}/a")

            def write(usec):
                for name, text in (("cpu.stat", f"usage_usec {usec}\nuser_usec 1\n"), ("memory.current", "1000\n"),
                                   ("memory.stat", "anon 5\ninactive_file 400\n")):
                    with open(f"{root}/a/{name}", "w") as f:
                        f.write(text)

            u = Usage(root, cpus=4)
            write(1_000_000)
            self.assertEqual(u.service(["/a", None, "/gone"], 10), (None, 600))
            write(3_000_000)  # two seconds of one core in five, of four cores
            self.assertEqual(u.service(["/a"], 15), (10.0, 600))
            write(0)  # restarted: a new cgroup
            self.assertEqual(u.service(["/a"], 20)[0], None)
            self.assertEqual(u.service([], 20), (None, None))

    def test_a_peak_is_no_high_load(self):
        u = Usage(cpus=4)
        for k in range(20):
            low = u.minute(10, 1000 + 4 * k)
        self.assertEqual(low, 10)
        self.assertLess(u.minute(100, 1080), 20)
        for k in range(1, 20):
            high = u.minute(100, 1080 + 4 * k)
        self.assertEqual(high, 100)
        self.assertLessEqual(len(u.lately), 16)
        self.assertEqual(u.minute(5, 9999), 5)  # after an hour without anybody looking

    def test_image_version(self):
        def box(image, v=""):
            return {"image": image, "version": v}

        self.assertEqual(image_version([box("postgres:15"), box("ghcr.io/x/app:latest", "2.1")]), "2.1")
        self.assertEqual(image_version([box("jellyfin/jellyfin:12")]), "12")
        self.assertEqual(image_version([box("host:5000/app")]), "")
        self.assertEqual(image_version([box("app:latest")]), "")
        self.assertEqual(image_version([]), "")
        # A label can say nothing, too: then the tag may.
        self.assertEqual(image_version([box("gluetun:v3", "latest")]), "v3")
        self.assertEqual(image_version([box("collector:master", "master")]), "")


class Deployed(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = folder.name
        os.mkdir(f"{self.dir}/status")
        os.mkdir(f"{self.dir}/system")

    def look(self):
        return deployed(self.dir, f"{self.dir}/system")

    def write(self, name, what):
        with open(f"{self.dir}/{name}", "w") as f:
            f.write(what if isinstance(what, str) else json.dumps(what))

    def runs(self, **kw):
        self.write("running.json", {"system": os.path.realpath(f"{self.dir}/system"), "version": "0.1.5", "rev": "b" * 40, "since": 7, "url": "https://x/y",
                                    "commit": {"id": "b" * 40, "change": "k" * 32, "title": "Merge", "at": 1798837733}, "merged": None} | kw)

    def test_unknown_until_looked_up(self):
        self.assertEqual(self.look(), {"kind": "unknown", "waiting": []})
        self.runs(system="/nix/store/another")
        self.assertEqual(self.look()["kind"], "unknown")

    def test_by_hand(self):
        self.runs(rev="", commit=None)
        self.assertEqual(self.look(), {"kind": "hand", "since": 7, "waiting": []})

    def test_waiting_is_what_came_after_the_commit(self):
        def request(i, sha, at, pr):
            return {"id": i, "sha": sha * 40, "created_at": at, "payload": {"lane": "asap", "prs": [pr] if pr else []}}

        self.runs()  # its commit: 2027-01-01T21:08:53Z
        self.assertEqual(self.look()["waiting"], [])
        self.write("deployments.json", [
            request(5, "a", "2027-01-02T09:00:00Z", 1),  # `/deploy now` on an old one
            request(4, "d", "2027-01-02T08:00:00Z", None), request(3, "c", "2027-01-01T22:00:00Z", 3),
            request(2, "b", "2027-01-01T21:09:01Z", 2), request(1, "a", "2027-01-01T20:00:00Z", 1)])
        # The deployer still says so of the first two, which were switched to by hand.
        for i in (1, 2, 3):
            self.write(f"status/{i}", "queued waiting for: a Roam agent run\n")
        got = self.look()
        self.assertEqual((got["kind"], got["pr"]), ("release", 2))
        self.assertEqual(got["waiting"], [{"sha": "d" * 40, "pr": None, "why": ""}, {"sha": "c" * 40, "pr": 3, "why": "waiting for: a Roam agent run"}])

    def test_without_details_nothing_is_guessed(self):
        self.runs(commit=None)
        self.write("deployments.json", [{"id": 1, "sha": "c" * 40, "created_at": "2027-01-02T08:00:00Z", "payload": {}}])
        self.assertEqual(self.look()["waiting"], [])


class Probing(unittest.TestCase):
    def setUp(self):
        test = self
        test.code = 302

        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200 if self.path == "/v" else test.code)
                self.send_header("Location", "http://192.0.2.1/login")
                self.end_headers()
                self.wfile.write(b'{"Version": "12.4.0"}')

            def log_message(self, *a):
                pass

        self.server = http.server.HTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def test_answers(self):
        p = Probe(self.url, [f"{self.url}/v", "Version"])
        p.run()
        self.assertEqual((p.answers, p.version), (True, "12.4.0"))
        self.code = 502
        p.run()
        self.assertTrue(p.answers)  # one miss is a busy moment
        p.run()
        self.assertFalse(p.answers)
        self.code = 401
        p.run()
        self.assertTrue(p.answers)

    def test_tcp(self):
        p = Probe(f"tcp:127.0.0.1:{self.server.server_port}")
        p.run()
        self.assertTrue(p.answers)
        p = Probe("tcp:127.0.0.1:1")
        p.run()
        self.assertIsNone(p.answers)
        p.run()
        self.assertFalse(p.answers)


if __name__ == "__main__":
    unittest.main()
