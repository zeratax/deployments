# Test script for ./test.nix (NixOS VM test driver; `machine`, `start_all`, `subtest` are globals).
import json
import shlex
import textwrap

PW = "/volume2/docker/restic/backup.key"
REPO = "/mnt/tier1-backup/restic"
RESTIC = f"restic -r {REPO} --password-file {PW} --cache-dir /tmp/restic-test-cache"
STATUS = "/volume2/docker/restic-status.json"
LOG = "/volume2/docker/restic/backup.log"
OFFSITE_LOG = "/volume2/docker/restic/offsite.log"
UNIT = "restic-backup.service"
BOX = "u628131-sub2@u628131.your-storagebox.de"  # offsite-copy.sh's Storage Box
BOX_SSH = (
    "ssh -F /dev/null -p 23 -i /volume2/docker/restic/hetzner_ed25519 -o BatchMode=yes"
    f" -o StrictHostKeyChecking=accept-new {BOX} -s sftp"
)
OFFSITE = (
    f"restic -r sftp:{BOX}:restic-offsite -o sftp.command='{BOX_SSH}' --password-file {PW}"
    " --cache-dir /tmp/restic-test-cache-offsite"
)
DIRECT_UNIT = "restic-offsite-irreplaceable.service"
DIRECT_LOG = "/volume2/docker/restic/offsite-direct.log"
DIRECT_STATE = "/volume2/docker/restic/offsite-direct.state"
DIRECT_COMPLETE = "/volume2/docker/restic/offsite-direct.complete"
DIRECT_FIRST = "/volume2/docker/restic/offsite-direct.first-start"
BOX_REPO = "/home/u628131-sub2/restic-offsite"  # the Storage Box's repo, seen from inside the VM
MAIN_PATHS = ["/volume2/@home/jonaa", "/volume1/Media/Photos", "/volume1/Paperless", "/volume2/docker", "/var/lib/pi-roam"]
# the irreplaceable trees in upload order, smallest first (sets.sh)
TREES = ["/volume1/Resources", "/volume1/Games/Saves", "/volume1/Archive/tm-geoshots", "/volume1/Projects"]


def status() -> dict:
    return json.loads(machine.succeed(f"cat {STATUS}"))


def snapshots() -> list:
    return json.loads(machine.succeed(f"{RESTIC} snapshots --json"))


def ha_titles() -> list:
    """Titles of everything pushed to the fake Home Assistant (tests/fake-ha.nix) so far."""
    out = machine.succeed("cat /var/lib/fake-ha/requests.jsonl 2>/dev/null || true")
    return [json.loads(line)["body"]["title"] for line in out.splitlines() if line.strip()]


def wait_pushed(title: str, count: int) -> None:
    """Wait until `count` pushes carry `title` (OnFailure= runs nas-notify@ asynchronously)."""
    machine.wait_until_succeeds(
        f'test "$(grep -cF {shlex.quote(title)} /var/lib/fake-ha/requests.jsonl 2>/dev/null)" -ge {count}'
    )
    assert ha_titles().count(title) == count, (title, count, ha_titles())


FAILED = "NAS: restic-backup.service failed (exit-code)"
REFUSED = "NAS: restic-backup.service did not run (a unit it needs is down)"
OFFSITE_REFUSED = "NAS: restic-offsite.service did not run (a unit it needs is down)"
DIRECT_FAILED = "NAS: restic-offsite-irreplaceable.service failed (exit-code)"
DIRECT_REFUSED = "NAS: restic-offsite-irreplaceable.service did not run (a unit it needs is down)"
DIRECT_TIMEOUT = "NAS: restic-offsite-irreplaceable.service failed (timeout)"
OFFSITE_FAILED = "NAS: restic-offsite.service failed (exit-code)"
# warnings the scripts push themselves (nas-notify), without failing the run
NOTHING_COPIED = "NAS: restic-offsite: nothing copied"
UNREADABLE = "NAS: restic-offsite-irreplaceable: unreadable files"


def ha_messages(title: str) -> list:
    out = machine.succeed("cat /var/lib/fake-ha/requests.jsonl 2>/dev/null || true")
    bodies = [json.loads(line)["body"] for line in out.splitlines() if line.strip()]
    return [b["message"] for b in bodies if b["title"] == title]


def long_running(unit: str, on: bool) -> None:
    """Make `unit` stand in for a run of days (a sleep, state 'activating')."""
    dropin = f"/run/systemd/system/{unit}.d"
    if on:
        machine.succeed(
            f"mkdir -p {dropin} && printf '[Service]\\nExecStart=\\nExecStart=/run/current-system/sw/bin/sleep 3600\\n'"
            f" > {dropin}/fake.conf && systemctl daemon-reload"
        )
    else:
        machine.succeed(f"rm -rf {dropin} && systemctl daemon-reload")


def wait_activating(unit: str) -> None:
    machine.wait_until_succeeds(f'test "$(systemctl show -p ActiveState --value {unit})" = activating')


def unit_prop(unit: str, prop: str) -> str:
    return machine.succeed(f"systemctl show -p {prop} --value {unit}").strip()


def offsite_snapshots() -> list:
    return json.loads(machine.succeed(f"{OFFSITE} snapshots --json"))


def direct_snapshots() -> list:
    """The direct job's snapshots on the box (tags scheduled + offsite-direct), oldest first."""
    mine = [s for s in offsite_snapshots() if {"scheduled", "offsite-direct"} <= set(s.get("tags", []))]
    return sorted(mine, key=lambda s: s["time"])


def offsite_packs() -> set:
    return set(machine.succeed(f"{OFFSITE} list packs").split())


def unreferenced_packs() -> set:
    """Packs on the box that no snapshot references, as a tree upload that broke off leaves them
    (indexed: the next attempt reuses them, a prune deletes them). A backup, then forget only."""
    before = offsite_packs()
    machine.succeed("mkdir -p /volume2/junk && head -c 3000000 /dev/urandom > /volume2/junk/blob")
    machine.succeed(f"{OFFSITE} backup --host NAS --tag junk /volume2/junk")
    junk = [s["id"] for s in offsite_snapshots() if "junk" in s.get("tags", [])]
    assert len(junk) == 1, junk
    machine.succeed(f"{OFFSITE} forget {junk[0]} && rm -rf /volume2/junk")
    packs = offsite_packs() - before
    assert packs, "the junk backup wrote no pack"
    return packs


def log_size(path: str) -> int:
    return int(machine.succeed(f"stat -c %s {path} 2>/dev/null || echo 0").strip())


def log_since(path: str, offset: int) -> str:
    """What `path` got after it was `offset` bytes long: one run's part of an appended log."""
    return machine.succeed(f"tail -c +{offset + 1} {path}")


def run_copy(ok: bool) -> str:
    """Run the weekly copy, which must succeed (or fail, if not `ok`); its part of the log."""
    off = log_size(OFFSITE_LOG)
    if ok:
        machine.succeed("systemctl start restic-offsite.service")
    else:
        machine.fail("systemctl start restic-offsite.service")
    return log_since(OFFSITE_LOG, off)


start_all()
machine.wait_for_unit("multi-user.target")

with subtest("units and timers carry the UGOS schedule"):
    t = machine.succeed("systemctl cat restic-backup.timer")
    for want in ("OnCalendar=*-*-* 03:30:00", "Persistent=true", "RandomizedDelaySec=900"):
        assert want in t, (want, t)
    t = machine.succeed("systemctl cat restic-offsite.timer")
    for want in ("OnCalendar=Sun 04:30", "Persistent=true", "RandomizedDelaySec=30m"):
        assert want in t, (want, t)
    s = machine.succeed("systemctl cat " + UNIT)
    for want in (
        "EnvironmentFile=/volume2/docker/restic/restic.env",
        "Nice=15",
        "IOSchedulingClass=idle",
        "CPUSchedulingPolicy=idle",
        # docker only After= (a Wants= would start a docker that was stopped on purpose); the pools
        # Requisite= + After= (RequiresMountsFor= would mount them); the USB is After= only
        "After=network-online.target docker.service volume1.mount volume2.mount mnt-tier1\\x2dbackup.mount",
        "Requisite=volume1.mount volume2.mount",
        "Wants=network-online.target\n",
    ):
        assert want in s, (want, s)
    assert "RequiresMountsFor" not in s and "Requires=" not in s, s
    assert "Requisite=mnt-tier1" not in s, s
    o = machine.succeed("systemctl cat restic-offsite.service")
    assert "Requisite=volume2.mount\n" in o and "RequiresMountsFor" not in o, o
    t = machine.succeed("systemctl cat restic-offsite-irreplaceable.timer")
    for want in ("OnCalendar=*-*-* 01:30:00", "Persistent=true", "RandomizedDelaySec=900"):
        assert want in t, (want, t)
    d = machine.succeed("systemctl cat " + DIRECT_UNIT)
    for want in (
        "EnvironmentFile=/volume2/docker/restic/restic.env",
        "Nice=15",
        "IOSchedulingClass=idle",
        "CPUSchedulingPolicy=idle",
        "SuccessExitStatus=SIGTERM",  # a stop leaves a resumable run, no push
        "TimeoutStartSec=4d",  # but a run that never ends is pushed
        # both pools (trees on pool1; key, log, state on pool2), and nothing else
        "After=network-online.target volume1.mount volume2.mount\n",
        "Requisite=volume1.mount volume2.mount\n",
        "Wants=network-online.target\n",
    ):
        assert want in d, (want, d)
    # no USB disk, no mounting, no ordering against the USB run or the copy
    for unwanted in ("RequiresMountsFor", "Requires=", "mnt-tier1", "restic-backup", "restic-offsite.service"):
        assert unwanted not in d, (unwanted, d)
    for unit in (s, o, d):
        assert "OnFailure=nas-notify@%n.service" in unit, unit
    # scheduled; then stopped, so that no real elapse (01:30, 03:30, Sun 04:30) starts a run mid-test
    timers = "restic-backup.timer restic-offsite.timer restic-offsite-irreplaceable.timer"
    machine.succeed(f"systemctl is-active {timers}")
    machine.succeed(f"systemctl stop {timers}")

with subtest("no start while a pool is not mounted, and trying does not mount it"):
    machine.succeed("systemctl cat volume1.mount volume2.mount")  # the fstab units exist (noauto)
    machine.fail("mountpoint -q /volume1")
    out = machine.fail("systemctl start " + UNIT + " 2>&1")
    assert "dependency" in out.lower(), out
    # the point of Requisite= over RequiresMountsFor=: the failed start left the pools alone
    machine.fail("mountpoint -q /volume1")
    machine.fail("mountpoint -q /volume2")
    machine.succeed(f"test ! -e {STATUS}")
    wait_pushed(REFUSED, 1)  # a skipped night is pushed too (OnFailure= runs on a refused start)
    # the direct upload the same way: refused, nothing mounted, pushed
    out = machine.fail(f"systemctl start {DIRECT_UNIT} 2>&1")
    assert "dependency" in out.lower(), out
    machine.fail("mountpoint -q /volume1")
    machine.fail("mountpoint -q /volume2")
    wait_pushed(DIRECT_REFUSED, 1)

with subtest("fake NAS layout on mounted pools"):
    machine.succeed("systemctl start volume1.mount volume2.mount")
    machine.succeed("mountpoint -q /volume1 && mountpoint -q /volume2")
    layout = textwrap.dedent(
        r"""
        set -e
        mkdir -p /volume2/docker/restic /volume2/docker/archive-browser /volume2/docker/immich
        echo correct-horse > /volume2/docker/restic/backup.key
        chmod 600 /volume2/docker/restic/backup.key
        # restic.env as on the NAS, including the dead UGOS RESTIC_BIN that must be ignored
        cat > /volume2/docker/restic/restic.env <<'EOF'
        RESTIC_BIN=/nix/store/00000000000000000000000000000000-restic-0.19.0/bin/restic
        RESTIC_PASSWORD_FILE=/volume2/docker/restic/backup.key
        RESTIC_USB_LABEL=tier1-backup
        RESTIC_REPO_SUBDIR=restic
        RESTIC_CACHE_DIR=/volume2/docker/restic/cache
        EOF
        echo secret-material > /volume2/docker/restic/hetzner_ed25519
        echo compose > /volume2/docker/immich/compose.yml
        touch /run/fake-immich-running  # the immich_postgres container runs (docker path of the dump)
        touch /run/fake-paperless-running  # and paperless-db
        python3 - <<'EOF'
        import os, sqlite3
        c = sqlite3.connect("/volume2/docker/archive-browser/archive.db")
        c.execute("create table items (id integer primary key, name text)")
        c.executemany("insert into items (name) values (?)", [("a",), ("b",), ("c",)])
        c.commit()
        # the other SQLite DBs of backup.sh, each with one row naming it; jellyfin.db in WAL mode
        # with the row still in its -wal (the connection stays open until the script ends)
        for path in (
            "/volume2/docker/archive-browser/archiver.db",
            "/volume1/Archive/stuff/patreon/.patreon-dl/db.sqlite",
            "/volume2/docker/jellyfin/config/data/playback_reporting.db",
            "/volume2/docker/arr-stack/sonarr/sonarr.db",
            "/volume2/docker/arr-stack/radarr/radarr.db",
            "/volume2/docker/arr-stack/prowlarr/prowlarr.db",
            "/volume2/docker/arr-stack/jellyseerr/db/db.sqlite3",
            "/var/lib/pi-roam/.local/share/pi/pis/default/server/store.sqlite",
            "/var/lib/lldap/users.db",
            "/var/lib/authelia-main/db.sqlite3",
        ):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            d = sqlite3.connect(path)
            d.execute("create table t (name text)")
            d.execute("insert into t values (?)", (path,))
            d.commit()
            d.close()
        EOF
        mkdir -p /volume2/docker/jellyfin/config/data
        python3 - <<'EOF'
        import sqlite3
        d = sqlite3.connect("/volume2/docker/jellyfin/config/data/jellyfin.db")
        d.execute("pragma journal_mode=wal")
        d.execute("pragma wal_autocheckpoint=0")
        d.execute("create table t (name text)")
        d.execute("insert into t values ('jellyfin-in-wal')")
        d.commit()
        # no close(): os._exit skips the checkpoint, so the row lives only in the -wal
        import os; os._exit(0)
        EOF

        # main set
        mkdir -p /volume2/@home/jonaa/docs /volume2/@home/jonaa/projects/app/node_modules/pkg
        mkdir -p '/volume2/@home/jonaa/#recycle' /volume1/Media/Photos /volume1/Paperless
        echo note > /volume2/@home/jonaa/docs/note.txt
        echo skip > /volume2/@home/jonaa/projects/app/node_modules/pkg/skip.js
        echo gone > '/volume2/@home/jonaa/#recycle/gone.txt'
        echo jpg > /volume1/Media/Photos/img1.jpg
        echo pdf > /volume1/Paperless/doc1.pdf
        # irreplaceable set
        mkdir -p /volume1/Projects/proj '/volume1/Projects/proj/#recycle' /volume1/Games/Saves
        mkdir -p /volume1/Archive/tm-geoshots /volume1/Resources /volume1/Projects/proj/node_modules/dep
        echo code > /volume1/Projects/proj/main.rs
        echo old > '/volume1/Projects/proj/#recycle/old.rs'
        echo skip > /volume1/Projects/proj/node_modules/dep/skip.js
        echo sav > /volume1/Games/Saves/slot1.sav
        echo geo > /volume1/Archive/tm-geoshots/geo1.jpg
        echo res > /volume1/Resources/res1.bin
        """
    )
    machine.succeed(layout)

with subtest("USB disk with the repo, left UNMOUNTED"):
    machine.succeed("mkfs.ext4 -q -L tier1-backup /dev/vdb")
    machine.succeed("mkdir -p /mnt/tier1-backup && mount /dev/vdb /mnt/tier1-backup")
    machine.succeed(f"{RESTIC} init")
    machine.succeed("umount /mnt/tier1-backup")

with subtest("first run: mounts the USB itself, both path groups, host NAS"):
    machine.succeed("systemctl start " + UNIT)
    machine.succeed("mountpoint -q /mnt/tier1-backup")
    st = status()
    assert st["job"] == "restic-backup", st
    assert st["result"] == "success", st
    assert st["backup_rc"] == 0 and st["backup_main_rc"] == 0, st
    assert st["backup_irreplaceable_rc"] == 0 and st["irreplaceable_skipped"] is False, st
    assert st["forget_rc"] == 0 and st["check_rc"] == 0 and st["check"] == "ok", st
    assert st["deferred"] is False and st["days_unverified"] == 0, st
    assert st["snapshot_count"] == 2 and st["latest_snapshot_id"], st
    assert st["note"] == "" and st["remedy"] == "", st
    machine.succeed(f"stat -c %a {STATUS} | grep -x 644")

    snaps = snapshots()
    assert {s["hostname"] for s in snaps} == {"NAS"}, snaps
    main = [s for s in snaps if "irreplaceable" not in s["tags"]]
    irr = [s for s in snaps if "irreplaceable" in s["tags"]]
    assert len(main) == 1 and len(irr) == 1, snaps
    assert main[0]["tags"] == ["scheduled"], main
    assert sorted(irr[0]["tags"]) == ["irreplaceable", "scheduled"], irr
    assert sorted(main[0]["paths"]) == sorted(
        MAIN_PATHS
    ), main
    assert sorted(irr[0]["paths"]) == sorted(
        [
            "/volume1/Projects",
            "/volume1/Games/Saves",
            "/volume1/Archive/tm-geoshots",
            "/volume1/Resources",
        ]
    ), irr

    main_ls = machine.succeed(f"{RESTIC} ls {main[0]['id']}")
    irr_ls = machine.succeed(f"{RESTIC} ls {irr[0]['id']}")
    for want in (
        "/volume2/@home/jonaa/docs/note.txt",
        "/volume1/Media/Photos/img1.jpg",
        "/volume1/Paperless/doc1.pdf",
        "/volume2/docker/immich/compose.yml",
        "/volume2/docker/restic/dumps/immich.sql",
        "/volume2/docker/restic/dumps/paperless.sql",
        "/volume2/docker/restic/dumps/archive-browser.db",
    ):
        assert want in main_ls, (want, main_ls)
    for gone in ("node_modules", "#recycle", "restic/backup.key", "restic/backup.log"):
        assert gone not in main_ls, (gone, main_ls)
    for want in (
        "/volume1/Projects/proj/main.rs",
        "/volume1/Games/Saves/slot1.sav",
        "/volume1/Archive/tm-geoshots/geo1.jpg",
        "/volume1/Resources/res1.bin",
    ):
        assert want in irr_ls, (want, irr_ls)
    assert "#recycle" not in irr_ls and "node_modules" not in irr_ls, irr_ls

    dumps = "/volume2/docker/restic/dumps"
    assert "fake pg_dumpall of immich_postgres (user postgres)" in machine.succeed(f"cat {dumps}/immich.sql")
    assert "fake pg_dumpall of paperless-db (user paperless)" in machine.succeed(f"cat {dumps}/paperless.sql")
    machine.succeed(f"grep -q 'WARN: jellystat failed' {LOG}")  # a failed dump is only a warning
    assert "-- dump immich\n   ok" in machine.succeed(f"cat {LOG}"), "the docker path took the immich dump"
    rows = machine.succeed(
        f"python3 -c \"import sqlite3; print(sqlite3.connect('{dumps}/archive-browser.db')"
        ".execute('select count(*) from items').fetchone()[0])\""
    )
    assert rows.strip() == "3", rows
    assert st["failed_dumps"] == [], st
    assert "fake pg_dumpall of ghostfolio-gf-postgres-1 (user ghostfolio)" in machine.succeed(
        f"cat {dumps}/ghostfolio.sql"
    )
    assert "mariadb-dump" in machine.succeed(f"cat {dumps}/firefly.sql")
    # every SQLite dump: its own row, one self-contained file (no -wal), integrity ok
    check = textwrap.dedent(
        """
        import json, sqlite3, sys
        out = {}
        for name in sys.argv[1:]:
            c = sqlite3.connect(f"file:/volume2/docker/restic/dumps/{name}.db?mode=ro", uri=True)
            out[name] = [
                c.execute("pragma journal_mode").fetchone()[0],
                c.execute("pragma integrity_check").fetchone()[0],
                c.execute("select name from t").fetchone()[0],
            ]
        print(json.dumps(out))
        """
    )
    machine.succeed(f"cat > /tmp/check-dumps.py <<'EOF'\n{check}\nEOF")
    names = ["archiver", "patreon-dl", "jellyfin", "jellyfin-playback-reporting"]
    names += ["sonarr", "radarr", "prowlarr", "jellyseerr", "pi-roam", "lldap", "authelia"]
    got = json.loads(machine.succeed("python3 /tmp/check-dumps.py " + " ".join(names)))
    assert got["jellyfin"] == ["delete", "ok", "jellyfin-in-wal"], got  # the row that was only in the -wal
    assert got["patreon-dl"][2] == "/volume1/Archive/stuff/patreon/.patreon-dl/db.sqlite", got
    assert all(v[:2] == ["delete", "ok"] for v in got.values()), got
    for name in names:
        assert f"/volume2/docker/restic/dumps/{name}.db" in main_ls, (name, main_ls)
    machine.fail(f"ls {dumps}/*.tmp")
    machine.succeed(f"grep -q 'no parent snapshot found' {LOG}")
    machine.succeed(f"grep -q 'done: backup=0 forget=0 check=0 unverified=0d' {LOG}")

with subtest("second run: found its parents although the hostname is not NAS"):
    # From here on Jellyfin is the native one (../jellyfin.nix): its database is the one to dump.
    native = "/volume2/docker/jellyfin-native"
    machine.succeed(
        f"mkdir -p {native}/config/data && cp /volume2/docker/jellyfin/config/data/playback_reporting.db {native}/config/data/",
        f"python3 -c \"import sqlite3; d = sqlite3.connect('{native}/config/data/jellyfin.db'); d.execute('create table t (name text)'); d.execute('insert into t values (?)', ('native',)); d.commit()\"",
        f"touch {native}/.native",
    )
    machine.succeed("systemctl start " + UNIT)
    # restic says it in the log (forget also keeps the oldest snapshot of each bucket, so the
    # repo itself is no good witness here)
    out = machine.succeed(f"grep -c 'using parent snapshot' {LOG}")
    assert int(out) == 2, out
    assert int(machine.succeed(f"grep -c 'no parent snapshot found' {LOG}")) == 2
    got = json.loads(machine.succeed("python3 /tmp/check-dumps.py jellyfin"))
    assert got["jellyfin"][2] == "native", got

with subtest("the Storage Box, holding what UGOS left there"):
    # the box: a key pair, an authorized user (sshd on :23, see test.nix) and an initialized repo
    machine.succeed(
        "rm -f /volume2/docker/restic/hetzner_ed25519"  # the layout dropped a fake one (ssh-keygen would ask)
        " && ssh-keygen -q -t ed25519 -N '' -f /volume2/docker/restic/hetzner_ed25519"
        " && install -d -m 700 -o u628131-sub2 -g users /home/u628131-sub2/.ssh"
        " && install -m 600 -o u628131-sub2 -g users /volume2/docker/restic/hetzner_ed25519.pub"
        " /home/u628131-sub2/.ssh/authorized_keys"
    )
    machine.wait_for_open_port(23)
    machine.succeed(f"{OFFSITE} init")  # also pins the host key in root's known_hosts (accept-new)
    # The one-off direct upload from UGOS (2026-11-03): Resources finished, the rest broke off.
    machine.succeed(
        f"{OFFSITE} backup --host NAS --tag offsite-direct --tag irreplaceable --exclude '**/#recycle'"
        " /volume1/Resources"
    )
    one_off = [s for s in offsite_snapshots() if "offsite-direct" in s.get("tags", [])]
    assert len(one_off) == 1 and one_off[0]["paths"] == ["/volume1/Resources"], one_off
    ONE_OFF = one_off[0]["id"]
    JUNK = unreferenced_packs()  # what the trees that broke off had uploaded
    # A retired path group, copied long ago (the copy had no filter then).
    machine.succeed(f"{RESTIC} backup --host NAS --tag scheduled /volume2/@home/jonaa/docs /volume1/Media/Photos")
    retired = [s for s in snapshots() if len(s["paths"]) == 2]
    assert len(retired) == 1, retired
    RETIRED_SRC = retired[0]["id"]
    machine.succeed(f"{OFFSITE} copy --from-repo {REPO} --from-password-file {PW} {RETIRED_SRC}")
    RETIRED = [s["id"] for s in offsite_snapshots() if s.get("original") == RETIRED_SRC]
    assert len(RETIRED) == 1, offsite_snapshots()
    # The UGOS seed of the irreplaceable set on the USB disk: per-tree snapshots.
    machine.succeed(f"{RESTIC} backup --host NAS --tag seed --tag irreplaceable /volume1/Projects")
    # A main-set night with a source missing (rc=3): only 3 of the 4 paths recorded.
    machine.succeed(f"{RESTIC} backup --host NAS --tag scheduled /volume2/@home/jonaa /volume1/Media/Photos /volume2/docker")
    short = [s for s in snapshots() if len(s["paths"]) == 3]
    assert len(short) == 1, short
    SHORT_MAIN = short[0]["id"]
    # Anything else that reaches the USB repo, another host's say.
    machine.succeed(f"{RESTIC} backup --host nas /volume1/Paperless")

with subtest("weekly copy: all but the irreplaceable set, no prune before a direct run finished"):
    off = log_size(OFFSITE_LOG)
    machine.succeed("systemctl start restic-offsite.service")  # oneshot: blocks until the copy is done
    local = {s["id"]: s for s in snapshots()}
    # by exclusion: every local snapshot not tagged irreplaceable or seed
    shipped = {i for i, s in local.items() if not {"irreplaceable", "seed"} & set(s.get("tags", []))}
    assert SHORT_MAIN in shipped and RETIRED_SRC in shipped and len(shipped) >= 5, local
    offsite = offsite_snapshots()
    # `restic copy` gives the copies new ids and records the source id in `original`
    copied = {s["original"]: s for s in offsite if "original" in s}
    assert set(copied) == shipped, (shipped, offsite)  # the 3-path night and the other host too
    assert all(copied[i]["tree"] == local[i]["tree"] for i in shipped), (local, offsite)
    assert [s.get("original") for s in offsite].count(RETIRED_SRC) == 1, offsite  # not copied again
    # no irreplaceable USB snapshot went offsite: neither the 4-path group nor a seed
    assert not [s for s in offsite if sorted(s["paths"]) == sorted(TREES)], offsite
    assert not [s for s in offsite if "seed" in s.get("tags", [])], offsite
    assert ONE_OFF in {s["id"] for s in offsite}, offsite
    run = log_since(OFFSITE_LOG, off)
    assert "copy attempt 1" in run and "FAILED" not in run, run
    assert "no direct run has finished yet): prune deferred" in run, run
    assert "Applying Policy" in run and "running prune" not in run, run  # forget only
    assert "offsite done OK (prune deferred)" in run, run
    assert JUNK <= offsite_packs(), "the packs of the broken-off upload are gone"
    # no direct run yet: the clock for a first complete one starts at this copy
    FIRST = machine.succeed(f"cat {DIRECT_FIRST}").strip()
    assert FIRST.isdigit(), FIRST
    machine.succeed(f"test ! -e {DIRECT_COMPLETE}")

with subtest("direct upload: one snapshot per tree, host NAS, its tags, the one-off's as parent"):
    machine.succeed("umount /mnt/tier1-backup")  # it needs no USB disk
    before = {s["id"] for s in offsite_snapshots()}
    machine.succeed("systemctl start " + DIRECT_UNIT)  # oneshot: blocks until the run is done
    assert unit_prop(DIRECT_UNIT, "Result") == "success"
    machine.succeed(f"grep -q '^complete ' {DIRECT_STATE}")
    assert machine.succeed(f"cat {DIRECT_COMPLETE}").strip().isdigit()
    assert machine.succeed(f"cat {DIRECT_FIRST}").strip() == FIRST  # set once, never moved
    new = [s for s in direct_snapshots() if s["id"] not in before]
    assert [s["paths"] for s in new] == [[t] for t in TREES], new  # one per tree, smallest first
    for s in new:
        assert s["hostname"] == "NAS", s
        assert sorted(s["tags"]) == ["irreplaceable", "offsite-direct", "scheduled"], s
    DIRECT_1 = {s["paths"][0]: s for s in new}
    # restic continues the one-off: its Resources snapshot is the parent, the others start afresh
    assert DIRECT_1["/volume1/Resources"].get("parent") == ONE_OFF, DIRECT_1
    assert all("parent" not in DIRECT_1[t] for t in TREES[1:]), DIRECT_1
    run = machine.succeed(f"cat {DIRECT_LOG}")  # the first run: the whole log
    assert run.count("using parent snapshot") == 1 and run.count("no parent snapshot found") == 3, run
    assert "offsite direct done OK" in run, run
    for tree, file in zip(TREES, ["res1.bin", "slot1.sav", "geo1.jpg", "proj/main.rs"]):
        ls = machine.succeed(f"{OFFSITE} ls {DIRECT_1[tree]['id']}")
        assert f"{tree}/{file}" in ls, (tree, ls)
        assert "#recycle" not in ls and "node_modules" not in ls, (tree, ls)
    journal = machine.succeed(f"journalctl -u {DIRECT_UNIT} -o cat")
    assert all(f"ok: {t}" in journal for t in TREES), journal  # the outcome per tree, for the push
    machine.succeed("mount /dev/vdb /mnt/tier1-backup")
    # the same excludes as the USB set's snapshots of the same trees
    usb_irr = [s for s in snapshots() if sorted(s["paths"]) == sorted(TREES)]
    assert all(s.get("excludes") == usb_irr[-1].get("excludes") for s in new), (new, usb_irr)

with subtest("second direct run: every tree from its parent"):
    off = log_size(DIRECT_LOG)
    before = {s["id"] for s in offsite_snapshots()}
    machine.succeed("systemctl start " + DIRECT_UNIT)
    new = [s for s in direct_snapshots() if s["id"] not in before]
    assert {s["paths"][0]: s.get("parent") for s in new} == {t: s["id"] for t, s in DIRECT_1.items()}, new
    DIRECT_2 = {s["paths"][0]: s["id"] for s in new}
    run = log_since(DIRECT_LOG, off)
    assert run.count("using parent snapshot") == 4 and "no parent snapshot found" not in run, run

with subtest("weekly copy after a complete direct run: forget and prune run again"):
    off = log_size(OFFSITE_LOG)
    machine.succeed("systemctl start restic-offsite.service")
    run = log_since(OFFSITE_LOG, off)
    assert "deferred" not in run and "running prune" in run and "offsite done OK" in run, run
    assert not JUNK & offsite_packs(), "the prune left the unreferenced packs"
    ids = {s["id"] for s in offsite_snapshots()}
    assert set(DIRECT_2.values()) <= ids and RETIRED[0] in ids, ids  # the newest of each tree, the retired group

with subtest("a direct run going: no second one, the copy defers forget+prune, the USB run does not"):
    long_running(DIRECT_UNIT, True)
    machine.succeed(f"systemctl start --no-block {DIRECT_UNIT}")
    wait_activating(DIRECT_UNIT)
    invocation = unit_prop(DIRECT_UNIT, "InvocationID")
    # a second start (by hand; the timer cannot fire while its unit runs) merges into the running one
    machine.succeed(f"systemctl start --no-block {DIRECT_UNIT}")
    assert unit_prop(DIRECT_UNIT, "ActiveState") == "activating", unit_prop(DIRECT_UNIT, "ActiveState")
    assert unit_prop(DIRECT_UNIT, "InvocationID") == invocation, "a second run started"
    off = log_size(OFFSITE_LOG)
    machine.succeed("systemctl start restic-offsite.service")  # exit 0: a deferral is no failure
    run = log_since(OFFSITE_LOG, off)
    assert "running (restic-offsite-irreplaceable.service): forget+prune deferred" in run, run
    assert "Applying Policy" not in run and "offsite done OK (forget+prune deferred)" in run, run
    machine.succeed("systemctl start " + UNIT)  # another repo: the USB run prunes and checks as usual
    st = status()
    assert st["result"] == "success" and st["deferred"] is False and st["check"] == "ok", st
    out = machine.fail("restic-offsite-prune 2>&1")
    assert "is running" in out, out
    out = machine.fail("restic-offsite-prune --force 2>&1")  # --force never while a run goes
    assert "is running" in out, out
    machine.succeed("systemctl stop " + DIRECT_UNIT)
    assert unit_prop(DIRECT_UNIT, "Result") == "success"  # a stopped run is no failure (no push)
    long_running(DIRECT_UNIT, False)
    # a direct backup started by hand counts as running too (a script called restic that sleeps)
    machine.succeed(
        "mkdir -p /tmp/fake-direct"
        " && printf '#!/bin/sh\\n/run/current-system/sw/bin/sleep 3600\\n' > /tmp/fake-direct/restic"
        " && chmod +x /tmp/fake-direct/restic"
    )
    machine.succeed(
        "systemd-run --unit=fake-direct /tmp/fake-direct/restic -r sftp:box backup --tag offsite-direct /volume1/Projects"
    )
    out = machine.fail("restic-offsite-prune 2>&1")
    assert "is running" in out, out
    # and the unit does not start a second upload of the same trees beside it
    state, off = machine.succeed(f"cat {DIRECT_STATE}"), log_size(DIRECT_LOG)
    machine.succeed("systemctl start " + DIRECT_UNIT)  # exit 0 at once
    assert "skipped: a direct upload started by hand is running" in log_since(DIRECT_LOG, off)
    assert "attempt 1" not in log_since(DIRECT_LOG, off) and machine.succeed(f"cat {DIRECT_STATE}") == state
    machine.succeed("systemctl stop fake-direct.service")

with subtest("an SFTP drop: the attempt is retried, the run completes"):
    off = log_size(DIRECT_LOG)
    machine.succeed("systemctl stop sshd.service")
    machine.succeed(f"systemctl start --no-block {DIRECT_UNIT}")
    machine.wait_until_succeeds(f"tail -c +{off + 1} {DIRECT_LOG} | grep -q 'Resources: attempt 1 failed'")
    machine.succeed("systemctl start sshd.service")
    machine.wait_for_open_port(23)
    machine.wait_until_succeeds(f'test "$(systemctl show -p ActiveState --value {DIRECT_UNIT})" = inactive')
    assert unit_prop(DIRECT_UNIT, "Result") == "success"
    run = log_since(DIRECT_LOG, off)
    assert "--- /volume1/Resources: attempt 2" in run and "offsite direct done OK" in run, run
    machine.succeed(f"grep -q '^complete ' {DIRECT_STATE}")

with subtest("a tree that fails: pushed, the run incomplete, the prunes wait, --force prunes"):
    junk = unreferenced_packs()
    before = {s["id"] for s in offsite_snapshots()}
    machine.succeed("mv /volume1/Games/Saves /volume1/Games/Saves.away")
    machine.fail("systemctl start " + DIRECT_UNIT)
    wait_pushed(DIRECT_FAILED, 1)
    assert "not backed up: /volume1/Games/Saves" in ha_messages(DIRECT_FAILED)[0], ha_messages(DIRECT_FAILED)
    state = machine.succeed(f"cat {DIRECT_STATE}")
    assert state.startswith("incomplete ") and state.strip().endswith(" /volume1/Games/Saves"), state
    new = [s for s in direct_snapshots() if s["id"] not in before]
    assert [s["paths"][0] for s in new] == [t for t in TREES if t != "/volume1/Games/Saves"], new
    off = log_size(OFFSITE_LOG)
    machine.succeed("systemctl start restic-offsite.service")
    run = log_since(OFFSITE_LOG, off)
    assert "prune deferred" in run and "Applying Policy" in run and "running prune" not in run, run
    assert junk <= offsite_packs(), "the copy pruned the unfinished upload's packs"
    out = machine.fail("restic-offsite-prune 2>&1")
    assert "incomplete" in out and "--force" in out, out
    assert junk <= offsite_packs(), "restic-offsite-prune pruned the unfinished upload's packs"
    out = machine.fail("restic-offsite-prune --force --dry-run 2>&1")  # one --force, nothing else
    assert "usage" in out, out
    assert junk <= offsite_packs(), "--force --dry-run pruned for real"
    machine.succeed("restic-offsite-prune --force")
    assert not junk & offsite_packs(), "--force did not prune"
    machine.succeed(f"grep -q -- '-- --force: direct upload incomplete' {OFFSITE_LOG}")
    machine.succeed("mv /volume1/Games/Saves.away /volume1/Games/Saves")
    machine.succeed("systemctl start " + DIRECT_UNIT)
    machine.succeed(f"grep -q '^complete ' {DIRECT_STATE}")

with subtest("the copy without the USB disk: Hetzner's retention still runs, the skipped copy is pushed"):
    machine.succeed("umount /mnt/tier1-backup")
    run = run_copy(True)  # a warning, no failure
    assert "not mounted: nothing copied this week" in run and "copy attempt" not in run, run
    assert "Applying Policy" in run and "offsite done OK (nothing copied)" in run, run
    wait_pushed(NOTHING_COPIED, 1)
    machine.succeed("mount /dev/vdb /mnt/tier1-backup")

with subtest("the copy: a forget it cannot lock is deferred, any other forget failure fails it"):
    # a backup holding the box's lock, as a direct run that started in between would
    machine.succeed("mkdir -p /volume2/slow && head -c 2000000 /dev/urandom > /volume2/slow/blob")
    machine.succeed(  # a transient unit's PATH lacks the system profile (restic, ssh)
        "systemd-run --unit=slow-backup --setenv=PATH=/run/current-system/sw/bin"
        " /run/current-system/sw/bin/bash -c "
        + shlex.quote(f"{OFFSITE} --limit-upload 1 backup --host NAS --tag slow /volume2/slow")
    )
    machine.wait_until_succeeds(
        f"systemctl is-active -q slow-backup.service && {OFFSITE} list locks --no-lock | grep -q .", timeout=120
    )
    run = run_copy(True)
    assert "the repository is locked" in run and "offsite done OK (forget deferred: locked)" in run, run
    machine.succeed("systemctl stop slow-backup.service && rm -rf /volume2/slow")
    # snapshot files the box does not let it delete: forget fails with rc=3, so does the copy
    machine.succeed("systemctl start " + DIRECT_UNIT)  # one more snapshot per tree, so forget has some to remove
    machine.succeed(f"chmod a-w {BOX_REPO}/snapshots && umount /mnt/tier1-backup")  # no copy, nothing written
    run = run_copy(False)
    assert "FAILED: forget/prune rc=3" in run and "offsite FAILED" in run, run
    wait_pushed(OFFSITE_FAILED, 1)
    assert "forget/prune rc=3" in ha_messages(OFFSITE_FAILED)[0], ha_messages(OFFSITE_FAILED)
    wait_pushed(NOTHING_COPIED, 2)
    machine.succeed(f"chmod u+w {BOX_REPO}/snapshots && mount /dev/vdb /mnt/tier1-backup")

with subtest("the copy fails (pushed) once the direct upload has not completed for 8 days"):
    machine.succeed(f"date -d '10 days ago' +%s > {DIRECT_COMPLETE}")
    run = run_copy(False)
    assert "FAILED: the direct upload last completed 10d ago (limit 8d)" in run, run
    wait_pushed(OFFSITE_FAILED, 2)
    # before the first complete run the clock runs from the first start (the initial upload takes days)
    machine.succeed(f"rm {DIRECT_COMPLETE} && date -d '3 days ago' +%s > {DIRECT_FIRST}")
    assert "offsite done OK" in run_copy(True)
    machine.succeed(f"date -d '10 days ago' +%s > {DIRECT_FIRST}")
    run = run_copy(False)
    assert "has not completed once in the 10d since its first start (limit 8d)" in run, run
    wait_pushed(OFFSITE_FAILED, 3)
    machine.succeed("systemctl start " + DIRECT_UNIT)  # a complete run resets the clock
    assert "offsite done OK" in run_copy(True)

with subtest("the direct upload: unreadable files are a warning push, an unwritable state fails it"):
    # a file that even root cannot read (a write-only sysctl bound into the tree): rc=3
    machine.succeed(
        "touch /volume1/Resources/unreadable"
        " && mount --bind /proc/sys/vm/drop_caches /volume1/Resources/unreadable"
    )
    machine.fail("cat /volume1/Resources/unreadable")
    off = log_size(DIRECT_LOG)
    machine.succeed("systemctl start " + DIRECT_UNIT)  # rc=3 is no failure
    assert "ok: /volume1/Resources (some files unreadable, rc=3)" in log_since(DIRECT_LOG, off)
    machine.succeed(f"grep -q '^complete ' {DIRECT_STATE}")
    wait_pushed(UNREADABLE, 1)
    assert "/volume1/Resources" in ha_messages(UNREADABLE)[0], ha_messages(UNREADABLE)
    machine.succeed("umount /volume1/Resources/unreadable && rm /volume1/Resources/unreadable")
    # every tree done, but the age stamp cannot be written: the run fails, the state stays "running"
    machine.succeed(f"mkdir {DIRECT_COMPLETE}.tmp")
    machine.fail("systemctl start " + DIRECT_UNIT)
    wait_pushed(DIRECT_FAILED, 2)
    state = machine.succeed(f"cat {DIRECT_STATE}")
    assert state.startswith("running "), state
    machine.succeed(f"rmdir {DIRECT_COMPLETE}.tmp")
    machine.succeed("systemctl start " + DIRECT_UNIT)
    machine.succeed(f"grep -q '^complete ' {DIRECT_STATE}")

with subtest("a run that never ends times out, and that is pushed although SIGTERM counts as clean"):
    dropin = f"/run/systemd/system/{DIRECT_UNIT}.d"
    machine.succeed(
        f"mkdir -p {dropin} && printf '[Service]\\nExecStart=\\nExecStart=/run/current-system/sw/bin/sleep 3600"
        f"\\nTimeoutStartSec=5s\\n' > {dropin}/fake.conf && systemctl daemon-reload"
    )
    machine.fail("systemctl start " + DIRECT_UNIT)  # gives up after 5 s
    assert unit_prop(DIRECT_UNIT, "Result") == "timeout", unit_prop(DIRECT_UNIT, "Result")
    wait_pushed(DIRECT_TIMEOUT, 1)
    long_running(DIRECT_UNIT, False)  # removes the drop-in
    machine.succeed("systemctl reset-failed " + DIRECT_UNIT)

with subtest("a running seed job defers forget+check (copy_running), as a warning-free no-op"):
    before = {s["id"] for s in snapshots()}
    # a process whose command line looks like a hand-started `restic backup --tag seed ...`
    # (a script called restic that sleeps, so its own command line stays intact)
    machine.succeed(
        "mkdir -p /tmp/fake-seed"
        " && printf '#!/bin/sh\\n/run/current-system/sw/bin/sleep 3600\\n' > /tmp/fake-seed/restic"
        " && chmod +x /tmp/fake-seed/restic"
    )
    machine.succeed("systemd-run --unit=fake-seed /tmp/fake-seed/restic backup --tag seed /volume1/Projects")
    machine.succeed("systemctl is-active fake-seed.service")
    machine.succeed(
        "tr '\\0' ' ' < /proc/$(systemctl show -p MainPID --value fake-seed.service)/cmdline"
        " | grep -q 'restic backup --tag seed'"
    )
    machine.succeed("systemctl start " + UNIT)  # exit 0: deferral is not a failure
    st = status()
    assert st["result"] == "deferred" and st["deferred"] is True, st
    assert st["check"] == "deferred" and st["forget_rc"] == 11 and st["check_rc"] == 11, st
    assert st["backup_rc"] == 0 and st["days_unverified"] == 0, st
    assert "restic unlock" in st["remedy"] and st["note"], st
    machine.succeed(f"grep -q 'skipping unlock' {LOG}")
    # only the main group ran: the seed is writing the irreplaceable set itself
    assert st["irreplaceable_skipped"] is True and st["backup_irreplaceable_rc"] == 0, st
    machine.succeed(f"grep -q 'skipping the irreplaceable group' {LOG}")
    new = [s for s in snapshots() if s["id"] not in before]
    assert len(new) == 1 and "irreplaceable" not in new[0]["tags"], new
    assert new[0]["parent"] in before, new

with subtest("a deferral that never resolves goes red after MAX_UNVERIFIED_DAYS"):
    machine.succeed("date -d '10 days ago' +%s > /volume2/docker/restic/.verify-state")
    machine.fail("systemctl start " + UNIT)
    st = status()
    assert st["result"] == "failed" and st["days_unverified"] == 10, st
    assert "unverified for 10d" in st["note"], st
    wait_pushed(FAILED, 1)

with subtest("seed finished: prune+check run again and the clock resets"):
    machine.succeed("systemctl stop fake-seed.service")
    machine.succeed("systemctl start " + UNIT)
    st = status()
    assert st["result"] == "success" and st["check"] == "ok", st
    assert st["days_unverified"] == 0 and st["deferred"] is False, st
    assert st["irreplaceable_skipped"] is False and st["backup_irreplaceable_rc"] == 0, st

with subtest("the seed unit is found by name too, not only by its command line"):
    before = {s["id"] for s in snapshots()}
    # `sleep 3600` has no "restic" in it: only the restic-seed-irreplaceable.service probe sees it
    machine.succeed("systemd-run --unit=restic-seed-irreplaceable /run/current-system/sw/bin/sleep 3600")
    machine.succeed("systemctl start " + UNIT)
    st = status()
    assert st["result"] == "deferred" and st["irreplaceable_skipped"] is True, st
    new = [s for s in snapshots() if s["id"] not in before]
    assert len(new) == 1 and "irreplaceable" not in new[0]["tags"], new
    machine.succeed("systemctl stop restic-seed-irreplaceable.service")
    machine.succeed("systemctl start " + UNIT)  # seed gone: the group runs again, deferral cleared
    st = status()
    assert st["result"] == "success" and st["irreplaceable_skipped"] is False, st

with subtest("a running restic-offsite.service (state 'activating') defers too"):
    long_running("restic-offsite.service", True)
    machine.succeed("systemctl start --no-block restic-offsite.service")
    wait_activating("restic-offsite.service")
    machine.succeed("systemctl start " + UNIT)
    assert status()["result"] == "deferred", status()
    machine.succeed("systemctl stop restic-offsite.service")
    long_running("restic-offsite.service", False)
    machine.succeed("systemctl start " + UNIT)  # clears the deferral again
    assert status()["result"] == "success", status()

with subtest("a missing source is rc=3: a warning, still success"):
    machine.succeed("rm -rf /volume1/Games/Saves")
    machine.succeed("systemctl start " + UNIT)
    st = status()
    assert st["backup_main_rc"] == 0 and st["backup_irreplaceable_rc"] == 3, st
    assert st["backup_rc"] == 3 and st["result"] == "success", st
    assert "unreadable" in st["note"], st

with subtest("immich dump after the cutover: no container, native postgres, not yet restored"):
    dump = "/volume2/docker/restic/dumps/immich.sql"
    docker_dump = machine.succeed(f"cat {dump}")
    assert "fake pg_dumpall of immich_postgres" in docker_dump, docker_dump
    machine.succeed("rm -f /run/fake-immich-running")  # containers stopped (restart=no)
    # The module's empty database has no asset table: dumping it would replace the real dump.
    machine.fail("systemctl start " + UNIT)
    st = status()
    assert st["result"] == "failed" and "immich database dump failed" in st["note"], st
    assert st["backup_rc"] in (0, 3), st  # restic itself was fine, the dump is what failed
    assert machine.succeed(f"cat {dump}") == docker_dump  # never truncated
    machine.fail(f"ls {dump}.tmp")
    machine.succeed(f"grep -q 'WARN: immich failed: no running immich_postgres container' {LOG}")
    wait_pushed(FAILED, 2)

with subtest("immich dump with the restored native database (runuser pg_dumpall)"):
    machine.wait_for_unit("postgresql.target")
    machine.succeed("sudo -u postgres psql -d immich -c 'create table asset (id int); insert into asset values (42)'")
    machine.succeed("sudo -u postgres psql -d paperless -c 'create table paperless_marker (id int); insert into paperless_marker values (31415)'")
    machine.succeed("systemctl start " + UNIT)
    st = status()
    assert st["result"] == "success", st
    native = machine.succeed(f"cat {dump}")
    assert "CREATE TABLE public.asset" in native and "42" in native, native
    assert "fake pg_dumpall" not in native, native
    # the shared cluster's dump leaves the paperless database out
    assert "paperless_marker" not in native and "31415" not in native, native
    assert "CREATE DATABASE paperless" not in native, native
    assert "-- dump immich\n   ok" in machine.succeed(f"cat {LOG}")
    machine.fail(f"ls {dump}.tmp")

with subtest("a failing immich dump keeps the previous dump and fails the run"):
    machine.succeed("touch /run/fake-immich-running /run/fake-immich-broken")
    machine.fail("systemctl start " + UNIT)
    st = status()
    assert st["result"] == "failed" and "immich database dump failed" in st["note"], st
    assert st["failed_dumps"] == ["immich"], st
    assert machine.succeed(f"cat {dump}") == native  # a failed dump did not truncate or replace it
    machine.fail(f"ls {dump}.tmp")
    wait_pushed(FAILED, 3)
    machine.succeed("rm -f /run/fake-immich-running /run/fake-immich-broken")
    machine.succeed("systemctl start " + UNIT)  # and it recovers
    assert status()["result"] == "success", status()

with subtest("paperless dump after the cutover: no container, native database not restored"):
    dump = "/volume2/docker/restic/dumps/paperless.sql"
    docker_dump = machine.succeed(f"cat {dump}")
    assert "fake pg_dumpall of paperless-db (user paperless)" in docker_dump, docker_dump
    machine.succeed("rm -f /run/fake-paperless-running")  # container stopped (restart=no)
    # the module's empty database: no documents_document at all
    machine.fail("systemctl start " + UNIT)
    st = status()
    assert st["result"] == "failed" and "paperless database dump failed" in st["note"], st
    assert "immich" not in st["note"], st  # immich is fine (native, restored)
    assert machine.succeed(f"cat {dump}") == docker_dump  # never truncated
    machine.fail(f"ls {dump}.tmp")
    machine.succeed(f"grep -q 'WARN: paperless failed: no running paperless-db container' {LOG}")
    wait_pushed(FAILED, 4)
    # migrated but empty (a start before the restore): still not the database worth a backup
    machine.succeed("sudo -u postgres psql -d paperless -c 'create table documents_document (id int)'")
    machine.fail("systemctl start " + UNIT)
    assert "paperless database dump failed" in status()["note"], status()
    assert machine.succeed(f"cat {dump}") == docker_dump
    wait_pushed(FAILED, 5)

with subtest("paperless dump with the restored native database (runuser pg_dump --create)"):
    machine.succeed("sudo -u postgres psql -d paperless -c 'insert into documents_document values (157)'")
    machine.succeed("systemctl start " + UNIT)
    st = status()
    assert st["result"] == "success", st
    native = machine.succeed(f"cat {dump}")
    assert "CREATE DATABASE paperless" in native and "CREATE TABLE public.documents_document" in native, native
    assert "157" in native and "fake pg_dumpall" not in native, native
    assert "CREATE TABLE public.asset" not in native, "only the paperless database, not the cluster"
    machine.fail(f"ls {dump}.tmp")

with subtest("a failing paperless dump (container back, rollback) keeps the previous dump and fails the run"):
    machine.succeed("touch /run/fake-paperless-running /run/fake-paperless-broken")
    machine.fail("systemctl start " + UNIT)
    st = status()
    assert st["result"] == "failed" and "paperless database dump failed" in st["note"], st
    assert machine.succeed(f"cat {dump}") == native
    machine.fail(f"ls {dump}.tmp")
    wait_pushed(FAILED, 6)
    machine.succeed("rm -f /run/fake-paperless-broken")
    machine.succeed("systemctl start " + UNIT)  # the docker path again, as after a rollback
    assert status()["result"] == "success", status()
    assert "fake pg_dumpall of paperless-db" in machine.succeed(f"cat {dump}")

with subtest("failed SQLite, Firefly and Ghostfolio dumps fail the run and keep the previous dumps"):
    dumps = "/volume2/docker/restic/dumps"
    kept = ("sonarr.db", "radarr.db", "patreon-dl.db", "firefly.sql", "ghostfolio.sql")
    digests = {n: machine.succeed(f"sha256sum < {dumps}/{n}") for n in kept}
    # a writer that never lets go of radarr.db: Python's backup() would wait forever, the timeout
    # (5 s here) turns it into a failed dump
    machine.succeed(
        "systemd-run --unit=hold-radarr python3 -c \"import sqlite3, time; "
        "c = sqlite3.connect('/volume2/docker/arr-stack/radarr/radarr.db', isolation_level=None); "
        "c.execute('begin exclusive'); time.sleep(3600)\""
    )
    machine.wait_until_fails(
        "python3 -c \"import sqlite3; sqlite3.connect('/volume2/docker/arr-stack/radarr/radarr.db', "
        "timeout=0).execute('select * from t').fetchall()\""
    )
    machine.succeed(
        f"mkdir -p /run/systemd/system/{UNIT}.d && printf '[Service]\\nEnvironment=SQLITE_DUMP_TIMEOUT=5\\n'"
        f" > /run/systemd/system/{UNIT}.d/timeout.conf && systemctl daemon-reload"
    )
    machine.succeed("cp /volume2/docker/arr-stack/sonarr/sonarr.db /tmp/sonarr.db.good")
    # a corrupt page in sonarr.db: the backup API copies it, integrity_check refuses the copy
    machine.succeed(
        "python3 -c \"f = open('/volume2/docker/arr-stack/sonarr/sonarr.db', 'r+b'); f.seek(4096); "
        "f.write(b'\\\\xff' * 4096)\""
    )
    machine.succeed("mv /volume1/Archive/stuff/patreon/.patreon-dl/db.sqlite /tmp/patreon.db.good")
    machine.succeed("touch /run/fake-firefly-broken /run/fake-ghostfolio-broken")
    machine.fail("systemctl start " + UNIT)
    st = status()
    assert st["result"] == "failed", st
    assert st["failed_dumps"] == ["ghostfolio", "firefly", "patreon-dl", "sonarr", "radarr"], st
    assert "database dumps failed: ghostfolio firefly patreon-dl sonarr radarr" in st["note"], st
    assert st["backup_rc"] in (0, 3), st  # restic itself was fine
    for n, digest in digests.items():
        assert machine.succeed(f"sha256sum < {dumps}/{n}") == digest, n  # kept, not truncated
    machine.fail(f"ls {dumps}/*.tmp")
    run_log = machine.succeed(f"cat {LOG}")
    assert "WARN: sonarr failed" in run_log, run_log
    assert "db.sqlite: no such file" in run_log, run_log
    assert "timed out after 5s" in run_log, run_log
    wait_pushed(FAILED, 7)
    machine.succeed("systemctl stop hold-radarr.service")
    machine.succeed(f"rm -rf /run/systemd/system/{UNIT}.d && systemctl daemon-reload")
    machine.succeed("cp /tmp/sonarr.db.good /volume2/docker/arr-stack/sonarr/sonarr.db")
    machine.succeed("mv /tmp/patreon.db.good /volume1/Archive/stuff/patreon/.patreon-dl/db.sqlite")
    machine.succeed("rm -f /run/fake-firefly-broken /run/fake-ghostfolio-broken")
    machine.succeed("systemctl start " + UNIT)
    st = status()
    assert st["result"] == "success" and st["failed_dumps"] == [], st

with subtest("a failed group fails the run"):
    machine.succeed("rm -rf /volume1/Projects /volume1/Archive /volume1/Resources")
    machine.fail("systemctl start " + UNIT)
    st = status()
    assert st["backup_main_rc"] == 0 and st["backup_irreplaceable_rc"] == 1, st
    assert st["backup_rc"] == 1 and st["result"] == "failed", st
    assert "irreplaceable=1" in st["note"], st
    assert st["failed_dumps"] == ["patreon-dl"], st  # its DB was under /volume1/Archive
    wait_pushed(FAILED, 8)

print(machine.succeed(f"cat {LOG}"))  # the whole story of this test, for the build log
print(machine.succeed(f"cat {OFFSITE_LOG}"))
print(machine.succeed(f"cat {DIRECT_LOG}"))

with subtest("an unmounted pool1 blocks the nightly run without being mounted for it, not the offsite copy"):
    nsnaps = len(snapshots())
    machine.succeed("systemctl stop volume1.mount")  # an admin unmounted it on purpose (btrfs check)
    machine.fail("mountpoint -q /volume1")
    out = machine.fail("systemctl start " + UNIT + " 2>&1")
    assert "dependency" in out.lower(), out
    machine.fail("mountpoint -q /volume1")  # Requisite=: the start attempt did not mount it again
    assert len(snapshots()) == nsnaps
    # Pushed too, as a refusal: the unit is still "failed" from the subtest above, but the newest
    # job result in the journal (dependency) is what nas-notify-failed goes by.
    wait_pushed(REFUSED, 2)
    assert ha_titles().count(FAILED) == 8, ha_titles()
    # the direct upload reads its trees on pool1: refused as well, without mounting it
    out = machine.fail(f"systemctl start {DIRECT_UNIT} 2>&1")
    assert "dependency" in out.lower(), out
    machine.fail("mountpoint -q /volume1")
    wait_pushed(DIRECT_REFUSED, 2)
    assert ha_titles().count(DIRECT_FAILED) == 2 and ha_titles().count(DIRECT_TIMEOUT) == 1, ha_titles()
    copies = int(machine.succeed(f"grep -c 'offsite done OK' {OFFSITE_LOG}"))
    machine.succeed("systemctl start restic-offsite.service")  # a real copy: the main set's new snapshots
    assert int(machine.succeed(f"grep -c 'offsite done OK' {OFFSITE_LOG}")) == copies + 1
    machine.fail("mountpoint -q /volume1")
    machine.succeed("systemctl stop volume2.mount")
    out = machine.fail("systemctl start restic-offsite.service 2>&1")
    assert "dependency" in out.lower(), out
    machine.fail("mountpoint -q /volume2")  # and the offsite start did not mount pool2 either
    wait_pushed(OFFSITE_REFUSED, 1)
