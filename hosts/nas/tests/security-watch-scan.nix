# checks.x86_64-linux.security-watch-scan: ../security-watch-scan.nix with a stand-in for collect.py.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "nas-security-watch-scan";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ ../security-watch-scan.nix ];
      time.timeZone = "Europe/Berlin";
      services.timesyncd.enable = false; # the test sets the clock
      users.users.jonaa = {
        isNormalUser = true;
        uid = 1000;
        group = "admin";
      };
      users.groups.admin.gid = 10;
      users.users.roam = {
        isSystemUser = true;
        uid = 1120;
        group = "roam";
        shell = pkgs.bashInteractive;
      };
      users.groups.roam.gid = 1120;
    };

  testScript = ''
    live = "/home/jonaa/projects/security-watch"
    results = "/var/lib/security-watch-scan/results"
    request = "/var/lib/security-watch-scan/request/request"
    end = "^scan (complete|refused|failed)"

    def collect(body):
        machine.succeed(
            f"cat >{live}/collect.py <<'EOF'\n#!/usr/bin/env bash\ncd \"$(dirname \"$0\")\"\n{body}\nEOF\n"
            f"chmod +x {live}/collect.py; chown jonaa:admin {live}/collect.py"
        )

    def ask(id):
        machine.succeed(f"runuser -u roam -- sh -c 'echo {id} >{request}.new && mv {request}.new {request}'")

    def answer(id):
        machine.wait_until_succeeds(f"grep -E '{end}' {results}/scan-{id}.log", timeout=60)
        machine.wait_until_fails("systemctl is-active --quiet security-watch-scan.service || [ -e " + request + " ]", timeout=60)
        return machine.succeed(f"cat {results}/scan-{id}.log")

    good = "id -un >data/who; echo '{\"ok\": true}' >data/$(date +%F).json"

    machine.wait_for_unit("multi-user.target")
    machine.succeed(f"mkdir -p {live}/data && echo weekly >{live}/data/2027-01-06.json && chown -R jonaa:admin /home/jonaa/projects")
    machine.succeed("date -s '2027-01-06 12:00'")  # a Wednesday
    collect(good)

    with subtest("a request gives a log and a result, the weekly file stays"):
        ask(1000000001)
        out = answer(1000000001)
        assert "scan complete" in out, out
        machine.succeed(f"grep ok {results}/scan-1000000001.json")
        assert machine.succeed("cat /var/lib/security-watch-scan/work/data/who").strip() == "jonaa"
        assert machine.succeed(f"cat {live}/data/2027-01-06.json").strip() == "weekly"
        machine.fail(f"runuser -u roam -- touch {results}/x")
        machine.succeed(f"runuser -u roam -- cat {results}/scan-1000000001.json")

    with subtest("what is no request is dropped, and the next one works"):
        ask("../../etc/x")
        machine.wait_until_fails(f"test -e {request}", timeout=30)
        machine.succeed(f"runuser -u roam -- ln -s /etc/shadow {request}")
        machine.wait_until_fails(f"test -L {request}", timeout=30)
        machine.succeed(f"runuser -u roam -- mkdir -p {request}/deep")
        machine.wait_until_fails(f"test -e {request}", timeout=30)
        assert machine.succeed(f"ls {results}/*.log | wc -l").strip() == "1"
        ask(1000000002)
        assert "scan complete" in answer(1000000002)

    with subtest("a failing scan says so"):
        collect("exit 3")
        ask(1000000003)
        out = answer(1000000003)
        assert "scan failed: collect.py ended with 3" in out, out
        machine.fail(f"test -e {results}/scan-1000000003.json")

    with subtest("so does a killed one"):
        collect("sleep 600")
        ask(1000000004)
        machine.wait_until_succeeds(f"grep 'scan started' {results}/scan-1000000004.log", timeout=30)
        machine.succeed("systemctl kill -s KILL security-watch-scan.service")
        out = answer(1000000004)
        assert "scan failed: signal" in out, out

    collect(good)
    with subtest("four a day"):
        ask(1000000005)
        assert "scan refused: already 4" in answer(1000000005)

    with subtest("not on Sunday morning, but afterwards"):
        machine.succeed("date -s '2027-01-10 09:00'")
        ask(1000000006)
        assert "scan refused: the weekly scan" in answer(1000000006)
        machine.succeed("date -s '2027-01-10 13:00'")

    with subtest("not while the weekly run goes on"):
        machine.succeed(f"systemd-run --unit=weekly --uid=jonaa flock {live}/data/.run.lock /run/current-system/sw/bin/sleep 600")
        machine.wait_until_fails(f"flock -n {live}/data/.run.lock true", timeout=30)
        ask(1000000007)
        assert "scan refused: the weekly run" in answer(1000000007)
        machine.succeed("systemctl stop weekly")
        ask(1000000008)
        assert "scan complete" in answer(1000000008)
  '';
}
