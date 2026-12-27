# Test script for ./sso-immich.nix (NixOS VM test driver; `nas` and `subtest` are globals).
import json

ADMIN = "admin-password-for-the-test"
PHOTOS = "https://photos.abdinghoff.org"
WEB = f"{PHOTOS}/auth/login"


def api(method, path, body=None, token=None):
    auth = f"-H 'Authorization: Bearer {token}'" if token else ""
    data = f"-H 'Content-Type: application/json' -d '{json.dumps(body)}'" if body else ""
    return json.loads(nas.succeed(f"curl -fsS -X {method} {auth} {data} {PHOTOS}/api/{path}"))


def gql(query):
    nas.succeed(
        "curl -fsS -H 'Content-Type: application/json' -d '" + json.dumps({"username": "admin", "password": ADMIN})
        + "' http://127.0.0.1:17170/auth/simple/login | jq -r .token > /tmp/token")
    out = json.loads(nas.succeed(
        "curl -fsS -H 'Content-Type: application/json' -H \"Authorization: Bearer $(cat /tmp/token)\" -d '"
        + json.dumps({"query": query}) + "' http://127.0.0.1:17170/api/graphql"))
    assert "errors" not in out, out
    return out["data"]


def person(name, email, group):
    gql(f'mutation {{ createUser(user: {{id: "{name}", email: "{email}"}}) {{ id }} }}')
    gid = [g["id"] for g in gql("{ groups { id displayName } }")["groups"] if g["displayName"] == group][0]
    gql(f'mutation {{ addUserToGroup(userId: "{name}", groupId: {gid}) {{ ok }} }}')
    nas.succeed(f"lldap_set_password -b http://127.0.0.1:17170 --admin-password {ADMIN} -u {name} -p {name}s-password")


def login(name, redirect=WEB):
    return json.loads(nas.succeed(f"python3 /etc/sso-login.py {name} {name}s-password '{redirect}'"))


with subtest("Immich, LLDAP and Authelia are up"):
    nas.wait_for_unit("postgresql.target")
    nas.succeed(
        "install -d -o immich -g immich /volume1/Media/Photos /volume2/immich-cache "
        "/volume2/immich-cache/thumbs /volume2/immich-cache/encoded-video",
        "install -o postgres -g postgres -m 640 /dev/null /var/lib/postgresql/18/.immich-db-restored",
        "systemctl start immich-server",
    )
    nas.wait_until_succeeds(f"curl -fsS {PHOTOS}/api/server/ping | grep -q pong", timeout=300)
    nas.wait_for_unit("lldap-provision.service")
    nas.wait_until_succeeds("curl -fsS https://auth.abdinghoff.org/.well-known/openid-configuration", timeout=60)

with subtest("people as they are on the NAS: Immich users with a password of their own"):
    api("POST", "auth/admin-sign-up", {"email": "alice@example.org", "password": "immich-password", "name": "Alice"})
    token = api("POST", "auth/login", {"email": "alice@example.org", "password": "immich-password"})["accessToken"]
    before = api("PUT", "admin/users/" + api("GET", "users/me", token=token)["id"], {"storageLabel": "photos-of-alice"}, token)
    person("alice", "Alice@example.org", "photos")  # another case than in Immich
    person("bob", "bob@example.org", "jellyfin")
    person("carol", "carol@example.org", "photos")

with subtest("a login through Authelia is the existing Immich user, nothing about it changed"):
    got = login("alice")
    assert got.get("status") == 201 and got["body"]["userId"] == before["id"], got
    after = api("GET", f"admin/users/{before['id']}", token=token)
    assert after["oauthId"], after
    for key in ("email", "name", "storageLabel", "isAdmin", "quotaSizeInBytes"):
        assert after[key] == before[key], (key, before[key], after[key])
    assert login("alice")["body"]["userId"] == before["id"]  # and again, now by its link

with subtest("the phone apps' address works too"):
    got = login("alice", "app.immich:///oauth-callback")
    assert got.get("status") == 201 and got["body"]["userId"] == before["id"], got

with subtest("without the group: refused by Authelia"):
    got = login("bob")
    assert got["error"] == "access_denied" and "body" not in got, got

with subtest("with the group but without an Immich user: refused, no empty account"):
    got = login("carol")
    assert got["status"] == 400, got
    assert len(api("GET", "admin/users", token=token)) == 1

with subtest("Immich's own login stays; the button is there"):
    api("POST", "auth/login", {"email": "alice@example.org", "password": "immich-password"})
    features = api("GET", "server/features")
    assert features["oauth"] and features["passwordLogin"] and not features["oauthAutoLaunch"], features
    assert api("GET", "server/config")["oauthButtonText"] == "Mit abdinghoff.org anmelden"

with subtest("the client secret is readable by Immich only"):
    assert nas.succeed("stat -c '%U %a' /run/immich/config.json").strip().startswith("immich")
    nas.fail("runuser -u nobody -- cat /run/immich/config.json")
