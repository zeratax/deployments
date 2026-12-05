# nas: native CrowdSec + the firewall bouncer, replacing the crowdsec container and Traefik's
# bouncer plugin (STAGE-B row 3). Imported together with ./caddy.nix; not imported yet
# (CADDY-CUTOVER.md).
#
# - Engine + LAPI: services.crowdsec. A fresh LAPI (sqlite), registered with the Central API on
#   its first start, like the container (signals shared, community blocklist pulled). The
#   container's LAPI was never enrolled in the console, so nothing is re-enrolled; its CAPI machine
#   and its few local decisions stay behind with the container (the rollback).
# - Logs: Caddy's edge access logs (caddy.nix, JSON, one file per site), the only source the
#   container read (Traefik's access log). Read through the caddy group.
# - Bouncer: crowdsec-firewall-bouncer in iptables mode (the NAS's firewall is the NixOS iptables
#   one on iptables-nft, docker uses it as well; the nftables mode would need
#   networking.nftables.enable, a firewall rewrite of its own). Its rule lives in the chain
#   nas-crowdsec, which INPUT enters only for TCP 80/443/8083/8123 (Caddy): a ban never cuts ssh, SMB,
#   NUT or the LAN ports, and never the replies to the NAS's own outbound connections. Container
#   ports are LAN-only (the Fritz!Box forwards 80/443/8123 to the NAS; Caddy proxies 8123 to HA), DNAT'd past
#   INPUT, and not covered, as with Traefik's plugin.
# - Never the LAN or the tailnet: a parser whitelist (no alert can come from them) and a profile
#   filter (no decision for them, whatever the alert). The community blocklist never lists private
#   ranges. The LAN's global IPv6 addresses rotate with the prefix and cannot be listed: a ban of
#   one would only close 80/443/8083/8123 for it (see the chain), lifted with `cscli decisions delete --ip`.
# - Alert export for security-watch (jonaa's weekly user unit, Sun 10:00): `cscli alerts list`
#   needs the LAPI machine credentials (crowdsec, 0600), and a watcher login of jonaa's own could
#   also post alerts. A daily oneshot as crowdsec writes the last 7 days to a file only jonaa (ACL)
#   and crowdsec can read.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # LAN, tailnet (IPv4 CGNAT + Tailscale's ULA), loopback, link-local and ULA.
  neverBan = [
    "192.168.178.0/24"
    "100.64.0.0/10"
    "127.0.0.0/8"
    "::1/128"
    "fe80::/10"
    "fc00::/7"
  ];
  inRange = lib.concatMapStringsSep " || " (r: "IpInRange(Alert.GetValue(), '${r}')") neverBan;
  lapi = "127.0.0.1:8182"; # 8080 is gluetun's (qBittorrent), published on the host
  chain = "nas-crowdsec";
  jump = "INPUT -p tcp -m multiport --dports 80,443,8083,8123 -j ${chain}";

  # Alert source IPs and the requests that tripped a scenario: not world-readable, like the edge logs.
  exportDir = "/var/lib/crowdsec-export";
  exportReader = "jonaa";
in
{
  # The bouncer inserts its rule into this chain (iptables_chains below). Recreated with every
  # firewall start; the bouncer is partOf firewall.service, so it re-inserts after a reload.
  networking.firewall.extraCommands = ''
    ip46tables -w -N ${chain} 2>/dev/null || ip46tables -w -F ${chain}
    ip46tables -w -D ${jump} 2>/dev/null || true
    ip46tables -w -I ${jump}
  '';
  networking.firewall.extraStopCommands = ''
    ip46tables -w -D ${jump} 2>/dev/null || true
    ip46tables -w -F ${chain} 2>/dev/null || true
    ip46tables -w -X ${chain} 2>/dev/null || true
  '';

  services.crowdsec = {
    enable = true;
    autoUpdateService = true; # daily `cscli hub update` (+ reload)
    hub.collections = [
      "crowdsecurity/caddy" # caddy-logs parser + base-http-scenarios
      "crowdsecurity/http-cve"
      "crowdsecurity/whitelist-good-actors"
    ];
    # The s00-raw/s02 parsers of crowdsecurity/linux (without its sshd collection). Without
    # syslog-logs nothing passes s00-raw: on 2026-12-05 every Caddy line was "unparsed".
    hub.parsers = [
      "crowdsecurity/syslog-logs"
      "crowdsecurity/dateparse-enrich"
      "crowdsecurity/geoip-enrich"
    ];
    extraGroups = [ "caddy" ];
    readOnlyPaths = [ "/var/log/caddy" ];
    settings = {
      config = {
        api.server = {
          listen_uri = lapi;
          # Under data_dir: since nixpkgs 2026-12 crowdsec-setup may only write there (ProtectSystem=strict,
          # ReadWritePaths = the config/data dirs), so /var/lib/crowdsec itself is read-only for `capi register`.
          online_client.credentials_path = "/var/lib/crowdsec/data/online_api_credentials.yaml";
        };
        prometheus = {
          enabled = true;
          listen_addr = "127.0.0.1";
          listen_port = 6060;
        };
      };
      acquisitions = [
        {
          source = "file";
          # Not the rolled `<host>.edge-<time>.log` files: those are copies of lines already read.
          filenames = [ "/var/log/caddy/*.edge.log" ];
          labels.type = "caddy";
        }
      ];
      parsers.s02Enrich = [
        {
          name = "nas/never-ban";
          description = "LAN, tailnet, loopback: never the source of an alert";
          whitelist = {
            reason = "LAN / tailnet / loopback";
            cidr = neverBan;
          };
        }
      ];
      profiles =
        map
          (scope: {
            name = "nas_${lib.toLower scope}_remediation";
            filters = [ "Alert.Remediation == true && Alert.GetScope() == '${scope}'${lib.optionalString (scope == "Ip") " && !(${inRange})"}" ];
            decisions = [
              {
                type = "ban";
                duration = "4h";
              }
            ];
            on_success = "break";
          })
          [
            "Ip"
            "Range"
          ];
    };
  };

  services.crowdsec-firewall-bouncer = {
    enable = true; # registers itself with the local LAPI (registerBouncer, the module default)
    settings = {
      mode = "iptables";
      iptables_chains = [ chain ];
      deny_action = "DROP";
      update_frequency = "10s";
    };
  };

  # ${exportDir}/alerts-7d.json = {generated_at, since, alerts: `cscli alerts list -o json`}. A
  # failed run leaves the previous file in place; its generated_at shows the age.
  systemd.services.crowdsec-alerts-export = {
    description = "Export CrowdSec's alerts of the last 7 days for security-watch";
    after = [ "crowdsec.service" ];
    path = [
      config.services.crowdsec.package
      pkgs.jq
      pkgs.acl
    ];
    script = ''
      set -euo pipefail
      tmp=$(mktemp ${exportDir}/.alerts-7d.XXXXXX)
      trap 'rm -f "$tmp"' EXIT
      cscli alerts list -o json --since 7d --limit 0 \
        | jq --arg at "$(date -Iseconds)" '{generated_at: $at, since: "7d", alerts: (. // [])}' > "$tmp"
      chmod 0640 "$tmp"
      setfacl -m u:${exportReader}:r "$tmp"
      mv "$tmp" ${exportDir}/alerts-7d.json
      trap - EXIT
    '';
    serviceConfig = {
      Type = "oneshot";
      User = config.services.crowdsec.user;
      Group = config.services.crowdsec.group;
      StateDirectory = "crowdsec-export";
      StateDirectoryMode = "0755";
      UMask = "0077";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
        "AF_INET6"
      ];
    };
  };
  # Daily, so a manual security-watch run also gets a fresh file; 09:45 is before its Sunday 10:00.
  systemd.timers.crowdsec-alerts-export = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 09:45:00";
      Persistent = true;
    };
  };
}
