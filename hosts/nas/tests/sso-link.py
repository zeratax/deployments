# Runs in the VM of ./sso-paperless.nix: a browser at Paperless. Arguments: `link` (log in with the
# Paperless password first, then connect the account) or `login`; Authelia user and password;
# for `link` also the Paperless user and password. Prints one JSON object.
import json
import sys

import requests

what, user, password, *local = sys.argv[1:]
AUTH, APP = "https://auth.abdinghoff.org", "https://paperless.abdinghoff.org"
web = requests.Session()
web.verify = "/etc/ssl/certs/ca-certificates.crt"


def form(path, data):
    web.get(f"{APP}/accounts/login/")
    return web.post(f"{APP}{path}", data=data | {"csrfmiddlewaretoken": web.cookies["csrftoken"]},
                    headers={"Referer": APP}, allow_redirects=False)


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
