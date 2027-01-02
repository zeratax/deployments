# What the dashboard (dashboard.nix) lists and may restart, and what its map calls the rest.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  # Our own apps have no version numbers: the day and the commit.
  commit =
    input:
    let
      d = input.lastModifiedDate;
      part = from: len: lib.substring from len d;
    in
    "${part 0 4}-${part 4 2}-${part 6 2} ${input.shortRev or ""}";
  s = config.services;
  v = lib.getVersion;
  local = port: "http://127.0.0.1:${toString port}";
  vms = {
    "Archive Browser" = {
      name = "roam-archive";
      net = 2;
    };
    "Security Watch" = {
      name = "roam-watch";
      net = 3;
    };
    "Arr Stack" = {
      name = "roam-arr";
      net = 4;
    };
    "Projects" = {
      name = "roam-proj";
      net = 5;
    };
    "Home Assistant" = {
      name = "roam-ha";
      net = 1;
    };
  };
  under = group: map (x: x // { inherit group; });
in
{
  nas.dashboard = {
    vpnContainer = "gluetun";
    torrents = "qBittorrent";
    watching = true;
    deploys = "/var/lib/nas-auto-deploy";
    ups = "ups0";
    space = {
      skip = [
        "/volume1/@btrbk"
        "/volume1/@snapshot"
        "/volume2/@btrbk"
      ];
      last = [ "/volume1/Media/torrents" ]; # mostly the library's files under a second name
    };
    disks = [
      {
        name = "Hard disks";
        path = "/volume1";
      }
      {
        name = "NVMe";
        path = "/volume2";
      }
    ];

    services =
      under "Media" [
        {
          name = "Jellyfin";
          containers = [ "jellyfin" ];
          successor = [ "jellyfin" ]; # jellyfin.nix, since jellyfin-cutover: then drop the container here
          probe = "${local 8096}/health";
          versionFrom = [
            "${local 8096}/System/Info/Public"
            "Version"
          ];
          url = "https://media.dmnd.sh";
        }
        {
          name = "Seerr";
          containers = [ "jellyseerr" ];
          probe = local 5055;
          versionFrom = [
            "${local 5055}/api/v1/status"
            "version"
          ];
          url = "https://seerr.dmnd.sh";
        }
        {
          name = "Sonarr";
          containers = [ "sonarr" ];
          probe = "${local 8989}/ping";
          url = "https://sonarr.dmnd.sh";
        }
        {
          name = "Radarr";
          containers = [ "radarr" ];
          probe = "${local 7878}/ping";
          url = "https://radarr.dmnd.sh";
        }
        {
          name = "Prowlarr";
          containers = [ "prowlarr" ];
          probe = "${local 9696}/ping";
          url = "http://192.168.178.161:9696";
        }
        {
          name = "qBittorrent";
          containers = [ "qbittorrent" ];
          probe = local 8080;
          url = "http://192.168.178.161:8080";
          note = "Its traffic goes through the VPN.";
        }
        {
          name = "SABnzbd";
          containers = [ "sabnzbd" ];
          probe = local 8085;
          url = "http://192.168.178.161:8085";
          note = "Its traffic goes through the VPN.";
        }
        {
          name = "VPN";
          containers = [ "gluetun" ];
          restartWith = [
            "qbittorrent"
            "sabnzbd"
          ];
          core = "Restart the VPN? qBittorrent and SABnzbd restart with it, because they use its network.";
        }
        {
          name = "Unpackerr";
          containers = [ "unpackerr" ];
        }
        {
          name = "Jellystat";
          units = [ "jellystat" ];
          probe = local 3000;
          version = v s.jellystat.package;
          url = "http://192.168.178.161:3000";
        }
        {
          name = "media-vote";
          units = [ "media-vote-web" ];
          probe = local s.media-vote.port;
          version = commit inputs.media-vote;
          url = "https://vote.dmnd.sh";
        }
        {
          name = "Media encoder";
          userUnits = [ "media-encoder" ];
          probe = local 7788;
          url = "http://192.168.178.161:7788";
        }
      ]
      ++ under "Photos and documents" [
        {
          name = "Immich";
          units = [
            "immich-server"
            "immich-machine-learning"
          ];
          probe = "${local s.immich.port}/api/server/ping";
          version = v s.immich.package;
          url = "https://photos.abdinghoff.org";
        }
        {
          name = "Paperless";
          units = [
            "paperless-web"
            "paperless-scheduler"
            "paperless-consumer"
            "paperless-task-queue"
            "gotenberg"
            "docker-tika"
          ];
          probe = local s.paperless.port;
          version = v s.paperless.package;
          url = "https://paperless.abdinghoff.org";
        }
        {
          name = "Archive Browser";
          units = [ "archive-browser" ];
          probe = "${local s.archive-browser.port}/api/health";
          version = commit inputs.archive-browser;
          url = "http://192.168.178.161:${toString s.archive-browser.uiPort}";
        }
        {
          name = "Radicale";
          containers = [ "radicale" ];
          probe = local 5232;
          url = "https://dav.abdinghoff.org";
          note = "Calendars and contacts.";
        }
        {
          name = "a2f review";
          userUnits = [ "a2f-review" ];
          probe = local 8790;
          url = "http://192.168.178.161:8790";
        }
      ]
      ++ under "Money" [
        {
          name = "Firefly";
          containers = [
            "firefly-db-1"
            "firefly-app-1"
          ];
          probe = local 8088;
          url = "http://192.168.178.161:8088";
        }
        {
          name = "Ghostfolio";
          containers = [
            "ghostfolio-gf-postgres-1"
            "ghostfolio-gf-redis-1"
            "ghostfolio-ghostfolio-1"
          ];
          probe = "${local 3333}/api/v1/health";
          url = "http://192.168.178.161:3333";
        }
      ]
      ++ under "Home and voice" [
        {
          name = "Home briefing";
          userUnits = [
            "home-briefing-backend"
            "home-briefing-frontend"
          ];
          probe = local 5183;
          url = "http://192.168.178.161:5183";
        }
        {
          name = "Speech input (Qwen3)";
          containers = [ "wyoming-qwen3-asr" ];
          probe = "tcp:127.0.0.1:10303";
          note = "What Home Assistant's voice assistant uses.";
        }
        {
          name = "Speech input (Parakeet)";
          containers = [ "wyoming-onnx-asr" ];
          probe = "tcp:127.0.0.1:10301";
        }
        {
          name = "Speech output (Piper)";
          containers = [ "wyoming-piper" ];
          probe = "tcp:127.0.0.1:10200";
        }
        {
          name = "TRMNL collector";
          containers = [ "trmnl-collector" ];
        }
      ]
      ++ under "Agents" ([
        {
          name = "Pi Roam";
          units = [ "pi-roam" ];
          probe = local 8801;
          version = pkgs.pi-roam.version;
          url = "https://roam.abdinghoff.org";
          core = "Restart Pi Roam? Agents that are working are interrupted for a moment.";
        }
        {
          name = "Vault sync";
          userUnits = [ "atlas-sync" ];
          # Its watchdog would start it again anyway.
          core = "Restart the vault sync? Notes sync again a few seconds later.";
        }
        {
          name = "Embeddings (Ollama)";
          containers = [ "ollama-embed" ];
          probe = local 11435;
          # Its image only names the version of Ubuntu.
          versionFrom = [
            "${local 11435}/api/version"
            "version"
          ];
        }
      ])
      ++ under "Virtual machines" (
        lib.mapAttrsToList (folder: vm: {
          name = "VM: ${folder}";
          units = [ "microvm@${vm.name}" ];
          asleep = true;
        }) vms
      )
      ++ under "Foundation" [
        {
          name = "Caddy";
          units = [ "caddy" ];
          probe = "tcp:127.0.0.1:443";
          version = v s.caddy.package;
          core = "Restart Caddy? Every web site, this one too, is gone for a few seconds.";
        }
        {
          name = "Login (Authelia, LLDAP)";
          units = [
            "lldap"
            "authelia-main"
          ];
          probe = "${local 9091}/api/health";
          version = v s.authelia.instances.main.package;
          url = "http://192.168.178.161:8084";
          core = "Restart the login? Nobody can sign in for a few seconds, and this page may ask you to sign in again.";
        }
        {
          name = "CrowdSec";
          units = [
            "crowdsec"
            "crowdsec-firewall-bouncer"
          ];
          version = v s.crowdsec.package;
          core = "Restart CrowdSec? Attackers are not blocked for a few seconds.";
        }
        {
          name = "Tailscale";
          units = [ "tailscaled" ];
          version = v s.tailscale.package;
          core = "Restart Tailscale? If you are connected through it, this page is gone for a moment.";
        }
        {
          name = "Docker";
          units = [ "docker" ];
          version = v config.virtualisation.docker.package;
          core = "Restart Docker? Every container restarts: Jellyfin, downloads, speech and more.";
        }
        {
          name = "PostgreSQL";
          units = [ "postgresql" ];
          version = v s.postgresql.package;
          core = "Restart PostgreSQL? Immich, Paperless and Jellystat restart with it.";
        }
        {
          name = "File shares (Samba)";
          units = [
            "samba-smbd"
            "samba-nmbd"
            "samba-wsdd"
          ];
          probe = "tcp:127.0.0.1:445";
          version = v s.samba.package;
          core = "Restart the file shares? Open files and running copies are cut off.";
        }
        {
          name = "UPS monitor";
          units = [
            "upsd"
            "upsmon"
          ];
          probe = "tcp:127.0.0.1:3493";
          version = v pkgs.nut;
          core = "Restart the UPS monitor? A power cut goes unnoticed for a few seconds.";
        }
        {
          name = "NAS watchdog";
          containers = [ "nas-watchdog" ];
          version = "own"; # its image is only Python
          note = "Sends a push when the NAS has a problem, also when Jellyfin, Sonarr, Radarr, the VPN or a download client is stopped here.";
          core = "Restart the watchdog?";
        }
      ];

    # Traffic of units that are not in the list.
    unitNames = {
      "nas-ddns" = "DNS updates";
      "nas-auto-deploy" = "Auto-deploy";
      "nas-auto-deploy-github-token" = "Auto-deploy";
      "pi-roam-github-token" = "Pi Roam";
      "nix-daemon" = "Nix downloads";
      "determinate-nixd" = "Nix downloads";
      "systemd-timesyncd" = "Clock";
      "systemd-resolved" = "DNS";
      "crowdsec-update-hub" = "CrowdSec";
      "restic-offsite" = "Backup";
      "restic-offsite-irreplaceable" = "Backup";
      "restic-offsite-prune" = "Backup";
      "archive-watch" = "Archive Browser";
      "archive-enrich" = "Archive Browser";
      "archive-embed" = "Archive Browser";
      "home-briefing-daily" = "Home briefing";
      "home-briefing-sync" = "Home briefing";
      "security-watch" = "Security Watch";
      "sshd" = "SSH";
    }
    // lib.mapAttrs' (_: vm: lib.nameValuePair "${vm.name}-github-token" "Pi Roam") vms
    // lib.mapAttrs' (
      host: _: lib.nameValuePair "acme-order-renew-${host}" "Certificates"
    ) config.security.acme.certs;

    addresses = lib.mapAttrs' (
      folder: vm: lib.nameValuePair "10.77.${toString vm.net}.2" "VM: ${folder}"
    ) vms;

    sites = {
      "media.dmnd.sh" = "Jellyfin";
      "sonarr.dmnd.sh" = "Sonarr";
      "radarr.dmnd.sh" = "Radarr";
      "seerr.dmnd.sh" = "Seerr";
      "vote.dmnd.sh" = "media-vote";
      "photos.abdinghoff.org" = "Immich";
      "paperless.abdinghoff.org" = "Paperless";
      "auth.abdinghoff.org" = "Login (Authelia, LLDAP)";
      "dav.abdinghoff.org" = "Radicale";
      "roam.abdinghoff.org" = "Pi Roam";
      "smart.abdinghoff.org" = "Home Assistant";
      "dev.internal.abdinghoff.org" = "Dev servers (Pi Roam's projects)";
    };
  };
}
