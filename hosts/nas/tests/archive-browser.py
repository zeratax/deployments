# Test script for ./archive-browser.nix (NixOS VM test driver; `machine`, `start_all`, `subtest` are globals).
import json

start_all()
machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("archive-browser.service")
machine.wait_for_unit("caddy.service")
machine.wait_for_open_port(8234)
machine.wait_for_open_port(5173)


def get(url, extra=""):
    return machine.succeed(f"curl -sS --max-time 20 {extra} '{url}'")


with subtest("backend answers directly"):
    assert json.loads(get("http://127.0.0.1:8234/api/health")) == {"status": "ok"}

with subtest("the creators page opens archiver.db at ARCHIVE_ARCHIVER_DB_PATH"):
    machine.fail("test -e /var/lib/ab-test/archiver.db")
    assert isinstance(json.loads(get("http://127.0.0.1:8234/api/creators/sources?name=nobody")), dict)
    machine.succeed("test -s /var/lib/ab-test/archiver.db")  # created by the watched_sources schema

with subtest("the nightly archiver job opens it there too (CLI --db defaults)"):
    machine.succeed("rm /var/lib/ab-test/archiver.db")
    machine.succeed("systemctl start archive-watch.service")  # nothing is watched: no network needed
    machine.succeed("test -s /var/lib/ab-test/archiver.db")

with subtest("the unit is the production shape: no --reload, graceful timeout, right user, env"):
    unit = machine.succeed("systemctl cat archive-browser.service")
    assert "--reload" not in unit, unit
    assert "--timeout-graceful-shutdown 5" in unit, unit
    assert "--host 0.0.0.0" in unit and "--port 8234" in unit, unit
    for want in ["User=jonaa", "Group=admin", "Restart=on-failure", "UV_PYTHON_DOWNLOADS=never",
                 "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt", "HOME=/home/jonaa",
                 "ARCHIVE_FOURTHWALL_DUMPER=/home/jonaa/projects/archive-browser/frontend/scripts/fourthwall-dump.mjs"]:
        assert want in unit, (want, unit)
    pid = machine.succeed("systemctl show -p MainPID --value archive-browser.service").strip()
    assert machine.succeed(f"stat -c %U /proc/{pid}").strip() == "jonaa"

with subtest("UI: built index on 5173 and the API through its proxy"):
    index = get("http://127.0.0.1:5173/")
    assert "<div id=\"app\"" in index or "<title>" in index, index
    assert json.loads(get("http://127.0.0.1:5173/api/health")) == {"status": "ok"}
    # /media is proxied too (not answered by the SPA fallback)
    assert get("http://127.0.0.1:5173/media/hello.txt") == "hello from the archive"
    # a proxied path that the backend does not know is the BACKEND's 404, not index.html
    code = machine.succeed("curl -s -o /tmp/nf -w '%{http_code}' http://127.0.0.1:5173/api/does-not-exist").strip()
    assert code == "404", code
    assert "<html" not in machine.succeed("cat /tmp/nf").lower()

with subtest("SPA deep links fall back to index.html"):
    for path in ["/items/42", "/stats", "/some/deep/link"]:
        body = get("http://127.0.0.1:5173" + path)
        assert body == index, (path, body[:200])
    # a real asset is served as itself
    asset = machine.succeed("grep -o '/assets/[^\"]*\\.js' <<< '" + index.replace("'", "") + "' | head -1").strip()
    assert asset, index
    hdr = machine.succeed(f"curl -sI http://127.0.0.1:5173{asset}").lower()
    assert "text/html" not in hdr and "immutable" in hdr, hdr
    # a missing asset is a real 404, not the (cacheable-as-immutable) index.html fallback
    code = machine.succeed("curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:5173/assets/nope.js").strip()
    assert code == "404", code
    # index.html: never cached, no ETag to revalidate against (store mtimes are constant)
    hdr = machine.succeed("curl -sI http://127.0.0.1:5173/items/42").lower()
    assert "no-store" in hdr and "etag" not in hdr and "immutable" not in hdr, hdr
    # compression applies to static files only; a proxied range response is untouched
    hdr = machine.succeed("curl -s -D - -o /dev/null -H 'Accept-Encoding: gzip' -H 'Range: bytes=0-4' http://127.0.0.1:5173/media/hello.txt").lower()
    assert "206" in hdr and "content-encoding" not in hdr, hdr
    assert "text/html" not in machine.succeed(f"curl -sI http://127.0.0.1:5173{asset}").lower()

with subtest("caddy listens on 5173 only: not 80, not 443 (a stand-in for traefik owns 80)"):
    listening = machine.succeed("ss -ltnH")
    assert ":5173" in listening, listening
    assert ":443 " not in listening and ":443\n" not in listening, listening
    caddy_pid = machine.succeed("systemctl show -p MainPID --value caddy.service").strip()
    caddy_socks = machine.succeed(f"ss -ltnpH | grep 'pid={caddy_pid},' || true")
    assert ":80 " not in caddy_socks and ":443 " not in caddy_socks, caddy_socks
    assert ":5173" in caddy_socks, caddy_socks
    # and the thing on :80 is still the stand-in, not redirected by caddy
    assert "Directory listing" in get("http://127.0.0.1:80/")

with subtest("timers: same schedules as the user timers"):
    timers = machine.succeed("systemctl list-timers --all --no-legend")
    for name in ["archive-browser-healthcheck", "archive-embed", "archive-enrich", "archive-watch"]:
        assert f"{name}.timer" in timers, (name, timers)
    for name, cal in [("archive-embed", "*-*-* 06:30:00"), ("archive-enrich", "*-*-* 02:30:00"), ("archive-watch", "*-*-* 05:10:00")]:
        t = machine.succeed(f"systemctl cat {name}.timer")
        assert f"OnCalendar={cal}" in t and "RandomizedDelaySec=20m" in t, t
    assert "Persistent=false" in machine.succeed("systemctl cat archive-enrich.timer")
    assert "Persistent=true" in machine.succeed("systemctl cat archive-embed.timer")
    assert "LimitNOFILE=524288" in machine.succeed("systemctl cat archive-browser.service")
    assert "NIX_PATH=" in machine.succeed("systemctl cat archive-browser.service")
    assert "OnUnitActiveSec=1min" in machine.succeed("systemctl cat archive-browser-healthcheck.timer")

with subtest("oneshots: same commands, limits, and a real run of the python wrapper"):
    embed = machine.succeed("systemctl cat archive-embed.service")
    for want in ["-m backend.scanners --transcripts", "-m backend.embeddings build", "Nice=15",
                 "IOSchedulingPriority=7", "TimeoutStartSec=infinity", "COLUMNS=300", "User=jonaa"]:
        assert want in embed, (want, embed)
    enrich = machine.succeed("systemctl cat archive-enrich.service")
    for want in ["reddit-enrich --subreddits gonewildaudio --min-delay 6 --max-seconds 4800",
                 "ExecStartPost=-", "backend.scripts.backfill_reddit_links --local --run", "TimeoutStartSec=5700"]:
        assert want in enrich, (want, enrich)
    assert "backend.archiver watch-run" in machine.succeed("systemctl cat archive-watch.service")
    for name in ["archive-embed", "archive-enrich", "archive-watch"]:
        unit = machine.succeed(f"systemctl cat {name}.service")
        assert "UV_PYTHON_DOWNLOADS=never" in unit and "Type=oneshot" in unit, unit
        assert "wantedBy" not in unit
    # The wrapper runs the app's own modules from the store package, as the service user, with the
    # runtime PATH (ffmpeg, curl, webpmux, fpcalc from the package; nix, git from the module).
    env = machine.succeed(
        "systemd-run --wait --pipe -p User=jonaa -p Environment=PATH=/dev/null "
        "$(systemctl show -p ExecStart --value archive-embed.service | sed -n 's/.*path=\\([^ ;]*\\)\\/bin\\/archive-browser-python.*/\\1/p' | head -1)/bin/archive-browser-python "
        "-c 'import backend.main, shutil; print([shutil.which(t) is not None for t in (\"ffmpeg\",\"ffprobe\",\"curl\",\"webpmux\",\"fpcalc\")])'"
    )
    assert "[True, True, True, True, True]" in env, env
    # a real oneshot run (empty archive: nothing to import or embed); it must not fail on a missing tool or path
    machine.succeed("systemctl start archive-embed.service")
    machine.succeed("journalctl -u archive-embed.service --no-pager | grep -v 'Traceback'")

with subtest("healthcheck leaves a healthy backend alone"):
    before = machine.succeed("systemctl show -p InvocationID --value archive-browser.service").strip()
    machine.sleep(95)  # the script's 90 s start-up grace
    machine.succeed("systemctl start archive-browser-healthcheck.service")
    machine.succeed("systemctl start archive-browser-healthcheck.service")
    assert machine.succeed("systemctl show -p InvocationID --value archive-browser.service").strip() == before

with subtest("healthcheck leaves a deliberately stopped backend stopped"):
    machine.succeed("systemctl stop archive-browser.service")
    machine.succeed("systemctl start archive-browser-healthcheck.service")
    machine.succeed("systemctl start archive-browser-healthcheck.service")
    machine.fail("systemctl is-active -q archive-browser.service")
    machine.succeed("systemctl start archive-browser.service")
    machine.wait_for_open_port(8234)
    before = machine.succeed("systemctl show -p InvocationID --value archive-browser.service").strip()
    machine.sleep(95)  # the start-up grace again

with subtest("healthcheck restarts a backend that listens but never answers (SIGSTOP)"):
    machine.succeed("systemctl kill -s STOP --kill-whom=main archive-browser.service")
    machine.fail("curl -sf --max-time 3 http://127.0.0.1:8234/api/health")
    machine.succeed("systemctl start archive-browser-healthcheck.service")  # 1st failure: waits
    assert machine.succeed("systemctl show -p InvocationID --value archive-browser.service").strip() == before
    machine.succeed("systemctl start archive-browser-healthcheck.service")  # 2nd: restart
    machine.wait_until_succeeds("curl -sf --max-time 3 http://127.0.0.1:8234/api/health", timeout=60)
    assert machine.succeed("systemctl show -p InvocationID --value archive-browser.service").strip() != before
    hclog = machine.succeed("journalctl -u archive-browser-healthcheck.service --no-pager")
    assert "restarting archive-browser.service" in hclog, hclog
    # and the UI still reaches the new backend
    assert json.loads(get("http://127.0.0.1:5173/api/health")) == {"status": "ok"}
