import json
import os
import tempfile
import unittest
from unittest import mock

import control
from control import Control, container, parse_show, version


def service(**kw):
    return {"id": "x", "name": "X", "core": "", "units": [], "userUnits": [], "containers": [], "restartWith": [], "asleep": False, "successor": [], **kw}


CFG = {
    "user": "someone", "dockerSocket": "/nonexistent", "vpnContainer": "",
    "services": [
        service(id="web", name="Web", units=["web.service", "worker.service"]),
        service(id="core", name="Core", units=["core.service"], core="Sure?"),
        service(id="app", name="App", containers=["db", "app"]),
        service(id="vpn", name="VPN", containers=["vpn"], restartWith=["a", "b", "off"], core="Sure?"),
        service(id="vm", name="VM", units=["vm.service"], asleep=True),
    ],
}


class Actions(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.file = os.path.join(self.dir.name, "stopped.json")
        self.calls = []
        self.code = 0
        run = mock.patch.object(control.subprocess, "run", self.run_command)
        docker = mock.patch.object(control, "docker", self.docker)
        for p in (run, docker):
            p.start()
            self.addCleanup(p.stop)
        self.addCleanup(self.dir.cleanup)
        self.c = Control(CFG, self.file)

    def docker(self, cfg, method, path, timeout=0):
        if method == "GET":
            return [{"Names": [f"/{n}"], "State": "exited" if n == "off" else "running", "Id": n, "Status": "", "Image": n}
                    for n in ("vpn", "a", "b", "off")]
        self.calls.append(path)

    def run_command(self, cmd, **kw):
        self.calls.append(" ".join(cmd))
        return control.subprocess.CompletedProcess(cmd, self.code, "", "it broke")

    def test_stop_and_start(self):
        self.c.act("web", "stop", "someone")
        self.assertEqual(self.calls, ["systemctl stop web.service worker.service", "systemctl reset-failed web.service worker.service"])
        self.assertEqual(self.c.stopped["web"]["by"], "someone")
        self.assertEqual(Control(CFG, self.file).stopped, self.c.stopped)  # after a restart of the helper
        self.c.act("web", "start", "someone")
        self.assertEqual(Control(CFG, self.file).stopped, {})

    def test_only_what_is_on_the_list(self):
        for sid, action in (("nginx", "stop"), ("web.service", "restart"), ("web", "kill"), ("web", None), (None, "stop"), ("core", "stop"),
                            ("core", "start"), ("../web", "stop"), ("vm", "stop")):
            with self.assertRaises(ValueError, msg=(sid, action)):
                self.c.act(sid, action, "someone")
        self.assertEqual((self.calls, self.c.busy, self.c.stopped), ([], {}, {}))
        self.c.act("core", "restart", "someone")

    def test_containers_in_order(self):
        self.c.act("app", "restart", "someone")
        self.c.act("app", "stop", "someone")
        self.c.act("vpn", "restart", "someone")
        self.assertEqual(self.calls, [f"/containers/{x}" for x in
                                      ("db/restart", "app/restart", "app/stop", "db/stop", "vpn/restart", "a/restart", "b/restart")])

    def test_a_failed_stop_is_not_a_stop(self):
        self.code = 1
        with self.assertRaisesRegex(RuntimeError, "it broke"):
            self.c.act("web", "stop", "someone")
        self.assertEqual((self.c.stopped, self.c.busy), ({}, {}))

    def test_a_full_disk_does_not_block_it_for_ever(self):
        with mock.patch.object(self.c, "save", side_effect=OSError("full")), self.assertRaises(OSError):
            self.c.act("web", "restart", "someone")
        self.assertEqual(self.c.busy, {})

    def test_started_by_someone_else(self):
        self.c.act("web", "stop", "someone")
        at = self.c.state()["settled"]["web"]["at"]
        self.c.running("web", at - 1)  # about an earlier stop
        self.assertIn("web", self.c.stopped)
        self.c.busy["web"] = "stop"
        self.assertEqual(self.c.state()["settled"], {})
        self.c.running("web", at)
        self.assertIn("web", self.c.stopped)
        self.c.busy.clear()
        self.c.running("web", at)
        self.assertEqual(Control(CFG, self.file).stopped, {})

    def test_one_at_a_time(self):
        self.c.busy["web"] = "restart"
        with self.assertRaisesRegex(RuntimeError, "still running"):
            self.c.act("web", "stop", "someone")

    def test_names_in_the_log_are_clean(self):
        self.c.act("web", "stop", "a\nfake line")
        self.assertEqual(self.c.stopped["web"]["by"], "afakeline")


class Moving(unittest.TestCase):
    """A service on its way from a container to a unit."""

    S = service(containers=["app"], successor=["app.service"])

    def test_whichever_runs(self):
        held = {"ActiveState": "inactive", "ConditionResult": "no"}
        on, off = {"ActiveState": "active", "ConditionResult": "yes"}, {"ActiveState": "inactive", "ConditionResult": "yes"}
        for unit, running, who in ((held, {"app"}, "container"), (held, set(), "container"),  # before: also when it is down
                                   (on, set(), "unit"), (off, set(), "unit"), (on | {"ActiveState": "failed"}, set(), "unit"),
                                   (off, {"app"}, "container"),  # rolled back
                                   ({}, set(), "container")):
            s = control.settled(self.S, {"app.service": unit}, running)
            self.assertEqual((s["units"], s["containers"]), (["app.service"], []) if who == "unit" else ([], ["app"]), (unit, running))


class Reading(unittest.TestCase):
    def test_versions(self):
        self.assertEqual(version({"org.opencontainers.image.version": "v1.2.3"}), "1.2.3")
        self.assertEqual(version({"build_version": "Linuxserver.io version:- 5.0.0.3119-ls12 Build-date:- 2026-12-01"}), "5.0.0.3119-ls12")
        self.assertEqual(version({}), "")

    def test_container(self):
        c = container({"Id": "1", "State": "running", "Status": "Up 2 hours (unhealthy)", "Image": "x:1", "Labels": None,
                       "NetworkSettings": {"Networks": {"n": {"IPAddress": "172.18.0.2", "GlobalIPv6Address": ""}}}})
        self.assertEqual((c["health"], c["ips"]), ("unhealthy", ["172.18.0.2"]))
        self.assertEqual(container({"Id": "1", "State": "running", "Status": "Up 2 hours (healthy)", "Image": "x"})["health"], "healthy")

    def test_show(self):
        got = parse_show("Id=a.service\nActiveState=active\nControlGroup=/x=y\n\nId=b.service\nActiveState=failed\n")
        self.assertEqual((got["a.service"]["ControlGroup"], got["b.service"]["ActiveState"]), ("/x=y", "failed"))
        self.assertEqual(parse_show(""), {})

    def test_broken_state_file(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "s.json")
            with open(path, "w") as f:
                f.write("{")
            self.assertEqual(Control(CFG, path).stopped, {})
            json.dumps(Control(CFG, path).stopped)


if __name__ == "__main__":
    unittest.main()
