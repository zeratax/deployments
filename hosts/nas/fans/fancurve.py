"""Fan curves for the UGREEN DXP8800 Plus (ITE IT8613E, it87 hwmon).

Pure functions only (no I/O) so they can be unit-tested without hardware: see fans-test.nix.
The daemon in fanctl.py does the sysfs reads and writes.

The CPU and HDD curve tables are UGOS's own (/etc/default/dxp8800.conf on the box), as
(temperature in degC, pwm duty 0..255) points with linear interpolation in between. The NVMe
curve and the safety net are ours. UNVERIFIED ON HARDWARE, see fans.nix.
"""

from __future__ import annotations

import math
from typing import Dict, List, Optional, Sequence, Tuple

PWM_MAX = 255

# UGOS floors the duty at about 25 % and the case fans stall near 20 %. Never command less than
# this on any channel, so a fan can never stop. 70/255 = 27 %.
PWM_FLOOR = 70

# Targets are rounded to multiples of this, so the fans do not chase every degree.
PWM_STEP = 5

# Slowest allowed ramp down per control cycle. Ramp up is always immediate.
RAMP_DOWN_PER_CYCLE = 5

# A reading outside this window is a sensor fault, not a temperature (a drive in a weird power
# state can report 0). Treated as "unknown", which means full speed.
PLAUSIBLE_MIN_C = 5.0
PLAUSIBLE_MAX_C = 130.0

# Safety net: at or above either limit EVERY channel goes to full speed. The curves reach 230
# at these points anyway; this also covers a wrong channel map (a "CPU fan" that is really a
# case fan, say), where the right fan would otherwise never be asked for more.
PANIC_CPU_C = 90.0
PANIC_HDD_C = 55.0

Curve = Tuple[Tuple[float, float], ...]

# CPU fan (pwm2), driven by the coretemp package temperature.
CPU_FAN_CURVE: Curve = ((38, 70), (55, 130), (75, 210), (90, 230))

# System (bay) fans (pwm3 + pwm4, always one shared duty), driven by the hottest HDD.
# The first point (64) is below PWM_FLOOR and gets clamped.
HDD_FAN_CURVE: Curve = ((35, 64), (43, 130), (48, 210), (55, 230))

# The same system fans, but driven by the CPU: "never below this". Only specified from 65 degC
# up; below that the CPU asks for nothing.
CPU_SYSFAN_CURVE: Curve = ((65, 135), (90, 210))

# And by the NVMe drives' composite temperature (the WD SN850X runs hot; ours, not UGOS's).
# Nothing is asked below 60 degC.
NVME_FAN_CURVE: Curve = ((60, 130), (70, 210), (78, 255))

# hwmon channel -> role. There is no pwm1/fan1 on this board.
CPU_CHANNEL = 2
SYSTEM_CHANNELS = (3, 4)
CHANNELS = (CPU_CHANNEL,) + SYSTEM_CHANNELS


def interpolate(curve: Curve, temp: float) -> float:
    """Duty demanded by `curve` at `temp`: linear between points, held flat beyond both ends."""
    if temp <= curve[0][0]:
        return float(curve[0][1])
    for (t0, p0), (t1, p1) in zip(curve, curve[1:]):
        if temp <= t1:
            return p0 + (p1 - p0) * (temp - t0) / (t1 - t0)
    return float(curve[-1][1])


def curve_demand(curve: Curve, temp: float) -> Optional[float]:
    """Like interpolate(), but None below the first point (the sensor asks for nothing)."""
    if temp < curve[0][0]:
        return None
    return interpolate(curve, temp)


def clamp_pwm(value: float, floor: int = PWM_FLOOR) -> int:
    """Integer duty within [floor, 255]."""
    return max(floor, min(PWM_MAX, math.floor(value + 0.5)))


def quantize(value: float, step: int = PWM_STEP) -> int:
    """Round half up to a multiple of `step`, then clamp to [PWM_FLOOR, 255]. (Python's own
    round() goes half to even, which would make 172.5 and 177.5 land on different sides.)"""
    return clamp_pwm(math.floor(value / step + 0.5) * step)


def plausible(temp_c: Optional[float]) -> Optional[float]:
    """The temperature if it can be real, else None (= unknown)."""
    if temp_c is None or isinstance(temp_c, bool) or math.isnan(temp_c):
        return None
    if not (PLAUSIBLE_MIN_C <= temp_c <= PLAUSIBLE_MAX_C):
        return None
    return float(temp_c)


def known(temps: Optional[Sequence[Optional[float]]]) -> Optional[List[float]]:
    """All the readings if there is at least one and every one is plausible, else None. One bad
    reading makes the whole set unknown: it may be the hot one."""
    if not temps:
        return None
    out = [plausible(t) for t in temps]
    if any(t is None for t in out):
        return None
    return [t for t in out if t is not None]


def cpu_fan_pwm(cpu_c: Optional[float]) -> int:
    """Duty for the CPU fan. Unknown CPU temperature -> full speed."""
    cpu_c = plausible(cpu_c)
    if cpu_c is None:
        return PWM_MAX
    return quantize(interpolate(CPU_FAN_CURVE, cpu_c))


def cpu_sysfan_demand(cpu_c: float) -> Optional[float]:
    """Duty the CPU demands from the system fans, or None below the first curve point."""
    return curve_demand(CPU_SYSFAN_CURVE, cpu_c)


def system_fan_pwm(
    hdd_c: Optional[Sequence[Optional[float]]],
    cpu_c: Optional[float],
    nvme_c: Optional[Sequence[Optional[float]]],
) -> int:
    """Shared duty for both system fans: the largest of the HDD curve (hottest disk), the
    CPU-driven curve and the NVMe curve (hottest drive). Any input unknown -> full speed."""
    disks = known(hdd_c)
    nvme = known(nvme_c)
    cpu = plausible(cpu_c)
    if disks is None or nvme is None or cpu is None:
        return PWM_MAX
    demand = interpolate(HDD_FAN_CURVE, max(disks))
    for extra in (cpu_sysfan_demand(cpu), curve_demand(NVME_FAN_CURVE, max(nvme))):
        if extra is not None:
            demand = max(demand, extra)
    return quantize(demand)


def panic(cpu_c: Optional[float], hdd_c: Optional[Sequence[Optional[float]]]) -> bool:
    """True if the CPU or the hottest readable disk is at its safety limit."""
    cpu = plausible(cpu_c)
    disks = [t for t in (plausible(x) for x in (hdd_c or ())) if t is not None]
    return (cpu is not None and cpu >= PANIC_CPU_C) or (
        bool(disks) and max(disks) >= PANIC_HDD_C
    )


def plan(
    cpu_c: Optional[float],
    hdd_c: Optional[Sequence[Optional[float]]],
    nvme_c: Optional[Sequence[Optional[float]]],
) -> Dict[int, int]:
    """Target duty per hwmon channel (2 = CPU fan, 3 and 4 = system fans)."""
    if panic(cpu_c, hdd_c):
        return {ch: PWM_MAX for ch in CHANNELS}
    system = system_fan_pwm(hdd_c, cpu_c, nvme_c)
    out = {CPU_CHANNEL: cpu_fan_pwm(cpu_c)}
    out.update({ch: system for ch in SYSTEM_CHANNELS})
    return out


def ramp(previous: Optional[int], target: int, max_down: int = RAMP_DOWN_PER_CYCLE) -> int:
    """Go up at once, come down at most `max_down` per cycle (no hunting on load bursts)."""
    if previous is None or target >= previous:
        return target
    return max(target, previous - max_down)
