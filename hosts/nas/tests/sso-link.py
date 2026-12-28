# Runs in the VM of ./sso-paperless.nix: a browser at Paperless. Arguments: `link` (log in with the
# Paperless password first, then connect the account) or `login`; Authelia user and password;
# for `link` also the Paperless user and password. `app`: the login of Swift Paperless (iPhone, iPad),
# step by step as its OIDCClient.swift does it. Prints one JSON object.
import base64
import hashlib
import json
import secrets
import sys
from urllib.parse import parse_qs, urljoin, urlparse

import requests

what, user, password, *local = sys.argv[1:]
AUTH, APP = "https://auth.abdinghoff.org", "https://paperless.abdinghoff.org"
web = requests.Session()
web.verify = "/etc/ssl/certs/ca-certificates.crt"


def form(path, data):
    web.get(f"{APP}/accounts/login/")
    return web.post(f"{APP}{path}", data=data | {"csrfmiddlewaretoken": web.cookies["csrftoken"]},
                    headers={"Referer": APP}, allow_redirects=False)


def swift_app():
    back = "x-paperless://oidc-callback"
    headless = f"{APP}/api/auth/headless"
    app = requests.Session()  # what the app does itself; `web` is the browser sheet it opens
    app.verify = web.verify
    provider = app.get(f"{headless}/app/v1/config").json()["data"]["socialaccount"]["providers"][0]
    idp = app.get(provider["openid_configuration_url"]).json()
    app.get(f"{APP}/accounts/login/")
    r = app.post(f"{headless}/browser/v1/auth/provider/redirect", allow_redirects=False, headers={"Referer": APP},
                 data={"provider": provider["id"], "process": "login", "callback_url": APP, "csrfmiddlewaretoken": app.cookies["csrftoken"]})
    scope = parse_qs(urlparse(r.headers["Location"]).query)["scope"][0]
    verifier = secrets.token_urlsafe(48)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    web.post(f"{AUTH}/api/firstfactor", headers={"Origin": AUTH},
             json={"username": user, "password": password, "keepMeLoggedIn": False}).raise_for_status()
    url = requests.Request("GET", idp["authorization_endpoint"], params={
        "client_id": provider["client_id"], "redirect_uri": back, "response_type": "code", "scope": scope,
        "state": secrets.token_urlsafe(16), "code_challenge": challenge, "code_challenge_method": "S256"}).prepare().url
    for _ in range(8):
        r = web.get(url, allow_redirects=False)
        if "Location" not in r.headers:
            return {"stuck": r.status_code, "url": url, "text": r.text[:300]}
        url = urljoin(url, r.headers["Location"])
        if url.startswith(back):
            break
    query = parse_qs(urlparse(url).query)
    if "code" not in query:
        return {"error": query}
    form = {"grant_type": "authorization_code", "code": query["code"][0], "redirect_uri": back, "client_id": provider["client_id"]}
    if what == "app-stolen-code":  # another app caught the code, but has not got the verifier
        return {"token": app.post(idp["token_endpoint"], data=form | {"code_verifier": "x" * 64}).status_code}
    token = app.post(idp["token_endpoint"], data=form | {"code_verifier": verifier})
    if not token.ok:
        return {"token": token.status_code, "text": token.text}
    r = app.post(f"{headless}/app/v1/auth/provider/token", json={
        "provider": provider["id"], "process": "login",
        "token": {"client_id": provider["client_id"], "id_token": token.json()["id_token"]}})
    key = (r.json().get("meta") or {}).get("access_token")
    if not key:
        return {"paperless": r.status_code, "text": r.text[:400]}
    me = requests.get(f"{APP}/api/ui_settings/", verify=web.verify, headers={"Authorization": f"Token {key}"})
    return {"user": me.json()["user"]["username"]}


if what.startswith("app"):
    print(json.dumps(swift_app()))
    sys.exit()

if what == "link":
    r = form("/accounts/login/", {"login": local[0], "password": local[1]})
    assert r.status_code == 302, (r.status_code, r.text[:300])
start = form("/accounts/oidc/authelia/login/?process=" + ("connect" if what == "link" else "login"), {})
assert start.status_code == 302 and start.headers["Location"].startswith(AUTH), (start.status_code, start.headers)
web.post(f"{AUTH}/api/firstfactor", headers={"Origin": AUTH},
         json={"username": user, "password": password, "keepMeLoggedIn": False}).raise_for_status()

end = web.get(start.headers["Location"])
me = web.get(f"{APP}/api/profile/", headers={"Accept": "application/json"})
print(json.dumps({"url": end.url, "status": end.status_code, "text": end.text[-3000:],
                  "history": [h.headers.get("Location", "")[:200] for h in end.history],
                  "me": me.json() if me.ok else None,
                  "user": web.get(f"{APP}/api/ui_settings/").json().get("user") if me.ok else None}))
