# Test script for ./sso-passkey.nix (NixOS VM test driver; `nas` and `subtest` are globals).
import json

ADMIN = "admin-password-for-the-test"


def gql(query):
    nas.succeed(
        "curl -fsS -H 'Content-Type: application/json' -d '" + json.dumps({"username": "admin", "password": ADMIN})
        + "' http://127.0.0.1:17170/auth/simple/login | jq -r .token > /tmp/token")
    out = json.loads(nas.succeed(
        "curl -fsS -H 'Content-Type: application/json' -H \"Authorization: Bearer $(cat /tmp/token)\" -d '"
        + json.dumps({"query": query}) + "' http://127.0.0.1:17170/api/graphql"))
    assert "errors" not in out, out
    return out["data"]


nas.wait_for_unit("lldap-provision.service")
nas.wait_until_succeeds("curl -fsS https://auth.abdinghoff.org/api/health", timeout=60)
gql('mutation { createUser(user: {id: "alice", email: "alice@example.org", displayName: "Alice"}) { id } }')
gid = [g["id"] for g in gql("{ groups { id displayName } }")["groups"] if g["displayName"] == "photos"][0]
gql(f'mutation {{ addUserToGroup(userId: "alice", groupId: {gid}) {{ ok }} }}')
nas.succeed(f"lldap_set_password -b http://127.0.0.1:17170 --admin-password {ADMIN} -u alice -p alices-password", "mkdir /tmp/pictures")
out = json.loads(nas.succeed("python3 /etc/sso-passkey-browser.py", timeout=300).strip().splitlines()[-1])
nas.copy_from_machine("/tmp/pictures")
print("RESULT", json.dumps(out, indent=1))
journal = nas.succeed("journalctl -u authelia-main --no-pager -o cat | grep -iE 'passkey|webauthn' || true")

with subtest("a passkey is added with a mailed code"):
    assert "error" not in out and out["added"], out

with subtest("it logs in, on the page and into an app, also when the browser did not call it a passkey"):
    assert "Alice" in out["page"]["text"], (out["page"], journal)
    assert out["app"]["code"] and out["app-again"]["code"], (out, journal)

with subtest("also at once, in a fresh browser sheet"):
    assert out["hasty"] == ["ok"] * 8, (out["hasty"], journal)
