# Test script for ./notify.nix (NixOS VM test driver; `machine`, `start_all`, `subtest` are globals).
import datetime as dt
import json
import time

FANS = "NAS fans: fail-safe"


def pushes(title):
    out = machine.succeed("cat /var/lib/fake-ha/requests.jsonl 2>/dev/null || true")
    bodies = [json.loads(entry)["body"] for entry in out.splitlines() if entry.strip()]
    return [b for b in bodies if b["title"] == title]


start_all()
machine.wait_for_unit("multi-user.target")

with subtest("the fan daemon pushes from its sandbox: no it87 chip in a VM, so no fan control"):
    unit = machine.succeed("systemctl cat nas-fans.service")
    for want in ["RestrictAddressFamilies=AF_UNIX\n", "IPAddressDeny=any", "CapabilityBoundingSet=\n", "RestrictNamespaces=true"]:
        assert want in unit, (want, unit)
    # Raised right at boot, possibly before network-online: the push unit waits for it.
    machine.wait_until_succeeds(f"grep -qF '{FANS}' /var/lib/fake-ha/requests.jsonl")
    sent = pushes(FANS)
    assert len(sent) == 1 and "no it87 hwmon device" in sent[0]["message"], sent
    # A restarted daemon starts a new episode, but remembers the hour (/run/nas-fans/last-alert).
    machine.succeed("systemctl restart nas-fans.service")
    machine.wait_until_succeeds("journalctl -u nas-fans.service | grep -q 'not pushed (one an hour at most)'")
    machine.sleep(dt.timedelta(seconds=3))
    assert len(pushes(FANS)) == 1, pushes(FANS)

with subtest("nas-notify returns at once; the push survives Home Assistant being away for a while"):
    machine.succeed("systemctl stop fake-ha.service")
    started = time.monotonic()
    machine.succeed("nas-notify 'NAS: retry test' 'costs $5, 100% of %n'")
    assert time.monotonic() - started < 5, "nas-notify blocked its caller"
    machine.sleep(dt.timedelta(seconds=10))
    assert pushes("NAS: retry test") == []
    machine.succeed("systemctl start fake-ha.service")
    machine.wait_until_succeeds("grep -qF 'NAS: retry test' /var/lib/fake-ha/requests.jsonl", timeout=dt.timedelta(minutes=2))
    # exactly as sent: no $ or % expansion on the way through systemd-run
    assert pushes("NAS: retry test") == [{"title": "NAS: retry test", "message": "costs $5, 100% of %n"}]

with subtest("the token is on no command line, in no environment and in no log"):
    machine.succeed("systemctl stop fake-ha.service")
    machine.succeed("nas-notify 'NAS: in flight' 'token check'")
    # the push unit, retrying: its processes are nas-notify-send and curl
    machine.wait_until_succeeds("systemctl list-units --plain --no-legend 'nas-notify-*.service' | grep -q running")
    name = machine.succeed("systemctl list-units --plain --no-legend 'nas-notify-*.service' | awk '{print $1}'").split()
    assert len(name) == 1, name
    machine.wait_until_succeeds(f"test $(wc -l < /sys/fs/cgroup/system.slice/{name[0]}/cgroup.procs) -ge 2")
    pids = machine.succeed(f"cat /sys/fs/cgroup/system.slice/{name[0]}/cgroup.procs").split()
    for pid in pids:
        cmdline = machine.succeed(f"tr '\\0' ' ' < /proc/{pid}/cmdline")
        assert "test-token" not in cmdline, cmdline
        machine.fail(f"grep -aqF test-token /proc/{pid}/environ")
    machine.succeed("systemctl start fake-ha.service")
    machine.wait_until_succeeds("grep -qF 'NAS: in flight' /var/lib/fake-ha/requests.jsonl", timeout=dt.timedelta(minutes=2))
    machine.fail("journalctl -o export | grep -aqF test-token")
