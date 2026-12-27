# Runs in the VM of ./sso-immich.nix: one login to Immich through Authelia, as a browser does it.
# Arguments: user, password, redirect URI. Prints one JSON object.
import json
import sys
from urllib.parse import parse_qs, urlparse

import requests

user, password, redirect = sys.argv[1:4]
CA = "/etc/ssl/certs/ca-certificates.crt"
AUTH, PHOTOS = "https://auth.abdinghoff.org", "https://photos.abdinghoff.org"
web = requests.Session()
web.verify = CA

start = web.post(f"{PHOTOS}/api/oauth/authorize", json={"redirectUri": redirect})
start.raise_for_status()
first = web.post(f"{AUTH}/api/firstfactor", headers={"Origin": AUTH},
                 json={"username": user, "password": password, "keepMeLoggedIn": False})
first.raise_for_status()

url = start.json()["url"]
for _ in range(8):
    r = web.get(url, allow_redirects=False)
    if "Location" not in r.headers:
        print(json.dumps({"stuck": url, "status": r.status_code, "body": r.text[:300]}))
        sys.exit()
    url = requests.compat.urljoin(url, r.headers["Location"])
    if url.startswith(redirect):
        break
query = parse_qs(urlparse(url).query)
out = {"error": query.get("error", [None])[0]}
if "code" in query:
    done = web.post(f"{PHOTOS}/api/oauth/callback", json={"url": url})
    out |= {"status": done.status_code, "body": done.json()}
print(json.dumps(out))
