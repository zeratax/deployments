# Test script for ./auto-deploy.nix (NixOS VM test driver; `machine`, `start_all`, `subtest` are globals).
import datetime as dt
import json
import shlex

STATE = "/var/lib/nas-auto-deploy"
ROAM_STORE = "/var/lib/pi-roam/.local/share/pi/pis/default/server/store.sqlite"
TABLE = '"pi.sessions.store:pi.sessions.conversations"'

# Fake commits on main, oldest first; X is on no branch.
A, B, C, D, E, F, G, X, H, I = (ch * 40 for ch in "abcdef0123")
COMMITS = [A, B, C, D, E, F, G, H, I]
releases: list[dict] = []
paths: dict[str, str] = {}
deployments: list[dict] = []


def put_stub():
    stub = {"commits": COMMITS, "releases": releases, "paths": paths, "deployments": deployments}
    machine.succeed(f"echo {shlex.quote(json.dumps(stub))} > /var/lib/stub/state.json")


def publish(n, rev, path):
    version = f"0.1.{n}"
    releases.append(
        {"simplified_version": version, "version": f"{version}+rev-{rev[:7]}", "revision": rev, "commit_count": n}
    )
    paths[version] = path
    put_stub()


def vm_now():
    return int(machine.succeed("date +%s"))


def request(id, sha, lane, prs=(), created=None, creator="github-actions[bot]"):
    when = dt.datetime.fromtimestamp(created or vm_now(), dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    deployments.append(
        {
            "id": id,
            "sha": sha,
            "ref": sha,
            "environment": "nas",
            "created_at": when,
            "creator": {"login": creator},
            "payload": {"lane": lane, "prs": list(prs)},
        }
    )
    put_stub()


def run():
    machine.succeed("systemctl start nas-auto-deploy.service")


def statuses(id):
    out = machine.succeed("cat /var/lib/stub/statuses.json 2>/dev/null || echo '{}'")
    return json.loads(out).get(str(id), [])


def last(id):
    mine = statuses(id)
    assert mine, f"no status for request {id}"
    return mine[-1]["state"], mine[-1]["description"]


def expect(id, state, description):
    got = last(id)
    assert got[0] == state and got[1].startswith(description), (id, got, (state, description))


def pushes(title):
    out = machine.succeed("cat /var/lib/fake-ha/requests.jsonl 2>/dev/null || true")
    bodies = [json.loads(line)["body"] for line in out.splitlines() if line.strip()]
    return [b for b in bodies if b["title"] == f"NAS deploy: {title}"]


def requests_log():
    out = machine.succeed("cat /var/lib/stub/requests.jsonl 2>/dev/null || true")
    return [json.loads(line) for line in out.splitlines() if line.strip()]


def sql(statement):
    machine.succeed(f"sqlite3 {ROAM_STORE} {shlex.quote(statement)}")


def roam(run_kind):
    run = json.dumps({"kind": run_kind})
    sql(f"DELETE FROM {TABLE}; INSERT INTO {TABLE} VALUES ('a1', '{run}')")


def wait_pushes(title, n):
    """Pushes arrive asynchronously (nas-notify hands them to systemd): wait for n, then expect exactly n."""
    needle = shlex.quote(f'"title": "NAS deploy: {title}"')
    machine.wait_until_succeeds(f"test $(grep -cF {needle} /var/lib/fake-ha/requests.jsonl) -ge {n}")
    machine.sleep(1)
    got = pushes(title)
    assert len(got) == n, (title, got)
    return got


def current():
    return machine.succeed("readlink -f /run/current-system").strip()


def recorded():
    return json.loads(machine.succeed(f"runuser -u nobody -- cat {STATE}/running.json"))  # the dashboard is no root


def commit(body):
    """A commit in the stand-in for github.com, its raw text given."""
    return machine.succeed(f"printf %s {shlex.quote(body)} | git -C /srv/git/zeratax/deployments hash-object -t commit -w --stdin").strip()


def hand_switch(path):
    machine.succeed(f"nix-env -p /nix/var/nix/profiles/system --set {path}")
    machine.succeed(f"{path}/bin/switch-to-configuration switch")


def invocation(unit):
    return machine.succeed(f"systemctl show -P InvocationID {unit}").strip()


start_all()
machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("stub.service")
machine.wait_for_open_port(18080)
rel = json.loads(machine.succeed("cat /etc/test-releases.json"))
base = current()
sql(f"CREATE TABLE {TABLE} (agentThing TEXT, run TEXT)")
roam("idle")
checks = {
    line.split("\t")[0]: line.split("\t")[2]
    for line in machine.succeed(
        "exe=$(systemctl show -P ExecStart nas-auto-deploy.service | grep -o '/nix/store/[^ ;]*/bin/nas-auto-deploy' | head -n 1)"
        " && cat $(grep -oh '/nix/store/[^ ]*-nas-auto-deploy-checks.tsv' $exe | head -n 1)"
    ).splitlines()
}
# D is a real merge commit, as GitHub makes them: only the merged one has jj's change ID in it.
machine.succeed("git init -q --bare /srv/git/zeratax/deployments && cd /srv/git/zeratax/deployments"
                " && git config uploadpack.allowAnySHA1InWant true && git config uploadpack.allowFilter true")
tree = machine.succeed("git -C /srv/git/zeratax/deployments hash-object -t tree -w /dev/null").strip()
who = "author A <a@example.org> 1798837000 +0000\ncommitter A <a@example.org> 1798837000 +0000\n"
MAIN = commit(f"tree {tree}\n{who}\nmain\n")
CHANGE = commit(f"tree {tree}\nparent {MAIN}\n{who}change-id wrtvuqsqrqxkxxxlyqovqzrowkppkyrz\n\nnas: a change\n\nchange-id kkkk\n")
D = commit(f"tree {tree}\nparent {MAIN}\nparent {CHANGE}\n{who}\nMerge pull request #16\n")
COMMITS[3] = D
assert set(checks) == {"archive-jobs", "logins", "roam-run", "vm-testvm"}, checks
publish(1, A, base)

with subtest("in-use checks: Roam runs, a VM's roam-idle reports, interactive logins, archive jobs"):
    machine.succeed(checks["roam-run"])
    roam("busy")
    assert machine.execute(checks["roam-run"])[0] == 1
    # an aborted run is over, though the conversation keeps it until it runs again
    roam("stopped")
    machine.succeed(checks["roam-run"])
    roam("idle")
    # an unreadable store counts as in use
    machine.succeed(f"mv {ROAM_STORE} {ROAM_STORE}.away")
    assert machine.execute(checks["roam-run"])[0] == 2
    machine.succeed(f"mv {ROAM_STORE}.away {ROAM_STORE}")

    vm = checks["vm-testvm"]
    machine.succeed(vm)  # not running: idle
    machine.succeed("touch /run/console-testvm && systemctl start microvm@testvm.service")
    assert machine.execute(vm)[0] == 1  # running, no report yet
    machine.succeed("echo 'roam-idle-start[123]: busy: 1 bash' >> /run/console-testvm")
    # (the driver runs commands under `set -e`: check exit codes with execute, not `; test $?`)
    machine.wait_until_succeeds("journalctl -u microvm@testvm | grep -q 'busy: 1 bash'")
    assert machine.execute(vm)[0] == 1
    machine.succeed("echo 'roam-idle-start[123]: idle 5 min: page cache dropped (300 MB in use)' >> /run/console-testvm")
    machine.wait_until_succeeds(vm)
    machine.succeed("echo 'roam-idle-start[123]: busy: 2 bash' >> /run/console-testvm")
    machine.wait_until_fails(vm)
    machine.succeed("systemctl stop microvm@testvm.service")
    machine.succeed(vm)

    logins = checks["logins"]
    machine.succeed(logins)
    machine.succeed("mkdir -p -m 700 /root/.ssh && ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519")
    machine.succeed("cat /root/.ssh/id_ed25519.pub >> /root/.ssh/authorized_keys")
    machine.wait_for_unit("sshd.service")
    machine.succeed("ssh -o StrictHostKeyChecking=no root@localhost true")  # no terminal: not interactive
    machine.succeed(logins)
    machine.execute("ssh -tt -o StrictHostKeyChecking=no root@localhost 'sleep 600' >/dev/null 2>&1 &")
    machine.wait_until_fails(logins)
    machine.succeed("pkill -f 'sleep 600'")
    machine.wait_until_succeeds(logins)

    jobs = checks["archive-jobs"]
    machine.succeed(jobs)
    machine.succeed("systemctl start archive-enrich.service")
    assert machine.execute(jobs)[0] == 1
    machine.succeed("systemctl stop archive-enrich.service")
    machine.succeed(jobs)

with subtest("no token: one push, nothing else"):
    put_stub()
    run()
    run()
    wait_pushes("GitHub token missing", 1)
    assert requests_log() == []

with subtest("polling: 200 with an ETag, then 304"):
    machine.succeed("echo test-gh-token > /run/gh-token")
    run()
    run()
    codes = [r["code"] for r in requests_log() if r["path"].startswith("/repos/zeratax/deployments/deployments?")]
    assert codes == [200, 304], codes
    got = recorded()
    assert (got["system"], got["version"], got["rev"]) == (base, "0.1.1", A) and "commit" not in got, got

with subtest("dry-activate mode: asap waits for the Roam run it would interrupt, then reports"):
    publish(2, B, rel["sw-roam"])
    request(1, B, "asap", [11])
    roam("busy")
    run()
    expect(1, "queued", "waiting for: a Roam agent run")
    run()
    assert len(statuses(1)) == 1, statuses(1)  # unchanged: not posted again
    roam("idle")
    run()
    state, description = last(1)
    assert state == "inactive" and description.startswith("dry run: would switch to 0.1.2 now (asap)"), description
    assert "pi-roam.service" in description, description
    assert current() == base
    wait_pushes("dry run", 1)

with subtest("a commit that is not on main fails; untrusted creators are ignored"):
    request(2, X, "window")
    request(3, B, "now", creator="someone")
    run()
    expect(2, "failure", f"{X[:7]} is not on main")
    assert statuses(3) == []

with subtest("a hand deploy holds every lane until a release is that system"):
    hand_switch(rel["sw"])  # the deployer itself is in switch mode from here on
    activated = int(machine.succeed("stat -c %Y /run/current-system"))
    request(4, B, "window")
    request(5, B, "now", created=activated - 120)  # asked for before the hand deploy: no override
    run()
    expect(4, "queued", "waiting for: hand deploy (gen")
    expect(5, "queued", "waiting for: hand deploy (gen")
    wait_pushes("deploys on hold", 1)
    assert current() == rel["sw"]
    got = recorded()
    assert (got["system"], got["rev"]) == (rel["sw"], "") and abs(got["since"] - activated) < 60, got
    publish(3, C, rel["sw"])
    run()
    assert recorded()["rev"] == C, recorded()
    expect(4, "success", "running 0.1.3")
    expect(5, "success", "running 0.1.3")

with subtest("window: waits for every in-use check, then for its quiet minutes, then switches"):
    publish(4, D, rel["sw-roam"])
    request(6, D, "window", [16])
    request(12, D, "asap", [18])  # window outranks asap: the big change holds the release it is in
    machine.succeed("systemctl start archive-enrich.service")
    machine.execute("ssh -tt -o StrictHostKeyChecking=no root@localhost 'sleep 600' >/dev/null 2>&1 &")
    machine.wait_until_fails(checks["logins"])
    run()
    expect(6, "queued", "waiting for: archive-browser's nightly jobs, an interactive SSH login")
    expect(12, "queued", "waiting for: archive-browser's nightly jobs, an interactive SSH login")
    machine.succeed("systemctl stop archive-enrich.service")
    machine.succeed("pkill -f 'sleep 600'")
    machine.wait_until_succeeds(checks["logins"])
    run()
    expect(6, "queued", "waiting for: the window (everything idle for 30 min)")
    expect(12, "queued", "waiting for: the window (everything idle for 30 min)")
    roam_before = invocation("pi-roam.service")
    machine.succeed(f"echo $(( $(date +%s) - 31 * 60 )) > {STATE}/busy-at")
    run()
    expect(6, "success", "switched to 0.1.4 (window)")
    expect(12, "success", "switched to 0.1.4 (window)")
    assert [s["state"] for s in statuses(6)][-2:] == ["in_progress", "success"], statuses(6)
    assert current() == rel["sw-roam"]
    got = recorded()
    assert (got["system"], got["version"], got["rev"]) == (rel["sw-roam"], "0.1.4", D), got
    assert got["merged"] == {"id": CHANGE, "change": "wrtvuqsqrqxkxxxlyqovqzrowkppkyrz", "title": "nas: a change", "at": 1798837000}, got
    # GitHub's merge has none: jj shows its ID's last 16 bytes, all bits in reverse, in its own letters.
    bits = f"{int(D[8:], 16):0128b}"[::-1]
    jj = "".join("zyxwvutsrqponmlk"[int(bits[i:i + 4], 2)] for i in range(0, 128, 4))
    assert got["commit"]["change"] == jj and got["commit"]["title"] == "Merge pull request #16", (got, jj)
    assert invocation("pi-roam.service") != roam_before
    wait_pushes("switched", 1)

with subtest("asap: waits only for what the release interrupts; one push when it waits long"):
    publish(5, E, rel["sw-other"])
    request(7, E, "asap", [17])
    roam("busy")
    machine.succeed("systemctl start archive-enrich.service")  # in use, but not interrupted
    machine.execute("ssh -tt -o StrictHostKeyChecking=no root@localhost 'sleep 600' >/dev/null 2>&1 &")
    machine.wait_until_fails(checks["logins"])  # window only
    run()
    expect(7, "queued", "waiting for: a Roam agent run")
    machine.succeed(f"sed -i \"2s/.*/$(( $(date +%s) - 3600 ))/\" {STATE}/asap-since")
    run()
    waits = wait_pushes("an asap deploy waits", 1)
    assert "pull/17" in waits[0]["message"], waits
    roam("idle")
    run()
    expect(7, "success", "switched to 0.1.5 (asap)")
    assert current() == rel["sw-other"]
    machine.succeed("systemctl is-active archive-enrich.service")
    machine.succeed("systemctl stop archive-enrich.service")
    machine.succeed("pkill -f 'sleep 600'")

with subtest("now: held by a hard lock; a stateful package is refused in every lane"):
    publish(6, F, rel["sw-jellyfin"])
    request(8, F, "now")
    machine.succeed("systemctl start restic-backup.service")
    run()
    expect(8, "queued", "waiting for: restic-backup.service (hard lock)")
    machine.succeed("systemctl stop restic-backup.service")
    run()
    expect(8, "failure", "0.1.6 needs a person (dump first): jellyfin")
    wait_pushes("manual deploy needed", 1)
    request(9, F, "window")
    run()
    expect(9, "failure", "0.1.6: needs a person (dump first): jellyfin")
    assert current() == rel["sw-other"]

with subtest("a now request made after a hand deploy replaces it, whatever is in use"):
    hand_switch(rel["hand"])
    publish(7, G, rel["sw-roam"])
    request(10, G, "window")
    run()
    expect(10, "queued", "waiting for: hand deploy (gen")
    roam("busy")
    request(11, G, "now", [21])
    run()
    expect(10, "success", "switched to 0.1.7 (now)")
    expect(11, "success", "switched to 0.1.7 (now)")
    assert current() == rel["sw-roam"]
    roam("idle")

with subtest("nothing pending: one conditional request, no statuses"):
    before = len(requests_log())
    count = sum(len(statuses(i)) for i in range(1, 12))
    run()
    after = requests_log()[before:]
    assert [r["code"] for r in after] == [304], after
    assert sum(len(statuses(i)) for i in range(1, 12)) == count
    machine.fail("systemctl is-failed nas-auto-deploy.service")

with subtest("a failed unit rolls back, unless a database may have migrated"):
    before = current()
    publish(8, H, rel["sw-broken"])
    request(13, H, "now", [23])
    run()
    expect(13, "failure", "rolled back: switch-to-configuration exited 4")
    wait_pushes("rolled back", 1)
    assert current() == before and recorded()["system"] == before
    publish(9, I, rel["sw-migrating"])
    request(14, I, "now", [24])
    run()
    expect(14, "failure", "running 0.1.9, but the switch exited 4; not rolled back (immich may have migrated)")
    push = wait_pushes("switched with errors", 1)[0]
    assert "broken.service" in push["message"], push
    assert current() == rel["sw-migrating"] and recorded()["rev"] == I
    assert machine.succeed("readlink -f /nix/var/nix/profiles/system").strip() == rel["sw-migrating"]
