# Test script for ./jellyfin.nix (NixOS VM test driver; `nas` and `subtest` are globals).
import json
from urllib.parse import quote

API = "http://127.0.0.1:8096"
MEDIA = "/volume1/Media"
CLIENT = 'MediaBrowser Client="test", Device="test", DeviceId="test", Version="1"'
LIBRARIES = ["Anime", "Anime Movies", "Books", "Filme", "Movies", "Music", "Sendungen", "Shows"]
STATE = "/volume2/docker/jellyfin-native"
token = ""


def api(method, path, body=None):
    auth = CLIENT + (f', Token="{token}"' if token else "")
    data = f"-H 'Content-Type: application/json' -d '{json.dumps(body)}'" if body is not None else ""
    out = nas.succeed(f"curl -fsS -X {method} -H 'Authorization: {auth}' {data} '{API}{path}'")
    return json.loads(out) if out.strip() else None


def wait_up():
    nas.wait_until_succeeds(f"curl -fsS {API}/System/Info/Public | jq -e .Version", timeout=180)


def movie(title, year):
    """As Radarr makes it: a folder only its owner can write."""
    folder = f"{MEDIA}/Movies/{title} ({year})"
    nas.succeed(
        f"runuser -u jonaa -- sh -c 'umask 022; mkdir \"{folder}\" && cp /tmp/film.mkv \"{folder}/{title} ({year}).mkv\"'")
    return folder


def scan(names):
    for n in range(80):
        if n % 10 == 0:  # again, in case a scan that was still running saw the folder half way
            api("POST", "/Library/Refresh")
        items = api("GET", "/Items?IncludeItemTypes=Movie&Recursive=true&Fields=Path")["Items"]
        found = {i["Path"].split("/")[3].split(" (")[0]: i["Id"] for i in items}  # by folder
        if set(found) == set(names):
            return found
        nas.sleep(2)
    raise Exception(f"scan found {items}")


nas.wait_for_unit("multi-user.target")

with subtest("the container as on the NAS: root, a library with nfo files, a user who watched something"):
    nas.succeed(
        "mkdir -p /volume2/docker/jellyfin/config /volume2/docker/jellyfin/cache /volume2/docker/nas-watchdog",
        "printf 'services:\\n  x:\\n    environment:\\n      CRITICAL_CONTAINERS: jellyfin,gluetun,sonarr\\n' > /volume2/docker/nas-watchdog/docker-compose.yml",
        f"install -d -o jonaa -g admin -m 0770 {MEDIA} " + " ".join(f"'{MEDIA}/{l}'" for l in LIBRARIES),
        f"install -d -o root -g admin -m 0750 {MEDIA}/Photos && echo secret > {MEDIA}/Photos/x && chmod 0640 {MEDIA}/Photos/x",
        "ffmpeg -v error -f lavfi -i testsrc2=s=640x360:r=24:d=60 -f lavfi -i sine=d=60 -c:v libx264 -preset ultrafast -c:a aac /tmp/film.mkv",
        "chmod 644 /tmp/film.mkv",
    )
    movie("First", 2001)
    nas.succeed("systemctl start old-jellyfin")
    wait_up()
    nas.wait_until_succeeds(f"curl -fsS {API}/Startup/User", timeout=60)
    api("POST", "/Startup/Configuration", {"UICulture": "en-US", "MetadataCountryCode": "DE", "PreferredMetadataLanguage": "en"})
    api("POST", "/Startup/User", {"Name": "alice", "Password": "alices-password"})
    api("POST", "/Startup/Complete")
    me = api("POST", "/Users/AuthenticateByName", {"Username": "alice", "Pw": "alices-password"})
    token, uid = me["AccessToken"], me["User"]["Id"]
    api("POST", "/Auth/Keys?app=test")
    api("POST", f"/Library/VirtualFolders?name=Movies&collectionType=movies&paths={quote('/data/Movies')}&refreshLibrary=false",
        {"LibraryOptions": {"SaveLocalMetadata": True, "MetadataSavers": ["Nfo"], "PathInfos": [{"Path": "/data/Movies"}]}})
    first = scan(["First"])["First"]
    api("POST", f"/UserPlayedItems/{first}?userId={uid}")
    net = api("GET", "/System/Configuration/network")
    api("POST", "/System/Configuration/network", net | {"KnownProxies": ["172.20.0.1"]})
    nas.succeed(f"touch '{MEDIA}/Movies/First (2001)/movie.nfo'")  # root's, like the 19000 on the NAS

with subtest("held back: with the module in place and the container running, nothing starts"):
    nas.succeed("systemctl start jellyfin jellyfin-library-acl")  # what a deploy or a boot asks for
    nas.fail("systemctl is-active jellyfin")
    nas.fail(f"test -e {STATE}")
    nas.succeed("systemctl is-active old-jellyfin")


def everything():
    """Names, owners, modes and ACLs of the library, contents of the container's settings."""
    return nas.succeed(f"getfacl -Rp {MEDIA} | sha256sum; find /volume1 /volume2 -printf '%p %u %g %m\\n' | grep -vE 'jellyfin.db-(wal|shm)|/log/|/cache/' | sort | sha256sum; "
                       "find /volume2/docker/jellyfin/config -name '*.xml' -exec sha256sum {} + | sort | sha256sum")


def played():
    db = "/volume2/docker/jellyfin/config/data/jellyfin.db"
    return nas.succeed(f"sqlite3 'file:{db}?mode=ro' 'select count(*), sum(Played), sum(PlayCount) from UserData'")


with subtest("preflight changes nothing"):
    before = everything()
    print(nas.succeed("jellyfin-cutover preflight"))
    assert before == everything()

with subtest("no move while someone watches, while a deploy runs, or with a library elsewhere"):
    playing = {"ItemId": first, "PositionTicks": 0, "CanSeek": True}
    api("POST", "/Sessions/Playing", playing)
    assert nas.succeed("jellyfin-streams /volume2/docker/jellyfin/config/data/jellyfin.db").strip() == "1"
    assert "1 stream(s) running" in nas.fail("jellyfin-cutover window 2>&1")
    api("POST", "/Sessions/Playing/Stopped", playing)
    assert "a deploy" in nas.fail("flock /run/nas-auto-deploy.lock jellyfin-cutover window 2>&1")
    nas.succeed(f"mkdir -p {MEDIA}/Elsewhere")
    api("POST", f"/Library/VirtualFolders?name=Other&collectionType=movies&paths={quote('/data/Elsewhere')}&refreshLibrary=false", {"LibraryOptions": {}})
    assert "library at /data/Elsewhere" in nas.fail("jellyfin-cutover window 2>&1")
    api("DELETE", "/Library/VirtualFolders?name=Other&refreshLibrary=false")
    nas.succeed("systemctl is-active old-jellyfin")

with subtest("a failure half way: it says so, and the way back works from there"):
    xml = "/volume2/docker/jellyfin/config/config/network.xml"
    nas.succeed(f"cp -a {xml} /tmp/network.xml && sed -i 's/172.20.0.1/172.99.0.1/' {xml}")
    out = nas.fail("jellyfin-cutover window 2>&1")
    assert "proxy address was not found" in out and "rollback --yes" in out, out
    nas.fail("systemctl is-active old-jellyfin")
    nas.fail(f"test -e {STATE}/.native")
    print(nas.succeed("jellyfin-cutover rollback --yes 2>&1"))
    nas.succeed(f"systemctl is-active old-jellyfin && cp -a /tmp/network.xml {xml} && systemctl restart old-jellyfin")
    wait_up()
    nas.succeed("grep -q 'CRITICAL_CONTAINERS: jellyfin,gluetun,sonarr' /volume2/docker/nas-watchdog/docker-compose.yml")

with subtest("the move"):
    settings = nas.succeed("find /volume2/docker/jellyfin/config -name '*.xml' -exec sha256sum {} + | sort")
    history = played()
    # From a home directory Jellyfin's user cannot enter, as `sudo` leaves it.
    print(nas.succeed("cd /home/jonaa && jellyfin-cutover window 2>&1"))
    nas.fail("systemctl is-active old-jellyfin")
    nas.succeed("grep -x 'update --restart=no jellyfin' /tmp/docker.log")
    nas.succeed("grep -q 'CRITICAL_CONTAINERS: gluetun,sonarr' /volume2/docker/nas-watchdog/docker-compose.yml")
    nas.succeed("grep -q 'reading and converting a video work' /var/log/jellyfin-cutover.log")
    assert settings == nas.succeed("find /volume2/docker/jellyfin/config -name '*.xml' -exec sha256sum {} + | sort")
    assert history == played()

with subtest("the same users, logins, items and history; Caddy trusted from loopback"):
    assert api("GET", "/Users/Me")["Id"] == uid  # signed in before the move, still signed in
    me = api("POST", "/Users/AuthenticateByName", {"Username": "alice", "Pw": "alices-password"})
    assert me["User"]["Id"] == uid, me
    token = me["AccessToken"]  # signing in again on the same device ends the old sign-in
    item = api("GET", f"/Items/{first}?userId={uid}")
    assert item["Id"] == first and item["UserData"]["Played"], item
    assert api("GET", "/System/Configuration/network")["KnownProxies"] == ["127.0.0.1", "::1"]

with subtest("it runs as jellyfin and sees the libraries only"):
    pid = nas.succeed("systemctl show -p MainPID --value jellyfin").strip()
    assert nas.succeed(f"ps -o user= -p {pid}").strip() == "jellyfin"
    seen = nas.succeed(f"nsenter -t {pid} -m ls /data /volume1 /volume2").splitlines()
    assert "Photos" not in seen and "docker" not in seen and "Movies" in seen, seen

with subtest("new films from Radarr: found, and Jellyfin's files land next to them, for others to change"):
    second = movie("Second", 2002)
    assert nas.succeed(f"stat -c %U '{second}'").strip() == "jonaa"
    ids = scan(["First", "Second"])
    for name in ("First", "Second"):
        api("POST", f"/Items/{ids[name]}/Refresh?metadataRefreshMode=FullRefresh&replaceAllMetadata=true")
    nfo = f"{second}/Second (2002).nfo"
    nas.wait_until_succeeds(f"test -s '{second}/movie.nfo' || test -s '{nfo}'", timeout=60)
    nas.succeed(f"runuser -u jonaa -- sh -c 'echo >> \"$(ls \"{second}\"/*.nfo | head -1)\" && rm -r \"{second}\"'")
    # The nfo root had left is Jellyfin's to rewrite now.
    for user in ("jellyfin", "jonaa"):
        nas.succeed(f"runuser -u {user} -g admin -- test -w '{MEDIA}/Movies/First (2001)/movie.nfo'")
    scan(["First"])

with subtest("a folder moved in with tight modes and no ACL (as some on the NAS are) is still readable"):
    third = f"{MEDIA}/Third (2003)"
    nas.succeed(f"install -d -o jonaa -g admin -m 0750 '{third}'",
                f"install -o jonaa -g admin -m 0640 /tmp/film.mkv '{third}/Third (2003).mkv'",
                f"mv '{third}' {MEDIA}/Movies/")
    assert "jellyfin" not in nas.succeed(f"getfacl -cp '{MEDIA}/Movies/Third (2003)'")
    third = scan(["First", "Third"])["Third"]
    nas.succeed(f"test $(curl -fsS -r 0-999 -H 'Authorization: {CLIENT}, Token=\"{token}\"' '{API}/Videos/{third}/stream?static=true' | wc -c) = 1000")

with subtest("what a chmod, a move or a 0600 file took away is given back by the nightly repair"):
    lost, shut = f"{MEDIA}/Movies/First (2001)", f"{MEDIA}/Movies/Third (2003)/Third (2003).mkv"
    nas.succeed(f"chmod 755 '{lost}' && chmod 600 '{shut}'")
    as_jellyfin = "setpriv --reuid=jellyfin --regid=jellyfin --groups=admin --"
    nas.fail(f"{as_jellyfin} test -w '{lost}'")
    nas.fail(f"{as_jellyfin} test -r '{shut}'")
    nas.succeed("systemctl start jellyfin-library-acl")
    for folder in (lost, f"{MEDIA}/Movies/Third (2003)"):
        nas.succeed(f"{as_jellyfin} test -w '{folder}'")
    nas.succeed(f"{as_jellyfin} test -r '{shut}'")
    # Folders made from now on stay open to readers outside group admin, as they are today.
    fourth = movie("Fourth", 2004)
    assert nas.succeed(f"stat -c %a '{fourth}'").strip()[-1] == "5", fourth
    nas.succeed(f"rm -r '{fourth}'")

with subtest("restart: no copy for the same version; a newer version: the database is copied first, every time"):
    nas.succeed("systemctl restart jellyfin")
    wait_up()
    version = nas.succeed(f"cat {STATE}/version").strip()
    nas.fail(f"test -e {STATE}/dumps")
    for n in (1, 2):  # the second time after going back to the old version by hand
        nas.succeed(f"systemctl stop jellyfin && echo 12.3 > {STATE}/version && systemctl start jellyfin")
        wait_up()
        dumps = nas.succeed(f"ls -d {STATE}/dumps/12.3-to-{version}-*").split()
        assert len(dumps) == n, dumps
        nas.sleep(1)
    assert nas.succeed(f"sqlite3 {dumps[-1]}/jellyfin.db 'select Username from Users'").strip() == "alice"
    nas.succeed(f"test -s {dumps[-1]}/config/system.xml")

with subtest("no start: without the copy, as an older version, or not knowing the last one"):
    nas.succeed(f"systemctl stop jellyfin && rm -r {STATE}/dumps && touch {STATE}/dumps")
    for was, why in (("12.3", "File exists|Not a directory|cannot create"), ("99.0", "older and cannot read it"), ("", "refusing to start")):
        nas.succeed(f"echo '{was}' > {STATE}/version")
        nas.fail("systemctl start jellyfin")
        nas.succeed(f"journalctl -u jellyfin-prepare -n 5 | grep -E '{why}'")
        assert nas.succeed(f"cat {STATE}/version").strip() == was
        nas.succeed("systemctl reset-failed")
    nas.succeed(f"rm {STATE}/dumps && echo {version} > {STATE}/version && systemctl start jellyfin")
    wait_up()

with subtest("the way back: the container as it was, and a second move after that"):
    nas.fail("jellyfin-cutover rollback")
    print(nas.succeed("jellyfin-cutover rollback --yes 2>&1"))
    nas.succeed("systemctl is-active old-jellyfin")
    nas.fail("systemctl is-active jellyfin")
    token = api("POST", "/Users/AuthenticateByName", {"Username": "alice", "Pw": "alices-password"})["AccessToken"]
    assert api("GET", f"/Items/{first}?userId={uid}")["UserData"]["Played"]
    nas.succeed("grep -q 'CRITICAL_CONTAINERS: jellyfin,gluetun,sonarr' /volume2/docker/nas-watchdog/docker-compose.yml")
    print(nas.succeed("jellyfin-cutover window 2>&1"))
    nas.succeed("jellyfin-cutover verify")
