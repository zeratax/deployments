# Runs in the VM of ./dashboard.nix: signs in at Authelia as a browser does, then asks the dashboard.
#   dashboard-client.py <user or -> <GET|POST> <path> [body] [header=value …]
# Prints {"status": …, "location": …, "body": …}.
import json
import sys

import requests

user, method, path = sys.argv[1:4]
body = sys.argv[4] if len(sys.argv) > 4 else ""
AUTH, PAGE = "https://auth.abdinghoff.org", "https://nas.internal.abdinghoff.org"
web = requests.Session()
web.verify = "/etc/ssl/certs/ca-certificates.crt"
if user != "-":
    web.post(f"{AUTH}/api/firstfactor", headers={"Origin": AUTH},
             json={"username": user, "password": f"{user}s-password", "keepMeLoggedIn": False}).raise_for_status()
headers = {"Origin": PAGE, "Content-Type": "application/json"} if method == "POST" else {"Accept": "text/html"}
headers |= dict(h.split("=", 1) for h in sys.argv[5:])
r = web.request(method, PAGE + path, data=body or None, headers=headers, allow_redirects=False, timeout=240)
try:
    answer = r.json()
except ValueError:
    answer = r.text[:2000]
print(json.dumps({"status": r.status_code, "location": r.headers.get("Location"), "body": answer}))
