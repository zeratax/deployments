# Test script for ./dashboard.nix (NixOS VM test driver; `nas`, `world`, `start_all` and `subtest` are globals).
import json
import shlex

ADMIN = "admin-password-for-the-test"
PAGE = "https://nas.internal.abdinghoff.org"


def client(user, method, path, body="", *headers):
    args = " ".join(shlex.quote(a) for a in (user, method, path, body, *headers))
    return json.loads(nas.succeed(f"python3 /etc/dashboard-client.py {args}"))


def services():
    got = client("alice", "GET", "/api/state")
    assert got["status"] == 200, got
    return {s["name"]: s for s in got["body"]["services"]}


def wait_state(name, state, kind=None):
    for _ in range(30):
        s = services()[name]
        if s["state"] == state and kind in (None, s["kind"]):
            return s
        nas.sleep(2)
    raise AssertionError(f"{name} is not {state} {kind or ''}: {s}")


def act(sid, action, user="alice", *headers):
    return client(user, "POST", "/api/act", json.dumps({"id": sid, "action": action}), *headers)


def gql(query):
    nas.succeed("curl -fsS -H 'Content-Type: application/json' -d '" + json.dumps({"username": "admin", "password": ADMIN})
                + "' http://127.0.0.1:17170/auth/simple/login | jq -r .token > /tmp/token")
    out = json.loads(nas.succeed(
        "curl -fsS -H 'Content-Type: application/json' -H \"Authorization: Bearer $(cat /tmp/token)\" -d '"
        + json.dumps({"query": query}) + "' http://127.0.0.1:17170/api/graphql"))
    assert "errors" not in out, out
    return out["data"]


def person(name, group):
    gql(f'mutation {{ createUser(user: {{id: "{name}", email: "{name}@example.org"}}) {{ id }} }}')
    gid = [g["id"] for g in gql("{ groups { id displayName } }")["groups"] if g["displayName"] == group][0]
    gql(f'mutation {{ addUserToGroup(userId: "{name}", groupId: {gid}) {{ ok }} }}')
    nas.succeed(f"lldap_set_password -b http://127.0.0.1:17170 --admin-password {ADMIN} -u {name} -p {name}s-password")


start_all()
world.wait_for_unit("web.service")

with subtest("everything is up: units, a user unit, containers, one of them in the other's network"):
    nas.wait_for_unit("docker.service")
    nas.succeed(
        "docker load < /etc/app.tar.gz",
        "docker run -d --name app --restart unless-stopped -p 127.0.0.1:8080:8080 test-app:1.5",
        "docker run -d --name movies --restart unless-stopped -p 127.0.0.1:8003:8080 test-app:1.5",
        "docker run -d --name tunnel --cap-add NET_ADMIN test-app:1.5",
        "docker run -d --name downloads --network container:tunnel test-app:1.5 "
        "/bin/sh -c 'while :; do curl -s -o /dev/null --limit-rate 300k http://9.9.9.9:8000/big; sleep 1; done'",
    )
    nas.wait_for_unit("lldap-provision.service")
    nas.wait_for_unit("nas-dashboard.service")
    nas.wait_for_unit("nas-dashboard-traffic.service")
    nas.wait_until_succeeds("curl -fsS https://auth.abdinghoff.org/api/health", timeout=60)
    person("alice", "admin")
    person("bob", "photos")

with subtest("who gets in: only the group, only through the login, only from home"):
    got = client("-", "GET", "/")
    assert got["status"] == 302 and got["location"].startswith("https://auth.abdinghoff.org/"), got
    assert client("-", "GET", "/api/state", "", "Accept=application/json", "X-Requested-With=XMLHttpRequest")["status"] == 401
    # Saying who one is does not help.
    assert client("-", "GET", "/", "", "Remote-User=alice", "Remote-Groups=admin")["status"] == 302
    assert client("bob", "GET", "/")["status"] == 403
    assert client("bob", "GET", "/", "", "Remote-Groups=admin")["status"] == 403
    page = client("alice", "GET", "/")
    assert page["status"] == 200 and "<title>NAS</title>" in page["body"], page
    assert client("alice", "GET", "/../control.py")["status"] == 404
    assert client("alice", "GET", "/plex-Regular.woff2")["status"] == 200
    assert client("bob", "GET", "/plex-Regular.woff2")["status"] == 403
    out = world.succeed(f"curl -sk --resolve nas.internal.abdinghoff.org:443:192.168.178.161 --interface 9.9.9.9 -o /dev/null -w '%{{http_code}}' {PAGE}/")
    assert out == "403", out

with subtest("the sockets: nobody but Caddy, and no action for the traffic collector"):
    for user in ("jonaa", "nobody", "nas-traffic", "nas-dashboard"):
        nas.fail(f"runuser -u {user} -- curl -sS --max-time 5 --unix-socket /run/nas-dashboard/web.sock -H 'Remote-User: x' -H 'Remote-Groups: admin' http://x/")
    ask = "import json,socket,sys; s=socket.socket(socket.AF_UNIX); s.connect('/run/nas-dashboard/control.sock'); s.sendall(sys.argv[1].encode()+b'\\n'); print(s.makefile().readline())"
    q = '{"op": "act", "id": "shop", "action": "stop", "by": "x"}'
    nas.fail(f"runuser -u jonaa -- python3 -c {shlex.quote(ask)} '{q}'")
    for user in ("jonaa", "nas-dashboard"):
        nas.fail(f"runuser -u {user} -- python3 -c {shlex.quote(ask.replace('control', 'flows'))} list")
    # The one with a capability is not the one that parses.
    caps = nas.succeed("grep CapEff /proc/$(systemctl show -p MainPID --value nas-dashboard-traffic)/status").split()[1]
    assert int(caps, 16) == 0, caps
    out = nas.succeed(f"runuser -u nas-traffic -G nas-dashboard -- python3 -c {shlex.quote(ask)} '{q}'")
    assert "only the web page" in out, out
    assert nas.succeed("systemctl is-active shop").strip() == "active"

with subtest("health, version and usage"):
    services()  # CPU is a share since the last look: it takes two
    nas.sleep(8)
    got = client("alice", "GET", "/api/state")["body"]
    s = {x["name"]: x for x in got["services"]}
    assert got["me"] == "alice" and got["problems"] == [], got
    assert {n: x["state"] for n, x in s.items()} == {
        "Shop": "ok", "Guest": "asleep", "Notes": "ok", "App": "ok", "Movies": "ok", "Downloads": "ok", "VPN": "ok", "Caddy": "ok"}, s
    assert s["Shop"]["version"] == "3.1" and s["App"]["version"] == "1.5.2", s
    for n in ("Shop", "Notes", "App", "Caddy"):
        assert s[n]["ram"] > 100_000 and s[n]["cpu"] is not None, s[n]
    assert len(got["net"]["received"]) == 56 and s["Shop"]["since"] is None, got["net"]
    assert got["host"]["ramTotal"] > 2e9 and got["host"]["disks"][0]["free"] > 0, got["host"]

with subtest("who is watching, from Jellystat's database, and only that"):
    assert got["watching"]["now"] == [] and got["watching"]["last"] == {
        "user": "Anna", "title": "Pilot", "series": "Lights", "season": None, "episode": None, "ended": 1797793200}, got["watching"]
    sql = "runuser -u postgres -- psql -d jellystat -c "
    nas.succeed(sql + shlex.quote("""insert into jf_activity_watchdog values
        ('2', 'Anna', 'Winter', 'Lights', 'e5', 'TV', false, 'DirectPlay', 600, now() - interval '5 minutes', '192.0.2.1'),
        ('3', 'Ben', 'A Film', null, null, 'Tablet', true, 'Transcode', 90, now() - interval '1 hour', '192.0.2.2')"""))
    for _ in range(10):
        now = client("alice", "GET", "/api/state")["body"]["watching"]["now"]
        if now:
            break
        nas.sleep(2)
    anna, ben = now
    assert 900 <= anna.pop("seconds") < 960 and anna == {"user": "Anna", "title": "Winter", "series": "Lights", "season": 2, "episode": 5,
                                                         "device": "TV", "paused": False, "converting": False}, anna
    assert ben["seconds"] == 90 and ben["paused"] and ben["converting"] and ben["series"] is None, ben
    # Its role reads those columns and nothing else, and nobody but the page's user has it.
    ask = "runuser -u nas-dashboard -- psql -XAtq -d jellystat -c "
    nas.succeed(ask + shlex.quote('select "UserName" from jf_activity_watchdog'))
    for forbidden in ('select "JF_API_KEY" from app_config', 'select "RemoteEndPoint" from jf_activity_watchdog', "delete from jf_activity_watchdog",
                      'create table x (y int)'):
        nas.fail(ask + shlex.quote(forbidden))
    nas.fail("runuser -u jonaa -- psql -U nas-dashboard -d jellystat -c 'select 1'")
    nas.succeed("systemctl restart nas-dashboard-watching")  # again, on what is there
    # Without the database the rest of the page goes on.
    nas.succeed("systemctl stop postgresql")
    for _ in range(10):
        body = client("alice", "GET", "/api/state")["body"]
        if "error" in body["watching"]:
            break
        nas.sleep(2)
    assert "error" in body["watching"] and body["problems"] == [], body["watching"]
    nas.succeed("systemctl start postgresql.target")

with subtest("the UPS: on mains, a power cut, and when it doesn't answer"):
    def ups(until):
        for _ in range(15):
            body = client("alice", "GET", "/api/state")["body"]
            if until(body):
                return body
            nas.sleep(2)
        raise AssertionError(body["ups"], body["problems"])

    assert ups(lambda b: b["ups"])["ups"] == {"charge": 100, "runtime": 2640, "low": 15, "onBattery": False, "since": None, "replace": False, "watts": 65}
    nas.succeed("sed -i 's/ups.status: OL/ups.status: OB DISCHRG RB/; s/battery.charge: 100/battery.charge: 71/; s/2640/1500/' /var/lib/ups0.dev")
    cut = ups(lambda b: b["ups"]["onBattery"])["ups"]
    assert cut["charge"] == 71 and cut["runtime"] == 1500 and cut["replace"] and cut["since"] > 0, cut
    nas.succeed("sed -i 's/ups.status: OB DISCHRG RB/ups.status: OL CHRG/' /var/lib/ups0.dev")
    assert ups(lambda b: not b["ups"]["onBattery"])["ups"]["since"] is None
    nas.succeed("systemctl stop upsd")
    body = ups(lambda b: b["ups"] is None)
    assert any("UPS doesn't answer" in p for p in body["problems"]), body["problems"]
    nas.succeed("systemctl start upsd")
    ups(lambda b: b["ups"] and not b["problems"])

with subtest("stop, start, restart: a unit, a user unit, a container"):
    assert act("shop", "stop") == {"status": 200, "location": None, "body": {"ok": True}}
    nas.fail("systemctl is-active shop")
    stopped = wait_state("Shop", "stopped")
    assert stopped["text"] == "Stopped by alice", stopped
    act("shop", "start")
    wait_state("Shop", "ok")

    pid = "systemctl --user -M jonaa@ show -p MainPID --value notes"
    old = nas.succeed(pid)
    assert act("notes", "restart")["status"] == 200
    assert nas.succeed(pid) != old

    started = "docker inspect -f '{{.State.StartedAt}}' "
    old = nas.succeed(started + "app tunnel downloads").split()
    assert act("app", "stop")["status"] == 200
    assert nas.succeed("docker inspect -f '{{.State.Running}}' app").strip() == "false"
    wait_state("App", "stopped")
    act("app", "start")
    wait_state("App", "ok")
    assert act("vpn", "restart")["status"] == 200
    new = nas.succeed(started + "app tunnel downloads").split()
    assert all(a != b for a, b in zip(old, new)), (old, new)  # downloads restarted with the VPN

with subtest("started again by someone else: a later crash is a problem, not 'stopped by'"):
    act("shop", "stop")
    wait_state("Shop", "stopped")
    nas.succeed("systemctl start shop")
    wait_state("Shop", "ok")
    nas.succeed("systemctl stop shop")
    wait_state("Shop", "bad")
    nas.succeed("systemctl start shop")
    # Who was off stays off when the VPN restarts.
    nas.succeed("docker stop -t 1 downloads")
    act("vpn", "restart")
    assert nas.succeed("docker inspect -f '{{.State.Running}}' downloads").strip() == "false"
    nas.succeed("docker start downloads")

with subtest("a service moves from its container to a unit: restart is for the one that runs"):
    started = "docker inspect -f '{{.State.StartedAt}} {{.State.Running}}' movies"
    old = nas.succeed(started)
    assert services()["Movies"]["kind"] == "container"
    assert act("movies", "restart")["status"] == 200
    assert nas.succeed(started) != old
    nas.succeed("docker update --restart=no movies", "docker stop -t 1 movies", "touch /var/lib/movies-native", "systemctl start movies")
    wait_state("Movies", "ok", "unit")
    old, pid = nas.succeed(started), nas.succeed("systemctl show -p MainPID --value movies")
    assert act("movies", "restart")["status"] == 200
    assert nas.succeed(started) == old and "false" in old
    assert nas.succeed("systemctl show -p MainPID --value movies") != pid
    act("movies", "stop")
    wait_state("Movies", "stopped", "unit")
    act("movies", "start")
    wait_state("Movies", "ok")
    assert nas.succeed(started) == old
    # And back.
    nas.succeed("rm /var/lib/movies-native", "systemctl stop movies", "docker start movies")
    wait_state("Movies", "ok", "container")

with subtest("Caddy's own restart cuts the answer off, and works"):
    old = nas.succeed("systemctl show -p MainPID --value caddy")
    nas.execute("python3 /etc/dashboard-client.py alice POST /api/act '" + '{"id": "caddy", "action": "restart"}' + "'")
    nas.wait_until_succeeds("systemctl is-active caddy", timeout=30)
    assert nas.succeed("systemctl show -p MainPID --value caddy") != old
    wait_state("Caddy", "ok")

with subtest("refused: a core service's stop, unknown names, another site's request, bob"):
    assert "only be restarted" in act("caddy", "stop")["body"]["error"]
    assert "no such service" in act("sshd", "stop")["body"]["error"]
    assert "sleep by itself" in act("guest", "stop")["body"]["error"]
    assert "no such action" in act("shop", "kill")["body"]["error"]
    assert act("shop", "stop", "alice", "Origin=https://photos.abdinghoff.org")["status"] == 403
    assert act("shop", "stop", "alice", "Content-Type=text/plain")["status"] == 403
    assert act("shop", "stop", "bob")["status"] in (401, 403)
    assert nas.succeed("systemctl is-active shop").strip() == "active"

with subtest("a crash is a problem, also of a unit that isn't on the list"):
    nas.succeed("systemctl kill -s KILL shop", "systemd-run --unit=broken --property=Type=oneshot false || true")
    down = wait_state("Shop", "bad")
    assert "shop is not running (signal)" in down["text"] and down["since"] > 0, down
    assert client("alice", "GET", "/api/state")["body"]["failed"] == []  # it may still recover
    act("shop", "start")
    wait_state("Shop", "ok")
    nas.sleep(65)
    services()
    nas.sleep(5)
    failed = client("alice", "GET", "/api/state")["body"]["failed"]
    assert [u["unit"] for u in failed] == ["broken.service"], failed


def rows(period="live"):
    got = client("alice", "GET", f"/api/traffic?range={period}")
    assert got["status"] == 200 and got["body"]["ok"], got
    return got["body"]


with subtest("traffic: whose it is, which way, how much, where"):
    # The VPN container as gluetun sets itself up: an address of its own for what goes through the tunnel,
    # and firewall rules by connection state.
    ip = nas.succeed("docker inspect -f '{{range .NetworkSettings.Networks}} {{.IPAddress}}{{end}}' tunnel").split()[-1]
    inside = "nsenter -n -t $(docker inspect -f '{{.State.Pid}}' tunnel) "
    nas.succeed(
        inside + "ip addr add 10.2.0.2/32 dev eth0",
        inside + "ip route add 9.9.9.9 via $(" + inside + "ip route show default | awk '{print $3}') src 10.2.0.2",
        inside + "iptables -A INPUT -m conntrack --ctstate ESTABLISHED -j ACCEPT",
        f"ip route add 10.2.0.2 via {ip}",
        "iptables -t nat -A POSTROUTING -s 10.2.0.2 -o eth1 -j MASQUERADE",
        "systemctl start fetch",  # a unit that lives for a second
        "docker exec app curl -sS -o /dev/null http://140.82.121.4:8000/big",
    )
    # With the refused one above: four visits.
    world.succeed(f"for i in 1 2 3; do curl -sk --resolve nas.internal.abdinghoff.org:443:192.168.178.161 --interface 9.9.9.9 {PAGE}/; done")
    # Half-open: the visitor never hears the answer, as a scanner that doesn't care.
    world.succeed("iptables -A INPUT -p tcp --sport 443 -j DROP", "curl -sk --interface 140.82.121.4 --connect-timeout 3 https://192.168.178.161/ || true",
                  "iptables -D INPUT -p tcp --sport 443 -j DROP")
    nas.sleep(45)
    got = rows()
    by = {(r["d"], r["s"], r["org"]): r for r in got["rows"]}
    print(json.dumps(got, indent=1))
    github = next(r for r in got["rows"] if r["s"] == "Fetcher")
    assert github["d"] == "out" and github["rx"] > 2_000_000 > github["tx"] and github["n"] == 1, github
    assert "GitHub" in github["org"] and github["cc"] and github["lat"] is not None, github
    assert github["peers"] == ["140.82.121.4 tcp 8000"], github
    app = next(r for r in got["rows"] if r["s"] == "App")
    assert app["rx"] > 2_000_000, app
    page = next(r for r in got["rows"] if r["s"] == "This page")
    assert page["d"] == "in" and page["n"] == 4 and page["tx"] > page["rx"] > 0, page
    downloads = next(r for r in got["rows"] if r["s"] == "Downloads")
    assert got["vpn"] and downloads["d"] == "out" and downloads["rx"] > 1_000_000, downloads
    assert got["tries"]["in"] >= 1, got["tries"]
    assert not any(r["d"] == "in" and "GitHub" in r["org"] for r in got["rows"]), by

with subtest("the sums survive a restart, without addresses"):
    nas.sleep(75)
    nas.succeed("systemctl restart nas-dashboard-traffic")
    nas.sleep(10)
    day = rows("24h")
    fetcher = next(r for r in day["rows"] if r["s"] == "Fetcher")
    assert fetcher["n"] == 1 and 2_000_000 < fetcher["rx"] < 2_300_000, fetcher
    assert "peers" not in fetcher, fetcher
    assert next(r for r in day["rows"] if r["s"] == "This page")["n"] == 4, day
    nas.fail("grep -aqE '140\\.82\\.121\\.4|9\\.9\\.9\\.9' /var/lib/nas-dashboard-traffic/traffic.sqlite*")
    nas.fail("runuser -u jonaa -- ls /var/lib/nas-dashboard-traffic")

with subtest("the tiles' history: averages, who it was, and after a restart still there"):
    nas.succeed("systemctl restart nas-dashboard")
    for metric in ("cpu", "ram", "net", "ups"):
        got = client("alice", "GET", f"/api/history?metric={metric}&range=1h")
        assert got["status"] == 200, got
        got = got["body"]
        assert len(got["points"]) >= 5 and got["average"][0] > 0 and got["peak"][0] >= got["average"][0], got
        assert got["until"] - got["since"] == 3660 and got["first"] <= got["points"][0][0], got
        if metric == "ups":
            assert got["cuts"] and got["cuts"][0][1] >= 1, got  # the one from above
        else:
            names = {i[0] for i in got["items"]}
            assert names & {"Shop", "App", "Caddy"} and "Guest" not in names, names
    for wrong in ("metric=cpu&range=1y", "metric=x&range=1h", ""):
        assert client("alice", "GET", f"/api/history?{wrong}")["status"] == 400
    assert client("bob", "GET", "/api/history?metric=cpu&range=1h")["status"] == 403
    nas.fail("runuser -u jonaa -- ls /var/lib/nas-dashboard")

with subtest("what takes the space: counted by one that can only look, into closed folders, too"):
    assert client("alice", "GET", "/api/space?disk=System")["body"] == {"week": None}
    nas.succeed(
        "mkdir -p '/pool/Media/Movies/A Film' /pool/Media/torrents /pool/snapshots /pool/elsewhere",
        "head -c 40000000 /dev/urandom > '/pool/Media/Movies/A Film/film.mkv'",
        "ln '/pool/Media/Movies/A Film/film.mkv' /pool/Media/torrents/film.mkv",
        "cp /pool/Media/torrents/film.mkv /pool/snapshots/",
        "mount -t tmpfs none /pool/elsewhere && cp /pool/snapshots/film.mkv /pool/elsewhere/",
        "chown -R jonaa /pool/Media && chmod 700 /pool/Media",
    )
    # Not while the disks are being checked.
    nas.succeed("systemd-run --unit=btrfs-scrub --service-type=oneshot --no-block sleep 600", "systemctl start nas-dashboard-space")
    nas.fail("test -e /var/lib/nas-dashboard-space/folders.json")
    nas.succeed("systemctl stop btrfs-scrub", "systemctl start nas-dashboard-space")
    got = client("alice", "GET", "/api/space?disk=System")["body"]
    top = {name: (size, inside) for name, size, inside in got["folders"]}
    size, pool = top["pool"]
    assert [x[0] for x in pool] == ["Media"] and 39e6 < size < 41e6, pool
    assert [(x[0], x[2]) for x in pool[0][2] if x[1] > 1e6] == [("Movies", [])], pool
    assert "proc" not in top and "sys" not in top, top.keys()
    assert client("alice", "GET", "/api/space?disk=Other")["body"] == {"week": None}
    assert client("bob", "GET", "/api/space?disk=System")["status"] == 403
    nas.fail("runuser -u jonaa -- cat /var/lib/nas-dashboard-space/folders.json")
    # The next night it has nothing to do.
    old = nas.succeed("stat -c %Y /var/lib/nas-dashboard-space/folders.json")
    nas.succeed("systemctl start nas-dashboard-space")
    assert nas.succeed("stat -c %Y /var/lib/nas-dashboard-space/folders.json") == old

with subtest("nothing complained"):
    journal = nas.succeed("journalctl -b -u 'nas-dashboard*' -o cat --no-pager")
    print(journal)
    for word in ("Traceback", "round ", "containers: ", "events: ", "status: ", "history: ", "Permission", "column"):
        assert word not in journal, word
    nas.fail("journalctl -b -u 'nas-dashboard*' -o cat --no-pager | grep -E '140\\.82\\.121\\.4|9\\.9\\.9\\.9'")
    assert "stop shop, asked by alice" in journal
