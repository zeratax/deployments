# checks.x86_64-linux.roam-archive-db: ../roam/archive-browser-db.nix on made-up databases.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "roam-archive-db";

  nodes.nas =
    { lib, pkgs, ... }:
    {
      imports = [ ../roam/archive-browser-db.nix ];
      options.nas.notify.onFailure = lib.mkOption { default = "none.service"; };
      config = {
        users.groups.admin.gid = 10;
        users.groups.roam.gid = 1120;
        users.users.jonaa = {
          isNormalUser = true;
          uid = 1000;
          group = "admin";
        };
        users.users.roam = {
          isSystemUser = true;
          uid = 1120;
          group = "roam";
          shell = pkgs.bashInteractive;
        };
        virtualisation.fileSystems."/volume2" = {
          device = "tmpfs";
          fsType = "tmpfs";
        };
        systemd.timers.roam-archive-db.wantedBy = lib.mkForce [ ]; # the test starts it
        environment.systemPackages = [ pkgs.sqlite ];
      };
    };

  testScript = ''
    LIVE = "/volume2/docker/archive-browser"
    COPY = "/var/cache/roam-archive-db"

    def sql(db, query, user="jonaa"):
        return nas.succeed(f"runuser -u {user} -- sqlite3 {db} \"{query}\"").strip()

    nas.wait_for_unit("multi-user.target")
    nas.succeed(f"mkdir -p {LIVE} && chown jonaa:admin {LIVE}")
    sql(f"{LIVE}/archive.db", "PRAGMA journal_mode = WAL; CREATE TABLE items (id INTEGER PRIMARY KEY, title); "
        "CREATE TABLE push_subscriptions (endpoint); CREATE TABLE ingest_runs (id, finished_at); "
        "INSERT INTO items VALUES (1, 'one'); INSERT INTO push_subscriptions VALUES ('https://push.example/phone'); "
        "INSERT INTO ingest_runs VALUES ('done', '2027-01-01'), ('running', NULL);")
    sql(f"{LIVE}/archiver.db", "PRAGMA journal_mode = WAL; CREATE TABLE bookmarks (url); INSERT INTO bookmarks VALUES ('a');")

    with subtest("complete copies, with the live database open and its last write still in the WAL"):
        nas.succeed(f"runuser -u jonaa -- sh -c '(echo \"INSERT INTO items VALUES (2, 2);\"; sleep 600) | sqlite3 {LIVE}/archive.db >/dev/null 2>&1 &'")
        nas.wait_until_succeeds(f"test -s {LIVE}/archive.db-wal")
        nas.succeed("systemctl start roam-archive-db.service")
        assert sql(f"{COPY}/archive.db", "SELECT count(*) FROM items", "roam") == "2"
        assert sql(f"{COPY}/archiver.db", "SELECT url FROM bookmarks", "roam") == "a"
        assert nas.succeed(f"ls {COPY}").split() == ["archive.db", "archiver.db"]

    with subtest("no push devices and no unfinished ingests in it; the live database keeps them"):
        assert sql(f"{COPY}/archive.db", "SELECT count(*) FROM push_subscriptions", "roam") == "0"
        nas.fail(f"grep -q push.example {COPY}/archive.db")
        assert sql(f"{COPY}/archive.db", "SELECT id FROM ingest_runs", "roam") == "done"
        assert sql(f"{LIVE}/archive.db", "SELECT (SELECT count(*) FROM push_subscriptions), (SELECT count(*) FROM ingest_runs)") == "1|2"

    with subtest("roam reads it only, others not at all"):
        nas.fail(f"runuser -u roam -- sh -c 'echo >>{COPY}/archive.db'")
        nas.fail(f"runuser -u roam -- touch {COPY}/new")
        nas.fail(f"runuser -u nobody -- cat {COPY}/archive.db")

    with subtest("a run that fails keeps the last copy"):
        sql(f"{LIVE}/archive.db", "DROP TABLE push_subscriptions")
        nas.fail("systemctl start roam-archive-db.service")
        assert sql(f"{COPY}/archive.db", "SELECT count(*) FROM items", "roam") == "2"
  '';
}
