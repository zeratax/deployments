# Test script for ./caddy.nix (NixOS VM test driver; `acme`, `ha`, `nas`, `start_all`, `subtest`
# are globals).
import json

SITES = {
    "media.dmnd.sh": 8096,
    "sonarr.dmnd.sh": 8989,
    "radarr.dmnd.sh": 7878,
    "seerr.dmnd.sh": 5055,
    "photos.abdinghoff.org": 2283,
    "paperless.abdinghoff.org": 28981,
    "dav.abdinghoff.org": 5232,
    "auth.abdinghoff.org": 9091,
}
ALL = list(SITES) + ["smart.abdinghoff.org", "nas.internal.abdinghoff.org", "dev.internal.abdinghoff.org"]
WILDCARD = {"dev.internal.abdinghoff.org": "*.dev.internal.abdinghoff.org"}
GATE = "/var/lib/caddy-edge/enabled.caddyfile"
ROOT = "/tmp/pebble-root.pem"

start_all()
acme.wait_for_unit("pebble.service")
acme.wait_for_unit("pebble-challtestsrv.service")
ha.wait_for_unit("fake-ha.service")
nas.wait_for_unit("caddy.service")
nas.wait_for_unit("backends.service")
nas_ip = nas.succeed("ip -4 -o addr show eth1 | awk '{print $4}' | cut -d/ -f1 | grep -v 192.168.178 | head -1").strip()
nas_ip6 = nas.succeed("ip -6 -o addr show eth1 scope global | awk '{print $4}' | cut -d/ -f1 | head -1").strip()
acme_ip = acme.succeed("ip -4 -o addr show eth1 | awk '{print $4}' | cut -d/ -f1 | head -1").strip()


def wan(cmd, host=None):
    """curl from the 'internet' (the acme VM), trusting pebble's root, names pinned to the NAS."""
    res = ""
    for h in ([host] if host else ALL):
        res += f" --resolve {h}:443:{nas_ip} --resolve {h}:80:{nas_ip}"
    return acme.succeed(f"curl -sS --max-time 30 --cacert {ROOT} {res} {cmd}")


with subtest("before the gate: Caddy has no public site, 80/443/8083 stay free (Traefik's)"):
    out = nas.succeed("ss -tlnH")
    for p in (":80 ", ":443 ", ":8083 "):
        assert p not in out, (p, out)
    nas.succeed("test -d /var/lib/caddy-edge && test -z \"$(ls -A /var/lib/caddy-edge)\"")
    assert nas.succeed("systemctl is-active caddy").strip() == "active"
    # The edge logs already exist (tmpfiles), so CrowdSec tails them from its first start.
    nas.succeed("test -f /var/log/caddy/radarr.dmnd.sh.edge.log && test -f /var/log/caddy/http.edge.log")

with subtest("admin API: only Caddy's unix socket (caddy and root), nothing on TCP :2019"):
    assert ":2019 " not in nas.succeed("ss -tlnH")
    nas.fail("curl -s --max-time 5 http://127.0.0.1:2019/config/")
    st = nas.succeed("stat -c '%U %a' /run/caddy /run/caddy/admin.sock").split("\n")
    assert st[:2] == ["caddy 700", "caddy 200"], st
    nas.succeed("curl -sf --unix-socket /run/caddy/admin.sock http://localhost/config/ "
                "| jq -e '.admin.listen == \"unix//run/caddy/admin.sock\"'")
    # Any other local user (a host-network container, a user unit) cannot reach it at all.
    nas.fail("runuser -u nobody -- curl -s --max-time 5 --unix-socket /run/caddy/admin.sock http://localhost/config/")
    # The module's reload (`caddy reload` as caddy) goes over the socket; the gate step below and
    # caddy-cutover.sh rely on it.
    nas.succeed("systemctl reload caddy")

with subtest("one cert per name from the fake CA, each with the token of its zone (photos: dmnd.sh)"):
    for h in ALL:
        # acme-<name> puts a self-signed (minica) placeholder there first; the order replaces it.
        nas.wait_until_succeeds(f"openssl x509 -in /var/lib/acme/{h}/cert.pem -noout -issuer | grep -q Pebble", timeout=300)
        san = nas.succeed(f"openssl x509 -in /var/lib/acme/{h}/cert.pem -noout -ext subjectAltName")
        assert f"DNS:{WILDCARD.get(h, h)}" in san, (h, san)
        mode = nas.succeed(f"stat -c '%U:%G %a' /var/lib/acme/{h}/key.pem").strip()
        assert mode.split(":")[1].startswith("caddy"), (h, mode)
    lego_log = nas.succeed("journalctl -b -u 'acme-order-renew-*' --no-pager")
    assert "ZONE-MISMATCH" not in lego_log, lego_log
    for h in ALL:
        assert f"ZONE-OK present _acme-challenge.{h}." in lego_log, (h, lego_log[-3000:])
    unit = nas.succeed("systemctl cat acme-order-renew-photos.abdinghoff.org.service")
    assert "dmnd-token" in unit and "abdinghoff-token" not in unit, unit
    for h in ALL:
        assert nas.succeed(f"systemctl show -p OnFailure --value acme-order-renew-{h}.service").strip() != "", h
        # reloadServices lives in the acme-postrun script of ExecStartPost.
        nas.succeed(f"grep -q 'try-reload-or-restart caddy.service' $(systemctl show -p ExecStartPost --value acme-order-renew-{h}.service | grep -o '/nix/store/[^ ;]*acme-postrun')")

acme.succeed(f"curl -sk https://localhost:15000/roots/0 > {ROOT}")

with subtest("open the gate (the window's step): 80/443/8083/8123 on IPv4 and IPv6"):
    nas.succeed(f"ln -s /etc/caddy/edge.caddyfile {GATE} && systemctl reload caddy")
    for p in (80, 443, 8083, 8123):
        nas.wait_for_open_port(p)
        out = nas.succeed("ss -tlnH")
        assert f"*:{p} " in out or f"[::]:{p} " in out, (p, out)

with subtest("a site added by a deploy: Caddy's reload comes before its acme unit ran, and still works"):
    # switch-to-configuration reloads changed units before it starts new ones.
    nas.succeed("systemctl stop acme-auth.abdinghoff.org.service && mv /var/lib/acme/auth.abdinghoff.org /tmp/auth-cert")
    nas.succeed("systemctl reload caddy")
    nas.succeed("test -s /var/lib/acme/auth.abdinghoff.org/cert.pem")
    nas.succeed("rm -rf /var/lib/acme/auth.abdinghoff.org && mv /tmp/auth-cert /var/lib/acme/auth.abdinghoff.org && systemctl reload caddy")

with subtest("every route: right backend, Host kept, real client IP, https, HSTS, valid cert"):
    for h, port in SITES.items():
        hdr = wan(f"-D - -o /tmp/body https://{h}/x?y=1", h)
        body = json.loads(acme.succeed("cat /tmp/body"))
        assert body["port"] == port, (h, body)
        assert body["host"] == h and body["path"] == "/x?y=1", (h, body)
        assert body["xff"] == acme_ip, (h, body)
        assert body["xfp"] == "https", (h, body)
        # Exactly one HSTS header, the edge's: the backend's own (a year) is replaced, not added.
        sts = [l for l in hdr.lower().splitlines() if l.startswith("strict-transport-security:")]
        assert sts == ["strict-transport-security: max-age=15552000"], (h, sts)
    # Same over IPv6.
    out = acme.succeed(f"curl -sS --max-time 10 --cacert {ROOT} --resolve sonarr.dmnd.sh:443:[{nas_ip6}] https://sonarr.dmnd.sh/")
    assert json.loads(out)["port"] == 8989, out
    # A spoofed X-Forwarded-For from the internet is replaced, not trusted.
    body = json.loads(wan("-H 'X-Forwarded-For: 1.2.3.4' https://sonarr.dmnd.sh/", "sonarr.dmnd.sh"))
    assert body["xff"] == acme_ip, body
    # Unknown SNI: no certificate at all (Traefik answered with its default cert).
    acme.fail(f"curl -sS --max-time 10 -k --resolve nope.dmnd.sh:443:{nas_ip} https://nope.dmnd.sh/")

with subtest("media: X-Robots-Tag, Range/206, websocket upgrade"):
    hdr = wan("-sD - -o /dev/null https://media.dmnd.sh/", "media.dmnd.sh").lower()
    assert "x-robots-tag: noindex,nofollow,nosnippet,noarchive,notranslate,noimageindex" in hdr, hdr
    hdr = wan("-sD - -o /tmp/part -H 'Range: bytes=1000-1999' https://media.dmnd.sh/big", "media.dmnd.sh").lower()
    assert hdr.startswith("http/2 206") or " 206" in hdr.splitlines()[0], hdr
    assert "content-range: bytes 1000-1999/2097152" in hdr, hdr
    assert acme.succeed("stat -c %s /tmp/part").strip() == "1000"
    assert "content-encoding" not in hdr, hdr
    ws = acme.execute(
        f"curl -sS -i --http1.1 --max-time 5 --cacert {ROOT} --resolve media.dmnd.sh:443:{nas_ip} "
        "-H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' "
        "-H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' https://media.dmnd.sh/socket")[1]
    assert "101" in ws.splitlines()[0] and "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" in ws, ws

with subtest("uploads: a slow one past Traefik's 60 s read timeout, and a big one"):
    acme.succeed("head -c 4000000 /dev/urandom > /tmp/up4m && head -c 150000000 /dev/zero > /tmp/up300m")
    # -T streams the file (--data-binary would hold 150 MB in memory).
    body = json.loads(wan("--max-time 200 --limit-rate 50k -X POST --data-binary @/tmp/up4m https://photos.abdinghoff.org/api/assets", "photos.abdinghoff.org"))
    assert body["received"] == 4000000 and body["port"] == 2283, body
    body = json.loads(wan("--max-time 200 -X POST -T /tmp/up300m https://photos.abdinghoff.org/api/assets", "photos.abdinghoff.org"))
    assert body["received"] == 150000000, body

with subtest("brotli matcher: 403 on the listed host only"):
    code = wan("-o /dev/null -w '%{http_code}' -X POST -H 'Content-Encoding: br' --data x https://seerr.dmnd.sh/api/v1/x", "seerr.dmnd.sh")
    assert code == "403", code
    code = wan("-o /dev/null -w '%{http_code}' -X POST -H 'Content-Encoding: gzip, br' --data x https://seerr.dmnd.sh/api/v1/x", "seerr.dmnd.sh")
    assert code == "403", code
    body = json.loads(wan("-X POST -H 'Content-Encoding: br' --data x https://photos.abdinghoff.org/api/x", "photos.abdinghoff.org"))
    assert body["port"] == 2283 and body["ce"] == "br", body

with subtest(":80: 301 to https for any host (path and query kept), no ACME passthrough to HA"):
    for h in ALL + ["unknown.example"]:
        out = acme.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' -H 'Host: {h}' 'http://{nas_ip}/a/b?c=d'")
        assert out == f"301 https://{h}/a/b?c=d", (h, out)
    for h in ["smart.abdinghoff.org", "media.dmnd.sh"]:
        out = acme.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -H 'Host: {h}' http://{nas_ip}/.well-known/acme-challenge/tok123")
        assert out == "301", (h, out)

with subtest("Home Assistant: 443 -> HA over plain HTTP on 8123 (LAN), Host kept, websockets"):
    body = json.loads(wan("https://smart.abdinghoff.org/api/websocket", "smart.abdinghoff.org"))
    assert body["port"] == 8123 and body["host"] == "smart.abdinghoff.org", body
    assert body["xff"] == acme_ip and body["xfp"] == "https", body
    # The same HA through the edge's :8123 (apps still configured with :8123), with its own log.
    body = json.loads(acme.succeed(
        f"curl -sS --max-time 30 --cacert {ROOT} --resolve smart.abdinghoff.org:8123:{nas_ip} "
        "https://smart.abdinghoff.org:8123/api/websocket"))
    # Plain HTTP upstream: the client's Host passes through unchanged, port included.
    assert body["port"] == 8123 and body["host"] == "smart.abdinghoff.org:8123", body
    assert body["xff"] == acme_ip and body["xfp"] == "https", body
    nas.succeed("test -s /var/log/caddy/smart-8123.edge.log")
    ws = acme.execute(
        f"curl -sS -i --http1.1 --max-time 5 --cacert {ROOT} --resolve smart.abdinghoff.org:443:{nas_ip} "
        "-H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' "
        "-H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' https://smart.abdinghoff.org/api/websocket")[1]
    assert "101" in ws.splitlines()[0] and "X-Echo-Port: 8123" in ws, ws

with subtest("the login's cookie: only the login gets it, no app behind another name"):
    for h in SITES:
        for sent, passed in (("authelia_session=x", ""), ("a=1; authelia_session=x; b=2", "a=1; b=2"), ("authelia_session=x; b=2", "b=2"), ("a=1", "a=1")):
            got = json.loads(wan(f"-H 'Cookie: {sent}' https://{h}/", h))["cookie"]
            assert got == (sent if h == "auth.abdinghoff.org" else passed), (h, sent, got)
    for port in (443, 8123):
        got = acme.succeed(f"curl -sS --max-time 10 --cacert {ROOT} --resolve smart.abdinghoff.org:{port}:{nas_ip} -H 'Cookie: authelia_session=x' https://smart.abdinghoff.org:{port}/")
        assert json.loads(got)["cookie"] == "", got

with subtest("the dashboard's name: 403 for the internet, the login and then its socket for the LAN"):
    h = "nas.internal.abdinghoff.org"
    assert wan(f"-o /dev/null -w '%{{http_code}}' https://{h}/", h) == "403"
    # The stand-in for Authelia lets everyone in; the page itself isn't here, only in ./dashboard.nix.
    out = ha.succeed(f"curl -sk --max-time 10 --interface 192.168.178.50 --resolve {h}:443:192.168.178.161 -o /dev/null -w '%{{http_code}}' https://{h}/")
    assert out == "502", out

with subtest("dev servers: 403 for the internet, by port for the LAN, which never see the login's cookie"):
    def dev(port, path="/", args=""):
        h = f"p{port}.dev.internal.abdinghoff.org"
        return ha.succeed(f"curl -sk --max-time 10 --interface 192.168.178.50 --resolve {h}:443:192.168.178.161 {args} https://{h}{path}")
    h = "p3000.dev.internal.abdinghoff.org"
    assert wan(f"-o /dev/null -w '%{{http_code}}' https://{h}/", h) == "403"
    # The stand-in for Authelia lets everyone in (who: ./sso.py).
    got = json.loads(dev(3000, "/x?y=1", "-H 'Cookie: a=1; authelia_session=x'"))
    assert got["port"] == 3000 and got["path"] == "/x?y=1" and got["host"] == h, got
    assert "authelia_session" not in got["cookie"] and "a=1" in got["cookie"], got
    for port, code in ((2999, "404"), (22, "404"), (30000, "404"), (3001, "502")):
        assert dev(port, args="-o /dev/null -w '%{http_code}'") == code, port

with subtest("Archive Browser's test servers: files from the live archive, read-only, the rest from the VM"):
    def archive(port, path="/", args=""):
        h = f"archive-{port}.dev.internal.abdinghoff.org"
        return ha.succeed(f"curl -sk --max-time 10 --interface 192.168.178.50 --resolve {h}:443:192.168.178.161 {args} https://{h}{path}")
    h = "archive-5180.dev.internal.abdinghoff.org"
    for path in ("/", "/thumbs/1.webp"):
        assert wan(f"-o /dev/null -w '%{{http_code}}' https://{h}{path}", h) == "403"
    cookie = "-H 'Cookie: a=1; authelia_session=x'"
    for path, port in (("/", 5180), ("/api/items", 5180), ("/mediathek", 5180), ("/media/../api/items", 5180),
                       ("/media/a/b.mp4", 8234), ("/display/a.jpg", 8234), ("/thumbs/1.webp", 8234)):
        got = json.loads(archive(5180, path, f"--path-as-is {cookie}"))
        assert got["port"] == port, (path, got)
        assert "authelia_session" not in got["cookie"] and "a=1" in got["cookie"], got
    for method in ("POST", "PUT"):
        assert json.loads(archive(5180, "/media/a", f"-X {method}"))["port"] == 5180, method
    for port, code in ((5179, "404"), (8180, "404"), (5200, "404"), (5181, "502")):
        assert archive(port, args="-o /dev/null -w '%{http_code}'") == code, port

with subtest("zellij :8083: LAN, tailnet and loopback only (403 for the internet)"):
    code = acme.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' http://{nas_ip}:8083/")
    assert code == "403", code
    body = json.loads(ha.succeed("curl -sS --max-time 10 --interface 192.168.178.50 http://192.168.178.161:8083/zj"))
    assert body["port"] == 8082 and body["path"] == "/zj", body
    body = json.loads(nas.succeed("curl -sS --max-time 10 http://127.0.0.1:8083/"))
    assert body["port"] == 8082, body

with subtest("LLDAP's page :8084: LAN and loopback only (403 for the internet)"):
    code = acme.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' http://{nas_ip}:8084/")
    assert code == "403", code
    body = json.loads(ha.succeed("curl -sS --max-time 10 --interface 192.168.178.50 http://192.168.178.161:8084/"))
    assert body["port"] == 17170, body

with subtest("access logs: JSON per site, 0640 caddy, readable by CrowdSec"):
    for f in ["media.dmnd.sh", "smart.abdinghoff.org", "http", "zellij"]:
        path = f"/var/log/caddy/{f}.edge.log"
        st = nas.succeed(f"stat -c '%U:%G %a' {path}").strip()
        assert st == "caddy:caddy 640", (path, st)
        line = nas.succeed(f"tail -1 {path}")
        assert json.loads(line)["request"]["remote_ip"], line
    assert nas.succeed("stat -c %a /var/log/caddy").strip() == "750"

with subtest("CrowdSec: LAPI, bouncer registered, edge logs acquired"):
    nas.wait_for_unit("crowdsec.service")
    nas.wait_for_unit("crowdsec-firewall-bouncer.service")
    bouncers = nas.succeed("cscli bouncers list -o json")
    assert "crowdsec-firewall-bouncer" in bouncers, bouncers
    nas.succeed("ss -tlnH | grep -q '127.0.0.1:8182 '")
    wan("-o /dev/null https://radarr.dmnd.sh/", "radarr.dmnd.sh")
    nas.wait_until_succeeds("cscli metrics show acquisition | grep -q 'radarr.dmnd.sh.edge.log'", timeout=90)
    nas.succeed("ls /etc/crowdsec/parsers/s02-enrich/ | grep -q nixos-generated")
    nas.succeed("grep -Rq '192.168.178.0/24' /etc/crowdsec/parsers/s02-enrich/")
    nas.succeed("grep -q \"IpInRange(Alert.GetValue(), '100.64.0.0/10')\" /etc/crowdsec/profiles.yaml")
    # No alert yet (no scenarios offline): the export still writes a valid, empty list.
    nas.succeed("systemctl start crowdsec-alerts-export.service")
    nas.succeed("jq -e '.alerts == [] and .since == \"7d\"' /var/lib/crowdsec-export/alerts-7d.json")

with subtest("a ban drops the internet client on 80/443/8083 only, never the LAN; lifting it restores access"):
    rules = nas.succeed("iptables -S; ip6tables -S")
    assert rules.count("-A INPUT -p tcp -m multiport --dports 80,443,8083,8123 -j nas-crowdsec") == 2, rules
    nas.succeed(f"cscli decisions add --ip {acme_ip} --duration 10m --reason test")
    acme.wait_until_fails(f"curl -s --max-time 3 -o /dev/null --cacert {ROOT} --resolve radarr.dmnd.sh:443:{nas_ip} https://radarr.dmnd.sh/", timeout=60)
    ha.succeed("curl -s --max-time 5 --interface 192.168.178.50 -o /dev/null http://192.168.178.161:8083/")
    ha.succeed(f"curl -sk --max-time 5 -o /dev/null --resolve radarr.dmnd.sh:443:{nas_ip} https://radarr.dmnd.sh/")
    # Outside the edge ports the banned client still gets through (ssh, SMB, ... stay reachable).
    acme.succeed(f"curl -s --max-time 5 -o /dev/null http://{nas_ip}:9999/")
    # The bouncer hangs its own chain into ours; its DROP rule (the ipset match) lives there.
    chain = nas.succeed("iptables -S nas-crowdsec; ip6tables -S nas-crowdsec")
    assert chain.count("-A nas-crowdsec -j CROWDSEC_CHAIN") == 2, chain
    assert "DROP" in nas.succeed("iptables -S CROWDSEC_CHAIN")
    nas.succeed(f"cscli decisions delete --ip {acme_ip}")
    acme.wait_until_succeeds(f"curl -s --max-time 3 -o /dev/null --cacert {ROOT} --resolve radarr.dmnd.sh:443:{nas_ip} https://radarr.dmnd.sh/", timeout=60)

with subtest("alert export for security-watch: the week's alerts, readable by jonaa and nobody else"):
    EXPORT = "/var/lib/crowdsec-export/alerts-7d.json"
    assert nas.succeed("systemctl is-active crowdsec-alerts-export.timer").strip() == "active"
    # jonaa cannot list them itself (the machine credentials are crowdsec's): the reason for the file.
    nas.fail("runuser -u jonaa -- cscli alerts list -o json")
    # The manual ban above is an alert for the internet client.
    nas.succeed("systemctl start crowdsec-alerts-export.service")
    assert nas.succeed(f"stat -c '%U:%G %a' {EXPORT}").strip() == "crowdsec:crowdsec 640"
    doc = json.loads(nas.succeed(f"runuser -u jonaa -- cat {EXPORT}"))
    assert doc["since"] == "7d" and doc["generated_at"], doc
    assert any(a["source"]["ip"] == acme_ip for a in doc["alerts"]), doc
    nas.fail(f"runuser -u nobody -- cat {EXPORT}")
    # No temp files left behind; a second run replaces the file.
    nas.succeed("systemctl start crowdsec-alerts-export.service")
    assert nas.succeed("ls -A /var/lib/crowdsec-export").split() == ["alerts-7d.json"]

with subtest("the gate survives a Caddy restart; closing it (the rollback) frees 80/443/8083 again"):
    nas.succeed("systemctl restart caddy")
    nas.wait_for_open_port(443)
    wan("-o /dev/null https://dav.abdinghoff.org/", "dav.abdinghoff.org")
    nas.succeed(f"rm {GATE} && systemctl reload caddy")
    nas.wait_until_succeeds("! ss -tlnH | grep -qE ':(80|443|8083|8123) '", timeout=30)
    nas.succeed(f"ln -s /etc/caddy/edge.caddyfile {GATE} && systemctl reload caddy")
    nas.wait_for_open_port(443)
