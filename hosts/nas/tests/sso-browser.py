# Runs in the VM of ./sso-jellyfin.nix: a person at Jellyfin's web page in Chromium.
#   sso-browser.py login <user> <password>    click the button, log in at Authelia; prints JSON
#   sso-browser.py pictures <directory> <before|after>    the login page on desktop and phone (Jellyfin's
#                                             login page is dark whatever the browser asks for)
import json
import sys

from playwright.sync_api import TimeoutError, sync_playwright

WEB = "https://media.dmnd.sh/web/"
BUTTON = "Mit abdinghoff.org anmelden"
what, *args = sys.argv[1:]


def page(browser, button=True, **options):
    p = browser.new_context(ignore_https_errors=True, locale="de-DE", **options).new_page()
    p.goto(WEB, wait_until="networkidle")
    p.wait_for_selector(f"text={BUTTON}" if button else "#txtManualName", state="visible", timeout=60000)
    return p


with sync_playwright() as pw:
    browser = pw.chromium.launch(args=["--no-sandbox"])
    if what == "pictures":
        for device, size in (("desktop", (1280, 800)), ("phone", (390, 844))):
            p = page(browser, args[1] == "after", viewport={"width": size[0], "height": size[1]})
            p.wait_for_timeout(1500)
            if args[1] == "after":  # one of the buttons: same box and colour as Quick Connect's, right above it
                box, quick = p.locator(f"button:has-text('{BUTTON}')"), p.locator(".btnQuick")
                a, b = box.bounding_box(), quick.bounding_box()
                colour = "e => getComputedStyle(e).backgroundColor"
                assert abs(a["x"] - b["x"]) < 1 and abs(a["width"] - b["width"]) < 1 and abs(a["height"] - b["height"]) < 1, (a, b)
                assert 0 < b["y"] - a["y"] - a["height"] < 15 and box.evaluate(colour) == quick.evaluate(colour), (a, b)
            p.screenshot(path=f"{args[0]}/{args[1]}-{device}.png")
    else:
        user, password = args
        p = page(browser, viewport={"width": 1280, "height": 800})
        p.click(f"text={BUTTON}")
        assert len(p.context.pages) == 1, "a new tab"
        p.fill("#username-textfield", user)
        p.fill("#password-textfield", password)
        p.click("#sign-in-button")
        out = {"signed_in": False}
        try:
            p.wait_for_url("**/web/**", timeout=30000)
            p.wait_for_function("(localStorage.getItem('jellyfin_credentials') || '').includes('AccessToken')", timeout=30000)
            server = json.loads(p.evaluate("localStorage.getItem('jellyfin_credentials')"))["Servers"][0]
            p.wait_for_selector(".homePage, #indexPage", timeout=30000)
            out = {"signed_in": True, "token": server["AccessToken"], "user": server["UserId"]}
        except TimeoutError:
            out["text"] = p.inner_text("body")[:400]
            p.screenshot(path=f"/tmp/pictures/refused-{user}.png")
        print(json.dumps(out | {"url": p.url}))
    browser.close()
