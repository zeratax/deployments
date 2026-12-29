import os
import tempfile
import unittest

import space


class Counting(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = folder.name

    def file(self, path, kb):
        path = os.path.join(self.root, path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(os.urandom(kb * 1024))
        return path

    def test_a_second_name_counts_for_the_library(self):
        for film in ("A", "B"):  # whichever the disk lists first
            os.makedirs(f"{self.root}/Media/torrents", exist_ok=True)
            os.link(self.file(f"Media/Movies/{film}/deep/er/{film}.mkv", 64), f"{self.root}/Media/torrents/{film}.mkv")
        self.file("Media/torrents/only.mkv", 32)
        self.file("Snapshots/old/A.mkv", 64)
        os.symlink("/", f"{self.root}/Media/everything")
        sizes, files = space.count(self.root, {f"{self.root}/Snapshots"}, [f"{self.root}/Media/torrents"])
        self.assertLess(sizes.pop(("Media", "everything")), 8192)  # the link itself
        sizes = {k: round(v / 1024) for k, v in sizes.items() if v}
        self.assertEqual(sizes, {("Media", "Movies", "A"): 64, ("Media", "Movies", "B"): 64, ("Media", "torrents", "only.mkv"): 32})
        self.assertEqual(files, 6)

    def test_biggest_first_and_the_small_ones_as_one(self):
        sizes = {("a", "x", str(i)): i for i in range(space.MOST[2] + 6)} | {("b",): 7, ("empty",): 0, ("a", "\udcff"): 1}
        (a, asize, inside), b = space.tree(sizes)
        self.assertEqual((a, asize, b), ("a", sum(range(606)) + 1, ["b", 7, []]))
        x, odd = inside
        self.assertEqual((x[0], x[2][0], x[2][-1], len(x[2])), ("x", ["605", 605, []], ["", 1 + 2 + 3 + 4 + 5, 5], 601))
        self.assertEqual(odd, ["?", 1, []])

    def test_other_mounts(self):
        table = self.file("table", 0)
        with open(table, "w") as f:
            f.write("1 0 0:1 / / rw - btrfs /dev/x rw\n2 1 0:2 / /pool rw - btrfs /dev/y rw\n3 2 0:3 / /pool/docker/a\\040b/merged rw - overlay o rw\n4 1 0:4 / /pools rw - tmpfs t rw\n")
        self.assertEqual(space.mounts("/pool", table), {"/pool/docker/a b/merged"})
        self.assertEqual(space.mounts("/", table), {"/pool", "/pool/docker/a b/merged", "/pools"})


if __name__ == "__main__":
    unittest.main()
