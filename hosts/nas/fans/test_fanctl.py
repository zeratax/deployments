"""Tests for fanctl.py against a fake sysfs tree (no hardware, no root). Run by fans-test.nix."""

import os
import socket
import tempfile
import unittest
from pathlib import Path

import fancurve as fc
import fanctl


def put(path: Path, text) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(str(text))


class FakeSysfs(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)
        fanctl.IT87_GLOB = str(self.root / "platform/it87.*/hwmon/hwmon*")
        fanctl.HWMON_GLOB = str(self.root / "class/hwmon/hwmon*")
        self.logs = []
        real_log = fanctl.log
        fanctl.log = self.logs.append  # keep the test output quiet, and inspectable
        self.addCleanup(setattr, fanctl, "log", real_log)

        self.it87 = self.root / "platform/it87.2608/hwmon/hwmon7"
        for ch in fc.CHANNELS:
            put(self.it87 / f"pwm{ch}", 255)
            put(self.it87 / f"pwm{ch}_enable", 2)  # firmware's automatic mode
            put(self.it87 / f"fan{ch}_input", 1200 + ch)
        self.set_cpu(45.0)
        self.set_disks([38.0, 39.0, 40.0, 38.0])
        self.set_nvme([42.0, 38.0])
        # unrelated sensors must be ignored
        put(self.root / "class/hwmon/hwmon20/name", "acpitz")
        put(self.root / "class/hwmon/hwmon20/temp1_input", 99000)

    def set_cpu(self, package_c, hot_core_c=None):
        d = self.root / "class/hwmon/hwmon0"
        put(d / "name", "coretemp")
        put(d / "temp1_label", "Package id 0")
        put(d / "temp1_input", int(package_c * 1000))
        put(d / "temp2_label", "Core 0")
        put(d / "temp2_input", int((hot_core_c or package_c - 3) * 1000))

    def set_disks(self, temps):
        for i, t in enumerate(temps):
            d = self.root / f"class/hwmon/hwmon{10 + i}"
            put(d / "name", "drivetemp")
            if t is not None:
                put(d / "temp1_input", int(t * 1000))
            else:  # a missing temp1_input file is an unreadable sensor
                (d / "temp1_input").unlink(missing_ok=True)

    def set_nvme(self, temps):
        for i, t in enumerate(temps):
            d = self.root / f"class/hwmon/hwmon{30 + i}"
            put(d / "name", "nvme")
            put(d / "temp1_label", "Composite")
            put(d / "temp2_label", "Sensor 1")
            put(d / "temp2_input", 99000)  # an extra sensor that must never be used
            if t is not None:
                put(d / "temp1_input", int(t * 1000))
            else:
                (d / "temp1_input").unlink(missing_ok=True)

    def duty(self, ch):
        return int((self.it87 / f"pwm{ch}").read_text())

    def mode(self, ch):
        return int((self.it87 / f"pwm{ch}_enable").read_text())

    def taking_over(self, ch=None):
        key = "taking over" if ch is None else f"pwm{ch}_enable is"
        return [line for line in self.logs if key in line and "taking over" in line]

    def record_writes(self):
        writes = []
        real = fanctl.write_value
        fanctl.write_value = lambda path, value: (writes.append(path), real(path, value))
        self.addCleanup(setattr, fanctl, "write_value", real)
        return writes


class Sensors(FakeSysfs):
    def test_cpu_prefers_the_package_sensor(self):
        self.set_cpu(51.0, hot_core_c=60.0)
        self.assertEqual(fanctl.cpu_temp(), 51.0)

    def test_hdd_temps_only_from_drivetemp(self):
        self.assertEqual(sorted(fanctl.hdd_temps()), [38.0, 38.0, 39.0, 40.0])

    def test_unreadable_disk_shows_up_as_none(self):
        self.set_disks([38.0, None, 40.0, 38.0])
        self.assertIn(None, fanctl.hdd_temps())

    def test_nvme_uses_the_composite_sensor_not_the_extra_ones(self):
        self.assertEqual(sorted(fanctl.nvme_temps()), [38.0, 42.0])

    def test_nvme_without_labels_falls_back_to_temp1(self):
        for label in (self.root / "class/hwmon").glob("hwmon3*/temp*_label"):
            label.unlink()
        self.assertEqual(sorted(fanctl.nvme_temps()), [38.0, 42.0])

    def test_unreadable_nvme_shows_up_as_none(self):
        self.set_nvme([42.0, None])
        self.assertIn(None, fanctl.nvme_temps())

    def test_no_sensors(self):
        for p in (self.root / "class/hwmon").iterdir():
            (p / "name").write_text("something-else")
        self.assertIsNone(fanctl.cpu_temp())
        self.assertIsNone(fanctl.hdd_temps())
        self.assertIsNone(fanctl.nvme_temps())

    def test_it87_found_by_glob_not_by_number(self):
        self.assertEqual(fanctl.find_it87(), str(self.it87))
        for p in self.it87.iterdir():
            p.unlink()
        self.it87.rmdir()
        self.assertIsNone(fanctl.find_it87())


class Control(FakeSysfs):
    def test_first_cycle_takes_over_and_writes_the_plan(self):
        state = fanctl.State()
        fanctl.step(str(self.it87), state, cycle=1)
        # CPU 45 -> 70 + 60 * 7/17 = 94.7 -> 95; hottest disk 40 -> 64 + 66 * 5/8 = 105 -> 105;
        # NVMe 42 asks for nothing
        self.assertEqual(state.duty, {2: 95, 3: 105, 4: 105})
        for ch in fc.CHANNELS:
            self.assertEqual(self.mode(ch), 1, f"pwm{ch}_enable must be manual")
            self.assertEqual(self.duty(ch), state.duty[ch])
        self.assertTrue(any("cpu=45C hdd=38/39/40/38C nvme=42/38C" in line for line in self.logs))

    def test_unchanged_duties_are_not_rewritten_but_refreshed_every_minute(self):
        base = str(self.it87)
        state = fanctl.State()
        fanctl.step(base, state, cycle=1)
        writes = self.record_writes()
        fanctl.step(base, state, cycle=2)
        self.assertEqual(writes, [])
        fanctl.step(base, state, cycle=fanctl.REFRESH_EVERY)
        self.assertEqual(len(writes), len(fc.CHANNELS))

    def test_status_is_logged_only_when_the_duties_change(self):
        base = str(self.it87)
        state = fanctl.State()
        fanctl.step(base, state, cycle=1)
        status = [line for line in self.logs if " -> " in line]
        fanctl.step(base, state, cycle=2)
        self.assertEqual([line for line in self.logs if " -> " in line], status)

    # ── pwmN_enable ──────────────────────────────────────────────────────────────────────────

    def test_the_it8613e_reading_back_0_at_duty_255_is_still_manual(self):
        # Found on the board: manual mode at duty 255 reads back as pwmN_enable = 0. That must
        # neither be "fixed" every cycle nor logged.
        (self.root / "class/hwmon/hwmon0/name").write_text("acpitz")  # no CPU sensor: all 255
        for ch in fc.CHANNELS:
            (self.it87 / f"pwm{ch}_enable").write_text("0")
        writes = self.record_writes()
        state = fanctl.State()
        for cycle in (1, 2, 3):
            fanctl.step(str(self.it87), state, cycle)
        self.assertEqual(state.duty, {2: 255, 3: 255, 4: 255})
        self.assertEqual([w for w in writes if w.endswith("_enable")], [])
        self.assertEqual(self.taking_over(), [])
        self.assertEqual([self.mode(ch) for ch in fc.CHANNELS], [0, 0, 0])

    def test_automatic_mode_is_taken_over_and_logged_once_per_transition(self):
        base = str(self.it87)
        state = fanctl.State()
        fanctl.step(base, state, 1)  # starts in automatic (2) on all three channels
        self.assertEqual(len(self.taking_over()), 3)
        fanctl.step(base, state, 2)  # now manual: silent
        self.assertEqual(len(self.taking_over()), 3)
        (self.it87 / "pwm3_enable").write_text("2")  # firmware flips one back
        fanctl.step(base, state, 3)
        self.assertEqual(len(self.taking_over(3)), 2)
        self.assertEqual(self.mode(3), 1)
        fanctl.step(base, state, 4)
        (self.it87 / "pwm3_enable").write_text("2")  # and again: a new transition
        fanctl.step(base, state, 5)
        self.assertEqual(len(self.taking_over(3)), 3)

    def test_staying_in_automatic_is_not_logged_again(self):
        base = str(self.it87)
        state = fanctl.State()
        fanctl.step(base, state, 1)
        fanctl.step(base, state, 2)
        for cycle in (3, 4, 5):  # flips back before every single cycle
            (self.it87 / "pwm3_enable").write_text("2")
            fanctl.step(base, state, cycle)
        self.assertEqual(len(self.taking_over(3)), 2)  # at start, and the first flip
        self.assertEqual(self.mode(3), 1)  # but it is taken back every time

    def test_an_unreadable_enable_is_taken_over_and_logged_once(self):
        real = fanctl.read_int
        fanctl.read_int = lambda p: None if p.endswith("pwm3_enable") else real(p)
        self.addCleanup(setattr, fanctl, "read_int", real)
        base = str(self.it87)
        state = fanctl.State()
        writes = self.record_writes()
        for cycle in (1, 2, 3):
            fanctl.step(base, state, cycle)
        self.assertEqual(len(self.taking_over(3)), 1)
        self.assertIn("unreadable", self.taking_over(3)[0])
        self.assertEqual(len([w for w in writes if w.endswith("pwm3_enable")]), 3)

    # ── sensors missing or hot ───────────────────────────────────────────────────────────────

    def test_missing_disk_temperatures_give_full_speed_on_the_system_fans_only(self):
        self.set_disks([38.0, None, 40.0, 38.0])
        state = fanctl.State()
        fanctl.step(str(self.it87), state, cycle=1)
        self.assertEqual((state.duty[3], state.duty[4]), (255, 255))
        self.assertEqual(state.duty[2], 95)
        self.assertEqual((self.duty(3), self.duty(4)), (255, 255))

    def test_missing_nvme_temperature_gives_full_speed_on_the_system_fans_only(self):
        self.set_nvme([42.0, None])
        state = fanctl.State()
        fanctl.step(str(self.it87), state, cycle=1)
        self.assertEqual((state.duty[3], state.duty[4]), (255, 255))
        self.assertEqual(state.duty[2], 95)

    def test_missing_cpu_sensor_gives_full_speed_everywhere(self):
        (self.root / "class/hwmon/hwmon0/name").write_text("acpitz")
        state = fanctl.State()
        fanctl.step(str(self.it87), state, cycle=1)
        self.assertEqual(state.duty, {2: 255, 3: 255, 4: 255})

    def test_a_hot_nvme_speeds_up_the_system_fans_only(self):
        self.set_nvme([42.0, 70.0])  # the second one is hot: 210
        state = fanctl.State()
        fanctl.step(str(self.it87), state, cycle=1)
        self.assertEqual((state.duty[3], state.duty[4]), (210, 210))
        self.assertEqual(state.duty[2], 95)

    def test_the_safety_net_puts_every_channel_at_full_speed(self):
        self.set_disks([38.0, 55.0, 40.0, 38.0])
        state = fanctl.State()
        fanctl.step(str(self.it87), state, cycle=1)
        self.assertEqual(state.duty, {2: 255, 3: 255, 4: 255})
        self.set_disks([38.0, 39.0, 40.0, 38.0])
        self.set_cpu(91.0)
        state = fanctl.State()
        fanctl.step(str(self.it87), state, cycle=1)
        self.assertEqual(state.duty, {2: 255, 3: 255, 4: 255})

    def test_ramps_down_slowly_and_up_at_once(self):
        base = str(self.it87)
        state = fanctl.State()
        state.duty = {2: 255, 3: 255, 4: 255}
        fanctl.step(base, state, cycle=1)
        self.assertEqual(state.duty, {2: 250, 3: 250, 4: 250})
        state.duty = {2: 100, 3: 100, 4: 100}
        self.set_cpu(91.0)  # safety net, straight from 100
        fanctl.step(base, state, cycle=2)
        self.assertEqual(state.duty, {2: 255, 3: 255, 4: 255})

    def test_a_failing_write_propagates_so_the_loop_can_fail_safe(self):
        (self.it87 / "pwm4").unlink()
        (self.it87 / "pwm4").mkdir()  # writing a directory raises IsADirectoryError
        with self.assertRaises(OSError):
            fanctl.step(str(self.it87), fanctl.State(), cycle=1)


class Failsafe(FakeSysfs):
    def test_everything_goes_to_full_speed_in_manual_mode(self):
        for ch in fc.CHANNELS:
            (self.it87 / f"pwm{ch}").write_text("90")
        self.assertTrue(fanctl.failsafe())
        for ch in fc.CHANNELS:
            self.assertEqual((self.duty(ch), self.mode(ch)), (255, 1))

    def test_falls_back_to_no_control_when_the_duty_cannot_be_written(self):
        (self.it87 / "pwm3").unlink()
        (self.it87 / "pwm3").mkdir()
        self.assertTrue(fanctl.failsafe())
        self.assertEqual(self.mode(3), 0)  # "no control" = fan runs flat out
        self.assertEqual(self.duty(2), 255)

    def test_reports_failure_but_does_not_raise_without_a_chip(self):
        for p in self.it87.iterdir():
            p.unlink()
        self.it87.rmdir()
        self.assertFalse(fanctl.failsafe())

    def test_failsafe_flag_exits_zero(self):
        self.assertEqual(fanctl.main(["--failsafe"]), 0)
        self.assertEqual(self.duty(2), 255)


class Notify(unittest.TestCase):
    def test_sd_notify_datagram_arrives(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "notify")
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
            self.addCleanup(srv.close)
            srv.bind(path)
            srv.settimeout(2)
            os.environ["NOTIFY_SOCKET"] = path
            self.addCleanup(os.environ.pop, "NOTIFY_SOCKET", None)
            fanctl.notify("READY=1")
            self.assertEqual(srv.recv(100), b"READY=1")
            fanctl.notify("WATCHDOG=1")
            self.assertEqual(srv.recv(100), b"WATCHDOG=1")

    def test_abstract_socket(self):
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.addCleanup(srv.close)
        name = f"nas-fanctl-test-{os.getpid()}"
        srv.bind("\0" + name)
        srv.settimeout(2)
        os.environ["NOTIFY_SOCKET"] = "@" + name
        self.addCleanup(os.environ.pop, "NOTIFY_SOCKET", None)
        fanctl.notify("STATUS=hello")
        self.assertEqual(srv.recv(100), b"STATUS=hello")

    def test_no_socket_is_fine(self):
        os.environ.pop("NOTIFY_SOCKET", None)
        fanctl.notify("READY=1")  # must not raise


if __name__ == "__main__":
    unittest.main()
