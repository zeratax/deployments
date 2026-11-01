"""Unit tests for fancurve.py (pure logic; no hardware). Run by fans-test.nix."""

import unittest

import fancurve as fc

COOL_NVME = [40.0]  # asks for nothing: the NVMe curve starts at 60 degC


class CurvePoints(unittest.TestCase):
    """The UGOS table points come out unchanged (after the floor)."""

    def test_cpu_fan_points(self):
        for temp, pwm in ((38, 70), (55, 130), (75, 210), (90, 230)):
            self.assertEqual(fc.cpu_fan_pwm(temp), pwm, f"CPU {temp} degC")

    def test_system_fan_hdd_points(self):
        # CPU and NVMe cold (no demand) so only the HDD curve counts.
        # 35 degC -> 64 in UGOS's table, which is below the floor of 70.
        for temp, pwm in ((35, 70), (43, 130), (48, 210), (55, 230)):
            self.assertEqual(fc.system_fan_pwm([temp], 40, COOL_NVME), pwm, f"HDD {temp} degC")

    def test_system_fan_cpu_points(self):
        # HDD and NVMe cold so only the CPU-driven curve counts.
        self.assertEqual(fc.system_fan_pwm([30], 65, COOL_NVME), 135)
        self.assertEqual(fc.system_fan_pwm([30], 90, COOL_NVME), 210)

    def test_system_fan_nvme_points(self):
        for temp, pwm in ((60, 130), (70, 210), (78, 255)):
            self.assertEqual(fc.system_fan_pwm([30], 40, [temp]), pwm, f"NVMe {temp} degC")


class Interpolation(unittest.TestCase):
    def test_linear_between_points(self):
        self.assertEqual(fc.cpu_fan_pwm(46.5), 100)  # halfway 70..130
        self.assertEqual(fc.cpu_fan_pwm(65), 170)  # halfway 130..210
        self.assertAlmostEqual(fc.interpolate(fc.HDD_FAN_CURVE, 39), 97.0)  # 64 + 66 * 4/8
        self.assertEqual(fc.system_fan_pwm([39], 40, COOL_NVME), 95)  # 97 -> multiple of 5
        self.assertEqual(fc.system_fan_pwm([30], 77.5, COOL_NVME), 175)  # 135 + 75 * 12.5/25 = 172.5
        self.assertEqual(fc.system_fan_pwm([30], 40, [65]), 170)  # halfway 130..210

    def test_held_flat_below_the_first_point(self):
        self.assertEqual(fc.cpu_fan_pwm(20), 70)
        self.assertEqual(fc.system_fan_pwm([20], 20, COOL_NVME), 70)

    def test_cpu_and_nvme_ask_nothing_of_the_system_fans_below_their_first_point(self):
        self.assertIsNone(fc.cpu_sysfan_demand(64.9))
        self.assertEqual(fc.system_fan_pwm([30], 64.9, COOL_NVME), 70)
        self.assertEqual(fc.system_fan_pwm([30], 65, COOL_NVME), 135)
        self.assertIsNone(fc.curve_demand(fc.NVME_FAN_CURVE, 59.9))
        self.assertEqual(fc.system_fan_pwm([30], 40, [59.9]), 70)
        self.assertEqual(fc.system_fan_pwm([30], 40, [60]), 130)

    def test_curves_never_get_slower_when_it_gets_hotter(self):
        for curve in (
            fc.CPU_FAN_CURVE,
            fc.HDD_FAN_CURVE,
            fc.CPU_SYSFAN_CURVE,
            fc.NVME_FAN_CURVE,
        ):
            prev = -1.0
            for tenth in range(0, 1300):
                now = fc.interpolate(curve, tenth / 10.0)
                self.assertGreaterEqual(now, prev)
                prev = now


class SafetyNet(unittest.TestCase):
    """At 90 degC CPU or 55 degC hottest disk every channel runs flat out."""

    ALL_MAX = {2: 255, 3: 255, 4: 255}

    def test_cpu_at_the_limit(self):
        self.assertEqual(fc.plan(90, [35], COOL_NVME), self.ALL_MAX)
        self.assertEqual(fc.plan(95, [35], COOL_NVME), self.ALL_MAX)
        self.assertNotEqual(fc.plan(89.9, [35], COOL_NVME), self.ALL_MAX)

    def test_hottest_disk_at_the_limit(self):
        self.assertEqual(fc.plan(40, [38, 55, 40, 41], COOL_NVME), self.ALL_MAX)
        self.assertNotEqual(fc.plan(40, [38, 54.9, 40, 41], COOL_NVME), self.ALL_MAX)

    def test_covers_a_wrong_channel_map(self):
        # A hot disk must also move the channel we believe is the CPU fan, and a hot CPU the
        # channels we believe are the bay fans: if the map is wrong, the right fan still gets it.
        hot_disk = fc.plan(40, [56], COOL_NVME)
        self.assertEqual(hot_disk[fc.CPU_CHANNEL], 255)
        hot_cpu = fc.plan(91, [35], COOL_NVME)
        for ch in fc.SYSTEM_CHANNELS:
            self.assertEqual(hot_cpu[ch], 255)

    def test_a_readable_hot_disk_counts_even_if_another_disk_is_unreadable(self):
        self.assertEqual(fc.plan(40, [None, 56], COOL_NVME), self.ALL_MAX)

    def test_unreadable_disks_alone_do_not_trip_it(self):
        # The bay fans go to 255 (unknown disk temperature) but the CPU fan keeps its curve.
        plan = fc.plan(40, [None], COOL_NVME)
        self.assertEqual(plan[2], fc.cpu_fan_pwm(40))
        self.assertEqual((plan[3], plan[4]), (255, 255))

    def test_a_hot_nvme_is_handled_by_its_own_curve_not_the_net(self):
        plan = fc.plan(40, [35], [78])
        self.assertEqual((plan[3], plan[4]), (255, 255))
        self.assertEqual(plan[2], fc.cpu_fan_pwm(40))


class Floors(unittest.TestCase):
    def test_no_channel_ever_below_the_floor_or_above_255(self):
        for cpu in [x / 2 for x in range(-20, 261)]:
            for disks in ([25], [35], [47.5], [60], [20, 55]):
                for nvme in ([30], [62], [75], [90]):
                    plan = fc.plan(cpu, disks, nvme)
                    self.assertEqual(sorted(plan), [2, 3, 4])
                    for ch, pwm in plan.items():
                        self.assertIsInstance(pwm, int)
                        self.assertGreaterEqual(pwm, fc.PWM_FLOOR, f"ch{ch} {cpu} {disks} {nvme}")
                        self.assertLessEqual(pwm, fc.PWM_MAX)

    def test_clamp_and_quantize(self):
        self.assertEqual(fc.clamp_pwm(0), fc.PWM_FLOOR)
        self.assertEqual(fc.clamp_pwm(-50), fc.PWM_FLOOR)
        self.assertEqual(fc.clamp_pwm(1000), 255)
        self.assertEqual(fc.quantize(0), fc.PWM_FLOOR)
        self.assertEqual(fc.quantize(132), 130)
        self.assertEqual(fc.quantize(133), 135)
        self.assertEqual(fc.quantize(254), 255)
        self.assertEqual(fc.quantize(300), 255)

    def test_floor_is_a_real_duty(self):
        # 70/255 is about 27 %: above UGOS's own floor (~25 %) and the stall point (~20 %).
        self.assertGreaterEqual(fc.PWM_FLOOR / 255, 0.25)


class SystemFansTakeTheMaximum(unittest.TestCase):
    def test_hottest_disk_counts(self):
        self.assertEqual(
            fc.system_fan_pwm([36, 44, 38, 40], 40, COOL_NVME),
            fc.system_fan_pwm([44], 40, COOL_NVME),
        )

    def test_hdd_wins_when_it_asks_for_more(self):
        # HDD 54 -> 210 + 20 * 6/7 = 227; CPU 70 -> 135 + 75 * 5/25 = 150; NVMe 62 -> 146
        self.assertEqual(fc.system_fan_pwm([54], 70, [62]), 225)

    def test_cpu_wins_when_it_asks_for_more(self):
        # HDD 35 -> floor; CPU 80 -> 135 + 75 * 15/25 = 180; NVMe 62 -> 146
        self.assertEqual(fc.system_fan_pwm([35], 80, [62]), 180)

    def test_nvme_wins_when_it_asks_for_more(self):
        # HDD 35 -> floor; CPU 70 -> 150; NVMe 72 -> 210 + 45 * 2/8 = 221.25
        self.assertEqual(fc.system_fan_pwm([35], 70, [72]), 220)

    def test_hottest_nvme_counts(self):
        self.assertEqual(
            fc.system_fan_pwm([30], 40, [42, 70]), fc.system_fan_pwm([30], 40, [70])
        )

    def test_both_system_fans_share_one_duty(self):
        plan = fc.plan(70, [45, 41, 39, 43], [50])
        self.assertEqual(plan[3], plan[4])
        self.assertEqual(plan[3], fc.system_fan_pwm([45, 41, 39, 43], 70, [50]))

    def test_cpu_fan_does_not_follow_the_disks_or_the_nvme(self):
        self.assertEqual(fc.plan(40, [50], [70])[2], fc.cpu_fan_pwm(40))
        self.assertEqual(fc.plan(40, [50], COOL_NVME)[3], 215)  # 210 + 20 * 2/7 = 215.7


class MissingOrBogusSensors(unittest.TestCase):
    def test_no_hdd_temperatures_means_full_speed_on_the_system_fans(self):
        self.assertEqual(fc.system_fan_pwm(None, 40, COOL_NVME), 255)
        self.assertEqual(fc.system_fan_pwm([], 40, COOL_NVME), 255)

    def test_one_unreadable_disk_means_full_speed(self):
        self.assertEqual(fc.system_fan_pwm([35, None, 36, 35], 40, COOL_NVME), 255)

    def test_no_nvme_temperature_means_full_speed_on_the_system_fans(self):
        self.assertEqual(fc.system_fan_pwm([35], 40, None), 255)
        self.assertEqual(fc.system_fan_pwm([35], 40, []), 255)
        self.assertEqual(fc.system_fan_pwm([35], 40, [41, None]), 255)

    def test_no_cpu_temperature_means_full_speed_everywhere(self):
        self.assertEqual(fc.cpu_fan_pwm(None), 255)
        self.assertEqual(fc.system_fan_pwm([35], None, COOL_NVME), 255)
        self.assertEqual(fc.plan(None, [35], COOL_NVME), {2: 255, 3: 255, 4: 255})

    def test_nothing_known_at_all(self):
        self.assertEqual(fc.plan(None, None, None), {2: 255, 3: 255, 4: 255})

    def test_cpu_known_but_the_rest_missing_keeps_the_cpu_fan_normal(self):
        plan = fc.plan(46.5, None, None)
        self.assertEqual(plan[2], 100)
        self.assertEqual((plan[3], plan[4]), (255, 255))

    def test_implausible_readings_are_unknown(self):
        for bad in (None, 0, -3, 4.9, 131, 1e9, float("nan")):
            self.assertIsNone(fc.plausible(bad), bad)
        self.assertEqual(fc.plausible(41.5), 41.5)
        self.assertEqual(fc.cpu_fan_pwm(0), 255)  # a 0 degC CPU is a dead sensor, not a cold CPU
        self.assertEqual(fc.system_fan_pwm([0], 40, COOL_NVME), 255)
        self.assertEqual(fc.system_fan_pwm([35], 40, [0]), 255)


class Ramp(unittest.TestCase):
    def test_up_is_immediate(self):
        self.assertEqual(fc.ramp(70, 230), 230)
        self.assertEqual(fc.ramp(None, 100), 100)

    def test_down_is_limited_per_cycle(self):
        self.assertEqual(fc.ramp(255, 70), 250)
        self.assertEqual(fc.ramp(100, 98), 98)
        self.assertEqual(fc.ramp(100, 70, max_down=10), 90)

    def test_never_undershoots_the_target(self):
        duty = 255
        for _ in range(100):
            duty = fc.ramp(duty, 120)
        self.assertEqual(duty, 120)


if __name__ == "__main__":
    unittest.main()
