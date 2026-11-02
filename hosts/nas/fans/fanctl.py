"""nas-fanctl: fan control for the UGREEN DXP8800 Plus (it87 hwmon, ITE IT8613E).

UNVERIFIED ON HARDWARE until the dry run reads real fan RPMs (see fans.nix).

    fanctl.py              control loop (systemd Type=notify with WatchdogSec)
    fanctl.py --failsafe   write full speed to every channel and exit (used by ExecStopPost)

Fail-safe rules: any exception, any missing or implausible sensor, a stuck loop (systemd
watchdog) and every exit end in 255 on all channels. The curves live in fancurve.py.
Standard library only; sd_notify is spoken directly.

Alerts: going to full speed because a sensor or the driver failed (or finding no it87 device at
all) is pushed to Jona through $NAS_NOTIFY (nas-notify, notify.nix), once per episode and at
most once an hour; $NAS_FANS_ALERT_STAMP keeps the time of the last one across restarts. Heat
never alerts: the curves and the safety net are normal operation.
"""

from __future__ import annotations

import glob
import os
import signal
import socket
import subprocess
import sys
import time
from typing import Callable, Dict, List, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fancurve as fc  # noqa: E402

INTERVAL_S = 10
# Rewrite unchanged duties once a minute, in case firmware or an ACPI event reset them.
REFRESH_EVERY = 6
# The platform device carries the I/O base (0xa30 = 2608) in its name; never hardcode hwmonN.
IT87_GLOB = "/sys/devices/platform/it87.*/hwmon/hwmon*"
HWMON_GLOB = "/sys/class/hwmon/hwmon*"
ALERT_EVERY_S = 3600
NO_DRIVER = (
    "no it87 hwmon device (module not loaded or chip not recognised): fans are left to the firmware"
)


def log(msg: str) -> None:
    print(msg, flush=True)


def notify(state: str) -> None:
    """sd_notify() without libsystemd: one datagram to $NOTIFY_SOCKET."""
    addr = os.environ.get("NOTIFY_SOCKET")
    if not addr:
        return
    if addr.startswith("@"):  # abstract socket
        addr = "\0" + addr[1:]
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
            s.connect(addr)
            s.sendall(state.encode())
    except OSError:
        pass


def read_text(path: str) -> Optional[str]:
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return None


def read_int(path: str) -> Optional[int]:
    text = read_text(path)
    try:
        return int(text) if text is not None else None
    except ValueError:
        return None


def write_value(path: str, value: int) -> None:
    with open(path, "w") as f:
        f.write(str(value))


def find_it87() -> Optional[str]:
    dirs = sorted(glob.glob(IT87_GLOB))
    return dirs[0] if dirs else None


def hwmons(name: str):
    for d in sorted(glob.glob(HWMON_GLOB)):
        if read_text(d + "/name") == name:
            yield d


def cpu_temp() -> Optional[float]:
    """coretemp "Package id 0" in degC, else the hottest core; None if there is no coretemp."""
    for d in hwmons("coretemp"):
        package = hottest = None
        for inp in sorted(glob.glob(d + "/temp*_input")):
            raw = read_int(inp)
            if raw is None:
                continue
            t = raw / 1000.0
            hottest = t if hottest is None else max(hottest, t)
            if read_text(inp[: -len("_input")] + "_label") == "Package id 0":
                package = t
        t = package if package is not None else hottest
        if t is not None:
            return t
    return None


def hdd_temps() -> Optional[List[Optional[float]]]:
    """One entry per drivetemp sensor (None = unreadable); None if there are no sensors.
    fancurve treats a single unreadable disk like no data at all: it may be the hot one."""
    out: List[Optional[float]] = []
    for d in hwmons("drivetemp"):
        raw = read_int(d + "/temp1_input")
        out.append(None if raw is None else raw / 1000.0)
    return out or None


def nvme_temps() -> Optional[List[Optional[float]]]:
    """One entry per NVMe drive (hwmon "nvme"): the Composite temperature, which is what the
    drive throttles on, not the extra "Sensor N" ones; temp1 if no label says Composite. None
    entries are unreadable drives, None is no drives at all (both mean full speed)."""
    out: List[Optional[float]] = []
    for d in hwmons("nvme"):
        raw = None
        for label in sorted(glob.glob(d + "/temp*_label")):
            if read_text(label) == "Composite":
                raw = read_int(label[: -len("_label")] + "_input")
                break
        else:
            raw = read_int(d + "/temp1_input")
        out.append(None if raw is None else raw / 1000.0)
    return out or None


def failsafe(base: Optional[str] = None) -> bool:
    """Full speed on every channel. Never raises. True if every channel took the write."""
    base = base or find_it87()
    if base is None:
        return False
    ok = True
    for ch in fc.CHANNELS:
        try:
            write_value(f"{base}/pwm{ch}_enable", 1)
            write_value(f"{base}/pwm{ch}", fc.PWM_MAX)
        except OSError:
            try:
                # "No control": the chip runs the fan flat out.
                write_value(f"{base}/pwm{ch}_enable", 0)
            except OSError:
                ok = False
    return ok


class State:
    """What the loop remembers between cycles."""

    def __init__(self) -> None:
        self.duty: Dict[int, int] = {}  # channel -> duty applied last cycle
        self.mode: Dict[int, str] = {}  # channel -> last observed pwmN_enable class
        self.shown: Optional[tuple] = None  # duties of the last logged status line


def mode_class(raw: Optional[int]) -> str:
    """Classify a pwmN_enable read-back. The IT8613E reads 0 ("no control") while a manual duty
    of 255 is set and 1 for any other manual duty, so BOTH mean we are in charge. Only an
    automatic mode (2, or anything else) or an unreadable file means firmware took over."""
    if raw in (0, 1):
        return "manual"
    if raw is None:
        return "unreadable"
    return "automatic"


def apply(base: str, want: Dict[int, int], state: State, refresh: bool) -> None:
    """Write the duties that changed (or all of them on a refresh). Switches a channel back to
    manual mode when it is automatic or unreadable, and says so once per transition, not once
    per cycle. Raises OSError if a write fails."""
    for ch, duty in want.items():
        seen = mode_class(read_int(f"{base}/pwm{ch}_enable"))
        retake = seen != "manual"
        if retake:
            if state.mode.get(ch) != seen:
                log(f"pwm{ch}_enable is {seen}, taking over")
            write_value(f"{base}/pwm{ch}_enable", 1)
        state.mode[ch] = seen
        if retake or refresh or state.duty.get(ch) != duty:
            write_value(f"{base}/pwm{ch}", duty)


def describe(
    cpu: Optional[float],
    hdd: Optional[List[Optional[float]]],
    nvme: Optional[List[Optional[float]]],
) -> str:
    def t(x: Optional[float]) -> str:
        return "?" if x is None else f"{x:.0f}"

    def many(xs: Optional[List[Optional[float]]]) -> str:
        return "?" if xs is None else "/".join(t(x) for x in xs)

    return f"cpu={t(cpu)}C hdd={many(hdd)}C nvme={many(nvme)}C"


def sensor_fault(
    cpu: Optional[float],
    hdd: Optional[List[Optional[float]]],
    nvme: Optional[List[Optional[float]]],
) -> Optional[str]:
    """Why the plan runs fans at full speed for want of a reading (fancurve's "unknown"), or None.
    Heat is not a fault: the safety net at 55/90 degC is the curves doing their job."""
    unknown = [
        name
        for name, ok in (
            ("CPU", fc.plausible(cpu) is not None),
            ("HDD", fc.known(hdd) is not None),
            ("NVMe", fc.known(nvme) is not None),
        )
        if not ok
    ]
    if not unknown:
        return None
    fans = "all fans" if "CPU" in unknown else "system fans"
    return f"{'/'.join(unknown)} temperature unreadable, {fans} at full speed: {describe(cpu, hdd, nvme)}"


def step(base: str, state: State, cycle: int) -> Optional[str]:
    """One control cycle: read the sensors, plan, ramp, write, log a changed status. Returns the
    sensor fault that forced full speed, if any (see sensor_fault)."""
    cpu = cpu_temp()
    hdd = hdd_temps()
    nvme = nvme_temps()
    notify("WATCHDOG=1")  # sensor reads can be slow on a struggling disk
    want = {
        ch: fc.ramp(state.duty.get(ch), target)
        for ch, target in fc.plan(cpu, hdd, nvme).items()
    }
    apply(base, want, state, refresh=(cycle % REFRESH_EVERY == 0))
    state.duty = want
    shown = tuple(want[ch] for ch in fc.CHANNELS)
    if shown != state.shown:
        state.shown = shown
        rpm = " ".join(
            f"fan{ch}={read_int(f'{base}/fan{ch}_input')}" for ch in fc.CHANNELS
        )
        pwm = " ".join(f"pwm{ch}={want[ch]}" for ch in fc.CHANNELS)
        log(f"{describe(cpu, hdd, nvme)} -> {pwm} ({rpm} rpm)")
        notify(f"STATUS={describe(cpu, hdd, nvme)} {pwm}")
    return sensor_fault(cpu, hdd, nvme)


class Alerter:
    """Pushes "fans in fail-safe" once per episode (fault seen after a cycle without one), and at
    most once every `every` seconds across episodes and daemon restarts (`stamp` holds the
    CLOCK_MONOTONIC time of the last push; /run is cleared at boot, like that clock). Never raises
    and never waits for the push: a hung or failing nas-notify must not hold up fan control."""

    TITLE = "NAS fans: fail-safe"

    def __init__(
        self,
        command: Optional[str],
        stamp: Optional[str],
        every: float = ALERT_EVERY_S,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self.command = command
        self.stamp = stamp
        self.every = every
        self.clock = clock
        self.in_episode = False
        self.children: List[subprocess.Popen] = []
        self.last = self._read_stamp()

    def _read_stamp(self) -> Optional[float]:
        if not self.stamp:
            return None
        try:
            with open(self.stamp) as f:
                return float(f.read().strip())
        except (OSError, ValueError):
            return None

    def _write_stamp(self, t: float) -> None:
        if not self.stamp:
            return
        try:
            with open(self.stamp + ".tmp", "w") as f:
                f.write(f"{t}\n")
            os.replace(self.stamp + ".tmp", self.stamp)
        except OSError as exc:
            log(f"alert stamp not written: {exc}")

    def update(self, fault: Optional[str]) -> None:
        """Once per control cycle, with that cycle's fault (None: everything readable)."""
        self.children = [c for c in self.children if c.poll() is None]  # reap finished pushes
        if fault is None:
            self.in_episode = False
            return
        if self.in_episode:
            return
        self.in_episode = True
        now = self.clock()
        if self.last is not None and 0 <= now - self.last < self.every:
            log(f"fail-safe alert not pushed (one an hour at most): {fault}")
            return
        self.last = now
        self._write_stamp(now)
        if not self.command:
            return
        try:
            self.children.append(
                subprocess.Popen(
                    [self.command, self.TITLE, fault],
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                )
            )
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            log(f"fail-safe alert not pushed: {type(exc).__name__}: {exc}")


class Controller:
    """The control loop's body, one cycle per tick() (run() paces it; the tests drive it)."""

    def __init__(self, alerter: Alerter) -> None:
        self.state = State()
        self.problem: Optional[str] = None  # driver/control problem, logged once per change
        self.alerter = alerter

    def tick(self, cycle: int) -> None:
        fault: Optional[str]
        base = find_it87()
        if base is None:
            if NO_DRIVER != self.problem:
                log(NO_DRIVER)
                notify("STATUS=" + NO_DRIVER)
            self.problem, self.state = NO_DRIVER, State()
            fault = NO_DRIVER
        else:
            try:
                fault = step(base, self.state, cycle)
                if self.problem is not None:
                    log("recovered")
                    self.problem = None
            except Exception as exc:  # noqa: BLE001 - any failure means full speed
                msg = f"control error, fans to full speed: {type(exc).__name__}: {exc}"
                if msg != self.problem:
                    log(msg)
                    notify("STATUS=" + msg)
                self.problem = msg
                failsafe(base)
                self.state.duty = {ch: fc.PWM_MAX for ch in fc.CHANNELS}
                self.state.shown = None
                fault = msg
        # After the fail-safe write, and never able to break the loop.
        try:
            self.alerter.update(fault)
        except Exception as exc:  # noqa: BLE001
            log(f"fail-safe alert failed: {type(exc).__name__}: {exc}")


def run() -> int:
    def on_term(signum, frame):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)

    controller = Controller(
        Alerter(os.environ.get("NAS_NOTIFY"), os.environ.get("NAS_FANS_ALERT_STAMP"))
    )
    ready = False
    cycle = 0
    next_t = time.monotonic()
    try:
        while True:
            controller.tick(cycle)
            if not ready:
                notify("READY=1")
                ready = True
            notify("WATCHDOG=1")
            cycle += 1
            next_t = max(next_t + INTERVAL_S, time.monotonic())
            time.sleep(max(0.0, next_t - time.monotonic()))
    finally:
        # SIGTERM, SIGINT, or a crash: leave the fans fast. ExecStopPost repeats this.
        failsafe()
        log("stopped, fans left at full speed")


def main(argv: List[str]) -> int:
    if "--failsafe" in argv:
        ok = failsafe()
        log("failsafe: all channels at full speed" if ok else "failsafe: not every channel took the write")
        return 0  # ExecStopPost must not turn a stop into a failure
    return run()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
