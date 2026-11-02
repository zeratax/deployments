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
DROPIN = "/run/systemd/system/restic-offsite.service.d"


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


def offsite_is_a_long_copy(on: bool) -> None:
    """Make restic-offsite.service stand in for a multi-day copy (a sleep, state 'activating')."""
    if on:
        machine.succeed(
            f"mkdir -p {DROPIN} && printf '[Service]\\nExecStart=\\nExecStart=/run/current-system/sw/bin/sleep 3600\\n'"
            f" > {DROPIN}/fake.conf && systemctl daemon-reload"
        )
    else:
        machine.succeed(f"rm -rf {DROPIN} && systemctl daemon-reload")


def wait_offsite_activating() -> None:
    machine.wait_until_succeeds(
        'test "$(systemctl show -p ActiveState --value restic-offsite.service)" = activating'
    )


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
    for unit in (s, o):
        assert "OnFailure=nas-notify@%n.service" in unit, unit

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
        python3 - <<'EOF'
        import sqlite3
        c = sqlite3.connect("/volume2/docker/archive-browser/archive.db")
        c.execute("create table items (id integer primary key, name text)")
        c.executemany("insert into items (name) values (?)", [("a",), ("b",), ("c",)])
        c.commit()
        EOF

        # main set
        mkdir -p /volume1/@home/jonaa/docs /volume1/@home/jonaa/projects/app/node_modules/pkg
        mkdir -p '/volume1/@home/jonaa/#recycle' /volume1/Media/Photos /volume1/Paperless
        echo note > /volume1/@home/jonaa/docs/note.txt
        echo skip > /volume1/@home/jonaa/projects/app/node_modules/pkg/skip.js
        echo gone > '/volume1/@home/jonaa/#recycle/gone.txt'
        echo jpg > /volume1/Media/Photos/img1.jpg
        echo pdf > /volume1/Paperless/doc1.pdf
        # irreplaceable set
        mkdir -p /volume1/Projects/proj '/volume1/Projects/proj/#recycle' /volume1/Games/Saves
        mkdir -p /volume1/Archive/tm-geoshots /volume1/Resources
        echo code > /volume1/Projects/proj/main.rs
        echo old > '/volume1/Projects/proj/#recycle/old.rs'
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
        ["/volume1/@home/jonaa", "/volume1/Media/Photos", "/volume1/Paperless", "/volume2/docker"]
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
        "/volume1/@home/jonaa/docs/note.txt",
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
    assert "#recycle" not in irr_ls, irr_ls

    dumps = "/volume2/docker/restic/dumps"
    assert "fake pg_dumpall of immich_postgres (user postgres)" in machine.succeed(f"cat {dumps}/immich.sql")
    assert "fake pg_dumpall of paperless-db (user paperless)" in machine.succeed(f"cat {dumps}/paperless.sql")
    machine.succeed(f"grep -q 'WARN: jellystat failed' {LOG}")  # a failed dump is only a warning
    rows = machine.succeed(
        f"python3 -c \"import sqlite3; print(sqlite3.connect('{dumps}/archive-browser.db')"
        ".execute('select count(*) from items').fetchone()[0])\""
    )
    assert rows.strip() == "3", rows
    machine.succeed(f"grep -q 'no parent snapshot found' {LOG}")
    machine.succeed(f"grep -q 'done: backup=0 forget=0 check=0 unverified=0d' {LOG}")

with subtest("second run: found its parents although the hostname is not NAS"):
    machine.succeed("systemctl start " + UNIT)
    # restic says it in the log (forget also keeps the oldest snapshot of each bucket, so the
    # repo itself is no good witness here)
    out = machine.succeed(f"grep -c 'using parent snapshot' {LOG}")
    assert int(out) == 2, out
    assert int(machine.succeed(f"grep -c 'no parent snapshot found' {LOG}")) == 2

with subtest("offsite: the real unit copies the local snapshots to the Storage Box over sftp"):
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
    machine.succeed("systemctl start restic-offsite.service")  # oneshot: blocks until the copy is done
    local = snapshots()
    offsite = json.loads(machine.succeed(f"{OFFSITE} snapshots --json"))
    assert len(local) >= 2 and len(offsite) == len(local), (local, offsite)
    # `restic copy` gives the copies new ids and records the source id in `original`
    assert {s["original"] for s in offsite} == {s["id"] for s in local}, (local, offsite)
    assert {s["tree"] for s in offsite} == {s["tree"] for s in local}, (local, offsite)
    off_log = machine.succeed(f"cat {OFFSITE_LOG}")
    assert "copy attempt 1" in off_log and "offsite done OK" in off_log, off_log
    assert "FAILED" not in off_log, off_log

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
    offsite_is_a_long_copy(True)
    machine.succeed("systemctl start --no-block restic-offsite.service")
    wait_offsite_activating()
    machine.succeed("systemctl start " + UNIT)
    assert status()["result"] == "deferred", status()
    machine.succeed("systemctl stop restic-offsite.service")
    offsite_is_a_long_copy(False)
    machine.succeed("systemctl start " + UNIT)  # clears the deferral again
    assert status()["result"] == "success", status()

with subtest("a missing source is rc=3: a warning, still success"):
    machine.succeed("rm -rf /volume1/Games/Saves")
    machine.succeed("systemctl start " + UNIT)
    st = status()
    assert st["backup_main_rc"] == 0 and st["backup_irreplaceable_rc"] == 3, st
    assert st["backup_rc"] == 3 and st["result"] == "success", st
    assert "unreadable" in st["note"], st

with subtest("a failed group fails the run"):
    machine.succeed("rm -rf /volume1/Projects /volume1/Archive /volume1/Resources")
    machine.fail("systemctl start " + UNIT)
    st = status()
    assert st["backup_main_rc"] == 0 and st["backup_irreplaceable_rc"] == 1, st
    assert st["backup_rc"] == 1 and st["result"] == "failed", st
    assert "irreplaceable=1" in st["note"], st
    wait_pushed(FAILED, 2)

print(machine.succeed(f"cat {LOG}"))  # the whole story of this test, for the build log
print(machine.succeed(f"cat {OFFSITE_LOG}"))

with subtest("an unmounted pool1 blocks the nightly run without being mounted for it, not the offsite copy"):
    nsnaps = len(snapshots())
    machine.succeed("systemctl stop volume1.mount")  # an admin unmounted it on purpose (btrfs check)
    machine.fail("mountpoint -q /volume1")
    out = machine.fail("systemctl start " + UNIT + " 2>&1")
    assert "dependency" in out.lower(), out
    machine.fail("mountpoint -q /volume1")  # Requisite=: the start attempt did not mount it again
    assert len(snapshots()) == nsnaps
    # Pushed too. notify.nix titles by the unit's state, which is still "failed" from the subtest
    # above, so this one reads "failed (exit-code)" again; its log tail ends with the dependency
    # failure.
    wait_pushed(FAILED, 3)
    wait_pushed(REFUSED, 1)
    machine.succeed("systemctl start restic-offsite.service")  # real copy, nothing new to ship
    assert machine.succeed(f"grep -c 'offsite done OK' {OFFSITE_LOG}").strip() == "2"
    machine.fail("mountpoint -q /volume1")
    machine.succeed("systemctl stop volume2.mount")
    out = machine.fail("systemctl start restic-offsite.service 2>&1")
    assert "dependency" in out.lower(), out
    machine.fail("mountpoint -q /volume2")  # and the offsite start did not mount pool2 either
    wait_pushed(OFFSITE_REFUSED, 1)
