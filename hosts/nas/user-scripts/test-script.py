# Test script for ./test.nix (NixOS VM test driver; `machine`, `start_all`, `subtest` are globals).
import re
import shlex


UIDS = {"jonaa": 1000, "ingo": 1001}


def as_user(cmd: str, user: str) -> str:
    # `su` opens no logind session here, so point the user tools at the lingering manager by hand
    rt = f"/run/user/{UIDS[user]}"
    env = f"export XDG_RUNTIME_DIR={rt} DBUS_SESSION_BUS_ADDRESS=unix:path={rt}/bus; "
    return f"su - {user} -c {shlex.quote(env + cmd)}"


def u(cmd: str, user: str = "jonaa") -> str:
    """Run cmd as `user` (`systemctl --user` works)."""
    return machine.succeed(as_user(cmd, user))


def uf(cmd: str, user: str = "jonaa") -> str:
    """Same, but the command has to fail; returns its output."""
    return machine.fail(as_user(cmd, user))


def put(path: str, content: str, exe: bool = False) -> None:
    """Write a file as jonaa (path may use $HOME)."""
    chmod = f" && chmod +x {path}" if exe else ""
    u(f"mkdir -p $(dirname {path}) && printf %s {shlex.quote(content)} > {path}{chmod}")


def exec_path(unit: str) -> str:
    """The packaged script a unit runs."""
    cat = u(f"systemctl --user cat {unit}")
    m = re.search(r"^ExecStart=(\S+)", cat, re.M)
    assert m, cat
    return m.group(1)


def invocation(unit: str) -> str:
    return u(f"systemctl --user show -p InvocationID --value {unit}").strip()


start_all()
machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("user@1000.service")
machine.wait_for_unit("user@1001.service")
# the watchdog timers (OnStartupSec=2min / OnBootSec=5min) must not fire under our feet
u("systemctl --user stop atlas-sync-watchdog.timer")
# working directories of the stand-in dev servers (a missing one is a restart loop, not a test)
u("mkdir -p $HOME/projects/archive-browser/frontend $HOME/projects/home-briefing/frontend")

with subtest("every unit parses, none of the UGOS paths is left"):
    machine.fail("journalctl -b --no-pager | grep -iE 'unknown (key|section|lvalue)'")
    ugos = re.compile(r"(^|[= ])(/usr/bin/|/bin/bash)|nix/var/nix/profiles/default|\.config/systemd")
    for name in (
        "archive-browser-dev-backend.service",
        "archive-browser-dev-frontend.service",
        "archive-browser-dev.target",
        "atlas-sync.service",
        "atlas-sync-watchdog.service",
        "atlas-sync-watchdog.timer",
        "home-briefing-backend.service",
        "home-briefing-frontend.service",
        "home-briefing-daily.service",
        "home-briefing-daily.timer",
        "home-briefing.target",
        "media-encoder.service",
        "a2f-review.service",
        "security-watch.service",
        "security-watch.timer",
        "solar-gpu-waker.service",
        "solar-gpu-check.service",
        "solar-gpu-check.timer",
        "kmm-download.service",
    ):
        text = machine.succeed(f"cat /etc/systemd/user/{name}")
        assert not ugos.search(text), (name, text)

with subtest("enabled exactly where UGOS had it enabled"):
    state = {}
    for line in u("systemctl --user list-unit-files --no-legend --no-pager").splitlines():
        parts = line.split()
        if len(parts) >= 2:
            state[parts[0]] = parts[1]
    enabled = [
        "home-briefing.target",
        "home-briefing-backend.service",
        "home-briefing-frontend.service",
        "home-briefing-daily.timer",
        "media-encoder.service",
        "atlas-sync.service",
        "atlas-sync-watchdog.timer",
        "a2f-review.service",
        "security-watch.timer",
        "systemd-tmpfiles-clean.timer",
    ]
    for name in enabled:
        assert state.get(name) == "enabled", (name, state.get(name))
    for name in (
        "solar-gpu-waker.service",
        "solar-gpu-check.timer",
        # production archive-browser is a system service now; the dev servers are started by hand
        "archive-browser-dev-backend.service",
        "archive-browser-dev-frontend.service",
        "archive-browser-dev.target",
        "kmm-download.service",
        # oneshots started by their timers only
        "atlas-sync-watchdog.service",
        "home-briefing-daily.service",
        "security-watch.service",
    ):
        assert state.get(name) in ("static", "disabled"), (name, state.get(name))
    assert not [n for n in state if "jellyfin12" in n], state

with subtest("jonaa-only: another user's manager skips the units"):
    u("systemctl --user start atlas-sync.service media-encoder.service a2f-review.service", "ingo")
    for name in ("atlas-sync.service", "media-encoder.service", "a2f-review.service"):
        assert u(f"systemctl --user show -p ConditionResult --value {name}", "ingo").strip() == "no"
        uf(f"systemctl --user is-active {name}", "ingo")

with subtest("media-encoder refuses to start while the pools are empty directories"):
    machine.succeed("mkdir -p /volume1 /volume2")
    out = uf("systemctl --user start media-encoder.service 2>&1")
    assert "assertion failed" in out.lower(), out

with subtest("media-encoder: Jellyfin's ffmpeg instead of `docker exec`, its environment, pools mounted"):
    machine.succeed("mount -t tmpfs -o uid=1000 tmpfs /volume1 && mount -t tmpfs -o uid=1000 tmpfs /volume2")
    put(
        "/volume2/docker/media-encoder/src/server.mjs",
        """
import http from 'node:http';
import { execFileSync } from 'node:child_process';
const e = process.env;
const out = execFileSync(e.ME_DOCKER, ['exec', '-i', 'jellyfin', e.ME_FFMPEG, '-version']).toString().split(' ').slice(0, 2).join(' ');
http.createServer((req, res) => {
  res.end(`ok ${out} port=${e.ME_PORT} media=${e.ME_MEDIA_CONTAINER_ROOT}`);
}).listen(Number(process.env.ME_PORT), '0.0.0.0');
""",
    )
    u("systemctl --user reset-failed; systemctl --user start media-encoder.service")
    machine.wait_for_open_port(7788)
    body = machine.succeed("curl -s http://localhost:7788/")
    assert body == "ok ffmpeg version port=7788 media=/volume1/Media", body

with subtest("atlas-sync: ob found in ~/.npm-global/bin, watchdog restarts it only when silent"):
    put(
        "$HOME/.npm-global/bin/ob",
        """#!/bin/sh
echo "args: $*"
while true; do
  [ -e "$HOME/ob-quiet" ] || echo "Fully synced"
  sleep 1
done
""",
        exe=True,
    )
    u("systemctl --user restart atlas-sync.service")
    machine.wait_until_succeeds(
        as_user("journalctl --user -u atlas-sync.service -o cat --no-pager", "jonaa") + " | grep -q 'Fully synced'"
    )
    journal = u("journalctl --user -u atlas-sync.service -o cat --no-pager")
    assert "args: sync --path /home/jonaa/atlas --continuous" in journal, journal
    watchdog = exec_path("atlas-sync-watchdog.service")
    before = invocation("atlas-sync.service")
    machine.sleep(3)  # past the watchdog's settle time below
    # the watchdog's own test knobs: 1 s settle time, a short window
    out = u(f"WATCHDOG_SETTLE_S=1 WATCHDOG_WINDOW=10s {watchdog}")
    assert out.strip() == "", out  # heartbeat present: healthy and quiet
    assert invocation("atlas-sync.service") == before
    u("touch $HOME/ob-quiet")
    machine.sleep(5)
    out = u(f"WATCHDOG_SETTLE_S=1 WATCHDOG_WINDOW=3s {watchdog}")
    assert "silent wedge, restarting atlas-sync.service" in out, out
    assert invocation("atlas-sync.service") != before

with subtest("the project-script units find the tools they shell out to"):
    probe = """#!/usr/bin/env bash
: > "$HOME/tools-$1.txt"
for t in bash nix nix-shell git jj awk sed tail cat date mkdir systemctl python3 flock timeout curl docker; do
  command -v "$t" > /dev/null || echo "MISSING $t" >> "$HOME/tools-$1.txt"
done
echo "NIX_PATH=$NIX_PATH" >> "$HOME/tools-$1.txt"
echo done >> "$HOME/tools-$1.txt"
"""
    # not executable on purpose: the units run them through bash explicitly
    put("$HOME/projects/home-briefing/deploy/run_brief.sh", probe.replace("$1", "home-briefing"))
    put("$HOME/projects/security-watch/deploy/run.sh", probe.replace("$1", "security-watch"))
    u("systemctl --user start home-briefing-daily.service security-watch.service")
    hb = u("cat $HOME/tools-home-briefing.txt")
    sw = u("cat $HOME/tools-security-watch.txt")
    # home-briefing's backend runs `docker ps`, its daily agent verifies with `curl`; security-watch
    # needs all of it. Both get the whole system profile first (the closest match to UGOS's /usr/bin).
    assert "MISSING" not in hb, hb
    assert "MISSING" not in sw, sw
    for unit in ("home-briefing-backend", "home-briefing-frontend", "home-briefing-daily", "security-watch"):
        env = u(f"systemctl --user show -p Environment --value {unit}.service")
        assert "PATH=/run/current-system/sw/bin:" in env, (unit, env)
    # the unit exports nix.nixPath (`nixpkgs=flake:nixpkgs` on the flake-built NAS, channels here)
    assert "NIX_PATH=nixpkgs=" in sw, sw
    assert hb.rstrip().endswith("done") and sw.rstrip().endswith("done")

with subtest("security-watch needs pool2, home-briefing does not"):
    machine.succeed("umount -l /volume2")  # lazy: media-encoder's node may still hold a handle
    out = uf("systemctl --user start security-watch.service 2>&1")
    assert "assertion failed" in out.lower(), out
    u("systemctl --user start home-briefing-daily.service")  # only needs /home/jonaa

with subtest("the uv units: nix-ld era env (no forced interpreter, a CA bundle for the uv CPython), Jellyfin ffmpeg"):
    for unit in ("archive-browser-dev-backend", "home-briefing-backend", "home-briefing-daily"):
        env = u(f"systemctl --user show -p Environment --value {unit}.service")
        for want in ("UV_PYTHON_DOWNLOADS=never", "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt", "-python3-"):
            assert want in env, (unit, want, env)
        assert "UV_PYTHON_PREFERENCE" not in env, (unit, env)  # existing uv-managed .venvs must keep working
    for unit in ("archive-browser-dev-backend",):
        env = u(f"systemctl --user show -p Environment --value {unit}.service")
        assert "jellyfin-ffmpeg" in env and "ffmpeg-headless" not in env, (unit, env)
    # the uv CPython looks for /etc/ssl/cert.pem, which NixOS does not have by itself
    machine.succeed("test -s /etc/ssl/cert.pem")
    assert machine.succeed("readlink -f /etc/ssl/cert.pem").strip().endswith(".crt"), "cert.pem should end up at the CA bundle"
    be = u("systemctl --user cat archive-browser-dev-backend.service")
    assert "/bin/nix develop %h/projects/archive-browser --command uv run uvicorn backend.main:app --reload --reload-dir backend --host 0.0.0.0 --port 8235 --timeout-graceful-shutdown 5" in be, be
    assert "ARCHIVE_DB_PATH=/volume2/tmp/archive-browser-dev/archive.db" in be and "ExecStartPre=" in be, be
    assert "ARCHIVE_THUMB_DIR=/volume2/docker/archive-browser/thumbs" in be, be
    fe = u("systemctl --user cat archive-browser-dev-frontend.service")
    assert "npm run dev -- --port 5174 --strictPort" in fe and "VITE_API_TARGET=http://localhost:8235" in fe, fe
    for text in (be, fe):
        assert "WantedBy" not in text, text  # started by hand, never at login
