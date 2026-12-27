# Same order as the cutover: module on, immich-server held back, tree prepared, then started.
photos = "/volume1/Media/Photos"
stamp = "/var/lib/postgresql/18/.immich-db-restored"
folders = "upload library thumbs encoded-video profile backups".split()
# On the NVMe on the NAS, bound over /data/<folder> (../immich.nix, cacheSource)
cache = "/volume2/immich-cache"
cache_folders = ["thumbs", "encoded-video"]

machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("postgresql.target")
machine.wait_for_unit("immich-machine-learning.service")

with subtest("immich-server does not touch the empty database without the stamp"):
    machine.fail("systemctl is-active immich-server")
    assert machine.succeed("systemctl show -p ConditionResult --value immich-server").strip() == "no"
    assert machine.succeed("sudo -u postgres psql -d immich -Atc \"select to_regclass('public.asset')\"").strip() == ""

with subtest("postgres 18 with the extensions the module promises, set up before any app start"):
    assert "PostgreSQL 18." in machine.succeed("sudo -u postgres psql -Atc 'select version()'")
    exts = machine.succeed("sudo -u postgres psql -d immich -Atc 'select extname from pg_extension'").split()
    for ext in ["vector", "vchord", "cube", "earthdistance", "pg_trgm", "unaccent", "uuid-ossp"]:
        assert ext in exts, ext

with subtest("the tree as it is on the NAS, root-owned; the cutover's chown"):
    machine.succeed(
        f"mkdir -p {photos}/old",
        f"echo old > {photos}/old/file",
        f"chown -R root:root {photos}/old",
        f"chown jonaa:admin {photos} && chmod 0770 {photos}",
        f"find {photos} -mindepth 1 -xdev ! -user immich -exec chown -h immich:immich {{}} +",
        f"chown immich:admin {photos} && chmod 0750 {photos}",
        f"install -d -o immich -g immich -m 0755 {cache} " + " ".join(f"{cache}/{f}" for f in cache_folders),
    )

with subtest("starts once the stamp exists: fresh migrations, /data in its own namespace"):
    # /var/lib/immich does not exist yet (StateDirectory= only runs on a start): the stamp must not
    # live there. It sits in the postgres data dir, like the cutover creates it.
    machine.fail("test -e /var/lib/immich")
    machine.succeed(
        f"install -o postgres -g postgres -m 640 /dev/null {stamp}",
        "systemctl start immich-server",
    )
    machine.wait_for_open_port(2283, timeout=300)
    machine.wait_until_succeeds("curl -sf http://localhost:2283/api/server/ping | grep -q pong", timeout=300)
    location = machine.succeed(
        "sudo -u postgres psql -d immich -Atc \"select value->>'location' from system_metadata where key='MediaLocation'\""
    ).strip()
    assert location == "/data", location
    pid = machine.succeed("systemctl show -p MainPID --value immich-server").strip()
    assert machine.succeed(f"nsenter -t {pid} -m stat -c %d:%i /data").strip() == machine.succeed(
        f"stat -c %d:%i {photos}"
    ).strip()
    for folder in cache_folders:
        assert machine.succeed(f"nsenter -t {pid} -m stat -c %d:%i /data/{folder}").strip() == machine.succeed(
            f"stat -c %d:%i {cache}/{folder}"
        ).strip(), folder

with subtest("the mount checks wrote their files through /data, immich-owned, SMB can read them"):
    for folder in folders:
        where = cache if folder in cache_folders else photos
        machine.succeed(f"test -f {where}/{folder}/.immich")
        owner, mode = machine.succeed(f"stat -c '%U %a' {where}/{folder}/.immich").split()
        assert owner == "immich" and mode == "644", f"{folder}: {owner} {mode}"
    # jonaa:admin (Samba's forced user) reads through group admin on the root
    machine.succeed(f"sudo -u jonaa cat {photos}/old/file")
    # the binds, not the Photos tree, got the cache folders' marker files
    for folder in cache_folders:
        machine.fail(f"test -e {photos}/{folder}/.immich")
    machine.fail(f"sudo -u jonaa sh -c 'echo x >> {photos}/old/file'")

with subtest("the vector indexes exist and nearest-neighbour queries go through them"):
    plan = machine.succeed(
        """sudo -u postgres psql -d immich -At <<'SQL'
set enable_seqscan = off;
set vchordrq.probes = '1';
explain select "assetId" from smart_search order by embedding <=> ('[' || array_to_string(array_fill(0.1::float4, array[512]), ',') || ']')::vector limit 1;
SQL"""
    )
    print(plan)
    assert "clip_index" in plan, plan
    for index in ["clip_index", "face_index"]:
        machine.succeed(f"sudo -u postgres psql -d immich -Atc \"select indexdef from pg_indexes where indexname='{index}'\" | grep -q vchordrq")

with subtest("nothing for immich listens on anything but 2283 outside loopback"):
    # host = "": one dual-stack socket, IPv4 and IPv6 as the docker-proxy has it today
    machine.succeed("ss -tln | grep -qE '(\\*|\\[::\\]):2283'")
    machine.succeed("curl -sf http://127.0.0.1:2283/api/server/ping | grep -q pong")
    machine.succeed("curl -sf http://[::1]:2283/api/server/ping | grep -q pong")
    machine.fail("ss -tln | grep -E '[ :]3003 ' | grep -vE '127.0.0.1|\\[::1\\]'")
    machine.fail("ss -tln | grep -E ':(5432|6379) ' | grep -vE '127.0.0.1|\\[::1\\]'")

with subtest("a new version: the database is dumped before it migrates"):
    sql = "sudo -u postgres psql -d immich -Atc "
    # Immich notes its version shortly after a start, not during it.
    machine.wait_until_succeeds(sql + "'select count(*) > 0 from version_history' | grep -qx t", timeout=60)
    version = machine.succeed(sql + "'select version from version_history order by \"createdAt\" desc limit 1'").strip()
    machine.fail("test -e /var/lib/immich-dumps")  # the first start had nothing to save
    machine.succeed("systemctl restart immich-server")
    machine.fail("test -e /var/lib/immich-dumps")  # same version: no dump
    machine.succeed("systemctl stop immich-server", sql + "\"update version_history set version = '3.0.0'\"")
    machine.succeed("systemctl start immich-server")
    dump = f"/var/lib/immich-dumps/immich-3.0.0-to-{version}.dump"
    machine.succeed(f"sudo -u postgres pg_restore -l <{dump} | grep 'TABLE DATA public asset '")
    assert machine.succeed("stat -c '%U %a' /var/lib/immich-dumps").strip() == "root 700"
    machine.wait_until_succeeds("curl -sf http://localhost:2283/api/server/ping | grep -q pong", timeout=300)
    # The running version is noted again, so the next start dumps nothing.
    machine.wait_until_succeeds(
        sql + f"'select version from version_history order by \"createdAt\" desc limit 1' | grep -qx '{version}'", timeout=60
    )

with subtest("no dump, no start"):
    machine.succeed("systemctl stop immich-server", sql + "\"update version_history set version = '3.0.1'\"")
    machine.succeed("rm -r /var/lib/immich-dumps && touch /var/lib/immich-dumps")  # a file: nothing can be written there
    machine.fail("systemctl start immich-server")
    assert machine.succeed(sql + "'select max(version) from version_history'").strip() == "3.0.1"
    machine.succeed("rm /var/lib/immich-dumps", "systemctl start immich-server")
    machine.succeed(f"test -s /var/lib/immich-dumps/immich-3.0.1-to-{version}.dump")
