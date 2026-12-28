import ipaddress
import json
import os
import tempfile
import unittest

import traffic
from traffic import Names, Net, Place, Store, Table, parse_flow, parse_sockets, unit

ip = ipaddress.ip_address
CFG = {
    "services": [s | {"successor": []} for s in [
        {"name": "Caddy", "units": ["caddy.service"], "userUnits": [], "containers": []},
        {"name": "Vault sync", "units": [], "userUnits": ["atlas-sync.service"], "containers": []},
        {"name": "Sonarr", "units": [], "userUnits": [], "containers": ["sonarr"]},
        {"name": "VPN", "units": [], "userUnits": [], "containers": ["gluetun"]},
        {"name": "qBittorrent", "units": [], "userUnits": [], "containers": ["qbittorrent"]},
    ]],
    "unitNames": {"nas-ddns.service": "DNS updates"},
    "addresses": {"10.77.2.2": "VM: Archive Browser"},
    "sites": {"media.example.org": "Jellyfin"},
    "vpnContainer": "gluetun",
    "torrents": "qBittorrent",
}


def line(src, dst, sport, dport, up=0, down=0, proto="tcp", state="ESTABLISHED ", flags="[ASSURED] ", back=None, event="", ident=7,
         packets=(9, 9)):
    """As `conntrack -o extended,id` prints it. `back`: the reply's source, where NAT sends it elsewhere."""
    v = 6 if ":" in src else 4
    l3 = f"ipv{v}     {'10' if v == 6 else '2'} "
    num = {"tcp": 6, "udp": 17}[proto]
    timeout = "" if event == "DESTROY" else "431999 "
    e = f"[{event}] ".rjust(11) if event else ""
    return (f"{e}{l3}{proto}      {num} {timeout}{state}src={src} dst={dst} sport={sport} dport={dport} packets={packets[0]} bytes={up} "
            f"src={back or dst} dst=192.168.178.161 sport={dport} dport={sport} packets={packets[1]} bytes={down} {flags}mark=0 use=1 id={ident}")


def table(cfg=CFG):
    net = Net("/nonexistent")
    net.own = {ipaddress.ip_network("2a02:db8:1:2::/64")}
    net.addresses = {ip("192.168.178.161")}
    names = Names(cfg)
    names.containers({
        "sonarr": {"id": "a" * 64, "ips": ["172.25.0.7"]},
        "gluetun": {"id": "b" * 64, "ips": ["172.25.0.2"]},
        "qbittorrent": {"id": "c" * 64, "ips": []},
    })
    return Table(net, names, lambda a: Place("US", "Newark", "Example Net", 40.7, -74.2))


class Parsing(unittest.TestCase):
    def test_flow(self):
        f = parse_flow(line("192.168.178.161", "140.82.121.4", 40000, 443, up=1200, down=5300))
        self.assertEqual((f["proto"], f["id"], f["o"]["bytes"], f["r"]["bytes"]), ("tcp", "7", 1200, 5300))
        self.assertEqual(f["o"]["dst"], ip("140.82.121.4"))
        self.assertTrue(f["assured"] and f["answered"])

    def test_events_and_unanswered(self):
        f = parse_flow("    [NEW] ipv4     2 tcp      6 120 SYN_SENT src=192.168.178.161 dst=1.1.1.1 sport=5 dport=443 [UNREPLIED] "
                       "src=1.1.1.1 dst=192.168.178.161 sport=443 dport=5 id=9")
        self.assertEqual((f["event"], f["answered"], f["o"]["bytes"]), ("NEW", False, 0))

    def test_others_are_ignored(self):
        self.assertIsNone(parse_flow("ipv4     2 icmp     1 29 src=1.1.1.1 dst=192.168.178.161 type=8 code=0 id=1 packets=1 bytes=84 "
                                     "src=192.168.178.161 dst=1.1.1.1 type=0 code=0 id=1 packets=1 bytes=84 mark=0 use=1 id=4"))
        self.assertIsNone(parse_flow("conntrack v1.4.9 (conntrack-tools): 295 flow entries have been shown."))
        self.assertIsNone(parse_flow(""))

    def test_sockets(self):
        s = parse_sockets(
            "tcp   ESTAB  0 0 192.168.178.161:40000 140.82.121.4:443 cgroup:/system.slice/nas-ddns.service\n"
            "tcp   ESTAB  0 0 [::ffff:192.168.178.161]:443 [::ffff:9.9.9.9]:555 cgroup:/system.slice/caddy.service\n"
            "tcp   ESTAB  0 0 [fd7a:115c:a1e0::1]%tailscale0:22 [fd7a:115c:a1e0::2]:555 cgroup:/system.slice/sshd.service\n"
            "udp   UNCONN 0 0 0.0.0.0%lan0:41641 0.0.0.0:* cgroup:/system.slice/tailscaled.service\n"
            "tcp   LISTEN 0 4096 *:443 *:* cgroup:/system.slice/caddy.service\n"
            "tcp   ESTAB  0 0 192.168.178.161:1 1.1.1.1:2 cgroup:unreachable:a1\n")
        self.assertEqual(s["tcp", 40000, ip("140.82.121.4"), 443], "/system.slice/nas-ddns.service")
        self.assertEqual(s["tcp", 443, ip("9.9.9.9"), 555], "/system.slice/caddy.service")
        self.assertEqual(s["udp", 41641], "/system.slice/tailscaled.service")
        self.assertEqual(s["tcp", 443], "/system.slice/caddy.service")
        self.assertEqual(len(s), 5)

    def test_units(self):
        self.assertEqual(unit("/system.slice/system-immich.slice/immich-server.service"), "immich-server.service")
        self.assertEqual(unit("/user.slice/user-1000.slice/user@1000.service/app.slice/atlas-sync.service"), "atlas-sync.service")
        self.assertEqual(unit(f"/system.slice/docker-{'c' * 64}.scope"), "docker-" + "c" * 64)
        self.assertEqual(unit("/system.slice/nix-daemon.service/nix-build-uid-30001"), "nix-daemon.service")
        self.assertIsNone(unit("/"))


class Attribution(unittest.TestCase):
    def see(self, t, *args, ours=None, inside=False, now=1000, **kw):
        return t.see(parse_flow(line(*args, **kw)), now, ours=ours, inside=inside)

    def test_home_is_not_traffic(self):
        t = table()
        for a, b in (("192.168.178.161", "192.168.178.1"), ("192.168.178.50", "192.168.178.161"), ("100.64.1.2", "192.168.178.161"),
                     ("2a02:db8:1:2::155", "2a02:db8:1:2::9"), ("192.168.178.161", "239.255.255.250"), ("127.0.0.1", "127.0.0.1")):
            self.assertIsNone(self.see(t, a, b, 5, 443), (a, b))

    def test_own_program_by_its_socket(self):
        t, sockets = table(), {("tcp", 40000, ip("140.82.121.4"), 443): "/system.slice/nas-ddns.service"}
        c = self.see(t, "192.168.178.161", "140.82.121.4", 40000, 443, ours=sockets)
        self.assertEqual((c.d, c.service, c.sure), ("out", "DNS updates", True))

    def test_unknown_unit_keeps_its_own_name(self):
        n = Names(CFG)
        self.assertEqual(n.unit("fwupd.service"), "fwupd")
        self.assertEqual(n.unit("acme-order@x.service"), "acme-order")
        self.assertEqual(n.unit("session-12.scope"), "Shell login")

    def test_container_and_vm_by_address(self):
        t = table()
        self.assertEqual(self.see(t, "172.25.0.7", "104.16.0.1", 1, 443).service, "Sonarr")
        self.assertEqual(self.see(t, "10.77.2.2", "104.16.0.1", 2, 443).service, "VM: Archive Browser")
        self.assertEqual(self.see(t, "100.70.1.1", "104.16.0.1", 3, 443).service, "Tailscale exit node")

    def test_visitor_by_site(self):
        t = table()
        c = self.see(t, "9.9.9.9", "192.168.178.161", 555, 443)
        self.assertEqual((c.d, c.service, c.sure), ("in", "Caddy", False))
        t.site(ip("9.9.9.9"), 555, "media.example.org")
        self.assertEqual(self.see(t, "9.9.9.9", "192.168.178.161", 555, 443).service, "Jellyfin")
        # The same visitor's next connection, whose request still runs.
        c = self.see(t, "9.9.9.9", "192.168.178.161", 556, 443)
        self.assertEqual((c.service, c.sure), ("Jellyfin", False))

    def test_inside_the_vpn(self):
        t, sockets = table(), {("tcp", 6881, ip("8.8.4.4"), 51413): f"/system.slice/docker-{'c' * 64}.scope"}
        c = self.see(t, "10.2.0.2", "8.8.4.4", 6881, 51413, ours=sockets, inside=True)
        self.assertEqual(c.service, "qBittorrent")

    def test_too_short_to_ask_inside_the_vpn(self):
        t = table()

        def seen(*args, **kw):
            return self.see(t, *args, ours={}, inside=True, **kw)

        self.assertEqual(seen("10.2.0.2", "8.8.4.4", 5000, 51413).service, "qBittorrent")
        self.assertEqual(seen("8.8.4.4", "10.2.0.2", 40000, 6881).service, "qBittorrent")
        c = seen("10.2.0.2", "8.8.4.4", 5001, 563)
        self.assertEqual((c.service, c.sure), ("VPN", False))
        # Asked again in time, the socket decides.
        c = self.see(t, "10.2.0.2", "8.8.4.4", 5001, 563, inside=True, ours={("tcp", 5001, ip("8.8.4.4"), 563): f"/system.slice/docker-{'a' * 64}.scope"})
        self.assertEqual((c.service, c.sure), ("Sonarr", True))
        # Outside the VPN nothing is guessed.
        self.assertIsNone(self.see(t, "192.168.178.161", "8.8.4.4", 5002, 51413, ours={}).service)

    def test_forwarded_to_a_container(self):
        t = table()
        c = self.see(t, "9.9.9.9", "192.168.178.161", 555, 8989, back="172.25.0.7")
        self.assertEqual((c.d, c.service), ("in", "Sonarr"))


class Counting(unittest.TestCase):
    def flow(self, up, down, **kw):
        return parse_flow(line("192.168.178.161", "140.82.121.4", 40000, 443, up=up, down=down, **kw))

    def test_steps_and_directions(self):
        t = table()
        t.see(self.flow(100, 1000), 1000)
        t.see(self.flow(150, 5000), 1004)
        rows, tries = t.live(1005)
        self.assertEqual((rows[0]["rx"], rows[0]["tx"], rows[0]["n"], tries), (5000, 150, 1, {"in": 0, "out": 0}))
        t.see(parse_flow(line("9.9.9.9", "192.168.178.161", 5, 443, up=30, down=900)), 1005)
        row = next(r for r in t.live(1005)[0] if r["d"] == "in")
        self.assertEqual((row["rx"], row["tx"]), (30, 900))

    def test_rate(self):
        t, now = table(), 100_000
        t.see(self.flow(0, 0), now)
        for k in range(1, 61):  # 1000 bytes a second, looked at every five seconds
            t.see(self.flow(k * 500, k * 5000), now + k * 5)
        r = t.rate(now + 300)
        self.assertEqual((len(r["received"]), len(r["sent"])), (56, 56))
        self.assertAlmostEqual(r["rx"], 1000, delta=60)
        self.assertAlmostEqual(r["tx"], 100, delta=6)
        # What was looked at late came over that time, not in its last second.
        t = table()
        t.see(self.flow(0, 0), now)
        t.see(self.flow(0, 100_000), now + 100)
        self.assertLess(max(t.rate(now + 130)["received"]), 1100)
        t.tidy(now + 1000)
        self.assertEqual((t.pace, t.rate(now + 1000)["rx"]), ({}, 0))
        json.dumps(t.rate(now))

    def test_old_connections_start_at_zero(self):
        t = table()
        t.see(self.flow(10**9, 10**9), 1000, old=True)
        c = t.see(self.flow(10**9 + 5, 10**9), 1004)
        self.assertEqual((c.tx, c.rx), (5, 0))

    def test_missed_end_and_return(self):
        t = table()
        t.see(self.flow(100, 100), 1000)
        t.gone(1004, inside=False)
        self.assertTrue(next(iter(t.conns.values())).ended)
        c = t.see(self.flow(120, 100), 1008)  # the table was read while it changed: the same id is back
        self.assertEqual((c.tx, c.ended), (120, False))
        c = t.see(self.flow(10, 10, ident=8), 1012)  # another connection on the same ports
        self.assertEqual((c.tx, c.id), (10, "8"))
        t.see(self.flow(150, 100, ident=7, event="DESTROY", state=""), 1013)  # news of the first one, late
        t.see(self.flow(120, 100, ident=7), 1014)  # and a list that was read before that
        row = t.live(1015)[0][0]
        self.assertEqual((row["n"], row["tx"]), (2, 160))

    def test_an_end_is_not_undone_by_an_older_list(self):
        t = table()
        t.see(self.flow(100, 100), 1000)
        t.see(self.flow(200, 100, event="DESTROY", state=""), 1001)
        c = t.see(self.flow(150, 100), 1002)
        self.assertEqual((c.tx, c.over, len(t.conns)), (200, True, 1))

    def test_the_end_of_an_unknown_one_counts_nothing(self):
        t = table()
        self.assertIsNone(t.see(self.flow(4 * 10**11, 10, event="DESTROY", state=""), 1000))
        self.assertEqual(t.live(1001)[0], [])

    def test_idle_for_days_is_not_new(self):
        t = table()
        t.see(self.flow(2 * 10**10, 0), 1000)
        for day in range(1, 5):
            now = 1000 + day * 86400
            c = t.see(self.flow(2 * 10**10, 0), now)
            c.rx = c.tx = 0
            t.tidy(now)
        self.assertEqual((len(t.conns), t.live(now)[0]), (1, []))

    def test_the_tunnel_is_left_out(self):
        t = table()

        def tunnel(**kw):
            return parse_flow(line("172.25.0.2", "185.159.157.1", 51820, 51820, up=4 * 10**11, down=10**9, proto="udp", state="", **kw))

        self.assertIsNone(t.see(tunnel(), 1000))
        t.names.containers({})  # Docker didn't answer
        self.assertIsNone(t.see(tunnel(event="DESTROY"), 1001))
        self.assertIsNone(t.see(tunnel(), 1002, inside=True))
        self.assertEqual(t.live(1003)[0], [])
        # What the container itself asks for, and not through the tunnel, does count.
        self.assertEqual(t.see(parse_flow(line("172.25.0.2", "1.1.1.1", 5, 443)), 1003).service, "VPN")

    def test_scanners_are_no_connections(self):
        t = table()
        for port in range(3):
            t.see(parse_flow(line("9.9.9.9", "192.168.178.161", port, 443, up=60, down=300, state="SYN_RECV ", flags="", packets=(1, 5))), 1000)
        rows, tries = t.live(1001)
        self.assertEqual((rows, tries["in"]), ([], 3))

    def test_live_forgets(self):
        t = table()
        t.see(self.flow(100, 100), 1000)
        t.see(self.flow(100, 100, event="DESTROY", state="", flags="[ASSURED] "), 1001)
        self.assertEqual(len(t.live(1100)[0]), 1)
        self.assertEqual(t.live(1400)[0], [])
        next(iter(t.conns.values())).rx = next(iter(t.conns.values())).tx = 0
        t.tidy(1400)
        self.assertEqual(t.conns, {})

    def test_live_is_json(self):
        t = table()
        t.see(self.flow(100, 100), 1000)
        self.assertIn("140.82.121.4 tcp 443", json.loads(json.dumps(t.live(1001)[0]))[0]["peers"])


class Database(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, "t.sqlite")
        self.store = Store(self.path, 31)

    def tearDown(self):
        self.store.db.close()
        self.dir.cleanup()

    def test_sums_once(self):
        t, now = table(), 1_800_000_000
        for k, (up, down) in enumerate(((100, 1000), (200, 3000))):
            t.see(parse_flow(line("172.25.0.7", "104.16.0.1", 1, 443, up=up, down=down)), now + k)
            self.store.write(t, now + k)
        self.store.write(t, now + 2)
        rows, tries, first = self.store.read(now - 3600)
        self.assertEqual([(r["s"], r["n"], r["rx"], r["tx"]) for r in rows], [("Sonarr", 1, 3000, 200)])
        self.assertEqual(first, now // 300 * 300)

    def test_waits_for_the_name(self):
        t, now = table(), 1_800_000_000
        t.see(parse_flow(line("9.9.9.9", "192.168.178.161", 5, 443, up=10, down=10)), now)
        self.store.write(t, now + 5)
        self.assertEqual(self.store.read(0)[0], [])
        t.site(ip("9.9.9.9"), 5, "media.example.org")
        t.see(parse_flow(line("9.9.9.9", "192.168.178.161", 5, 443, up=10, down=10)), now + 6)
        self.store.write(t, now + 7)
        self.assertEqual(self.store.read(0)[0][0]["s"], "Jellyfin")

    def test_no_address_on_disk(self):
        t, now = table(), 1_800_000_000
        t.see(parse_flow(line("172.25.0.7", "104.16.0.1", 1, 443, up=1, down=1)), now)
        self.store.write(t, now)
        self.store.db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        with open(self.path, "rb") as f:
            self.assertNotIn(b"104.16.0.1", f.read())

    def test_shrinking_keeps_the_sums(self):
        now = 1_800_000_000 // 3600 * 3600
        for age, n in ((40 * 86400, 1), (5 * 86400, 2), (5 * 86400 - 300, 3), (0, 4)):
            with self.store.db:
                self.store.db.execute(self.store.ADD, (now - age, "in", "Jellyfin", "DE", "Bonn", "X", 1.0, 2.0, n, 0, n * 10, 0))
        before = self.store.db.total_changes
        self.store.shrink(now)
        self.assertLess(self.store.db.total_changes - before, 6)
        rows, _, first = self.store.read(0)
        self.assertEqual((rows[0]["n"], rows[0]["rx"]), (9, 90))  # the one older than 31 days is gone
        self.assertEqual(self.store.db.execute("SELECT count(*) FROM traffic").fetchone()[0], 2)
        self.assertEqual(first, now - 5 * 86400)
        before = self.store.db.total_changes
        self.store.shrink(now)
        self.assertEqual(self.store.db.total_changes, before)  # nothing left to do, nothing written
        self.assertEqual(self.store.read(0)[0][0]["n"], 9)

    def test_what_is_open_when_we_stop_is_kept(self):
        t, now = table(), 1_800_000_000
        t.see(parse_flow(line("9.9.9.9", "192.168.178.161", 5, 443, up=10, down=20)), now)
        self.store.write(t, now + 1, last=True)
        self.assertEqual(self.store.read(0)[0][0]["tx"], 20)


class AccessLogs(unittest.TestCase):
    def test_follow_from_the_end_through_a_rotation(self):
        with tempfile.TemporaryDirectory() as d:
            path, seen = os.path.join(d, "a.edge.log"), []

            def entry(port):
                return json.dumps({"request": {"remote_ip": "9.9.9.9", "remote_port": str(port), "host": "Media.example.org:443"}}) + "\n"

            with open(path, "w") as f:
                f.write(entry(1))
            logs = traffic.Logs(os.path.join(d, "*.edge.log"), lambda *a: seen.append(a))
            logs.poll()
            self.assertEqual(seen, [])
            with open(path, "a") as f:
                f.write(entry(2) + "not json\n" + entry(3)[:20])
                f.flush()
                logs.poll()
                f.write(entry(3)[20:])
            os.rename(path, os.path.join(d, "a.edge-2026.log"))
            with open(path, "w") as f:
                f.write(entry(4))
            logs.poll()
            self.assertEqual([p for _, p, _ in seen], [2, 3, 4])
            self.assertEqual(seen[0][2], "media.example.org")
            for f in logs.files.values():
                f.close()


class Listing(unittest.TestCase):
    def test_a_cut_off_list_is_an_error(self):
        import socket
        import threading

        with tempfile.TemporaryDirectory() as d:
            server = socket.socket(socket.AF_UNIX)
            server.bind(os.path.join(d, "s"))
            server.listen()
            self.addCleanup(server.close)
            answers = [b"one\ntwo\ncomplete\n", b"one\n", b"", b"complete\n"]

            def serve():
                for a in answers:
                    c, _ = server.accept()
                    with c:
                        c.recv(16)
                        c.sendall(a)

            threading.Thread(target=serve, daemon=True).start()
            w = traffic.Watch({"flowsSocket": os.path.join(d, "s"), "vpnContainer": ""}, None, None)
            self.assertEqual(w.listing(), ["one", "two"])
            for _ in range(2):
                with self.assertRaises(OSError):
                    w.listing()
            self.assertEqual(w.listing(), [])


if __name__ == "__main__":
    unittest.main()
