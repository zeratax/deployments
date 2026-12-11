# Traefik (container) → native Caddy + CrowdSec, Home Assistant behind it (STAGE-B row 3)

Prepared 2026-11-11 against the live box (read-only inventory below), nixpkgs-nas `f4a03c0`:
Caddy 2.11.9, lego 5.5.1, CrowdSec 1.8.1, crowdsec-firewall-bouncer 0.0.38.

**Done 2026-12-05** on nixpkgs-nas `c555305` (lego 5.6.0, CrowdSec 1.8.2): steps 1–8. Staging issued 7 of
8 (smart: LE's secondary validation saw NXDOMAIN once), production all 8. Window: Caddy served 12 s after
Traefik stopped; Traefik and the crowdsec container are stopped with restart `no`. Decisions (Jona): HSTS
1 day for now (`nas.caddy.hstsMaxAge = 86400`), brotli block dropped. Found on the real box and fixed:
the CAPI credentials must live under `data_dir` (the new module's sandbox), `crowdsecurity/syslog-logs`
(+ dateparse/geoip) is needed or no Caddy line passes s00-raw, the script now finds `caddy`/`openssl`
itself, and the VM test needed pebble 2.10's `-dnsserver` and lego's split propagation options.
**Later the same evening:** Home Assistant moved to **plain HTTP on 8123, LAN-only** (Jona): Caddy holds the
only cert and proxies `https://smart.abdinghoff.org` (443) and `https://smart.abdinghoff.org:8123` (the Fritz!Box
now forwards 80 and 8123 to the NAS; the 8123 site keeps companion apps working until they drop the port) to
`http://192.168.178.181:8123`. HA's Let's Encrypt add-on and its Sunday restart are off, so the HTTP-01 passthrough
below (decision 5, step 9) is gone. security-watch and home-briefing were ported to Caddy.

**Step 10, 2026-12-12 (first part):** traefik + crowdsec containers and images removed, Traefik's firewall ports and Paperless trusting the docker range dropped. **The rollback below no longer works.** Still open (Jona): the Traefik/CrowdSec data directories, the inert labels and `traefik` docker network, the gate, the stale `zellij.dmnd.sh` record.

- `./caddy.nix`: Caddy, the ACME certs, the edge sites behind a gate (not imported yet).
- `./crowdsec.nix`: CrowdSec engine + LAPI + firewall bouncer (not imported yet, goes in with caddy.nix).
- `./caddy-cutover.sh`: the window, one phase per call (`preflight`, `prepare-radicale`, `window`,
  `verify`, `rollback --yes`). **Run the script. Do not copy commands out of this file into a shell.**
- `./caddy-secret.sh`: step 1, the two Hetzner tokens into sops (Jona, on surface).
- `tests/caddy.nix` (+ `caddy.py`): the check without secrets or internet.

## How the switch works (and why the window is seconds)

caddy.nix puts the public sites into `/etc/caddy/edge.caddyfile`; the main Caddyfile only has
`import /var/lib/caddy-edge/*.caddyfile`. With the gate directory empty, importing caddy.nix
changes nothing on 80/443/8083: Traefik keeps serving, Caddy keeps only archive-browser's
`http://:5173`, and security.acme orders all certificates in the background (DNS-01 needs no
port). The window is then: stop Traefik → symlink the edge file into the gate → `systemctl reload
caddy`. The rollback is: remove the symlink → reload → start Traefik. The gate is on disk, so it
survives reboots; Traefik's restart policy is set to `no` in the window so it cannot come back and
fight Caddy for the ports. A later change (after the burn-in) drops the gate and the containers.

## Live inventory (2026-11-11, read-only)

Traefik 3.7.17 (`traefik-local`), static config = command-line flags in
`/volume2/docker/traefik/docker-compose.yml`, file provider `config/` (brotli-block, crowdsec,
immich, paperless, zellij), docker provider (labels).

**Routers: 14 enabled, 0 TCP, 0 UDP.** Public ones (all `crowdsec@file`):

| host | backend (Traefik) | backend (Caddy) | cert resolver today | notes |
|---|---|---|---|---|
| media.dmnd.sh | jellyfin 172.20.0.3:8096 (docker) | 127.0.0.1:8096 (published 0.0.0.0) | letsencrypt (dmnd) | `jellyfin-headers`: X-Forwarded-Proto https, X-Robots-Tag; flushinterval 0 |
| sonarr.dmnd.sh | 172.20.0.9:8989 | 127.0.0.1:8989 | letsencrypt | |
| radarr.dmnd.sh | 172.20.0.7:7878 | 127.0.0.1:7878 | letsencrypt | |
| seerr.dmnd.sh | jellyseerr 172.20.0.11:5055 | 127.0.0.1:5055 | letsencrypt | brotli-block |
| photos.abdinghoff.org | native immich via host.docker.internal:2283 (`immich.yml`) | 127.0.0.1:2283 | cert held by **letsencrypt** (dmnd, CNAME delegation); `immich.yml` names letsencrypt-abdinghoff | brotli-block |
| paperless.abdinghoff.org | native paperless via host.docker.internal:28981 (`paperless.yml`) | 127.0.0.1:28981 | letsencrypt-abdinghoff (exec script) | |
| dav.abdinghoff.org | radicale 172.20.0.5:5232, **no published port** | 127.0.0.1:5232 after `prepare-radicale` | letsencrypt-abdinghoff | |
| (entrypoint :8083) | zellij `https://host.docker.internal:8082`, insecureSkipVerify | `https://127.0.0.1:8082`, skip-verify | none (plain HTTP) | `local-only`: 192.168.178.0/24, 100.64.0.0/10, 127.0.0.1 (Caddy adds `::1` and Tailscale's `fd7a:115c:a1e0::/48`, which Traefik never saw as such) |

Internal ones: `web-to-websecure` (any host on :80 → 301 https), `acme-http`, `api@docker`/
`api@internal`/`dashboard` (:8090, `--api.insecure`), `brotli-block` (priority 10000, on
web/websecure/zellij, `(Host(photos) || Host(seerr)) && HeaderRegexp(Content-Encoding, (?i)br)` →
403). Entry points: `:80`, `:443`, `:8080` (dashboard, published as 8090), `:8083`; Traefik
defaults `readTimeout 60s`, `idleTimeout 3m`, `forwardedHeaders` untrusted. Published on 0.0.0.0 and
[::] through docker-proxy.

Unusual, found on the way:
- Docker-label routers without `entrypoints` attach to **all** entrypoints, so media/sonarr/radarr/
  seerr were also served (TLS by SNI) on :8083. Not ported: :8083 is zellij only.
- IPv6 clients reach Traefik through docker-proxy, so Traefik, the CrowdSec plugin and the backends
  saw the docker gateway (172.18/172.20.x.1) instead of the client (167 of the last 20 000 log
  lines), and the plugin trusts X-Forwarded-For from 172.16.0.0/12: an IPv6 client could spoof its
  address past the bouncer. Native Caddy sees every real address.
- Jellyfin's `KnownProxies` is `172.20.0.2`, which is gluetun's address today (Traefik is
  172.20.0.8), so Jellyfin trusts no proxy and logs every remote client as Traefik.
- Traefik's access log `logs/access.log` is 3.5 GB with no rotation.
- 29 recent requests already ask `https://smart.abdinghoff.org` on 443 (404 from Traefik today).
- Stale certs in acme.json: `jellystat.dmnd.sh` (no DNS record), `zellij.dmnd.sh` (a DNS record
  with an old IPv4 `88.130.110.247` and an old IPv6 address: delete it in the zone). Unused
  `letsencrypt-ip` resolver + `acme-ip.json` (empty).
- Stopped containers with Traefik labels: `immich_server`, `paperless` (restart `no`, the native
  cutover rollbacks). The docker provider ignores them while stopped.

**Certificates** (all Let's Encrypt, served today): media/radarr/photos until 2026-12-29, sonarr
2027-01-05, seerr 2026-12-31, paperless 2027-01-31, dav 2026-12-26. HA's own (8123):
`smart.abdinghoff.org` until 2026-12-19, renewal due from ~2026-11-19 (HA add-on, Sundays 04:00).
CAA on both zones: `issue "letsencrypt.org"`.

**DNS** (public, 2026-11-11): media, sonarr, radarr, seerr, photos, paperless, dav → A
`88.130.110.203`, AAAA `<prefix>::155` (the NAS). `smart` → same A, AAAA = HA's own EUI-64 address
(HA's own ddns container keeps it on `end0`, services/ddns.md). `_acme-challenge.photos.abdinghoff.org`
CNAME `_acme-challenge.photos-abdinghoff.dmnd.sh.` (stays). NS for both zones: hydrogen/oxygen/helium.

**Fritz!Box forwards** (read from HA's Fritz integration, the only view without the router login):
TCP 80 → **HA 192.168.178.181:80** ("HTTP-Server", for the Let's Encrypt add-on's HTTP-01), TCP
8123 → HA:8123. 443 → the NAS (not visible there; Traefik answers on the public IP). That is why
"port 80 on the public IP gets no answer": it goes to HA, where nothing listens between add-on runs.

**CrowdSec** container 1.8.1: acquisition = Traefik's access log only; collections traefik,
http-cve, base-http, linux, sshd, whitelist-good-actors; bouncer = Traefik plugin
`maxlerebourg/crowdsec-bouncer-traefik-plugin` v1.4.5, stream mode (6 bouncer registrations, most
stale). CAPI registered, console **not enrolled**. 3 local decisions.

**Home Assistant** (filtered): core 2026.11.0 on 8123, `http:` has `ssl_certificate`/`ssl_key` and
`cors_allowed_origins: "*"`, **no** `use_x_forwarded_for`/`trusted_proxies`, no `ip_bans.yaml`.
`external_url` = `internal_url` = `https://smart.abdinghoff.org:8123`. Let's Encrypt add-on 6.5.0,
`challenge: http`, domain smart.abdinghoff.org, restarted by the "Cert Renewal" automation (Sun 04:00,
then a core restart at ~04:03).

**Who uses `smart.abdinghoff.org:8123`** (all keep working, 8123 is not touched): HA's own
external/internal URL and the companion apps, home-briefing (`wss://…:8123/api/websocket`),
nas-watchdog (default `HA_URL`; its .env sets one, value not read), home-check and the ha-api skill,
netmon's external probe (`/manifest.json`), notify.nix (`ha-url` sops secret, value not read). kaine's
solar scripts and solar-gpu-guard use `https://192.168.178.181:8123` (verification off).

**Who depends on Traefik itself** (Jona follow-ups, not blockers): nas-watchdog's default
`CRITICAL_CONTAINERS` contains `traefik` (preflight refuses while it does); security-watch
`collect.py` reads the routers from `localhost:8090/api` and `expected.json` lists Traefik's
routers/entrypoints (it will report drift: the expected exposure needs Jona's edit, 8090 should
disappear); home-briefing `nashealth.py` probes `http://localhost:8090` as "traefik".

## Decisions

1. **Certificates: security.acme, lego `hetzner`, one cert per name, two credential files.** Two
   Hetzner Cloud projects means two tokens; Traefik could only give one to its `hetzner` provider,
   hence the exec script. security.acme sets `HETZNER_API_TOKEN_FILE` per cert (systemd
   `LoadCredential`), so both zones use the same provider and no script. Cert → token by the zone
   that owns the `_acme-challenge` record: dmnd.sh for the four dmnd names **and photos** (lego
   follows the CNAME into dmnd.sh, as Traefik's `letsencrypt` resolver does today), abdinghoff for
   paperless, dav, smart. Propagation checked against hydrogen/helium (authoritative for both zones:
   no negative cache). One cert per name as today: one failing name never holds the others back.
   `nas.caddy.acme.staging = true` is the default: the first deploy orders from LE staging; the
   window refuses staging/self-signed certs. Caddy does no ACME at all (`auto_https off` stays, it
   is archive-browser's); every site is `https://name` with the cert files, :80 is an explicit
   redirect site (301 like Traefik), HSTS `max-age=15552000` (180 days, no includeSubDomains/preload,
   per host). Lego's renewals reload Caddy; a failing renewal pushes to Jona (`nas.notify`).
2. **Routes 1:1.** Table above. Websockets, Range and streaming are Caddy defaults (no `encode` on
   the edge); Jellyfin gets `flush_interval -1`. No body size limit (as Traefik). Timeouts: only
   `read_header 1m`; Traefik's 60 s `readTimeout` (which also bounds request bodies, so slow uploads
   over 60 s died) is not carried over. Proxy headers: Caddy trusts no incoming `X-Forwarded-*`
   (as Traefik) and sends the real client IP, Proto https and the original Host. Backends that care:
   Immich trusts loopback by default; Paperless `PAPERLESS_TRUSTED_PROXIES` becomes
   `127.0.0.1,::1,172.16.0.0/12` (caddy.nix; the docker range stays for the rollback; this restarts
   the paperless units at the deploy, seconds); Jellyfin needs `KnownProxies` = `172.20.0.1` (docker's
   gateway, what docker-proxy connects from: a Jona step, it is wrong today anyway); Seerr's
   "trust proxy" is off today and stays off; Sonarr/Radarr trust private peers by themselves.
   archive-browser's `http://:5173` is untouched (the test of its own module still passes).
   Containers: through ports published on 127.0.0.1 (Caddy cannot resolve container names, bridge
   IPs are not pinned). Jellyfin, sonarr, radarr, seerr already publish theirs; radicale gets
   `127.0.0.1:5232` through `/volume2/docker/radicale/docker-compose.override.yml`
   (`prepare-radicale`, recreates that one container, Traefik keeps working). No other compose file
   changes.
3. **Brotli block: drop it.** Its own removal condition is met: Immich (native) runs node 24.22.2
   (≥ 24.22.1), Seerr's image node 22.23.4, Paperless python brotli 1.2.1. caddy.nix keeps the matcher
   as `nas.caddy.brotliBlockHosts` (default `[ ]`, tested with seerr) for the day one of them
   regresses, asserts nodejs-slim_24 ≥ 24.22.1 and Paperless' brotli ≥ 1.2.1 at build time, and
   preflight checks the running node of immich-server and jellyseerr.
4. **CrowdSec native** (`crowdsec.nix`): engine + LAPI (127.0.0.1:8182; 8080 is gluetun's) +
   `crowdsec-firewall-bouncer`, reading Caddy's JSON edge logs (`/var/log/caddy/*.edge.log`, 0640,
   read via the caddy group). Rather than keeping the container: the container's only bouncer is the
   Traefik plugin, which goes with Traefik, and a firewall bouncer needs the host anyway. iptables
   mode, not nftables: the NAS firewall is NixOS' iptables backend (iptables-nft) shared with docker;
   the nftables mode needs `networking.nftables.enable`, a firewall migration of its own. The
   bouncer's DROP lives in its own chain `nas-crowdsec`, which INPUT enters only for TCP
   80/443/8083: a ban closes Caddy for that address and nothing else (ssh, SMB, NUT, the LAN ports
   and the replies to the NAS's own outbound connections stay open). LAN-only container ports are
   DNAT'd past INPUT (as before: not covered). The edge log files are created at boot (tmpfiles):
   CrowdSec only tails what its glob matched at start (found in the VM test: files that first
   appear later are never read), and the logs only get written from the window on. Re-enroll: nothing to do, the console was never
   enrolled; the native LAPI registers a new CAPI machine at its first start (signals + community
   blocklist as today) and starts with no local decisions (the container keeps its 3 for the
   rollback). Enrolling later is `services.crowdsec.settings.console.enrollKeyFile` from sops.
   **No LAN/tailnet lockout:** a parser whitelist (192.168.178.0/24, 100.64.0.0/10, loopback,
   fe80::/10, fc00::/7) so no alert can originate from them, a profile filter so no decision is made
   for them, and preflight refuses a window while the LAPI has a decision for a LAN/tailnet IP. The
   LAN's global IPv6 addresses rotate with the prefix and cannot be listed; a stray ban of one only
   closes 80/443/8083 for it (the chain above) and is lifted with `cscli decisions delete --ip …`.
5. **Home Assistant behind Caddy.** `https://smart.abdinghoff.org` (443) → `https://192.168.178.181:8123`
   with `tls_server_name smart.abdinghoff.org`: HA's 8123 serves its Let's Encrypt cert for exactly
   that name, so the upstream hop is verified against the system CAs. No pinned CA, no skip-verify.
   Caddy sets `Host: smart.abdinghoff.org` on that hop (for an https upstream it would otherwise
   send the upstream address). Websockets need nothing extra. **HA must trust the NAS as a proxy** or it answers 400 to everything
   carrying X-Forwarded-For (Jona's step below; preflight probes it; `nas.caddy.homeAssistant.forwardedFor
   = false` is a stopgap that strips the header). 8123 stays HTTPS and port-forwarded (LAN clients,
   the apps, every script). **HA keeps its own cert, renewed exactly as today by HTTP-01**: on :80 the
   NAS passes `smart.abdinghoff.org/.well-known/acme-challenge/*` to HA's :80, so the add-on keeps
   working when the Fritz!Box forwards 80 to the NAS. No token on HA, no cert copying from the NAS
   (both possible later: a DNS-01 add-on config needs a third copy of the abdinghoff token; copying
   needs NAS→HA write access and a core restart per renewal). IPv6: `smart`'s AAAA is HA's own
   address, where nothing listens on 443, so IPv6 clients of the 443 URL fall back to IPv4 (happy
   eyeballs; HA OS has no firewall, a RST is immediate if the Fritz!Box lets it through). To make 443
   work over IPv6 too, later: the NAS publishes `smart` AAAA (::155), HA's ddns stops doing so, and
   the NAS also answers :8123 for v6 clients (a Caddy site `https://smart.abdinghoff.org:8123`) —
   Jona's call, not in this change.
6. **Port 80 → the NAS** (Fritz!Box, Jona): only **after** the window (before it, Traefik on the NAS
   would 301 HA's HTTP-01 challenge to https and HA's renewal would fail), and **back to HA** before
   a Sunday 04:00 if the edge is ever rolled back. Dependency on 5: the challenge passthrough is
   what keeps HA's add-on renewing; the HA config step is independent of it.
7. **Rollback**: `caddy-cutover.sh rollback --yes` (gate out, reload, restart policies back, crowdsec
   + traefik started, waits for Traefik's API). Traefik's container, config, acme.json and logs are
   never touched; the crowdsec container keeps its data. A failed `window` runs the same rollback by
   itself. Not rolled back automatically: the Fritz!Box port 80 (see 6), HA's config (harmless with
   Traefik), Jellyfin's KnownProxies (wrong today anyway), the radicale override (harmless).

## Steps

0. **Jona decides** (see the end): HSTS value, port 80 forward, the HA config change and when to
   restart HA, whether to drop the brotli block (recommended).
1. **Secrets** (surface, repo root): `bash hosts/nas/caddy-secret.sh` → `acme-hetzner-dmnd`,
   `acme-hetzner-abdinghoff` in `secrets/nas.yaml` (checks each token sees its zone via the
   read-only zones API). Own revision.
2. **Import** `./caddy.nix` and `./crowdsec.nix` in `default.nix` (staging stays on), deploy.
   Effects: certs ordered from LE **staging**, native CrowdSec + bouncer start, paperless units
   restart once (trusted proxies), Caddy reloads (archive-browser unaffected). Traefik untouched.
3. **Staging check**: `systemctl list-units 'acme-order-renew-*'` all succeeded, and for each name
   `openssl x509 -in /var/lib/acme/<name>/cert.pem -noout -issuer` says `(STAGING)`. A failure:
   `journalctl -u acme-order-renew-<name>`.
4. **Production**: set `nas.caddy.acme.staging = false;` (default.nix), deploy. Certs are re-ordered
   from production (8 orders, far under LE's limits). `preflight` checks issuer, SAN, ≥ 14 days.
5. `bash hosts/nas/caddy-cutover.sh prepare-radicale` (radicale recreated, a few seconds).
6. **Before the window, Jona**:
   - nas-watchdog: remove `traefik` from `CRITICAL_CONTAINERS` (its `.env`), recreate it.
   - HA: the snippet below, then a core restart (or the Sunday 04:03 one).
   - Jellyfin → Dashboard → Networking → Known proxies: `172.20.0.1` (replaces `172.20.0.2`).
7. In **tmux** (an ssh drop mid-window is caught and rolled back, but do not rely on it):
   `bash hosts/nas/caddy-cutover.sh preflight`, then `… window`.
8. `bash hosts/nas/caddy-cutover.sh verify`; from outside (phone on mobile data): media, photos
   upload, paperless login, dav sync, `https://smart.abdinghoff.org` (443) and `:8123`.
9. **After the window, Jona**: Fritz!Box port 80 → NAS (below); `verify` again (public :80 = 301);
   security-watch `expected.json` + `collect.py` and home-briefing's traefik probe (see inventory).
10. **After a week**: a cleanup change: drop the gate (edge sites into the main Caddyfile), remove
    the traefik/crowdsec containers and their docker.nix ports 8090/8083/80/443, Traefik's labels in
    the compose files, `immich.yml`/`paperless.yml`, the stale `zellij.dmnd.sh` record; narrow
    `PAPERLESS_TRUSTED_PROXIES` to loopback and bind Paperless/Immich to 127.0.0.1.

### HA config (Jona; not applied by anyone else)

> **Superseded the same day: HA now serves plain HTTP on 8123 (no cert), see the top.** It was first done like this,
> **and the YAML below does not work any more:** since HA 2026.8 the `http:` settings live in
> `.storage/http` and YAML keys are ignored. They were set in the UI-equivalent way instead: WebSocket
> `http/config/configure` (the stored config plus `use_x_forwarded_for: true`, `trusted_proxies: [192.168.178.161]`),
> HA restarts itself, then `http/config/promote` within 5 minutes (else it reverts). The `http:` block was removed
> from `configuration.yaml`. In the UI: Settings → System → Network.

Originally planned: in `/config/configuration.yaml`, the existing `http:` block gets two keys (keep the existing ones):

```yaml
http:
  # ... ssl_certificate, ssl_key, cors_allowed_origins as they are ...
  use_x_forwarded_for: true
  trusted_proxies:
    - 192.168.178.161 # the NAS (Caddy connects to HA over IPv4 from this address)
```

`ha core check` first, then restart core. Before the window it changes nothing (no proxy sends
X-Forwarded-For to HA yet). Without it, the 443 route answers 400; 8123 is unaffected either way.
Do not enable `ip_ban_enabled` without it: every proxied failed login would ban the NAS.

### Fritz!Box (Jona; after the window)

Internet → Freigaben → Portfreigaben: the IPv4 forward "HTTP-Server" TCP 80 → change the device
from Home Assistant (192.168.178.181) to the NAS (192.168.178.161), port 80. Keep 8123 → HA and
443 → NAS. IPv6: if HA has an IPv6 pinhole for 80, leave it (Let's Encrypt may validate over IPv6
straight to HA, which still works). Check: `caddy-cutover.sh verify` (public :80 line: 301), and the
next Sunday the add-on log (`Cert not yet due for renewal` or a renewal). **Rollback of the edge
means: forward 80 back to HA before the next Sunday 04:00.**

## Rollback

`bash hosts/nas/caddy-cutover.sh rollback --yes`. Traefik answers again within a few seconds; native
CrowdSec keeps running (harmless: it only sees Caddy's logs). Then the Fritz!Box port 80 back to HA if
it was moved, and `traefik` back into nas-watchdog's list. To retire the attempt entirely: remove
caddy.nix/crowdsec.nix from default.nix (archive-browser's Caddy stays).

## Downtime

The window: `docker stop traefik` (≤ 10 s, usually ~1 s) + a Caddy reload (well under a second,
the certs are already on disk) — expected **under 15 s** for every public site; TLS sessions are
new, websockets (Jellyfin, HA via 443) reconnect. HA on 8123 is not affected at all. The deploy
in step 2 restarts the paperless units once (seconds). Not rehearsed on the real box (the gate step
is proven in the VM test, including close/reopen and a Caddy restart).

## Later: `*.internal.abdinghoff.org` (not built)

Compatible as is: add a cert `security.acme.certs."internal.abdinghoff.org"` with
`extraDomainNames = [ "*.internal.abdinghoff.org" ]` and the abdinghoff credential file (zone
abdinghoff), and LAN vhosts `https://<svc>.internal.abdinghoff.org` that use its files (in the
main Caddyfile, not the edge gate). Needs: DNS A records to LAN IPs (in the Hetzner zone; kaine's
`internal-cert` already issues such names, coordinate or retire it), and the Fritz!Box's DNS-rebind
protection either an exception for `internal.abdinghoff.org` (Heimnetz → Netzwerk → DNS-Rebind-Schutz)
or a local resolver. HA's `https://192.168.178.181:8123` stays the fallback.

## What the VM test proves, and what it cannot

`tests/caddy.nix`: see TESTS.md. Not provable without the real world: the Hetzner tokens against the
real API and lego's hetzner provider writing records (the staging rehearsal, step 3), the CNAME
delegation for photos at Let's Encrypt (staging again), HA's real config and the 400/200 answer
(preflight probes it), the hub content (CrowdSec's caddy parser and scenarios are downloaded at the
first start; the test runs offline with the hub empty and proves acquisition, LAPI, bouncer and
decisions), the Fritz!Box, the real backends' handling of the new proxy addresses, IPv6 from outside.
