# Test script for ./sso-paperless.nix (NixOS VM test driver; `nas` and `subtest` are globals).
import json

ADMIN = "admin-password-for-the-test"
APP = "https://paperless.abdinghoff.org"
SHARE = "/volume1/Paperless"
LOCAL = ("ali", "paperless-password")  # the login in Paperless itself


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


def browser(what, name, local=""):
    return json.loads(nas.succeed(f"python3 /etc/sso-link.py {what} {name} {name}s-password {local}"))


def users():
    return nas.succeed("runuser -u postgres -- psql -d paperless -Atc "
                       "'select id, username, email, is_superuser, is_active from auth_user order by id'").split()


with subtest("Paperless, LLDAP and Authelia are up"):
    nas.wait_for_unit("postgresql.target")
    nas.succeed(
        f"mkdir -p {SHARE}/media {SHARE}/consume && chown paperless:users {SHARE}/media {SHARE}/consume",
        "install -d -m 0755 /run/secrets",
        f"echo PAPERLESS_SECRET_KEY={'x' * 40} > /run/secrets/paperless-env",
        "chown paperless /run/secrets/paperless-env && chmod 0400 /run/secrets/paperless-env",
        "install -o postgres -g postgres -m 640 /dev/null /var/lib/postgresql/18/.paperless-db-restored",
        "systemctl restart paperless-secret-key",
        "systemctl start paperless-scheduler paperless-web",
    )
    nas.wait_until_succeeds(f"curl -fsS {APP}/accounts/login/ >/dev/null", timeout=300)
    nas.wait_for_unit("lldap-provision.service")
    nas.wait_until_succeeds("curl -fsS https://auth.abdinghoff.org/.well-known/openid-configuration", timeout=60)

with subtest("people as on the NAS: another name in Paperless than in LLDAP, no matching email"):
    nas.succeed("paperless-manage shell -c \"from django.contrib.auth.models import User; "
                f"User.objects.create_superuser('{LOCAL[0]}', 'root@localhost', '{LOCAL[1]}')\"")
    person("alice", "paperless")
    person("bob", "jellyfin")
    before = users()

with subtest("Paperless' own login page behind the proxy: a wrong password is a wrong password, no error 500"):
    code = nas.succeed(
        f"curl -fsS -c /tmp/jar -o /dev/null {APP}/accounts/login/ && "
        f"curl -s -b /tmp/jar -o /dev/null -w '%{{http_code}}' -e {APP} --data-urlencode login=nobody --data-urlencode password=x "
        f"--data-urlencode csrfmiddlewaretoken=$(awk '$6 == \"csrftoken\" {{print $7}}' /tmp/jar) {APP}/accounts/login/")
    assert code == "200", code

with subtest("the button is on the login page"):
    nas.succeed(f"curl -fsS {APP}/accounts/login/ | grep -q abdinghoff.org")

with subtest("not linked yet: no login and no new user"):
    got = browser("login", "alice")
    assert got["me"] is None, got
    assert users() == before, users()

with subtest("linking once, then logging in through Authelia is the same Paperless user"):
    got = browser("link", "alice", " ".join(LOCAL))
    assert got["me"] and len(got["me"]["social_accounts"]) == 1, got
    got = browser("login", "alice")
    assert got["user"] and got["user"]["username"] == "ali", got
    assert users() == before, users()

with subtest("Swift Paperless on an iPhone or iPad: the same user; a caught code is worth nothing"):
    got = browser("app", "alice")
    assert got.get("user") == "ali", got
    got = browser("app-stolen-code", "alice")
    assert got.get("token") in (400, 401), got
    assert users() == before, users()

with subtest("without the group: refused by Authelia"):
    got = browser("app", "bob")
    assert "access_denied" in str(got.get("error")), got
    got = browser("login", "bob")
    assert got["me"] is None and any("access_denied" in h for h in got["history"]), got
    assert users() == before, users()

with subtest("Paperless' own login stays"):
    nas.succeed(f"curl -fsS -u {':'.join(LOCAL)} {APP}/api/documents/ >/dev/null")
