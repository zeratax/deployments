# Test script for ./base.nix, which prepends PROVISION and SSH_KEY.
import json
import re
import shlex
import time

LV1 = "/dev/mapper/ug_8EE69B_1764234679_pool1-volume1"
LV2 = "/dev/mapper/ug_8EE69B_1764613608_pool2-volume1"
VG1 = "ug_8EE69B_1764234679_pool1"
VG2 = "ug_8EE69B_1764613608_pool2"
POOL_MOUNTS = ["volume1.mount", "home.mount", "volume2.mount"]
USB_MOUNT = "mnt-tier1\\x2dbackup.mount"
MOUNT_POINTS = ["/volume1", "/home", "/volume2"]
SHARE_ROOTS = [
    f"/volume1/{s}" for s in ["Media", "Archive", "Paperless", "Projects", "Resources", "Games"]
] + ["/volume2/Unsorted"]
STRAY_UUID = "0badc0de:00000000:00000000:00000001"


def q(*args):
    return " ".join(shlex.quote(a) for a in args)


def stat(path):
    return nas.succeed(f"stat -c '%U:%G %a' {shlex.quote(path)}").strip()


def super_flags(dev):
    flags = {}
    for line in nas.succeed(f"btrfs inspect-internal dump-super {dev}").splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0] in ("incompat_flags", "compat_ro_flags"):
            flags[parts[0]] = parts[1]
    return flags["incompat_flags"], flags["compat_ro_flags"]


def assert_empty_mount_points():
    # Nothing may ever be created under an unmounted pool's mount point (which may not
    # even exist yet before systemd first tried to mount there).
    left = nas.succeed("for d in /volume1 /volume2 /home; do test ! -e $d || find $d -mindepth 1; done")
    assert left == "", f"files under empty mount points:\n{left}"


def never_started(unit):
    ts = nas.succeed(f"systemctl show -P ExecMainStartTimestampMonotonic {shlex.quote(unit)}").strip()
    assert ts == "0", f"{unit} ran (ExecMainStartTimestampMonotonic={ts})"


def mount_attempts(unit):
    out = nas.succeed(f"journalctl -b -o cat -u {shlex.quote(unit)} | grep -c '^Mounting ' || true")
    return int(out.strip() or 0)


def journal_time(args, pattern):
    line = nas.succeed(f"journalctl -b -o short-monotonic {args} --grep {shlex.quote(pattern)} | head -n 1")
    return float(line.split("]")[0].strip("[ "))


def ha_posts(title_prefix):
    out = nas.succeed("cat /var/lib/fake-ha/requests.jsonl 2>/dev/null || true")
    posts = [json.loads(line) for line in out.splitlines() if line.strip()]
    return [p for p in posts if p["body"]["title"].startswith(title_prefix)]


def stray_not_assembled():
    nas.fail(f"mdadm --detail --scan | grep -qi {STRAY_UUID}")
    nas.succeed(f"mdadm --examine /dev/disk/by-id/virtio-stray1 | grep -q 'Array UUID : {STRAY_UUID}'")
    arrays = nas.succeed("grep -E '^md[0-9]+ :' /proc/mdstat | cut -d' ' -f1").split()
    assert sorted(arrays) == ["md1", "md2"], arrays


def ssh_jonaa():
    return (
        "ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
        "-i /root/.ssh/id_snakeoil jonaa@127.0.0.1 true"
    )


nas.start()
# No pools yet. The nofail mounts wait (device timeout) for devices that do not exist;
# SSH must not care. multi-user.target does wait for them (samba.target, nas-pools-check).
nas.wait_for_unit("sshd.service")
nas.succeed(f"install -D -m 0600 {SSH_KEY} /root/.ssh/id_snakeoil")

with subtest("accounts keep the UGOS ids, container data ids stay reserved"):
    for user, uid, gid in [("jonaa", 1000, 10), ("ingo", 1001, 100), ("paperless", 1002, 100), ("homeassistant", 1003, 10)]:
        nas.succeed(f"test $(id -u {user}) = {uid} && test $(id -g {user}) = {gid}")
    for group, gid in [("admin", 10), ("users", 100), ("ughomeusers", 133), ("Family", 1000)]:
        nas.succeed(f"test $(getent group {group} | cut -d: -f3) = {gid}")
    for group in ["users", "ughomeusers", "Family", "wheel", "video", "render"]:
        nas.succeed(f"id -nG jonaa | grep -qw {group}")
    for group in ["ughomeusers", "Family"]:
        nas.succeed(f"id -nG ingo | grep -qw {group}")
    nas.succeed("id -nG homeassistant | grep -qw users")
    for user in ["ingo", "paperless", "homeassistant"]:
        nas.succeed(f"getent passwd {user} | grep -q '/nologin$'")
    nas.succeed("test \"$(getent shadow homeassistant | cut -d: -f2)\" = '!'")
    nas.succeed("test $(id -u btrbk) = 990 && test $(getent group btrbk | cut -d: -f3) = 990")
    for db in ["passwd", "group"]:
        holders = nas.succeed(
            f"getent {db} | awk -F: '$3 == 70 || $3 == 999 || $3 == 2000 || $3 == 2999 {{print $1}}' | sort"
        ).split()
        assert holders == ["ctr-2000", "ctr-2999", "ctr-70", "ctr-999"], (db, holders)
    print(nas.succeed("getent passwd | awk -F: '$3 >= 400 && $3 < 1000 {print \"dynamic uid\", $3, $1}'"))
    print(nas.succeed("getent group | awk -F: '$3 >= 400 && $3 < 1000 {print \"dynamic gid\", $3, $1}'"))
    nas.wait_until_succeeds("test -f /var/lib/systemd/linger/jonaa")
    dropin = nas.succeed("systemctl cat user@1000.service")
    assert "Requisite=home.mount" in dropin and "After=home.mount volume1.mount volume2.mount" in dropin, dropin

with subtest("first boot without pools: nothing is mounted or created, Jona is told"):
    for m in MOUNT_POINTS + ["/mnt/tier1-backup"]:
        nas.fail(f"mountpoint -q {m}")
    # Cancel the waiting mount jobs, and mask the units until the next boot so nothing
    # can mount a half-provisioned pool.
    nas.succeed("systemctl stop " + q(*POOL_MOUNTS, USB_MOUNT))
    nas.succeed("systemctl mask --runtime " + q(*POOL_MOUNTS, USB_MOUNT))
    nas.wait_for_unit("multi-user.target")
    assert_empty_mount_points()
    for unit in ["samba-smbd.service", "samba-wsdd.service", "user@1000.service"]:
        nas.fail(f"systemctl is-active {unit}")
        never_started(unit)
    posts = ha_posts("NAS: pool not mounted")
    assert len(posts) == 1 and "/volume1 /home /volume2" in posts[0]["body"]["message"], posts
    assert posts[0]["path"] == "/api/services/notify/mobile_app_test", posts
    assert posts[0]["auth"] == "Bearer test-token", posts

with subtest("provision the replica and set the UGACL bit"):
    nas.succeed(PROVISION)
    stray_not_assembled()
    for lv in [LV1, LV2]:
        assert super_flags(lv) == ("0x361", "0x3"), super_flags(lv)
        nas.succeed(f"ugreen-btrfstune --ugacl 1 {lv}")
        assert super_flags(lv)[0] == "0x4000000000000361", super_flags(lv)
        # Stock btrfs-progs refuse it now, like the stock kernel will.
        nas.fail(f"btrfs check --readonly {lv}")

nas.shutdown()
nas.start()
nas.wait_for_unit("multi-user.target")

with subtest("UGACL still set: arrays assemble in stage 2, LVs come up, the pools do not mount"):
    nas.wait_for_unit("sshd.service")
    nas.wait_until_succeeds("test -b /dev/md1 && test -b /dev/md2")
    nas.succeed("mdadm --detail /dev/md1 | grep -q 'UUID : 164583b8:e16c884d:005d2c82:91bbdc04'")
    nas.succeed("mdadm --detail /dev/md2 | grep -q 'UUID : fb3d12fc:aa3e0f6b:8b45542f:e2c01069'")
    # (assembled arrays that saw no write yet show up as "active (auto-read-only)")
    nas.succeed("grep -A1 -E '^md1 : active( \\(auto-read-only\\))? raid5' /proc/mdstat | grep -qF '[4/4] [UUUU]'")
    nas.succeed("grep -A1 -E '^md2 : active( \\(auto-read-only\\))? raid1' /proc/mdstat | grep -qF '[1/1] [U]'")
    # Not in the initrd any more (a degraded start needs stage 2's last-resort timer).
    switch_root = journal_time("", "Switching root")
    for md, line in [("md1", "md/raid:md1: raid level 5 active"), ("md2", "md/raid1:md2: active with")]:
        assembled = journal_time("-k", line)
        assert assembled > switch_root, f"{md} assembled in the initrd ({assembled} < {switch_root})"
    stray_not_assembled()
    for vg in [VG1, VG2]:
        nas.wait_until_succeeds(f"test \"$(lvs --noheadings -o lv_active {vg}/volume1 | tr -d ' ')\" = active")
    for m in POOL_MOUNTS:
        nas.wait_until_succeeds(f"systemctl is-failed {m}")
    nas.succeed("journalctl -k -b | grep -q 'unknown incompat features'")
    # The USB disk is stock btrfs and mounts.
    nas.wait_for_unit(USB_MOUNT)
    nas.succeed("test \"$(findmnt -n -o UUID /mnt/tier1-backup)\" = a7b6f2a4-7b44-44f6-bcfd-96b1fe970c1d")
    assert len(ha_posts("NAS: pool not mounted")) == 2

with subtest("UGACL still set: nothing runs on, or remounts, the empty mount points"):
    # Let the boot transaction finish first (failed mounts make the state "degraded").
    state = nas.execute("systemctl is-system-running --wait")[1].strip()
    assert state in ("running", "degraded"), state
    attempts = {m: mount_attempts(m) for m in POOL_MOUNTS}
    assert all(n == 1 for n in attempts.values()), attempts
    for unit in ["samba-smbd.service", "samba-nmbd.service", "samba-wsdd.service", "user@1000.service"]:
        nas.fail(f"systemctl is-active {unit}")
        never_started(unit)
    # What timers, a restart or a login would do: refused at once, no new mount attempt.
    for unit in [
        "samba-smbd.service",
        "btrbk-pool1.service",
        "btrbk-pool2.service",
        "btrfs-scrub.service",
        "nas-recycle-cleanup.service",
        "user@1000.service",
    ]:
        nas.fail(f"systemctl start {unit}")
        never_started(unit)
    assert {m: mount_attempts(m) for m in POOL_MOUNTS} == attempts
    nas.fail("test -e /home/jonaa")
    assert_empty_mount_points()
    never_started("nas-normalize-ownership.service")
    # OnFailure= runs for a start refused by Requisite= as well: a skipped job is news.
    nas.wait_until_succeeds(
        "grep -q 'NAS: nas-recycle-cleanup.service did not run (a unit it needs is down)'"
        " /var/lib/fake-ha/requests.jsonl"
    )

with subtest("phase 4: clear the UGACL bit and mount by hand"):
    # As in the runbook: nothing may mount a pool between the flag clear and the check.
    nas.succeed("systemctl mask --runtime " + q(*POOL_MOUNTS))
    for lv in [LV1, LV2]:
        nas.succeed(f"ugreen-btrfstune --ugacl 0 {lv}")
        assert super_flags(lv) == ("0x361", "0x3"), super_flags(lv)
        nas.succeed(f"btrfs check --readonly {lv}")
    nas.succeed("systemctl unmask --runtime " + q(*POOL_MOUNTS))
    # The runbook's command. No reset-failed needed: nothing retried the failed mounts,
    # so there is no start limit to clear.
    nas.succeed("systemctl start nas-pools.target")
    # The roots are fixed as soon as each pool is mounted (nas-roots-*), non-recursively.
    for root in SHARE_ROOTS:
        nas.wait_until_succeeds(f"test \"$(stat -c '%U:%G %a' {root})\" = 'jonaa:admin 770'")
    nas.wait_until_succeeds("test \"$(stat -c '%U:%G %a' /home/ingo)\" = 'ingo:admin 770'")
    assert stat("/home/jonaa") == "jonaa:admin 700", stat("/home/jonaa")
    assert stat("/volume1/Paperless/consume") == "jonaa:admin 2770", stat("/volume1/Paperless/consume")
    assert stat("/volume1/Media/ingo-file.txt") == "ingo:users 640"
    assert stat("/volume1/Media/sub/file.txt") == "jonaa:admin 770"
    assert stat("/volume1/Archive/rootdir") == "root:root 755"
    # Break one root again: the next boot has to repair it by itself.
    nas.succeed("chown root:root /volume1/Games && chmod 0000 /volume1/Games")

nas.shutdown()
nas.start()
nas.wait_for_unit("multi-user.target")

with subtest("flag cleared: everything comes up at boot, and nobody is alerted"):
    for m in POOL_MOUNTS + [USB_MOUNT]:
        nas.wait_for_unit(m)
    for m, fsroot in [("/volume1", "/"), ("/home", "/@home"), ("/volume2", "/")]:
        nas.succeed(f"test \"$(findmnt -n -o FSROOT {m})\" = {fsroot}")
        nas.succeed(f"findmnt -n -o OPTIONS {m} | tr , '\\n' | grep -qx noatime")
    nas.succeed("test \"$(findmnt -n -o UUID /volume1)\" = 61f5bbb2-4833-496b-875c-7758e10f8910")
    nas.succeed("test \"$(findmnt -n -o UUID /volume2)\" = b5b06d4e-7faf-427e-a517-2646c340ce1a")
    for root in SHARE_ROOTS:
        nas.wait_until_succeeds(f"test \"$(stat -c '%U:%G %a' {root})\" = 'jonaa:admin 770'")
    assert stat("/home/jonaa") == "jonaa:admin 700"
    assert stat("/home/ingo") == "ingo:admin 770"
    nas.wait_for_unit("user@1000.service")
    nas.wait_for_unit("samba-smbd.service")
    nas.wait_for_unit("samba-wsdd.service")
    nas.wait_for_open_port(445)
    assert len(ha_posts("NAS: pool not mounted")) == 2
    never_started("nas-normalize-ownership.service")

PASSWORDS = {u: f"{u}-smb" for u in ["jonaa", "ingo", "paperless", "homeassistant"]}
GATED = {
    # share: (path, recycle bin)
    "Media": ("/volume1/Media", False),
    "Paperless": ("/volume1/Paperless", True),
    "Archive": ("/volume1/Archive", True),
    "Games": ("/volume1/Games", True),
    "Projects": ("/volume1/Projects", True),
    "Resources": ("/volume1/Resources", True),
    "Unsorted": ("/volume2/Unsorted", False),
}
# home, owner of new files, new file mode, new dir mode (inherit permissions: from the home)
HOMES = {"jonaa": ("/home/jonaa", "jonaa:admin", "600", "700"), "ingo": ("/home/ingo", "ingo:users", "660", "770")}
WRITABLE = {
    "jonaa": set(GATED) | {"personal_folder"},
    "ingo": {"Media", "Paperless", "personal_folder"},
    "paperless": {"Media", "Paperless", "Projects", "Resources", "Unsorted"},
    "homeassistant": set(),
}
ALL_SHARES = list(GATED) + ["personal_folder", "tier1-backup"]


def smb(user, share, commands):
    return f"smbclient //localhost/{share} -U {user}%{PASSWORDS[user]} -c {shlex.quote(commands)} 2>&1"


def check_writable(user, share):
    if share == "personal_folder":
        path, owner, file_mode, dir_mode = HOMES[user]
        recycle = True
    else:
        # force user/group; the share roots are 0770, which new entries inherit
        (path, recycle), owner, file_mode, dir_mode = GATED[share], "jonaa:admin", "660", "770"
    probe = f"probe-{user}"
    nas.succeed(smb(user, share, f"put /etc/hostname {probe}.txt; mkdir {probe}.d"))
    assert stat(f"{path}/{probe}.txt") == f"{owner} {file_mode}", (user, share, stat(f"{path}/{probe}.txt"))
    assert stat(f"{path}/{probe}.d") == f"{owner} {dir_mode}", (user, share, stat(f"{path}/{probe}.d"))
    nas.succeed(smb(user, share, f"get {probe}.txt /dev/null; del {probe}.txt; rmdir {probe}.d"))
    nas.fail(f"test -e {path}/{probe}.txt -o -e {path}/{probe}.d")
    if recycle:
        nas.succeed(f"test -f '{path}/#recycle/{probe}.txt'")
    else:
        nas.fail(f"test -e '{path}/#recycle'")


def check_denied(user, share):
    out = nas.fail(smb(user, share, "ls"))
    assert "NT_STATUS_ACCESS_DENIED" in out or "NT_STATUS_BAD_NETWORK_NAME" in out, (user, share, out)


with subtest("samba: a recycle share whose #recycle is still root's refuses connections"):
    for user, pw in PASSWORDS.items():
        nas.succeed(f"printf '%s\\n%s\\n' {pw} {pw} | smbpasswd -a -s {user}")
    # vfs_recycle would purge every delete it can't move into a root-owned #recycle.
    for share in ["Archive", "personal_folder"]:
        check_denied("jonaa", share)
    nas.succeed("journalctl -t nas-smb-guard | grep -q 'refused /volume1/Archive: #recycle is root 755'")
    nas.succeed("journalctl -t nas-smb-guard | grep -q 'refused /home/jonaa: #recycle is root 755'")
    nas.succeed(smb("jonaa", "Media", "ls"))

with subtest("cutover: nas-normalize-ownership hands root:root files to jonaa:admin, with a record"):
    root_owned = [
        ("/volume1/Archive/rootdir", "755"),
        ("/volume1/Archive/rootdir/file.txt", "644"),
        ("/volume1/Archive/private", "700"),
        ("/volume1/Archive/private/secret.txt", "600"),
        ("/volume1/Archive/#recycle", "755"),
        ("/volume1/Archive/#recycle/sub", "755"),
        ("/volume1/Archive/#recycle/sub/old.txt", "644"),
        ("/home/jonaa/projects", "755"),
        ("/home/jonaa/projects/code.txt", "644"),
        ("/home/jonaa/.config", "755"),
        ("/home/jonaa/.config/systemd", "755"),
        ("/home/jonaa/.config/systemd/user", "755"),
        ("/home/jonaa/#recycle", "755"),
        ("/home/jonaa/#recycle/sub", "755"),
    ]
    app_managed = [
        "/volume1/Paperless/media",
        "/volume1/Paperless/media/doc.pdf",
        "/volume1/Paperless/export",
        "/volume1/Media/Photos",
        "/volume1/Media/Photos/img.jpg",
    ]
    for path, mode in root_owned:
        assert stat(path) == f"root:root {mode}", (path, stat(path))
    nas.succeed("systemctl start nas-normalize-ownership.service")
    for path, mode in root_owned:
        assert stat(path) == f"jonaa:admin {mode}", (path, stat(path))
    for path in app_managed:
        assert stat(path).startswith("root:root "), (path, stat(path))
    assert stat("/volume1/Media/ingo-file.txt") == "ingo:users 640"
    assert stat("/volume1/Paperless/consume") == "jonaa:admin 2770"
    records = "/volume2/tmp/nixos-migration"
    assert stat(records) == "root:root 700"
    files = nas.succeed(f"ls {records}").split()
    assert len([f for f in files if f.endswith(".txt")]) == 4, files
    assert len([f for f in files if f.endswith(".paths0")]) == 4, files
    for tree in ["/volume1/Archive", "/home/jonaa"]:
        record = nas.succeed(f"grep -l '^# {tree}: root:root before' {records}/*.txt").strip()
        listed = [line.split(" ", 1)[1] for line in nas.succeed(f"cat {record}").splitlines() if not line.startswith("#")]
        expected = [p for p, _ in root_owned if p.startswith(tree + "/")]
        assert sorted(listed) == sorted(expected), (tree, listed)
        paths0 = record.removesuffix(".txt") + ".paths0"
        assert nas.succeed(f"tr -cd '\\0' < {paths0} | wc -c").strip() == str(len(expected))
    # A second run changes nothing and keeps the records (the way back).
    sums = nas.succeed(f"sha256sum {records}/*")
    nas.succeed("systemctl start nas-normalize-ownership.service")
    assert nas.succeed(f"sha256sum {records}/*") == sums
    nas.succeed("journalctl -u nas-normalize-ownership.service | grep -q 'skip /volume1/Archive: already done'")

with subtest("samba: access matrix, force user, inherited modes"):
    for user in PASSWORDS:
        for share in ALL_SHARES:
            if share in WRITABLE[user]:
                check_writable(user, share)
            elif share == "tier1-backup" and user == "jonaa":
                # read-only for @admin
                assert "restic" in nas.succeed(smb(user, share, "ls"))
                out = nas.execute(smb(user, share, "put /etc/hostname probe.txt"))[1]
                assert "NT_STATUS_ACCESS_DENIED" in out or "NT_STATUS_MEDIA_WRITE_PROTECTED" in out, out
                nas.fail("test -e /mnt/tier1-backup/probe.txt")
            else:
                check_denied(user, share)
    # Hidden in the share list as well (access based share enum).
    listing = nas.execute(f"smbclient -L localhost -U ingo%{PASSWORDS['ingo']} 2>&1")[1]
    visible = {line.split()[0] for line in listing.splitlines() if " Disk " in f" {line} "}
    assert visible == {"Media", "Paperless", "personal_folder"}, listing
    # The scanner (as paperless) drops files into consume: jonaa:admin, setgid dirs.
    nas.succeed(smb("paperless", "Paperless", "cd consume; put /etc/hostname scan.pdf; mkdir batch"))
    assert stat("/volume1/Paperless/consume/scan.pdf") == "jonaa:admin 660"
    assert stat("/volume1/Paperless/consume/batch") == "jonaa:admin 2770"

with subtest("samba: deletes go into the formerly root-owned #recycle trees, nothing is purged"):
    nas.succeed(smb("jonaa", "Archive", "cd sub; del file.txt"))
    nas.succeed("test -f '/volume1/Archive/#recycle/sub/file.txt'")
    nas.fail("test -e /volume1/Archive/sub/file.txt")
    nas.succeed(smb("jonaa", "personal_folder", "cd sub; del doc.txt"))
    nas.succeed("test -f '/home/jonaa/#recycle/sub/doc.txt'")
    nas.fail("test -e /home/jonaa/sub/doc.txt")

RECYCLE = "/volume1/Archive/#recycle"
HOME_RECYCLE = "/home/jonaa/#recycle"


def shift_clock(days):
    nas.succeed(f"date -s @$(( $(date +%s) + {days} * 86400 ))")


def calendar_timers():
    """The active timers with an OnCalendar= trigger."""
    timers = nas.succeed("systemctl list-units --type=timer --state=active --plain --no-legend | awk '{print $1}'")
    return [t for t in timers.split() if nas.succeed(f"systemctl show -P TimersCalendar {shlex.quote(t)}").strip()]


def mtime_ctime(path):
    m, c = nas.succeed(f"stat -c '%Y %Z' {shlex.quote(path)}").split()
    return int(m), int(c)


TIMER_JOBS = ["btrbk-pool1.service", "btrbk-pool2.service", "mdcheck_start.service", "btrfs-scrub.service"]


def last_starts(units):
    return {u: nas.succeed(f"systemctl show -P ExecMainStartTimestampMonotonic {u}").strip() for u in units}


with subtest("#recycle retention: purged 30 days after the delete (ctime), whatever its mtime"):
    requisite = nas.succeed("systemctl show -P Requisite nas-recycle-cleanup.service").split()
    assert sorted(requisite) == ["home.mount", "volume1.mount"], requisite
    assert "*-*-* 05:00:00" in nas.succeed("systemctl show -P TimersCalendar nas-recycle-cleanup.timer")
    # The clock goes 40 days back and forward again below. That would fire every calendar timer
    # due in between (a Persistent= timer rewinds its last trigger when the clock goes back):
    # btrbk, mdcheck, this cleanup itself. So they are all stopped meanwhile; started again, they
    # read their stamps anew and catch nothing up.
    timers = calendar_timers()
    assert {"nas-recycle-cleanup.timer", "btrbk-pool1.timer", "mdcheck_start.timer"} <= set(timers), timers
    before = last_starts(TIMER_JOBS)
    nas.succeed("systemctl stop " + q(*timers))
    # Forty days ago: deletes over SMB (vfs_recycle's rename stamps the ctime) in a share and in
    # a home, and what else a bin can hold: an empty directory, a symlink (whose target must
    # survive), a nested subvolume with a file in it (-xdev) and an empty one (rmdir would
    # delete it).
    shift_clock(-40)
    nas.succeed(
        smb("jonaa", "Archive", "mkdir olddir; cd olddir; put /etc/hostname aged.txt; del aged.txt; cd ..; rmdir olddir")
    )
    nas.succeed(smb("jonaa", "personal_folder", "put /etc/hostname aged-home.txt; del aged-home.txt"))
    nas.succeed(f"mkdir '{RECYCLE}/emptyold'")
    nas.succeed(f"ln -s /volume1/Archive/readme.txt '{RECYCLE}/aged-link'")
    nas.succeed(f"btrfs subvolume create '{RECYCLE}/nested' && echo x > '{RECYCLE}/nested/aged.txt'")
    nas.succeed(f"btrfs subvolume create '{RECYCLE}/nested-empty'")
    # The first run only starts the grace period: what UGOS left in the bins gets 30 days from it.
    nas.succeed("systemctl start nas-recycle-cleanup.service")
    nas.succeed("journalctl -u nas-recycle-cleanup.service -o cat | grep -q '^grace period since the first run'")
    nas.succeed(f"test -f '{RECYCLE}/olddir/aged.txt' -a -d '{RECYCLE}/emptyold' -a -L '{RECYCLE}/aged-link'")
    shift_clock(40)
    nas.succeed("systemctl start " + q(*timers))
    now = int(nas.succeed("date +%s"))
    mtime, ctime = mtime_ctime(f"{RECYCLE}/olddir/aged.txt")
    assert now - ctime > 39 * 86400, (now, mtime, ctime)
    # Today: a file whose mtime says 2020 is deleted (so its ctime is now), and a new empty dir.
    nas.succeed(smb("jonaa", "Archive", "put /etc/hostname oldmtime.txt"))
    nas.succeed("touch -m -d '2020-01-01 12:00' /volume1/Archive/oldmtime.txt")
    nas.succeed(smb("jonaa", "Archive", "del oldmtime.txt"))
    mtime, ctime = mtime_ctime(f"{RECYCLE}/oldmtime.txt")
    assert mtime < 1600000000 and now - ctime < 3600, (now, mtime, ctime)
    nas.succeed(f"mkdir '{RECYCLE}/emptyfresh'")

    nas.succeed("systemctl start nas-recycle-cleanup.service")
    nas.succeed("test $(systemctl show -P Result nas-recycle-cleanup.service) = success")
    # Purged: ctime over 30 days (the symlink itself, not its target), and an old empty dir.
    for gone in [f"{RECYCLE}/olddir/aged.txt", f"{RECYCLE}/aged-link", f"{RECYCLE}/emptyold", f"{HOME_RECYCLE}/aged-home.txt"]:
        nas.fail(f"test -e '{gone}' -o -L '{gone}'")
    nas.succeed("test -f /volume1/Archive/readme.txt")
    # Kept: the old file deleted today, everything recycled earlier in this test, both nested
    # subvolumes and their content, the bins themselves, a new empty dir, and the dir that the
    # purge just emptied (it goes on the next run).
    for kept in [
        f"{RECYCLE}/oldmtime.txt",
        f"{RECYCLE}/sub/file.txt",
        f"{RECYCLE}/sub/old.txt",
        f"{RECYCLE}/nested/aged.txt",
        f"{HOME_RECYCLE}/sub/doc.txt",
    ]:
        nas.succeed(f"test -f '{kept}'")
    for kept in [RECYCLE, HOME_RECYCLE, f"{RECYCLE}/emptyfresh", f"{RECYCLE}/olddir", f"{RECYCLE}/nested-empty"]:
        nas.succeed(f"test -d '{kept}'")
    journal = nas.succeed("journalctl -u nas-recycle-cleanup.service -o cat")
    assert re.search(rf"^{re.escape(RECYCLE)}: 2 files purged .*, 1 empty directories removed$", journal, re.M), journal
    assert re.search(rf"^{re.escape(HOME_RECYCLE)}: 1 files purged .*, 0 empty directories removed$", journal, re.M), journal
    assert re.search(r"^/home/ingo/#recycle: 0 files purged ", journal, re.M), journal
    # The round trip fired nothing: no snapshot, md check or scrub started meanwhile, and the
    # cleanup ran only the two times it was started by hand (one of them the grace run).
    assert last_starts(TIMER_JOBS) == before, (before, last_starts(TIMER_JOBS))
    assert len(re.findall(rf"^{re.escape(RECYCLE)}: ", journal, re.M)) == 1, journal

with subtest("samba: LAN only"):
    listening = {line.split()[3] for line in nas.succeed("ss -Htln 'sport = :445'").splitlines()}
    assert {"127.0.0.1:445", "192.168.178.161:445"} <= listening, listening
    assert not any(a.startswith(("0.0.0.0:", "*:", "[::]:")) for a in listening), listening
    rules = nas.succeed("iptables -S nixos-fw")
    for proto, port in [("tcp", 139), ("tcp", 445), ("tcp", 5357), ("udp", 137), ("udp", 138), ("udp", 3702)]:
        assert f"-i lan0 -p {proto} -m {proto} --dport {port} -j nixos-fw-accept" in rules, rules
    assert not any("--dport 445" in r and "-i lan0" not in r for r in rules.splitlines()), rules

with subtest("samba: a share whose disk is gone refuses connections"):
    nas.succeed("umount /mnt/tier1-backup")
    check_denied("jonaa", "tier1-backup")
    nas.succeed("systemctl start " + q(USB_MOUNT))

with subtest("an unmounted pool stays unmounted: timers, restarts and logins refuse"):
    # what an admin does before an hours-long btrfs check
    nas.succeed("systemctl stop samba-smbd.service samba-nmbd.service")
    nas.fail("systemctl is-active samba-wsdd.service")  # wsdd goes down with smbd
    nas.succeed("umount /volume1")
    for unit in ["btrbk-pool1.service", "btrfs-scrub.service", "nas-recycle-cleanup.service", "samba-smbd.service"]:
        nas.fail(f"systemctl start {unit}")
    nas.succeed("systemctl stop user@1000.service")
    nas.succeed(ssh_jonaa())  # logind starts user@1000; After=volume1.mount is ordering only
    nas.wait_for_unit("user@1000.service")
    nas.fail("mountpoint -q /volume1")
    # /home down as well. logind gives every session scope RequiresMountsFor= on the user's
    # home (systemd built-in), so a login would mount it again: maintenance on pool1 masks
    # its mounts first, as the flag clear does. Then a login neither mounts nor waits.
    nas.succeed("systemctl stop user@1000.service")
    nas.succeed("systemctl mask --runtime volume1.mount home.mount")
    nas.succeed("umount /home")
    started = time.monotonic()
    nas.succeed(ssh_jonaa())
    assert time.monotonic() - started < 30, "SSH login stalled on the missing /home"
    nas.fail("systemctl is-active user@1000.service")  # Requisite=home.mount
    for m in ["/volume1", "/home"]:
        nas.fail(f"mountpoint -q {m}")
    nas.succeed("systemctl unmask --runtime volume1.mount home.mount")
    nas.succeed("systemctl start nas-pools.target")
    nas.succeed("systemctl start samba.target user@1000.service")  # smbd, nmbd and wsdd
    nas.wait_for_unit("samba-wsdd.service")

with subtest("notify: a failing unit reports itself to Home Assistant"):
    nas.succeed("touch /volume2/@btrbk")  # a file where btrbk-pool2 wants its snapshot dir
    nas.fail("systemctl start btrbk-pool2.service")
    nas.wait_until_succeeds("grep -q 'NAS: btrbk-pool2.service failed' /var/lib/fake-ha/requests.jsonl")
    posts = ha_posts("NAS: btrbk-pool2.service failed")
    assert len(posts) == 1 and posts[0]["body"]["title"].endswith("(exit-code)"), posts
    assert posts[0]["path"] == "/api/services/notify/mobile_app_test", posts
    assert posts[0]["auth"] == "Bearer test-token", posts
    nas.succeed("rm /volume2/@btrbk && systemctl reset-failed btrbk-pool2.service")

with subtest("btrbk: snapshots into @btrbk"):
    nas.succeed("systemctl start btrbk-pool1.service btrbk-pool2.service")
    assert stat("/volume1/@btrbk") == "root:admin 750"
    assert stat("/volume2/@btrbk") == "root:admin 750"
    newest = {}
    for pool, names in [
        ("/volume1", ["Archive", "Paperless", "Projects", "Resources", "Games", "home-jonaa", "home-ingo"]),
        ("/volume2", ["pool2", "Unsorted"]),
    ]:
        for name in names:
            # at least one: the daily timer may also fire if the test runs over 00:00 UTC
            snaps = sorted(nas.succeed(f"ls -d {pool}/@btrbk/{name}.*").split())
            assert snaps, name
            for snap in snaps:
                nas.succeed(f"btrfs subvolume show {snap} | grep -q 'Flags:.*readonly'")
            newest[name] = snaps[-1]
    nas.fail("ls -d /volume1/@btrbk/Media.*")
    nas.succeed(f"test -f {newest['Archive']}/readme.txt")
    nas.succeed(f"test -f {newest['home-jonaa']}/notes.txt")
    nas.succeed(f"test -f {newest['pool2']}/docker/stack/compose.yaml")
    nas.succeed(f"test -f {newest['Unsorted']}/file.txt")
    # UGOS's snapshot tree is left alone.
    nas.succeed("btrfs subvolume show /volume1/@snapshot/share_folder/Archive/2026-10-31 | grep -q 'Flags:.*readonly'")
    nas.succeed("systemctl is-active btrbk-pool1.timer btrbk-pool2.timer")

with subtest("scrub: UGOS's btrfs-scrub.service, both pools in the foreground"):
    nas.succeed("systemctl start btrfs-scrub.service")  # oneshot: returns when both are done
    scrub_log = nas.succeed("journalctl -b -u btrfs-scrub.service -o cat")
    assert "scrubbing /volume1" in scrub_log and "scrubbing /volume2" in scrub_log, scrub_log
    assert scrub_log.count("no errors found") == 2, scrub_log
    nas.succeed("test $(systemctl show -P Result btrfs-scrub.service) = success")
    assert "*-*-01 04:00:00" in nas.succeed("systemctl show -P TimersCalendar btrfs-scrub.timer")
    nas.succeed("systemctl is-active btrfs-scrub.timer")
    assert nas.succeed("systemctl list-units --all --no-legend 'btrfs-scrub@*'").strip() == ""

with subtest("md check: mdadm's mdcheck, quarterly"):
    nas.succeed("systemctl start --no-block mdcheck_start.service")
    nas.wait_until_succeeds("journalctl -u mdcheck_start.service -o cat | grep -q 'checking /dev/md1 from 0'")
    nas.wait_until_succeeds("test $(cat /sys/block/md1/md/sync_action) = idle")
    nas.succeed("systemctl stop mdcheck_start.service")  # paused, not failed
    nas.succeed("test $(systemctl show -P Result mdcheck_start.service) = success")
    assert nas.succeed("cat /sys/block/md1/md/mismatch_cnt").strip() == "0"
    assert "*-01,04,07,10-15 01:00:00" in nas.succeed("systemctl show -P TimersCalendar mdcheck_start.timer")
    nas.succeed("systemctl is-active mdcheck_start.timer mdcheck_continue.timer")

with subtest("mdadm events reach the journal; only real trouble is pushed"):
    nas.succeed("systemctl is-active mdmonitor.service")
    # --no-sharing: mdmonitor.service already holds the scan-mode lock
    nas.succeed("mdadm --monitor --scan --oneshot --test --no-sharing")
    for md in ["/dev/md1", "/dev/md2"]:
        nas.wait_until_succeeds(f"journalctl -t mdadm-event | grep -q 'TestMessage on {md}'")
    assert ha_posts("NAS RAID: TestMessage") == []

with subtest("a dead md1 member: md1 starts degraded in stage 2, pool1 mounts, one alert"):
    # Take pool1 down, then wipe one member's superblock while the other three still list
    # it: what a disk that died while the box was off leaves behind. udev is held so it
    # can't reassemble md1 in between.
    nas.succeed("systemctl stop samba-smbd.service samba-nmbd.service user@1000.service")
    nas.succeed("umount /home /volume1")
    nas.succeed(f"vgchange -an {VG1}")
    nas.succeed("udevadm control --stop-exec-queue")
    nas.succeed("mdadm --stop /dev/md1")
    nas.succeed("mdadm --zero-superblock /dev/disk/by-id/virtio-hdd4-part2")
    nas.shutdown()
    nas.start()
    nas.wait_for_unit("multi-user.target")
    nas.wait_until_succeeds("grep -A1 -E '^md1 : active' /proc/mdstat | grep -qF '[4/3] [UUU_]'")
    last_resort = nas.succeed("systemctl show -P ExecMainStartTimestampMonotonic mdadm-last-resort@md1.service").strip()
    assert last_resort != "0", "md1 was not started by stage 2's mdadm-last-resort"
    for m in ["volume1.mount", "home.mount"]:
        nas.wait_for_unit(m)
    nas.succeed("test -f /volume1/Archive/readme.txt")
    stray_not_assembled()
    nas.wait_until_succeeds("grep -q 'NAS RAID: DegradedArray' /var/lib/fake-ha/requests.jsonl")
    nas.wait_until_succeeds("journalctl -t mdadm-event | grep -q 'DegradedArray on /dev/md1'")
    posts = ha_posts("NAS RAID: DegradedArray")
    assert len(posts) == 1 and posts[0]["body"]["message"] == "DegradedArray on /dev/md1", posts
    assert len(ha_posts("NAS: pool not mounted")) == 2
