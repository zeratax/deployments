# Dynamic DNS for dmnd.sh and abdinghoff.org (STAGE-B row 2), replacing the two
# filiparag/hetzner_ddns containers in /volume2/docker/ddns.
#
# Every 2 minutes: the external IPv4 from the Fritz!Box (UPnP IGD GetExternalIPAddress, on the LAN;
# not a "what is my IP" web service: ip.hetzner.com answered with Hetzner's DDoS proxy address on
# 2026-09-10 and poisoned the records), the IPv6 is lan0's global `::155` (network.nix pins the
# token). Each listed A/AAAA rrset that differs is set through the Hetzner Cloud DNS API
# (POST .../actions/set_records), then read back: unlike the container, a refused or protected
# update counts as a failure. Those records must already exist (create new names in the zone first);
# the `fixed` ones, LAN names with an address that doesn't change, are created when missing.
#
# Tokens: the acme ones (caddy.nix, one project-scoped Hetzner Cloud token per zone), read via
# LoadCredential. Alerts: one push when a problem starts, one when it clears (state in
# /var/lib/ddns), so a 2-minute timer can't flood the phone.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  zones = {
    "dmnd.sh" = {
      credential = "acme-hetzner-dmnd";
      records = [
        "media"
        "sonarr"
        "radarr"
        "seerr"
      ];
    };
    "abdinghoff.org" = {
      credential = "acme-hetzner-abdinghoff";
      records = [
        "photos"
        "paperless"
        "dav"
        "smart"
        "roam"
        "auth"
      ];
      # Names for the LAN: they always point at this address, and are created when missing.
      fixed."nas.internal" = "192.168.178.161";
      fixed."*.dev.internal" = "192.168.178.161"; # dev servers (caddy.nix)
    };
  };

  # One "zone credential name..." argument per zone.
  zoneArgs = lib.mapAttrsToList (
    zone: z: lib.escapeShellArg (lib.concatStringsSep " " ([ zone z.credential ] ++ z.records))
  ) zones;
  # The same with name=address, after a "--".
  fixedArgs = lib.mapAttrsToList (
    zone: z:
    lib.escapeShellArg (
      lib.concatStringsSep " " (
        [
          zone
          z.credential
        ]
        ++ lib.mapAttrsToList (n: ip: "${n}=${ip}") z.fixed
      )
    )
  ) (lib.filterAttrs (_: z: z ? fixed) zones);

  ddns = pkgs.writeShellApplication {
    name = "nas-ddns";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.iproute2
      pkgs.gnugrep
      pkgs.gnused
    ];
    text = ''
      api=https://api.hetzner.cloud/v1
      state=''${STATE_DIRECTORY:-/var/lib/ddns}/failing
      problems=()

      v4=$(curl -fsS -m 10 \
        -H 'Content-Type: text/xml; charset="utf-8"' \
        -H 'SoapAction: urn:schemas-upnp-org:service:WANIPConnection:1#GetExternalIPAddress' \
        -d '<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:GetExternalIPAddress xmlns:u="urn:schemas-upnp-org:service:WANIPConnection:1"/></s:Body></s:Envelope>' \
        http://192.168.178.1:49000/igdupnp/control/WANIPConn1 \
        | grep -o '<NewExternalIPAddress>[^<]*' | sed 's/.*>//') || v4=""
      # Only a public address counts (no empty answer, no private/CGNAT address during a reconnect).
      if ! [[ $v4 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || [[ $v4 =~ ^(10|127|0)\. || $v4 =~ ^192\.168\. || $v4 =~ ^172\.(1[6-9]|2[0-9]|3[01])\. || $v4 =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]; then
        problems+=("no public IPv4 from the Fritz!Box (got '$v4'): A records left alone")
        v4=""
      fi

      v6=$(ip -6 -j addr show dev lan0 scope global -deprecated \
        | jq -r '[.[].addr_info[] | .local // empty | select(test("^[23]")) | select(endswith("::155"))][0] // empty')
      [ -n "$v6" ] || problems+=("lan0 has no global ::155 address: AAAA records left alone")

      # sync <zone> <token> <name> <type> <value>
      sync() {
        local zone=$1 token=$2 name=$3 type=$4 want=$5 url have
        url="$api/zones/$zone/rrsets/$name/$type"
        have=$(curl -fsS -m 20 -H "Authorization: Bearer $token" "$url" | jq -r '[.rrset.records[].value] | join(",")') \
          || { problems+=("$name.$zone $type: read failed"); return; }
        [ "$have" = "$want" ] && return
        echo "$name.$zone $type: $have -> $want"
        if ! curl -fsS -m 20 -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
          -d "$(jq -cn --arg v "$want" '{records: [{value: $v}]}')" "$url/actions/set_records" >/dev/null; then
          problems+=("$name.$zone $type: update refused (protected record?)")
          return
        fi
        sleep 3
        have=$(curl -fsS -m 20 -H "Authorization: Bearer $token" "$url" | jq -r '[.rrset.records[].value] | join(",")') || have="?"
        [ "$have" = "$want" ] || problems+=("$name.$zone $type: still $have after the update")
      }

      # ensure <zone> <token> <name> <IPv4>: sync, for a record that may not exist yet
      ensure() {
        local zone=$1 token=$2 name=$3 want=$4 code
        code=$(curl -sS -m 20 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" \
          "$api/zones/$zone/rrsets/$name/A") || code=000
        if [ "$code" != 404 ]; then
          sync "$zone" "$token" "$name" A "$want"
        elif curl -fsS -m 20 -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
          -d "$(jq -cn --arg n "$name" --arg v "$want" '{name: $n, type: "A", ttl: 3600, records: [{value: $v}]}')" \
          "$api/zones/$zone/rrsets" >/dev/null; then
          echo "$name.$zone A: created, $want"
        else
          problems+=("$name.$zone A: could not be created")
        fi
      }

      set -f # "*.dev.internal" is a name, not a pattern
      fixed=""
      for arg in "$@"; do
        if [ "$arg" = -- ]; then
          fixed=1
          continue
        fi
        read -r zone cred names <<<"$arg"
        token=$(cat "$CREDENTIALS_DIRECTORY/$cred")
        for name in $names; do
          if [ -n "$fixed" ]; then
            ensure "$zone" "$token" "''${name%%=*}" "''${name#*=}"
            continue
          fi
          [ -n "$v4" ] && sync "$zone" "$token" "$name" A "$v4"
          [ -n "$v6" ] && sync "$zone" "$token" "$name" AAAA "$v6"
        done
      done

      if [ ''${#problems[@]} -gt 0 ]; then
        printf 'problem: %s\n' "''${problems[@]}" >&2
        if [ ! -e "$state" ]; then
          printf '%s\n' "''${problems[@]}" >"$state"
          ${config.nas.notify.command} "DDNS failing" "$(printf '%s; ' "''${problems[@]}")"
        fi
        exit 1
      elif [ -e "$state" ]; then
        rm -f "$state"
        ${config.nas.notify.command} "DDNS ok again" "All A/AAAA records match the current addresses."
      fi
    '';
  };
in
{
  imports = [ ./notify.nix ];

  systemd.services.nas-ddns = {
    description = "DDNS: A/AAAA records for dmnd.sh and abdinghoff.org";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe ddns} ${lib.concatStringsSep " " (zoneArgs ++ [ "--" ] ++ fixedArgs)}";
      StateDirectory = "ddns";
      LoadCredential = lib.mapAttrsToList (
        _: z: "${z.credential}:${config.sops.secrets.${z.credential}.path}"
      ) zones;
      # nas-notify hands the push to systemd (systemd-run), so this runs as root; the rest is
      # kept small.
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };

  systemd.timers.nas-ddns = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "2min";
    };
  };
}
