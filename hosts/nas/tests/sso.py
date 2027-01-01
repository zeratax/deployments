# Test script for ./sso.nix (NixOS VM test driver; `nas` and `subtest` are globals).
import json
import re

BASE = "dc=abdinghoff,dc=org"
ADMIN = "admin-password-for-the-test"
BIND = "bind-password-for-the-test"


def ldap(user, password, query):
    return nas.execute(
        f"ldapsearch -LLL -x -H ldap://127.0.0.1:3890 -D uid={user},ou=people,{BASE} -w {password} -b {BASE} '{query}' 2>&1")


def gql(query):
    nas.succeed(
        "curl -fsS -H 'Content-Type: application/json' -d '" + json.dumps({"username": "admin", "password": ADMIN})
        + "' http://127.0.0.1:17170/auth/simple/login | jq -r .token > /tmp/token")
    out = json.loads(nas.succeed(
        "curl -fsS -H 'Content-Type: application/json' -H \"Authorization: Bearer $(cat /tmp/token)\" -d '"
        + json.dumps({"query": query}) + "' http://127.0.0.1:17170/api/graphql"))
    assert "errors" not in out, out
    return out["data"]


def login(user, password):
    body = json.dumps({"username": user, "password": password, "keepMeLoggedIn": False})
    return nas.succeed(
        "curl -s -o /tmp/body -D /tmp/headers -w '%{http_code}' -H 'Content-Type: application/json' "
        "-H 'X-Forwarded-Proto: https' -H 'X-Forwarded-Host: auth.abdinghoff.org' -H 'X-Forwarded-For: 192.0.2.7' "
        f"-H 'Origin: https://auth.abdinghoff.org' -d '{body}' http://127.0.0.1:9091/api/firstfactor").strip()


def ready():
    nas.wait_for_unit("lldap.service")
    nas.wait_for_unit("lldap-provision.service")
    nas.wait_until_succeeds("curl -fsS http://127.0.0.1:9091/api/health", timeout=60)


ready()

with subtest("everything on loopback only"):
    for port in (3890, 17170, 9091):
        lines = [l.split()[3] for l in nas.succeed("ss -tlnH").splitlines() if l.split()[3].endswith(f":{port}")]
        assert lines == [f"127.0.0.1:{port}"], (port, lines)

with subtest("provisioned: the groups, and Authelia's login, which can read and set passwords"):
    names = {g["displayName"] for g in gql("{ groups { displayName } }")["groups"]}
    assert {"jellyfin", "photos", "paperless", "admin"} <= names, names
    user = [u for u in gql("{ users { id groups { displayName } } }")["users"] if u["id"] == "authelia"]
    assert [g["displayName"] for g in user[0]["groups"]] == ["lldap_password_manager"], user
    code, out = ldap("authelia", BIND, "(uid=admin)")
    assert code == 0 and "uid: admin" in out, out
    assert ldap("authelia", "wrong", "(uid=admin)")[0] != 0

with subtest("a person made on LLDAP's page logs in to Authelia; a wrong password does not"):
    gql('mutation { createUser(user: {id: "alice", email: "alice@example.org", displayName: "Alice"}) { id } }')
    gid = [g["id"] for g in gql("{ groups { id displayName } }")["groups"] if g["displayName"] == "photos"][0]
    gql(f'mutation {{ addUserToGroup(userId: "alice", groupId: {gid}) {{ ok }} }}')
    nas.succeed(f"lldap_set_password -b http://127.0.0.1:17170 --admin-password {ADMIN} -u alice -p alices-password")
    assert login("alice", "nope") == "401"
    assert login("alice", "alices-password") == "200", nas.succeed("cat /tmp/body")
    # The session cookie covers the domain and is good for a signed-in state.
    cookie = nas.succeed("grep -i '^set-cookie: authelia_session=' /tmp/headers").strip()
    assert "domain=abdinghoff.org" in cookie.lower() and "secure" in cookie.lower(), cookie
    state = json.loads(nas.succeed(
        f"curl -fsS -H 'Cookie: {cookie.split(': ', 1)[1].split(';')[0]}' -H 'X-Forwarded-Proto: https' "
        "-H 'X-Forwarded-Host: auth.abdinghoff.org' http://127.0.0.1:9091/api/state"))
    assert state["data"]["username"] == "alice" and state["data"]["authentication_level"] == 1, state
    code, out = ldap("authelia", BIND, "(&(uid=alice)(memberOf=cn=photos,ou=groups," + BASE + "))")
    assert "uid: alice" in out, out

with subtest("one factor opens an app, and the signed-in person can start adding a passkey"):
    session = cookie.split(": ", 1)[1].split(";")[0]

    def portal(method, path, body=None):
        """A request as the signed-in browser sends it: Authelia renews the cookie at some steps."""
        global session
        data = f"-d '{json.dumps(body)}'" if body else ""
        out = nas.succeed(
            f"curl -s -o /tmp/body -D /tmp/headers -w '%{{http_code}}' -X {method} -H 'Cookie: {session}' "
            "-H 'X-Forwarded-Proto: https' -H 'X-Forwarded-Host: auth.abdinghoff.org' -H 'Content-Type: application/json' "
            f"-H 'Origin: https://auth.abdinghoff.org' {data} http://127.0.0.1:9091/api/{path}")
        renewed = re.findall(r"(?im)^set-cookie: (authelia_session=[^;]+)", nas.succeed("cat /tmp/headers"))
        session = renewed[0] if renewed else session
        return out, nas.succeed("cat /tmp/body")

    code = nas.succeed(
        "curl -s -o /dev/null -w '%{http_code}' -H 'X-Forwarded-Method: GET' -H 'X-Forwarded-Proto: https' "
        "-H 'X-Forwarded-Host: photos.abdinghoff.org' -H 'X-Forwarded-Uri: /' "
        f"-H 'Cookie: {session}' http://127.0.0.1:9091/api/authz/forward-auth")
    assert code == "200", code
    code, body = portal("GET", "configuration")
    assert json.loads(body)["data"]["available_methods"] == ["webauthn"], body
    register = ("PUT", "secondfactor/webauthn/credential/register", {"description": "key"})
    assert portal(*register)[0] == "403"  # not before the one-time code
    assert portal("POST", "user/session/elevation")[0] == "200"
    # The code arrives by mail, from the sender address, at the address in LLDAP.
    nas.wait_until_succeeds("curl -fsS http://127.0.0.1:8025/api/v1/messages | jq -e '.total == 1'", timeout=30)
    mail = json.loads(nas.succeed("curl -fsS http://127.0.0.1:8025/api/v1/message/latest"))
    assert mail["From"]["Address"] == "noreply@abdinghoff.org", mail
    assert [to["Address"] for to in mail["To"]] == ["alice@example.org"], mail
    note = mail["Text"]
    codes = re.findall(r"^\s*([A-Z0-9]{8})\s*$", note, re.M)
    assert len(codes) == 1, note
    assert portal("PUT", "user/session/elevation", {"otc": codes[0]})[0] == "200"
    code, body = portal(*register)
    assert code == "200" and "abdinghoff.org" in body, (code, body)

with subtest("dev servers: the login page for strangers, only for the group admin"):
    def dev(cookie=""):
        return nas.succeed(
            "curl -s -o /dev/null -w '%{http_code}' -H 'X-Forwarded-Method: GET' -H 'X-Forwarded-Proto: https' "
            "-H 'X-Forwarded-Host: p3000.dev.internal.abdinghoff.org' -H 'X-Forwarded-Uri: /' -H 'Accept: text/html' "
            f"-H 'Cookie: {cookie}' http://127.0.0.1:9091/api/authz/forward-auth")
    assert dev() == "302", dev()
    assert dev(session) == "403", dev(session)
    gql('mutation { createUser(user: {id: "root2", email: "root2@example.org", displayName: "Admin"}) { id } }')
    gid = [g["id"] for g in gql("{ groups { id displayName } }")["groups"] if g["displayName"] == "admin"][0]
    gql(f'mutation {{ addUserToGroup(userId: "root2", groupId: {gid}) {{ ok }} }}')
    nas.succeed(f"lldap_set_password -b http://127.0.0.1:17170 --admin-password {ADMIN} -u root2 -p root2s-password")
    assert login("root2", "root2s-password") == "200"
    other = re.findall(r"(?im)^set-cookie: (authelia_session=[^;]+)", nas.succeed("cat /tmp/headers"))[0]
    assert dev(other) == "200", dev(other)


def mails():
    return json.loads(nas.succeed("curl -fsS http://127.0.0.1:8025/api/v1/messages"))["messages"]


with subtest("changing the password: the old one and a mailed code are needed, short ones are refused"):
    conf = json.loads(portal("GET", "configuration")[1])["data"]
    assert not conf["password_change_disabled"] and not conf["password_reset_disabled"], conf
    change = "change-password"
    # The session is still elevated by the code above.
    assert portal("POST", change, {"old_password": "alices-password", "new_password": "short-one"})[0] != "200"
    assert portal("POST", change, {"old_password": "not-hers", "new_password": "alices-second-password"})[0] != "200"
    assert login("alice", "alices-password") == "200"
    out = portal("POST", change, {"old_password": "alices-password", "new_password": "alices-second-password"})
    assert out[0] == "200", out
    assert login("alice", "alices-password") == "401" and login("alice", "alices-second-password") == "200"

with subtest("a changed password needs a fresh code in a new session"):
    session = nas.succeed("grep -i '^set-cookie: authelia_session=' /tmp/headers").split(": ", 1)[1].split(";")[0]
    assert portal("POST", change, {"old_password": "alices-second-password", "new_password": "alices-other-password"})[0] == "403"

with subtest("a forgotten password: a link by mail, once; nothing given away about who exists"):
    session = "none=yet"  # someone who is not signed in
    before = len(mails())
    assert portal("POST", "reset-password/identity/start", {"username": "alice"})[0] == "200"
    known = nas.succeed("cat /tmp/body")
    assert portal("POST", "reset-password/identity/start", {"username": "nobody-here"})[0] == "200"
    assert nas.succeed("cat /tmp/body") == known
    nas.wait_until_succeeds(f"curl -fsS http://127.0.0.1:8025/api/v1/messages | jq -e '.total == {before + 1}'", timeout=30)
    text = json.loads(nas.succeed("curl -fsS http://127.0.0.1:8025/api/v1/message/latest"))["Text"]
    token = re.findall(r"https://auth\.abdinghoff\.org/reset-password/step2\?token=(\S+)", text)[0]
    assert portal("POST", "reset-password/identity/finish", {"token": token})[0] == "200", nas.succeed("cat /tmp/body")
    assert portal("POST", "reset-password", {"password": "alices-third-password"})[0] == "200", nas.succeed("cat /tmp/body")
    assert login("alice", "alices-second-password") == "401" and login("alice", "alices-third-password") == "200"
    assert json.loads(portal("POST", "reset-password/identity/finish", {"token": token})[1])["status"] == "KO"  # used up

with subtest("Authelia cannot set the password of LLDAP's admin"):
    out = nas.fail(f"ldappasswd -x -H ldap://127.0.0.1:3890 -D uid=authelia,ou=people,{BASE} -w {BIND} -s taken-over-password uid=admin,ou=people,{BASE} 2>&1")
    print(out)
    assert ldap("admin", ADMIN, "(uid=admin)")[0] == 0

with subtest("no secret in the store paths of the units, none in the journal"):
    for s in (ADMIN, BIND, "key-seed-for-the-test", "authelia-storage-for-the-test", "smtp-password-for-the-test"):
        nas.fail(f"systemctl cat lldap lldap-provision authelia-main | grep -F -- {s}")
        nas.fail(f"journalctl -b -u lldap -u lldap-provision -u authelia-main --no-pager | grep -F -- {s}")

with subtest("a second provisioning changes nothing, after the read-only days it corrects; restarts keep people and passwords"):
    gid = [g["id"] for g in gql("{ groups { id displayName } }")["groups"] if g["displayName"] == "lldap_strict_readonly"][0]
    gql(f'mutation {{ addUserToGroup(userId: "authelia", groupId: {gid}) {{ ok }} }}')
    nas.succeed("systemctl restart lldap-provision")
    nas.succeed("systemctl restart lldap authelia-main")
    ready()
    assert login("alice", "alices-third-password") == "200"
    user = [u for u in gql("{ users { id groups { displayName } } }")["users"] if u["id"] == "authelia"]
    assert [g["displayName"] for g in user[0]["groups"]] == ["lldap_password_manager"], user
    names = [g["displayName"] for g in gql("{ groups { displayName } }")["groups"]]
    assert len(names) == len(set(names)), names

with subtest("the databases are where backup.sh dumps them, private"):
    for db in ("/var/lib/lldap/users.db", "/var/lib/authelia-main/db.sqlite3"):
        nas.succeed(f"test -s {db}")
        nas.fail(f"runuser -u nobody -- cat {db}")
