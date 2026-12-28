# Test script for ./sso-jellyfin.nix (NixOS VM test driver; `nas` and `subtest` are globals).
import json

ADMIN = "admin-password-for-the-test"
API = "https://media.dmnd.sh"
STATE = "/volume2/docker/jellyfin-native"
LIBRARIES = ["Anime", "Anime Movies", "Books", "Filme", "Movies", "Music", "Sendungen", "Shows"]


def api(method, path, body=None, token="", device="test", check=True):
    auth = f'MediaBrowser Client="{device}", Device="{device}", DeviceId="{device}", Version="1"' + (f', Token="{token}"' if token else "")
    data = f"-H 'Content-Type: application/json' -d '{json.dumps(body)}'" if body is not None else ""
    out = nas.execute(f"curl -sS -w '\\n%{{http_code}}' -X {method} -H 'Authorization: {auth}' {data} '{API}{path}'")[1]
    text, code = out.rsplit("\n", 1)
    if not check:
        return code.strip()
    assert code.startswith("2"), (method, path, code, text[:300])
    return json.loads(text) if text.strip() else None


def gql(query):
    nas.succeed(
        "curl -fsS -H 'Content-Type: application/json' -d '" + json.dumps({"username": "admin", "password": ADMIN})
        + "' http://127.0.0.1:17170/auth/simple/login | jq -r .token > /tmp/token")
    out = json.loads(nas.succeed(
        "curl -fsS -H 'Content-Type: application/json' -H \"Authorization: Bearer $(cat /tmp/token)\" -d '"
        + json.dumps({"query": query}) + "' http://127.0.0.1:17170/api/graphql"))
    assert "errors" not in out, out
    return out["data"]


def person(name, group):
    gql(f'mutation {{ createUser(user: {{id: "{name}", email: "{name}@example.org"}}) {{ id }} }}')
    gid = [g["id"] for g in gql("{ groups { id displayName } }")["groups"] if g["displayName"] == group][0]
    gql(f'mutation {{ addUserToGroup(userId: "{name}", groupId: {gid}) {{ ok }} }}')
    nas.succeed(f"lldap_set_password -b http://127.0.0.1:17170 --admin-password {ADMIN} -u {name} -p {name}s-password")


def browser(name):
    return json.loads(nas.succeed(f"python3 /etc/sso-browser.py login {name} {name}s-password", timeout=240).strip().splitlines()[-1])


def up():
    nas.wait_until_succeeds(f"curl -fsS {API}/System/Info/Public | jq -e .Version", timeout=180)


with subtest("Jellyfin, LLDAP and Authelia are up"):
    nas.succeed(
        f"install -d -o jellyfin -g jellyfin -m 0700 {STATE} {STATE}/config {STATE}/cache",
        f"echo 12.4 > {STATE}/version && chown jellyfin: {STATE}/version && touch {STATE}/.native",
        "install -d -g admin -m 0775 " + " ".join(f"'/volume1/Media/{l}'" for l in LIBRARIES),
        "mkdir /tmp/pictures",
        "systemctl start jellyfin",
    )
    up()
    nas.wait_until_succeeds(f"curl -fsS {API}/Startup/User", timeout=60)
    nas.wait_for_unit("lldap-provision.service")
    nas.wait_until_succeeds("curl -fsS https://auth.abdinghoff.org/.well-known/openid-configuration", timeout=60)

with subtest("people as on the NAS: Jellyfin users with rights and passwords of their own"):
    api("POST", "/Startup/Configuration", {"UICulture": "en-US", "MetadataCountryCode": "DE", "PreferredMetadataLanguage": "en"})
    api("POST", "/Startup/User", {"Name": "LargeBee", "Password": "jellyfin-password"})
    api("POST", "/Startup/Complete")
    boss = api("POST", "/Users/AuthenticateByName", {"Username": "LargeBee", "Pw": "jellyfin-password"})["AccessToken"]
    alice = api("POST", "/Users/New", {"Name": "alice", "Password": "jellyfin-password"}, boss)
    api("POST", f"/Users/{alice['Id']}/Policy", alice["Policy"] | {"EnableAllFolders": False, "EnableContentDownloading": False, "MaxParentalRating": 12}, boss)
    for name, group in (("largebee", "jellyfin"), ("alice", "jellyfin"), ("carol", "photos"), ("ethan", "jellyfin")):
        person(name, group)
    plugins = {p["Name"]: p["Status"] for p in api("GET", "/Plugins", token=boss)}
    assert plugins["SSO-Auth"] == "Active", plugins
    before = {u["Name"]: u for u in api("GET", "/Users", token=boss)}

with subtest("in the browser: the button, Authelia, and in as the existing user, whose rights stay"):
    for name, known in (("alice", "alice"), ("largebee", "LargeBee")):
        got = browser(name)
        assert got["signed_in"], got
        me = api("GET", "/Users/Me", token=got["token"], device=name)
        assert me["Id"] == before[known]["Id"], me
        assert me["Policy"] == before[known]["Policy"], (before[known]["Policy"], me["Policy"])
        web = got["token"]

with subtest("a TV by Quick Connect, approved from the web"):
    tv = api("POST", "/QuickConnect/Initiate", device="tv")
    api("POST", f"/QuickConnect/Authorize?code={tv['Code']}", token=web, device="largebee")
    got = api("POST", "/Users/AuthenticateWithQuickConnect", {"Secret": tv["Secret"]}, device="tv")
    assert got["User"]["Name"] == "LargeBee", got

with subtest("without the group: refused, and no user made"):
    got = browser("carol")
    assert not got["signed_in"] and "access" in got["text"].lower(), got
    assert {u["Name"] for u in api("GET", "/Users", token=boss)} == {"LargeBee", "alice"}

with subtest("someone new: a user without libraries or rights, and no way in with an empty password"):
    got = browser("ethan")
    assert got["signed_in"], got
    new = api("GET", "/Users/Me", token=got["token"], device="ethan")
    assert new["Name"] == "ethan" and not new["Policy"]["IsAdministrator"], new
    assert not new["Policy"]["EnableAllFolders"] and new["Policy"]["EnabledFolders"] == [], new["Policy"]
    assert api("POST", "/Users/AuthenticateByName", {"Username": "ethan", "Pw": ""}, device="x", check=False) in ("400", "401", "403", "500")

with subtest("Jellyfin's own login stays; the plugin's settings are for admins"):
    api("POST", "/Users/AuthenticateByName", {"Username": "alice", "Pw": "jellyfin-password"}, device="other")
    for method, path in (("GET", "OID/Get"), ("GET", "OID/States"), ("POST", "OID/Add/evil"), ("GET", "OID/Del/authelia"), ("POST", "Unregister/alice")):
        assert api(method, f"/sso/{path}", {} if method == "POST" else None, check=False) == "401", path
    for path in ("plugins/configurations/SSO-Auth.xml", "config/branding.xml"):
        assert nas.succeed(f"stat -c '%U %a' {STATE}/config/{path}").strip() == "jellyfin 600", path

with subtest("after a restart: the same links, one plugin, other branding kept, the button back"):
    links = nas.succeed(f"grep -c '<guid>' {STATE}/config/plugins/configurations/SSO-Auth.xml").strip()
    brand = api("GET", "/System/Configuration/branding", token=boss)
    api("POST", "/System/Configuration/branding", brand | {"CustomCss": ".x{color:red}\n" + brand["CustomCss"], "LoginDisclaimer": ""}, boss)
    nas.succeed("python3 /etc/sso-browser.py pictures /tmp/pictures before", timeout=300)
    nas.succeed(f"mkdir '{STATE}/config/plugins/SSO Authentication_4.0.0.0' && systemctl restart jellyfin")
    up()
    assert links == "3" and nas.succeed(f"grep -c '<guid>' {STATE}/config/plugins/configurations/SSO-Auth.xml").strip() == links
    brand = api("GET", "/Branding/Configuration")
    assert brand["CustomCss"].startswith(".x{color:red}\n/* sso") and brand["CustomCss"].count("login button") == 1, brand
    assert "abdinghoff.org" in brand["LoginDisclaimer"], brand
    assert nas.succeed(f"ls {STATE}/config/plugins | grep -c '^SSO'").strip() == "1"
    assert browser("alice")["signed_in"]
    nas.succeed("python3 /etc/sso-browser.py pictures /tmp/pictures after", timeout=300)

nas.copy_from_machine("/tmp/pictures")
