"""Before every start of Jellyfin, as its user: the SSO plugin, its settings and the login button.

Arguments: Jellyfin's data directory, the unpacked plugin, its version. The client secret is the
credential `oidc-secret`. See ./sso-jellyfin.nix.
"""
import os
import shutil
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

data, plugin, version = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
secret = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "oidc-secret").read_text().strip()
XSI, XSD = "http://www.w3.org/2001/XMLSchema-instance", "http://www.w3.org/2001/XMLSchema"
ET.register_namespace("xsi", XSI)
ET.register_namespace("xsd", XSD)

PROVIDER = "authelia"
# Always the public address: the redirect address registered with Authelia is there. A form, because
# Jellyfin's page opens links in a new tab.
BUTTON = (
    f'<form action="https://media.dmnd.sh/sso/OID/start/{PROVIDER}">'
    '<button class="raised cancel block emby-button">Mit abdinghoff.org anmelden</button></form>'
)
# Jellyfin shows the button in its login disclaimer, below its own buttons and with a gap. This puts it
# first among them, as wide as they are. (Jellyfin removes style attributes, so custom CSS it is.)
CSS_START, CSS_END = "/* sso-jellyfin.nix: login button */", "/* sso-jellyfin.nix: end */"
CSS = f"""{CSS_START}
#loginPage .readOnlyContent {{ display: flex; flex-direction: column; }}
#loginPage .loginDisclaimerContainer {{ order: -1; margin: 0; }}
#loginPage .loginDisclaimer, #loginPage .loginDisclaimer form {{ width: 100%; margin: 0; }}
{CSS_END}"""
SETTINGS = {
    "OidEndpoint": "https://auth.abdinghoff.org",
    "OidClientId": "jellyfin",
    "OidSecret": secret,
    "Enabled": "true",
    "EnableAuthorization": "false",  # admin rights and libraries are not the plugin's
    "EnableAllFolders": "false",
    "PreserveAdminPermissions": "true",
    "EnableFolderRoles": "false",
    "EnableLiveTvRoles": "false",
    "EnableLiveTv": "true",  # set at every login whatever EnableAuthorization says: Jellyfin's default
    "EnableLiveTvManagement": "false",
    "OverrideDefaultScopes": "false",
    "SchemeOverride": "https",
    "DefaultUsernameClaim": "preferred_username",
    "DisableHttps": "false",
    "DisablePushedAuthorization": "true",
    "DoNotValidateEndpoints": "false",
    "DoNotValidateIssuerName": "false",
    "DoNotLoadProfile": "false",
}


def write(path, root):
    """Replace the file in one step, readable by Jellyfin only."""
    path.parent.mkdir(parents=True, exist_ok=True)
    ET.indent(root)
    part = path.with_name(path.name + ".part")
    part.unlink(missing_ok=True)
    with os.fdopen(os.open(part, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as f:
        ET.ElementTree(root).write(f, encoding="utf-8", xml_declaration=True)
    part.replace(path)


def install():
    target = data / "plugins" / f"SSO Authentication_{version}"
    for old in (data / "plugins").glob("SSO Authentication_*"):
        shutil.rmtree(old)
    target.mkdir(parents=True)
    for f in plugin.iterdir():
        shutil.copyfile(f, target / f.name)  # not the store's read-only mode: Jellyfin updates meta.json


def settings():
    path = data / "plugins/configurations/SSO-Auth.xml"
    links = None
    if path.exists():
        for item in ET.parse(path).getroot().iterfind("OidConfigs/item"):
            if item.findtext("key/string") == PROVIDER:
                links = item.find("value/PluginConfiguration/CanonicalLinks")
    root = ET.Element("PluginConfiguration")
    ET.SubElement(root, "SamlConfigs")
    item = ET.SubElement(ET.SubElement(root, "OidConfigs"), "item")
    ET.SubElement(ET.SubElement(item, "key"), "string").text = PROVIDER
    provider = ET.SubElement(ET.SubElement(item, "value"), "PluginConfiguration")
    for name, value in SETTINGS.items():
        ET.SubElement(provider, name).text = value
    # Who has logged in as whom: the plugin's own record, kept.
    provider.append(links if links is not None else ET.Element("CanonicalLinks"))
    write(path, root)


def button():
    path = data / "config/branding.xml"
    root = ET.parse(path).getroot() if path.exists() else ET.Element("BrandingOptions")
    # The custom CSS is shared: with the admin's own, and with media-vote's block.
    css = root.findtext("CustomCss") or ""
    if CSS_START in css and CSS_END in css:
        css = css[:css.index(CSS_START)] + css[css.index(CSS_END) + len(CSS_END):]
    for name, text in (("LoginDisclaimer", BUTTON), ("CustomCss", (css.rstrip() + "\n" + CSS).lstrip())):
        element = root.find(name)
        if element is None:
            element = ET.SubElement(root, name)
        element.text = text
    write(path, root)


install()
settings()
button()
