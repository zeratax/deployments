# Test script for ./paperless.nix (NixOS VM test driver; `machine`, `subtest`, `fixtures` are globals).
# Same order as the cutover: module on and held back, tree as on the NAS, the window's chown, stamp,
# start. The database here is fresh (migrations from zero); the real one: PAPERLESS-CUTOVER.md.
import json
import shlex

share = "/volume1/Paperless"
media = f"{share}/media"
consume = f"{share}/consume"
stamp = "/var/lib/postgresql/18/.paperless-db-restored"
env = "/run/secrets/paperless-env"
units = ["paperless-scheduler", "paperless-task-queue", "paperless-consumer", "paperless-web"]
api = "http://127.0.0.1:28981/api"
auth = "-u admin:test-admin-pw"
# As ../paperless-secret.sh writes it: single-quoted. The characters a Django key may hold that
# bash or systemd would otherwise interpret; both must read the same value.
key = 'k3y-$HOME-\\n-"dq"-#hash-!bang-%pct-`tick`-;semi-&amp-0123456789abcdef'
pw = {"jonaa": "jonaa-smb-pw", "paperless": "scanner-smb-pw"}


def stat(path):
    return machine.succeed(f"stat -c '%U:%G %a' {shlex.quote(path)}").strip()


def smb(user, commands):
    return f"smbclient //localhost/Paperless -U {user}%{pw[user]} -c {shlex.quote(commands)} 2>&1"


def get(path):
    return json.loads(machine.succeed(f"curl -sf {auth} {api}{path}"))


def task(task_id):
    """The task row, in API v9 shape (plain list, SUCCESS, related_document); v10 renamed them."""
    out = json.loads(machine.succeed(f"curl -sf {auth} -H 'Accept: application/json; version=9' '{api}/tasks/?task_id={task_id}'"))
    rows = out["results"] if isinstance(out, dict) else out
    return rows[0] if rows else {}


def post(path):
    """POST a file, wait for its consume task, return (status, task_id)."""
    posted = json.loads(machine.succeed(f"curl -sf {auth} -F document=@{path} {api}/documents/post_document/"))
    task_id = posted["task_id"] if isinstance(posted, dict) else posted
    status = None
    for _ in range(300):
        status = task(task_id).get("status")
        if status in ("SUCCESS", "FAILURE"):
            break
        machine.sleep(2)
    return status, task_id


def upload(path):
    """POST a file, wait for its consume task, return the new document."""
    status, task_id = post(path)
    assert status == "SUCCESS", (path, task(task_id))
    return get(f"/documents/{task(task_id)['related_document']}/")


def contains(doc_id, word):
    return word.lower() in get(f"/documents/{doc_id}/")["content"].lower()


machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("postgresql.target")

with subtest("held back: no paperless unit runs and the database stays empty without the stamp"):
    for unit in units:
        machine.fail(f"systemctl is-active {unit}")
    assert machine.succeed("systemctl show -p ConditionResult --value paperless-scheduler").strip() == "no"
    assert machine.succeed(
        "sudo -u postgres psql -d paperless -Atc \"select to_regclass('public.documents_document')\""
    ).strip() == ""
    # role and database from the module, owned by paperless (peer auth over the socket)
    assert machine.succeed(
        "sudo -u postgres psql -Atc \"select pg_get_userbyid(datdba) from pg_database where datname='paperless'\""
    ).strip() == "paperless"

with subtest("the paperless account is users.nix' (uid 1002, group users), not the module's 315"):
    assert machine.succeed("id -u paperless").strip() == "1002"
    assert machine.succeed("id -gn paperless").strip() == "users"

with subtest("tika (container, 3.x) and gotenberg (native) run from the start, on loopback only"):
    machine.wait_for_unit("docker-tika.service", timeout=600)
    machine.wait_for_unit("gotenberg.service")
    machine.wait_for_open_port(9998, timeout=300)
    machine.wait_for_open_port(3011, timeout=300)
    machine.wait_until_succeeds("curl -sf http://127.0.0.1:3011/health | grep -q up", timeout=300)
    machine.wait_until_succeeds("curl -sf http://127.0.0.1:9998/version | grep -q 'Apache Tika 3\\.4\\.0'", timeout=300)
    # nixpkgs' tika 2.9.3 (CVE-2025-66516) is not in the system at all
    machine.fail("systemctl cat tika.service")
    machine.fail("ls /etc/systemd/system | grep -x tika.service")
    assert machine.succeed("docker port tika").strip() == "9998/tcp -> 127.0.0.1:9998"
    assert machine.succeed("systemctl show -p Restart --value docker-tika").strip() == "always"
    listen = machine.succeed("ss -tlnH | awk '{print $4}'")
    print(listen)
    exposed = [l for l in listen.splitlines() if (l.endswith(":9998") or l.endswith(":3011"))
               and not l.startswith(("127.0.0.1:", "[::1]:", "[::ffff:127.0.0.1]:"))]
    assert not exposed, exposed

with subtest("the tree as on the NAS: share root jonaa:admin 0770, app dirs root, consume's ACL"):
    machine.succeed(
        f"mkdir -p {media}/documents/originals/2025 {media}/documents/archive {media}/documents/thumbnails"
        f" {consume} {share}/export",
        f"echo old > {media}/documents/originals/2025/old.pdf",
        f"chown -R root:root {media} {consume} {share}/export",
        f"chmod 0755 {media} {share}/export && chmod 0775 {consume}",
        f"chown jonaa:admin {share} && chmod 0770 {share}",
        # a file the scanner left in consume (ignored by the .tmp pattern): prepare must not widen its mask
        f"echo x > {consume}/keep.tmp && chown jonaa:admin {consume}/keep.tmp && chmod 0644 {consume}/keep.tmp",
        f"setfacl -m g:admin:rwx -d -m g:admin:rwx {consume}",  # installer step 04
    )
    for user in pw:
        machine.succeed(f"printf '%s\\n%s\\n' {pw[user]} {pw[user]} | smbpasswd -a -s {user}")
    machine.wait_for_unit("samba-smbd.service")

with subtest("prepare refuses: no secret key, then media not chowned"):
    machine.succeed(f"install -o postgres -g postgres -m 640 /dev/null {stamp}")
    machine.succeed(f"install -d -m 0755 /run/secrets && install -o paperless -m 0400 /dev/null {env}")
    machine.fail("systemctl start paperless-scheduler")
    machine.wait_until_succeeds("journalctl -u paperless-prepare | grep -q 'no PAPERLESS_SECRET_KEY'", timeout=30)
    # refused once, not restarted into the start limit (one push, not five)
    assert machine.succeed("systemctl show -p NRestarts --value paperless-scheduler").strip() == "0"
    machine.succeed("systemctl reset-failed paperless-scheduler")
    # sops' form of an empty key is '' (two characters): refused just the same
    machine.succeed(f"printf \"PAPERLESS_SECRET_KEY=''\\nPAPERLESS_IGNORE_DATES='01.02.1990'\\n\" > {env}")
    machine.fail("systemctl start paperless-scheduler")
    machine.wait_until_succeeds("test \"$(journalctl -u paperless-prepare | grep -c 'no PAPERLESS_SECRET_KEY')\" -ge 2", timeout=30)
    machine.succeed("systemctl reset-failed")
    # The module's paperless-secret-key ran first and, finding no key, made one up. The services
    # would not use it (the env file comes later in EnvironmentFile=, the prepare step insists on
    # it), but a cutover with an empty paperless-env leaves this file behind: removed here as the
    # runbook says, and regenerated empty once the key is there.
    machine.succeed("grep -q '^PAPERLESS_SECRET_KEY=.' /var/lib/paperless/nixos-paperless-secret-key.env")
    machine.succeed("rm /var/lib/paperless/nixos-paperless-secret-key.env")
    with open("/tmp/paperless-env", "w") as f:  # on the driver side, no shell quoting involved
        f.write(f"PAPERLESS_SECRET_KEY='{key}'\nPAPERLESS_IGNORE_DATES='01.02.1990,03.04.1991'\n")
    machine.copy_from_host("/tmp/paperless-env", env)
    machine.succeed(f"chown paperless {env} && chmod 0400 {env}")
    machine.succeed("systemctl restart paperless-secret-key")
    machine.fail("grep -q . /var/lib/paperless/nixos-paperless-secret-key.env")
    machine.fail("systemctl start paperless-scheduler")
    machine.wait_until_succeeds("journalctl -u paperless-prepare | grep -q 'not paperless: chown missing'", timeout=30)
    assert machine.succeed("systemctl show -p NRestarts --value paperless-scheduler").strip() == "0"
    # neither got as far as the migrations
    assert machine.succeed(
        "sudo -u postgres psql -d paperless -Atc \"select to_regclass('public.documents_document')\""
    ).strip() == ""

with subtest("the window's chown, then it starts: migrations, web on 28981"):
    machine.succeed(f"chown -R paperless:users {media} {share}/export")
    machine.succeed("systemctl reset-failed")
    machine.succeed("systemctl start paperless-scheduler")
    machine.wait_for_unit("paperless-web.service")
    machine.wait_until_succeeds(
        "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:28981/accounts/login/ | grep -qx 200", timeout=300
    )
    for unit in units:
        machine.wait_for_unit(f"{unit}.service")
    plan = machine.succeed("paperless-manage showmigrations --plan")  # a failing command fails the test
    pending = [l for l in plan.splitlines() if l.startswith("[ ]")]
    assert plan.count("[X]") > 100 and not pending, pending
    # the prepare step's ACLs: traverse into the share root, rwx (and default) on consume
    machine.succeed(f"getfacl -p {share} | grep -qx 'user:paperless:--x'")
    machine.succeed(f"getfacl -p {consume} | grep -qx 'user:paperless:rwx'")
    machine.succeed(f"getfacl -p {consume} | grep -qx 'default:user:paperless:rwx'")
    machine.succeed(f"getfacl -p {consume} | grep -qx 'group:admin:rwx'")  # 04's entry kept
    # setfacl -n: the 0644 file keeps its mask (r--), so its group gained nothing and paperless can read it
    machine.succeed(f"getfacl -p {consume}/keep.tmp | grep -qE '^user:paperless:rw-[[:space:]]+#effective:r--'")
    machine.succeed(f"getfacl -p {consume}/keep.tmp | grep -qx 'mask::r--'")

with subtest("the sops env file is what paperless runs with (same key as the container)"):
    out = machine.succeed(
        "paperless-manage shell -c 'from django.conf import settings as s; print(s.SECRET_KEY); print(len(s.IGNORE_DATES))'"
    ).splitlines()
    assert out[-2:] == [key, "2"], out  # bash's reading (paperless-manage sources the file)
    # the module's own key file stays empty: it never generated a key
    machine.fail("grep -q . /var/lib/paperless/nixos-paperless-secret-key.env")
    # systemd's reading: the same EnvironmentFile= in a transient unit (the units' own /proc environ
    # reads empty from outside their user namespace).
    seen = machine.succeed(f"systemd-run --quiet --wait --pipe -p EnvironmentFile={env} printenv PAPERLESS_SECRET_KEY")
    assert seen.rstrip("\n") == key, ("systemd read the key differently", seen, key)
    machine.succeed(
        "DJANGO_SUPERUSER_PASSWORD=test-admin-pw paperless-manage createsuperuser --noinput"
        " --username admin --email admin@example.org"
    )

with subtest("OCR: an image-only PDF gets its text, an archive version and a thumbnail"):
    doc = upload(f"{fixtures}/scan.pdf")
    assert "ocrprobe" in doc["content"].lower(), doc["content"]
    meta = get(f"/documents/{doc['id']}/metadata/")
    assert meta["has_archive_version"], meta
    original = f"{media}/documents/originals/{meta['media_filename']}"
    archive = f"{media}/documents/archive/{meta['archive_media_filename']}"
    thumb = f"{media}/documents/thumbnails/{doc['id']:07d}.webp"
    # FILENAME_FORMAT: {{ created_year }}/{{ correspondent }}/{{ created }} {{ title }}, none removed
    assert meta["media_filename"].count("/") == 1, meta["media_filename"]
    for path in (original, archive, thumb):
        assert stat(path) == "paperless:users 644", (path, stat(path))
    assert stat(f"{media}/documents/originals/{meta['media_filename'].split('/')[0]}") == "paperless:users 755"

with subtest("office files: Tika (the container) for the text, Gotenberg for the PDF"):
    # Without the container a docx cannot be consumed at all: the text can only come from Tika.
    machine.succeed("systemctl stop docker-tika")
    status, task_id = post(f"{fixtures}/letter.docx")
    assert status == "FAILURE", (status, task(task_id))
    machine.succeed("systemctl start docker-tika")
    machine.wait_until_succeeds("curl -sf http://127.0.0.1:9998/version", timeout=300)
    for name, word in (("letter.docx", "tikaprobe"), ("mail.eml", "mailprobe")):
        doc = upload(f"{fixtures}/{name}")
        assert word in doc["content"].lower(), (name, doc["content"])
        meta = get(f"/documents/{doc['id']}/metadata/")
        assert meta["has_archive_version"], (name, meta)  # the PDF Gotenberg made
        machine.succeed(
            f"head -c 5 {shlex.quote(media + '/documents/archive/' + meta['archive_media_filename'])} | grep -q %PDF"
        )

with subtest("the scanner over SMB: a consume subdir becomes a tag, the file is consumed and removed"):
    before = get("/documents/")["count"]
    out = machine.succeed(
        smb("paperless", f"mkdir consume/Steuer; put {fixtures}/scan2.pdf consume/Steuer/scan2.pdf; put /etc/hostname consume/part.tmp")
    )
    print(out)
    assert stat(f"{consume}/Steuer").startswith("jonaa:admin"), stat(f"{consume}/Steuer")
    machine.succeed(f"getfacl -p {consume}/Steuer | grep -qx 'default:user:paperless:rwx'")  # inherited
    machine.wait_until_succeeds(f"curl -sf {auth} '{api}/documents/?query=scannerprobe' | jq -e '.count == 1'", timeout=600)
    assert get("/documents/")["count"] == before + 1
    doc = get("/documents/?query=scannerprobe")["results"][0]
    tags = {t["name"] for t in get("/tags/")["results"]}
    assert "Steuer" in tags, tags
    tag_id = next(t["id"] for t in get("/tags/")["results"] if t["name"] == "Steuer")
    assert tag_id in doc["tags"], doc
    machine.wait_until_fails(f"test -e {consume}/Steuer/scan2.pdf", timeout=120)
    machine.succeed(f"test -e {consume}/part.tmp")  # PAPERLESS_CONSUMER_IGNORE_PATTERNS
    machine.fail("journalctl -u paperless-consumer | grep -q PatternError")

with subtest("SMB as today: media readable, not writable; consume writable; share root unchanged"):
    out = machine.succeed(smb("jonaa", "get media/documents/originals/2025/old.pdf /tmp/old.pdf"))
    machine.succeed("grep -qx old /tmp/old.pdf")
    original = get("/documents/?query=ocrprobe")["results"][0]
    name = get(f"/documents/{original['id']}/metadata/")["media_filename"]
    machine.succeed(smb("jonaa", f"get \"media/documents/originals/{name}\" /tmp/new.pdf"))  # new file, 644
    for user in pw:
        out = machine.execute(smb(user, "put /etc/hostname media/x.pdf"))[1]
        assert "NT_STATUS_ACCESS_DENIED" in out, out
        out = machine.execute(smb(user, "put /etc/hostname export/x"))[1]
        assert "NT_STATUS_ACCESS_DENIED" in out, out
    assert stat(share) == "jonaa:admin 770", stat(share)
    assert stat(consume) == "root:root 775", stat(consume)

with subtest("only the web port leaves loopback; postgres loopback only, redis not on TCP"):
    machine.succeed("ss -tlnH | awk '{print $4}' | grep -qx '0.0.0.0:28981'")
    machine.fail("ss -tlnH | awk '{print $4}' | grep -E ':5432$' | grep -vE '^(127.0.0.1|\\[::1\\]):'")
    machine.fail("ss -tlnH | awk '{print $4}' | grep -E ':6379$'")

with subtest("a restart does not migrate again"):
    machine.succeed("systemctl restart paperless-scheduler")
    machine.wait_for_unit("paperless-web.service")
    machine.wait_until_succeeds(
        "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:28981/accounts/login/ | grep -qx 200", timeout=300
    )
    version = machine.succeed("cat /var/lib/paperless/src-version").strip()
    machine.fail("test -e /var/lib/paperless-dumps")  # nothing was upgraded, so nothing was dumped
    assert stat("/var/lib/paperless").startswith("paperless:users 700"), stat("/var/lib/paperless")

with subtest("a new version: the database is dumped before it migrates"):
    dump = f"/var/lib/paperless-dumps/paperless-3.0.0-to-{version}.dump"
    machine.succeed("echo 3.0.0 >/var/lib/paperless/src-version")
    machine.succeed("systemctl restart paperless-scheduler")
    machine.succeed(f"runuser -u postgres -- pg_restore -l <{dump} | grep 'TABLE DATA public documents_document '")
    assert machine.succeed("cat /var/lib/paperless/src-version").strip() == version
    assert stat("/var/lib/paperless-dumps") == "root:root 700", stat("/var/lib/paperless-dumps")
    # no version in the file: no dump, no odd path
    machine.succeed("echo ../../x >/var/lib/paperless/src-version; systemctl restart paperless-scheduler")
    assert machine.succeed("ls /var/lib/paperless-dumps | wc -l").strip() == "1"
    machine.wait_for_unit("paperless-web.service")
