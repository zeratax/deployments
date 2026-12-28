import json

STAMP = "/var/lib/postgresql/18/.jellystat-db-restored"


def login(node):
    """Create the first user on a fresh install and return a bearer token."""
    node.wait_until_succeeds("curl -fs http://127.0.0.1:3000/auth/isConfigured")
    creds = json.dumps({"username": "admin", "password": "admin"})
    node.succeed(
        f"curl -fs -H 'Content-Type: application/json' -d '{creds}' "
        "http://127.0.0.1:3000/auth/createuser"
    )
    token = json.loads(
        node.succeed(
            f"curl -fs -H 'Content-Type: application/json' -d '{creds}' "
            "http://127.0.0.1:3000/auth/login"
        )
    )["token"]
    assert token, "login returned no token"
    return token


def backup(node, token):
    """Run the backup task through the API; return (http code, body)."""
    out = node.succeed(
        f"curl -s -m 120 -w '\\n%{{http_code}}' -H 'Authorization: Bearer {token}' "
        "http://127.0.0.1:3000/backup/beginBackup"
    )
    body, _, code = out.rpartition("\n")
    return code.strip(), body


start_all()

with subtest("machine: held back until the restore stamp exists"):
    machine.wait_for_unit("postgresql.target")
    machine.wait_for_unit("multi-user.target")
    # The module's ensureDatabases made the (empty) database for the restore.
    machine.succeed(
        "test \"$(runuser -u postgres -- psql -Atc \"select pg_get_userbyid(datdba) from pg_database where datname='jellystat'\")\" = jellystat"
    )
    machine.succeed("systemctl show jellystat -p ConditionResult | grep -qx ConditionResult=no")
    machine.fail("systemctl is-active jellystat")
    machine.wait_for_closed_port(3000)
    # Nothing migrated the database behind the restore's back.
    machine.succeed(
        "test \"$(runuser -u postgres -- psql -d jellystat -Atc \"select count(*) from pg_tables where schemaname='public'\")\" = 0"
    )

GRANT = "runuser -u postgres -- psql -Xq -v ON_ERROR_STOP=1 -d jellystat -f /etc/watching-grant.sql 2>&1"
with subtest("machine: the dashboard's grant has nothing to do on an empty database, and says so"):
    assert "nothing granted" in machine.succeed(GRANT)

with subtest("machine: starts in backend/, on IPv4 and IPv6"):
    machine.succeed(f"touch {STAMP}")
    machine.succeed("systemctl start jellystat")
    machine.wait_for_unit("jellystat.service")
    machine.wait_for_open_port(3000)
    cwd = machine.succeed(
        "readlink /proc/$(systemctl show jellystat -p MainPID --value)/cwd"
    ).strip()
    assert cwd.endswith("/share/jellystat/backend"), f"jellystat runs in {cwd}"
    machine.wait_until_succeeds("curl -fs http://127.0.0.1:3000/auth/isConfigured")
    machine.succeed("curl -fs 'http://[::1]:3000/auth/isConfigured'")
    # Peer auth as the jellystat role, which owns every table the migrations created.
    machine.succeed(
        "test \"$(runuser -u postgres -- psql -d jellystat -Atc \"select count(*) from pg_tables where schemaname='public' and tableowner<>'jellystat'\")\" = 0"
    )

with subtest("machine: the dashboard reads who is watching from the tables the migrations made"):
    machine.succeed(GRANT)
    ask = "runuser -u nas-dashboard -- psql -XAtq -v ON_ERROR_STOP=1 -d jellystat "
    assert json.loads(machine.succeed(ask + "-f /etc/watching.sql")) == {"now": [], "last": None}
    machine.succeed("""runuser -u postgres -- psql -d jellystat -c '
        insert into jf_library_episodes ("Id", "EpisodeId", "ParentIndexNumber", "IndexNumber") values ($$e$$, $$e$$, 2, 5);
        insert into jf_activity_watchdog ("Id", "ActivityId", "UserName", "NowPlayingItemName", "SeriesName", "EpisodeId", "DeviceName", "IsPaused",
          "PlayMethod", "PlaybackDuration") values ($$a$$, gen_random_uuid(), $$Anna$$, $$Winter$$, $$Lights$$, $$e$$, $$TV$$, false, $$DirectPlay$$, 60);
        insert into jf_playback_activity ("Id", "UserName", "NowPlayingItemName") values ($$p$$, $$Ben$$, $$A Film$$)'""")
    got = json.loads(machine.succeed(ask + "-f /etc/watching.sql"))
    assert got["now"][0]["user"] == "Anna" and got["now"][0]["episode"] == 5 and 60 <= got["now"][0]["seconds"] < 120, got
    assert got["last"]["user"] == "Ben" and got["last"]["ended"] > 1.7e9, got
    machine.fail(ask + "-c 'select * from app_config'")
    machine.succeed("runuser -u postgres -- psql -d jellystat -c 'delete from jf_activity_watchdog; delete from jf_playback_activity; delete from jf_library_episodes'")

with subtest("machine: a task runs (backup through the worker threads)"):
    token = login(machine)
    code, body = backup(machine, token)
    assert code == "200", f"backup returned {code}: {body}"
    machine.succeed("ls /var/lib/jellystat/backups/backup_*.json*")
    machine.fail("journalctl -u jellystat | grep -q 'Cannot find module'")
    # jellystat's own task log records it as a success.
    machine.succeed(
        "runuser -u postgres -- psql -d jellystat -Atc "
        "\"select \\\"Result\\\" from jf_logging where \\\"Name\\\" ilike '%backup%' order by \\\"TimeRun\\\" desc limit 1\" "
        "| grep -qx Success"
    )

with subtest("stock nixpkgs: the same task fails (wrapper starts in share/jellystat)"):
    # If this fails, nixpkgs fixed the wrapper: drop the workaround in ../jellystat.nix.
    stock.wait_for_unit("jellystat.service")
    stock.wait_for_open_port(3000)
    token = login(stock)
    code, body = backup(stock, token)
    assert code == "500", f"stock backup returned {code} (fixed upstream?): {body}"
    stock.succeed(
        "journalctl -u jellystat | grep -q \"Cannot find module '.*/share/jellystat/tasks/BackupTask.js'\""
    )
    stock.fail("ls /var/lib/jellystat/backups/backup_*.json*")
