# Runs in the VM of ./sso-passkey.nix: adds a passkey for alice, then logs in with it. Prints JSON.
import json
import re
import secrets
import time
from urllib.parse import urlencode

import requests
from playwright.sync_api import sync_playwright

AUTH = "https://auth.abdinghoff.org"
BACK = "https://app.abdinghoff.org/callback"
APP = f"{AUTH}/api/oidc/authorization?" + urlencode({
    "client_id": "app", "redirect_uri": BACK, "response_type": "code", "scope": "openid profile",
    "state": secrets.token_urlsafe(16), "code_challenge": "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", "code_challenge_method": "S256"})
out = {}


def mailed_code():
    for _ in range(40):
        got = requests.get("http://127.0.0.1:8025/api/v1/messages").json()["messages"]
        if got:
            text = requests.get("http://127.0.0.1:8025/api/v1/message/latest").json()["Text"]
            return re.findall(r"^\s*([A-Z0-9]{8})\s*$", text, re.M)[0]
        time.sleep(0.5)
    raise SystemExit("no mail")


def picture(p, name):
    p.wait_for_timeout(1500)
    p.screenshot(path=f"/tmp/pictures/{name}.png")


with sync_playwright() as pw:
    browser = pw.chromium.launch(args=["--no-sandbox"])
    context = browser.new_context(ignore_https_errors=True, viewport={"width": 700, "height": 900})
    # Some browsers do not say whether a new key can log in without a user name (credProps.rk). Neither here.
    context.add_init_script("""
        const create = navigator.credentials.create.bind(navigator.credentials);
        navigator.credentials.create = async (options) => {
            const made = await create(options);
            made.getClientExtensionResults = () => ({});
            return made;
        };
    """)
    p = context.new_page()
    p.set_default_timeout(20000)
    cdp = context.new_cdp_session(p)
    cdp.send("WebAuthn.enable")
    cdp.send("WebAuthn.addVirtualAuthenticator", {"options": {
        "protocol": "ctap2", "ctap2Version": "ctap2_1", "transport": "internal", "hasResidentKey": True,
        "hasUserVerification": True, "isUserVerified": True, "automaticPresenceSimulation": True}})
    try:
        p.goto(AUTH, wait_until="networkidle")
        p.fill("#username-textfield", "alice")
        p.fill("#password-textfield", "alices-password")
        p.click("#sign-in-button")
        p.wait_for_timeout(2500)
        p.goto(f"{AUTH}/settings/two-factor-authentication", wait_until="networkidle")
        p.click("#webauthn-credential-add")
        p.fill("#one-time-code", mailed_code())
        p.click("#dialog-verify")
        p.fill("#webauthn-credential-description", "virtual")
        p.click("#dialog-next")
        p.wait_for_timeout(3000)
        picture(p, "added")
        out["added"] = "virtual" in p.inner_text("body")

        for name, start in (("page", AUTH), ("app", APP), ("app-again", APP)):
            if name != "app-again":  # that one finds the session of the one before
                context.clear_cookies()
            p.goto(start, wait_until="networkidle")
            if name != "app-again":
                p.click("#passkey-sign-in-button")
                p.wait_for_timeout(5000)
            picture(p, name)
            out[name] = {"url": p.url.split("?")[0], "code": "code=" in p.url, "text": p.inner_text("body")[:200]}
        # At once, without a cookie and before the page has settled, as in a fresh sheet of a phone app.
        out["hasty"] = []
        for _ in range(8):
            context.clear_cookies()
            p.goto(APP, wait_until="commit")
            p.click("#passkey-sign-in-button")
            try:
                p.wait_for_url(BACK + "**", timeout=8000)
                out["hasty"].append("ok")
            except Exception:
                out["hasty"].append(p.inner_text("body")[:120])
    except Exception as e:
        out["error"] = str(e)[:600]
        picture(p, "error")
        out["ids"] = p.evaluate("[...document.querySelectorAll('button[id],input[id]')].map(e => e.id)")
        out["text"] = p.inner_text("body")[:600]
        out["url"] = p.url
    print(json.dumps(out))
    browser.close()
