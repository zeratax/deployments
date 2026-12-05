#!/usr/bin/env bash
# Traefik (container) -> native Caddy (./caddy.nix) + CrowdSec (./crowdsec.nix), the in-window part
# of ./CADDY-CUTOVER.md. Run as root on the NAS from a checkout of this repo, AFTER the deploy that
# imports caddy.nix + crowdsec.nix with production certificates (runbook steps 1-4):
#
#   bash hosts/nas/caddy-cutover.sh preflight          # read-only, any time before the window
#   bash hosts/nas/caddy-cutover.sh prepare-radicale   # once, before the window: radicale on 127.0.0.1:5232
#   bash hosts/nas/caddy-cutover.sh window             # preflight, then the switch (reverts itself on failure)
#   bash hosts/nas/caddy-cutover.sh verify             # after the window, read-only
#   bash hosts/nas/caddy-cutover.sh rollback --yes     # back to Traefik
#
# One phase per invocation. The switch itself is: stop Traefik, link the edge Caddyfile into the
# gate, reload Caddy. Traefik's container, config, certs and the crowdsec container stay as they
# are (stopped, restart policy `no`), so the rollback is the same three steps backwards.
set -Eeuo pipefail

# Neither caddy nor openssl is on the NAS's PATH (found in the 2026-12-05 window): the running
# Caddy's own binary first (runuser -u caddy would otherwise trip over root's profile dirs), and
# openssl from nixpkgs.
if ! command -v caddy >/dev/null; then
  cb=$(systemctl show -p ExecStart --value caddy.service | grep -oE '/nix/store/[^ ;]+/bin/caddy' | head -n1)
  [ -n "$cb" ] && PATH="${cb%/caddy}:$PATH"
fi
if ! command -v openssl >/dev/null; then
  ob=$(nix-shell -p openssl --run 'command -v openssl' 2>/dev/null | tail -n1)
  [ -n "$ob" ] && PATH="${ob%/openssl}:$PATH"
fi
export PATH

W=/volume2/tmp/caddy-cutover
EDGE=/etc/caddy/edge.caddyfile
GATE_DIR=/var/lib/caddy-edge
GATE=$GATE_DIR/enabled.caddyfile
RADICALE=/volume2/docker/radicale
RADICALE_OVERRIDE=$RADICALE/docker-compose.override.yml
WATCHDOG=/volume2/docker/nas-watchdog/watchdog.py
HA=192.168.178.181
NAS_LAN=192.168.178.161
CONTAINERS=(traefik crowdsec)
LAPI=127.0.0.1:8182
# Every public name and its loopback backend (caddy.nix `sites`; smart is checked separately).
declare -A BACKEND=(
  [media.dmnd.sh]=8096
  [sonarr.dmnd.sh]=8989
  [radarr.dmnd.sh]=7878
  [seerr.dmnd.sh]=5055
  [photos.abdinghoff.org]=2283
  [paperless.abdinghoff.org]=28981
  [dav.abdinghoff.org]=5232
)
NAMES=("${!BACKEND[@]}" smart.abdinghoff.org)
MIN_CERT_DAYS=14

FAIL_HOOK=true
die() {
  echo "STOP: $*" >&2
  "$FAIL_HOOK"
  exit 1
}
# Only in the main shell (set -E also fires it inside $(...)), and always ends the script: the hook
# (to_traefik) turns errexit off, so returning from the trap would carry on after a rollback.
# shellcheck disable=SC2154
trap 'rc=$?; [ "$BASHPID" = "$$" ] || exit $rc; echo "STOP: a step failed (line $LINENO). See CADDY-CUTOVER.md (Rollback)." >&2; "$FAIL_HOOK"; exit 1' ERR
note() { echo "-- $*"; }
warn() { echo "WARN: $*" >&2; }

[ "$(id -u)" = 0 ] || die "run as root"

# Bounded wait: wait_for <seconds> <description> <command...>
wait_for() {
  local secs=$1 what=$2 i
  shift 2
  for ((i = 0; i < secs; i++)); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  echo "timed out after ${secs}s: $what" >&2
  return 1
}

# Who listens on a TCP port (process names), "" if nobody.
listener() { ss -tlnpH "sport = :$1" | grep -oE '\(\("[^"]+"' | tr -d '("' | sort -u | tr '\n' ' '; }
caddy_owns() { local p; for p in 80 443 8083; do [[ "$(listener $p)" == "caddy " ]] || return 1; done; }
ports_free() { local p; for p in 80 443 8083; do [ -z "$(listener $p)" ] || return 1; done; }
traefik_answers() { [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:8090/api/version)" = 200 ]; }

# The cert Caddy (or Traefik) presents for a name on this host, verified against the system CAs.
# 000 when the connection or the verification fails (curl's non-zero exit is not an error here).
https_code() { curl -s -m 10 -o /dev/null -w '%{http_code}' --resolve "$1:443:127.0.0.1" "https://$1${2:-/}" || true; }

cert_ok() {
  local h=$1 f=/var/lib/acme/$1/cert.pem issuer end
  [ -s "$f" ] || { echo "$h: no $f"; return 1; }
  issuer=$(openssl x509 -in "$f" -noout -issuer)
  case "$issuer" in
    *STAGING* | *minica* | *Pebble*) echo "$h: issuer is not production Let's Encrypt ($issuer)"; return 1 ;;
    *"Let's Encrypt"*) ;;
    *) echo "$h: unexpected issuer ($issuer)"; return 1 ;;
  esac
  openssl x509 -in "$f" -noout -ext subjectAltName | grep -q "DNS:$h\b" || { echo "$h: SAN does not cover it"; return 1; }
  openssl x509 -in "$f" -noout -checkend $((MIN_CERT_DAYS * 86400)) >/dev/null || { echo "$h: expires within $MIN_CERT_DAYS days"; return 1; }
  end=$(openssl x509 -in "$f" -noout -enddate | cut -d= -f2)
  echo "$h: ok, until $end"
}

# Does the edge file block Brotli bodies for this site? (its `https://<host> {` block has @brotli)
blocked() { awk -v h="https://$1 {" '$0 == h {in_site = 1; next} /^}/ {in_site = 0} in_site && /@brotli/ {found = 1} END {exit !found}' "$EDGE"; }

node_at_least() { [ "$(printf '%s\n' "$1" "${2#v}" | sort -V | head -1)" = "$1" ]; }

preflight() {
  note "preflight (read-only)"
  [ -s "$EDGE" ] || die "$EDGE missing: deploy with caddy.nix imported first (runbook step 4)"
  [ -d "$GATE_DIR" ] || die "$GATE_DIR missing (caddy.nix tmpfiles)"
  [ ! -e "$GATE" ] || die "$GATE exists: the edge is already enabled (verify, or rollback --yes)"
  [ -z "$(ls -A "$GATE_DIR")" ] || die "$GATE_DIR is not empty: $(ls -A "$GATE_DIR")"
  systemctl is-active --quiet caddy.service || die "caddy.service is not active"

  note "certificates (production Let's Encrypt, >= $MIN_CERT_DAYS days)"
  local h bad=0
  for h in "${NAMES[@]}"; do cert_ok "$h" || bad=1; done
  [ "$bad" = 0 ] || die "certificates not ready (nas.caddy.acme.staging = false deployed? journalctl -u 'acme-order-renew-*')"
  # As the caddy user: proves Caddy can read every key and the edge file loads with the real certs.
  # (Provisioning opens the edge log files, so this creates them empty, as caddy, 0640.)
  local vout
  vout=$(cd /var/lib/caddy && HOME=/var/lib/caddy runuser -u caddy -g caddy -- caddy validate --adapter caddyfile --config "$EDGE" 2>&1) \
    || { printf "%s\n" "$vout" | tail -20 >&2; die "caddy validate of $EDGE failed (as user caddy)"; }

  note "ports: Traefik holds 80/443/8083 now, nothing else"
  local p l
  for p in 80 443 8083; do
    l=$(listener $p)
    [[ "$l" == "docker-proxy " ]] || die "port $p is held by '${l:-nobody}', expected Traefik's docker-proxy"
  done
  [ "$(docker inspect -f '{{.State.Running}}' traefik 2>/dev/null)" = true ] || die "container traefik is not running"
  traefik_answers || die "Traefik's API on :8090 does not answer"

  note "backends on loopback"
  for h in "${!BACKEND[@]}"; do
    p=${BACKEND[$h]}
    if ! curl -s -m 5 -o /dev/null "http://127.0.0.1:$p/"; then
      if [ "$h" = dav.abdinghoff.org ] && [ ! -e "$RADICALE_OVERRIDE" ]; then
        die "radicale is not on 127.0.0.1:5232: run 'prepare-radicale' first"
      fi
      die "$h: nothing answers on 127.0.0.1:$p"
    fi
  done
  # HA: its own TLS on 8123, verified under the name Caddy will expect (tls_server_name).
  curl -s -m 10 -o /dev/null --resolve "smart.abdinghoff.org:8123:$HA" https://smart.abdinghoff.org:8123/manifest.json \
    || die "HA does not answer https://smart.abdinghoff.org:8123 at $HA with a valid cert"
  # Does HA accept X-Forwarded-For from the NAS? 400 = use_x_forwarded_for/trusted_proxies missing.
  local hacode
  hacode=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -H 'X-Forwarded-For: 192.0.2.1' \
    --resolve "smart.abdinghoff.org:8123:$HA" https://smart.abdinghoff.org:8123/manifest.json || true)
  if [ "$hacode" != 200 ]; then
    warn "HA answers $hacode to a forwarded request from $NAS_LAN: its http: config lacks use_x_forwarded_for/trusted_proxies (runbook, HA step). https://smart.abdinghoff.org (443) will answer 400 until then; :8123 is unaffected."
  fi

  note "Node2Shell (CVE-2026-111497): brotliBlockHosts is empty, so both must be fixed"
  local v pid
  if blocked photos.abdinghoff.org; then
    note "   photos: Brotli blocked at the edge"
  else
    pid=$(systemctl show -p MainPID --value immich-server.service)
    v=$("$(dirname "$(readlink "/proc/$pid/exe" || true)")/node" -v 2>/dev/null || true)
    node_at_least 24.22.1 "$v" || die "immich-server runs node '${v:-?}' (< 24.22.1): put photos.abdinghoff.org into nas.caddy.brotliBlockHosts"
  fi
  if blocked seerr.dmnd.sh; then
    note "   seerr: Brotli blocked at the edge"
  else
    v=$(docker exec jellyseerr node -v </dev/null 2>/dev/null || true)
    node_at_least 22.23.4 "$v" || die "jellyseerr runs node '${v:-?}' (< 22.23.4): put seerr.dmnd.sh into nas.caddy.brotliBlockHosts"
  fi

  note "CrowdSec native up, its bouncer in INPUT"
  systemctl is-active --quiet crowdsec.service || die "crowdsec.service (native) is not active"
  systemctl is-active --quiet crowdsec-firewall-bouncer.service || die "crowdsec-firewall-bouncer.service is not active"
  [ -n "$(ss -tlnH "src $LAPI")" ] || die "the native LAPI is not on $LAPI"
  # crowdsec.nix: INPUT jumps to nas-crowdsec for 80/443/8083/8123 only, the bouncer's rule sits in there.
  local ipt
  for ipt in iptables ip6tables; do
    ipt=$($ipt -S 2>/dev/null || true)
    grep -q -- '-A INPUT .*--dports 80,443,8083,8123 -j nas-crowdsec' <<<"$ipt" || die "no INPUT jump to nas-crowdsec for 80,443,8083,8123 ($ipt)"
    grep -qiE -- '^-A nas-crowdsec .*crowdsec' <<<"$ipt" || die "the bouncer has no rule in nas-crowdsec"
  done
  # Never the LAN: no active decision for a LAN / tailnet address.
  local dec
  dec=$(cscli decisions list -o raw 2>/dev/null || true)
  if grep -qE ',(Ip|ip):(192\.168\.178\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|f[cd]|fe80)' <<<"$dec"; then
    die "the native LAPI has a decision for a LAN/tailnet address: cscli decisions list"
  fi

  note "nas-watchdog must not alarm about the stopped traefik container"
  local crit
  crit=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' nas-watchdog 2>/dev/null | sed -n 's/^CRITICAL_CONTAINERS=//p' || true)
  [ -n "$crit" ] || crit=$(grep -A2 'CRITICAL_CONTAINERS' "$WATCHDOG" | tr -d ' \n' || true)
  ! grep -qw traefik <<<"$crit" || die "nas-watchdog lists traefik as CRITICAL (runbook: before the window)"
  note "preflight OK"
}

prepare_radicale() {
  note "radicale: publish 5232 on loopback (compose override), recreate the container"
  if curl -s -m 5 -o /dev/null http://127.0.0.1:5232/; then note "already answers on 127.0.0.1:5232"; return; fi
  [ -e "$RADICALE/docker-compose.yml" ] || die "$RADICALE/docker-compose.yml not found"
  [ ! -e "$RADICALE_OVERRIDE" ] || die "$RADICALE_OVERRIDE exists but 5232 does not answer: look at it by hand"
  local svc
  svc=$(cd "$RADICALE" && docker compose config --services)
  [ "$svc" = radicale ] || die "expected exactly one compose service 'radicale', got: $svc"
  cat >"$RADICALE_OVERRIDE.new" <<'YAML'
# caddy-cutover.sh prepare-radicale: native Caddy reaches radicale here (it cannot resolve
# container names). Traefik keeps using the traefik network. Remove together with Traefik's labels.
services:
  radicale:
    ports:
      - "127.0.0.1:5232:5232"
YAML
  chown --reference="$RADICALE/docker-compose.yml" "$RADICALE_OVERRIDE.new"
  mv "$RADICALE_OVERRIDE.new" "$RADICALE_OVERRIDE"
  (cd "$RADICALE" && docker compose up -d --pull never --no-deps radicale)
  wait_for 60 "radicale on 127.0.0.1:5232" curl -s -m 3 -o /dev/null http://127.0.0.1:5232/ \
    || die "radicale does not answer on 127.0.0.1:5232 (docker logs radicale)"
  [ "$(https_code dav.abdinghoff.org)" -lt 500 ] || warn "dav.abdinghoff.org through Traefik answers >= 500"
  note "radicale OK on 127.0.0.1:5232 (and still through Traefik)"
}

save_policies() {
  install -d -m 700 "$W"
  local c
  for c in "${CONTAINERS[@]}"; do
    printf '%s %s\n' "$c" "$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$c")"
  done >"$W/restart-policies.txt"
}

# Back to Traefik. Used by window's failure hook and by rollback. Never fails itself.
to_traefik() {
  trap - ERR
  set +e
  rm -f "$GATE"
  systemctl reload caddy.service
  wait_for 30 "80/443/8083 released by caddy" ports_free
  local c pol
  for c in "${CONTAINERS[@]}"; do
    pol=$(awk -v c="$c" '$1 == c {print $2}' "$W/restart-policies.txt" 2>/dev/null)
    docker update --restart="${pol:-unless-stopped}" "$c" >/dev/null
  done
  docker start crowdsec traefik >/dev/null
  if wait_for 60 "Traefik's API" traefik_answers; then
    echo "Traefik is serving again (ports: 80 '$(listener 80)', 443 '$(listener 443)')." >&2
  else
    echo "Traefik did NOT come back within 60 s: docker logs traefik; ports 80 '$(listener 80)' 443 '$(listener 443)'" >&2
  fi
}

window_failed() {
  echo "The window failed: reverting to Traefik." >&2
  to_traefik
  exit 1
}

window() {
  preflight
  install -d -m 700 "$W"
  local t0 h code bad=0
  save_policies
  FAIL_HOOK=window_failed
  # A dropped ssh session or Ctrl-C between "Traefik stopped" and "Caddy serves" must not leave
  # nothing serving (Traefik's restart policy is already `no` by then). Run the window in tmux.
  trap 'echo "STOP: interrupted." >&2; "$FAIL_HOOK"; exit 1' INT TERM HUP
  t0=$(date +%s)

  note "1. Traefik stops (restart policies -> no, recorded in $W/restart-policies.txt)"
  docker update --restart=no "${CONTAINERS[@]}" >/dev/null
  docker stop -t 10 traefik >/dev/null
  wait_for 20 "80/443/8083 released by Traefik" ports_free || die "ports still held after stopping traefik"

  note "2. edge on: link into the gate, reload Caddy"
  ln -s "$EDGE" "$GATE"
  systemctl reload caddy.service || die "caddy reload failed (journalctl -u caddy)"
  wait_for 30 "caddy on 80/443/8083" caddy_owns || die "caddy does not hold 80/443/8083"
  note "   serving after $(($(date +%s) - t0)) s"

  note "3. smoke test through Caddy (certs verified, any answer < 500)"
  for h in "${!BACKEND[@]}"; do
    code=$(https_code "$h")
    echo "   $h: $code"
    [ "$code" != 000 ] && [ "$code" -lt 500 ] || bad=1
  done
  code=$(https_code smart.abdinghoff.org /manifest.json)
  echo "   smart.abdinghoff.org (HA via 443): $code"
  [ "$code" = 200 ] || warn "HA through 443 answers $code (400: HA's trusted_proxies step is missing). 8123 is unaffected."
  code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H 'Host: media.dmnd.sh' http://127.0.0.1/)
  [ "$code" = 301 ] || bad=1
  echo "   :80 redirect: $code"
  [ "$bad" = 0 ] || die "a public site does not answer through Caddy"

  # From here on the edge is live and verified: nothing below may revert it.
  trap - ERR INT TERM HUP
  FAIL_HOOK=true
  note "4. the crowdsec container stops (it only fed Traefik's bouncer plugin)"
  docker stop -t 20 crowdsec >/dev/null || warn "docker stop crowdsec failed: stop it by hand (the edge stays on Caddy)"
  note "OK: Caddy serves the edge, $(($(date +%s) - t0)) s after Traefik stopped. Now: verify, then the Jona steps (runbook)."
}

verify() {
  # Read-only and diagnostic: report every probe, never stop at a failing one.
  trap - ERR
  set +e +o pipefail
  note "verify (read-only)"
  echo "gate: $(readlink "$GATE" || echo 'NOT LINKED')"
  echo "listeners: 80 '$(listener 80)' 443 '$(listener 443)' 8083 '$(listener 8083)'"
  local h
  for h in "${NAMES[@]}"; do
    printf '%-26s %s  ' "$h" "$(https_code "$h" /)"
    echo | openssl s_client -connect 127.0.0.1:443 -servername "$h" 2>/dev/null | openssl x509 -noout -issuer -enddate 2>/dev/null | tr '\n' ' '
    echo
  done
  echo "HA via 443 /manifest.json: $(https_code smart.abdinghoff.org /manifest.json)"
  echo ":80 media redirect: $(curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' -H 'Host: media.dmnd.sh' 'http://127.0.0.1/x?y')"
  echo ":80 HA challenge path -> HA: $(curl -s -m 5 -o /dev/null -w '%{http_code}' -H 'Host: smart.abdinghoff.org' http://127.0.0.1/.well-known/acme-challenge/probe) (404 from HA's side is fine; 301 is not)"
  echo ":8083 from loopback: $(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:8083/) (502 while zellij web is not running)"
  # Through the Fritz!Box (hairpin to the public IPv4), like a client outside would.
  local pub
  pub=$(getent ahostsv4 media.dmnd.sh | awk '{print $1; exit}')
  if [ -n "$pub" ]; then
    for h in media.dmnd.sh photos.abdinghoff.org smart.abdinghoff.org; do
      echo "public $h via $pub:443: $(curl -s -m 10 -o /dev/null -w '%{http_code}' --resolve "$h:443:$pub" "https://$h/")"
    done
    echo "public :80 via $pub: $(curl -s -m 10 -o /dev/null -w '%{http_code} %{redirect_url}' --resolve "media.dmnd.sh:80:$pub" http://media.dmnd.sh/) (000 until the Fritz!Box forwards 80 to the NAS)"
  fi
  echo "crowdsec: $(systemctl is-active crowdsec crowdsec-firewall-bouncer | tr '\n' ' ') container: $(docker inspect -f '{{.State.Status}}' crowdsec 2>/dev/null)"
  cscli metrics show acquisition 2>/dev/null | grep -E 'Source|edge\.log' | head -12 || true
  echo "decisions: $(cscli decisions list -o raw 2>/dev/null | tail -n +2 | wc -l) local, CAPI blocklist: $(cscli decisions list --origin CAPI -o raw 2>/dev/null | tail -n +2 | wc -l)"
  echo "traefik container: $(docker inspect -f '{{.State.Status}} restart={{.HostConfig.RestartPolicy.Name}}' traefik 2>/dev/null)"
  journalctl -u caddy --since -1h --no-pager -p warning | tail -5 || true
}

rollback() {
  [ "${1:-}" = --yes ] || die "rollback needs --yes"
  note "rollback to Traefik"
  [ -e "$W/restart-policies.txt" ] || warn "$W/restart-policies.txt missing: restoring unless-stopped"
  to_traefik
  note "done. If the Fritz!Box already forwards 80 to the NAS: point it back to HA ($HA) before Sunday 04:00 (HA's HTTP-01 renewal), runbook § Rollback."
  note "nas-watchdog: put traefik back into CRITICAL_CONTAINERS if you took it out."
}

case "${1:-}" in
  preflight) preflight ;;
  prepare-radicale) prepare_radicale ;;
  window) window ;;
  verify) verify ;;
  rollback) shift; rollback "$@" ;;
  *) echo "usage: $0 preflight|prepare-radicale|window|verify|rollback --yes" >&2; exit 2 ;;
esac
