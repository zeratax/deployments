import tempfile
import unittest

from history import DAY, FIVE, HOUR, History

T = 1_800_000_000 // DAY * DAY  # a round moment


def data(cpu=10, rx=(100,) * 56, battery=False, used=1000, services=(("a", 4, 500),)):
    return {"host": {"cpu": cpu, "ram": 2000, "disks": [{"name": "Disk", "used": used}]}, "net": {"step": 5, "received": list(rx), "sent": [7] * 56},
            "ups": {"watts": 60, "charge": 100, "onBattery": battery}, "services": [{"id": i, "cpu": c, "ram": r} for i, c, r in services]}


class Recording(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = folder.name + "/h.sqlite"
        self.h = History(self.path, 31)
        self.addCleanup(lambda: self.h.db.close())

    def feed(self, start, end, step=4, **kw):
        for t in range(start, end, step):
            self.h.add(t, data(**kw))

    def test_minutes_averages_and_peaks(self):
        self.feed(T, T + 600, cpu=10)
        self.feed(T + 600, T + 660, cpu=70)
        self.feed(T + 660, T + 1200, cpu=10)
        got = self.h.host(["cpu"], "1h", T + 1200)
        self.assertEqual((got["step"], got["until"] - got["since"], got["first"]), (60, 3660, T))
        self.assertEqual(len(got["points"]), 19)  # the last minute isn't over
        self.assertGreater(got["peak"][0], 60)
        self.assertLess(got["average"][0], 15)

    def test_looked_at_once_a_minute_the_line_still_counts_all_of_it(self):
        self.feed(T, T + 600, 60, rx=[0] * 44 + [600] + [0] * 11)
        self.assertEqual(self.h.host(["rx", "tx"], "1h", T + 600)["average"], (50, 7))

    def test_a_gap_stays_a_gap(self):
        self.feed(T, T + 300)
        self.feed(T + 1500, T + 1800)
        minutes = [p[0] - T for p in self.h.host(["cpu"], "1h", T + 1800)["points"]]
        self.assertEqual([m for m in minutes if 300 < m < 1500], [])
        self.assertIn(1560, minutes)

    def test_who_slept_used_nothing(self):
        self.feed(T, T + 2 * FIVE + 4, services=(("a", 4, 500), ("b", 8, 100)))
        self.feed(T + 2 * FIVE + 4, T + 4 * FIVE + 4, services=(("a", 4, 500), ("b", None, None)))
        by = self.h.by_service("cpu", "1h", T + 4 * FIVE)
        self.assertAlmostEqual(by["a"], 4)
        self.assertTrue(3 < by["b"] < 5, by)

    def test_power_cuts(self):
        self.feed(T, T + 600)
        self.feed(T + 600, T + 840, battery=True)
        self.feed(T + 840, T + 1200)
        self.h.host(["watts"], "1h", T + 1200)
        (start, minutes), = self.h.cuts("1h", T + 1200)
        self.assertTrue(T + 540 <= start <= T + 660 and 4 <= minutes <= 5, (start, minutes))

    def test_survives_a_restart_and_forgets(self):
        self.feed(T, T + 130)
        self.h.stop()
        again = History(self.path, 31)
        self.assertEqual(len(again.host(["cpu"], "1h", T + 200)["points"]), 2)
        again.forget(T + 32 * DAY)
        self.assertIsNone(again.host(["cpu"], "1h", T + 200)["first"])
        again.db.close()

    def test_growth_takes_three_days(self):
        with self.h.db:
            self.h.db.executemany("INSERT INTO disk VALUES (?,?,?)", [(T + i * HOUR, "Disk", 1000 + i) for i in range(71)])
        self.assertIsNone(self.h.growth("Disk"))
        self.assertIsNone(self.h.growth("Other"))
        with self.h.db:
            self.h.db.execute("INSERT INTO disk VALUES (?,?,?)", (T + 72 * HOUR, "Disk", 1072))
        self.assertAlmostEqual(self.h.growth("Disk"), 168)


if __name__ == "__main__":
    unittest.main()
